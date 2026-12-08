import AppKit
import EarPairCore
import Foundation

/// 音量平衡的目标响度
public enum LoudnessPreset: String, CaseIterable, Identifiable, Sendable {
    case soft, standard, loud

    public var id: Self { self }

    public var lufs: Double {
        switch self {
        case .soft: return -20
        case .standard: return -16
        case .loud: return -12
        }
    }

    public var title: String {
        switch self {
        case .soft: return String(localized: "Soft", bundle: .module)
        case .standard: return String(localized: "Standard", bundle: .module)
        case .loud: return String(localized: "Loud", bundle: .module)
        }
    }
}

/// 曲线用的一个采样点
public struct HistoryPoint: Identifiable, Sendable {
    public let id: Int
    public let time: Date
    public let bufferMs: Double
    public let jitterMs: Double
    public let inputLevelDB: Double
    public let outputLevelDB: Double
    /// 这一段时间里新丢的包、新出现的卡顿（欠载）次数
    public let packetsLost: Int
    public let underruns: Int
    public let muted: Bool

    public init(id: Int, time: Date = Date(), bufferMs: Double, jitterMs: Double, inputLevelDB: Double,
                outputLevelDB: Double, packetsLost: Int = 0, underruns: Int = 0, muted: Bool = false) {
        self.id = id
        self.time = time
        self.bufferMs = bufferMs
        self.jitterMs = jitterMs
        self.inputLevelDB = inputLevelDB
        self.outputLevelDB = outputLevelDB
        self.packetsLost = packetsLost
        self.underruns = underruns
        self.muted = muted
    }
}

/// 界面上的连接状态（已去抖）：决定路线怎么画、菜单栏图标、哪些分组显示
public enum LinkState: Equatable, Sendable {
    /// 还没有发送端
    case waiting
    /// 缓冲中：刚连上，或者播放中掉进缓冲超过 0.4 秒
    case connecting
    /// 正在播放；有没有声音看 hasSound
    case playing
    /// 发送端那边没有声音，暂停发包，只保留握手（省电）；有声音时马上接着放
    case standby
    /// 发送端用 BYE 说它停了（Windows 上关了开关，或者它的音频设备没了）
    case stopped
    /// 网络断了（1 秒没包，或者发送端联系不上 Mac 自己暂停了），正在主动联系发送端
    case reconnecting
    /// 网络断了，但不知道发送端的地址（没发过 HELLO 的旧版发送端），只能等它自己回来
    case disconnected
    /// 监听端口失败
    case receiveFailed(String)
    /// 音频输出打不开
    case outputFailed(String)
}

/// 菜单栏图标单独发布，只在图标真的变了的时候才通知。
/// 控制器播放时每 0.1 秒更新一次统计；菜单栏图标要是跟着整个控制器刷新，系统每次都要把它重新渲染到每一条菜单栏上，
/// CPU 和 WindowServer 会一直被占着。
@MainActor
public final class MenuBarIcon: ObservableObject {
    @Published public private(set) var symbol = "ear"

    nonisolated init() {}

    func update(_ symbol: String) {
        if symbol != self.symbol { self.symbol = symbol }
    }
}

/// App 的状态：持有接收核心、UDP 接收和音频输出，定时刷新统计。菜单栏和主窗口共用一个实例。
@MainActor
public final class ReceiverController: ObservableObject {
    nonisolated public static let port: UInt16 = 47800
    /// 曲线每隔几次刷新（0.1 秒一次）取一个点，一共保留多少个点：每 0.3 秒一个，约 1 分钟
    nonisolated static let historyInterval = 3
    nonisolated static let historyLength = 200

    @Published public private(set) var stats = ReceiverStats()
    @Published public private(set) var history: [HistoryPoint] = []
    @Published public private(set) var bitrateKbps = 0.0
    /// UDP 监听失败的原因
    @Published public private(set) var receiveError: String?
    /// 音频输出打不开的原因
    @Published public private(set) var outputError: String?
    @Published public private(set) var linkState: LinkState = .waiting
    /// 最近 1 秒内 Windows 发来的声音超过 −50 dBFS（不是只有静音保活）
    @Published public private(set) var hasSound = false
    @Published public private(set) var localAddresses: [LocalAddress] = []
    /// 声音从哪个设备出来（系统默认输出设备，比如 AirPods Pro）
    @Published public private(set) var outputDevice: OutputDevice?
    /// 发送端电脑的名字：HELLO 里报的，其次反查 IP 得到的（比如 DESKTOP-7Q2）；都没有时为 nil，界面显示 IP
    @Published public private(set) var senderName: String?
    /// 发送端是笔记本还是台式机（HELLO 里报的）；不知道时为 nil
    @Published public private(set) var senderKind: DeviceKind?
    /// 上次播放过的发送端：等待连接时占位节点显示它的名字和图标
    @Published public private(set) var lastSenderName: String?
    @Published public private(set) var lastSenderKind: DeviceKind?
    /// 这台 Mac 的名字（系统设置里的电脑名称）
    public let macName: String
    /// 菜单栏图标（单独发布，见 MenuBarIcon）
    public let menuBarIcon = MenuBarIcon()
    /// 空间音频（单独发布）
    public let spatial: SpatialController
    /// 自动更新（单独发布）
    public let updates: UpdateController
    /// 连上、断开时的系统通知（只在打包好的 App 里有）
    private var notifier: ConnectionNotifier?
    private var notices = ConnectionNoticePolicy()
    private var noticePhase = ConnectionNoticePolicy.Phase.waiting

    /// 远端声音的音量，0–2（1 = 100%）
    @Published public var volume: Double {
        didSet { core.setGain(Float(volume)); save(volume, Keys.volume); updateResponderInfo() }
    }

    @Published public var muted: Bool {
        didSet {
            core.setMuted(muted)
            save(muted, Keys.muted)
            updateResponderInfo()
            menuBarIcon.update(menuBarSymbol)
        }
    }

    /// 左右平衡，−1…1
    @Published public var balance: Double {
        didSet { core.setBalance(Float(balance)); save(balance, Keys.balance) }
    }

    @Published public var autoLevel: Bool {
        didSet { core.setAutoLevel(autoLevel); save(autoLevel, Keys.autoLevel) }
    }

    @Published public var loudness: LoudnessPreset {
        didSet { core.setTargetLoudness(loudness.lufs); save(loudness.rawValue, Keys.loudness) }
    }

    /// 自动缓冲：按网络情况自己调整；关掉后用 bufferMs
    @Published public var autoBuffer: Bool {
        didSet { core.setAutoBuffer(autoBuffer); save(autoBuffer, Keys.autoBuffer) }
    }

    /// 手动的缓冲目标（毫秒）
    @Published public var bufferMs: Int {
        didSet { core.setTargetLatency(Double(bufferMs) / 1000); save(bufferMs, Keys.bufferMs) }
    }

    @Published public var driftCompensation: Bool {
        didSet { core.setDriftCompensation(driftCompensation); save(driftCompensation, Keys.drift) }
    }

    public var isPlaying: Bool { stats.state == .playing }

    private enum Keys {
        static let volume = "volume"
        static let muted = "muted"
        static let balance = "balance"
        static let autoLevel = "autoLevel"
        static let loudness = "loudness"
        static let bufferMs = "bufferMs"
        static let autoBuffer = "autoBuffer"
        static let drift = "driftCompensation"
        static let receiverID = "receiverID"
        static let lastSenderName = "lastSenderName"
        static let lastSenderKind = "lastSenderKind"
    }

    /// 断开或停止多久之后回到“等待连接”
    nonisolated static let forgetAfter = 60.0
    /// 统计最多隔这么久发布一次（和曲线采样同一节奏）；状态、发送端、丢包这类变化立即发布。
    /// 播放时电平和缓冲每个 tick 都在变，每 0.1 秒发布一次会让开着的窗口整页重算
    nonisolated static let statsPublishInterval = 0.3

    public static let appVersion =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.4"

    private let core: ReceiverCore
    private let output: AudioOutput
    private let isLive: Bool
    public var isLiveMode: Bool { isLive }
    private var mainWindowVisible = false
    private var panelVisible = false
    private var anyUIVisible: Bool { mainWindowVisible || panelVisible }
    private var lastHistoryAt = -Double.infinity
    private var lastAddressRefreshAt = -Double.infinity
    private var receiver: UDPReceiver?
    private var bitrateWindowStart = MonotonicClock.now()
    private var bitrateWindowBytes = 0
    private var idleSince: Double?
    private var ticks = 0
    private var lastHistoryLost = 0
    private var lastHistoryUnderruns = 0
    /// 曲线画的是哪个流：换了新的流就从头画，不和上一次连接的接在一起
    private var historyStream: UInt32?
    private var outputMonitor: OutputDeviceMonitor?
    private var bufferingSince: Double?
    private var statsPublishedAt = -Double.infinity
    /// 音频输出打不开时，隔一会儿再试（不要每 0.1 秒都去碰 coreaudiod）
    private var outputRetryAt = -Double.infinity
    /// 进入“已停止”或“已断开”的时刻
    private var endedAt: Double?
    private var lastSoundAt = -Double.infinity
    /// 反查到的主机名（按 IP）
    private var hostNames: [String: String] = [:]
    private var lookedUp: Set<String> = []
    /// 在局域网里广播这台 Mac，Windows 端可以自动找到它
    private let advertiser = ServiceAdvertiser()
    /// 控制包：发送端的名字、回传接收状态
    private var responder: ControlResponder?

    /// 正常运行：读取保存的设置，开始监听
    public init() {
        let defaults = UserDefaults.standard
        let volume = defaults.object(forKey: Keys.volume) as? Double ?? 1
        let muted = defaults.bool(forKey: Keys.muted)
        let balance = defaults.object(forKey: Keys.balance) as? Double ?? 0
        let autoLevel = defaults.object(forKey: Keys.autoLevel) as? Bool ?? true
        let loudness = LoudnessPreset(rawValue: defaults.string(forKey: Keys.loudness) ?? "") ?? .standard
        let autoBuffer = defaults.object(forKey: Keys.autoBuffer) as? Bool ?? true
        let bufferMs = defaults.object(forKey: Keys.bufferMs) as? Int ?? 30
        let drift = defaults.object(forKey: Keys.drift) as? Bool ?? true

        var configuration = ReceiverCore.Configuration()
        configuration.targetLatency = Double(bufferMs) / 1000
        configuration.autoBuffer = autoBuffer
        configuration.autoLevel = autoLevel
        configuration.targetLoudness = loudness.lufs
        configuration.driftCompensation = drift
        let core = ReceiverCore(configuration: configuration)
        core.setGain(Float(volume))
        core.setMuted(muted)
        core.setBalance(Float(balance))

        self.core = core
        let output = AudioOutput(core: core)
        self.output = output
        spatial = SpatialController(output: output)
        updates = UpdateController(currentVersion: Self.appVersion)
        isLive = true
        macName = HostInfo.computerName
        self.volume = volume
        self.muted = muted
        self.balance = balance
        self.autoLevel = autoLevel
        self.loudness = loudness
        self.autoBuffer = autoBuffer
        self.bufferMs = bufferMs
        driftCompensation = drift
        lastSenderName = defaults.string(forKey: Keys.lastSenderName)
        lastSenderKind = DeviceKind(protocolValue: defaults.string(forKey: Keys.lastSenderKind))
        if Bundle.main.bundleIdentifier != nil { notifier = ConnectionNotifier() }
        start()
    }

    /// 只用来渲染界面：不监听网络、不打开音频设备、不保存设置
    public init(preview stats: ReceiverStats, addresses: [LocalAddress], bitrateKbps: Double = 0,
                volume: Double = 1, autoLevel: Bool = true, muted: Bool = false, history: [HistoryPoint] = [],
                linkState: LinkState, hasSound: Bool = true, senderName: String? = nil,
                senderKind: DeviceKind? = nil, lastSenderName: String? = nil, lastSenderKind: DeviceKind? = nil,
                macName: String = "milkman的MacBook Air",
                outputDevice: OutputDevice? = OutputDevice(name: "milkman的AirPods Pro", transport: .bluetooth),
                spatial: SpatialController? = nil, updates: UpdateController? = nil) {
        let core = ReceiverCore()
        self.core = core
        output = AudioOutput(core: core)
        self.spatial = spatial ?? SpatialController(preview: .off, enabled: false, angle: nil)
        self.updates = updates ?? UpdateController(preview: .idle)
        isLive = false
        self.macName = macName
        self.volume = volume
        self.muted = muted
        balance = 0
        self.autoLevel = autoLevel
        loudness = .standard
        autoBuffer = true
        bufferMs = 30
        driftCompensation = true
        self.stats = stats
        localAddresses = addresses
        self.bitrateKbps = bitrateKbps
        self.history = history
        self.outputDevice = outputDevice
        self.linkState = linkState
        self.hasSound = hasSound
        self.senderName = senderName
        self.senderKind = senderKind
        self.lastSenderName = lastSenderName
        self.lastSenderKind = lastSenderKind
        switch linkState {
        case .receiveFailed(let message): receiveError = message
        case .outputFailed(let message): outputError = message
        default: break
        }
        menuBarIcon.update(menuBarSymbol)
    }

    public func resetStatistics() {
        core.resetStatistics()
        bitrateWindowBytes = 0
        lastHistoryLost = 0
        lastHistoryUnderruns = 0
        var fresh = core.statistics(now: MonotonicClock.now())
        fresh.secondsSinceLastPacket = nil
        stats = fresh
    }

    public func setMainWindowVisible(_ visible: Bool) {
        guard isLive, mainWindowVisible != visible else { return }
        mainWindowVisible = visible
        if visible {
            statsPublishedAt = -Double.infinity
            tick()
        } else if !history.isEmpty {
            history.removeAll(keepingCapacity: false)
        }
    }

    public func setPanelVisible(_ visible: Bool) {
        guard isLive, panelVisible != visible else { return }
        panelVisible = visible
        if visible {
            statsPublishedAt = -Double.infinity
            tick()
        }
    }

    private func save(_ value: Any, _ key: String) {
        if isLive { UserDefaults.standard.set(value, forKey: key) }
    }

    private func start() {
        core.onStreamStarted = { [weak self] format in
            Task { @MainActor in self?.startOutput(sampleRate: Double(format.sampleRate)) }
        }
        let core = self.core
        let id = Self.receiverID()
        let link = ReceiverLink()
        let responder = ControlResponder(core: core, info: responderInfo(id: id)) { data, endpoint in
            link.receiver?.send(data, to: endpoint)
        }
        self.responder = responder
        let receiver = UDPReceiver(
            port: Self.port,
            onPacket: { bytes, sender, now in core.ingest(bytes, from: sender, at: now) },
            onControl: { bytes, sender, now in responder.handle(bytes, from: sender, now: now) },
            onTick: { now in
                core.housekeeping(now: now)
                responder.tick(now: now)
            })
        link.receiver = receiver
        do {
            try receiver.start()
            self.receiver = receiver
            advertiser.start(port: Self.port, id: id, kind: HostInfo.kind)
        } catch {
            receiveError = error.localizedDescription
        }
        refreshAddresses()
        let monitor = OutputDeviceMonitor()
        monitor.onChange = { [weak self] device in
            self?.outputDevice = device
            self?.spatial.update(outputDevice: device)
            self?.updateResponderInfo()
            self?.outputRetryAt = -.infinity // 换了输出设备：立刻再试
        }
        outputDevice = monitor.current
        spatial.update(outputDevice: outputDevice)
        outputMonitor = monitor
        // 回复器是在读到输出设备之前建的：补上，Windows 一开始就能画出 Mac 的输出设备
        updateResponderInfo()
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // 主窗口可见 100ms，仅菜单栏面板展开 250ms，全隐藏后台收音 400ms：减少 75% 主线程唤醒
                let delayMs = self.mainWindowVisible ? 100 : (self.panelVisible ? 250 : 400)
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func startOutput(sampleRate: Double) {
        do {
            try output.start(sampleRate: sampleRate)
            if outputError != nil { outputError = nil }
        } catch {
            let message = Self.outputFailureMessage(error.localizedDescription)
            if outputError != message { outputError = message }
            outputRetryAt = MonotonicClock.now() + 2
        }
    }

    /// 音频输出打不开时显示的那句话；reason 是系统给的原因
    nonisolated public static func outputFailureMessage(_ reason: String) -> String {
        String(localized: "Can’t open the audio output: \(reason)", bundle: .module)
    }

    private func tick() {
        let now = MonotonicClock.now()
        var current = core.statistics(now: now)
        // “距上一个包多少秒”每次都不一样，界面又用不到：留着的话，连过一次之后统计每 0.1 秒都算“变了”，
        // 停了也一直通知，所有看着控制器的界面跟着重画。@Published 每次赋值都会通知，所以都先比较再赋值。
        current.secondsSinceLastPacket = nil
        let stateChanged = Self.changesState(from: stats, to: current)
        if current != stats,
           stateChanged || (anyUIVisible && now - statsPublishedAt >= Self.statsPublishInterval) {
            stats = current
            statsPublishedAt = now
        }
        updateLinkState(now: now, current: current)

        // 码率仅主窗口网络页显示；后台不触发 @Published
        if mainWindowVisible, now - bitrateWindowStart >= 1 {
            let bitrate = Double(max(0, current.bytesReceived - bitrateWindowBytes)) * 8
                / (now - bitrateWindowStart) / 1000
            if bitrate != bitrateKbps { bitrateKbps = bitrate }
            bitrateWindowStart = now
            bitrateWindowBytes = current.bytesReceived
        } else if !mainWindowVisible, now - bitrateWindowStart >= 1 {
            bitrateWindowStart = now
            bitrateWindowBytes = current.bytesReceived
        }

        // 没有发送端 3 秒后关掉音频输出，让 AirPods 可以休眠或切到别的设备
        if current.state == .idle {
            if idleSince == nil { idleSince = now }
            if let since = idleSince, now - since > 3, output.isRunning { output.stop() }
        } else {
            idleSince = nil
            if !output.isRunning, let format = current.format, now >= outputRetryAt {
                startOutput(sampleRate: Double(format.sampleRate))
            }
        }

        // 仅主窗口打开时维护 200 点曲线历史，后台彻底停掉避免无意义数组分配与 SwiftUI 重排
        if mainWindowVisible {
            if current.isStreaming, let stream = current.streamID, stream != historyStream {
                historyStream = stream
                history.removeAll()
                lastHistoryLost = current.packetsLost
                lastHistoryUnderruns = current.underruns
            }
            if current.isStreaming, now - lastHistoryAt >= Self.statsPublishInterval {
                lastHistoryAt = now
                ticks += Self.historyInterval
                let lost = max(0, current.packetsLost - lastHistoryLost)
                let underruns = max(0, current.underruns - lastHistoryUnderruns)
                // 待机时缓冲是空的：曲线保持上一个值，不画成掉到 0
                let bufferMs = current.state == .standby ? history.last?.bufferMs ?? current.targetMs : current.bufferedMs
                history.append(HistoryPoint(id: ticks, bufferMs: bufferMs, jitterMs: current.jitterMs,
                                            inputLevelDB: current.inputLevelDB,
                                            outputLevelDB: muted ? -120 : current.outputLevelDB,
                                            packetsLost: history.isEmpty ? 0 : lost,
                                            underruns: history.isEmpty ? 0 : underruns, muted: muted))
                lastHistoryLost = current.packetsLost
                lastHistoryUnderruns = current.underruns
                if history.count > Self.historyLength { history.removeFirst(history.count - Self.historyLength) }
            }
        }
        if anyUIVisible, now - lastAddressRefreshAt >= 5.0 {
            lastAddressRefreshAt = now
            refreshAddresses()
        }
    }

    /// 这些变了要马上让界面知道；其余（电平、缓冲水位、计数）按 statsPublishInterval 合并
    private static func changesState(from old: ReceiverStats, to new: ReceiverStats) -> Bool {
        old.state != new.state || old.senderAddress != new.senderAddress || old.streamID != new.streamID
            || old.endReason != new.endReason || old.format != new.format
            || old.packetsLost != new.packetsLost || old.underruns != new.underruns
    }

    /// 每次 tick 拿到新统计之后调用：算出去抖后的连接状态、有没有声音、发送端的名字和类型
    private func updateLinkState(now: Double, current stats: ReceiverStats) {
        // 输出停了以后电平不再更新（停在最后一个值），不能当成还有声音
        if output.isRunning, stats.inputLevelDB > -50 { lastSoundAt = now }
        let sound = now - lastSoundAt < 1
        if sound != hasSound { hasSound = sound }

        let next: LinkState
        if let receiveError {
            next = .receiveFailed(receiveError)
        } else if let outputError, stats.isStreaming {
            next = .outputFailed(outputError)
        } else {
            switch stats.state {
            case .idle:
                bufferingSince = nil
                if let address = stats.senderAddress {
                    // 停止或断开 60 秒后回到等待，旧数据不再留在概览上
                    let since = endedAt ?? now
                    endedAt = since
                    if now - since > Self.forgetAfter {
                        next = .waiting
                    } else {
                        switch stats.endReason {
                        case .stopped?, .device?:
                            next = .stopped
                        case .network?, nil:
                            // 网络问题：60 秒内每秒联系一次发送端，它收到就会马上恢复发送
                            let reachable = responder?.startReconnecting(to: address, until: since + Self.forgetAfter)
                            next = reachable == true ? .reconnecting : .disconnected
                        }
                    }
                } else {
                    next = .waiting
                }
            case .buffering:
                endedAt = nil
                // 播放中偶尔掉进缓冲几十毫秒时不切换，免得闪
                let since = bufferingSince ?? now
                bufferingSince = since
                let fresh = linkState == .waiting || linkState == .stopped || linkState == .reconnecting
                    || linkState == .disconnected
                next = fresh || now - since > 0.4 ? .connecting : linkState
            case .playing:
                endedAt = nil
                bufferingSince = nil
                next = .playing
            case .standby:
                endedAt = nil
                bufferingSince = nil
                next = .standby
            }
        }
        if next != linkState {
            if linkState == .reconnecting { responder?.stopReconnecting() }
            linkState = next
        }
        updateSenderIdentity(address: stats.senderAddress)
        menuBarIcon.update(menuBarSymbol)
        updateNotices(now: now, endReason: stats.endReason)
        spatial.update(linkState: linkState, now: now)
    }

    /// 连上、手动停止、设备没了、网络断开（等一会儿还没恢复才发）、重新连上、放弃重连：发系统通知
    private func updateNotices(now: Double, endReason: EndReason?) {
        let phase: ConnectionNoticePolicy.Phase
        switch linkState {
        case .waiting, .receiveFailed: phase = .waiting
        case .connecting: phase = .connecting
        case .playing, .standby, .outputFailed: phase = .playing // 待机还是连着的，进出待机都不发通知
        case .stopped: phase = endReason == .device ? .deviceLost : .stopped
        case .reconnecting, .disconnected: phase = .lost
        }
        var due = notices.tick(now: now)
        if phase != noticePhase {
            noticePhase = phase
            due += notices.update(to: phase, now: now)
        }
        guard let notifier, !due.isEmpty else { return }
        for notice in due { notifier.post(notice, sender: senderDisplayName, output: outputDevice?.name) }
    }

    /// 发送端的名字和类型。名字按优先级取：HELLO 里报的 > 反查 IP 得到的 > nil（界面显示 IP）。
    /// 每个 tick 重新算，反查结果只进缓存，两种来源不会互相覆盖。正在播放时记下来，等待时占位节点用。
    private func updateSenderIdentity(address: String?) {
        guard let address else {
            if senderName != nil { senderName = nil }
            if senderKind != nil { senderKind = nil }
            return
        }
        let announced = responder?.senderName(for: address)
        if announced == nil { resolveName(address) }
        let name = announced ?? hostNames[address]
        let kind = responder?.senderKind(for: address)
        if name != senderName { senderName = name }
        if kind != senderKind { senderKind = kind }
        if linkState == .playing, let name, name != lastSenderName || kind != lastSenderKind {
            lastSenderName = name
            lastSenderKind = kind
            save(name, Keys.lastSenderName)
            if let kind {
                save(kind.rawValue, Keys.lastSenderKind)
            } else if isLive {
                UserDefaults.standard.removeObject(forKey: Keys.lastSenderKind)
            }
        }
    }

    // MARK: - 控制包

    /// 接收端的固定 id：第一次运行时生成，存在设置里
    private static func receiverID() -> String {
        if let id = UserDefaults.standard.string(forKey: Keys.receiverID), id.count == 32 { return id }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: Keys.receiverID)
        return id
    }

    private func responderInfo(id: String) -> ControlResponder.LocalInfo {
        ControlResponder.LocalInfo(id: id, name: macName, kind: HostInfo.kind.rawValue, app: Self.appVersion,
                                   output: outputDevice?.name, transport: outputDevice?.protocolTransport,
                                   muted: muted, volume: volume)
    }

    private func updateResponderInfo() {
        guard let responder else { return }
        responder.update(responderInfo(id: Self.receiverID()))
    }

    /// 反查发送端的主机名，每个 IP 只查一次（查不到也不再重复查），结果进缓存
    private func resolveName(_ address: String) {
        guard isLive, lookedUp.insert(address).inserted else { return }
        Task { [weak self] in
            let name = await Task.detached(priority: .utility) { HostInfo.hostName(for: address) }.value
            if let name { self?.hostNames[address] = name }
        }
    }

    private func refreshAddresses() {
        let addresses = NetworkInfo.localAddresses()
        if addresses != localAddresses { localAddresses = addresses }
    }
}

/// 控制包回 STATUS 要用到接收器，而接收器创建时又要用控制包的回调：用一个弱引用盒子把两边接起来
private final class ReceiverLink: @unchecked Sendable {
    weak var receiver: UDPReceiver?
}
