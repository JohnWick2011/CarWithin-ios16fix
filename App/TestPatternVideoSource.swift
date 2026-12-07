import Foundation
import CoreGraphics
import CoreVideo
import VideoToolbox
import CoreMedia

/// Generates a real H.264 Annex-B stream on the iPhone for end-to-end browser testing.
final class TestPatternVideoSource {
    private let queue = DispatchQueue(label: "CarWithin.test-pattern-encoder", qos: .userInitiated)
    private let width: Int
    private let height: Int
    private let fps: Int
    private let onAccessUnit: (Data) -> Void
    private var session: VTCompressionSession?
    private var timer: DispatchSourceTimer?
    private var frameNumber: Int64 = 0

    init(width: Int, height: Int, fps: Int, onAccessUnit: @escaping (Data) -> Void) {
        self.width = max(320, min(width, 1920)) & ~1
        self.height = max(240, min(height, 1080)) & ~1
        self.fps = max(1, min(fps, 30))
        self.onAccessUnit = onAccessUnit
    }

    func start() {
        queue.async { [weak self] in
            guard let self, self.session == nil else { return }
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(self.width),
                height: Int32(self.height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: testPatternCompressionCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &created
            )
            guard status == noErr, let created else {
                AppLog.shared.append("H.264 测试源创建编码器失败：\(status)")
                return
            }
            self.session = created
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            // Use the broadly supported H.264 Baseline profile for the Safari 16.x diagnostic stream.
            // This isolates decoder/profile compatibility from WebSocket delivery and frame pacing.
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_3_1)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: self.fps))
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 1_200_000))
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: self.fps))
            let prepare = VTCompressionSessionPrepareToEncodeFrames(created)
            guard prepare == noErr else {
                AppLog.shared.append("H.264 测试源准备编码失败：\(prepare)")
                VTCompressionSessionInvalidate(created)
                self.session = nil
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / self.fps), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.encodeFrame() }
            self.timer = timer
            timer.resume()
            AppLog.shared.append("iPhone H.264 Baseline 3.1 测试视频源已启动：\(self.width)×\(self.height) @ \(self.fps) FPS")
        }
    }

    func stop() {
        queue.async { [self] in
            self.timer?.cancel()
            self.timer = nil
            if let session = self.session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
                self.session = nil
            }
            AppLog.shared.append("iPhone H.264 测试视频源已停止")
        }
    }

    fileprivate func consume(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let byteCount = CMBlockBufferGetDataLength(block)
        guard byteCount > 0, byteCount <= 8 * 1024 * 1024 else { return }
        var encoded = Data(count: byteCount)
        let copyStatus = encoded.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: base)
        }
        guard copyStatus == noErr else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        var annexB = Data()
        var nalLengthSize = 4

        if keyframe, let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var parameterCount = 0
            var headerLength: Int32 = 4
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    description,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: &parameterCount,
                    nalUnitHeaderLengthOut: &headerLength
                )
                if result == noErr, let pointer, size > 0 {
                    annexB.append(contentsOf: [0, 0, 0, 1])
                    annexB.append(pointer, count: size)
                }
            }
            nalLengthSize = max(1, min(4, Int(headerLength)))
        }

        var offset = 0
        while offset + nalLengthSize <= encoded.count {
            var nalSize = 0
            for index in 0..<nalLengthSize {
                nalSize = (nalSize << 8) | Int(encoded[offset + index])
            }
            offset += nalLengthSize
            guard nalSize > 0, nalSize <= encoded.count - offset else { return }
            annexB.append(contentsOf: [0, 0, 0, 1])
            annexB.append(encoded.subdata(in: offset..<(offset + nalSize)))
            offset += nalSize
        }
        guard !annexB.isEmpty else { return }
        onAccessUnit(annexB)
    }

    private func encodeFrame() {
        guard let session else { return }
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return }
        drawPattern(in: pixelBuffer, frame: frameNumber)
        let pts = CMTime(value: frameNumber, timescale: Int32(fps))
        frameNumber += 1
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer,
            presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: Int32(fps)),
            frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr { AppLog.shared.append("H.264 测试帧编码失败：\(status)") }
    }

    private func drawPattern(in pixelBuffer: CVPixelBuffer, frame: Int64) {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue).rawValue) else { return }
        let w = CGFloat(width), h = CGFloat(height)
        context.setFillColor(CGColor(red: 0.035, green: 0.075, blue: 0.105, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setStrokeColor(CGColor(red: 0.13, green: 0.25, blue: 0.29, alpha: 1))
        context.setLineWidth(3)
        for x in stride(from: CGFloat(0), through: w, by: 90) {
            context.move(to: CGPoint(x: x, y: 0)); context.addLine(to: CGPoint(x: x + 120, y: h))
        }
        for y in stride(from: CGFloat(45), through: h, by: 75) {
            context.move(to: CGPoint(x: 0, y: y)); context.addLine(to: CGPoint(x: w, y: y + 18))
        }
        context.strokePath()
        context.setStrokeColor(CGColor(red: 0.96, green: 0.72, blue: 0.25, alpha: 1))
        context.setLineWidth(13)
        context.move(to: CGPoint(x: 0, y: h * 0.82))
        context.addCurve(to: CGPoint(x: w, y: h * 0.18),
            control1: CGPoint(x: w * 0.30, y: h * 0.72),
            control2: CGPoint(x: w * 0.62, y: h * 0.28))
        context.strokePath()
        let x = CGFloat((frame * 11) % Int64(max(width - 100, 1))) + 50
        context.setFillColor(CGColor(red: 0.10, green: 0.58, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: x - 18, y: h * 0.48 - 18, width: 36, height: 36))
        context.setFillColor(CGColor(red: 0.02, green: 0.04, blue: 0.07, alpha: 0.92))
        context.fill(CGRect(x: 0, y: 0, width: w, height: 62))
        context.fill(CGRect(x: 0, y: h - 76, width: w, height: 76))
        context.setFillColor(CGColor(red: 0.18, green: 0.84, blue: 0.78, alpha: 1))
        context.fill(CGRect(x: 28, y: 22, width: 250, height: 8))
        context.setFillColor(CGColor(red: 0.96, green: 0.72, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 28, y: h - 44, width: 360, height: 7))
    }
}

private let testPatternCompressionCallback: VTCompressionOutputCallback = {
    outputRefCon, _, status, _, sampleBuffer in
    guard status == noErr, let sampleBuffer, let outputRefCon else { return }
    Unmanaged<TestPatternVideoSource>.fromOpaque(outputRefCon).takeUnretainedValue().consume(sampleBuffer)
}
