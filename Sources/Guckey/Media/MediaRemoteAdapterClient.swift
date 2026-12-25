import Foundation

// MARK: - 资源定位

/// adapter 的三件套：framework（给 perl dlopen）、上游 perl 脚本、自检客户端。
///
/// 打包后布局：
/// - `Guckey.app/Contents/Frameworks/MediaRemoteAdapter.framework`
/// - `Guckey.app/Contents/Resources/mediaremote-adapter.pl`
/// - `Guckey.app/Contents/Resources/MediaRemoteAdapterTestClient`
///
/// `swift build` 直接跑时从 `~/Library/Application Support/Guckey/MediaRemoteAdapter/` 找
/// （`Scripts/build_adapter.sh --install` 会装到那里）。
struct MediaRemoteAdapterResources {

    let framework: URL
    let script: URL
    let testClient: URL?

    /// 允许的几处根目录，按优先级排列。framework 与脚本可以不同目录（App 包内就是分开的）。
    static func candidateRoots(bundle: Bundle = .main,
                               executableDirectory: URL? = Bundle.main.executableURL?
                                .deletingLastPathComponent(),
                               appSupport: URL? = defaultAppSupportRoot) -> [URL] {
        var roots: [URL] = []
        if let frameworks = bundle.privateFrameworksURL { roots.append(frameworks) }
        if let resources = bundle.resourceURL { roots.append(resources) }
        if let exeDir = executableDirectory { roots.append(exeDir) }
        if let appSupport { roots.append(appSupport) }
        // 去重，避免 `swift build` 下 resourceURL 与 executableDirectory 指向同一处
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static var defaultAppSupportRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Guckey/MediaRemoteAdapter", isDirectory: true)
    }

    /// 在给定根目录里找第一组合法的 framework + 脚本。
    static func locate(in roots: [URL], fileManager: FileManager = .default) -> MediaRemoteAdapterResources? {
        for root in roots {
            let framework = root.appendingPathComponent("MediaRemoteAdapter.framework", isDirectory: true)
            let binary = framework.appendingPathComponent("MediaRemoteAdapter")
            guard fileManager.fileExists(atPath: binary.path) else { continue }

            // 脚本与 test client 允许和 framework 同目录，也允许放在别的候选根里。
            let searchDirs = [root] + roots.filter { $0 != root }
            guard let script = searchDirs
                .map({ $0.appendingPathComponent("mediaremote-adapter.pl") })
                .first(where: { fileManager.fileExists(atPath: $0.path) }) else { continue }

            let testClient = searchDirs
                .map({ $0.appendingPathComponent("MediaRemoteAdapterTestClient") })
                .first(where: { fileManager.isExecutableFile(atPath: $0.path) })

            return MediaRemoteAdapterResources(framework: framework, script: script, testClient: testClient)
        }
        return nil
    }

    static func locateDefault() -> MediaRemoteAdapterResources? {
        locate(in: candidateRoots())
    }
}

// MARK: - perl 托管的 adapter 客户端

/// 通过系统自带的 `/usr/bin/perl` 读取「正在播放」。
///
/// 为什么绕这一圈：macOS 15.4 起 `mediaremoted` 只对 Apple 签名的进程返回 NowPlaying，
/// 第三方 App 直接调 `MRMediaRemoteGetNowPlayingInfo` 得到空字典 / Code 3；
/// 私有 entitlement `com.apple.mediaremote.now-playing-read-access` 会被 AMFI 拒绝（status 137）。
/// `perl` 是 Apple 平台二进制，由它 `dlopen` 我们的 framework 代读，结果以 JSON 行写到 stdout。
///
/// 生命周期：`start()` 拉起 `perl … stream`，`stop()` 必须被调用（App 退出 / 模块销毁），
/// 否则会留下孤儿 perl 进程 —— 它是常驻的，不会自己退出。
final class MediaRemoteAdapterClient {

    struct Track: Equatable {
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
        var bundleID: String?
    }

    enum Status: Equatable {
        case idle
        case checking                    // 正在跑 test 自检
        case streaming                   // 子进程在跑，事件驱动
        case failed(String)              // 自检失败 / 反复退出，调用方应回退
    }

    /// 主线程回调：曲目变化（nil = 当前没有可识别的曲目）。
    var onTrack: ((Track?) -> Void)?
    /// 主线程回调：状态变化。
    var onStatusChange: ((Status) -> Void)?

    /// status / lastEventAt / generation 可能被主线程读取、后台队列写入，
    /// 因此用独立锁保护；进程与管道状态仍只属于 queue。
    private let stateLock = NSLock()
    private var _status: Status = .idle
    private var _lastEventAt: Date?
    private var _generation: UInt64 = 0
    private var _stopped = true

    var status: Status {
        stateLock.lock(); defer { stateLock.unlock() }
        return _status
    }

    var lastEventAt: Date? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastEventAt
    }

    var currentGeneration: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _generation
    }

    var hasActiveChildren: Bool {
        syncValueOnQueue {
            [process, selfTestProcess, probeProcess].contains { $0?.isRunning == true }
        }
    }

    var isProbeInFlight: Bool {
        syncValueOnQueue { probeInFlight }
    }

    var isStreaming: Bool {
        if case .streaming = status { return true }
        return false
    }

    /// 资源齐全且没被判定失败。
    var isUsable: Bool {
        guard layout != nil else { return false }
        if case .failed = status { return false }
        return true
    }

    var statusText: String {
        switch status {
        case .idle: return "未启动"
        case .checking: return "自检中"
        case .streaming: return "流媒体适配器"
        case .failed(let reason): return "降级（\(reason)）"
        }
    }

    private let layout: MediaRemoteAdapterResources?
    private let queue = DispatchQueue(label: "guckey.mra.client", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var process: Process?
    private var pipe: Pipe?
    private var lineBuffer = Data()
    private var restartAttempts = 0
    private var restartWork: DispatchWorkItem?
    private var lastStartAt: Date?
    private var selfTestProcess: Process?
    private var probeProcess: Process?
    private var probeInFlight = false

    /// 退避重启上限：60 s 内连续失败 4 次就不再拉起，交给上层回退。
    private let maxRestartAttempts = 4

    init(layout: MediaRemoteAdapterResources? = MediaRemoteAdapterResources.locateDefault()) {
        self.layout = layout
        queue.setSpecific(key: queueKey, value: 1)
    }

    /// 退出路径上 stop() 可能在队列内部被间接触发，直接 sync 会死锁。
    private func syncOnQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }

    private func syncValueOnQueue<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return work() }
        var value: T!
        queue.sync { value = work() }
        return value
    }

    private func isStopped() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _stopped
    }

    private func setStatus(_ newValue: Status, generation: UInt64? = nil) {
        stateLock.lock()
        let changed = _status != newValue
        _status = newValue
        let gen = generation ?? _generation
        stateLock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentGeneration == gen else { return }
            self.onStatusChange?(newValue)
        }
    }

    private func setLastEventAt(_ value: Date?, generation: UInt64) {
        stateLock.lock()
        guard _generation == generation else { stateLock.unlock(); return }
        _lastEventAt = value
        stateLock.unlock()
    }

    private func terminate(_ process: Process?, timeout: TimeInterval) {
        guard let process else { return }
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { kill(pid, SIGKILL) }
    }

    deinit {
        // 兜底：正常路径由 AppState.shutdown() → MediaMonitor.stop() → stop() 负责。
        hardKill()
    }

    // MARK: 启动 / 停止

    /// 清掉上一次崩溃（SIGKILL / 崩溃）留下的孤儿 perl。
    ///
    /// 只看 `ppid == 1` 的：正常运行时 perl 的父进程是 Guckey，绝不可能是 1；
    /// 变成 1 说明父进程已经没了。再加上命令行里必须同时出现本 App 名与 adapter 脚本，
    /// 所以不会误杀别的 App 用的同一份 adapter。
    ///
    /// 用 `sysctl` 而不是 `ps`：一是省一次 fork，二是不受外部命令输出格式影响
    /// （`ps` 在受限环境下会被拒绝执行，实测在沙箱里直接 `operation not permitted`）。
    static func sweepOrphans() {
        for proc in orphanProcesses() {
            kill(proc.pid, SIGTERM)
            NSLog("[Guckey/adapter] 回收孤儿进程 pid=%d", Int(proc.pid))
        }
    }

    /// 列出现存的孤儿 adapter：`ppid == 1` 且命令行同时包含 adapter 脚本与 Guckey。
    static func orphanProcesses() -> [(pid: pid_t, command: String)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 1)
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return [] }
        let count = min(size / stride, procs.count)

        var result: [(pid_t, String)] = []
        for index in 0..<count {
            let info = procs[index]
            let pid = info.kp_proc.p_pid
            guard pid > 0, info.kp_eproc.e_ppid == 1 else { continue }
            guard let command = commandLine(for: pid) else { continue }
            guard command.contains("mediaremote-adapter.pl"), command.contains("Guckey") else { continue }
            result.append((pid, command))
        }
        return result
    }

    /// 读进程的完整命令行（KERN_PROCARGS2：argc + exec_path + argv…）。
    private static func commandLine(for pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        guard size > MemoryLayout<Int32>.size else { return nil }

        var argc: Int32 = 0
        buffer.withUnsafeBytes { raw in
            argc = raw.load(as: Int32.self)
        }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }        // exec path
        while index < size, buffer[index] == 0 { index += 1 }        // 对齐填充

        var args: [String] = []
        for _ in 0..<max(0, Int(argc)) {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            guard index <= size else { break }
            args.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return args.joined(separator: " ")
    }


    /// 先跑一次 `test` 自检，通过才开 stream。自检失败直接 `.failed`，上层回退。
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.prepareStart() else { return }
            self.restartAttempts = 0
            Self.sweepOrphans()
            guard let layout = self.layout else {
                self.setStatus(.failed("未找到适配器"), generation: self.currentGeneration)
                return
            }
            let generation = self.currentGeneration
            self.setStatus(.checking, generation: generation)
            self.runSelfTest(layout, generation: generation) { ok, reason in
                self.queue.async {
                    guard !self.isStopped(), self.currentGeneration == generation else { return }
                    if ok {
                        self.log("adapter 自检通过，开始监听系统媒体")
                        self.launchStream(layout, generation: generation)
                    } else {
                        self.setStatus(.failed(reason), generation: generation)
                        self.log("adapter 自检失败：\(reason)")
                    }
                }
            }
        }
    }

    /// 只在 queue 上调用。并发 start 直接忽略；stop 后的新 start 会拿新 generation。
    private func prepareStart() -> Bool {
        stateLock.lock()
        guard _status != .checking, _status != .streaming else {
            stateLock.unlock()
            return false
        }
        _generation += 1
        _stopped = false
        stateLock.unlock()
        restartWork?.cancel()
        restartWork = nil
        teardownAllChildren()
        return true
    }

    func stop() {
        syncOnQueue {
            stateLock.lock()
            _generation += 1
            _stopped = true
            let generation = _generation
            stateLock.unlock()
            self.restartAttempts = 0
            restartWork?.cancel()
            restartWork = nil
            teardownAllChildren()
            setStatus(.idle, generation: generation)
        }
    }

    /// 退出时的同步收尾：只关心「子进程一定死」，状态更新无所谓。
    /// 主线程调用，最多阻塞 ~0.8 s（正常情况 perl 收到 SIGTERM 后立刻退）。
    private func hardKill() {
        terminate(process, timeout: 0.8)
        terminate(selfTestProcess, timeout: 0.3)
        terminate(probeProcess, timeout: 0.3)
        process = nil
        selfTestProcess = nil
        probeProcess = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
    }

    private func teardownProcess() {
        let oldProcess = process
        let oldPipe = pipe
        process = nil
        pipe = nil
        lineBuffer.removeAll()
        oldPipe?.fileHandleForReading.readabilityHandler = nil
        terminate(oldProcess, timeout: 0.8)
    }

    private func teardownAllChildren() {
        teardownProcess()
        let oldSelfTest = selfTestProcess
        let oldProbe = probeProcess
        selfTestProcess = nil
        probeProcess = nil
        probeInFlight = false
        terminate(oldSelfTest, timeout: 0.3)
        terminate(oldProbe, timeout: 0.3)
    }

    private func teardownAuxiliaryProcesses() {
        let oldSelfTest = selfTestProcess
        let oldProbe = probeProcess
        selfTestProcess = nil
        probeProcess = nil
        probeInFlight = false
        terminate(oldSelfTest, timeout: 0.3)
        terminate(oldProbe, timeout: 0.3)
    }

    // MARK: 自检

    private func runSelfTest(_ layout: MediaRemoteAdapterResources,
                             generation: UInt64,
                             completion: @escaping (Bool, String) -> Void) {
        guard let testClient = layout.testClient else {
            // 没带 test client 就跳过自检：stream 起不来时 terminationHandler 还会兜一次。
            completion(true, "")
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [layout.script.path, layout.framework.path, testClient.path, "test"]
        let devNull = FileHandle(forWritingAtPath: "/dev/null")
        proc.standardOutput = devNull ?? FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            completion(false, "无法执行 perl")
            return
        }
        selfTestProcess = proc
        // 自检是同步阻塞的，放后台队列，最多等 5 s。
        DispatchQueue.global(qos: .utility).async {
            let deadline = Date().addingTimeInterval(5.0)
            while proc.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
                self.queue.async {
                    if self.selfTestProcess === proc { self.selfTestProcess = nil }
                    guard self.currentGeneration == generation, !self.isStopped() else { return }
                    completion(false, "自检超时")
                }
                return
            }
            proc.waitUntilExit()
            let ok = proc.terminationStatus == 0
            let reason = ok ? "" : "权限受限（exit \(proc.terminationStatus)）"
            self.queue.async {
                if self.selfTestProcess === proc { self.selfTestProcess = nil }
                guard self.currentGeneration == generation, !self.isStopped() else { return }
                completion(ok, reason)
            }
        }
    }

    // MARK: stream

    private func launchStream(_ layout: MediaRemoteAdapterResources, generation: UInt64) {
        guard currentGeneration == generation, !isStopped() else { return }
        teardownProcess()
        teardownAuxiliaryProcesses()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [
            layout.script.path,
            layout.framework.path,
            "stream",
            "--no-diff",        // 每条都是完整快照，解析不需要维护合并状态
            "--debounce=300",   // 压掉播放器的高频抖动
            "--no-artwork"      // 封面是几百 KB base64，Guckey 不显示封面
        ]

        let pipe = Pipe()
        // stderr 也并进同一个管道：perl 若报错会写一行非 JSON，解析时按「非 { 开头」丢掉。
        // 用两个管道而不读 stderr 的话，写满内核缓冲会卡死子进程。
        proc.standardOutput = pipe
        proc.standardError = pipe

        proc.terminationHandler = { [weak self] dead in
            guard let self else { return }
            self.queue.async {
                guard self.currentGeneration == generation, self.process === dead else { return }
                let oldPipe = self.pipe
                oldPipe?.fileHandleForReading.readabilityHandler = nil
                self.pipe = nil
                self.process = nil
                guard !self.isStopped() else { return }
                let ranFor = Date().timeIntervalSince(self.lastStartAt ?? Date())
                self.log("adapter 退出：status=\(dead.terminationStatus)，运行 \(Int(ranFor))s")
                self.setStatus(.checking, generation: generation)
                self.scheduleRestart(layout, generation: generation, ranFor: ranFor)
            }
        }

        do {
            try proc.run()
        } catch {
            setStatus(.failed("perl 启动失败"), generation: generation)
            return
        }

        process = proc
        self.pipe = pipe
        lineBuffer.removeAll()
        lastStartAt = Date()
        setLastEventAt(nil, generation: generation)
        setStatus(.streaming, generation: generation)

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.queue.async {
                guard self.currentGeneration == generation, self.process === proc else { return }
                self.ingest(data, generation: generation)
            }
        }
    }

    private func scheduleRestart(_ layout: MediaRemoteAdapterResources,
                                 generation: UInt64,
                                 ranFor: TimeInterval) {
        guard currentGeneration == generation, !isStopped() else { return }
        // 跑够 30 s 才死 → 算偶发（播放器切歌、系统睡眠唤醒），退避计数器清零。
        if ranFor > 30 { restartAttempts = 0 }
        restartAttempts += 1
        if restartAttempts > maxRestartAttempts {
            setStatus(.failed("适配器反复退出"), generation: generation)
            return
        }
        let delay = pow(2.0, Double(restartAttempts - 1)) * 1.0     // 1s, 2s, 4s, 8s
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentGeneration == generation, !self.isStopped() else { return }
            self.restartWork = nil
            self.launchStream(layout, generation: generation)
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 读管道

    private func ingest(_ data: Data, generation: UInt64) {
        guard currentGeneration == generation, !isStopped() else { return }
        guard !data.isEmpty else { return }      // EOF：交给 terminationHandler
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let lineData = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            handle(line: line, generation: generation)
        }
        // 防御：几十秒都没有换行说明不是 JSON 行流，丢掉缓冲避免无限增长。
        if lineBuffer.count > 1_000_000 { lineBuffer.removeAll() }
    }

    private func handle(line: String, generation: UInt64) {
        switch Self.decode(streamLine: line) {
        case .ignore:
            return
        case .empty:
            setLastEventAt(Date(), generation: generation)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGeneration == generation else { return }
                self.onTrack?(nil)
            }
        case .track(let track):
            setLastEventAt(Date(), generation: generation)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGeneration == generation else { return }
                self.onTrack?(track)
            }
        }
    }

    // MARK: 单次探针

    enum ProbeError: LocalizedError {
        case unavailable
        case busy
        case stopped
        case launchFailed
        case timedOut
        case terminated(Int32)
        case invalidOutput

        var errorDescription: String? {
            switch self {
            case .unavailable: return "适配器资源不可用"
            case .busy: return "已有探针正在运行"
            case .stopped: return "适配器已停止"
            case .launchFailed: return "无法启动探针"
            case .timedOut: return "探针超时"
            case .terminated(let status): return "探针异常退出（\(status)）"
            case .invalidOutput: return "探针输出无法解析"
            }
        }
    }

    /// 静默兜底：stream 长时间没有事件时，用一次 `get` 确认「是暂停还是播放器已退出」。
    /// （播放中的曲目 elapsedTime 每秒变化，正常不会静默；静默只可能发生在暂停或进程异常。）
    func probeOnce(completion: @escaping (Result<Track?, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let layout = self.layout else {
                DispatchQueue.main.async { completion(.failure(ProbeError.unavailable)) }
                return
            }
            guard !self.probeInFlight else {
                DispatchQueue.main.async { completion(.failure(ProbeError.busy)) }
                return
            }
            let generation = self.currentGeneration
            guard !self.isStopped() else {
                DispatchQueue.main.async { completion(.failure(ProbeError.stopped)) }
                return
            }
            self.probeInFlight = true

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            proc.arguments = [layout.script.path, layout.framework.path, "get", "--no-artwork"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                self.probeInFlight = false
                DispatchQueue.main.async { completion(.failure(ProbeError.launchFailed)) }
                return
            }
            self.probeProcess = proc

            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(4.0)
                while proc.isRunning && Date() < deadline { usleep(50_000) }
                let timedOut = proc.isRunning
                if timedOut { kill(proc.processIdentifier, SIGKILL) }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                let result: Result<Track?, Error>
                if timedOut {
                    result = .failure(ProbeError.timedOut)
                } else if proc.terminationStatus != 0 {
                    result = .failure(ProbeError.terminated(proc.terminationStatus))
                } else {
                    result = Self.decodeProbeOutput(text)
                }

                self.queue.async {
                    if self.probeProcess === proc {
                        self.probeProcess = nil
                        self.probeInFlight = false
                    }
                    guard self.currentGeneration == generation, !self.isStopped() else {
                        DispatchQueue.main.async { completion(.failure(ProbeError.stopped)) }
                        return
                    }
                    DispatchQueue.main.async { completion(result) }
                }
            }
        }
    }

    private func log(_ message: String) {
        NSLog("[Guckey/adapter] %@", message)
    }

    // MARK: 解析（纯函数，便于测试）

    enum LineResult: Equatable {
        case ignore
        case empty
        case track(Track)
    }

    /// 解析一行 stream 输出。
    /// 形如：`{"type":"data","diff":false,"payload":{...}}`
    /// 非 JSON 行（perl 报错、警告）一律忽略；payload 没有歌名时按「无曲目」处理。
    static func decode(streamLine line: String) -> LineResult {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return .ignore }
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .ignore
        }
        guard (envelope["type"] as? String) == "data",
              let payload = envelope["payload"] as? [String: Any] else { return .ignore }
        return decode(payload: payload)
    }

    /// 解析 `get` 的整段输出（单行 JSON；空字典表示当前没有曲目）。
    static func decode(getOutput text: String) -> Track? {
        if case .success(let track) = decodeProbeOutput(text) { return track }
        return nil
    }

    /// 探针必须区分“成功但无曲目”和“探测失败”，上层不能把失败当无曲目。
    static func decodeProbeOutput(_ text: String) -> Result<Track?, Error> {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") else { continue }
            guard let data = trimmed.data(using: .utf8),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if (payload["type"] as? String) == "data",
               let inner = payload["payload"] as? [String: Any] {
                return decodeProbePayload(inner)
            }
            if payload["title"] != nil || payload["artist"] != nil || payload.isEmpty {
                return decodeProbePayload(payload)
            }
        }
        return .failure(ProbeError.invalidOutput)
    }

    private static func decodeProbePayload(_ payload: [String: Any]) -> Result<Track?, Error> {
        switch decode(payload: payload) {
        case .ignore: return .failure(ProbeError.invalidOutput)
        case .empty: return .success(nil)
        case .track(let track): return .success(track)
        }
    }

    static func decode(payload: [String: Any]) -> LineResult {
        let title = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = (payload["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty || !artist.isEmpty else { return .empty }
        let track = Track(
            title: title,
            artist: artist,
            album: (payload["album"] as? String) ?? "",
            // 缺 playing 时按「在播」处理：能拿到元数据本身就意味着有活动会话。
            isPlaying: (payload["playing"] as? Bool) ?? true,
            bundleID: payload["bundleIdentifier"] as? String
        )
        return .track(track)
    }
}

extension MediaRemoteAdapterClient.LineResult {
    var track: MediaRemoteAdapterClient.Track? {
        if case .track(let value) = self { return value }
        return nil
    }
}
