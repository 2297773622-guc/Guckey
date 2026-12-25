import SwiftUI

// MARK: - Studio One 配置指南

struct StudioOneGuideView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                chainCard
                stepCard
                keyCard
                failCard
            }
            .padding(.bottom, 16)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Studio One 配置指南").font(.title2.bold())
            Text("按下面 8 步配一次，之后换歌自动跟随。")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var chainCard: some View {
        GroupBox(label: Label("数据链路", systemImage: "point.3.connected.trianglepath.dotted")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    chip("Guckey", .teal)
                    arrow
                    chip("虚拟 MIDI 源\n\(appState.mapping.virtualSourceName)", .cyan)
                    arrow
                    chip("Studio One\n外部设备", .blue)
                    arrow
                    chip("宏旋钮\nRoot / Scale", .indigo)
                    arrow
                    chip("修音插件\nKey / Scale", .purple)
                }
            }
            .padding(6)
        }
    }

    private var stepCard: some View {
        GroupBox(label: Label("一次性配置（约 3 分钟）", systemImage: "list.number")) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(index + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.cyan)
                            .frame(width: 20, alignment: .leading)
                        Text(step)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(6)
        }
    }

    private var steps: [String] {
        [
            "确认 Guckey 已在「设置 → 虚拟 MIDI 源」创建端点（默认 \(appState.mapping.virtualSourceName)）。",
            channelStep,
            "打开宏控制面板（宏控制视图）。右键 Knob → 分配 / Control Link → MIDI 学习，然后在本工具「宏控制」页点「扫动 Root 旋钮」，让 Knob 学到 Root。",
            "新建一个空 Knob，添加目标 = 修音插件的 Scale 参数，同样学习 CC#\(appState.mapping.macro.scaleCC)（对应「扫动 Scale 旋钮」按钮）。",
            "对插件的 Key / Scale 参数上的映射确认一次：宏旋钮 → 添加目标 → 选择插件与参数。之后旋钮数值变化会直接改插件。",
            "强度：再建一个 Knob，添加目标 = Speed / Retune，学习 CC#\(appState.mapping.intensity.ccNumber)（本工具「宏控制」页有「扫动强度旋钮」按钮）。",
            "多轨（可选）：同一条修音插件挂在多条轨道时，到「MIDI 映射」页把「同时控制的轨道数」调到实际轨道数。每条轨道各建一套宏旋钮，点该轨道行的「扫动 MIDI CC」（依次扫 Root → Scale → 强度），按顺序逐个旋钮学习；Guckey 会把相同的数值同时发给所有已启用轨道。",
            "在「宏控制」页逐一核对 12 个音级与 Major / Minor 的 CC 值；对不上时用 ± 微调（会写进映射表，重启不丢）。"
        ]
    }

    private var keyCard: some View {
        GroupBox(label: Label("当前 CC 编号", systemImage: "number")) {
            VStack(alignment: .leading, spacing: 4) {
                row("Root", "CC#\(appState.mapping.macro.rootCC)", appState.hasCurrentResult ? "12 档，现在 \(appState.currentKey.displayName) → \(appState.rootCCValue)" : "12 档，等待稳定结果")
                row("Scale", "CC#\(appState.mapping.macro.scaleCC)", "\(scaleLabel)，Major=\(appState.mapping.macro.majorValue) / Minor=\(appState.mapping.macro.minorValue)")
                row("强度", "CC#\(appState.mapping.intensity.ccNumber)", "\(Int(appState.intensity))% → \(KeyMIDIMapper.intensityCCValue(percent: appState.intensity, mapping: appState.mapping))")
                row("通道", "Root/Scale \(appState.mapping.macro.channel)", "强度通道 \(appState.mapping.intensity.channel)；各自单通道发送，不做多通道广播")
                row("多轨", appState.mapping.enabledTrackCount > 1 ? "\(appState.mapping.enabledTrackCount) 条轨道" : "单轨",
                    appState.mapping.enabledTrackCount > 1
                        ? appState.mapping.activeTrackCCs.map { "轨\($0.index) #\($0.rootCC)/\($0.scaleCC)/\($0.intensityCC)" }.joined(separator: " · ")
                        : "在「MIDI 映射」页可按轨道数启用更多组 CC")
            }
            .padding(6)
        }
    }

    private var failCard: some View {
        GroupBox(label: Label("常见失败点", systemImage: "exclamationmark.triangle")) {
            VStack(alignment: .leading, spacing: 6) {
                bullet("旋钮学不到 → 先在本工具点对应的「扫动 Root / Scale / 强度旋钮」（或「MIDI 映射」里的「扫动 MIDI CC」），再在宿主里点 MIDI 学习，顺序不能反。")
                bullet("宏旋钮能学到但插件不动 → 「添加目标」还没做，或目标选错了参数。")
                bullet("Key 对但 Scale 不对 → 「宏控制」里选对修音插件，再点一次「重算」。")
                bullet("Studio One 的宏旋钮在「外部设备」未注册时收不到 CC → 回到第 2 步检查 Receive From。")
                bullet("多轨时只有第 1 条轨道跟着变 → 「MIDI 映射」里确认已启用对应轨道数，且每条轨道的宏旋钮学的是自己那一组 CC（轨道 2 = 30/32/34，轨道 3 = 40/42/44…），用该行的「扫动 MIDI CC」逐条 Learn。")
            }
            .padding(6)
        }
    }

    // MARK: 组件

    private var scaleLabel: String {
        if let preset = TuningPluginPreset.find(appState.mapping.macro.plugin) {
            return "\(preset.name) \(preset.scaleCount) 项"
        }
        return "\(appState.mapping.macro.scaleSteps) 项等分"
    }

    private var channelStep: String {
        let macroChannel = appState.mapping.macro.channel
        let intensityChannel = appState.mapping.intensity.channel
        if macroChannel == intensityChannel {
            return "Studio One → 选项 → 外部设备 → 添加… → 新建键盘：名称填 Guckey，接收自选 \(appState.mapping.virtualSourceName)，MIDI 通道勾 \(macroChannel)。"
        }
        return "Studio One → 选项 → 外部设备 → 添加… → 新建键盘：名称填 Guckey，接收自选 \(appState.mapping.virtualSourceName)；Root/Scale 勾通道 \(macroChannel)，强度使用通道 \(intensityChannel)（通道不同时需再建一个外部设备）。"
    }

    private func row(_ title: String, _ value: String, _ note: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 46, alignment: .leading)
            Text(value).font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 110, alignment: .leading)
            Text(note).font(.caption2).foregroundColor(.secondary)
            Spacer(minLength: 0)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").font(.caption).foregroundColor(.orange)
            Text(text).font(.caption2).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chip(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.18)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(color.opacity(0.4), lineWidth: 1))
    }

    private var arrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 9))
            .foregroundColor(.secondary)
    }
}
