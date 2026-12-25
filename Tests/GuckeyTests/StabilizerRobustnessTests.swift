import XCTest
@testable import Guckey

final class StabilizerRobustnessTests: XCTestCase {

    private func config() -> StabilizerConfig {
        var value = StabilizerConfig.default
        value.startupSilenceSeconds = 0
        value.windowSeconds = 10
        value.dominanceRatio = 0.6
        value.minConfidence = 0.7
        value.minSamplesForLock = 3
        value.minEvidenceSeconds = 2.0
        value.minMargin = 0.10
        value.switchHoldSeconds = 3
        value.switchConfidenceMargin = 0.15
        return value
    }

    func testFirstLockRequiresRealEvidenceDuration() {
        let stabilizer = KeyStabilizer(config: config())
        stabilizer.armSilence(seconds: 0, now: 100)

        for index in 0..<3 {
            let output = stabilizer.push(key: .init(root: .C, mode: .major),
                                         confidence: 0.9,
                                         margin: 0.2,
                                         now: 100 + Double(index) * 0.5)
            if case .accepted = output {
                return XCTFail("只有 1 秒证据时不应锁定")
            }
        }

        let output = stabilizer.push(key: .init(root: .C, mode: .major),
                                     confidence: 0.9,
                                     margin: 0.2,
                                     now: 102)
        guard case let .accepted(key, _, ratio, margin) = output else {
            return XCTFail("达到 2 秒证据后应锁定")
        }
        XCTAssertEqual(key, KeySignature(root: .C, mode: .major))
        XCTAssertEqual(ratio, 1.0, accuracy: 0.001)
        XCTAssertEqual(margin ?? -1, 0.2, accuracy: 0.001)
    }

    func testLowMarginFramesAreDroppedBeforeVoting() {
        let stabilizer = KeyStabilizer(config: config())
        stabilizer.armSilence(seconds: 0, now: 100)

        let ambiguous = stabilizer.push(key: .init(root: .C, mode: .major),
                                        confidence: 0.95,
                                        margin: 0.05,
                                        now: 100)
        if case .accepted = ambiguous { XCTFail("低 margin 不应被采纳") }
        XCTAssertEqual(stabilizer.snapshot(now: 100).sampleCount, 0)

        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.95, margin: 0.2, now: 101)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.95, margin: 0.2, now: 102)
        let output = stabilizer.push(key: .init(root: .C, mode: .major),
                                     confidence: 0.95, margin: 0.2, now: 103)
        guard case .accepted = output else {
            return XCTFail("高 margin 证据满足条件后应锁定")
        }
    }

    func testSnapshotPrunesExpiredWindow() {
        var value = config()
        value.windowSeconds = 2
        let stabilizer = KeyStabilizer(config: value)
        stabilizer.armSilence(seconds: 0, now: 100)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 100)

        let expired = stabilizer.snapshot(now: 103)
        XCTAssertEqual(expired.sampleCount, 0)
        XCTAssertNil(expired.dominantKey)
        XCTAssertTrue(expired.distribution.isEmpty)
    }

    func testApplyingShorterWindowImmediatelyPrunesOldSamples() {
        var wide = config()
        wide.windowSeconds = 10
        let stabilizer = KeyStabilizer(config: wide)
        stabilizer.armSilence(seconds: 0, now: 100)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 100)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 101)

        var narrow = wide
        narrow.windowSeconds = 1
        stabilizer.applyConfig(narrow)
        XCTAssertEqual(stabilizer.snapshot(now: 102).sampleCount, 0)
    }

    func testSwitchUsesMonotonicHoldTime() {
        let stabilizer = KeyStabilizer(config: config())
        stabilizer.armSilence(seconds: 0, now: 100)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 100)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 101)
        _ = stabilizer.push(key: .init(root: .C, mode: .major),
                            confidence: 0.9, margin: 0.2, now: 102)

        var switched = false
        for time in 103...109 {
            let output = stabilizer.push(key: .init(root: .G, mode: .major),
                                         confidence: 0.99,
                                         margin: 0.2,
                                         now: Double(time))
            if case .accepted = output {
                switched = true
                XCTAssertEqual(time, 109)
                break
            }
        }
        XCTAssertTrue(switched, "新调保持满 3 秒后才允许切换")
    }

    func testSnapshotIsEquatableForPublishDeduplication() {
        let stabilizer = KeyStabilizer(config: config())
        stabilizer.armSilence(seconds: 0, now: 100)
        let first = stabilizer.snapshot(now: 100)
        let second = stabilizer.snapshot(now: 100)
        XCTAssertEqual(first, second)
    }
}
