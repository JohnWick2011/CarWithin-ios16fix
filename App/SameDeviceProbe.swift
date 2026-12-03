import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var availableNotificationCount = 0
    private var diagnosticSessionID = UUID()
    private var expectsLocalControl = true
    // Preserve the verified iOS 16 flow: send 0x4301 immediately without waiting for Bonjour.
    private static let bypassBonjourStartGate = true
    private var bonjourReady = false
    private var bonjourAt: TimeInterval?
    private var pendingStart: ReceiverConfiguration?
    private var resentAfterBonjour = false
    private var fallbackScheduled = false
    private var delayScheduled = false
    var startDelay: TimeInterval = 0.0
    static func configuredStartDelayMs() -> Int {
        max(0, min(15000, UserDefaults.standard.object(forKey: "cw.startDelayMs") as? Int ?? 0))
    }
    var firstSendIncludesWiFi = true
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    var onControlWaitTimedOut: ((String) -> Void)?
    var controlWait: TimeInterval = 8

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; diagnosticSessionID = UUID(); availableNotificationCount = 0
        self.identity = identity; self.configuration = configuration
        onLog?(CWL("iAP2 会话开始：诊断 ID {1}，设备 {2}，RTSP 目标 {3}:{4}",
            [String(diagnosticSessionID.uuidString.prefix(8)), configuration.deviceID,
             configuration.address, String(configuration.port)]))
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }

        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
        bonjourReady = false; bonjourAt = nil; pendingStart = nil
        resentAfterBonjour = false; fallbackScheduled = false; delayScheduled = false
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }
    private func requestSession(_ configuration: ReceiverConfiguration, includeWiFi: Bool) throws {
        let omitWiFi = !includeWiFi || UserDefaults.standard.bool(forKey: "cw.noWiFiGroup")
        let wifi = omitWiFi ? nil : try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        let address = UserDefaults.standard.bool(forKey: "cw.loopbackAddress") ? "127.0.0.1" : configuration.address
        onLog?(CWL("0x4301 参数：地址 {1}:{2}，设备 {3}，名称「{4}」，Wi-Fi 组 {5}，SSID「{6}」（{7} 字符），密码 {8} 字符，信道 {9}",
            [String(describing: address), String(describing: configuration.port), String(describing: configuration.deviceID),
             String(describing: configuration.name), String(describing: omitWiFi ? CWL("不发") : CWL("发送")),
             String(describing: configuration.ssid), String(configuration.ssid.utf8.count),
             String(configuration.password.utf8.count), String(describing: configuration.wifiChannel)]))
        try send(AccessoryMessages.startSession(address: address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }

    /// Called after NWListener confirms that the _airplay._tcp record is registered.
    func bonjourDidRegister() {
        if bonjourAt == nil { bonjourAt = ProcessInfo.processInfo.systemUptime }
        bonjourReady = true
        guard active, !controlConnected else { return }
        if let pendingStart {
            attemptStart(pendingStart, generation: generation)
        } else if requested, !resentAfterBonjour, !Self.bypassBonjourStartGate, let configuration {
            resentAfterBonjour = true
            onLog?(CWL("AirPlay 服务通告完成，补发一次 0x4301"))
            do { try requestSession(configuration, includeWiFi: firstSendIncludesWiFi) }
            catch { onLog?(CWL("补发 0x4301 失败：{1}", [String(describing: error)])) }
        }
    }

    private func attemptStart(_ configuration: ReceiverConfiguration, generation run: UUID) {
        guard active, generation == run, !controlConnected else { return }
        if Self.bypassBonjourStartGate {
            onLog?(CWL("默认策略：不等待 AirPlay Bonjour，直接发送 0x4301"))
            beginStart(configuration, generation: run)
            return
        }
        guard bonjourReady, let registeredAt = bonjourAt else {
            onLog?(CWL("CarPlay 已可用，但 AirPlay Bonjour 尚未就绪，暂缓 0x4301"))
            scheduleFallback(generation: run)
            return
        }
        let wait = registeredAt + max(0, startDelay) - ProcessInfo.processInfo.systemUptime
        if wait > 0.05 {
            guard !delayScheduled else { return }
            delayScheduled = true
            onLog?(CWL("等待 AirPlay 通告稳定后发送 0x4301，还需 {1} 毫秒",
                [String(Int(wait * 1000))]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.delayScheduled = false
                self.attemptStart(configuration, generation: run)
            }
            return
        }
        beginStart(configuration, generation: run)
    }

    /// If the Bonjour announcement is delayed or fails, do not wait forever.
    private func scheduleFallback(generation run: UUID) {
        guard !fallbackScheduled else { return }
        fallbackScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.active, self.generation == run, !self.controlConnected else { return }
            if !self.bonjourReady {
                self.onLog?(CWL("等待 AirPlay 通告超时，按原样回复 0x4301"))
                self.bonjourAt = ProcessInfo.processInfo.systemUptime - self.startDelay
                self.bonjourReady = true
            }
            if let pending = self.pendingStart { self.attemptStart(pending, generation: run) }
        }
    }

    private func beginStart(_ configuration: ReceiverConfiguration, generation run: UUID) {
        guard active, generation == run, !controlConnected, !requested else { return }
        pendingStart = nil
        do {
            try requestSession(configuration, includeWiFi: firstSendIncludesWiFi)
        } catch {
            finish(CWL("会话请求失败：{1}", [String(describing: error.localizedDescription)]))
            return
        }
        requested = true
        stage(CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接",
            [String(describing: configuration.address), String(describing: configuration.port)]))
        // Successful sessions connect almost immediately. After 8 seconds, let the UI
        // rotate the accessory identity and rebuild this attempt instead of waiting 45 seconds.
        if expectsLocalControl {
            // The Bonjour-bypass experiment has demonstrated a late loopback TCP
            // connect (~26 s after 0x4301). Keep this accessory identity/listener
            // alive long enough to observe the RTSP handshake before rotating it.
            let waitDuration: TimeInterval = Self.bypassBonjourStartGate
                ? max(controlWait, 30) : controlWait
            if waitDuration > controlWait {
                onLog?(CWL("默认策略：控制连接等待延长至 {1} 秒，期间不轮换配件标识",
                            [String(describing: Int(waitDuration))]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + waitDuration) { [weak self] in
                guard let self, self.active, self.generation == run, self.requested, !self.controlConnected else { return }
                let message = CWL("iOS 未发起 CarPlay 控制连接（已等 {1} 秒）；本机监听仍在运行。",
                                  [String(describing: Int(waitDuration))])
                self.onLog?(message)
                if let callback = self.onControlWaitTimedOut { callback(message) }
                else { self.finish(message) }
            }
        }
        // Keep one accessory identity and one Wi-Fi parameter snapshot for the
        // full control-connection wait window. A second, contradictory 0x4301
        // could race with the head unit while it is processing the first request.
        if expectsLocalControl {
            onLog?(CWL("本次 iAP2 会话只发送一次 0x4301；等待期间保持 Wi-Fi 参数组和配件标识不变"))
            for delay in [3.0, 7.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                    let addresses = ReceiverConfiguration.localIPv4Addresses()
                    self.onLog?(CWL("已等 {1} 秒仍无控制连接；本机 IPv4：{2}",
                        [String(format: "%.1f", delay), addresses.isEmpty ? CWL("无") : addresses.joined(separator: "、")]))
                }
            }
        }
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            availableNotificationCount += 1
            onLog?(CWL("CarPlay 可用通知 0x4300：本会话第 {1} 次，已请求={2}，控制 TCP 已连接={3}，Bonjour 已注册={4}",
                [String(availableNotificationCount), String(requested), String(controlConnected), String(bonjourReady)]))
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlConnected || (!expectsLocalControl && requested) { requested = true; return }
            guard !requested, pendingStart == nil else { return }
            pendingStart = configuration
            attemptStart(configuration, generation: generation)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
