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
                callback.fireOnce(nil)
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

    private(set) var current: SongIdentity?
    private(set) var lastSource: String = "未启动"

    let adapter: MediaRemoteAdapterClient
    private let bridge = MediaRemoteBridge()
    private var timer: Timer?
    private var pollInterval: TimeInterval = 2.0
    private var inFlight = false
    private var lastEmittedKey: String = ""
    private var started = false

    /// adapter 静默多久后认为「可能没有在播」并打一次 `get` 探针。
    /// 播放中的曲目 elapsedTime 每秒变一次，正常不会静默这么久。
    private let adapterSilenceTimeout: TimeInterval = 45
    private var lastProbeAt = Date.distantPast
    private var lastAdapterTrack: MediaRemoteAdapterClient.Track?

    init(adapter: MediaRemoteAdapterClient = MediaRemoteAdapterClient()) {
        self.adapter = adapter
    }

    var isMediaRemoteAvailable: Bool { bridge.isAvailable }

    /// 启动时界面显示的首选来源（真正在用的那条链路）。
    var preferredSourceLabel: String {
        if adapter.isUsable { return "流媒体适配器" }
        return bridge.isAvailable ? "MediaRemote" : "降级（AppleScript / 窗口标题）"
    }

    func start() {
        guard !started else { return }
        started = true

        adapter.onTrack = { [weak self] track in self?.handleAdapterTrack(track) }
        adapter.onStatusChange = { [weak self] status in
            guard let self else { return }
            switch status {
            case .failed(let reason):
                self.lastSource = "降级（\(reason)）"
                // 立即走一次兜底链路，别让界面空等到下一轮定时。
                self.pollLegacyChain()
            case .streaming:
                self.lastSource = "流媒体适配器"
            case .checking:
                self.lastSource = "适配器自检中"
            case .idle:
                break
            }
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
        timer?.invalidate()
        timer = nil
        adapter.stop()
    }

    /// 切歌 / 用户点「立即刷新」时调用，绕过下一轮定时。
    func refreshNow() {
        if adapter.isStreaming {
            probeAdapterOnDemand()
        } else {
            tick()
        }
    }

    // MARK: 定时

    private func tick() {
        if adapter.isStreaming {
            // 主链路在工作：不再去打已经失效的 MediaRemote / AppleScript，
            // 只做静默兜底（暂停 vs 播放器已退出）。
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
        guard current != nil else { return }
        let last = adapter.lastEventAt ?? Date.distantPast
        let silentFor = Date().timeIntervalSince(last)
        guard silentFor >= adapterSilenceTimeout else { return }
        guard Date().timeIntervalSince(lastProbeAt) >= adapterSilenceTimeout else { return }
        probeAdapterOnDemand()
    }

    private func probeAdapterOnDemand() {
        lastProbeAt = Date()
        adapter.probeOnce { [weak self] track in
            guard let self else { return }
            self.handleAdapterTrack(track)
        }
    }

    // MARK: 主链路（adapter）

    private func handleAdapterTrack(_ track: MediaRemoteAdapterClient.Track?) {
        lastAdapterTrack = track
        guard let track, !track.title.isEmpty || !track.artist.isEmpty else {
            lastSource = adapter.isStreaming ? "流媒体适配器（无曲目）" : "不可用"
            emit(title: "", artist: "", isPlaying: false)
            return
        }
        lastSource = "流媒体适配器"
        emit(title: track.title, artist: track.artist, isPlaying: track.isPlaying, bundleID: track.bundleID)
    }

    // MARK: 兜底链路

    private func pollLegacyChain() {
        guard !inFlight else { return }
        inFlight = true

        if bridge.isAvailable {
            bridge.fetch { [weak self] track in
                guard let self else { return }
                if let track, !track.title.isEmpty {
                    self.lastSource = "MediaRemote"
                    self.emit(title: track.title, artist: track.artist, isPlaying: track.isPlaying)
                    self.inFlight = false
                    return
                }
                self.fallbackAfterMediaRemoteMiss()
            }
        } else {
            fallbackAfterMediaRemoteMiss()
        }
    }

    private func fallbackAfterMediaRemoteMiss() {
        if let apple = Self.appleScriptNowPlaying() {
            lastSource = "AppleScript"
            emit(title: apple.title, artist: apple.artist, isPlaying: apple.isPlaying)
            inFlight = false
            return
        }
        if let window = Self.windowTitleNowPlaying() {
            lastSource = "窗口标题"
            emit(title: window.title, artist: window.artist, isPlaying: true)
        } else {
            lastSource = bridge.hasSymbols && bridge.isAvailable ? "MediaRemote（无曲目）" : "不可用"
            emit(title: "", artist: "", isPlaying: false)
        }
        inFlight = false
    }

    /// 只有归一化键变化时才回调，避免每 2 秒刷一次 UI / 触发静默期。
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

    // MARK: AppleScript 兜底

    private static func appleScriptNowPlaying() -> (title: String, artist: String, isPlaying: Bool)? {
        // Music.app
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.Music" }),
           running.isFinishedLaunching {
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

        // Spotify
        if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.spotify.client" }) {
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
            let title = window[kCGWindowName as String] as? String ?? ""
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0, title.count >= 2, !owner.isEmpty else { continue }
            guard playerHints.contains(where: { owner.contains($0) }) else { continue }
            if best == nil || title.contains(" - ") { best = title }
        }
        guard let best, !best.isEmpty else { return nil }
        let parsed = SongIdentityNormalizer.parseRawTitle(best)
        return (parsed.title, parsed.artist)
    }
}
