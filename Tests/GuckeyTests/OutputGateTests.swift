import XCTest
@testable import Guckey

final class OutputGateTests: XCTestCase {
    func testNoResultNeverSends() {
        let gate = KeyOutputGate(isMIDIReady: true, source: .manual)
        XCTAssertFalse(gate.canSendKey)
    }

    func testPausedOrMIDINotReadyNeverSends() {
        XCTAssertFalse(KeyOutputGate(hasCurrentResult: true,
                                     isDetectionPaused: true,
                                     isMIDIReady: true,
                                     source: .manual).canSendKey)
        XCTAssertFalse(KeyOutputGate(hasCurrentResult: true,
                                     isMIDIReady: false,
                                     source: .manual).canSendKey)
    }

    func testAISilenceBlocksButManualAndCloudDoNot() {
        XCTAssertFalse(KeyOutputGate(hasCurrentResult: true,
                                     isMIDIReady: true,
                                     source: .ai,
                                     silenceRemaining: 3).canSendKey)
        XCTAssertTrue(KeyOutputGate(hasCurrentResult: true,
                                    isMIDIReady: true,
                                    source: .manual,
                                    silenceRemaining: 3).canSendKey)
        XCTAssertTrue(KeyOutputGate(hasCurrentResult: true,
                                    isMIDIReady: true,
                                    source: .cloud,
                                    silenceRemaining: 3).canSendKey)
    }

    func testStableAIResultSends() {
        XCTAssertTrue(KeyOutputGate(hasCurrentResult: true,
                                    isMIDIReady: true,
                                    source: .ai,
                                    silenceRemaining: 0).canSendKey)
    }

    func testAICacheBypassesRealtimeSilence() {
        XCTAssertTrue(KeyOutputGate(hasCurrentResult: true,
                                    isMIDIReady: true,
                                    source: .ai,
                                    silenceRemaining: 5,
                                    isAICache: true).canSendKey)
    }
}
