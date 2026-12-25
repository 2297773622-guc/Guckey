import SwiftUI

// MARK: - 基调来源配色（悬浮窗与主窗口共用）

enum KeySourceStyle {
    static func color(_ source: KeySource?) -> Color {
        switch source {
        case .manual: return Color(red: 0.30, green: 0.86, blue: 0.46)   // 绿
        case .cloud: return Color(red: 0.36, green: 0.64, blue: 1.00)    // 蓝
        case .ai: return Color(red: 1.00, green: 0.78, blue: 0.24)       // 黄
        case nil: return Color.gray
        }
    }

    static func label(_ source: KeySource?) -> String {
        source?.label ?? "未定"
    }
}

// MARK: - 主窗口

struct MainWindowView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        TabView {
            OverviewTab()
                .tabItem { Label("概览", systemImage: "waveform.and.magnifyingglass") }
            CloudLibraryView()
                .tabItem { Label("云端库", systemImage: "cloud") }
            MacroControlView()
                .tabItem { Label("宏控制", systemImage: "dial.min") }
            MappingEditorView()
                .tabItem { Label("MIDI 映射", systemImage: "slider.horizontal.3") }
            StudioOneGuideView()
                .tabItem { Label("指南", systemImage: "book") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .padding(14)
        .frame(minWidth: 880, minHeight: 600)
    }
}

// MARK: - 概览

private struct OverviewTab: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Guckey · 基调遥控")
                        .font(.title2.bold())
                    Text("手动记录 → 云端曲库 → AI 实时分析；结果通过 MIDI 驱动修音插件。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    keyCard
                    sourceCard
                    controlCard
                }
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            logPanel
                .frame(width: 290)
        }
    }

    private var keyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前基调").font(.caption).foregroundColor(.secondary)
                    HStack(spacing: 10) {
                        if appState.hasCurrentResult {
                            KeyPickerButton(fontSize: 34)
                        } else {
                            Text("—")
                                .font(.system(size: 34, weight: .bold, design: .rounded))
                                .foregroundColor(.secondary)
                        }
                        SourceBadge(source: appState.keySource,
                                    analyzing: appState.isAnalyzing,
                                    hasCurrentResult: appState.hasCurrentResult)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                        Text(appState.status.label).font(.caption)
                    }
                    Text(appState.hasCurrentResult ? "置信度 \(Int(appState.confidence * 100))%" : "置信度 —")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }

            ProgressView(value: appState.hasCurrentResult ? min(1, max(0, appState.confidence)) : 0, total: 1)
                .accentColor(KeySourceStyle.color(appState.keySource))

            HStack(spacing: 6) {
                Image(systemName: "music.note").foregroundColor(.secondary)
                // 与悬浮窗一致：显示流媒体原样全名（匹配仍走归一化键）
                Text(appState.song?.platformName ?? "未识别到歌曲 / 音源")
                    .font(.caption).lineLimit(1)
                    .truncationMode(.middle)
                    .help(appState.song?.platformName ?? "")
                Spacer()
                Text("点击基调可手动更正")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.045)))
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("三级决策").font(.headline)

            ForEach(KeySource.allCases) { source in
                let stage = stageStatus(for: source)
                HStack(spacing: 8) {
                    Circle()
                        .fill(KeySourceStyle.color(source))
                        .frame(width: 8, height: 8)
                        .opacity(dotOpacity(for: stage.phase))
                    Text("\(source.priority + 1). \(source.label)")
                        .font(.caption.weight(stage.phase == .hit ? .semibold : .regular))
                        .foregroundColor(stage.phase == .hit ? .primary : .secondary)
                        .frame(width: 76, alignment: .leading)
                    Text(stage.text)
                        .font(.caption2.weight(stage.phase == .hit ? .medium : .regular))
                        .foregroundColor(stage.phase == .hit ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }

            Text(appState.decisionLog)
                .font(.caption2.monospaced())
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !appState.decisionDetail.isEmpty {
                Text(appState.decisionDetail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Text("媒体来源：\(appState.mediaSourceLabel)")
                    .font(.caption2).foregroundColor(.secondary)
                Button("刷新媒体信息") { appState.refreshMedia() }
                    .font(.caption2)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.045)))
    }

    /// 每一级在当前真实情况下的状态文字（命中 / 未命中 / 跳过 / 分析中）。
    private func stageStatus(for source: KeySource) -> DecisionStageStatus {
        source.liveStatus(
            active: appState.keySource,
            hasSong: appState.song != nil,
            isDetectionPaused: appState.isDetectionPaused,
            silenceRemaining: appState.stabilizerSnapshot.silenceRemaining,
            sampleCount: appState.stabilizerSnapshot.sampleCount,
            isAICacheHit: appState.keySource == .ai && appState.decisionDetail.contains("自动缓存")
        )
    }

    private func dotOpacity(for phase: DecisionStagePhase) -> Double {
        switch phase {
        case .hit: return 1
        case .analyzing: return 0.85
        case .skipped, .missed, .idle: return 0.25
        }
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("电音强度").font(.headline)
                Spacer()
                Text("\(Int(appState.intensity))%  →  CC#\(appState.mapping.intensity.ccNumber) = \(KeyMIDIMapper.intensityCCValue(percent: appState.intensity, mapping: appState.mapping))")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Slider(value: $appState.intensity, in: 0...100)

            HStack(spacing: 10) {
                Picker("检测模式", selection: Binding(
                    get: { appState.detectionMode },
                    set: { appState.setDetectionMode($0) }
                )) {
                    ForEach(DetectionMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button(appState.isDetectionPaused ? "恢复检测" : "暂停检测") {
                    appState.togglePause()
                }
                Button("显示 / 隐藏悬浮窗") { appState.toggleFloating() }
                Button("重申基调") { appState.reapplyKey() }
            }
            .font(.caption)

            if let message = appState.lastMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.045)))
    }

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MIDI 事件 / 日志").font(.headline)
                Spacer()
                Button("清空") { appState.midiLog.removeAll() }
                    .font(.caption)
                    .buttonStyle(.plain)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(appState.midiLog.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(line.contains("⚠️") ? .orange : .secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(6)
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.22)))
        }
    }

    private var statusColor: Color {
        switch appState.status {
        case .detecting: return .yellow
        case .synced: return .green
        case .midiError: return .red
        case .paused: return .gray
        }
    }
}

// MARK: - 来源徽标（带 AI 脉冲）

struct SourceBadge: View {
    let source: KeySource?
    let analyzing: Bool
    let hasCurrentResult: Bool

    @State private var pulse = false

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                if analyzing && hasCurrentResult {
                    Circle()
                        .stroke(KeySourceStyle.color(source).opacity(0.6), lineWidth: 1.5)
                        .frame(width: 14, height: 14)
                        .scaleEffect(pulse ? 1.8 : 0.6)
                        .opacity(pulse ? 0 : 1)
                        .animation(.easeOut(duration: 1.1).repeatForever(autoreverses: false), value: pulse)
                }
                Circle()
                    .fill(KeySourceStyle.color(source))
                    .frame(width: 7, height: 7)
            }
            .frame(width: 16, height: 16)
            .onAppear { pulse = true }
            .onChange(of: analyzing) { newValue in pulse = newValue }

            Text(!hasCurrentResult ? "等待" : (analyzing && source == .ai ? "AI 分析中" : KeySourceStyle.label(source)))
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(hasCurrentResult ? KeySourceStyle.color(source) : .gray)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill((hasCurrentResult ? KeySourceStyle.color(source) : .gray).opacity(0.14)))
    }
}
