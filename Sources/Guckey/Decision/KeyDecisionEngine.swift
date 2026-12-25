import Foundation

// MARK: - 三级基调决策引擎

/// 严格按优先级决定当前基调：
///
/// ```
/// 1. 手动更正   （SQLite manual_keys，最高优先，命中后锁定）
/// 2. 云端曲库   （本地 SQLite 缓存，精准 → Levenshtein 模糊，命中后锁定）
/// 3. AI 实时分析（音频流 → 稳定化 → 输出）
///    └─ 3.5 AI 自动缓存（同一首歌上次算出的稳定结果，秒出并锁定）
/// ```
///
/// 关键约束：
/// - 一级 / 二级命中后 `lockedSource != nil`，此后 AI 结果一律丢弃。
/// - AI 自动缓存命中后由 `aiCacheLocked` 锁定，直到切歌重新评估。
/// - 切歌时重置静默计时，静默期内不产出结果。
/// - 没有曲目信息时不采纳 AI。
/// - AI 结果稳定后才写入 `auto_keys`，且永远不覆盖 manual / cloud。
final class KeyDecisionEngine {

    struct Snapshot {
        var track: SongIdentity?
        var result: KeyResult?
        var lockedSource: KeySource?
        var aiCacheLocked: Bool
        var cloudMatch: CloudMatch?
        var stabilizer: KeyStabilizer.Snapshot
        var lastDecisionLog: String

        var isLocked: Bool { lockedSource != nil || aiCacheLocked }
        var isAICacheLocked: Bool { aiCacheLocked }
    }

    // MARK: 回调（全部在主线程）

    var onResult: ((KeyResult) -> Void)?
    var onStateChange: ((Snapshot) -> Void)?
    var onLog: ((String) -> Void)?

    // MARK: 依赖

    private let db: KeyDatabase
    private(set) var stabilizer: KeyStabilizer

    // MARK: 状态

    private(set) var track: SongIdentity?
    private(set) var current: KeyResult?
    private(set) var lockedSource: KeySource?
    private(set) var cloudMatch: CloudMatch?
    /// AI 自动缓存命中后锁定当前歌曲；静默期结束也不会被实时 AI 覆盖。
    private(set) var aiCacheLocked = false
    private var lastDecisionLog = "等待媒体信息…"

    init(db: KeyDatabase = .shared, stabilizer: KeyStabilizer = KeyStabilizer()) {
        self.db = db
        self.stabilizer = stabilizer
    }

    var snapshot: Snapshot {
        Snapshot(track: track,
                 result: current,
                 lockedSource: lockedSource,
                 aiCacheLocked: aiCacheLocked,
                 cloudMatch: cloudMatch,
                 stabilizer: stabilizer.snapshot,
                 lastDecisionLog: lastDecisionLog)
    }

    var isLocked: Bool { lockedSource != nil || aiCacheLocked }

    func applyStabilizerConfig(_ config: StabilizerConfig) {
        stabilizer.applyConfig(config)
        notify()
    }

    // MARK: 切歌

    /// 媒体信息变化。nil = 当前没有歌曲（停止播放 / 关闭播放器）。
    func handleTrack(_ identity: SongIdentity?) {
        track = identity
        cloudMatch = nil
        current = nil
        lockedSource = nil
        aiCacheLocked = false
        stabilizer.armSilence()

        guard let identity else {
            lastDecisionLog = "没有可识别的歌曲：AI 只在有曲目信息时才会锁定基调"
            notify()
            return
        }

        // 第一级：手动
        if let manual = db.manual(for: identity.storageKey) {
            let result = KeyResult(key: manual.key, confidence: 1.0, source: .manual,
                                   detail: "本地手动记录 · \(identity.storageKey)")
            lock(result, source: .manual)
            lastDecisionLog = "① 手动命中：\(identity.displayName) → \(manual.key.displayName)"
            emit(result)
            return
        }

        // 第二级：云端缓存
        if let match = db.matchCloud(identity) {
            cloudMatch = match
            let result = KeyResult(key: match.song.key,
                                   confidence: match.kind == .exact ? 1.0 : 0.85,
                                   source: .cloud,
                                   detail: "\(match.detail) · \(match.song.songName) - \(match.song.artist)")
            lock(result, source: .cloud)
            lastDecisionLog = "② 云端命中（\(match.kind.rawValue)）：\(identity.displayName) → \(match.song.key.displayName)"
            emit(result)
            return
        }

        // 第三级备选：AI 自动缓存（同一首歌之前算过）
        if let cached = db.auto(for: identity.storageKey) {
            let result = KeyResult(key: cached.key, confidence: 0.9, source: .ai,
                                   detail: "AI 自动缓存（命中 \(cached.hits) 次）",
                                   isAICache: true)
            aiCacheLocked = true
            lockedSource = .ai
            stabilizer.unlock()
            lastDecisionLog = "③ AI 缓存：\(identity.displayName) → \(cached.key.displayName)"
            emit(result)
            return
        }

        // 第三级：实时 AI
        lastDecisionLog = "③ 前两级未命中，启动 AI 实时分析（静默 \(Int(stabilizer.config.startupSilenceSeconds)) 秒）"
        notify()
    }

    // MARK: AI 输入

    /// 检测引擎每产出一帧原始结果就调用一次。
    /// 返回 true 表示该结果被采纳（用于 UI 提示）。
    @discardableResult
    func ingestAI(_ key: KeySignature,
                  confidence: Double,
                  margin: Double? = nil,
                  now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        // 没有曲目信息时不采纳 AI；一 / 二级或 AI 缓存锁定后也直接丢弃。
        guard track != nil, lockedSource == nil, !aiCacheLocked else { return false }

        switch stabilizer.push(key: key, confidence: confidence, margin: margin, now: now) {
        case .none:
            notify()
            return false
        case let .accepted(stableKey, stableConfidence, ratio, stableMargin):
            let result = KeyResult(key: stableKey,
                                   confidence: stableConfidence,
                                   timestamp: Date(timeIntervalSinceNow: now - ProcessInfo.processInfo.systemUptime),
                                   source: .ai,
                                   detail: String(format: "AI 稳定输出｜窗口占比 %.0f%%｜置信度 %.0f%%",
                                                  ratio * 100, stableConfidence * 100),
                                   margin: stableMargin,
                                   monotonicTimestamp: now)
            lastDecisionLog = "③ AI 锁定：\(stableKey.displayName)（占比 \(Int(ratio * 100))%）"
            if let track, track.hasUsableMetadata {
                db.saveAuto(track, key: stableKey)
            }
            emit(result)
            return true
        }
    }

    // MARK: 手动更正

    /// 第一级入口：写 SQLite 并立即锁定。
    func manualCorrect(to key: KeySignature) {
        guard let track, track.hasUsableMetadata else {
            let result = KeyResult(key: key, confidence: 1.0, source: .manual,
                                   detail: "未识别到歌曲标识，本次更正不写库")
            lock(result, source: .manual)
            lastDecisionLog = "手动更正（临时）：\(key.displayName)（没有歌曲信息，未写库）"
            emit(result)
            return
        }
        guard let record = db.saveManual(track, key: key) else {
            let result = KeyResult(key: key, confidence: 1.0, source: .manual,
                                   detail: "写入本地 SQLite 失败，本次更正只对当前播放生效")
            lock(result, source: .manual)
            lastDecisionLog = "手动更正（写库失败，仅本次生效）：\(key.displayName)"
            onLog?("⚠️ 手动记录写入失败：\(db.lastError ?? "未知错误")")
            emit(result)
            return
        }
        let result = KeyResult(key: record.key, confidence: 1.0, source: .manual,
                               detail: "已写入本地 SQLite · \(record.songKey)")
        lock(result, source: .manual)
        lastDecisionLog = "手动更正并写库：\(track.displayName) → \(key.displayName)"
        emit(result)
    }

    /// 删除手动记录后重新走一遍三级查询。
    func relevelAfterManualRemoval() {
        let identity = track
        handleTrack(nil)
        handleTrack(identity)
    }

    func refresh() { notify() }

    // MARK: 内部

    private func lock(_ result: KeyResult, source: KeySource) {
        lockedSource = source
        aiCacheLocked = false
        stabilizer.unlock()
    }

    private func emit(_ result: KeyResult) {
        current = result
        onResult?(result)
        notify()
    }

    private func notify() {
        onStateChange?(snapshot)
    }
}
