import CoreImage
import ImageIO
import UIKit
import VideoToolbox

/// Decodes the CarPlay H.264 stream locally and re-encodes frames as JPEG for the browser
/// receiver. iOS 16 Safari has neither working WebCodecs/MSE nor a low-latency HLS mode, but it
/// draws JPEG frames straight onto a canvas, which brings interaction latency to a fraction of a
/// second. The relay runs only while a JPEG viewer is connected and only for H.264 output; every
/// access unit still has to be decoded, but only ~11 frames per second are sent.
final class JPEGRelay {
    var onLog: ((String) -> Void)?

    private let queue: DispatchQueue
    /// Runs on `queue` with one JPEG payload (no wire header; the server adds it).
    private let send: (Data) -> Void

    private var decoder: TailingH264Decoder?
    private var configuration: Data?
    private var waitingKeyframe = true
    private var lastSendAt: DispatchTime?
    private var ciContext: CIContext?
    private var failureLogged = false

    init(queue: DispatchQueue, send: @escaping (Data) -> Void) {
        self.queue = queue
        self.send = send
    }

    deinit { stop() }

    /// (Re)creates the decoder whenever the stream's avcC record changes. Call on `queue`.
    func configure(avcC: Data) {
        if configuration == avcC, decoder != nil { return }
        stop()
        configuration = avcC
        waitingKeyframe = true
        do {
            decoder = try TailingH264Decoder(configuration: avcC, output: { [weak self] pixelBuffer in
                guard let self else { return }
                self.queue.async { self.handle(pixelBuffer: pixelBuffer) }
            }, failure: { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.decodeFailed() }
            })
        } catch {
            decoder = nil
            onLog?(CWL("JPEG 模式无法创建解码器：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    /// Call on `queue` with one length-prefixed access unit (AVCC layout, 4-byte lengths).
    func feed(sample: Data, keyframe: Bool) {
        guard decoder != nil else { return }
        if keyframe { waitingKeyframe = false }
        guard !waitingKeyframe else { return }
        do {
            try decoder?.decode(sample, presentationTimeMicroseconds: Int64(DispatchTime.now().uptimeNanoseconds / 1000), isKeyframe: keyframe)
        } catch {
            waitingKeyframe = true
            onLog?(CWL("JPEG 模式解码中断，等待下一个关键帧：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    func stop() {
        decoder?.invalidate()
        decoder = nil
        configuration = nil
        ciContext = nil
        lastSendAt = nil
    }

    private func decodeFailed() {
        waitingKeyframe = true
        guard !failureLogged else { return }
        failureLogged = true
        onLog?(CWL("JPEG 模式解码器报告失败，将在下一个关键帧恢复"))
    }

    private func handle(pixelBuffer: CVPixelBuffer) {
        // ~11 fps: every frame is still decoded (later ones reference earlier ones), but only
        // one frame per interval is encoded and sent.
        let now = DispatchTime.now()
        if let last = lastSendAt, now.uptimeNanoseconds - last.uptimeNanoseconds < 90_000_000 { return }
        lastSendAt = now
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let context: CIContext
        if let ciContext { context = ciContext } else { context = CIContext(options: [.useSoftwareRenderer: false]); ciContext = context }
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.55] as CFDictionary)
        guard CGImageDestinationFinalize(destination), jpeg.length > 0 else { return }
        send(jpeg as Data)
    }
}
