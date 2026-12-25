import XCTest
@testable import Guckey

final class DetectionLifecycleTests: XCTestCase {

    func testSampleBudgetDropsOverflowAndReclaimsCapacity() {
        let budget = SampleBudget(limit: 10)
        XCTAssertTrue(budget.reserve(6))
        XCTAssertEqual(budget.reservedCount, 6)
        XCTAssertFalse(budget.reserve(5))
        XCTAssertEqual(budget.droppedCount, 1)
        XCTAssertEqual(budget.reservedCount, 6)

        budget.release(6)
        XCTAssertEqual(budget.reservedCount, 0)
        XCTAssertTrue(budget.reserve(10))
    }

    func testPausedModeChangeDoesNotRestartCapture() {
        let engine = KeyDetectionEngine(initialMode: .player)
        engine.pauseDetection()
        let pausedGeneration = engine.analysisDiagnostics.generation

        engine.setMode(.liveAI)

        XCTAssertEqual(engine.state, .paused)
        XCTAssertEqual(engine.mode, .liveAI)
        XCTAssertEqual(engine.analysisDiagnostics.generation, pausedGeneration)
    }

    func testBandRangeUpdatesAreSerializedAndStopAdvancesGeneration() {
        let engine = KeyDetectionEngine(initialMode: .player)
        engine.pauseDetection()
        let generation = engine.analysisDiagnostics.generation

        engine.setBandRange(low: 80, high: 900)
        let diagnostics = engine.analysisDiagnostics
        XCTAssertEqual(diagnostics.bandLowHz, 80)
        XCTAssertEqual(diagnostics.bandHighHz, 900)

        engine.stopDetection()
        XCTAssertGreaterThan(engine.analysisDiagnostics.generation, generation)
        XCTAssertEqual(engine.state, .idle)
    }

    func testInterleavedPCMAveragesBothChannels() throws {
        let samples: [Float] = [1, 3, 5, 7]
        try samples.withUnsafeBytes { raw in
            let buffer = ScreenCaptureKitPCMConverter.Buffer(data: raw.baseAddress!,
                                                            byteCount: raw.count)
            let result = ScreenCaptureKitPCMConverter.convert(frames: 2,
                                                              channels: 2,
                                                              bytesPerSample: 4,
                                                              isFloat: true,
                                                              isNonInterleaved: false,
                                                              buffers: [buffer])
            XCTAssertEqual(try result.get(), [2, 6])
        }
    }

    func testNonInterleavedPCMAveragesBothChannels() throws {
        let left: [Float] = [1, 5]
        let right: [Float] = [3, 7]
        try left.withUnsafeBytes { leftRaw in
            try right.withUnsafeBytes { rightRaw in
                let buffers = [
                    ScreenCaptureKitPCMConverter.Buffer(data: leftRaw.baseAddress!, byteCount: leftRaw.count),
                    ScreenCaptureKitPCMConverter.Buffer(data: rightRaw.baseAddress!, byteCount: rightRaw.count)
                ]
                let result = ScreenCaptureKitPCMConverter.convert(frames: 2,
                                                                  channels: 2,
                                                                  bytesPerSample: 4,
                                                                  isFloat: true,
                                                                  isNonInterleaved: true,
                                                                  buffers: buffers)
                XCTAssertEqual(try result.get(), [2, 6])
            }
        }
    }

    func testUnsupportedPCMFormatIsReported() {
        let samples: [UInt8] = [0, 0, 0, 0, 0, 0]
        samples.withUnsafeBytes { raw in
            let buffer = ScreenCaptureKitPCMConverter.Buffer(data: raw.baseAddress!,
                                                            byteCount: raw.count)
            let result = ScreenCaptureKitPCMConverter.convert(frames: 2,
                                                              channels: 1,
                                                              bytesPerSample: 3,
                                                              isFloat: false,
                                                              isNonInterleaved: false,
                                                              buffers: [buffer])
            guard case .failure(.unsupportedFormat) = result else {
                return XCTFail("24-bit PCM 应明确报不支持")
            }
        }
    }

    func testScreenCaptureStopAlwaysInvalidatesGeneration() {
        let capture = ScreenCaptureKitCapture()
        let generation = capture.currentGeneration
        capture.stop()
        XCTAssertGreaterThan(capture.currentGeneration, generation)
        XCTAssertFalse(capture.isRunning)
    }
}
