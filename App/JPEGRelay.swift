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
    private var imageFailureLogged = false
    private var decodeCount = 0
    private var sendCount = 0
    private var malfunctions = 0
    private var frameIndex: Int64 = 0
    private var lastStatsAt: DispatchTime?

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
        decodeCount = 0; sendCount = 0; malfunctions = 0; frameIndex = 0
        failureLogged = false; imageFailureLogged = false
        lastStatsAt = nil; lastSendAt = nil
        do {
            decoder = try TailingH264Decoder(configuration: avcC, realtime: false, output: { [weak self] pixelBuffer in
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
        // A small, strictly increasing timestamp: the JPEG relay decodes without the realtime
        // pacing flag, so the actual wall-clock value does not matter.
        frameIndex += 1
        do {
            try decoder?.decode(sample, presentationTimeMicroseconds: frameIndex, isKeyframe: keyframe)
        } catch {
            // A failed session (kVTVideoDecoderMalfunctionErr) keeps failing until it is rebuilt;
            // rebuilding also covers the case where CarPlay changed its encoder parameters.
            decoder?.invalidate()
            decoder = nil
            waitingKeyframe = true
            malfunctions += 1
            onLog?(CWL("JPEG 模式解码中断（{1}），已重建解码器", [String(describing: error.localizedDescription)]))
        }
    }

    func stop() {
        decoder?.invalidate()
        decoder = nil
        configuration = nil
        ciContext = nil
        lastSendAt = nil
        frameIndex = 0
    }

    private func decodeFailed() {
        decoder?.invalidate()
        decoder = nil
        waitingKeyframe = true
        malfunctions += 1
        onLog?(CWL("JPEG 模式解码器异常，已重建，等待下一个关键帧"))
    }

    private func handle(pixelBuffer: CVPixelBuffer) {
        decodeCount += 1
        // ~11 fps: every frame is still decoded (later ones reference earlier ones), but only
        // one frame per interval is encoded and sent.
        let now = DispatchTime.now()
        if let last = lastStatsAt, now.uptimeNanoseconds - last.uptimeNanoseconds >= 5_000_000_000 {
            onLog?(CWL("JPEG 统计：解码 {1} 帧，发送 {2} 帧，异常 {3} 次",
                [String(decodeCount), String(sendCount), String(malfunctions)]))
            lastStatsAt = now
        } else if lastStatsAt == nil {
            lastStatsAt = now
        }
        if let last = lastSendAt, now.uptimeNanoseconds - last.uptimeNanoseconds < 90_000_000 { return }
        lastSendAt = now
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let context: CIContext
        if let ciContext { context = ciContext } else { context = CIContext(options: [.useSoftwareRenderer: false]); ciContext = context }
        guard let cgImage = context.createCGImage(image, from: image.extent) else {
            if !imageFailureLogged {
                imageFailureLogged = true
                onLog?(CWL("JPEG 模式无法从解码帧生成图片"))
            }
            return
        }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.55] as CFDictionary)
        guard CGImageDestinationFinalize(destination), jpeg.length > 0 else { return }
        sendCount += 1
        if sendCount == 1 { onLog?(CWL("JPEG 首帧已发送（{1} KB）", [String((jpeg.length + 999) / 1000)])) }
        send(jpeg as Data)
    }
}
