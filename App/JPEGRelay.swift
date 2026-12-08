import CoreImage
import ImageIO
import UIKit
import VideoToolbox

/// Decodes the CarPlay H.264 stream locally and re-encodes frames as JPEG for the browser
/// receiver. iOS 16 Safari has neither working WebCodecs/MSE nor a low-latency HLS mode, but it
/// draws JPEG frames straight onto a canvas, which brings interaction latency to a fraction of a
/// second at up to 30 frames per second. The relay runs only while a JPEG viewer is connected
/// and only for H.264 output.
///
/// The sample pipeline mirrors the proven local-display path (H264Surface): host-clock
/// presentation timestamps and the kCMSampleAttachmentKey_DisplayImmediately attachment, which
/// disables VideoToolbox's reordering buffer. Without that attachment the decoder held output
/// frames and finally returned kVTVideoDecoderMalfunctionErr on this stream.
final class JPEGRelay {
    /// JPEG quality options offered in 输出设置 › 高级 (saved as "jpegQuality", default 0.8).
    static let qualityValues: [Double] = [0.5, 0.8, 1.0]
    static func savedQuality() -> Double {
        let value = UserDefaults.standard.double(forKey: "jpegQuality")
        return qualityValues.contains(value) ? value : 0.8
    }
    /// Frame-rate options offered in 输出设置 › 高级 (saved as "jpegFPS", default 30).
    static func savedFramesPerSecond() -> Int {
        UserDefaults.standard.integer(forKey: "jpegFPS") == 60 ? 60 : 30
    }

    var onLog: ((String) -> Void)?

    private let queue: DispatchQueue
    /// Runs on `queue` with one JPEG payload (no wire header; the server adds it).
    private let send: (Data) -> Void

    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var configuration: Data?
    private var waitingKeyframe = true
    /// True while the relay has no decodable reference and needs CarPlay to send an IDR.
    var isWaitingForKeyframe: Bool { waitingKeyframe }
    /// Every access unit is decoded (later frames reference earlier ones); this bounds how many
    /// of the decoded pictures are encoded and sent. 30 fps by default, ?fps= on the page lowers it.
    private var sendIntervalNanos: UInt64 = 33_000_000
    private var quality = JPEGRelay.savedQuality()
    private var lastSendAt: DispatchTime?
    private var ciContext: CIContext?
    private var decodeCount = 0
    private var sendCount = 0
    private var malfunctions = 0
    private var frameIndex: Int64 = 0
    private var lastStatsAt: DispatchTime?
    private let callbackBox = JPEGRelayCallbackBox()

    init(queue: DispatchQueue, send: @escaping (Data) -> Void) {
        self.queue = queue
        self.send = send
    }

    deinit { stop() }

    /// (Re)creates the decoder whenever the stream's avcC record changes. Call on `queue`.
    func configure(avcC: Data) {
        if configuration == avcC, session != nil { return }
        stop()
        configuration = avcC
        waitingKeyframe = true
        do {
            session = try makeSession(avcC: avcC)
        } catch {
            session = nil
            onLog?(CWL("JPEG 模式无法创建解码器：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    /// Call on `queue` with one length-prefixed access unit (AVCC layout, 4-byte lengths).
    func feed(sample: Data, keyframe: Bool) {
        if session == nil, let configuration { configure(avcC: configuration) }
        guard let activeSession = session, let activeFormat = format else { return }
        if keyframe { waitingKeyframe = false }
        guard !waitingKeyframe else { return }
        do {
            try decode(sample, session: activeSession, format: activeFormat)
        } catch {
            // A malfunctioned session keeps failing until it is rebuilt; rebuilding also covers
            // the case where CarPlay changed its encoder parameters underneath us.
            VTDecompressionSessionInvalidate(activeSession)
            self.session = nil
            self.format = nil
            waitingKeyframe = true
            malfunctions += 1
            onLog?(CWL("JPEG 模式解码中断（{1}），已重建解码器", [String(describing: error.localizedDescription)]))
        }
    }

    /// Call on `queue`. Clamped to 5...60 frames per second; the picture can never exceed the
    /// CarPlay stream's own frame rate.
    func setFramesPerSecond(_ fps: Int) {
        let clamped = max(5, min(60, fps))
        sendIntervalNanos = UInt64(1_000_000_000 / clamped)
    }

    /// Call on `queue`.
    func setQuality(_ value: Double) {
        quality = max(0.3, min(1.0, value))
    }

    func stop() {
        if let session = session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        configuration = nil
        ciContext = nil
        lastSendAt = nil
        callbackBox.output = nil
        callbackBox.failure = nil
    }

    private func decode(_ bytes: Data, session: VTDecompressionSession, format: CMVideoFormatDescription) throws {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw JPEGRelayError.block(status) }
        status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
            offsetIntoDestination: 0, dataLength: bytes.count) }
        guard status == noErr else { throw JPEGRelayError.block(status) }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = bytes.count
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw JPEGRelayError.sample(status) }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
            as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression], frameRefcon: nil, infoFlagsOut: &infoFlags)
        guard decodeStatus == noErr else { throw JPEGRelayError.decode(decodeStatus) }
    }

    private func handle(pixelBuffer: CVPixelBuffer) {
        decodeCount += 1
        // Only one picture per send interval is encoded; the rest of the decoded frames are
        // dropped here because they are only needed as references for later frames.
        let now = DispatchTime.now()
        if let last = lastStatsAt, now.uptimeNanoseconds - last.uptimeNanoseconds >= 5_000_000_000 {
            onLog?(CWL("JPEG 统计：解码 {1} 帧，发送 {2} 帧，异常 {3} 次",
                [String(decodeCount), String(sendCount), String(malfunctions)]))
            lastStatsAt = now
        } else if lastStatsAt == nil {
            lastStatsAt = now
        }
        if let last = lastSendAt, now.uptimeNanoseconds - last.uptimeNanoseconds < sendIntervalNanos { return }
        lastSendAt = now
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let context: CIContext
        if let ciContext { context = ciContext } else { context = CIContext(options: [.useSoftwareRenderer: false]); ciContext = context }
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination), jpeg.length > 0 else { return }
        sendCount += 1
        if sendCount == 1 { onLog?(CWL("JPEG 首帧已发送（{1} KB）", [String((jpeg.length + 999) / 1000)])) }
        send(jpeg as Data)
    }

    private func decodeFailed() {
        if let session = session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        waitingKeyframe = true
        malfunctions += 1
        onLog?(CWL("JPEG 模式解码器异常，已重建，等待下一个关键帧"))
    }

    private func makeSession(avcC: Data) throws -> VTDecompressionSession {
        callbackBox.output = { [weak self] pixelBuffer in
            guard let self else { return }
            self.queue.async { self.handle(pixelBuffer: pixelBuffer) }
        }
        callbackBox.failure = { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.decodeFailed() }
        }
        let parsed = try JPEGRelayAVCConfigurationRecord(data: avcC)
        let retainedSets = parsed.parameterSets.map { $0 as NSData }
        var pointers = retainedSets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        var sizes = retainedSets.map(\.length)
        var description: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: &pointers,
            parameterSetSizes: &sizes,
            nalUnitHeaderLength: Int32(parsed.nalUnitHeaderLength),
            formatDescriptionOut: &description)
        guard formatStatus == noErr, let description else { throw JPEGRelayError.format(formatStatus) }
        format = description

        // The decoder's native output format: no extra colour conversion pass inside VideoToolbox,
        // which is what malfunctioned on iOS 16 hardware decoders for this High-profile stream.
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        // The app's local display already owns a hardware decoder for this stream. Where the
        // public switch exists, keep the secondary decode on the software decoder so the two do
        // not compete for the same limited hardware sessions.
        var specification: CFDictionary?
        if #available(iOS 17.0, *) {
            specification = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary
        }
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: jpegRelayDecompressionCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(callbackBox).toOpaque())
        var session: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: specification,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &session)
        guard sessionStatus == noErr, let session else { throw JPEGRelayError.create(sessionStatus) }
        return session
    }
}

private let jpegRelayDecompressionCallback: VTDecompressionOutputCallback = { reference, _, status, _, imageBuffer, _, _ in
    guard let reference else { return }
    let box = Unmanaged<JPEGRelayCallbackBox>.fromOpaque(reference).takeUnretainedValue()
    guard status == noErr, let imageBuffer else {
        box.failure?(JPEGRelayError.decode(status))
        return
    }
    box.output?(imageBuffer)
}

private final class JPEGRelayCallbackBox {
    var output: ((CVPixelBuffer) -> Void)?
    var failure: ((Error) -> Void)?
}

private struct JPEGRelayAVCConfigurationRecord {
    let nalUnitHeaderLength: Int
    let parameterSets: [Data]

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 7, bytes[0] == 1 else { throw JPEGRelayError.invalidConfiguration }
        nalUnitHeaderLength = Int(bytes[4] & 0x03) + 1
        var index = 5
        let spsCount = Int(bytes[index] & 0x1f)
        index += 1
        var sets: [Data] = []
        for _ in 0..<spsCount {
            sets.append(try Self.readParameterSet(bytes, index: &index))
        }
        guard index < bytes.count else { throw JPEGRelayError.invalidConfiguration }
        let ppsCount = Int(bytes[index])
        index += 1
        for _ in 0..<ppsCount {
            sets.append(try Self.readParameterSet(bytes, index: &index))
        }
        guard spsCount > 0, ppsCount > 0 else { throw JPEGRelayError.missingParameterSets }
        parameterSets = sets
    }

    private static func readParameterSet(_ bytes: [UInt8], index: inout Int) throws -> Data {
        guard index + 2 <= bytes.count else { throw JPEGRelayError.invalidConfiguration }
        let count = Int(bytes[index]) << 8 | Int(bytes[index + 1])
        index += 2
        guard count > 0, index + count <= bytes.count else { throw JPEGRelayError.invalidConfiguration }
        let result = Data(bytes[index..<(index + count)])
        index += count
        return result
    }
}

private enum JPEGRelayError: LocalizedError {
    case invalidConfiguration
    case missingParameterSets
    case format(OSStatus)
    case create(OSStatus)
    case block(OSStatus)
    case sample(OSStatus)
    case decode(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: CWL("JPEG 模式的 avcC 配置无效")
        case .missingParameterSets: CWL("JPEG 模式的 avcC 缺少 SPS/PPS")
        case .format(let code): CWL("JPEG 模式创建解码格式失败（{1}）", [String(describing: code)])
        case .create(let code): CWL("JPEG 模式创建 VideoToolbox 解码器失败（{1}）", [String(describing: code)])
        case .block(let code): CWL("JPEG 模式创建视频缓冲区失败（{1}）", [String(describing: code)])
        case .sample(let code): CWL("JPEG 模式创建视频样本失败（{1}）", [String(describing: code)])
        case .decode(let code): CWL("VideoToolbox 解码失败（{1}）", [String(code)])
        }
    }
}
