import Foundation

// MARK: - AI 基调稳定化

/// 第三级（AI）输出的「防抖 + 迟滞 + 静默」三件套。
///
/// 1. **置信度/歧义过滤**：单帧置信度或 best-vs-runner-up margin 不足时直接丢弃。
/// 2. **滑动窗口防抖**：维护 `windowSeconds` 秒窗口，某调性占比达到阈值才允许输出。
/// 3. **真实证据时长**：首次锁定同时要求最少样本数与最少真实覆盖时长，避免短 burst 抢锁。
/// 4. **迟滞锁**：新调性必须连续保持 `switchHoldSeconds` 秒，并满足置信度优势。
/// 5. **启动静默**：切歌后 `startupSilenceSeconds` 秒内不产出任何结果。
final class KeyStabilizer {

    struct Observation {
        let key: KeySignature
        let confidence: Double
        let margin: Double?
        let at: TimeInterval
    }

    struct DistributionEntry: Equatable {
        let key: KeySignature
        let ratio: Double
    }

    struct Snapshot: Equatable {
        var windowSeconds: Double
        var sampleCount: Int
        var dominantKey: KeySignature?
        var dominantRatio: Double
        var dominantConfidence: Double
        var dominantMargin: Double
        var evidenceSeconds: Double
        var lockedKey: KeySignature?
        var pendingKey: KeySignature?
        var pendingSeconds: Double
        var silenceRemaining: Double
        /// 处于「实时分析中」：未锁定，或正在等待迟滞切换。
        var isAnalyzing: Bool
        /// 窗口内各调的占比（调试面板用）。
        var distribution: [DistributionEntry]

        static let idle = Snapshot(windowSeconds: 10, sampleCount: 0, dominantKey: nil,
                                   dominantRatio: 0, dominantConfidence: 0, dominantMargin: 0,
                                   evidenceSeconds: 0, lockedKey: nil,
                                   pendingKey: nil, pendingSeconds: 0, silenceRemaining: 0,
                                   isAnalyzing: false, distribution: [])
    }

    enum Output {
        /// 不产出（静默期 / 置信度不足 / 还不到阈值）
        case none
        /// 已锁定或已切换到一个稳定调性
        case accepted(KeySignature, confidence: Double, ratio: Double, margin: Double?)
    }

    private(set) var config: StabilizerConfig
    private let clock: () -> TimeInterval

    private var window: [Observation] = []
    private var lockedKey: KeySignature?
    private var lockedConfidence: Double = 0
    private var pendingKey: KeySignature?
    private var pendingSince: TimeInterval?
    private var silenceUntil: TimeInterval?

    init(config: StabilizerConfig = .default,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.config = Self.normalized(config)
        self.clock = clock
    }

    // MARK: 外部控制

    /// 切歌 / 换源时调用：清空窗口、解锁，并进入静默期。
    func armSilence(seconds: Double? = nil,
                    now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        window.removeAll()
        lockedKey = nil
        lockedConfidence = 0
        pendingKey = nil
        pendingSince = nil
        silenceUntil = now + max(0, seconds ?? config.startupSilenceSeconds)
    }

    /// 仅解锁，不进入静默（用于手动 / 云端接管后重新交给 AI）。
    func unlock() {
        lockedKey = nil
        lockedConfidence = 0
        pendingKey = nil
        pendingSince = nil
    }

    func applyConfig(_ newValue: StabilizerConfig) {
        config = Self.normalized(newValue)
        prune(now: clock())
    }

    var silenceRemaining: TimeInterval { silenceRemaining(now: clock()) }

    func silenceRemaining(now: TimeInterval) -> TimeInterval {
        guard let silenceUntil else { return 0 }
        return max(0, silenceUntil - now)
    }

    // MARK: 推入一帧

    func push(key: KeySignature,
              confidence: Double,
              margin: Double? = nil,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Output {
        if let silenceUntil, now < silenceUntil {
            return .none
        }
        guard confidence >= config.minConfidence else {
            return .none
        }
        if let margin, !margin.isFinite || margin < config.minMargin {
            return .none
        }

        // 时钟回退或同一时刻重复回调时，不让窗口时间倒流。
        let timestamp = max(now, window.last?.at ?? now)
        prune(now: timestamp)
        window.append(Observation(key: key, confidence: confidence, margin: margin, at: timestamp))
        prune(now: timestamp)

        let stats = statistics()
        guard let dominant = stats.dominant else { return .none }

        // 还没锁定：占比、样本数、真实证据时长与歧义门槛必须同时满足。
        if lockedKey == nil {
            let marginOK = stats.margin.map { $0 >= config.minMargin } ?? true
            guard stats.ratio >= config.dominanceRatio,
                  stats.count >= max(1, config.minSamplesForLock),
                  stats.evidenceSeconds >= config.minEvidenceSeconds,
                  marginOK else {
                return .none
            }
            lockedKey = dominant
            lockedConfidence = stats.confidence
            pendingKey = nil
            pendingSince = nil
            return .accepted(dominant, confidence: stats.confidence,
                             ratio: stats.ratio, margin: stats.margin)
        }

        // 与当前锁定一致：只更新置信度，不重复输出。
        if dominant == lockedKey {
            lockedConfidence = stats.confidence
            pendingKey = nil
            pendingSince = nil
            return .none
        }

        // 出现新调性：进入迟滞计时。
        if pendingKey != dominant {
            pendingKey = dominant
            pendingSince = timestamp
            return .none
        }
        guard let pendingSince else { return .none }
        let held = timestamp - pendingSince
        let marginOK = stats.margin.map { $0 >= config.minMargin } ?? true
        // 「高出 15%」按剩余余量折算：required = locked + margin × (1 - locked)。
        let needed = lockedConfidence + config.switchConfidenceMargin * (1 - lockedConfidence)
        guard held >= config.switchHoldSeconds,
              stats.ratio >= config.dominanceRatio,
              marginOK,
              stats.confidence >= needed else {
            return .none
        }

        lockedKey = dominant
        lockedConfidence = stats.confidence
        pendingKey = nil
        self.pendingSince = nil
        return .accepted(dominant, confidence: stats.confidence,
                         ratio: stats.ratio, margin: stats.margin)
    }

    // MARK: 内部

    private func prune(now: TimeInterval) {
        let cutoff = now - max(0.5, config.windowSeconds)
        if let idx = window.firstIndex(where: { $0.at >= cutoff }), idx > 0 {
            window.removeFirst(idx)
        } else if window.first.map({ $0.at < cutoff }) == true {
            window.removeAll()
        }
    }

    private struct Stats {
        var dominant: KeySignature?
        var ratio: Double
        var confidence: Double
        var margin: Double?
        var count: Int
        var evidenceSeconds: Double
        var distribution: [DistributionEntry]
    }

    private func statistics() -> Stats {
        var counts: [KeySignature: Int] = [:]
        var confidences: [KeySignature: Double] = [:]
        var marginSums: [KeySignature: Double] = [:]
        var marginCounts: [KeySignature: Int] = [:]
        var firstTimes: [KeySignature: TimeInterval] = [:]
        var lastTimes: [KeySignature: TimeInterval] = [:]
        for item in window {
            counts[item.key, default: 0] += 1
            confidences[item.key, default: 0] += item.confidence
            firstTimes[item.key] = min(firstTimes[item.key] ?? item.at, item.at)
            lastTimes[item.key] = max(lastTimes[item.key] ?? item.at, item.at)
            if let margin = item.margin {
                marginSums[item.key, default: 0] += margin
                marginCounts[item.key, default: 0] += 1
            }
        }
        let total = Double(max(1, window.count))
        let sorted = counts.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key.id < rhs.key.id : lhs.value > rhs.value
        }
        guard let top = sorted.first else {
            return Stats(dominant: nil, ratio: 0, confidence: 0, margin: nil,
                         count: window.count, evidenceSeconds: 0, distribution: [])
        }
        let avgConfidence = (confidences[top.key] ?? 0) / Double(top.value)
        let avgMargin = marginCounts[top.key].map { count in
            (marginSums[top.key] ?? 0) / Double(count)
        }
        let distribution = sorted.map {
            DistributionEntry(key: $0.key, ratio: Double($0.value) / total)
        }
        let evidenceSeconds = max(0, (lastTimes[top.key] ?? 0) - (firstTimes[top.key] ?? 0))
        return Stats(dominant: top.key,
                     ratio: Double(top.value) / total,
                     confidence: avgConfidence,
                     margin: avgMargin,
                     count: window.count,
                     evidenceSeconds: evidenceSeconds,
                     distribution: distribution)
    }

    private func makeSnapshot(now: TimeInterval) -> Snapshot {
        let stats = statistics()
        return Snapshot(windowSeconds: config.windowSeconds,
                        sampleCount: window.count,
                        dominantKey: stats.dominant,
                        dominantRatio: stats.ratio,
                        dominantConfidence: stats.confidence,
                         dominantMargin: stats.margin ?? 0,
                        evidenceSeconds: stats.evidenceSeconds,
                        lockedKey: lockedKey,
                        pendingKey: pendingKey,
                        pendingSeconds: pendingSince.map { max(0, now - $0) } ?? 0,
                        silenceRemaining: silenceUntil.map { max(0, $0 - now) } ?? 0,
                        isAnalyzing: lockedKey == nil || pendingSince != nil,
                        distribution: Array(stats.distribution.prefix(4)))
    }

    var snapshot: Snapshot { snapshot() }

    func snapshot(now timestamp: TimeInterval? = nil) -> Snapshot {
        let now = timestamp ?? clock()
        prune(now: now)
        return makeSnapshot(now: now)
    }

    private static func normalized(_ value: StabilizerConfig) -> StabilizerConfig {
        var result = value
        result.windowSeconds = max(0.5, result.windowSeconds)
        result.dominanceRatio = min(1, max(0, result.dominanceRatio))
        result.minConfidence = min(1, max(0, result.minConfidence))
        result.minSamplesForLock = max(1, result.minSamplesForLock)
        result.switchHoldSeconds = max(0, result.switchHoldSeconds)
        result.switchConfidenceMargin = min(1, max(0, result.switchConfidenceMargin))
        result.startupSilenceSeconds = max(0, result.startupSilenceSeconds)
        result.minEvidenceSeconds = max(0, result.minEvidenceSeconds)
        result.minMargin = min(1, max(0, result.minMargin))
        return result
    }
}
