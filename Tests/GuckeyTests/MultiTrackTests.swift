import XCTest
@testable import Guckey

// MARK: - 多轨 CC 组（v1.4.0）

/// 同一修音插件挂多条轨道时，每条轨道用一组独立编号的 CC（单通道），
/// Guckey 把相同数值同时发给所有已启用的轨道组。
final class MultiTrackTests: XCTestCase {

    private final class SpySink: CCSink {
        var sent: [(number: Int, value: Int, channel: Int)] = []
        func sendCC(number: Int, value: Int, channel: Int) {
            sent.append((number, value, channel))
        }
        func reset() { sent.removeAll() }
        var numbers: [Int] { sent.map(\.number) }
    }

    private func mapping(tracks: Int) -> MIDIMapping {
        var m = MIDIMapping()
        m.macro.repeatCount = 1     // 关掉补发，避免延迟事件干扰断言
        m.setEnabledTrackCount(tracks)
        return m
    }

    // MARK: 默认值 / 轨道数

    func testDefaultMappingHasFourDisabledExtraTracks() {
        let mapping = MIDIMapping.default
        XCTAssertEqual(mapping.extraTracks.count, 4, "第 1 轨之外的 4 个扩展组")
        XCTAssertTrue(mapping.extraTracks.allSatisfy { !$0.enabled }, "扩展组默认全部关闭")
        XCTAssertEqual(mapping.enabledTrackCount, 1)
        XCTAssertEqual(mapping.activeTrackCCs.map(\.index), [1])
        XCTAssertEqual(mapping.duplicateCCNumbers, [])
    }

    /// 默认编号：第 1 组 20/22/24，之后 30/32/34、40/42/44、50/52/54、60/62/64。
    func testDefaultCCTriplesFollowSpec() {
        let triples = MIDIMapping.default.extraTracks.map { [$0.rootCC, $0.scaleCC, $0.intensityCC] }
        XCTAssertEqual(triples, [
            [30, 32, 34],
            [40, 42, 44],
            [50, 52, 54],
            [60, 62, 64]
        ])
        XCTAssertEqual(MIDIMapping.default.extraTracks.map(\.index), [2, 3, 4, 5])
    }

    func testEnabledTrackCountEnablesPrefixOfGroups() {
        var m = MIDIMapping.default
        m.setEnabledTrackCount(3)
        XCTAssertEqual(m.enabledTrackCount, 3)
        XCTAssertEqual(m.activeTrackCCs.map(\.index), [1, 2, 3])
        XCTAssertEqual(m.activeTrackCCs.map(\.rootCC), [20, 30, 40])
        XCTAssertEqual(m.activeTrackCCs.map(\.scaleCC), [22, 32, 42])
        XCTAssertEqual(m.activeTrackCCs.map(\.intensityCC), [24, 34, 44])

        m.setEnabledTrackCount(1)
        XCTAssertEqual(m.activeTrackCCs.map(\.index), [1])
        XCTAssertTrue(m.extraTracks.allSatisfy { !$0.enabled })
    }

    func testTrackCountIsClamped() {
        var m = MIDIMapping.default
        m.setEnabledTrackCount(0)
        XCTAssertEqual(m.enabledTrackCount, 1, "至少第 1 轨")
        m.setEnabledTrackCount(99)
        XCTAssertEqual(m.enabledTrackCount, 5, "最多 5 轨（第 1 轨 + 4 个扩展组）")
    }

    func testIndividualToggleIsRespected() {
        var m = MIDIMapping.default
        m.extraTracks[1].enabled = true          // 只开轨道 3
        XCTAssertEqual(m.activeTrackCCs.map(\.index), [1, 3])
        XCTAssertEqual(m.enabledTrackCount, 2)
        XCTAssertEqual(m.activeTrackCCs.map(\.rootCC), [20, 40])
    }

    // MARK: 发送

    func testSingleTrackKeepsLegacyCCNumbers() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        strategy.apply(key: KeySignature(root: .G, mode: .major), mapping: mapping(tracks: 1))
        XCTAssertEqual(sink.numbers, [20, 22])
        XCTAssertTrue(sink.sent.allSatisfy { $0.channel == 1 })
    }

    func testTwoTracksSendBothCCTriplesWithSameValues() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        strategy.apply(key: KeySignature(root: .G, mode: .major), mapping: mapping(tracks: 2))

        XCTAssertEqual(sink.numbers, [20, 22, 30, 32])
        let byNumber = Dictionary(uniqueKeysWithValues: sink.sent.map { ($0.number, $0.value) })
        XCTAssertEqual(byNumber[20], byNumber[30], "两条轨道的 Root 值必须相同")
        XCTAssertEqual(byNumber[22], byNumber[32], "两条轨道的 Scale 值必须相同")
        XCTAssertTrue(sink.sent.allSatisfy { $0.channel == 1 }, "多轨仍然走单通道，只靠不同 CC 编号区分")
    }

    func testFiveTracksSendEveryEnabledGroup() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        strategy.apply(key: KeySignature(root: .A, mode: .minor), mapping: mapping(tracks: 5))

        XCTAssertEqual(sink.numbers, [20, 22, 30, 32, 40, 42, 50, 52, 60, 62])
        let byNumber = Dictionary(uniqueKeysWithValues: sink.sent.map { ($0.number, $0.value) })
        for root in [30, 40, 50, 60] { XCTAssertEqual(byNumber[root], byNumber[20]) }
        for scale in [32, 42, 52, 62] { XCTAssertEqual(byNumber[scale], byNumber[22]) }
    }

    func testRefreshDoesNotResendUnchangedValues() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let m = mapping(tracks: 3)
        let key = KeySignature(root: .C, mode: .major)

        strategy.apply(key: key, mapping: m)
        XCTAssertEqual(sink.numbers.count, 6)
        sink.reset()

        strategy.refresh()
        XCTAssertEqual(sink.numbers, [], "值没变时心跳是空操作")

        // 同调式换根音：只有 Root 变，三轨各发一条 Root
        strategy.apply(key: KeySignature(root: .D, mode: .major), mapping: m)
        XCTAssertEqual(sink.numbers, [20, 30, 40])
        sink.reset()

        // 同根音换调式：只有 Scale 变，三轨各发一条 Scale
        strategy.apply(key: KeySignature(root: .D, mode: .minor), mapping: m)
        XCTAssertEqual(sink.numbers, [22, 32, 42])
        sink.reset()

        // 换根音又换调式（D Minor → A Major）：三轨的 Root + Scale 全发
        strategy.apply(key: KeySignature(root: .A, mode: .major), mapping: m)
        XCTAssertEqual(sink.numbers, [20, 22, 30, 32, 40, 42])
    }

    /// 运行中新启用一条轨道：它的 CC 还没有「上次发送」记录，下一拍必须补发，
    /// 不能因为「值没变」把新轨道晾着。
    func testEnablingTrackMidRunSendsOnlyTheNewGroup() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let key = KeySignature(root: .G, mode: .major)

        strategy.apply(key: key, mapping: mapping(tracks: 1))
        XCTAssertEqual(sink.numbers, [20, 22])
        sink.reset()

        // 用户把轨道数改成 2，保存映射后 AppState 会走 resend；即使只走 apply 也应补发新组
        strategy.apply(key: key, mapping: mapping(tracks: 2))
        XCTAssertEqual(sink.numbers, [30, 32], "只补发新启用的轨道 2，不重复打扰轨道 1")
    }

    func testDisablingTrackStopsSendingIt() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }

        strategy.apply(key: KeySignature(root: .G, mode: .major), mapping: mapping(tracks: 2))
        sink.reset()

        // 同调式换根音：轨道 1 只发 Root，轨道 2 已关闭不再发 30/32
        strategy.apply(key: KeySignature(root: .D, mode: .major), mapping: mapping(tracks: 1))
        XCTAssertEqual(sink.numbers, [20], "轨道 2 关闭后不再发 30/32")
    }

    func testSendRawTargetsSingleGroupForLearn() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        let m = mapping(tracks: 3)

        strategy.sendRaw(role: .root, value: 77, mapping: m, groupIndex: 2)
        XCTAssertEqual(sink.numbers, [30], "只扫选中的那条轨道")
        sink.reset()

        strategy.sendRaw(role: .scale, value: 12, mapping: m, groupIndex: 3)
        XCTAssertEqual(sink.numbers, [42])
        sink.reset()

        // 不指定轨道 → 校准值同时发全部已启用轨道
        strategy.sendRaw(role: .root, value: 55, mapping: m)
        XCTAssertEqual(sink.numbers, [20, 30, 40])
    }

    func testSendRawFallsBackToTrackOneForUnknownGroup() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        strategy.sendRaw(role: .root, value: 10, mapping: mapping(tracks: 1), groupIndex: 4)
        XCTAssertEqual(sink.numbers, [20], "请求了未启用的轨道时退回第 1 轨")
    }

    // MARK: 强度

    func testIntensityGoesToEveryEnabledTrack() {
        let sink = SpySink()
        let controller = IntensityOutputController(midi: sink)
        let m = mapping(tracks: 3)

        controller.apply(percent: 50, mapping: m)
        XCTAssertEqual(sink.numbers, [24, 34, 44])
        XCTAssertEqual(Set(sink.sent.map(\.value)).count, 1, "各轨强度值相同")
        XCTAssertTrue(sink.sent.allSatisfy { $0.channel == 1 })
    }

    func testIntensitySweepTargetsSingleGroup() {
        let sink = SpySink()
        let controller = IntensityOutputController(midi: sink)
        let m = mapping(tracks: 3)

        controller.send(rawValue: 99, mapping: m, groupIndex: 2)
        XCTAssertEqual(sink.numbers, [34])
        sink.reset()

        controller.send(rawValue: 99, mapping: m)
        XCTAssertEqual(sink.numbers, [24, 34, 44])
    }

    // MARK: 三合一扫动（MIDI 映射页「扫动 MIDI CC」）

    func testTrackSweepPlanCoversRootScaleIntensityInOrder() throws {
        let group = TrackCCSet(index: 2, rootCC: 30, scaleCC: 32, intensityCC: 34)
        let events = TrackSweepPlan.events(for: group)

        let roots = events.filter { $0.parameter == .root }
        let scales = events.filter { $0.parameter == .scale }
        let intensities = events.filter { $0.parameter == .intensity }

        XCTAssertEqual(roots.map(\.cc), Array(repeating: 30, count: roots.count))
        XCTAssertEqual(scales.map(\.cc), Array(repeating: 32, count: scales.count))
        XCTAssertEqual(intensities.map(\.cc), Array(repeating: 34, count: intensities.count))
        XCTAssertEqual(roots.map(\.value), [0, 16, 32, 48, 64, 80, 96, 112, 127])
        XCTAssertEqual(scales.map(\.value), roots.map(\.value), "Scale 扫满与 Root 同样的行程")
        XCTAssertEqual(intensities.map(\.value), [0, 24, 48, 72, 96, 127])

        // 顺序：先 Root，再 Scale，最后强度
        let parameters = events.map(\.parameter)
        XCTAssertEqual(parameters, Array(repeating: .root, count: roots.count)
            + Array(repeating: .scale, count: scales.count)
            + Array(repeating: .intensity, count: intensities.count))
    }

    func testTrackSweepPlanSkipsScaleWhenSendScaleDisabled() {
        let group = TrackCCSet(index: 3, rootCC: 40, scaleCC: 42, intensityCC: 44)
        let events = TrackSweepPlan.events(for: group, sendScale: false)
        XCTAssertFalse(events.contains { $0.parameter == .scale }, "只驱动 Root 时不扫 Scale")
        XCTAssertTrue(events.contains { $0.parameter == .root })
        XCTAssertTrue(events.contains { $0.parameter == .intensity })
        XCTAssertEqual(Set(events.map(\.cc)), [40, 44])
    }

    // MARK: 通道（不再支持多通道广播）

    func testAlwaysSendsOnConfiguredChannelOnly() {
        let sink = SpySink()
        let strategy = MacroCCStrategy(midi: sink) { _ in }
        var m = mapping(tracks: 2)
        m.macro.channel = 3
        strategy.apply(key: KeySignature(root: .G, mode: .major), mapping: m)
        XCTAssertEqual(Set(sink.sent.map(\.channel)), [3], "只按配置的通道发送，不再广播 16 通道")

        sink.reset()
        let controller = IntensityOutputController(midi: sink)
        var mi = m
        mi.intensity.channel = 4
        controller.apply(percent: 50, mapping: mi)
        XCTAssertEqual(Set(sink.sent.map(\.channel)), [4])
        XCTAssertEqual(sink.numbers, [24, 34])
    }

    // MARK: 冲突提示

    func testDuplicateCCNumbersAreReported() {
        var m = MIDIMapping.default
        m.setEnabledTrackCount(2)
        m.extraTracks[0].rootCC = 20        // 与轨道 1 的 Root 撞号
        XCTAssertEqual(m.duplicateCCNumbers, [20])

        m.extraTracks[0].rootCC = 30
        m.extraTracks[0].intensityCC = 22   // 与轨道 1 的 Scale 撞号
        XCTAssertEqual(m.duplicateCCNumbers, [22])

        m.extraTracks[0].intensityCC = 34
        XCTAssertEqual(m.duplicateCCNumbers, [])
    }

    func testDisabledTracksDoNotCountAsDuplicates() {
        var m = MIDIMapping.default
        m.extraTracks[0].rootCC = 20        // 轨道 2 没启用，不算冲突
        XCTAssertEqual(m.duplicateCCNumbers, [])
    }

    // MARK: 持久化兼容

    func testLegacyJSONWithoutExtraTracksGetsDefaultsDisabled() throws {
        let json = """
        {"macro":{"rootCC":20,"scaleCC":22},
         "intensity":{"ccNumber":24,"channel":1,"zeroPercentValue":0,"hundredPercentValue":127,"invert":false},
         "virtualSourceName":"Guckey"}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let mapping = try JSONDecoder().decode(MIDIMapping.self, from: data)
        XCTAssertEqual(mapping.extraTracks.count, 4)
        XCTAssertTrue(mapping.extraTracks.allSatisfy { !$0.enabled })
        XCTAssertEqual(mapping.enabledTrackCount, 1, "老配置升级后保持单轨行为")
        XCTAssertEqual(mapping.extraTracks.map(\.rootCC), [30, 40, 50, 60])
    }

    func testExtraTracksAreNormalizedToFourGroups() throws {
        // 只存了轨道 3（自定义编号）的配置：轨道 2/4/5 要补回默认值
        let json = """
        {"extraTracks":[{"index":3,"enabled":true,"rootCC":41,"scaleCC":43,"intensityCC":45}]}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let mapping = try JSONDecoder().decode(MIDIMapping.self, from: data)
        XCTAssertEqual(mapping.extraTracks.map(\.index), [2, 3, 4, 5])
        let track3 = try XCTUnwrap(mapping.extraTracks.first { $0.index == 3 })
        XCTAssertTrue(track3.enabled)
        XCTAssertEqual([track3.rootCC, track3.scaleCC, track3.intensityCC], [41, 43, 45])
        XCTAssertFalse(mapping.extraTracks.first { $0.index == 2 }!.enabled)
        XCTAssertEqual(mapping.activeTrackCCs.map(\.index), [1, 3])
    }

    func testTrackGroupMissingFieldsFallBackToItsDefaults() throws {
        let json = """
        {"index":4,"enabled":true}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let group = try JSONDecoder().decode(TrackCCGroup.self, from: data)
        XCTAssertEqual([group.rootCC, group.scaleCC, group.intensityCC], [50, 52, 54])
        XCTAssertTrue(group.enabled)
    }

    func testMultiTrackMappingRoundTrip() throws {
        var mapping = MIDIMapping.default
        mapping.setEnabledTrackCount(3)
        mapping.extraTracks[1].scaleCC = 47
        mapping.macro.setOverride(88, for: .A)
        let data = try JSONEncoder().encode(mapping)
        let decoded = try JSONDecoder().decode(MIDIMapping.self, from: data)
        XCTAssertEqual(decoded, mapping)
        XCTAssertEqual(decoded.enabledTrackCount, 3)
        XCTAssertEqual(decoded.activeTrackCCs.map(\.scaleCC), [22, 32, 47])
    }
}
