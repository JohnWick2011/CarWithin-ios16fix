import Foundation

/// Minimal single-track fragmented MP4 writer for live H.264 / H.265 access units.
enum FragmentedMP4 {
    struct Format {
        let codecString: String
        let initializationSegment: Data
        let sampleDuration: UInt32
        let timescale: UInt32
    }

    static func format(parameters: VideoParameterSets, width: Int, height: Int, fps: Int) throws -> Format {
        guard parameters.isComplete,
              (1...65_535).contains(width), (1...65_535).contains(height),
              (30...60).contains(fps), fps.isMultiple(of: 5) else {
            throw MP4Error.invalidFormat
        }
        // Each CarPlay rate from 30 to 60 FPS in steps of five divides this exactly.
        let timescale: UInt32 = 138_600
        let duration = timescale / UInt32(fps)
        let record = try parameters.decoderConfigurationRecord()
        let entry: (String, String) = parameters.codec == .h264 ? ("avc1", "avcC") : ("hvc1", "hvcC")
        return Format(codecString: try parameters.codecString(),
                      initializationSegment: initialization(sampleEntry: entry.0, configBox: entry.1, record: record,
                                                            width: width, height: height,
                                                            timescale: timescale, defaultDuration: duration),
                      sampleDuration: duration, timescale: timescale)
    }

    static func fragment(sequence: UInt32, decodeTime: UInt64, duration: UInt32,
                         accessUnit: Data, keyframe: Bool) -> Data {
        let flags: UInt32 = keyframe ? 0x02000000 : 0x01010000
        func makeMoof(dataOffset: UInt32) -> Data {
            let mfhd = fullBox("mfhd", body: be32(sequence))
            let tfhd = fullBox("tfhd", flags: 0x020000, body: be32(1))
            let tfdt = fullBox("tfdt", version: 1, body: be64(decodeTime))
            var trunBody = be32(1)
            trunBody.append(be32(dataOffset))
            trunBody.append(be32(duration))
            trunBody.append(be32(UInt32(accessUnit.count)))
            trunBody.append(be32(flags))
            let trun = fullBox("trun", flags: 0x000701, body: trunBody)
            return box("moof", mfhd + box("traf", tfhd + tfdt + trun))
        }
        let placeholder = makeMoof(dataOffset: 0)
        let moof = makeMoof(dataOffset: UInt32(placeholder.count + 8))
        return moof + box("mdat", accessUnit)
    }

    private static func initialization(sampleEntry: String, configBox: String, record: Data,
                                       width: Int, height: Int,
                                       timescale: UInt32, defaultDuration: UInt32) -> Data {
        let brands = sampleEntry == "avc1" ? "isomiso6avc1mp41" : "isomiso6hvc1mp41"
        let ftyp = box("ftyp", Data("isom".utf8) + be32(0x200) + Data(brands.utf8))

        var mvhd = be32(0) + be32(0) + be32(timescale) + be32(0)
        mvhd.append(be32(0x00010000)); mvhd.append(be16(0x0100)); mvhd.append(Data(count: 10))
        mvhd.append(matrix()); mvhd.append(Data(count: 24)); mvhd.append(be32(2))

        var tkhd = be32(0) + be32(0) + be32(1) + be32(0) + be32(0) + Data(count: 8)
        tkhd.append(be16(0)); tkhd.append(be16(0)); tkhd.append(be16(0)); tkhd.append(be16(0))
        tkhd.append(matrix()); tkhd.append(be32(UInt32(width) << 16)); tkhd.append(be32(UInt32(height) << 16))

        var mdhd = be32(0) + be32(0) + be32(timescale) + be32(0)
        mdhd.append(be16(0x55c4)); mdhd.append(be16(0))
        let hdlr = be32(0) + Data("vide".utf8) + Data(count: 12) + Data("CarWithin\0".utf8)
        let vmhd = be16(0) + be16(0) + be16(0) + be16(0)
        let url = fullBox("url ", flags: 1, body: Data())
        let dref = fullBox("dref", body: be32(1) + url)
        let dinf = box("dinf", dref)

        var visual = Data(count: 6); visual.append(be16(1)); visual.append(Data(count: 16))
        visual.append(be16(UInt16(width))); visual.append(be16(UInt16(height)))
        visual.append(be32(0x00480000)); visual.append(be32(0x00480000)); visual.append(be32(0)); visual.append(be16(1))
        visual.append(Data(count: 32)); visual.append(be16(0x0018)); visual.append(be16(0xffff))
        visual.append(box(configBox, record))
        let stsd = fullBox("stsd", body: be32(1) + box(sampleEntry, visual))
        let emptyTable = be32(0)
        let stbl = box("stbl", stsd + fullBox("stts", body: emptyTable) + fullBox("stsc", body: emptyTable)
                       + fullBox("stsz", body: be32(0) + be32(0)) + fullBox("stco", body: emptyTable))
        let minf = box("minf", fullBox("vmhd", flags: 1, body: vmhd) + dinf + stbl)
        let mdia = box("mdia", fullBox("mdhd", body: mdhd) + fullBox("hdlr", body: hdlr) + minf)
        let trak = box("trak", fullBox("tkhd", flags: 7, body: tkhd) + mdia)
        let trex = fullBox("trex", body: be32(1) + be32(1) + be32(defaultDuration) + be32(0) + be32(0))
        let moov = box("moov", fullBox("mvhd", body: mvhd) + trak + box("mvex", trex))
        return ftyp + moov
    }

    private static func matrix() -> Data {
        be32(0x00010000) + be32(0) + be32(0) + be32(0) + be32(0x00010000) + be32(0)
            + be32(0) + be32(0) + be32(0x40000000)
    }

    private static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, body: Data) -> Data {
        box(type, Data([version, UInt8(truncatingIfNeeded: flags >> 16),
                        UInt8(truncatingIfNeeded: flags >> 8), UInt8(truncatingIfNeeded: flags)]) + body)
    }

    private static func box(_ type: String, _ body: Data) -> Data {
        precondition(type.utf8.count == 4)
        return be32(UInt32(body.count + 8)) + Data(type.utf8) + body
    }

    private static func be16(_ value: UInt16) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func be32(_ value: UInt32) -> Data {
        Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    private static func be64(_ value: UInt64) -> Data {
        Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    private enum MP4Error: LocalizedError {
        case invalidFormat
        var errorDescription: String? { CWL("无法生成浏览器所需的 MP4 视频配置") }
    }
}

/// Rolling, video-only HLS for AVPlayer, AirPlay video receivers and iOS 16 Safari (which has no
/// working WebCodecs/MSE). Access stays scoped to the current session URL, and the server owns
/// all mutations on its serial queue.
final class CarPlayHLS {
    /// 1 s: Safari starts a live stream three target durations behind its end, so a small target
    /// duration is what keeps touch-to-picture latency down. A pending span longer than one
    /// target duration is dropped (the segment cadence relies on the forced ~1 s keyframes).
    private static let targetDuration = 1
    enum Event { case none, ready, keyframeNeeded }
    private struct Segment {
        let number: UInt64
        let duration: Double
        let data: Data
        /// EXT-X-MAP generation: the initialization segment this segment decodes with.
        let generation: Int
        /// True when this segment starts a new generation, so the playlist carries an
        /// EXT-X-DISCONTINUITY tag and a new EXT-X-MAP in front of it.
        let discontinuity: Bool
    }

    let id: UUID
    private let baseURL: String
    /// Initialization segment per generation. Keeping the older ones lets the published window
    /// span a parameter-set change instead of dropping segments Safari may still be fetching.
    private var initializations: [Int: Data] = [:]
    private var codecString: String?
    private var segments: [Segment] = []
    private var pending = Data()
    private var pendingFrames = 0
    private var pendingDuration: UInt64 = 0
    private var pendingGeneration = 0
    private var sequence: UInt32 = 1
    private var segmentNumber: UInt64 = 0
    private var decodeTime: UInt64 = 0
    private var requestedAt: UInt64 = 0
    private var announced = false
    private var previousArrivalUs: UInt64?
    private var formatGeneration = 0
    /// EXT-X-DISCONTINUITY tags that have slid out of the window (EXT-X-DISCONTINUITY-SEQUENCE).
    private var removedDiscontinuities = 0

    init(id: UUID) {
        self.id = id
        baseURL = "/airplay/\(id.uuidString)"
    }

    func append(sample: Data, keyframe: Bool, format: FragmentedMP4.Format, arrivalUs: UInt64) -> Event {
        if initializations[formatGeneration] != format.initializationSegment {
            let previousCodec = codecString
            if previousCodec != nil && previousCodec != format.codecString {
                // Another codec cannot share a playlist with the old segments: publish a new one.
                // The page sees the gap (master playlist 404) and reloads the stream.
                segments.removeAll(); announced = false; removedDiscontinuities = 0
            } else if previousCodec != nil {
                // Same codec, new SPS/PPS (for example a resolution change). Keep the already
                // published segments and mark the boundary with a discontinuity. Clearing them
                // made the live playlist answer 404 and froze Safari on its last picture.
                formatGeneration += 1
            }
            discardPending()
            initializations[formatGeneration] = format.initializationSegment
            codecString = format.codecString
            previousArrivalUs = nil
        }
        if keyframe, pendingFrames > 0 {
            segments.append(Segment(number: segmentNumber,
                duration: Double(pendingDuration) / Double(format.timescale), data: pending,
                generation: pendingGeneration,
                discontinuity: segments.last.map { $0.generation != pendingGeneration } ?? false))
            segmentNumber += 1
            while segments.count > 12 || segments.reduce(0, { $0 + $1.data.count }) > 32 * 1024 * 1024 {
                if segments.removeFirst().discontinuity { removedDiscontinuities += 1 }
            }
            pending = Data(); pendingFrames = 0; pendingDuration = 0
        }
        if keyframe || pendingFrames > 0 {
            // CarPlay is variable-rate (especially on static screens). Counting every
            // sample as 1/maxFPS compresses real time and drains a live player's buffer.
            let elapsedUs = previousArrivalUs.flatMap { arrivalUs >= $0 ? arrivalUs - $0 : nil }
            let duration = elapsedUs.map {
                UInt32(max(1, min(Double(format.timescale) * 3,
                    (Double($0) * Double(format.timescale) / 1_000_000).rounded())))
            } ?? format.sampleDuration
            previousArrivalUs = arrivalUs
            let fragment = FragmentedMP4.fragment(sequence: sequence, decodeTime: decodeTime,
                duration: duration, accessUnit: sample, keyframe: keyframe)
            pending.append(fragment); pendingFrames += 1
            if pendingFrames == 1 { pendingGeneration = formatGeneration }
            sequence &+= 1
            pendingDuration += UInt64(duration)
            decodeTime += UInt64(duration)
            if pending.count > 8 * 1024 * 1024 || pendingDuration > UInt64(Self.targetDuration) * UInt64(format.timescale) {
                discardPending()
            }
        }
        if segments.count >= 3, !announced {
            announced = true
            return .ready
        }
        let duration = Double(pendingDuration) / Double(format.timescale)
        if (duration >= 1 || pendingFrames == 0), arrivalUs - requestedAt >= 1_000_000 {
            requestedAt = arrivalUs
            return .keyframeNeeded
        }
        return .none
    }

    private func discardPending() {
        decodeTime -= pendingDuration
        pending = Data(); pendingFrames = 0; pendingDuration = 0
    }

    func resource(at path: String) -> (type: String, body: Data)? {
        let prefix = "/airplay/\(id.uuidString)/"
        guard path.hasPrefix(prefix) else { return nil }
        let tail = path.dropFirst(prefix.count)
        // Like before, the master playlist only exists once a playable window is published, so a
        // player never starts on a variant playlist that would answer 404.
        if tail == "master.m3u8", announced, let codecString {
            let bandwidth = segments.map { Int(ceil(Double($0.data.count * 8) / $0.duration)) }.max() ?? 0
            let text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-STREAM-INF:BANDWIDTH=\(max(20_000_000, bandwidth)),CODECS=\"\(codecString)\"\n\(baseURL)/index.m3u8\n"
            return ("application/vnd.apple.mpegurl", Data(text.utf8))
        }
        if tail == "index.m3u8", let first = segments.first {
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-TARGETDURATION:\(Self.targetDuration)\n"
            text += "#EXT-X-MEDIA-SEQUENCE:\(first.number)\n"
            if removedDiscontinuities > 0 || segments.contains(where: \.discontinuity) {
                text += "#EXT-X-DISCONTINUITY-SEQUENCE:\(removedDiscontinuities)\n"
            }
            var mapped: Int?
            for segment in segments {
                if segment.discontinuity { text += "#EXT-X-DISCONTINUITY\n" }
                if mapped != segment.generation {
                    mapped = segment.generation
                    text += "#EXT-X-MAP:URI=\"\(baseURL)/init-\(segment.generation).mp4\"\n"
                }
                text += String(format: "#EXTINF:%.3f,\n", locale: Locale(identifier: "en_US_POSIX"), segment.duration)
                text += "\(baseURL)/\(segment.number).m4s\n"
            }
            return ("application/vnd.apple.mpegurl", Data(text.utf8))
        }
        if tail.hasPrefix("init-"), tail.hasSuffix(".mp4"), let generation = Int(tail.dropFirst(5).dropLast(4)),
           let initialization = initializations[generation] { return ("video/mp4", initialization) }
        if tail.hasSuffix(".m4s"), let number = UInt64(tail.dropLast(4)),
           let segment = segments.first(where: { $0.number == number }) {
            return ("video/iso.segment", segment.data)
        }
        return nil
    }
}
