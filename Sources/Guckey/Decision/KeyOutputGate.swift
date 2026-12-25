import Foundation

/// 基调 CC 的唯一输出门禁：没有真实结果、暂停、MIDI 未就绪或 AI 静默期内都不发送。
struct KeyOutputGate {
    var hasCurrentResult: Bool = false
    var isDetectionPaused: Bool = false
    var isMIDIReady: Bool = false
    var source: KeySource?
    var silenceRemaining: TimeInterval = 0
    var isAICache: Bool = false

    var canSendKey: Bool {
        guard hasCurrentResult, !isDetectionPaused, isMIDIReady else { return false }
        if source == .ai, !isAICache, silenceRemaining > 0 { return false }
        return true
    }
}
