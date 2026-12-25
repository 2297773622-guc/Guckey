import Foundation

// MARK: - 基调输出策略（单一方案：宏控制 CC）

/// 一条 CC 的出口。抽成协议只为可测：真机是 CoreMIDI，测试里换成记账用的假出口。
protocol CCSink: AnyObject {
    func sendCC(number: Int, value: Int, channel: Int)
}

extension MIDIController: CCSink {}

protocol KeyOutputStrategy: AnyObject {
    /// 检测到新基调 / 用户手动更正时调用。值没变化时不重复发送。
    func apply(key: KeySignature, mapping: MIDIMapping)
    /// 心跳：仅当缓存与目标不一致时补发，正常情况下是空操作。
    func refresh()
    /// 强制重申当前值：清空去重缓存并取消尚未执行的旧补发批次。
    func refresh(force: Bool)
    /// 断开 / 暂停 / 退出时调用：清空「上次已发送」缓存，下次一定重发。
    func panic()
}

/// 宏控制 CC 的两种角色。
enum MacroCCRole: String, CaseIterable, Identifiable {
    case root, scale
    var id: String { rawValue }
    var label: String { self == .root ? "Root / 基调" : "Scale / 调式" }
}

/// 把基调编码成两条 CC，驱动 Studio One 宏控制器的两个旋钮。
///
/// 链路：本工具 → CC（虚拟 MIDI 源）→ 外部设备 → 宏旋钮 →「添加目标」→ 插件 Key/Scale。
/// 因此插件本身不必接收 MIDI，Key/Scale 也不必是 automation 参数——
/// 宏旋钮是宿主参数，Learn 得到的就是它。
///
/// 多轨（v1.4.0）：`mapping.activeTrackCCs` 里每一组 CC 代表一条轨道；同一数值同时发给
/// 所有已启用的组（同一首歌各轨道基调相同）。去重缓存按 CC 编号分别记 —— 这样运行中
/// 新启用一条轨道时，它的 CC 还没有「上次发送」记录，下一拍会自动补发，不用等换调。
///
/// 噪声控制：只在值变化时发送（换调才发），同值连发用于对抗链路丢包。
final class MacroCCStrategy: KeyOutputStrategy {

    private let midi: any CCSink
    private let log: (String) -> Void

    private var lastKey: KeySignature?
    private var lastMapping: MIDIMapping?
    /// 上次发给某个 CC 编号的值（按 CC 编号分桶，而不是按轨道 —— 轨道启停不影响其它轨道）。
    private var lastRootSent: [Int: Int] = [:]
    private var lastScaleSent: [Int: Int] = [:]
    /// 每次 apply/resend/panic/raw-send 都会递增，使已排队的旧补发批次失效。
    private var generation: UInt64 = 0
    private var repeatWork: [DispatchWorkItem] = []

    init(midi: any CCSink, log: @escaping (String) -> Void) {
        self.midi = midi
        self.log = log
    }

    func apply(key: KeySignature, mapping: MIDIMapping) {
        invalidateRepeats()
        lastKey = key
        lastMapping = mapping
        transmit(key: key, mapping: mapping)
    }

    func refresh() {
        refresh(force: false)
    }

    func refresh(force: Bool) {
        guard let key = lastKey, let mapping = lastMapping else { return }
        if force {
            invalidateRepeats()
            lastRootSent.removeAll()
            lastScaleSent.removeAll()
        }
        transmit(key: key, mapping: mapping)
    }

    /// 强制重发：清掉缓存后立刻再发一次（改完映射、DAW 重连时用）。
    func resend(key: KeySignature, mapping: MIDIMapping) {
        invalidateRepeats()
        lastKey = key
        lastMapping = mapping
        lastRootSent.removeAll()
        lastScaleSent.removeAll()
        transmit(key: key, mapping: mapping)
    }

    func panic() {
        // CC 没有「按住的音符」，不存在卡音；清缓存即可。
        invalidateRepeats()
        lastRootSent.removeAll()
        lastScaleSent.removeAll()
        lastKey = nil
        lastMapping = nil
    }

    /// 校准用：发一条原始 CC，不改变当前基调缓存（找不到正确档位时逐步微调）。
    ///
    /// `groupIndex` 为空 → 发给全部已启用轨道（校准数值各轨共享）；
    /// 指定轨道序号 → 只发那一组（Learn 扫动时用，避免把其它轨道一起扫）。
    func sendRaw(role: MacroCCRole, value: Int, mapping: MIDIMapping, groupIndex: Int? = nil) {
        // 校准/扫动是新的权威值，旧基调的延迟补发不能随后覆盖它。
        invalidateRepeats()
        let cfg = mapping.macro
        for group in targets(in: mapping, groupIndex: groupIndex) {
            let number = role == .root ? group.rootCC : group.scaleCC
            midi.sendCC(number: number,
                        value: MIDIController.clamp(value, 0, 127),
                        channel: channel(for: cfg))
        }
    }

    // MARK: 内部

    private func channel(for cfg: MacroControlConfig) -> Int {
        // 始终单通道：多通道广播会让 MIDI 学习里冒出 16 个重复旋钮，真机上也并不更稳。
        MIDIController.clamp(cfg.channel, 1, 16)
    }

    /// 选出发送目标：指定了轨道就只取那一组（找不到时退回第 1 轨），否则取全部启用轨道。
    private func targets(in mapping: MIDIMapping, groupIndex: Int?) -> [TrackCCSet] {
        let all = mapping.activeTrackCCs
        guard let groupIndex else { return all }
        let matched = all.filter { $0.index == groupIndex }
        return matched.isEmpty ? Array(all.prefix(1)) : matched
    }

    private func transmit(key: KeySignature, mapping: MIDIMapping) {
        let cfg = mapping.macro
        let ch = channel(for: cfg)
        let groups = mapping.activeTrackCCs
        let rootValue = KeyMIDIMapper.macroRootValue(for: key, config: cfg)
        let scaleValue = KeyMIDIMapper.macroScaleValue(for: key, config: cfg)

        var rootNumbers: [Int] = []
        var scaleNumbers: [Int] = []
        for group in groups {
            if lastRootSent[group.rootCC] != rootValue {
                emit(number: group.rootCC, value: rootValue, channel: ch, cfg: cfg)
                lastRootSent[group.rootCC] = rootValue
                if !rootNumbers.contains(group.rootCC) { rootNumbers.append(group.rootCC) }
            }
            if cfg.sendScale, lastScaleSent[group.scaleCC] != scaleValue {
                emit(number: group.scaleCC, value: scaleValue, channel: ch, cfg: cfg)
                lastScaleSent[group.scaleCC] = scaleValue
                if !scaleNumbers.contains(group.scaleCC) { scaleNumbers.append(group.scaleCC) }
            }
        }

        var changed: [String] = []
        if !rootNumbers.isEmpty {
            changed.append("Root \(Self.ccList(rootNumbers))=\(rootValue)")
        }
        if !scaleNumbers.isEmpty {
            changed.append("Scale \(Self.ccList(scaleNumbers))=\(scaleValue)")
        }
        guard !changed.isEmpty else { return }
        let target = cfg.sendScale ? key.displayName : "\(key.root.symbol)"
        log("宏控制 → \(target)：\(changed.joined(separator: " / "))")
    }

    /// `[20, 30]` → `CC#20/#30`
    private static func ccList(_ numbers: [Int]) -> String {
        "CC#" + numbers.map(String.init).joined(separator: "/#")
    }

    private func emit(number: Int, value: Int, channel: Int, cfg: MacroControlConfig) {
        midi.sendCC(number: number, value: value, channel: channel)
        let repeats = max(1, cfg.repeatCount)
        guard repeats > 1 else { return }
        let gap = max(5, cfg.repeatGapMs)
        let expectedGeneration = generation
        for index in 1..<repeats {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                self.midi.sendCC(number: number, value: value, channel: channel)
            }
            repeatWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(gap * index) / 1000.0, execute: work)
        }
    }

    private func invalidateRepeats() {
        generation &+= 1
        for work in repeatWork { work.cancel() }
        repeatWork.removeAll()
    }
}

// MARK: - 电音强度（0-100% → CC）

/// 强度独立走一条 CC，与宏控制无关；多轨时每条已启用轨道各发自己那条强度 CC。
/// 反向语义参数（如 Retune Speed）在 IntensityMapping 层反转。
final class IntensityOutputController {
    /// 与 `MacroCCStrategy` 一样面向 `CCSink`：真机传 `MIDIController`，测试里传记账假出口。
    private let midi: any CCSink

    init(midi: any CCSink) { self.midi = midi }

    /// 与宏控制一致：始终单通道（取映射里填的通道号）。
    func channel(mapping: MIDIMapping) -> Int {
        MIDIController.clamp(mapping.intensity.channel, 1, 16)
    }

    func apply(percent: Double, mapping: MIDIMapping) {
        let value = KeyMIDIMapper.intensityCCValue(percent: percent, mapping: mapping)
        send(rawValue: value, mapping: mapping)
    }

    /// 直接发一个指定值（Learn 时扫动用，不改变强度状态）。
    /// `groupIndex` 为空 → 发给全部已启用轨道；指定轨道 → 只发那一组。
    func send(rawValue: Int, mapping: MIDIMapping, groupIndex: Int? = nil) {
        let ch = channel(mapping: mapping)
        let all = mapping.activeTrackCCs
        var targets = all
        if let groupIndex {
            let matched = all.filter { $0.index == groupIndex }
            targets = matched.isEmpty ? Array(all.prefix(1)) : matched
        }
        for group in targets {
            midi.sendCC(number: group.intensityCC,
                        value: MIDIController.clamp(rawValue, 0, 127),
                        channel: ch)
        }
    }
}

// MARK: - 单轨三合一 Learn 扫动

/// 「扫动 MIDI CC」按钮用的事件序列：一条轨道依次扫动 Root → Scale → 强度三条 CC，
/// 各扫满行程（0…127）后回到当前值。抽成纯函数便于测试，AppState 只负责按节拍播放。
enum TrackSweepPlan {
    struct Event: Equatable {
        enum Parameter: String { case root, scale, intensity }
        let parameter: Parameter
        let cc: Int
        let value: Int
    }

    /// 12 音级 / 调式行程的扫动值：0 起每 16 一档，补上 127。
    static let macroValues: [Int] = {
        var values = stride(from: 0, through: 127, by: 16).map { $0 }
        if values.last != 127 { values.append(127) }
        return values
    }()

    /// 强度行程的扫动值。
    static let intensityValues: [Int] = [0, 24, 48, 72, 96, 127]

    /// `sendScale` 为 false（只驱动 Root 旋钮）时不扫 Scale，免得误学一条不会变的 CC。
    static func events(for group: TrackCCSet, sendScale: Bool = true) -> [Event] {
        var events: [Event] = []
        events += macroValues.map { Event(parameter: .root, cc: group.rootCC, value: $0) }
        if sendScale {
            events += macroValues.map { Event(parameter: .scale, cc: group.scaleCC, value: $0) }
        }
        events += intensityValues.map { Event(parameter: .intensity, cc: group.intensityCC, value: $0) }
        return events
    }
}
