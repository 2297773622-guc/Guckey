import SwiftUI
import AppKit

// MARK: - Guckey VoxMinus 安装与说明

/// 插件本体随 Guckey 一起打包（`Contents/Resources/VoxMinus/`），
/// 这里只负责把它拷到系统的 VST3 目录，省掉用户手动拖文件。
enum VoxMinusInstaller {

    static let pluginName = "Guckey VoxMinus.vst3"

    /// `~/Library/Audio/Plug-Ins/VST3/Guckey VoxMinus.vst3`
    static var targetURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Audio/Plug-Ins/VST3", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
    }

    /// App 包内随附的插件。
    static var bundledURL: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let url = resources
            .appendingPathComponent("VoxMinus", isDirectory: true)
            .appendingPathComponent(pluginName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var installedVersion: String? { version(at: targetURL) }
    static var bundledVersion: String? { bundledURL.flatMap { version(at: $0) } }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: targetURL.path) }

    /// 校验后原子替换到 VST3 目录；失败时保留/回滚旧版。
    static func install() throws {
        guard let bundledURL else {
            throw NSError(domain: "VoxMinus", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "这个构建里没有随附插件，请用打包后的 Guckey 安装包。"
            ])
        }
        try BundleInstaller.atomicallyReplace(source: bundledURL,
                                              target: targetURL,
                                              validateCopy: { try validateBundle(at: $0) })
    }

    /// 安装前同时检查 universal 架构与代码签名，避免 Intel 用户装到无法加载的 arm64 插件。
    static func validateBundle(at bundle: URL) throws {
        let binary = bundle.appendingPathComponent("Contents/MacOS")
            .appendingPathComponent(bundle.deletingPathExtension().lastPathComponent)
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw NSError(domain: "VoxMinus", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "插件缺少可执行文件：\(binary.lastPathComponent)"
            ])
        }
        _ = try run("/usr/bin/lipo", arguments: [binary.path, "-verify_arch", "arm64", "x86_64"])
        _ = try run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", bundle.path])
    }

    private static func run(_ executable: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw NSError(domain: "VoxMinus", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法执行 \(URL(fileURLWithPath: executable).lastPathComponent)：\(error.localizedDescription)"
            ])
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: output + errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "VoxMinus", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "插件校验失败：\(detail.isEmpty ? "exit \(process.terminationStatus)" : detail)"
            ])
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func revealInFinder() {
        let folder = targetURL.deletingLastPathComponent()
        if isInstalled {
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        } else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
    }

    private static func version(at url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }
}

/// 通用 bundle 原子替换器：临时副本 → 校验 → 备份旧版 → swap → 失败回滚。
enum BundleInstaller {

    struct RollbackFailed: LocalizedError {
        let original: Error
        let rollback: Error
        let backupURL: URL

        var errorDescription: String? {
            "安装失败（\(original.localizedDescription)），且回滚失败（\(rollback.localizedDescription)）。旧版备份保留在：\(backupURL.path)"
        }
    }

    static func atomicallyReplace(source: URL,
                                  target: URL,
                                  fileManager: FileManager = .default,
                                  validateCopy: ((URL) throws -> Void)? = nil,
                                  moveItem: ((URL, URL) throws -> Void)? = nil) throws {
        let move = moveItem ?? { try fileManager.moveItem(at: $0, to: $1) }
        let parent = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        let token = UUID().uuidString
        let staging = parent.appendingPathComponent(".\(target.lastPathComponent).staging-\(token)")
        let backup = parent.appendingPathComponent(".\(target.lastPathComponent).backup-\(token)")
        defer { try? fileManager.removeItem(at: staging) }

        try fileManager.copyItem(at: source, to: staging)
        try validateCopy?(staging)

        let hadTarget = fileManager.fileExists(atPath: target.path)
        var backupExists = false
        if hadTarget {
            try move(target, backup)
            backupExists = true
        }

        do {
            try move(staging, target)
        } catch {
            if backupExists {
                do {
                    try move(backup, target)
                    backupExists = false
                } catch let rollbackError {
                    throw RollbackFailed(original: error, rollback: rollbackError, backupURL: backup)
                }
            }
            throw error
        }

        if backupExists { try? fileManager.removeItem(at: backup) }
    }
}

// MARK: - 面板

struct VoxMinusPanel: View {

    @State private var installedVersion: String? = VoxMinusInstaller.installedVersion
    @State private var status: String = ""
    @State private var failed = false

    private var bundledVersion: String? { VoxMinusInstaller.bundledVersion }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            statusCard
            actionRow
            stepsCard
        }
        .padding(18)
        .frame(width: 470)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { refresh() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("伴奏消音").font(.title2.bold())
            Text("零延迟的中置消除插件，装在 Studio One 的伴奏轨道上。悬浮窗那个麦克风按钮就是它的总开关。")
                .font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(installedVersion == nil ? Color.secondary.opacity(0.5) : Color.green)
                        .frame(width: 8, height: 8)
                    Text(installedVersion == nil ? "尚未安装" : "已安装 v\(installedVersion ?? "")")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    if let bundledVersion, bundledVersion != installedVersion {
                        Text("随附 v\(bundledVersion)")
                            .font(.caption2).foregroundColor(.orange)
                    }
                }
                if !status.isEmpty {
                    Text(status)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(failed ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button(installedVersion == nil ? "安装到 VST3 目录" : "重新安装 / 更新") {
                install()
            }
            .buttonStyle(.borderedProminent)
            Button("在访达中显示") { VoxMinusInstaller.revealInFinder() }
            Spacer()
        }
        .font(.caption)
    }

    private var stepsCard: some View {
        GroupBox(label: Label("怎么用", systemImage: "list.number")) {
            VStack(alignment: .leading, spacing: 7) {
                step(1, "装好后重启 Studio One（或选项 → 位置 → VST3 重新扫描一次），插件列表里会出现 Guckey VoxMinus。")
                step(2, "把它插在放伴奏那条轨道的插入槽里 —— 不要插在人声轨上。")
                step(3, "三个控件：消音强度（默认 85%）、低频保护（默认 240 Hz）、高频柔化（默认开）。鼓变薄就往上拧低频保护，镲片刺耳就确认高频柔化是开着的。")
                step(4, "之后用悬浮窗的麦克风按钮开关它 —— 点亮就消音，熄灭就让插件旁路。Studio One 里不用再点任何东西。")
                Divider()
                Text("人声必须站在正中间才有明显效果。偏左偏右的老录音、现场版，中间声道里没有歌声，它就拆不掉。")
                    .font(.caption2).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("处理是逐采样的 IIR，没有任何前瞻或分块，所以延迟是 0（只有宿主自己的 buffer）。")
                    .font(.caption2).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
        }
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index).").font(.caption.monospacedDigit())
                .foregroundColor(.accentColor)
                .frame(width: 16, alignment: .leading)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func install() {
        do {
            try VoxMinusInstaller.install()
            failed = false
            status = "已校验并原子安装到 ~/Library/Audio/Plug-Ins/VST3/，重启 Studio One 后生效"
        } catch {
            failed = true
            status = "安装失败：\(error.localizedDescription)"
        }
        refresh()
    }

    private func refresh() {
        installedVersion = VoxMinusInstaller.installedVersion
    }
}
