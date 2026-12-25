import Foundation
import AVFoundation
import CoreMedia
import CoreAudioTypes
import ScreenCaptureKit

// MARK: - 模式 B 主路径：ScreenCaptureKit 系统音频捕获（macOS 13+）

/// 截取系统播放音频流做实时基调分析，不依赖任何特定播放器
/// （QQ 音乐 / 酷狗 / 网易云 / 全民 K 歌 / 浏览器 / DAW 都适用）。
///
/// 只订阅 `.audio` 输出，不处理视频帧；不产生任何音频输出。
/// 首次使用系统会弹出「屏幕录制」授权，用户需在系统设置里允许本 App。
@available(macOS 13.0, *)
final class ScreenCaptureKitCapture: NSObject, AudioCapturing, SCStreamOutput, SCStreamDelegate {

    var onSamples: (([Float], Double) -> Void)?
    var onError: ((String) -> Void)?
    var onStarted: (() -> Void)?

    private let lock = NSLock()
    private let handlerQueue = DispatchQueue(label: "vta.screencapture.audio", qos: .userInitiated)
    private var stream: SCStream?
    private var startTask: Task<Void, Never>?
    private var running = false
    private var generation: UInt64 = 0
    private var didReportFormatError = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        generation &+= 1
        let token = generation
        running = true
        didReportFormatError = false
        let task = Task { [weak self] in
            guard let self else { return }
            await self.startStream(generation: token)
        }
        startTask = task
        lock.unlock()
    }

    private func startStream(generation token: UInt64) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                             onScreenWindowsOnly: true)
            guard isActive(token) else { return }
            guard let display = content.displays.first else {
                throw CaptureError.noDisplay
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            // 音频捕获仍需要一个极小的视频尺寸，避免驱动分配整屏帧缓冲
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 2)
            config.showsCursor = false

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: handlerQueue)

            guard install(newStream, generation: token) else {
                try? await newStream.stopCapture()
                return
            }

            try await newStream.startCapture()
            guard isActive(token, stream: newStream) else {
                try? await newStream.stopCapture()
                return
            }

            completeStart(token)
            onStarted?()
        } catch {
            failStart(token, error: error)
        }
    }

    func stop() {
        lock.lock()
        generation &+= 1
        running = false
        let current = stream
        stream = nil
        let task = startTask
        startTask = nil
        lock.unlock()

        task?.cancel()
        current?.stopCapture { _ in }
    }

    deinit {
        stop()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio, isActive(stream: stream) else { return }
        switch extractMono(sampleBuffer) {
        case let .success((samples, rate)):
            onSamples?(samples, rate)
        case .failure:
            reportUnsupportedFormatOnce()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        guard self.stream === stream, running else {
            lock.unlock()
            return
        }
        running = false
        self.stream = nil
        startTask = nil
        generation &+= 1
        lock.unlock()
        onError?("系统音频流中断：\(error.localizedDescription)")
    }

    // MARK: 生命周期辅助

    private func isActive(_ token: UInt64, stream requestedStream: SCStream? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == token, running else { return false }
        if let requestedStream, self.stream !== requestedStream { return false }
        return true
    }

    private func isActive(stream requestedStream: SCStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && self.stream === requestedStream
    }

    private func install(_ newStream: SCStream, generation token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == token, running else { return false }
        // 先暴露 stream，stop() 才能在 await startCapture() 期间取消它。
        stream = newStream
        return true
    }

    private func completeStart(_ token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if generation == token, running { startTask = nil }
    }

    private func failStart(_ token: UInt64, error: Error) {
        lock.lock()
        guard generation == token, running else {
            lock.unlock()
            return
        }
        running = false
        stream = nil
        startTask = nil
        generation &+= 1
        lock.unlock()

        let message = "ScreenCaptureKit 启动失败：\(error.localizedDescription)。"
            + "请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许本 App；"
            + "或切换到 BlackHole 虚拟声卡捕获。"
        onError?(message)
    }

    private func reportUnsupportedFormatOnce() {
        lock.lock()
        guard !didReportFormatError else {
            lock.unlock()
            return
        }
        didReportFormatError = true
        lock.unlock()
        onError?("ScreenCaptureKit 返回了不支持的 PCM 格式，已停止音频分析。请改用 BlackHole 虚拟声卡输入。")
    }

    // MARK: CMSampleBuffer → 单声道 Float

    private enum CaptureConversionError: Error {
        case invalidSample
        case unsupportedFormat
    }

    private func extractMono(_ sampleBuffer: CMSampleBuffer)
        -> Result<([Float], Double), CaptureConversionError> {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return .failure(.invalidSample)
        }
        let asbd = asbdPtr.pointee
        let sampleRate = asbd.mSampleRate
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        guard channels <= 32 else { return .failure(.invalidSample) }
        let bytesPerSample = max(1, Int(asbd.mBitsPerChannel / 8))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bufferCount = isNonInterleaved ? channels : 1

        // AudioBufferList 变长：1 个 AudioBuffer 内联，其余紧随其后
        let listSize = MemoryLayout<AudioBufferList>.size
            + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize,
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }

        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        var retained: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: abl,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retained
        )
        guard status == noErr else { return .failure(.invalidSample) }
        defer { withExtendedLifetime(retained) { } }

        let bufferOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)
            ?? MemoryLayout<UInt32>.size
        let buffers = UnsafeRawPointer(abl)
            .advanced(by: bufferOffset)
            .assumingMemoryBound(to: AudioBuffer.self)
        let count = Int(abl.pointee.mNumberBuffers)
        guard count > 0 else { return .failure(.invalidSample) }

        var pcmBuffers: [ScreenCaptureKitPCMConverter.Buffer] = []
        pcmBuffers.reserveCapacity(min(count, bufferCount))
        for index in 0..<min(count, bufferCount) {
            guard let data = buffers[index].mData else { return .failure(.invalidSample) }
            pcmBuffers.append(.init(data: data, byteCount: Int(buffers[index].mDataByteSize)))
        }

        let first = pcmBuffers[0]
        let frames = first.byteCount / (bytesPerSample * (isNonInterleaved ? 1 : channels))
        guard frames > 0 else { return .failure(.invalidSample) }

        return ScreenCaptureKitPCMConverter.convert(frames: frames,
                                                   channels: channels,
                                                   bytesPerSample: bytesPerSample,
                                                   isFloat: isFloat,
                                                   isNonInterleaved: isNonInterleaved,
                                                   buffers: pcmBuffers)
            .map { ($0, sampleRate) }
            .mapError { _ in .unsupportedFormat }
    }

    enum CaptureError: LocalizedError {
        case noDisplay
        var errorDescription: String? { "未找到可用的显示器" }
    }
}

// MARK: - 可单测的 PCM 转换

@available(macOS 13.0, *)
enum ScreenCaptureKitPCMConverter {
    struct Buffer {
        let data: UnsafeRawPointer
        let byteCount: Int
    }

    enum Failure: Error {
        case invalidBuffer
        case unsupportedFormat
    }

    static func convert(frames: Int,
                        channels: Int,
                        bytesPerSample: Int,
                        isFloat: Bool,
                        isNonInterleaved: Bool,
                        buffers: [Buffer]) -> Result<[Float], Failure> {
        guard frames > 0, channels > 0, bytesPerSample > 0 else {
            return .failure(.invalidBuffer)
        }
        guard isFloat ? bytesPerSample == 4 : (bytesPerSample == 2 || bytesPerSample == 4) else {
            return .failure(.unsupportedFormat)
        }

        if isNonInterleaved {
            guard buffers.count >= channels else { return .failure(.invalidBuffer) }
            for buffer in buffers.prefix(channels) {
                guard buffer.byteCount >= frames * bytesPerSample else {
                    return .failure(.invalidBuffer)
                }
            }
        } else {
            guard let first = buffers.first,
                  first.byteCount >= frames * channels * bytesPerSample else {
                return .failure(.invalidBuffer)
            }
        }

        var mono = [Float](repeating: 0, count: frames)
        let scale = 1.0 / Float(channels)
        for frame in 0..<frames {
            var sum: Float = 0
            if isNonInterleaved {
                for channel in 0..<channels {
                    sum += read(buffers[channel].data,
                                frame: frame,
                                bytesPerSample: bytesPerSample,
                                isFloat: isFloat)
                }
            } else {
                for channel in 0..<channels {
                    sum += read(buffers[0].data,
                                frame: frame * channels + channel,
                                bytesPerSample: bytesPerSample,
                                isFloat: isFloat)
                }
            }
            mono[frame] = sum * scale
        }
        return .success(mono)
    }

    private static func read(_ data: UnsafeRawPointer,
                             frame: Int,
                             bytesPerSample: Int,
                             isFloat: Bool) -> Float {
        let offset = frame * bytesPerSample
        if isFloat {
            return data.load(fromByteOffset: offset, as: Float.self)
        }
        if bytesPerSample == 2 {
            return Float(data.load(fromByteOffset: offset, as: Int16.self)) / 32768.0
        }
        return Float(data.load(fromByteOffset: offset, as: Int32.self)) / 2_147_483_648.0
    }
}
