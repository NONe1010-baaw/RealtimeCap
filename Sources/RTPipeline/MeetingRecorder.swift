import AVFoundation
import Foundation
import RTCore
import RTModel

/// 会议模式录音：一份 16 kHz / 单声道 / 16-bit PCM 小端 WAV。
/// 独立串行队列写盘；每满 1 秒回填 WAV 头（崩溃最多丢最后 1 秒索引）；暂停只停写不关文件。
public final class MeetingRecorder: @unchecked Sendable {

    public enum RecorderError: Error, CustomStringConvertible {
        case folderCreateFailed(String)

        public var description: String {
            switch self {
            case .folderCreateFailed(let s): return "会议模式需要访问「文稿」文件夹（\(s)）"
            }
        }
    }

    public static let sampleRate: UInt32 = 16_000
    public static let channels: UInt16 = 1
    public static let bitsPerSample: UInt16 = 16
    public static let headerBytes: Int = 44

    public let folderURL: URL
    public let wavURL: URL
    public var onWriteError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.realtimecap.meeting.recorder")
    private let lock = NSLock()
    private var handle: FileHandle?
    private var dataBytes: UInt32 = 0
    private var totalFrames: UInt64 = 0
    private var suspended = false
    private var finished = false
    private var lastHeaderFrames: UInt64 = 0
    private var writeFailed = false

    public init(root: URL? = nil, date: Date = Date(), create: Bool = true) throws {
        let rootURL = root ?? Self.defaultRoot()
        let fm = FileManager.default
        let baseName = Self.folderName(for: date)
        var candidate = rootURL.appendingPathComponent(baseName, isDirectory: true)
        do {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootURL.path)
            var suffix = 2
            while fm.fileExists(atPath: candidate.path) {
                candidate = rootURL.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
                suffix += 1
            }
            try fm.createDirectory(at: candidate, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: candidate.path)
            folderURL = candidate
            wavURL = candidate.appendingPathComponent("录音.wav")
            if create {
                try Self.writeHeader(to: wavURL, dataBytes: 0)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: wavURL.path)
                handle = try FileHandle(forWritingTo: wavURL)
                try handle?.seekToEnd()
            }
            Log.write("meeting: 新建会议目录 \(candidate.path)")
        } catch {
            throw RecorderError.folderCreateFailed("\(error)")
        }
    }

    public static func defaultRoot() -> URL {
        if let env = ProcessInfo.processInfo.environment["RTCAP_MEETING_ROOT"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        return docs.appendingPathComponent("实时翻译", isDirectory: true)
            .appendingPathComponent("会议", isDirectory: true)
    }

    public static func folderName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: date)
    }

    private static func writeHeader(to url: URL, dataBytes: UInt32) throws {
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(littleEndian: UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1))            // PCM
        data.append(littleEndian: channels)
        data.append(littleEndian: sampleRate)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        data.append(littleEndian: byteRate)
        let blockAlign = channels * (bitsPerSample / 8)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        data.append(littleEndian: dataBytes)
        try data.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        let samples = PCM16kConverter.samples(of: buffer)
        append(samples: samples)
    }

    public func append(samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in self?.writeLocked(samples) }
    }

    /// 同步写（验收/测试需要立刻读文件时用）。
    public func appendSync(samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.sync { self.writeLocked(samples) }
    }

    private func writeLocked(_ samples: [Float]) {
        lock.lock()
        let skip = suspended || finished || handle == nil
        lock.unlock()
        guard !skip, let handle else { return }
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            let v = max(-1, min(1, s))
            var i = Int16((v * 32767.0).rounded())
            withUnsafeBytes(of: &i) { data.append(contentsOf: $0) }
        }
        do {
            try handle.write(contentsOf: data)
            lock.lock()
            dataBytes &+= UInt32(data.count)
            totalFrames &+= UInt64(samples.count)
            let shouldFlush = totalFrames - lastHeaderFrames >= UInt64(Self.sampleRate)
            let bytesNow = dataBytes
            if shouldFlush { lastHeaderFrames = totalFrames }
            lock.unlock()
            if shouldFlush {
                try updateHeaderLocked(handle: handle, dataBytes: bytesNow)
            }
        } catch {
            lock.lock(); writeFailed = true; lock.unlock()
            Log.write("meeting: 录音写入失败 \(error)")
            onWriteError?("会议录音写入失败：\(error.localizedDescription)")
        }
    }

    private func updateHeaderLocked(handle: FileHandle, dataBytes: UInt32) throws {
        try handle.seek(toOffset: 0)
        var header = Data()
        header.append(contentsOf: Array("RIFF".utf8))
        header.append(littleEndian: UInt32(36 + dataBytes))
        header.append(contentsOf: Array("WAVE".utf8))
        header.append(contentsOf: Array("fmt ".utf8))
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1))
        header.append(littleEndian: Self.channels)
        header.append(littleEndian: Self.sampleRate)
        let byteRate = Self.sampleRate * UInt32(Self.channels) * UInt32(Self.bitsPerSample / 8)
        header.append(littleEndian: byteRate)
        let blockAlign = Self.channels * (Self.bitsPerSample / 8)
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: Self.bitsPerSample)
        header.append(contentsOf: Array("data".utf8))
        header.append(littleEndian: dataBytes)
        try handle.write(contentsOf: header)
        try handle.seekToEnd()
    }

    public func suspend() {
        queue.sync {
            lock.lock(); suspended = true; lock.unlock()
        }
        Log.write("meeting: 录音暂停写入")
    }

    public func resume() {
        queue.sync {
            lock.lock(); suspended = false; lock.unlock()
        }
        Log.write("meeting: 录音继续写入")
    }

    public func finish() {
        queue.sync {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            let h = handle
            let bytes = dataBytes
            handle = nil
            lock.unlock()
            if let h {
                do {
                    try updateHeaderLocked(handle: h, dataBytes: bytes)
                    try h.close()
                } catch {
                    Log.write("meeting: 收尾 WAV 失败 \(error)")
                }
            }
            Log.write("meeting: 录音收尾 frames=\(self.totalFrames) bytes=\(bytes)")
        }
    }

    public var framesWritten: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return totalFrames
    }

    public var dataBytesWritten: UInt32 {
        lock.lock(); defer { lock.unlock() }
        return dataBytes
    }

    public var hasWriteFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return writeFailed
    }

    deinit { finish() }
}

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func append(littleEndian value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}