import XCTest
@testable import Guckey

final class PersistenceCompatibilityTests: XCTestCase {
    func testOldCloudConfigWithoutNewFieldsStillDecodes() throws {
        let json = #"{"appID":"a","appSecret":"s","link":"https://example.com/base/x","tableID":"t"}"#
        let value = try JSONDecoder().decode(CloudConfig.self, from: Data(json.utf8))
        XCTAssertEqual(value.appID, "a")
        XCTAssertTrue(value.autoSyncOnLaunch)
    }

    func testOldStabilizerConfigGetsNewSafetyDefaults() throws {
        let json = #"{"windowSeconds":10,"dominanceRatio":0.6,"minConfidence":0.7,"minSamplesForLock":6,"switchHoldSeconds":3,"switchConfidenceMargin":0.15,"startupSilenceSeconds":6,"bandLowHz":60,"bandHighHz":500}"#
        let value = try JSONDecoder().decode(StabilizerConfig.self, from: Data(json.utf8))
        XCTAssertEqual(value.minEvidenceSeconds, 2.0)
        XCTAssertEqual(value.minMargin, 0.10)
    }

    func testOldKeyResultGetsMarginAndMonotonicDefaults() throws {
        let json = #"{"key":{"root":0,"mode":"Major"},"confidence":0.9,"timestamp":0,"source":"ai","detail":"x"}"#
        let value = try JSONDecoder().decode(KeyResult.self, from: Data(json.utf8))
        XCTAssertNil(value.margin)
        XCTAssertGreaterThan(value.monotonicTimestamp, 0)
    }
}
