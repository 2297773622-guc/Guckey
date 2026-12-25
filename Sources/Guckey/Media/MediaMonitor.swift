import Foundation
import AppKit
import CoreGraphics

// MARK: - MediaRemote 可用性判定

/// 「符号在」不等于「能读到数据」。
///
/// macOS 15.4 起 `mediaremoted` 对第三方进程加签名校验：`MRMediaRemoteGetNowPlayingInfo`
/// 的符号仍然 `dlsym` 得到，调用也正常返回，但回调拿到的是空字典或
/// `Operation not permitted`（Code 3）。旧实现只看 `dlsym` 是否成功，于是 `isAvailable`
/// 恒为 true，界面永远显示「MediaRemote（无曲目）」而不是「降级」，排查时误导人。
///
/// 现在改为：连续 N 次拿到空数据才判定不可用。抽成纯结构体，方便单元测试。
struct MediaRemoteAvailabilityTracker {

    /// 连续空几次算不可用。3 次 × 2 s 轮询 ≈ 6 s，够躲开「切歌瞬间没有元数据」。
    static let defaultEmptyThreshold = 3

    let emptyThreshold: Int
    private(set) var consecutiveEmpty = 0

    init(emptyThreshold: Int = MediaRemoteAvailabilityTracker.defaultEmptyThreshold) {
        self.emptyThreshold = max(1, emptyThreshold)
    }

    /// 每次读取后调一次。`hasData == true` 立刻清零。
    mutating func record(hasData: Bool) {
        if hasData {
            consecutiveEmpty = 0
        } else {
            consecutiveEmpty = min(consecutiveEmpty + 1, emptyThreshold)
        }
    }

    /// 已经连续空到阈值 —— 判定为不可用。
    var looksUnavailable: Bool { consecutiveEmpty >= emptyThreshold }
}

// MARK: - MediaRemote 私有框架桥接

/// `MediaRemote.framework` 是系统自带的私有框架（控制中心「正在播放」用的就是它）。
/// 通过 dlopen + dlsym 读取 `MRMediaRemoteGetNowPlayingInfo`，不链接、不依赖头文件。
///
/// ⚠️ macOS 15.4 起这条直连路径基本失效（见 `MediaRemoteAvailabilityTracker`），
/// 主链路改为 `MediaRemoteAdapterClient`（perl 托管）；这里保留作为老系统与兜底。
final class MediaRemoteBridge {

    typealias GetNowPlayingInfoFn = @convention(c) (DispatchQueue, @convention(block) (CFDictionary?) -> Void) -> Void
    typealias IsPlayingFn = @convention(c) (DispatchQueue, @convention(block) (Bool) -> Void) -> Void

    private var handle: UnsafeMutableRawPointer?
    private let getInfo: GetNowPlayingInfoFn?
    private let getIsPlaying: IsPlayingFn?
    private let queue = DispatchQueue(label: "guckey.mediaremote", qos: .utility)

    private var tracker = MediaRemoteAvailabilityTracker()
    private let trackerLock = NSLock()

    /// 框架能加载且符号存在 —— 只代表「调得动」，不代表「读得到」。
    let hasSymbols: Bool

    init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        let h = dlopen(path, RTLD_LAZY | RTLD_LOCAL)
        handle = h
        if let h, let sym = dlsym(h, "MRMediaRemoteGetNowPlayingInfo") {
            getInfo = unsafeBitCast(sym, to: GetNowPlayingInfoFn.self)
        } else {
            getInfo = nil
        }
        if let h, let sym = dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") {
            getIsPlaying = unsafeBitCast(sym, to: IsPlayingFn.self)
        } else {
            getIsPlaying = nil
        }
        hasSymbols = (getInfo != nil)
    }

    deinit {
        if let handle { dlclose(handle) }
    }

    /// 真的能读到数据才算可用：符号存在 **且** 最近不是连续空。
    var isAvailable: Bool {
        guard hasSymbols else { return false }
        trackerLock.lock()
        defer { trackerLock.unlock() }
        return !tracker.looksUnavailable
    }

    /// 最近连续拿到空数据的次数（诊断面板 / 测试用）。
    var consecutiveEmpty: Int {
        trackerLock.lock()
        defer { trackerLock.unlock() }
        return tracker.consecutiveEmpty
    }

    /// 系统睡眠/唤醒或播放器启动后允许低频重试，不能因启动时连续空就永久放弃。
    func resetAvailability() {
        trackerLock.lock()
        tracker = MediaRemoteAvailabilityTracker(emptyThreshold: tracker.emptyThreshold)
        trackerLock.unlock()
    }

    private func record(_ hasData: Bool) {
        trackerLock.lock()
        tracker.record(hasData: hasData)
        trackerLock.unlock()
    }

    struct Track {
        var title: String
        var artist: String
        var isPlaying: Bool
    }

    /// 异步读取当前「正在播放」信息，回调固定回主线程。
    ///
    /// ⚠️ 踩过的坑（两次崩溃都出在这里）：把 Swift 闭包字面量直接传给 C 函数时，
    /// 编译器按 **@noescape** 处理，而 MediaRemote 是 dispatch_async 之后才调用它 ——
    /// Debug 构建会直接崩「non-escaping closure has escaped」。
    /// 正确做法：把 block 存在**类的存储属性**里（天然是 escaping block），再传给 C 函数。
    func fetch(_ completion: @escaping (Track?) -> Void) {
        guard let getInfo else {
            record(false)
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let callback = NowPlayingCallback { [weak self] info in
            guard let info else {
                self?.record(false)
                completion(nil)
                return
            }
            let dict = info as NSDictionary
            let title = (dict["kMRMediaRemoteNowPlayingInfoTitle"] as? String) ?? ""
            let artist = (dict["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
            let rate = (dict["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? Double) ?? 1.0
            if title.isEmpty && artist.isEmpty {
                self?.record(false)
                completion(nil)
            } else {
                self?.record(true)
                completion(Track(title: title, artist: artist, isPlaying: rate > 0.001))
            }
        }
        liveCallbacks.append(callback)
        if liveCallbacks.count > 8 { liveCallbacks.removeFirst(liveCallbacks.count - 8) }

        queue.async { [weak self] in
            getInfo(DispatchQueue.main, callback.block)
            // 系统在无「正在播放」时可能永不回调：兜底超时，避免轮询卡死
            self?.queue.asyncAfter(deadline: .now() + 0.6) {
                DispatchQueue.main.async { callback.fireOnce(nil) }
            }
        }
    }

    /// 保活：block 由 C 侧 dispatch 持有，本地也留一个强引用，防止提前释放。
    private var liveCallbacks: [NowPlayingCallback] = []
}

/// 持有 MediaRemote 的 Objective-C block，并保证「真实回调」与「超时兜底」只生效一次。
private final class NowPlayingCallback {
    let block: @convention(block) (CFDictionary?) -> Void

    init(_ body: @escaping (CFDictionary?) -> Void) {
        let once = OnceFlag()
        block = { info in
            guard once.consume() else { return }
            body(info)
        }
    }

    func fireOnce(_ info: CFDictionary?) {
        block(info)
    }
}

private final class OnceFlag {
    private var fired = false
    private let lock = NSLock()

    func consume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

// MARK: - 系统媒体监听

/// 实时获取当前播放的「歌手 + 歌名」，归一化后产出 `SongIdentity`。
///
/// 取数路径（v1.3.4 起）：
/// 1. **流媒体适配器**（`MediaRemoteAdapterClient`，perl 托管 → 事件驱动，覆盖全部播放器）
/// 2. MediaRemote 直连（macOS ≤ 15.3 有效；15.4+ 基本恒空，靠连续空数据判定降级）
/// 3. AppleScript（Music / Spotify）
/// 4. 播放器窗口标题（最后兜底，解析质量最差）
///
/// 1 失败（自检不通过 / 反复退出）时自动落回 2 → 3 → 4，不需要用户干预。
final class MediaMonitor {

    /// 当前曲目变化时回调（主线程）。nil = 当前没有可识别的歌曲。
    var onChange: ((SongIdentity?) -> Void)?

    // 以下状态全部只在主线程访问。Timer、adapter 回调、bridge 回调和
    // AppleScript 完成回调都统一回到主线程后再修改。
    private(set) var current: SongIdentity?
    private(set) var lastSource: String = "未启动"

    let adapter: MediaRemoteAdapterClient
    private let bridge = MediaRemoteBridge()
    private let appleScriptQueue = DispatchQueue(label: "guckey.media.applescript", qos: .utility)
    private var timer: Timer?
    private let pollInterval: TimeInterval = 2.0
    private var lastEmittedKey: String = ""
    private var started = false

    /// legacy 请求代次：adapter 进入 streaming 或收到新事件后，旧 legacy 结果立即失效。
    private var legacyGeneration: UInt64 = 0
    private var legacyInFlightGeneration: UInt64?
    private var lastLegacyAttempt = Date.distantPast
    private var lastRecoveryAttempt = Date.distantPast

    /// adapter 探针单飞，并用事件序号拒绝“慢探针覆盖新 stream 事件”。
    private let adapterSilenceTimeout: TimeInterval = 45
    private let mediaRemoteRecoveryInterval: TimeInterval = 30
    private var lastProbeAt = Date.distantPast
    private var lastAdapterTrack: MediaRemoteAdapterClient.Track?
    private var probeInFlight = false
    private var probeRequestID: UInt64 = 0
    private var adapterEventSequence: UInt64 = 0

    init(adapter: MediaRemoteAdapterClient = MediaRemoteAdapterClient()) {
        self.adapter = adapter
    }

    var isMediaRemoteAvailable: Bool { bridge.isAvailable }

    var preferredSourceLabel: String {
        if adapter.isUsable { return "流媒体适配器" }
        return bridge.isAvailable ? "MediaRemote" : "降级（AppleScript / 窗口标题）"
    }

    func start() {
        guard !started else { return }
        started = true

        adapter.onTrack = { [weak self] track in
            self?.handleAdapterTrack(track, fromProbe: false)
        }
        adapter.onStatusChange = { [weak self] status in
            self?.handleAdapterStatus(status)
        }
        adapter.start()

        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer?.tolerance = 0.4
        tick()
    }

    func stop() {
        started = false
        legacyGeneration &+= 1
        legacyInFlightGeneration = nil
        probeRequestID &+= 1
        probeInFlight = false
        timer?.invalidate()
        timer = nil
        adapter.stop()
    }

    func refreshNow() {
        if adapter.isStreaming {
            probeAdapterOnDemand()
        } else {
            tick()
        }
    }

    // MARK: 状态与定时

    private func handleAdapterStatus(_ status: MediaRemoteAdapterClient.Status) {
        guard started else { return }
        switch status {
        case .failed(let reason):
            legacyGeneration &+= 1
            legacyInFlightGeneration = nil
            probeRequestID &+= 1
            probeInFlight = false
            lastSource = "降级（\(reason)）"
            pollLegacyChain()
        case .streaming:
            legacyGeneration &+= 1
            legacyInFlightGeneration = nil
            lastSource = "流媒体适配器"
        case .checking:
            lastSource = "适配器自检中"
        case .idle:
            break
        }
    }

    private func tick() {
        guard started else { return }
        if adapter.isStreaming {
            if let track = lastAdapterTrack, !track.title.isEmpty || !track.artist.isEmpty {
                lastSource = "流媒体适配器"
            } else {
                lastSource = "流媒体适配器（无曲目）"
            }
            checkAdapterSilence()
            return
        }
        pollLegacyChain()
    }

    private func checkAdapterSilence() {
        guard current != nil, !probeInFlight else { return }
        let last = adapter.lastEventAt ?? Date.distantPast
        guard Date().timeIntervalSince(last) >= adapterSilenceTimeout else { return }
        guard Date().timeIntervalSince(lastProbeAt) >= adapterSilenceTimeout else { return }
        probeAdapterOnDemand()
    }

    private func probeAdapterOnDemand() {
        guard started, adapter.isStreaming, !probeInFlight else { return }
        probeInFlight = true
        probeRequestID &+= 1
        let requestID = probeRequestID
        let eventSequence = adapterEventSequence
        lastProbeAt = Date()

        adapter.probeOnce { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.started else { return }
                if self.probeRequestID == requestID { self.probeInFlight = false }
                guard self.adapter.isStreaming,
                      self.probeRequestID == requestID,
                      self.adapterEventSequence == eventSequence else { return }
                switch result {
                case .success(let track):
                    self.handleAdapterTrack(track, fromProbe: true)
                case .failure(let error):
                    if let probeError = error as? MediaRemoteAdapterClient.ProbeError,
                       case .busy = probeError {
                        return
                    }
                    // 探针失败只更新诊断，不清空当前歌曲。
                    self.lastSource = "流媒体适配器（探针失败）"
                }
            }
        }
    }

    // MARK: adapter 主链路

    private func handleAdapterTrack(_ track: MediaRemoteAdapterClient.Track?, fromProbe: Bool) {
        guard started else { return }
        if !fromProbe {
            adapterEventSequence &+= 1
            legacyGeneration &+= 1
            legacyInFlightGeneration = nil
        } else {
            guard adapter.isStreaming else { return }
        }
        lastAdapterTrack = track
        guard let track, !track.title.isEmpty || !track.artist.isEmpty else {
            lastSource = adapter.isStreaming ? "流媒体适配器（无曲目）" : "不可用"
            emit(title: "", artist: "", isPlaying: false)
            return
        }
        lastSource = "流媒体适配器"
        emit(title: track.title, artist: track.artist, isPlaying: track.isPlaying, bundleID: track.bundleID)
    }

    // MARK: legacy 兜底链路

    private func isCurrentLegacy(_ generation: UInt64) -> Bool {
        started && legacyGeneration == generation && legacyInFlightGeneration == generation && !adapter.isStreaming
    }

    private func pollLegacyChain() {
        guard started, !adapter.isStreaming, legacyInFlightGeneration == nil else { return }
        lastLegacyAttempt = Date()
        legacyGeneration &+= 1
        let generation = legacyGeneration
        legacyInFlightGeneration = generation

        let now = Date()
        if bridge.hasSymbols, !bridge.isAvailable,
           now.timeIntervalSince(lastRecoveryAttempt) >= mediaRemoteRecoveryInterval {
            bridge.resetAvailability()
            lastRecoveryAttempt = now
        }

        if bridge.isAvailable {
            bridge.fetch { [weak self] track in
                DispatchQueue.main.async {
                    guard let self, self.isCurrentLegacy(generation) else { return }
                    if let track, !track.title.isEmpty {
                        self.lastSource = "MediaRemote"
                        self.emit(title: track.title, artist: track.artist, isPlaying: track.isPlaying)
                        self.legacyInFlightGeneration = nil
                        return
                    }
                    self.fallbackAfterMediaRemoteMiss(generation)
                }
            }
        } else {
            fallbackAfterMediaRemoteMiss(generation)
        }
    }

    private func fallbackAfterMediaRemoteMiss(_ generation: UInt64) {
        guard isCurrentLegacy(generation) else { return }
        let musicRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.Music" && $0.isFinishedLaunching
        }
        let spotifyRunning = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.spotify.client" && $0.isFinishedLaunching
        }

        appleScriptQueue.async { [weak self] in
            let apple = Self.appleScriptNowPlaying(musicRunning: musicRunning, spotifyRunning: spotifyRunning)
            DispatchQueue.main.async {
                guard let self, self.isCurrentLegacy(generation) else { return }
                if let apple {
                    self.lastSource = "AppleScript"
                    self.emit(title: apple.title, artist: apple.artist, isPlaying: apple.isPlaying)
                    self.legacyInFlightGeneration = nil
                    return
                }
                if let window = Self.windowTitleNowPlaying() {
                    self.lastSource = "窗口标题"
                    self.emit(title: window.title, artist: window.artist, isPlaying: true)
                } else {
                    self.lastSource = self.bridge.hasSymbols && self.bridge.isAvailable ? "MediaRemote（无曲目）" : "不可用"
                    self.emit(title: "", artist: "", isPlaying: false)
                }
                self.legacyInFlightGeneration = nil
            }
        }
    }

    private func emit(title: String, artist: String, isPlaying: Bool, bundleID: String? = nil) {
        guard !title.isEmpty || !artist.isEmpty else {
            if current != nil {
                current = nil
                lastEmittedKey = ""
                onChange?(nil)
            }
            return
        }
        let identity = SongIdentity(rawTitle: title, rawArtist: artist,
                                    sourceBundleID: bundleID
                                        ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        guard identity.hasUsableMetadata else { return }
        if identity.storageKey == lastEmittedKey { return }
        lastEmittedKey = identity.storageKey
        current = identity
        onChange?(identity)
    }

    // MARK: AppleScript 兜底（后台串行执行）

    private static func appleScriptNowPlaying(musicRunning: Bool,
                                              spotifyRunning: Bool) -> (title: String, artist: String, isPlaying: Bool)? {
        if musicRunning {
            let src = """
            tell application "Music"
                if player state is playing then
                    set t to name of current track
                    set a to artist of current track
                    return t & "\\n" & a
                end if
            end tell
            """
            if let out = runAppleScript(src), !out.isEmpty {
                let parts = out.components(separatedBy: "\n")
                return (parts.first ?? "", parts.count > 1 ? parts[1] : "", true)
            }
        }

        if spotifyRunning {
            let src = """
            tell application "Spotify"
                if player state is playing then
                    set t to name of current track
                    set a to artist of current track
                    return t & "\\n" & a
                end if
            end tell
            """
            if let out = runAppleScript(src), !out.isEmpty {
                let parts = out.components(separatedBy: "\n")
                return (parts.first ?? "", parts.count > 1 ? parts[1] : "", true)
            }
        }
        return nil
    }

    private static func runAppleScript(_ source: String) -> String? {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&error)
        if error != nil { return nil }
        return result.stringValue
    }

    // MARK: 窗口标题兜底

    private static let playerHints = [
        "qqmusic", "qq音乐", "kugou", "酷狗", "netease", "cloudmusic", "网易云",
        "spotify", "applemusic", "music", "karaoke", "kg.qq"
    ]

    private static func windowTitleNowPlaying() -> (title: String, artist: String)? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var best: String?
        for window in info {
            let owner = (window[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            let title = (window[kCGWindowName as String] as? String ?? "")
            let layer = (window[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0, title.count >= 2, !owner.isEmpty else { continue }
            guard playerHints.contains(where: { owner.contains($0) }) else { continue }
            if best == nil || title.contains(" - ") { best = title }
        }
        guard let best, !best.isEmpty else { return nil }
        let parsed = SongIdentityNormalizer.parseRawTitle(best)
        return (parsed.title, parsed.artist)
    }
}
