import XCTest
@testable import Guckey

// MARK: - 概览页「三级决策」实时状态文字

/// 旧实现显示的是 `KeySource.explanation`（静态定义），不管有没有命中都写着「命中…」。
/// 这里锁定新的语义：每一行都要反映真实情况（命中 / 未命中 / 跳过 / 分析中 / 等待）。
final class DecisionStageTests: XCTestCase {

    private func status(_ source: KeySource,
                        active: KeySource?,
                        hasSong: Bool = true,
                        paused: Bool = false,
                        silence: Double = 0,
                        samples: Int = 0,
                        aiCache: Bool = false) -> DecisionStageStatus {
        source.liveStatus(active: active, hasSong: hasSong, isDetectionPaused: paused,
                          silenceRemaining: silence, sampleCount: samples, isAICacheHit: aiCache)
    }

    func testManualHitLocksOtherStages() {
        let manual = status(.manual, active: .manual)
        XCTAssertEqual(manual.phase, .hit)
        XCTAssertTrue(manual.text.contains("已命中"))

        let cloud = status(.cloud, active: .manual)
        XCTAssertEqual(cloud.phase, .skipped)
        XCTAssertTrue(cloud.text.contains("手动"))

        let ai = status(.ai, active: .manual)
        XCTAssertEqual(ai.phase, .skipped)
        XCTAssertTrue(ai.text.contains("未启用"))
    }

    func testCloudHitOnlyMarksCloud() {
        XCTAssertEqual(status(.cloud, active: .cloud).phase, .hit)
        XCTAssertEqual(status(.manual, active: .cloud).phase, .missed)
        XCTAssertEqual(status(.ai, active: .cloud).phase, .skipped)
    }

    func testLiveAIHitDistinguishesFromCache() {
        let live = status(.ai, active: .ai, aiCache: false)
        XCTAssertEqual(live.phase, .hit)
        XCTAssertTrue(live.text.contains("实时音频分析"))

        let cached = status(.ai, active: .ai, aiCache: true)
        XCTAssertEqual(cached.phase, .hit)
        XCTAssertTrue(cached.text.contains("自动缓存"))

        XCTAssertEqual(status(.manual, active: .ai).phase, .missed)
        XCTAssertEqual(status(.cloud, active: .ai).phase, .missed)
    }

    func testNoSongWaitsForAllStages() {
        for source in KeySource.allCases {
            let s = status(source, active: nil, hasSong: false)
            XCTAssertEqual(s.phase, .idle, "\(source) 在没有曲目时应当是等待")
            XCTAssertEqual(s.text, "等待媒体信息…")
        }
    }

    func testAIStageReportsSilenceAndSamples() {
        let silent = status(.ai, active: nil, silence: 4.2)
        XCTAssertEqual(silent.phase, .analyzing)
        XCTAssertTrue(silent.text.contains("静默期剩余 5 s"), "静默期向上取整：\(silent.text)")

        let sampling = status(.ai, active: nil, silence: 0, samples: 12)
        XCTAssertEqual(sampling.phase, .analyzing)
        XCTAssertTrue(sampling.text.contains("已采 12 帧"), sampling.text)
    }

    func testPausedDetectionIsIdle() {
        let s = status(.ai, active: nil, paused: true, samples: 3)
        XCTAssertEqual(s.phase, .idle)
        XCTAssertEqual(s.text, "已暂停检测")
    }

    func testStaticExplanationStillAvailableForFallback() {
        // 悬浮窗与 KeyResult.detail 缺省值仍用静态说明，不能被删掉。
        XCTAssertFalse(KeySource.manual.explanation.isEmpty)
        XCTAssertFalse(KeySource.cloud.explanation.isEmpty)
        XCTAssertFalse(KeySource.ai.explanation.isEmpty)
    }
}
