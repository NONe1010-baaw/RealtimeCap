import AVFoundation
import CoreAudio
import Foundation

/// 系统音频采集环形缓冲（A-P0-2）：
/// - IOProc 音频线程只把原始交错 float32 帧拷进预分配存储，不做分配/格式转换/回声门/写盘；
/// - 专用串行队列每 20ms 取出样本转成 AVAudioPCMBuffer → onBuffer，后续下混/重采样/回声门/送识别与录音都在处理队列完成。
/// 容量按 2 秒预分配（48 kHz × 2s × 2ch × 4B ≈ 0.75 MB），溢出丢最旧帧并计数。
public final class SystemAudioRingBuffer: @unchecked Sendable {
    public let channels: Int
    public let capacityFrames: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private var writeIndex = 0
    private var readIndex = 0
    private var count = 0
    public private(set) var droppedFrames = 0

    public init(sampleRate: Double, channels: Int, seconds: Double = 2.0) {
        self.channels = max(1, channels)
        self.capacityFrames = max(1024, Int(sampleRate * max(0.2, seconds)))
        storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * self.channels)
        storage.initialize(repeating: 0, count: capacityFrames * self.channels)
    }

    deinit { storage.deallocate() }

    /// IOProc 音频线程：只拷贝交错 float32 原始帧进预分配环形缓冲（无堆分配）。
    public func write(interleavedBytes src: UnsafeRawPointer, byteSize: Int, bytesPerFrame: Int, frames: Int) {
        guard frames > 0, bytesPerFrame > 0 else { return }
        let frameSize = channels * MemoryLayout<Float>.size
        let usableFrames = min(frames, byteSize / bytesPerFrame)
        guard usableFrames > 0 else { return }
        let input = src.assumingMemoryBound(to: Float.self)
        let srcStrideFloats = bytesPerFrame / MemoryLayout<Float>.size
        let srcCh = max(1, srcStrideFloats)
        lock.lock()
        var dropped = 0
        if usableFrames > capacityFrames {
            dropped += usableFrames - capacityFrames
        }
        let incoming = min(usableFrames, capacityFrames)
        if count + incoming > capacityFrames {
            let overflow = count + incoming - capacityFrames
            dropped += overflow
            readIndex = (readIndex + overflow) % capacityFrames
            count -= overflow
        }
        let startFrame = usableFrames - incoming
        var w = writeIndex
        if srcCh == channels {
            // 通道数一致时按帧连续拷贝；环尾分两段处理。
            let bytesPerRingFrame = frameSize
            let srcByte = src.advanced(by: startFrame * bytesPerFrame)
            let first = min(incoming, capacityFrames - w)
            memcpy(storage + w * channels, srcByte, first * bytesPerRingFrame)
            if first < incoming {
                memcpy(storage, srcByte.advanced(by: first * bytesPerFrame), (incoming - first) * bytesPerRingFrame)
            }
        } else {
            let includedCh = min(srcCh, channels)
            for i in 0..<incoming {
                let srcBase = (startFrame + i) * srcCh
                let dstBase = w * channels
                for c in 0..<includedCh {
                    storage[dstBase + c] = input[srcBase + c]
                }
                w += 1
                if w == capacityFrames { w = 0 }
            }
        }
        writeIndex = (writeIndex + incoming) % capacityFrames
        count += incoming
        droppedFrames += dropped
        lock.unlock()
    }

    public var availableFrames: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    /// 串行处理队列：取出最多 maxFrames 帧的交错 float32 样本。
    public func read(maxFrames: Int) -> [Float] {
        lock.lock()
        let n = min(count, max(1, maxFrames))
        guard n > 0 else { lock.unlock(); return [] }
        var out = [Float](repeating: 0, count: n * channels)
        let first = min(n, capacityFrames - readIndex)
        memcpy(&out, storage + readIndex * channels, first * channels * MemoryLayout<Float>.size)
        if first < n {
            memcpy(&out[first * channels], storage, (n - first) * channels * MemoryLayout<Float>.size)
        }
        readIndex = (readIndex + n) % capacityFrames
        count -= n
        lock.unlock()
        return out
    }
}

/// 通过 Core Audio Process Tap 捕获系统音频输出。
///
/// 使用 CATapDescription → AudioHardwareCreateProcessTap → 私有聚合设备 →
/// AudioDeviceIOProc 的链路。相比 ScreenCaptureKit,它只需要「系统音频录制」
/// 权限,不申请屏幕录制,也不需要重启进程。
public final class SystemAudioTap: @unchecked Sendable {

    public enum TapError: Error, CustomStringConvertible {
        case tapCreationFailed(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case formatQueryFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case startFailed(OSStatus)

        public var description: String {
            switch self {
            case .tapCreationFailed(let s): return "创建 tap 失败 (OSStatus \(s))"
            case .aggregateCreationFailed(let s): return "创建聚合设备失败 (OSStatus \(s))"
            case .formatQueryFailed(let s): return "查询音频格式失败 (OSStatus \(s))"
            case .ioProcCreationFailed(let s): return "创建 IO 回调失败 (OSStatus \(s))"
            case .startFailed(let s): return "启动采集失败 (OSStatus \(s))"
            }
        }
    }

    public struct Format: CustomStringConvertible {
        public let sampleRate: Double
        public let channels: UInt32
        public let bytesPerFrame: UInt32
        public var description: String {
            "\(Int(sampleRate))Hz \(channels)ch \(bytesPerFrame)B/frame"
        }
    }

    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioObjectID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private var pcmFormat: AVAudioFormat?
    private var bytesPerFrame: UInt32 = 0
    private let processQueue = DispatchQueue(label: "com.realtimecap.system.process")
    private let processQueueKey = DispatchSpecificKey<Void>()
    private var drainTimer: DispatchSourceTimer?
    private var ring: SystemAudioRingBuffer?
    public private(set) var droppedFrames = 0
    /// 不参与采集的进程。开启语音朗读时必须排除自己,否则会把自己的朗读重新识别一遍。
    private let excludedProcessIDs: [AudioObjectID]

    public private(set) var format: Format?
    /// 供延迟诊断:回调次数与累计帧数
    public private(set) var callbackCount = 0
    public private(set) var totalFrames: UInt64 = 0

    public init(
        excludedProcessIDs: [AudioObjectID] = [],
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) {
        self.excludedProcessIDs = excludedProcessIDs
        self.onBuffer = onBuffer
        processQueue.setSpecific(key: processQueueKey, value: ())
    }

    public func start() throws {
        let desc = CATapDescription()
        desc.name = "RealtimeCap Tap"
        desc.uuid = UUID()
        // exclusive = 采集「除 processes 之外」的所有进程。
        // 列表为空时等价于全系统输出。
        desc.isExclusive = true
        desc.processes = excludedProcessIDs
        desc.isMixdown = true
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var status = AudioHardwareCreateProcessTap(desc, &tapID)
        guard status == noErr else { throw TapError.tapCreationFailed(status) }

        let composition: [String: Any] = [
            "name": "RealtimeCap Aggregate",
            "uid": UUID().uuidString,
            "private": 1,
            "tapautostart": 1,
            "taps": [["uid": desc.uuid.uuidString, "drift": 1]]
        ]
        status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID)
        guard status == noErr else { throw TapError.aggregateCreationFailed(status) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, &asbd)
        guard status == noErr else { throw TapError.formatQueryFailed(status) }

        let fmt = Format(
            sampleRate: asbd.mSampleRate,
            channels: asbd.mChannelsPerFrame,
            bytesPerFrame: asbd.mBytesPerFrame)
        format = fmt
        bytesPerFrame = asbd.mBytesPerFrame

        guard let pcm = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: asbd.mSampleRate,
            channels: asbd.mChannelsPerFrame,
            interleaved: true)
        else { throw TapError.formatQueryFailed(status) }
        pcmFormat = pcm
        ring = SystemAudioRingBuffer(sampleRate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame), seconds: 2.0)

        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil) { [weak self] _, input, _, _, _ in
            // A-P0-2.1：音频线程只做原始字节拷贝进预分配环形缓冲，不分配 AVAudioPCMBuffer、不做转换/锁外逻辑。
            guard let self, self.pcmFormat != nil else { return }
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard abl.count >= 1, let src = abl[0].mData else { return }

            let byteSize = Int(abl[0].mDataByteSize)
            let bpf = Int(self.bytesPerFrame)
            guard bpf > 0, byteSize >= bpf else { return }
            let frames = byteSize / bpf
            guard frames > 0, let ring = self.ring else { return }
            ring.write(interleavedBytes: src, byteSize: byteSize, bytesPerFrame: bpf, frames: frames)
            self.callbackCount += 1
            self.totalFrames += UInt64(frames)
        }
        guard status == noErr, let proc else { throw TapError.ioProcCreationFailed(status) }
        ioProcID = proc

        status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else { throw TapError.startFailed(status) }
        startDrainTimer()
    }

    private func startDrainTimer() {
        let timer = DispatchSource.makeTimerSource(queue: processQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.drainAvailable() }
        processQueue.sync {
            self.drainTimer?.cancel()
            self.drainTimer = timer
            timer.resume()
        }
    }

    private func drainAvailable() {
        guard let ring, let format = pcmFormat else { return }
        let samples = ring.read(maxFrames: 8192)
        guard !samples.isEmpty else { return }
        let frames = samples.count / max(1, Int(format.channelCount))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let dst = buffer.mutableAudioBufferList.pointee.mBuffers.mData else { return }
        samples.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(dst, base, frames * max(1, Int(format.channelCount)) * MemoryLayout<Float>.size)
            }
        }
        onBuffer(buffer)
    }

    private func drainAll() {
        var guardCount = 0
        while let ring, ring.availableFrames > 0, guardCount < 1024 {
            drainAvailable()
            guardCount += 1
        }
    }

    public func stop() {
        if let proc = ioProcID, aggregateID != 0 {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
        // 同步停表并 drain 环形缓冲尾帧，保证会议 WAV 时长≈实际采集时长。
        let drain = {
            self.drainTimer?.cancel()
            self.drainTimer = nil
            self.drainAll()
        }
        if DispatchQueue.getSpecific(key: processQueueKey) != nil {
            drain()
        } else {
            processQueue.sync(execute: drain)
        }
        droppedFrames += ring?.droppedFrames ?? 0
        ring = nil
        pcmFormat = nil
        if aggregateID != 0 {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = 0
        }
        if tapID != 0 {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = 0
        }
    }

    deinit { stop() }
}
