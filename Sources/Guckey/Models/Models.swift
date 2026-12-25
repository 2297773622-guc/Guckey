import Foundation

// MARK: - 调性模型

/// 12 个音级。rawValue 即 pitch class（C = 0 ... B = 11）。
enum PitchClass: Int, Codable, CaseIterable, Identifiable, Hashable {
    case C = 0, CSharp, D, DSharp, E, F, FSharp, G, GSharp, A, ASharp, B

    var id: Int { rawValue }

    /// 悬浮窗大字显示用的音名（英文，符合音乐软件习惯）。
    var symbol: String {
        ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"][rawValue]
    }

    /// 日志 / 数据库里用的平坦化音名。
    var ascii: String {
        ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"][rawValue]
    }

    /// 云端库 / 预设里可能出现的各种写法 → pitch class。
    static func parse(_ raw: String) -> PitchClass? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "b")
            .replacingOccurrences(of: "＃", with: "#")
        let table: [String: PitchClass] = [
            "c": .C, "c#": .CSharp, "db": .CSharp,
            "d": .D, "d#": .DSharp, "eb": .DSharp,
            "e": .E, "fb": .E, "e#": .F,
            "f": .F, "f#": .FSharp, "gb": .FSharp,
            "g": .G, "g#": .GSharp, "ab": .GSharp,
            "a": .A, "a#": .ASharp, "bb": .ASharp,
            "b": .B, "cb": .B
        ]
        if let hit = table[s] { return hit }
        // 纯数字（0...11）也接受，方便 SQLite / 表格直接存 int
        if let n = Int(s), (0..<12).contains(n) { return PitchClass(rawValue: n) }
        return nil
    }
}

enum KeyMode: String, Codable, CaseIterable, Identifiable, Hashable {
    case major = "Major"
    case minor = "Minor"

    var id: String { rawValue }
    var chinese: String { self == .major ? "大调" : "小调" }

    /// 相对根音的半音音级集合 —— 大调 / 自然小调。
    /// 用于检测侧的色度模板匹配，不作为 MIDI 输出依据。
    var scaleIntervals: [Int] {
        switch self {
        case .major: return [0, 2, 4, 5, 7, 9, 11]
        case .minor: return [0, 2, 3, 5, 7, 8, 10]
        }
    }

    /// 云端 / 插件里可能出现的大小调写法。
    static func parse(_ raw: String) -> KeyMode? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("maj") || s == "大调" || s == "0" { return .major }
        if s.hasPrefix("min") || s.hasPrefix("nat") || s == "小调" || s == "1" { return .minor }
        return nil
    }
}

struct KeySignature: Codable, Hashable, Identifiable, CustomStringConvertible {
    var root: PitchClass
    var mode: KeyMode

    var id: String { "\(root.ascii)_\(mode.rawValue)" }
    /// 例："A Minor"
    var displayName: String { "\(root.symbol) \(mode.rawValue)" }
    var description: String { displayName }
    var chineseName: String { "\(root.symbol) \(mode.chinese)" }

    /// 该调的全部可用音级（pitch class）。
    var scalePitchClasses: [Int] {
        mode.scaleIntervals.map { (root.rawValue + $0) % 12 }
    }

    static let all: [KeySignature] = PitchClass.allCases.flatMap { root in
        KeyMode.allCases.map { KeySignature(root: root, mode: $0) }
    }

    static let `default` = KeySignature(root: .A, mode: .minor)

    /// 兼容云端脏数据：root 可以是 "A" / "a#" / 9 / "A Minor"，scale 可以是 "major" / 1 / "Minor"。
    static func parse(root: String?, scale: String?) -> KeySignature? {
        var rootRaw = (root ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var modeRaw = (scale ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // "A Minor" 这种把调式塞进 root 的写法
        if modeRaw.isEmpty, let space = rootRaw.firstIndex(of: " ") {
            modeRaw = String(rootRaw[rootRaw.index(after: space)...])
            rootRaw = String(rootRaw[..<space])
        }
        guard let pc = PitchClass.parse(rootRaw) else { return nil }
        // 缺调式时按大调处理（云端表里 scale 允许为空）
        let mode = KeyMode.parse(modeRaw) ?? .major
        return KeySignature(root: pc, mode: mode)
    }
}

// MARK: - 基调来源

/// 三级决策的结果来源。UI 用不同颜色标识：绿=手动、蓝=云端、黄=AI。
enum KeySource: String, Codable, CaseIterable, Identifiable {
    case manual
    case cloud
    case ai

    var id: String { rawValue }

    var label: String {
        switch self {
        case .manual: return "手动"
        case .cloud: return "云端"
        case .ai: return "AI"
        }
    }

    var shortLabel: String {
        switch self {
        case .manual: return "MANUAL"
        case .cloud: return "CLOUD"
        case .ai: return "AI"
        }
    }

    var systemImage: String {
        switch self {
        case .manual: return "hand.point.up.left.fill"
        case .cloud: return "cloud.fill"
        case .ai: return "waveform"
        }
    }

    /// 0 = 最高优先级。用于断言「手动 > 云端 > AI」。
    var priority: Int {
        switch self {
        case .manual: return 0
        case .cloud: return 1
        case .ai: return 2
        }
    }

    /// 静态说明：只描述「这一级是什么」，不反映当前是否命中。
    /// 用于悬浮窗的兜底文案与 `KeyResult.detail` 缺省值。
    var explanation: String {
        switch self {
        case .manual: return "本地手动记录命中，基调已锁定，不再接受云端 / AI 的波动"
        case .cloud: return "命中云端曲库缓存，已锁定"
        case .ai: return "前两级未命中，由实时音频分析给出（已过稳定化）"
        }
    }

    /// 概览页「三级决策」卡片每一行的实时状态。
    ///
    /// 以前这里显示的是 `explanation`（静态定义），不管实际有没有命中都写着「命中…」，
    /// 看起来像三条都生效了。现在按真实情况给出「已命中 / 未命中 / 跳过 / 分析中 / 等待」。
    func liveStatus(active: KeySource?,
                    hasSong: Bool,
                    isDetectionPaused: Bool = false,
                    silenceRemaining: Double = 0,
                    sampleCount: Int = 0,
                    isAICacheHit: Bool = false) -> DecisionStageStatus {
        switch self {
        case .manual:
            if active == .manual {
                return .init(phase: .hit, text: "已命中 · 本地手动记录，基调已锁定")
            }
            if !hasSong {
                return .init(phase: .idle, text: "等待媒体信息…")
            }
            return .init(phase: .missed, text: "未命中 · 本地没有这首歌的手动记录")

        case .cloud:
            if active == .cloud {
                return .init(phase: .hit, text: "已命中 · 云端曲库缓存，已锁定")
            }
            if active == .manual {
                return .init(phase: .skipped, text: "跳过 · 已被手动记录锁定")
            }
            if !hasSong {
                return .init(phase: .idle, text: "等待媒体信息…")
            }
            if active == .ai {
                return .init(phase: .missed, text: "未命中 · 已交由 AI 实时分析")
            }
            return .init(phase: .missed, text: "未命中 · 云端曲库没有这首歌")

        case .ai:
            if active == .ai {
                if isAICacheHit {
                    return .init(phase: .hit, text: "已命中 · AI 自动缓存（上次稳定结果）")
                }
                return .init(phase: .hit, text: "已命中 · 实时音频分析（已过稳定化）")
            }
            if active == .manual || active == .cloud {
                return .init(phase: .skipped, text: "未启用 · 前两级已锁定")
            }
            if !hasSong {
                return .init(phase: .idle, text: "等待媒体信息…")
            }
            if isDetectionPaused {
                return .init(phase: .idle, text: "已暂停检测")
            }
            if silenceRemaining > 0 {
                return .init(phase: .analyzing,
                             text: String(format: "分析中 · 切歌静默期剩余 %.0f s", ceil(silenceRemaining)))
            }
            return .init(phase: .analyzing, text: "分析中 · 已采 \(sampleCount) 帧，等待稳定")
        }
    }
}

// MARK: - 三级决策行的实时状态

enum DecisionStagePhase: Equatable {
    /// 本级命中，当前基调由它给出。
    case hit
    /// 被更高优先级挡住，没有参与。
    case skipped
    /// 查过了，但这一级没有这首歌。
    case missed
    /// 正在分析（AI）。
    case analyzing
    /// 没有媒体信息 / 检测暂停。
    case idle
}

struct DecisionStageStatus: Equatable {
    let phase: DecisionStagePhase
    let text: String
}

// MARK: - 歌曲标识（归一化）

/// 歌曲标识：`歌手_歌名` 归一化之后的字符串。
///
/// 本版本已**放弃音频指纹**：所有匹配都基于归一化后的 `[歌手]_[歌名]`，
/// 这样手动记录、云端曲库、AI 自动缓存三张表共用同一个主键。
struct SongIdentity: Codable, Hashable, Identifiable {
    /// 归一化后的歌名（已剥离「伴奏 / Live / Remix」等干扰词）。
    var title: String
    /// 归一化后的歌手。
    var artist: String
    var sourceBundleID: String?
    /// 原始标题（流媒体原样，**只用于展示**）。
    var rawTitle: String?
    /// 原始歌手（流媒体原样，**只用于展示**）。
    var rawArtist: String?

    var id: String { storageKey }

    init(title: String,
         artist: String,
         sourceBundleID: String? = nil,
         rawTitle: String? = nil,
         rawArtist: String? = nil) {
        self.title = title
        self.artist = artist
        self.sourceBundleID = sourceBundleID
        self.rawTitle = rawTitle
        self.rawArtist = rawArtist
    }

    /// 从系统媒体信息构造，内部完成归一化。
    init(rawTitle: String, rawArtist: String, sourceBundleID: String? = nil) {
        let normalized = SongIdentityNormalizer.normalize(title: rawTitle, artist: rawArtist)
        self.title = normalized.title
        self.artist = normalized.artist
        self.sourceBundleID = sourceBundleID
        self.rawTitle = rawTitle
        self.rawArtist = rawArtist
    }

    /// 三级缓存表的主键。例：`周杰伦_晴天`
    var storageKey: String { SongIdentityNormalizer.key(title: title, artist: artist) }

    /// 反向键（`歌名_歌手`）。
    /// 媒体信息只有标题、无法确定「歌名 - 歌手」还是「歌手 - 歌名」时，
    /// 命中查询会同时试正反两种顺序，避免仅仅因为拆分顺序不同就匹配不上。
    var alternateStorageKey: String { SongIdentityNormalizer.key(title: artist, artist: title) }

    var displayName: String {
        if title.isEmpty && artist.isEmpty { return "未识别到歌曲 / 音源" }
        if artist.isEmpty { return title }
        if title.isEmpty { return artist }
        return "\(title) — \(artist)"
    }

    // MARK: 展示用（不影响任何匹配）

    /// 展示用歌名：优先流媒体原始值，缺失才退回归一化值。
    var shownTitle: String {
        let raw = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? title : raw
    }

    /// 展示用歌手：同上。
    var shownArtist: String {
        let raw = rawArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? artist : raw
    }

    /// 悬浮窗显示名：与流媒体平台一致的「歌名 - 歌手」。
    ///
    /// 归一化后的 `title` 为了匹配把空格、括号、大小写全抹掉了
    /// （`Shape of You (feat. …)` → `shapeofyou`），直接拿去显示会面目全非。
    /// 这里只读 `rawTitle` / `rawArtist`，**不参与** `storageKey` 计算。
    var platformName: String {
        let t = shownTitle
        let a = shownArtist
        if t.isEmpty && a.isEmpty { return "未识别到歌曲 / 音源" }
        if a.isEmpty { return t }
        if t.isEmpty { return a }
        return "\(t) - \(a)"
    }

    var hasUsableMetadata: Bool { !title.isEmpty || !artist.isEmpty }
}

// MARK: - 检测结果与状态

enum DetectionMode: String, Codable, CaseIterable, Identifiable {
    case liveAI   // 模式 A：AI 智能基调（麦克风 / 线路输入实时分析）
    case player   // 模式 B：伴奏播放器（ScreenCaptureKit 系统音频 / BlackHole）

    var id: String { rawValue }
    var label: String {
        switch self {
        case .liveAI: return "AI 实时输入"
        case .player: return "伴奏播放器"
        }
    }
}

struct KeyResult: Codable {
    var key: KeySignature
    var confidence: Double       // 0...1
    var timestamp: Date
    var source: KeySource
    /// 三级决策的文字说明（命中方式 / 匹配距离 / 稳定化统计）。
    var detail: String?
    /// 最佳调与次优调的相关性差异；用于拒绝相对大小调等歧义结果。
    var margin: Double?
    /// 音频分析时的单调时钟时间，避免主线程拥堵扭曲稳定化窗口。
    var monotonicTimestamp: TimeInterval
    /// AI 自动缓存可以绕过实时分析的切歌静默期。
    var isAICache: Bool = false

    init(key: KeySignature,
         confidence: Double,
         timestamp: Date = Date(),
         source: KeySource,
         detail: String? = nil,
         margin: Double? = nil,
         monotonicTimestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
         isAICache: Bool = false) {
        self.key = key
        self.confidence = confidence
        self.timestamp = timestamp
        self.source = source
        self.detail = detail
        self.margin = margin
        self.monotonicTimestamp = monotonicTimestamp
        self.isAICache = isAICache
    }
}

extension KeyResult {
    enum CodingKeys: String, CodingKey {
        case key, confidence, timestamp, source, detail, margin, monotonicTimestamp, isAICache
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(KeySignature.self, forKey: .key)
        confidence = try c.decode(Double.self, forKey: .confidence)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        source = try c.decode(KeySource.self, forKey: .source)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        margin = try c.decodeIfPresent(Double.self, forKey: .margin)
        monotonicTimestamp = try c.decodeIfPresent(TimeInterval.self, forKey: .monotonicTimestamp)
            ?? ProcessInfo.processInfo.systemUptime
        isAICache = try c.decodeIfPresent(Bool.self, forKey: .isAICache) ?? false
    }
}

/// 悬浮窗状态灯：检测中（黄）/ 已同步（绿）/ MIDI 未连接或异常（红）/ 已暂停（灰）。
enum SyncStatus: String, Identifiable {
    case detecting, synced, midiError, paused
    var id: String { rawValue }
    var label: String {
        switch self {
        case .detecting: return "检测中"
        case .synced: return "已同步"
        case .midiError: return "MIDI 异常"
        case .paused: return "已暂停"
        }
    }
}

enum DetectorState: String {
    case idle, starting, running, paused, failed
}

// MARK: - 本地缓存表记录

/// 第一级：手动更正记录。**永远不被云端同步覆盖**。
struct ManualKeyRecord: Codable, Identifiable, Equatable {
    var songKey: String
    var title: String
    var artist: String
    var key: KeySignature
    var updatedAt: Date

    var id: String { songKey }
}

/// 第二级：云端数据表曲库的本地缓存行。
struct CloudSong: Codable, Identifiable, Equatable {
    var id: String
    var songName: String
    var artist: String
    var key: KeySignature
    /// 原样保留云端 `updated_at` 字符串，用于增量拉取的 gt 过滤。
    var updatedAt: String
    /// 归一化后的查询键（写入时算好，避免每次查询重算）。
    var songKey: String
}

/// 第三级：AI 稳定结果的自动缓存。不覆盖手动 / 云端。
struct AutoKeyRecord: Codable, Identifiable, Equatable {
    var songKey: String
    var title: String
    var artist: String
    var key: KeySignature
    var hits: Int
    var updatedAt: Date

    var id: String { songKey }
}

/// 云端匹配结果（精准 / 模糊）。
struct CloudMatch: Equatable {
    enum Kind: String { case exact, fuzzy }
    var song: CloudSong
    var kind: Kind
    /// 模糊匹配时是编辑距离；精准匹配为 0。
    var distance: Int

    var detail: String {
        kind == .exact ? "云端精准匹配" : "云端模糊匹配（编辑距离 \(distance)）"
    }
}

/// 增量同步状态（持久化在 SQLite 的 sync_state 表）。
struct SyncState: Equatable {
    var lastUpdatedAt: String?
    var lastSyncAt: Date?
    var cachedCount: Int
    var lastError: String?

    static let empty = SyncState(lastUpdatedAt: nil, lastSyncAt: nil, cachedCount: 0, lastError: nil)
}

/// 内置的云端曲库连接。
///
/// 连接参数**不写进源码**。仓库里只有 `Resources/CloudConfig.example.json` 占位模板，
/// 真实凭据放在本地文件里（查找顺序见 `candidateURLs()`），不会进版本库：
///
///   1. `~/Library/Application Support/Guckey/CloudConfig.json`（推荐）
///   2. App 包内 `Contents/Resources/CloudConfig.json`（仅限私有测试包）
///
/// 两个都找不到时全部留空 —— App 照常启动，只是云端库显示「未配置」，
/// 用户可以在「云端库 → 高级设置」里手动填自己的应用。
enum BuiltinCloud {
    static let appID = config.appID ?? ""
    static let appSecret = config.appSecret ?? ""
    static let link = config.link ?? ""
    static let tableID = config.tableID ?? ""

    private struct Payload: Decodable {
        var appID: String?
        var appSecret: String?
        var link: String?
        var tableID: String?
    }

    private static let config = load()

    private static func load() -> Payload {
        for url in candidateURLs() {
            guard let data = try? Data(contentsOf: url),
                  let payload = try? JSONDecoder().decode(Payload.self, from: data) else { continue }
            return payload
        }
        return Payload()
    }

    private static func candidateURLs() -> [URL] {
        var urls: [URL] = []
        if let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                   in: .userDomainMask).first {
            urls.append(support.appendingPathComponent("Guckey/CloudConfig.json"))
        }
        if let resource = Bundle.main.resourceURL {
            urls.append(resource.appendingPathComponent("CloudConfig.json"))
        }
        return urls
    }
}

/// 云端数据表连接配置。
///
/// 主程序只需要读权限：一个应用 + 一张表，加一条链接就够了。
struct CloudConfig: Codable, Equatable {
    /// 云端开放平台「凭证与基础信息」里的 App ID。
    var appID: String = BuiltinCloud.appID
    /// 同一个页面里的 App Secret。
    var appSecret: String = BuiltinCloud.appSecret
    /// 数据表链接，`/base/…` 与 `/wiki/…` 都认。
    var link: String = BuiltinCloud.link
    /// 要读的数据表；留空则用第一张。
    var tableID: String = BuiltinCloud.tableID
    /// App 启动时自动同步一次。
    var autoSyncOnLaunch: Bool = true

    var isReady: Bool {
        !appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !appSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 空字段回落到内置值，保证老配置（或误清空）也能直接用。
    func normalized() -> CloudConfig {
        var value = self
        if value.appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value.appID = BuiltinCloud.appID }
        if value.appSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value.appSecret = BuiltinCloud.appSecret }
        if value.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value.link = BuiltinCloud.link }
        if value.tableID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value.tableID = BuiltinCloud.tableID }
        return value
    }

    /// 只留「用户真正改过」的部分：与内置值相同的字段一律清空。
    /// 高级设置展开时用这份数据，免得把内部地址又抄到界面上。
    func strippingBuiltin() -> CloudConfig {
        var value = self
        if value.appID.trimmingCharacters(in: .whitespacesAndNewlines) == BuiltinCloud.appID { value.appID = "" }
        if value.appSecret.trimmingCharacters(in: .whitespacesAndNewlines) == BuiltinCloud.appSecret { value.appSecret = "" }
        if value.link.trimmingCharacters(in: .whitespacesAndNewlines) == BuiltinCloud.link { value.link = "" }
        if value.tableID.trimmingCharacters(in: .whitespacesAndNewlines) == BuiltinCloud.tableID { value.tableID = "" }
        return value
    }

    /// 全空：展开高级设置时的初始草稿。
    static let blank = CloudConfig(appID: "", appSecret: "", link: "", tableID: "", autoSyncOnLaunch: true)
}

extension CloudConfig {
    enum CodingKeys: String, CodingKey {
        case appID, appSecret, link, tableID, autoSyncOnLaunch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appID = try c.decodeIfPresent(String.self, forKey: .appID) ?? BuiltinCloud.appID
        appSecret = try c.decodeIfPresent(String.self, forKey: .appSecret) ?? BuiltinCloud.appSecret
        link = try c.decodeIfPresent(String.self, forKey: .link) ?? BuiltinCloud.link
        tableID = try c.decodeIfPresent(String.self, forKey: .tableID) ?? BuiltinCloud.tableID
        autoSyncOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoSyncOnLaunch) ?? true
    }
}

// MARK: - AI 稳定化参数

/// 第三级（AI）专用的稳定化配置，全部可在「稳定化」页调整。
struct StabilizerConfig: Codable, Equatable {
    /// 滑动窗口长度（秒）。
    var windowSeconds: Double = 10
    /// 某调性在窗口内的占比阈值，超过才输出。
    var dominanceRatio: Double = 0.6
    /// 单帧置信度下限（Krumhansl 相关系数低于此值直接丢弃）。
    var minConfidence: Double = 0.7
    /// 首次锁定所需的最少样本数：防止窗口刚有 2–3 帧就抢锁（占比容易虚高）。
    var minSamplesForLock: Int = 6
    /// 迟滞：新调性必须连续保持的秒数。
    var switchHoldSeconds: Double = 3
    /// 迟滞：新调性置信度要比当前调性高出多少（相对比例）才允许切换。
    var switchConfidenceMargin: Double = 0.15
    /// 切歌后的静默期，不发送 MIDI CC。
    var startupSilenceSeconds: Double = 6
    /// 分析频段（带通），聚焦和弦与贝斯。
    var bandLowHz: Double = 60
    var bandHighHz: Double = 500
    /// 首次锁定至少需要的真实音频证据时长，避免短 burst 抢锁。
    var minEvidenceSeconds: Double = 2.0
    /// 最佳调与次优调的最小相关性差异；低于此值视为歧义。
    var minMargin: Double = 0.10

    static let `default` = StabilizerConfig()
}

extension StabilizerConfig {
    enum CodingKeys: String, CodingKey {
        case windowSeconds, dominanceRatio, minConfidence, minSamplesForLock
        case switchHoldSeconds, switchConfidenceMargin, startupSilenceSeconds
        case bandLowHz, bandHighHz, minEvidenceSeconds, minMargin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowSeconds = try c.decodeIfPresent(Double.self, forKey: .windowSeconds) ?? 10
        dominanceRatio = try c.decodeIfPresent(Double.self, forKey: .dominanceRatio) ?? 0.6
        minConfidence = try c.decodeIfPresent(Double.self, forKey: .minConfidence) ?? 0.7
        minSamplesForLock = try c.decodeIfPresent(Int.self, forKey: .minSamplesForLock) ?? 6
        switchHoldSeconds = try c.decodeIfPresent(Double.self, forKey: .switchHoldSeconds) ?? 3
        switchConfidenceMargin = try c.decodeIfPresent(Double.self, forKey: .switchConfidenceMargin) ?? 0.15
        startupSilenceSeconds = try c.decodeIfPresent(Double.self, forKey: .startupSilenceSeconds) ?? 6
        bandLowHz = try c.decodeIfPresent(Double.self, forKey: .bandLowHz) ?? 60
        bandHighHz = try c.decodeIfPresent(Double.self, forKey: .bandHighHz) ?? 500
        minEvidenceSeconds = try c.decodeIfPresent(Double.self, forKey: .minEvidenceSeconds) ?? 2.0
        minMargin = try c.decodeIfPresent(Double.self, forKey: .minMargin) ?? 0.10
    }
}

// MARK: - MIDI 映射模型

/// 基调输出固定为「宏控制 CC」。
///
/// 为什么是宏控制：Studio One 7 的插入效果器收不到 MIDI（真机实测），但
/// **宏旋钮是宿主参数**，能用 Control Link / MIDI 学习绑到外部控制器的 CC 上；
/// 宏旋钮再通过「添加目标」映射到插件的 Key / Scale 参数。
/// 于是链路是：本工具 → CC → 外部设备 → 宏旋钮 → 插件参数，
/// 插件本身不需要接收 MIDI，也不需要把 Key/Scale 暴露成 automation 参数。
/// 修音插件的「调式」参数差异。
///
/// 每个插件的 Scale 下拉都是一个固定长度的列表，Major / Minor 落在第几项各不相同，
/// 所以选插件比让用户数「调式参数总数」省事得多。
struct TuningPluginPreset: Identifiable, Hashable {
    let id: String
    let name: String
    /// 调式列表的总条目数（= MacroControlConfig.scaleSteps）。
    let scaleCount: Int
    /// Major 在列表里的位置，1 起。
    let majorIndex: Int
    /// Minor 在列表里的位置，1 起。
    let minorIndex: Int

    /// 顺序即下拉列表顺序；「自定义」由 UI 追加在最后。
    /// 注意：`id` 一旦发布就不能改（老用户配置里存的是它），改名只改 `name`。
    static let all: [TuningPluginPreset] = [
        TuningPluginPreset(id: "autotunepro", name: "Auto-Tune Pro (9/X)",
                           scaleCount: 29, majorIndex: 1, minorIndex: 2),
        TuningPluginPreset(id: "autotunepro11", name: "Auto-Tune Pro 11",
                           scaleCount: 15, majorIndex: 2, minorIndex: 3),
        TuningPluginPreset(id: "autotuneadvanced", name: "Auto-Tune Advanced",
                           scaleCount: 15, majorIndex: 2, minorIndex: 3),
        TuningPluginPreset(id: "autotune2026", name: "Auto-Tune (2026)",
                           scaleCount: 15, majorIndex: 2, minorIndex: 3),
        TuningPluginPreset(id: "wavestune", name: "Waves Tune Realtime",
                           scaleCount: 44, majorIndex: 3, minorIndex: 4),
        TuningPluginPreset(id: "toplinevocaltune", name: "Topline Vocal Tune",
                           scaleCount: 10, majorIndex: 2, minorIndex: 3)
    ]

    /// 早期版本把 id 存成了短名 "topline"，改名后旧配置仍要能解析出来，
    /// 否则老用户重启后插件选择会掉回「自定义」。
    private static let legacyIDs: [String: String] = ["topline": "toplinevocaltune"]

    static func find(_ id: String?) -> TuningPluginPreset? {
        guard let id, !id.isEmpty else { return nil }
        let resolved = legacyIDs[id] ?? id
        return all.first { $0.id == resolved }
    }
}

struct MacroControlConfig: Codable, Equatable {
    /// 发送通道（默认 1）。始终按这里填的单通道发送，不做多通道广播。
    var channel: Int = 1
    var rootCC: Int = 20
    var scaleCC: Int = 22
    /// 宏旋钮行程两端：第一档 / 最后一档对应的 CC 值。低 > 高 即为反向。
    var rootLow: Int = 0
    var rootHigh: Int = 127
    /// 宏旋钮在插件参数上跨过的档位数。Auto-Tune / WavesTune 的 Key 都是 12 档。
    var rootSteps: Int = 12
    var sendScale: Bool = true
    /// 当前选的修音插件（TuningPluginPreset.id）；空串 = 自定义档位数。
    var plugin: String = ""
    /// Scale 是「不定长列表」：Chromatic、Major、Minor…… 条目数随插件而异。
    /// 这里记总条目数，0…127 被等分成这么多档。
    var scaleSteps: Int = 3
    var scaleLow: Int = 0
    var scaleHigh: Int = 127
    var majorValue: Int = 64
    var minorValue: Int = 127
    /// 12 音级的逐项校准覆盖（键为音级 rawValue 的字符串，保证 JSON 里是对象）。
    var rootOverrides: [String: Int] = [:]
    /// 每条 CC 连发次数：个别宿主 / 控制链路对「同值 CC」不响应，连发提高命中率。
    var repeatCount: Int = 2
    var repeatGapMs: Int = 25

    func override(for root: PitchClass) -> Int? { rootOverrides[String(root.rawValue)] }

    mutating func setOverride(_ value: Int?, for root: PitchClass) {
        let key = String(root.rawValue)
        if let value {
            rootOverrides[key] = MIDIController.clamp(value, 0, 127)
        } else {
            rootOverrides.removeValue(forKey: key)
        }
    }
}

extension MacroControlConfig {
    enum CodingKeys: String, CodingKey {
        case channel, rootCC, scaleCC, rootLow, rootHigh, rootSteps, sendScale
        case plugin
        case scaleSteps, scaleLow, scaleHigh, majorValue, minorValue
        case rootOverrides, repeatCount, repeatGapMs
    }

    /// 宽容解码：旧版本 JSON 里没有 scaleSteps / scaleLow / scaleHigh，
    /// 不能让一个缺字段把整份映射（含用户辛苦校准的音级）打回默认。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channel = try c.decodeIfPresent(Int.self, forKey: .channel) ?? 1
        rootCC = try c.decodeIfPresent(Int.self, forKey: .rootCC) ?? 20
        scaleCC = try c.decodeIfPresent(Int.self, forKey: .scaleCC) ?? 22
        rootLow = try c.decodeIfPresent(Int.self, forKey: .rootLow) ?? 0
        rootHigh = try c.decodeIfPresent(Int.self, forKey: .rootHigh) ?? 127
        rootSteps = try c.decodeIfPresent(Int.self, forKey: .rootSteps) ?? 12
        sendScale = try c.decodeIfPresent(Bool.self, forKey: .sendScale) ?? true
        plugin = try c.decodeIfPresent(String.self, forKey: .plugin) ?? ""
        scaleSteps = try c.decodeIfPresent(Int.self, forKey: .scaleSteps) ?? 3
        scaleLow = try c.decodeIfPresent(Int.self, forKey: .scaleLow) ?? 0
        scaleHigh = try c.decodeIfPresent(Int.self, forKey: .scaleHigh) ?? 127
        majorValue = try c.decodeIfPresent(Int.self, forKey: .majorValue) ?? 64
        minorValue = try c.decodeIfPresent(Int.self, forKey: .minorValue) ?? 127
        rootOverrides = try c.decodeIfPresent([String: Int].self, forKey: .rootOverrides) ?? [:]
        repeatCount = try c.decodeIfPresent(Int.self, forKey: .repeatCount) ?? 2
        repeatGapMs = try c.decodeIfPresent(Int.self, forKey: .repeatGapMs) ?? 25
    }
}

/// 强度（电音大小）0-100% → 0-127 的映射。
/// 「0% 对应 CC 值 X，100% 对应 CC 值 Y」由用户设定；
/// 对 Retune Speed 这类反向语义参数，在映射层用 invert 或直接把 X > Y 处理掉，
/// 不让反转逻辑散落到 UI / MIDI 层。
struct IntensityMapping: Codable, Equatable {
    var ccNumber: Int = 24
    var channel: Int = 1
    var zeroPercentValue: Int = 0
    var hundredPercentValue: Int = 127
    var invert: Bool = false

    func ccValue(for percent: Double) -> Int {
        let p = min(max(percent, 0), 100) / 100.0
        var low = Double(zeroPercentValue)
        var high = Double(hundredPercentValue)
        if invert { swap(&low, &high) }
        let raw = low + (high - low) * p
        return Int(min(max(raw.rounded(), 0), 127))
    }
}

extension IntensityMapping {
    enum CodingKeys: String, CodingKey {
        case ccNumber, channel, zeroPercentValue, hundredPercentValue, invert
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ccNumber = try c.decodeIfPresent(Int.self, forKey: .ccNumber) ?? 24
        channel = try c.decodeIfPresent(Int.self, forKey: .channel) ?? 1
        zeroPercentValue = try c.decodeIfPresent(Int.self, forKey: .zeroPercentValue) ?? 0
        hundredPercentValue = try c.decodeIfPresent(Int.self, forKey: .hundredPercentValue) ?? 127
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
    }
}

// MARK: - 多轨 CC 组

/// 一条轨道对应的 CC 编号组（Root / Scale / 强度）。
///
/// 背景：Studio One 的外部设备 / Control Link 按 CC 编号学习，同一组 CC 只能绑到一个轨道的
/// 宏旋钮上；多通道广播在真机上也不如「单通道 + 不同 CC 编号」稳。所以同时控制 N 条轨道
/// （同一条修音插件挂在多条轨道上）的做法是：每条轨道用一组独立编号的 CC，Guckey 把相同的
/// 数值同时发给所有已启用的组。各组的参数（档位数、校准、Major/Minor 值）完全相同，只有
/// CC 编号不同。
///
/// 第 1 组永远启用，就是 `MacroControlConfig.rootCC/scaleCC` 与 `IntensityMapping.ccNumber`；
/// 这里只描述第 2…5 组（默认全部关闭，用户按自己的轨道数启用）。
struct TrackCCGroup: Codable, Equatable, Identifiable {
    /// 轨道序号，2…5。
    var index: Int
    var enabled: Bool
    var rootCC: Int
    var scaleCC: Int
    var intensityCC: Int

    var id: Int { index }
    var label: String { "轨道 \(index)" }

    /// 默认编号：20/22/24 是第 1 组（已有），之后按 10 递增：
    /// 30/32/34、40/42/44、50/52/54、60/62/64。
    static let defaults: [TrackCCGroup] = [
        TrackCCGroup(index: 2, enabled: false, rootCC: 30, scaleCC: 32, intensityCC: 34),
        TrackCCGroup(index: 3, enabled: false, rootCC: 40, scaleCC: 42, intensityCC: 44),
        TrackCCGroup(index: 4, enabled: false, rootCC: 50, scaleCC: 52, intensityCC: 54),
        TrackCCGroup(index: 5, enabled: false, rootCC: 60, scaleCC: 62, intensityCC: 64)
    ]
}

extension TrackCCGroup {
    enum CodingKeys: String, CodingKey {
        case index, enabled, rootCC, scaleCC, intensityCC
    }

    /// 宽容解码：缺字段时按该轨道的默认编号补齐，不让一条脏数据把整份映射打回默认。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let idx = try c.decodeIfPresent(Int.self, forKey: .index) ?? 2
        let fallback = TrackCCGroup.defaults.first { $0.index == idx } ?? TrackCCGroup.defaults[0]
        index = idx
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        rootCC = try c.decodeIfPresent(Int.self, forKey: .rootCC) ?? fallback.rootCC
        scaleCC = try c.decodeIfPresent(Int.self, forKey: .scaleCC) ?? fallback.scaleCC
        intensityCC = try c.decodeIfPresent(Int.self, forKey: .intensityCC) ?? fallback.intensityCC
    }
}

/// 解析后「当前实际会发送」的一组 CC。轨道 1 + 已启用的扩展组，按轨道序号排列。
struct TrackCCSet: Equatable {
    let index: Int
    let rootCC: Int
    let scaleCC: Int
    let intensityCC: Int
}

struct MIDIMapping: Codable, Equatable {
    /// 基调主路径：两条 CC 驱动宏控制器的 Root / Scale 旋钮（同时是轨道 1 的编号）。
    var macro = MacroControlConfig()
    /// 强度（电音大小）独立一条 CC，与宏控制无关（同时是轨道 1 的强度编号）。
    var intensity = IntensityMapping()
    var virtualSourceName: String = "Guckey"
    /// 第 2…5 轨的 CC 组，默认全部关闭。
    var extraTracks: [TrackCCGroup] = TrackCCGroup.defaults

    static let `default` = MIDIMapping()

    /// 当前生效的轨道 CC 组：第 1 组恒启用，其余按 `enabled` 过滤。
    var activeTrackCCs: [TrackCCSet] {
        var sets: [TrackCCSet] = [
            TrackCCSet(index: 1, rootCC: macro.rootCC, scaleCC: macro.scaleCC, intensityCC: intensity.ccNumber)
        ]
        for group in extraTracks.sorted(by: { $0.index < $1.index }) where group.enabled {
            sets.append(TrackCCSet(index: group.index, rootCC: group.rootCC,
                                   scaleCC: group.scaleCC, intensityCC: group.intensityCC))
        }
        return sets
    }

    /// 同时控制的轨道数（含第 1 轨）。
    var enabledTrackCount: Int { activeTrackCCs.count }

    /// 设置同时控制的轨道数：1 = 只发第 1 轨；N = 启用前 N-1 个扩展组、其余关闭。
    mutating func setEnabledTrackCount(_ count: Int) {
        let n = min(max(count, 1), 1 + extraTracks.count)
        for i in extraTracks.indices {
            extraTracks[i].enabled = extraTracks[i].index <= n
        }
    }

    /// 已启用轨道里重复的 CC 编号：同一个 CC 被两条轨道共用时，后一组收不到独立控制。
    /// UI 用它给出警告；空数组表示没有冲突。
    var duplicateCCNumbers: [Int] {
        var seen = Set<Int>()
        var duplicates = Set<Int>()
        for set in activeTrackCCs {
            for cc in [set.rootCC, set.scaleCC, set.intensityCC] {
                if !seen.insert(cc).inserted { duplicates.insert(cc) }
            }
        }
        return duplicates.sorted()
    }

    /// 把解码得到的扩展组规整成固定的 4 组（索引 2…5）；缺的用默认值补上。
    static func normalizedExtraTracks(_ decoded: [TrackCCGroup]) -> [TrackCCGroup] {
        var byIndex: [Int: TrackCCGroup] = [:]
        for group in decoded where (2...5).contains(group.index) { byIndex[group.index] = group }
        return TrackCCGroup.defaults.map { byIndex[$0.index] ?? $0 }
    }
}

extension MIDIMapping {
    enum CodingKeys: String, CodingKey {
        case macro, intensity, virtualSourceName, extraTracks
    }

    /// 宽容解码：旧版本持久化的 JSON 里没有 `macro` / `extraTracks` 键，
    /// 不能因此整份映射失效；缺 `extraTracks` 时补 4 组默认（全部关闭）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        macro = try container.decodeIfPresent(MacroControlConfig.self, forKey: .macro)
            ?? MacroControlConfig()
        intensity = try container.decodeIfPresent(IntensityMapping.self, forKey: .intensity)
            ?? IntensityMapping()
        virtualSourceName = try container.decodeIfPresent(String.self, forKey: .virtualSourceName)
            ?? "Guckey"
        let decodedExtras = try container.decodeIfPresent([TrackCCGroup].self, forKey: .extraTracks) ?? []
        extraTracks = Self.normalizedExtraTracks(decodedExtras)
    }
}
