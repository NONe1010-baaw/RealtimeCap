import AVFoundation
import CoreAudio
import Foundation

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

        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil) { [weak self] _, input, _, _, _ in
            guard let self, let format = self.pcmFormat else { return }
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard abl.count >= 1, let src = abl[0].mData else { return }

            let byteSize = Int(abl[0].mDataByteSize)
            guard self.bytesPerFrame > 0 else { return }
            let frames = AVAudioFrameCount(byteSize / Int(self.bytesPerFrame))
            guard frames > 0 else { return }

            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames
            guard let dst = buffer.mutableAudioBufferList.pointee.mBuffers.mData else { return }
            memcpy(dst, src, byteSize)

            self.callbackCount += 1
            self.totalFrames += UInt64(frames)
            self.onBuffer(buffer)
        }
        guard status == noErr, let proc else { throw TapError.ioProcCreationFailed(status) }
        ioProcID = proc

        status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else { throw TapError.startFailed(status) }
    }

    public func stop() {
        if let proc = ioProcID, aggregateID != 0 {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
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
