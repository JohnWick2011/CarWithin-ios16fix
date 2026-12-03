import Foundation
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var listenerDiagnosticID = UUID()
    private var pathMonitor: NWPathMonitor?
    private var connections: [UUID: NWConnection] = [:]
    // Independent control-plane watchdog: distinguishes a silent iPhone from a blocked RTSP queue.
    private let watchdogQueue = DispatchQueue(label: "TDSCarKit.control-watchdog")
    private var watchdog: DispatchSourceTimer?
    private let watchdogLock = NSLock()
    private var lastControlMicros: UInt64 = 0
    private var queueAliveMicros: UInt64 = 0
    private var watchdogActive = false
    private var controlCount = 0
    private var silenceWarned = false
    private var silenceRestartAsked = false
    private var queueBlockedWarnedAt: UInt64 = 0
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }
    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = TailingPerformanceDiagnostics.cpuTime()
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，本机队列 %d，主线程排队/处理最大 %.1f/%.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000, localInFlight,
            diagnosticMainDelay * 1000, diagnosticMainWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private var generation = UUID()
    private var usesKoveVideoLifecycle = false
    private var airPlayIdentity: AirPlayCredentials?
    private let videoOutput = VideoOutputServer()
    private let carLife = CarLifeOutput()
    private let zeeho = ZeehoOutput()
    private let zeeho62 = Zeeho62Legacy.ZeehoOutput()
    var onZeehoState: ((String) -> Void)?
    private let ninebot = NinebotOutput()
    var onNinebotState: ((String) -> Void)?
    var onMotorcycleState: ((String) -> Void)?
    private let motorcycle = MotorcycleOutput(name: "motorcycle")
    private let kove24 = KoveOutput()
    private let koveVideoSource = KoveVideoSourceLease()
    private let motorcyclePXC = CfmotoOutput(name: "motorcycle-pxc")
    private let cfmoto5 = CfmotoOutput(name: "cfmoto5")
    private let cfmoto62 = CfmotoOutput(name: "cfmoto62")
    var onCfmotoState: ((String) -> Void)?
    private let tailing = TailingOutput()
    var onTailingState: ((String) -> Void)?
    private let zxmoto = ZxMotoOutput()
    var onZxMotoState: ((String) -> Void)?
    private lazy var carLink = CarLinkRelay(queue: queue)
    var onCarLifeState: ((String) -> Void)?
    var onCarLinkState: ((String) -> Void)?
    /// Main thread: the primary browser's screen changed.
    var onBrowserDisplay: ((BrowserDisplay?, UUID?) -> Void)?
    /// Main thread: a browser keeps hitching.
    var onBrowserStruggling: ((String, String) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    /// Fires only after the _airplay._tcp Bonjour record has actually been registered.
    var onAirPlayServiceRegistered: (() -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onControlSilent: (() -> Void)?
    var onSessionTornDown: (() -> Void)?
    var onVerifiedNoAuth: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onAirPlayReady: ((UUID) -> Void)?
    var onVideoOutputState: ((String) -> Void)?
    var onFailure: (() -> Void)?

    /// BMS updates are serialized with output startup; CoreGraphics images are
    /// immutable and reused by the instrument encoder until the next update.
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        queue.async { [weak self] in
            guard let self else { return }
            self.ninebot.setBMSOverlay(image, configuration: configuration)
            self.zeeho.setBMSOverlay(image, configuration: configuration)
            self.zeeho62.setBMSOverlay(image, configuration: configuration)
        }
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true,
               preferredViewer: UUID? = nil) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.startWatchdog()
            self.usesKoveVideoLifecycle = configuration.motorcycleProfile?.transport == .kove450RRH264
            self.videoOutput.onLog = { [weak self] in self?.log($0) }
            self.videoOutput.onAirPlayReady = { [weak self] id in
                DispatchQueue.main.async { [weak self] in self?.onAirPlayReady?(id) }
            }
            self.videoOutput.onState = { [weak self] in self?.onVideoOutputState?($0) }
            self.videoOutput.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
            self.displaySize = (configuration.width, configuration.height)
            self.videoOutput.onTouches = { [weak self] source, points in self?.touches(source: source, points) }
            self.videoOutput.onControl = { [weak self] in self?.press($0) }
            self.videoOutput.onDisplay = { [weak self] display, viewerID in
                DispatchQueue.main.async { self?.onBrowserDisplay?(display, viewerID) }
            }
            self.videoOutput.onStruggling = { [weak self] peer, reason in DispatchQueue.main.async { self?.onBrowserStruggling?(peer, reason) } }
            if let target = configuration.zeehoAddress {
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                if configuration.zeehoProfile == .zeeho62 {
                    let legacyPhone = Zeeho62Legacy.TailingPhoneInfo(package: phone.package, versionCode: phone.versionCode,
                        model: phone.model, systemVersion: phone.systemVersion, width: phone.width, height: phone.height, rotation: phone.rotation)
                    self.zeeho62.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target, phone: legacyPhone,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "极核 6.2 寸解码恢复") })
                } else {
                    self.zeeho.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target,
                        profile: configuration.zeehoProfile, frameRate: configuration.zeehoFrameRate,
                        qianjiang: configuration.zeehoQianjiang,
                        bitrateOverride: configuration.zeehoBitrate.bitsPerSecond,
                        encodeProfile: configuration.zeehoEncodeProfile,
                        videoMode: configuration.zeehoVideoMode,
                        sourceSize: InstrumentFrameSize(width: configuration.width, height: configuration.height), phone: phone,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) })
                }
            }
            if let profile = configuration.cfmotoProfile,
               let target = configuration.cfmotoAddress.flatMap({ $0.isEmpty ? nil : $0 })
                   ?? PxcConnection.gateway(for: configuration.address) {
                let output = profile == .sixInch ? self.cfmoto62 : self.cfmoto5
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                output.start(localAddress: configuration.address, targetAddress: target, phone: phone, profile: profile,
                             onState: { [weak self] in self?.onCfmotoState?($0) },
                             onLog: { [weak self] in self?.log($0) },
                             requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "春风解码恢复") },
                             onGiveUp: { [weak self] in
                                 self?.queue.async { [weak self] in self?.fail("春风仪表持续连接失败超过 3 分钟，已停止 CarPlay") }
                             })
            }
            if let profile = configuration.motorcycleProfile {
                let address = configuration.motorcycleAddress ?? ""
                let state: (String) -> Void = { [weak self] in self?.onMotorcycleState?($0) }
                let log: (String) -> Void = { [weak self] in self?.log($0) }
                let keyframe: () -> Void = { [weak self] in self?.requestKeyFrame(reason: "摩托车仪表解码恢复") }
                if profile.transport == .kove24 {
                    self.kove24.start(localAddress: configuration.address, profile: Kove800XProfile(topPadding: 110),
                        onState: state, onLog: log, onControl: { [weak self] control in
                            self?.queue.async { [weak self] in self?.press(control) }
                        }, requestKeyframe: keyframe)
                } else if profile.transport == .easyConn {
                    let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                        versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                        model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                        width: configuration.width, height: configuration.height, rotation: 1)
                    let generation = self.generation
                    let onGiveUp: (() -> Void)? = profile == .ns150la ? { [weak self] in
                        self?.queue.async { [weak self] in
                            guard let self, self.generation == generation else { return }
                            self.fail("NS150LA 仪表持续连接失败超过 3 分钟，已停止 CarPlay")
                        }
                    } : nil
                    self.motorcyclePXC.start(localAddress: configuration.address, targetAddress: address, phone: phone,
                        profile: profile.pxcProfile, onState: state, onLog: log, requestKeyframe: keyframe, onGiveUp: onGiveUp)
                } else if profile.transport == .kove450RRH264 {
                    // Connect this push sender only when an authenticated video source exists.
                    let token = self.koveVideoSource.currentRevision
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.koveVideoSource.isCurrent(token) else { return }
                        self.onMotorcycleState?(CWL("等待 CarPlay 视频源连接…"))
                    }
                } else {
                    let target = address.isEmpty ? (PxcConnection.gateway(for: configuration.address) ?? profile.defaultAddress) : address
                    self.motorcycle.start(localAddress: configuration.address, targetAddress: target,
                        device: configuration.motorcycleBluetoothID, profile: profile,
                        eryaVideoPort: configuration.eryaVideoPort, eryaControlPort: configuration.eryaControlPort,
                        onState: state, onLog: log, requestKeyframe: keyframe)
                }
            }
            if let target = configuration.ninebotAddress {
                self.ninebot.start(localAddress: configuration.address, targetAddress: target, mode: configuration.ninebotMode,
                    onState: { [weak self] in self?.onNinebotState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("九号解码恢复")) })
            }
            if let target = configuration.tailingAddress {
                self.tailing.onLog = { [weak self] in self?.log($0) }
                self.tailing.onState = { [weak self] in self?.onTailingState?($0) }
                self.tailing.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: CWL("台铃解码恢复")) }
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                self.tailing.start(localAddress: configuration.address, targetAddress: target, phone: phone)
            }
            if let target = configuration.zxmotoAddress, !target.isEmpty {
                self.zxmoto.start(localAddress: configuration.address, targetAddress: target,
                    port: configuration.zxmotoPort, sourceWidth: configuration.width,
                    sourceHeight: configuration.height,
                    onState: { [weak self] in self?.onZxMotoState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("ZxMoto 解码恢复")) })
            }
            if configuration.carLifeEnabled {
                self.carLife.onLog = { [weak self] in self?.log($0) }
                self.carLife.onState = { [weak self] in self?.onCarLifeState?($0) }
                self.carLife.onTouches = { [weak self] in self?.touches(source: "carlife", $0) }
                self.carLife.onControl = { [weak self] in self?.press($0) }
                self.carLife.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
                self.carLife.start(targetAddress: configuration.carLifeAddress, width: configuration.width,
                                   height: configuration.height, fps: configuration.maxFPS)
            }
            if let address = configuration.carLinkRelayAddress {
                self.carLink.onState = { [weak self] status in
                    self?.log(status)
                    DispatchQueue.main.async { [weak self] in self?.onCarLinkState?(status) }
                }
                self.carLink.onTouches = { [weak self] in self?.touches(source: "carlink-relay", $0) }
                self.carLink.onControl = { [weak self] in self?.press($0) }
                self.carLink.onKeyframe = { [weak self] in self?.requestKeyFrame(reason: CWL("CarLink 中继")) }
                self.carLink.start(host: address, port: ReceiverConfiguration.carLinkRelayPort, fps: configuration.maxFPS)
            }
            if let port = configuration.videoOutputPort {
                self.videoOutput.start(port: port, securePort: configuration.secureVideoOutputPort,
                                       width: configuration.width, height: configuration.height, fps: configuration.maxFPS,
                                       performance: configuration.browserPerformance, showTouches: configuration.showTouches,
                                       preferredViewer: preferredViewer, browserAudio: configuration.browserAudio,
                                       airPlayStreamID: configuration.airPlayStreamID, airPlayAddress: configuration.address)
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.generation == generation else { return }
            let interfaces = path.availableInterfaces.map { $0.name }.joined(separator: ", ")
            self.log(CWL("RTSP 网络路径更新：状态 {1}，IPv4 {2}，IPv6 {3}，接口 {4}", [
                String(describing: path.status), String(describing: path.supportsIPv4),
                String(describing: path.supportsIPv6), interfaces.isEmpty ? "无" : interfaces]))
        }
        pathMonitor = monitor
        monitor.start(queue: queue)
        do {
            let listenerID = UUID()
            listenerDiagnosticID = listenerID
            log(CWL("RTSP 监听器创建：诊断 ID {1}，目标端口 {2}，接收代次 {3}",
                [String(listenerID.uuidString.prefix(8)), port.map(String.init) ?? "自动分配", String(generation.uuidString.prefix(8))]))
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in
                    self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)]))
                    // Do not start iAP2 / answer 0x4301 until iOS can resolve the RTSP service.
                    guard String(describing: change).lowercased().hasPrefix("add") else { return }
                    DispatchQueue.main.async { [weak self] in self?.onAirPlayServiceRegistered?() }
                }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    let advertiseDiscovery = self.airPlayIdentity != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        onReady?(actualPort)
                    }
                case .waiting(let error):
                    self.log(CWL("RTSP 监听器等待网络条件：{1}", [String(describing: error.localizedDescription)]))
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else { self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)])) }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate else {
                    connection.cancel(); return
                }
                guard self.connections.count < 8 else {
                    self.log(CWL("拒绝新的 RTSP TCP 连接：当前连接数已达上限（8）；远端 {1}",
                        [String(describing: connection.endpoint)]))
                    connection.cancel(); return
                }
                let acceptedAt = ProcessInfo.processInfo.systemUptime
                let id = UUID(); self.connections[id] = connection
                self.log(CWL("RTSP TCP 已被监听器接受：监听器 {1}，连接 {2}，远端 {3}，当前连接数 {4}",
                    [String(listenerID.uuidString.prefix(8)), String(id.uuidString.prefix(8)),
                     String(describing: connection.endpoint), String(self.connections.count)]))
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    guard !self.usesKoveVideoLifecycle || (self.connections[id] === connection && self.sessions[id] === state) else { return }
                    switch update {
                    case .ready:
                        let elapsed = (ProcessInfo.processInfo.systemUptime - acceptedAt) * 1000
                        self.log(CWL("RTSP 控制 TCP 已就绪：监听器 {1}，连接 {2}，远端 {3}，接受后耗时 {4} ms",
                            [String(listenerID.uuidString.prefix(8)), String(id.uuidString.prefix(8)),
                             String(describing: state.peerAddress), String(Int(elapsed))]))
                        state.countedInWatchdog = true
                        self.markControlOpened()
                        RTSPTrace.shared.beginSession(state.peerAddress.isEmpty ? "未知来源" : state.peerAddress)
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .waiting(let error):
                        self.log(CWL("RTSP TCP 连接等待网络条件：监听器 {1}，连接 {2}，远端 {3}：{4}",
                            [String(listenerID.uuidString.prefix(8)), String(id.uuidString.prefix(8)),
                             String(describing: state.peerAddress), String(describing: error.localizedDescription)]))
                    case .failed(let error):
                        self.log(CWL("RTSP 控制 TCP 失败：监听器 {1}，连接 {2}，远端 {3}：{4}",
                            [String(listenerID.uuidString.prefix(8)), String(id.uuidString.prefix(8)),
                             String(describing: state.peerAddress), String(describing: error.localizedDescription)]))
                        self.releaseControl(state)
                        self.reportVerifiedNoAuthIfNeeded(id: id, state: state)
                        if self.usesKoveVideoLifecycle { self.closeMediaSession(id: id, state: state) }
                        else { state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id) }
                    case .cancelled:
                        self.log(CWL("RTSP 控制 TCP 已关闭：监听器 {1}，连接 {2}，远端 {3}",
                            [String(listenerID.uuidString.prefix(8)), String(id.uuidString.prefix(8)), String(describing: state.peerAddress)]))
                        self.releaseControl(state)
                        self.reportVerifiedNoAuthIfNeeded(id: id, state: state)
                        if self.usesKoveVideoLifecycle { self.closeMediaSession(id: id, state: state) }
                        else { state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id) }
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }
    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { self?.log(CWL("CarPlay 尚未连接，无法发送「{1}」", [String(describing: control.title)])); return }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            }
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendKeyFrameRequest()
    }
    private func sendKeyFrameRequest(to previous: CarPlayMediaSession? = nil) {
        guard usesKoveVideoLifecycle else { sendLegacyKeyFrameRequest(); return }
        guard let request = keyframeWantedSince else { return }
        let source = koveVideoSource.currentSource
        let available = sessions.values.compactMap(\.media).filter {
            $0.hasEventChannel && (source == nil || $0.videoSourceID == source)
        }
        // A browser can request an IDR before video SETUP. Prefer a live screen once
        // available; a scheduled retry belongs only to the original RTSP session.
        guard let media = previous ?? available.first(where: \.videoSourceActive) ?? available.first,
              available.contains(where: { $0 === media }) else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation, screenID = media.videoSourceID
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak media] in
            guard let self, let media, media.videoSourceID == screenID,
                  self.generation == run, self.keyframeWantedSince == request,
                  self.koveVideoSource.currentSource == source else { return }
            self.sendKeyFrameRequest(to: media)
        }
    }
    private func sendLegacyKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendLegacyKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    private func stopOnQueue() {
        if listener != nil || !connections.isEmpty {
            log(CWL("停止 RTSP 网络服务：监听器 {1}，活动 TCP 连接 {2}，RTSP 会话 {3}",
                [String(listenerDiagnosticID.uuidString.prefix(8)), String(connections.count), String(sessions.count)]))
        }
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        generation = UUID(); listener?.cancel(); listener = nil
        pathMonitor?.cancel(); pathMonitor = nil
        videoOutput.stop()
        carLife.stop()
        zeeho.stop()
        zeeho62.stop()
        ninebot.stop()
        kove24.stop()
        koveVideoSource.invalidate()
        motorcycle.stop()
        motorcyclePXC.stop()
        cfmoto5.stop()
        cfmoto62.stop()
        tailing.stop()
        zxmoto.stop()
        carLink.stop()
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        stopWatchdog()
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        let verifiedStreams = CarPlayMediaSession.VerifiedMediaStreams()
        var parser = RTSPParser()
        var authenticated = false
        var verifiedNoAuthReported = false
        var countedInWatchdog = false
        var teardownReported = false
        var encryptedReceiveCallbacks = 0
        var encryptedReceiveBytes = 0
        var decryptedControlBytes = 0
        var encryptedControlRequests = 0
        // A peer may close its TCP write side in the same receive callback that
        // delivers the final RTSP request. Do not tear down the connection until
        // every response queued for that callback has completed sending.
        var pendingResponseSends = 0
        var receiveCompleted = false
        var receiveFinished = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        var videoAccessUnits = 0
        var videoBytes = 0
        var firstVideoKeyframeLogged = false
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            guard !self.usesKoveVideoLifecycle || (self.connections[id] === connection && self.sessions[id] === state) else { return }
            do {
                if let data, !data.isEmpty {
                    self.markControlActivity()
                    var input = data
                    if state.cipher != nil {
                        state.encryptedReceiveCallbacks += 1
                        state.encryptedReceiveBytes += data.count
                    }
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        if state.cipher != nil { state.decryptedControlBytes += plaintext.count }
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else {
                            if state.cipher != nil && !plaintext.isEmpty {
                                self.log(CWL("加密控制数据已解密，但尚未组成完整 RTSP 请求：本次明文 {1} 字节",
                                    [String(plaintext.count)]))
                            }
                            break
                        }
                        if state.cipher != nil { state.encryptedControlRequests += 1 }
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, id: id, state: state, configuration: configuration, identity: identity)
                        RTSPTrace.shared.record(request: request, response: response)
                        let encoded = response.encoded(for: request)
                        if request.target == "/pair-verify", response.body == Data([0x06, 0x01, 0x04]) {
                            let headerEnd = encoded.range(of: Data("\r\n\r\n".utf8))?.upperBound ?? encoded.endIndex
                            let responseHeaders = String(data: encoded.prefix(upTo: headerEnd), encoding: .utf8) ?? "<header decode failed>"
                            let bodyHex = response.body.map { String(format: "%02x", $0) }.joined()
                            log(CWL("Pair-Verify M4 实际发送内容：PD={1}，User-Agent={2}；响应头=[{3}]；响应体={4}",
                                [request.headers["x-apple-pd"] ?? "absent",
                                 request.headers["user-agent"] ?? "absent",
                                 responseHeaders.replacingOccurrences(of: "\r\n", with: " | "),
                                 bodyHex]))
                        }
                        let responseWasEncrypted = state.cipher != nil
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        if responseWasEncrypted {
                            self.log(CWL("加密控制响应已排队：{1} 字节（RTSP 明文 {2} 字节）",
                                [String(wire.count), String(encoded.count)]))
                        }
                        state.pendingResponseSends += 1
                        let responseTarget = request.target
                        let responseSequence = request.headers["cseq"] ?? "-"
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            guard let self else { connection.cancel(); return }
                            state.pendingResponseSends = max(0, state.pendingResponseSends - 1)
                            if let error {
                                self.log(CWL("RTSP 响应发送失败（{1}，CSeq {2}）：{3}",
                                    [String(describing: responseTarget), String(describing: responseSequence),
                                     String(describing: error.localizedDescription)]))
                                state.receiveCompleted = true
                                connection.cancel()
                            } else {
                                self.log(CWL("RTSP 响应发送完成（{1}，CSeq {2}）",
                                    [String(describing: responseTarget), String(describing: responseSequence)]))
                            }
                            self.finishReceiveWhenDrained(connection, id: id, state: state)
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                        }
                    }
                }
                if complete || error != nil {
                    state.receiveCompleted = true
                    if let error {
                        self.log(CWL("控制连接接收结束：{1}", [String(describing: error.localizedDescription)]))
                    } else {
                        self.log("控制连接收到 TCP EOF")
                    }
                    if state.cipher != nil {
                        self.log(CWL("Pair-Verify 后连接结束诊断：加密输入回调 {1} 次、原始 {2} 字节、解密 {3} 字节、加密 RTSP 请求 {4} 个、auth-setup {5}、SETUP {6}",
                            [String(state.encryptedReceiveCallbacks), String(state.encryptedReceiveBytes),
                             String(state.decryptedControlBytes), String(state.encryptedControlRequests),
                             state.authenticated ? CWL("已收到") : CWL("未收到"),
                             state.media == nil ? CWL("未收到") : CWL("已收到")]))
                    }
                    if state.pendingResponseSends > 0 {
                        self.log(CWL("等待 {1} 个 RTSP 响应发送完成后再关闭控制连接",
                            [String(describing: state.pendingResponseSends)]))
                    }
                    self.finishReceiveWhenDrained(connection, id: id, state: state)
                }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)]))
                state.receiveCompleted = true
                self.finishReceiveWhenDrained(connection, id: id, state: state)
            }
        }
    }
    private func finishReceiveWhenDrained(_ connection: NWConnection, id: UUID, state: SessionState) {
        guard state.receiveCompleted, state.pendingResponseSends == 0, !state.receiveFinished else { return }
        finishReceive(connection, id: id, state: state)
    }
    private func finishReceive(_ connection: NWConnection, id: UUID, state: SessionState) {
        guard !state.receiveFinished else { return }
        state.receiveFinished = true
        releaseControl(state)
        reportVerifiedNoAuthIfNeeded(id: id, state: state)
        if usesKoveVideoLifecycle { closeMediaSession(id: id, state: state); connection.cancel() }
        else {
            connection.cancel()
            connections.removeValue(forKey: id)
            sessions.removeValue(forKey: id)
        }
    }

    private func reportVerifiedNoAuthIfNeeded(id: UUID, state: SessionState) {
        guard connections[id] != nil, state.cipher != nil,
              !state.authenticated, !state.verifiedNoAuthReported else { return }
        state.verifiedNoAuthReported = true
        log(CWL("诊断：Pair-Verify 已通过，但连接结束前未收到 /auth-setup；保留现有 AirPlay 身份，不自动清除配对记录"))
        DispatchQueue.main.async { [weak self] in self?.onVerifiedNoAuth?() }
    }
    private func closeMediaSession(id: UUID, state: SessionState) {
        // Stop on the actual terminal receive event, even if NWConnection's later
        // state callback no longer has a live weak connection reference.
        guard sessions[id] === state else { return }
        state.media?.stop(); state.media = nil
        sessions.removeValue(forKey: id); connections.removeValue(forKey: id)
    }
    private func respond(_ request: RTSPRequest, id: UUID, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled,
                                                hevc: CarPlayInfo.effectiveCodec(configuration.videoCodec) == .h265 && !CarPlayInfo.omitHEVCInfo,
                                                verifiedStreams: usesKoveVideoLifecycle ? state.verifiedStreams : nil)
                media.onLog = { [weak self] in self?.log($0) }
                if configuration.motorcycleProfile?.transport == .kove450RRH264 {
                    let run = generation
                    media.onVideoSourceState = { [weak self, weak media, weak state] source, active in
                        guard let self, let media, let state, self.generation == run, state.media === media else { return }
                        if active {
                            self.keyframeWantedSince = nil; self.keyframeLastSent = nil
                            let token = self.koveVideoSource.begin(source)
                            let address = configuration.motorcycleAddress ?? ""
                            let target = address.isEmpty ? MotorcycleProfile.kove450RRManIsland2.defaultAddress : address
                            self.motorcycle.start(localAddress: configuration.address, targetAddress: target,
                                device: nil, profile: .kove450RRManIsland2,
                                eryaVideoPort: configuration.eryaVideoPort, eryaControlPort: configuration.eryaControlPort,
                                onState: { [weak self] message in
                                    guard let self, self.koveVideoSource.isCurrent(token) else { return }
                                    self.onMotorcycleState?(message)
                                }, onLog: { [weak self] in self?.log($0) },
                                requestKeyframe: { [weak self] in
                                    self?.queue.async { [weak self] in
                                        guard let self, self.koveVideoSource.isCurrent(token) else { return }
                                        self.requestKeyFrameOnQueue(reason: "KOVE450RR source recovery")
                                    }
                                })
                        } else if let token = self.koveVideoSource.end(source) {
                            self.keyframeWantedSince = nil; self.keyframeLastSent = nil
                            self.motorcycle.stop()
                            self.log("KOVE450RR source video ended; closed cluster sockets and discarded cached picture")
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.koveVideoSource.isCurrent(token) else { return }
                                self.onMotorcycleState?(CWL("CarPlay 视频源已断开，等待重新连接。"))
                            }
                        }
                    }
                }
                if configuration.browserAudio {
                    media.onBrowserAudio = { [weak self] stream, buffer, stamp in
                        self?.videoOutput.appendAudio(buffer, stream: stream, stamp: stamp)
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                media.onVideo = { [weak self, weak media, weak state] data, codec in
                    guard let self, let media, !self.usesKoveVideoLifecycle || state?.media === media else { return }
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if let state {
                        state.videoAccessUnits += 1
                        state.videoBytes += data.count
                        if state.videoAccessUnits == 1 {
                            self.log(CWL("CarPlay 首个视频访问单元已收到：{1}，{2} 字节", [codec.displayName, String(data.count)]))
                        }
                        if keyframe && !state.firstVideoKeyframeLogged {
                            state.firstVideoKeyframeLogged = true
                            self.log(CWL("CarPlay 首个关键帧已收到：{1}，累计 {2} 个访问单元 / {3} 字节", [
                                codec.displayName, String(state.videoAccessUnits), String(state.videoBytes)]))
                        }
                    }
                    if keyframe, self.koveVideoSource.currentSource == nil || self.koveVideoSource.accepts(media.videoSourceID) {
                        self.keyframeArrived()
                    }
                    self.videoOutput.append(data, codec: codec)
                    if configuration.zeehoAddress != nil {
                        if configuration.zeehoProfile == .zeeho62 { self.zeeho62.append(data, codec: codec, keyframe: keyframe) }
                        else { self.zeeho.append(data, codec: codec, keyframe: keyframe) }
                    }
                    if configuration.ninebotAddress != nil { self.ninebot.append(data, codec: codec, keyframe: keyframe) }
                    if let profile = configuration.motorcycleProfile {
                        if profile.transport == .kove24 { self.kove24.append(data, codec: codec, keyframe: keyframe) }
                        else if profile.transport == .easyConn { self.motorcyclePXC.append(data, codec: codec, keyframe: keyframe) }
                        else if profile.transport != .kove450RRH264 || self.koveVideoSource.accepts(media.videoSourceID) {
                            self.motorcycle.append(data, codec: codec, keyframe: keyframe)
                        }
                    }
                    if let cfmoto = configuration.cfmotoProfile {
                        let output = cfmoto == .sixInch ? self.cfmoto62 : self.cfmoto5
                        output.append(data, codec: codec, keyframe: keyframe)
                    }
                    if configuration.tailingAddress != nil { self.tailing.append(data, codec: codec) }
                    if configuration.zxmotoAddress != nil { self.zxmoto.append(data, codec: codec, keyframe: keyframe) }
                    if configuration.carLifeEnabled { self.carLife.append(data, codec: codec) }
                    if configuration.carLinkRelayAddress != nil { self.carLink.append(data, codec: codec) }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        #if DEBUG
                        let mainStarted = ProcessInfo.processInfo.systemUptime
                        #endif
                        self?.onVideo?(data, codec)
                        #if DEBUG
                        let mainElapsed = ProcessInfo.processInfo.systemUptime - mainStarted
                        #endif
                        self?.queue.async { [weak self] in
                            if let self {
                                self.localInFlight = max(0, self.localInFlight - 1)
                                #if DEBUG
                                self.diagnosticMainDelay = max(self.diagnosticMainDelay, mainStarted - diagnosticArrival)
                                self.diagnosticMainWork = max(self.diagnosticMainWork, mainElapsed)
                                #endif
                            }
                        }
                    }
                }
                state.media = media
            }
            do {
                let setupBody = try state.media!.setup(request.body)
                log(CWL("CarPlay SETUP 已完成，媒体协商响应 {1} 字节", [String(setupBody.count)]))
                return RTSPResponse(body: setupBody, contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                log(refusal == .reusedID ? "CarPlay screen: retired stream ID; a fresh video SETUP is required"
                                         : "CarPlay screen: stream ID history full; a new verified control session is required")
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频；{1}", [state.media?.timingDiagnosticSummary ?? "时钟同步状态不可用"]))
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/octet-stream")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            let responseBody = try verify.handle(request.body)
            let requestFields = try TLV8.decode(request.body)
            let responseFields = try TLV8.decode(responseBody)
            let requestState = requestFields[6]?.first ?? 0
            let responseState = responseFields[6]?.first ?? 0
            let responseHex = responseBody.map { String(format: "%02x", $0) }.joined()
            let cseq = request.headers["cseq"] ?? "-"
            let hkp = request.headers["x-apple-hkp"] ?? "absent"
            let requestType = request.headers["content-type"] ?? "absent"
            log(CWL("Pair-Verify M{1} 响应诊断：请求状态={2}，响应状态={3}，响应TLV={4}，CSeq={5}，HKP={6}，请求类型={7}，RTSP={8}",
                [String(responseState), String(requestState), String(responseState), responseHex,
                 cseq, hkp, requestType, request.version]))
            return RTSPResponse(body: responseBody, contentType: "application/octet-stream")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            let displays = info["displays"] as? [[String: Any]] ?? []
            let displayTypes = displays.compactMap { ($0["type"] as? NSNumber)?.intValue }
            let displaySizes = displays.map { display in
                "\((display["widthPixels"] as? NSNumber)?.intValue ?? 0)x\((display["heightPixels"] as? NSNumber)?.intValue ?? 0)"
            }
            let viewAreaSummaries = displays.map { display -> String in
                let areas = display["viewAreas"] as? [[String: Any]] ?? []
                let rects = areas.map { area -> String in
                    let safe = area["safeArea"] as? [String: Any] ?? [:]
                    return "view=\((area["originXPixels"] as? NSNumber)?.intValue ?? 0),\((area["originYPixels"] as? NSNumber)?.intValue ?? 0) \((area["widthPixels"] as? NSNumber)?.intValue ?? 0)x\((area["heightPixels"] as? NSNumber)?.intValue ?? 0); safe=\((safe["originXPixels"] as? NSNumber)?.intValue ?? 0),\((safe["originYPixels"] as? NSNumber)?.intValue ?? 0) \((safe["widthPixels"] as? NSNumber)?.intValue ?? 0)x\((safe["heightPixels"] as? NSNumber)?.intValue ?? 0)"
                }
                return "initial=\(display["initialViewArea"] ?? "missing"), areas=[\(rects.joined(separator: " | "))]"
            }
            log(CWL("响应 /info：显示器数量={1}，类型={2}，尺寸={3}，hevcInfo={4}，modes={5}",
                [String(describing: displays.count), String(describing: displayTypes),
                 String(describing: displaySizes), String(describing: info["hevcInfo"] != nil),
                 String(describing: (info["modes"] as? [String: Any])?.keys.sorted() ?? [])]))
            log(CWL("/info 主屏 viewAreas 诊断：{1}", [viewAreaSummaries.joined(separator: "; ")]))
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            let hadVideo = state.media?.hasVideoStarted ?? false
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
                if !state.teardownReported {
                    state.teardownReported = true
                    if hadVideo {
                        log("画面此前已出过，按用户结束会话处理，不自动重连")
                    } else {
                        // A freshly paired iPhone may briefly tear down an empty
                        // media session while it refreshes CarPlay discovery. Do
                        // not rebuild the whole accessory immediately: allow a
                        // follow-up SETUP on this same RTSP control connection.
                        self.queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                            guard let self,
                                  self.sessions[id] === state,
                                  self.connections[id] != nil,
                                  state.media == nil,
                                  !state.receiveFinished else { return }
                            self.log("CarPlay TEARDOWN 后 5 秒仍未重新建立媒体流，通知上层处理")
                            DispatchQueue.main.async { [weak self] in self?.onSessionTornDown?() }
                        }
                    }
                }
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    // MARK: - Control-plane silence watchdog

    private func markControlOpened() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        controlCount += 1
        lastControlMicros = now
        silenceWarned = false
        silenceRestartAsked = false
        watchdogLock.unlock()
    }

    private func releaseControl(_ state: SessionState) {
        guard state.countedInWatchdog else { return }
        state.countedInWatchdog = false
        watchdogLock.lock()
        controlCount = max(0, controlCount - 1)
        if controlCount == 0 { lastControlMicros = 0 }
        watchdogLock.unlock()
    }

    private func markControlActivity() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        lastControlMicros = now
        silenceWarned = false
        silenceRestartAsked = false
        watchdogLock.unlock()
    }

    private func startWatchdog() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        watchdogLock.lock()
        lastControlMicros = 0
        queueAliveMicros = now
        controlCount = 0
        watchdogActive = true
        silenceWarned = false
        silenceRestartAsked = false
        queueBlockedWarnedAt = 0
        watchdogLock.unlock()
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        watchdog = timer
        timer.resume()
    }

    private func stopWatchdog() {
        watchdogLock.lock()
        watchdogActive = false
        watchdogLock.unlock()
        watchdog?.cancel()
        watchdog = nil
    }

    private func watchdogTick() {
        watchdogLock.lock()
        let active = watchdogActive
        let last = lastControlMicros
        let alive = queueAliveMicros
        let count = controlCount
        watchdogLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.watchdogLock.lock()
            self.queueAliveMicros = DispatchTime.now().uptimeNanoseconds / 1000
            self.watchdogLock.unlock()
        }
        guard active, last > 0, count > 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        let idle = Int((now - last) / 1_000_000)
        let stalled = Int((now - alive) / 1_000_000)
        if stalled >= 9 {
            watchdogLock.lock()
            let lastWarn = queueBlockedWarnedAt
            if now - lastWarn > 30_000_000_000 { queueBlockedWarnedAt = now }
            watchdogLock.unlock()
            if now - lastWarn > 30_000_000_000 {
                log(CWL("⚠️ RTSP 队列已 {1} 秒没有执行任何任务（队列被卡死，不是 iPhone 不发数据）", [String(stalled)]))
            }
        }
        guard idle >= 10 else { return }
        watchdogLock.lock()
        let warned = silenceWarned
        if !warned { silenceWarned = true }
        let ask = idle >= 25 && !silenceRestartAsked
        if ask { silenceRestartAsked = true }
        watchdogLock.unlock()
        if !warned {
            log(CWL("⚠️ 控制面 {1} 秒没有任何 RTSP 请求（iPhone 静默断流；RTSP 队列{2}）",
                    [String(idle), stalled < 9 ? CWL("仍正常") : CWL("已卡死")]))
        }
        if ask {
            log(CWL("控制面静默 {1} 秒，自动重建 CarPlay 会话", [String(idle)]))
            DispatchQueue.main.async { [weak self] in self?.onControlSilent?() }
        }
    }

    private static let logStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    private static let logStampLock = NSLock()
    private static func timestamp() -> String {
        logStampLock.lock(); defer { logStampLock.unlock() }
        return logStamp.string(from: Date())
    }
    private func log(_ message: String) {
        AppLog.shared.append(Self.timestamp() + "  " + message)
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }
}
