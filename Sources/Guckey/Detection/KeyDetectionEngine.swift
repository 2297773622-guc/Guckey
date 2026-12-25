import Foundation

// MARK: - 双路基调检测引擎

/// 模式 A（liveAI）：麦克风 / 线路输入 → YIN + FFT 色度 → 调性
/// 模式 B（player）：ScreenCaptureKit 系统音频（13+，失败自动降级 BlackHole）→ 同一 DSP 链
///
/// **职责边界**：本引擎只负责「把音频变成逐帧的调性估计（含置信度）」，
/// 不做防抖、不做迟滞、不做静默期 —— 那些全部由 `KeyStabilizer` + `KeyDecisionEngine` 负责。
/// 这样阈值语义只有一处，UI 上的稳定化面板才有意义。
///
/// 本类只做分析：捕获到的 PCM 不会被写出、回放或送入任何音频输出链路。
final class KeyDetectionEngine: KeyDetectorProtocol {

    weak var delegate: (any KeyDetectorDelegate)?

    private let stateLock = NSLock()
    private let analysisQueueKey = DispatchSpecificKey<UInt8>()
    private var _state: DetectorState = .idle
    private var _mode: DetectionMode
    private var _generation: UInt64 = 0

    var state: DetectorState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var mode: DetectionMode {
        stateLock.lock(); defer { stateLock.unlock() }
        return _mode
    }

    /// 平滑窗口：把最近这段时间的色度平均后再匹配，抑制单帧噪声。
    let smoothingWindow: TimeInterval = 1.5

    private let fftSize = 4096
    private let hop = 2048

    private let analysisQueue = DispatchQueue(label: "guckey.analysis", qos: .userInitiated)
    private let chromaAnalyzer: FFTChromaAnalyzer?
    private let yinEstimator = YINPitchEstimator.Workspace()
    private var decimator = AntiAliasDecimator()
    private let sampleBudget: SampleBudget

    private struct Frame {
        let vector: [Double]
        let time: TimeInterval
    }

    /// 以下分析状态只允许在 analysisQueue 上访问。
    private var frames: [Frame] = []
    private var pending: [Float] = []
    private var pendingSampleRate: Double?
    private var frameCounter = 0
    private var queuedBandLowHz: Double = 60
    private var queuedBandHighHz: Double = 500
    private var decimatedBuffer: [Float] = []

    /// capture / fallback 状态只在主线程访问。
    private var capture: AudioCapturing?
    private var didFallback = false

    init(initialMode: DetectionMode = .player) {
        _mode = initialMode
        chromaAnalyzer = FFTChromaAnalyzer()
        sampleBudget = SampleBudget(limit: fftSize * 8)
        analysisQueue.setSpecific(key: analysisQueueKey, value: 1)
    }

    // MARK: KeyDetectorProtocol

    func startDetection() {
        stopDetection()
        let generation = invalidateGeneration()
        setState(.starting)
        analysisQueue.async { [weak self] in self?.resetAnalysisState() }
        didFallback = false
        attachCapture(for: mode, generation: generation)
    }

    func stopDetection() {
        let oldCapture = capture
        capture = nil
        invalidateGeneration()
        oldCapture?.stop()
        setState(.idle)
        analysisQueue.async { [weak self] in self?.resetAnalysisState() }
    }

    func pauseDetection() {
        let oldCapture = capture
        capture = nil
        invalidateGeneration()
        oldCapture?.stop()
        setState(.paused)
        analysisQueue.async { [weak self] in self?.resetAnalysisState() }
    }

    func resumeDetection() {
        startDetection()
    }

    func setMode(_ mode: DetectionMode) {
        stateLock.lock()
        let changed = _mode != mode
        _mode = mode
        let wasPaused = _state == .paused
        stateLock.unlock()
        if changed && !wasPaused { startDetection() }
    }

    // MARK: 捕获器装配

    /// 兼容旧调用方；新调用方直接使用 setBandRange(low:high:)。
    var bandLowHz: Double {
        get { analysisDiagnostics.bandLowHz }
        set { setBandRange(low: newValue, high: bandHighHz) }
    }

    var bandHighHz: Double {
        get { analysisDiagnostics.bandHighHz }
        set { setBandRange(low: bandLowHz, high: newValue) }
    }

    /// 分析频段更新也必须进入串行队列，避免与正在执行的 FFT 并发读写。
    func setBandRange(low: Double, high: Double) {
        let lower = max(20, low)
        let upper = max(lower + 10, high)
        analysisQueue.async { [weak self] in
            self?.queuedBandLowHz = lower
            self?.queuedBandHighHz = upper
        }
    }

    struct AnalysisDiagnostics: Equatable {
        var generation: UInt64
        var pendingSampleCount: Int
        var evaluatedFrameCount: Int
        var queuedSampleCount: Int
        var droppedAudioBufferCount: Int
        var bandLowHz: Double
        var bandHighHz: Double
    }

    var analysisDiagnostics: AnalysisDiagnostics {
        if DispatchQueue.getSpecific(key: analysisQueueKey) != nil {
            return makeAnalysisDiagnostics()
        }
        return analysisQueue.sync { makeAnalysisDiagnostics() }
    }

    private func makeAnalysisDiagnostics() -> AnalysisDiagnostics {
        AnalysisDiagnostics(generation: currentGeneration(),
                            pendingSampleCount: pending.count,
                            evaluatedFrameCount: frameCounter,
                            queuedSampleCount: sampleBudget.reservedCount,
                            droppedAudioBufferCount: sampleBudget.droppedCount,
                            bandLowHz: queuedBandLowHz,
                            bandHighHz: queuedBandHighHz)
    }

    private func attachCapture(for mode: DetectionMode,
                               forceSystemInput: Bool = false,
                               generation: UInt64) {
        capture?.stop()

        let source: AudioCapturing
        switch mode {
        case .liveAI:
            source = MicrophoneCapture()
        case .player:
            if forceSystemInput {
                source = SystemInputCapture()
            } else if #available(macOS 13.0, *) {
                source = ScreenCaptureKitCapture()
            } else {
                // macOS 12 及以下：没有 ScreenCaptureKit 音频，直接用虚拟声卡
                source = SystemInputCapture()
            }
        }

        capture = source
        source.onStarted = { [weak self] in
            self?.handleCaptureStarted(source, generation: generation)
        }
        source.onSamples = { [weak self] samples, rate in
            self?.consume(samples, rate: rate, generation: generation)
        }
        source.onError = { [weak self] message in
            self?.handleCaptureError(source, mode: mode, generation: generation, message: message)
        }
        source.start()
    }

    private func handleCaptureStarted(_ source: any AudioCapturing, generation: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.capture === source, self.isCurrentGeneration(generation) else { return }
            self.setState(.running)
        }
    }

    private func handleCaptureError(_ source: any AudioCapturing,
                                    mode: DetectionMode,
                                    generation: UInt64,
                                    message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.capture === source, self.isCurrentGeneration(generation) else { return }
            self.delegate?.keyDetector(self, didFail: message)
            self.setState(.failed)

            guard mode == .player, !self.didFallback else { return }
            self.didFallback = true
            let fallbackGeneration = self.invalidateGeneration()
            self.analysisQueue.async { [weak self] in self?.resetAnalysisState() }
            self.setState(.starting)
            self.attachCapture(for: .player, forceSystemInput: true, generation: fallbackGeneration)
            self.delegate?.keyDetector(self,
                didFail: "已自动降级为虚拟声卡输入：请把 BlackHole 设为系统默认输入设备")
        }
    }

    // MARK: 分帧

    private func consume(_ samples: [Float], rate: Double, generation: UInt64) {
        guard !samples.isEmpty, isCurrentGeneration(generation) else { return }
        // 在入队前预留容量：即使 DSP 暂时跟不上，也不会让闭包无限堆积 PCM。
        guard sampleBudget.reserve(samples.count) else { return }
        analysisQueue.async { [weak self] in
            defer { self?.sampleBudget.release(samples.count) }
            guard let self else { return }
            guard self.isCurrentGeneration(generation) else { return }
            if let pendingRate = self.pendingSampleRate, abs(pendingRate - rate) > 0.1 {
                self.pending.removeAll(keepingCapacity: true)
                self.frameCounter = 0
            }
            self.pendingSampleRate = rate
            self.pending.append(contentsOf: samples)
            self.drainFrames(rate: rate, generation: generation)
        }
    }

    private func resetAnalysisState() {
        frames.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        pendingSampleRate = nil
        frameCounter = 0
        decimatedBuffer.removeAll(keepingCapacity: true)
    }

    private func drainFrames(rate: Double, generation: UInt64) {
        while pending.count >= fftSize {
            guard isCurrentGeneration(generation) else { return }
            let frame = Array(pending.prefix(fftSize))
            pending.removeFirst(hop)
            process(frame: frame, rate: rate, generation: generation)
        }
        if pending.count > fftSize * 2 {
            pending.removeFirst(pending.count - fftSize)
        }
    }

    private func process(frame: [Float], rate: Double, generation: UInt64) {
        var energy: Float = 0
        for s in frame { energy += s * s }
        let rms = sqrt(energy / Float(frame.count))
        guard rms > 0.0008 else { return }   // 静音门限：不把噪声算进调性

        guard let chromaAnalyzer else { return }
        var vector = chromaAnalyzer.chroma(frame: frame,
                                           sampleRate: rate,
                                           bandLow: queuedBandLowHz,
                                           bandHigh: queuedBandHighHz)

        // 先做抗混叠低通，再抽稀到 ~12 kHz；YIN 的清晰度决定音级加权强度。
        decimator.reset()
        let decimatedRate = decimator.decimate(frame, from: rate, factor: 4, into: &decimatedBuffer)
        if let estimate = yinEstimator.estimate(decimatedBuffer, sampleRate: decimatedRate) {
            let midi = 69.0 + 12.0 * log2(estimate.frequency / 440.0)
            let pc = ((Int(midi.rounded()) % 12) + 12) % 12
            let weight = 0.1 * estimate.clarity
            if weight > 0.001 {
                vector = vector.map { $0 * (1 - weight) }
                vector[pc] += weight
            }
        }
        let total = vector.reduce(0, +)
        if total > 0 { vector = vector.map { $0 / total } }

        let now = ProcessInfo.processInfo.systemUptime
        frames.append(Frame(vector: vector, time: now))
        let cutoff = now - max(2.0, smoothingWindow * 2)
        if let idx = frames.firstIndex(where: { $0.time > cutoff }), idx > 0 {
            frames.removeFirst(idx)
        }

        frameCounter += 1
        if frameCounter % 5 == 0 { evaluate(at: now, generation: generation) }   // ≈ 每 0.213s @48k
    }

    // MARK: 逐帧输出

    private func evaluate(at now: TimeInterval, generation: UInt64) {
        let recent = frames.filter { now - $0.time <= smoothingWindow }
        guard recent.count >= 3 else { return }

        var average = [Double](repeating: 0, count: 12)
        for f in recent { for i in 0..<12 { average[i] += f.vector[i] } }
        let n = Double(recent.count)
        average = average.map { $0 / n }

        guard let match = KeyProfileMatcher.bestKey(chroma: average) else { return }
        // 这里不做任何阈值判断：置信度 = 相关系数，交给稳定化模块过滤。
        let result = KeyResult(key: match.key,
                               confidence: match.confidence,
                               timestamp: Date(timeIntervalSinceNow: now - ProcessInfo.processInfo.systemUptime),
                               source: .ai,
                               detail: String(format: "r=%.2f Δ=%.2f", match.score, match.margin),
                               margin: match.margin,
                               monotonicTimestamp: now)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.delegate?.keyDetector(self, didProduce: result)
        }
    }

    private func setState(_ newState: DetectorState) {
        stateLock.lock()
        _state = newState
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.keyDetector(self, didChangeState: newState)
        }
    }

    private func currentGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _generation
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _generation == generation
    }

    @discardableResult
    private func invalidateGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        _generation &+= 1
        return _generation
    }
}

/// 有界 PCM 预留账本。KeyDetectionEngine 在把音频闭包投递到分析队列前先 reserve，
/// 处理结束（或 generation 已过期）再 release，避免 DSP 积压时无限占用内存。
final class SampleBudget {
    private let limit: Int
    private let lock = NSLock()
    private var reserved = 0
    private var dropped = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func reserve(_ count: Int) -> Bool {
        guard count > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard reserved + count <= limit else {
            dropped += 1
            return false
        }
        reserved += count
        return true
    }

    func release(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        reserved = max(0, reserved - count)
        lock.unlock()
    }

    var reservedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reserved
    }

    var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }
}

// MARK: - 演示 / 预览用检测器（不访问音频硬件）

/// UI 调试、SwiftUI Preview、无权限环境下的演示模式。
/// 走完整的「媒体信息 → 三级决策 → 稳定化」链路，只是数据是假的。
final class SimulatedKeyDetector: KeyDetectorProtocol {
    weak var delegate: (any KeyDetectorDelegate)?
    private(set) var state: DetectorState = .idle
    private(set) var mode: DetectionMode = .player
    private var timer: Timer?
    private let samples: [KeySignature] = [
        .init(root: .A, mode: .minor),
        .init(root: .D, mode: .minor),
        .init(root: .C, mode: .major)
    ]
    private var index = 0

    func startDetection() {
        stopDetection()
        state = .running
        delegate?.keyDetector(self, didChangeState: .running)
        // 先给一个曲目，让决策引擎走「无手动 / 无云端 → AI」路径
        delegate?.keyDetector(self, didUpdateIdentity:
            SongIdentity(rawTitle: "晴天 (Live)", rawArtist: "周杰伦"))
        // 每 8 帧换一次调：既能触发「窗口占比 > 60% 锁定」，
        // 又能在换调时演示迟滞（需要保持 3 秒才切换）。
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let key = self.samples[(self.index / 8) % self.samples.count]
            self.index += 1
            let result = KeyResult(key: key, confidence: 0.82,
                                   timestamp: Date(), source: .ai, detail: "演示", margin: 0.2)
            self.delegate?.keyDetector(self, didProduce: result)
        }
    }

    func stopDetection() {
        timer?.invalidate()
        timer = nil
        state = .idle
        delegate?.keyDetector(self, didChangeState: .idle)
    }

    func pauseDetection() {
        timer?.invalidate()
        timer = nil
        state = .paused
        delegate?.keyDetector(self, didChangeState: .paused)
    }

    func resumeDetection() { startDetection() }

    func setMode(_ mode: DetectionMode) { self.mode = mode }
}
