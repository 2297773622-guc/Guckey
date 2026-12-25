import XCTest
@testable import Guckey

@MainActor
final class MIDIReliabilityTests: XCTestCase {

    private struct Event: Equatable {
        let number: Int
        let value: Int
        let channel: Int
    }

    private final class SpySink: CCSink {
        private(set) var sent: [Event] = []

        func sendCC(number: Int, value: Int, channel: Int) {
            sent.append(Event(number: number, value: value, channel: channel))
        }

        func reset() { sent.removeAll() }
    }

    private func mapping(repeatCount: Int = 3, repeatGapMs: Int = 10) -> MIDIMapping {
        var mapping = MIDIMapping.default
        mapping.macro.repeatCount = repeatCount
        mapping.macro.repeatGapMs = repeatGapMs
        return mapping
    }

    private func values(for key: KeySignature, mapping: MIDIMapping) -> Set<Int> {
        [
            KeyMIDIMapper.macroRootValue(for: key, config: mapping.macro),
            KeyMIDIMapper.macroScaleValue(for: key, config: mapping.macro)
        ]
    }

    private func sleepForPendingRepeats() async throws {
        try await Task.sleep(nanoseconds: 80_000_000)
    }

    func testNewApplyInvalidatesOldRepeatBatch() async throws {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping()
        let oldKey = KeySignature(root: .C, mode: .minor)
        let newKey = KeySignature(root: .G, mode: .major)

        strategy.apply(key: oldKey, mapping: mapping)
        strategy.apply(key: newKey, mapping: mapping)
        let start = sink.sent.count
        try await sleepForPendingRepeats()

        let allowed = values(for: newKey, mapping: mapping)
        XCTAssertFalse(sink.sent.dropFirst(start).isEmpty, "新批次自己的补发应正常执行")
        XCTAssertTrue(sink.sent.dropFirst(start).allSatisfy { allowed.contains($0.value) },
                      "旧调性的延迟补发不能覆盖新值")
    }

    func testPanicCancelsPendingRepeats() async throws {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping()

        strategy.apply(key: .init(root: .C, mode: .minor), mapping: mapping)
        let count = sink.sent.count
        strategy.panic()
        try await sleepForPendingRepeats()

        XCTAssertEqual(sink.sent.count, count, "panic 后不应再发送已排队的旧补发")
    }

    func testResendCancelsOldRepeatBatch() async throws {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping()
        let newKey = KeySignature(root: .G, mode: .major)

        strategy.apply(key: .init(root: .C, mode: .minor), mapping: mapping)
        strategy.resend(key: newKey, mapping: mapping)
        let start = sink.sent.count
        try await sleepForPendingRepeats()

        let allowed = values(for: newKey, mapping: mapping)
        XCTAssertTrue(sink.sent.dropFirst(start).allSatisfy { allowed.contains($0.value) })
    }

    func testForceRefreshResendsAndCancelsOldBatch() async throws {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping()
        let key = KeySignature(root: .C, mode: .minor)

        strategy.apply(key: key, mapping: mapping)
        let before = sink.sent.count
        strategy.refresh(force: true)
        XCTAssertGreaterThan(sink.sent.count, before, "force refresh 必须强制重发")

        let start = sink.sent.count
        try await sleepForPendingRepeats()
        let allowed = values(for: key, mapping: mapping)
        XCTAssertTrue(sink.sent.dropFirst(start).allSatisfy { allowed.contains($0.value) })
    }

    func testRawSendCancelsPendingRepeats() async throws {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping()

        strategy.apply(key: .init(root: .C, mode: .minor), mapping: mapping)
        strategy.sendRaw(role: .root, value: 99, mapping: mapping)
        let start = sink.sent.count
        try await sleepForPendingRepeats()

        XCTAssertTrue(sink.sent.dropFirst(start).isEmpty, "校准 raw send 后旧补发应全部失效")
        XCTAssertEqual(sink.sent.last?.value, 99)
    }

    func testDefaultRefreshKeepsDeduplication() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let mapping = mapping(repeatCount: 1)

        strategy.apply(key: .init(root: .C, mode: .minor), mapping: mapping)
        let count = sink.sent.count
        strategy.refresh()

        XCTAssertEqual(sink.sent.count, count)
    }
}
