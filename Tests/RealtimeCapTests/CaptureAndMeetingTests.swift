import XCTest
import AVFoundation
import RTCore
import RTModel
import RTPipeline

final class CaptureAndMeetingTests: XCTestCase {

    // MARK: Helpers

    private func buffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        PCM16kConverter.buffer(samples: samples)!
    }

    private func sine(_ frames: Int, freq: Double = 440, amplitude: Float = 0.5) -> [Float] {
        (0..<frames).map { i in
            amplitude * Float(sin(2.0 * Double.pi * freq * Double(i) / 16_000.0))
        }
    }

    private struct LCG {
        var state: UInt32
        mutating func next() -> Float {
            state = state &* 1664525 &+ 1013904223
            let v = Float((state >> 8) & 0x00FF_FFFF) / Float(0x00FF_FFFF)
            return v * 2 - 1
        }
    }

    private func tempDir(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Settings

    @MainActor
    func testCaptureSettingsDefaultsCompatAndLock() {
        let suite = "rtcap.tests.settings.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        defer { d.removePersistentDomain(forName: suite) }

        let s = SettingsStore(defaults: d)
        XCTAssertTrue(s.captureSystemOn)
        XCTAssertFalse(s.captureMicOn)
        XCTAssertFalse(s.meetingModeOn)
        XCTAssertEqual(s.dualCaptureMode, .mix)
        XCTAssertTrue(s.echoGuardOn)

        s.captureSystemOn = false
        s.captureMicOn = true
        s.meetingModeOn = true
        s.dualCaptureMode = .separate
        s.echoGuardOn = false
        let s2 = SettingsStore(defaults: d)
        XCTAssertFalse(s2.captureSystemOn)
        XCTAssertTrue(s2.captureMicOn)
        XCTAssertTrue(s2.meetingModeOn)
        XCTAssertEqual(s2.dualCaptureMode, .separate)
        XCTAssertFalse(s2.echoGuardOn)

        s2.captureLocked = true
        s2.captureSystemOn = true
        s2.captureMicOn = false
        s2.meetingModeOn = false
        s2.dualCaptureMode = .mix
        XCTAssertFalse(s2.captureSystemOn)
        XCTAssertTrue(s2.captureMicOn)
        XCTAssertTrue(s2.meetingModeOn)
        XCTAssertEqual(s2.dualCaptureMode, .separate)

        s2.captureLocked = false
        s2.captureMicOn = false
        XCTAssertFalse(s2.captureMicOn)
    }

    // MARK: Mixer

    func testMixerSingleBothClipDriftAndOffline() {
        // 只有 A
        var blocks: [[Float]] = []
        let mA = CaptureMixer(autoStart: false) { blocks.append(PCM16kConverter.samples(of: $0)) }
        mA.ingest(samples: sine(8_000, amplitude: 0.5), source: .system)
        for _ in 0..<25 { mA.tick() }
        XCTAssertEqual(blocks.reduce(0) { $0 + $1.count }, 8_000)
        let peakA = blocks.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peakA, 0.3)
        XCTAssertLessThanOrEqual(peakA, 0.85)
        mA.stop()

        // 两路 0.8 软限幅
        blocks = []
        let mBoth = CaptureMixer(autoStart: false) { blocks.append(PCM16kConverter.samples(of: $0)) }
        mBoth.ingest(samples: sine(8_000, amplitude: 0.8), source: .system)
        mBoth.ingest(samples: sine(8_000, freq: 660, amplitude: 0.8), source: .mic)
        for _ in 0..<25 { mBoth.tick() }
        let peak = blocks.flatMap { $0 }.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 1.0)
        XCTAssertGreaterThan(peak, 0.5)
        XCTAssertEqual(blocks.reduce(0) { $0 + $1.count }, 8_000)
        mBoth.stop()

        // B 滞后 300ms → 按短者对齐
        blocks = []
        let mDrift = CaptureMixer(autoStart: false) { blocks.append(PCM16kConverter.samples(of: $0)) }
        mDrift.ingest(samples: sine(16_000, amplitude: 0.5), source: .system)
        mDrift.ingest(samples: sine(11_200, amplitude: 0.5), source: .mic)
        for _ in 0..<50 { mDrift.tick() }
        XCTAssertEqual(blocks.reduce(0) { $0 + $1.count }, 11_200)
        XCTAssertGreaterThan(mDrift.driftDrops, 0)
        mDrift.stop()
    }

    // MARK: 麦克风多通道下混（2026-12-28）

    func testMicrophonePrimaryMonoBufferKeepsPrimaryChannelGain() {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                channels: 2, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4)!
        buf.frameLength = 4
        let ch = buf.floatChannelData!
        for i in 0..<4 {
            ch[0][i] = Float(i + 1) * 0.1      // 主通道
            ch[1][i] = 0.9                     // 参考/其它通道（不应混入拉低主通道电平）
        }
        let mono = MicrophoneCapture.primaryMonoBuffer(buf)
        XCTAssertNotNil(mono)
        XCTAssertEqual(mono?.format.channelCount, 1)
        XCTAssertEqual(mono?.format.sampleRate, 48_000)
        let samples = [Float](UnsafeBufferPointer(start: mono!.floatChannelData![0], count: 4))
        for i in 0..<4 {
            XCTAssertEqual(samples[i], Float(i + 1) * 0.1, accuracy: 1e-6)
        }
        // 单声道输入不重复处理
        let single = PCM16kConverter.buffer(samples: [0.1, 0.2, 0.3])!
        XCTAssertNil(MicrophoneCapture.primaryMonoBuffer(single))
    }

    // MARK: EchoGuard

    func testEchoGuardE1SuppressE2E3PassE4TTSRecover() {
        let block = 320

        // E1: mic=0.5×ref 延迟 40ms → 压低 ≥20dB
        var rng = LCG(state: 12345)
        let g = EchoGuard()
        var refs: [[Float]] = []
        var inE: Float = 0, outE: Float = 0
        var suppressed = 0
        for t in 0..<120 {
            let r = (0..<block).map { _ in rng.next() }
            refs.append(r)
            g.pushReferenceBlock(r)
            let mic: [Float] = t >= 2 ? refs[t - 2].map { $0 * 0.5 } : [Float](repeating: 0, count: block)
            let out = g.process(mic: mic, isTTSActive: false)
            if t >= 20 {
                inE += EchoGuard.energy(mic)
                outE += EchoGuard.energy(out.samples)
                if out.suppressed { suppressed += 1 }
            }
        }
        XCTAssertGreaterThanOrEqual(suppressed, 90)
        let gain = 10 * log10(max(1e-9, inE) / max(1e-9, outE))
        XCTAssertGreaterThanOrEqual(gain, 20)

        // E2/E3: 不相关（等幅或 0.4 幅）→ 不压低、不误抑制
        var rngA = LCG(state: 424242)
        var rngB = LCG(state: 13579)
        let g2 = EchoGuard()
        var in2: Float = 0, out2: Float = 0
        var sup2 = 0
        for t in 0..<80 {
            let r = (0..<block).map { _ in rngA.next() * 0.5 }
            g2.pushReferenceBlock(r)
            let mic = (0..<block).map { _ in rngB.next() * 0.5 }
            let out = g2.process(mic: mic, isTTSActive: false)
            if t >= 10 {
                in2 += EchoGuard.energy(mic)
                out2 += EchoGuard.energy(out.samples)
                if out.suppressed { sup2 += 1 }
            }
        }
        XCTAssertEqual(sup2, 0)
        XCTAssertLessThanOrEqual(10 * log10(max(1e-9, in2) / max(1e-9, out2)), 1.0)

        // E4: TTS 压低后 300ms 恢复
        var rngC = LCG(state: 777)
        let g3 = EchoGuard()
        var ttsSuppressed = 0
        for _ in 0..<10 {
            g3.pushReferenceBlock([Float](repeating: 0, count: block))
            let mic = (0..<block).map { _ in rngC.next() * 0.4 }
            if g3.process(mic: mic, isTTSActive: true).suppressed { ttsSuppressed += 1 }
        }
        XCTAssertEqual(ttsSuppressed, 10)
        var recoveredAt = -1
        for t in 0..<25 {
            g3.pushReferenceBlock([Float](repeating: 0, count: block))
            let mic = (0..<block).map { _ in rngC.next() * 0.4 }
            let out = g3.process(mic: mic, isTTSActive: false)
            if !out.suppressed {
                recoveredAt = t
                break
            }
        }
        XCTAssertGreaterThanOrEqual(recoveredAt, 10)
        XCTAssertLessThanOrEqual(recoveredAt, 20)
    }

    // MARK: Meeting

    func testMeetingRecorderFormatCollisionPauseAndBackfill() throws {
        let root = tempDir("meeting")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_767_000_000)
        let rec = try MeetingRecorder(root: root, date: date, create: true)
        rec.appendSync(samples: sine(24_000, amplitude: 0.25))
        rec.finish()

        let data = try Data(contentsOf: rec.wavURL)
        XCTAssertEqual(String(data: data.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: data.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        let channels = data.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self) }
        let rate = data.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self) }
        let bits = data.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self) }
        let size = Int(data.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) })
        XCTAssertEqual(channels, 1)
        XCTAssertEqual(rate, 16_000)
        XCTAssertEqual(bits, 16)
        XCTAssertEqual(size, 48_000)
        XCTAssertEqual(data.count, 44 + 48_000)
        XCTAssertEqual(rec.framesWritten, 24_000)
        XCTAssertTrue(rec.folderURL.lastPathComponent.hasPrefix("2025-"))

        let rec2 = try MeetingRecorder(root: root, date: date, create: true)
        XCTAssertTrue(rec2.folderURL.lastPathComponent.hasSuffix("-2"))
        rec2.finish()

        // 暂停不写、继续追加、帧数=两段
        let root2 = tempDir("meeting-pause")
        defer { try? FileManager.default.removeItem(at: root2) }
        let rec3 = try MeetingRecorder(root: root2, date: date, create: true)
        rec3.appendSync(samples: sine(8_000, amplitude: 0.2))
        rec3.suspend()
        rec3.appendSync(samples: sine(8_000, amplitude: 0.2))
        rec3.resume()
        rec3.appendSync(samples: sine(8_000, amplitude: 0.2))
        rec3.finish()
        XCTAssertEqual(rec3.framesWritten, 16_000)
        let retryData = try Data(contentsOf: rec3.wavURL)
        let size3 = Int(retryData.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) })
        XCTAssertEqual(size3, 32_000)

        // 1.6s 不 stop：头回填 ≥ 1.0s
        let root3 = tempDir("meeting-head")
        defer { try? FileManager.default.removeItem(at: root3) }
        let rec4 = try MeetingRecorder(root: root3, date: date.addingTimeInterval(10), create: true)
        rec4.appendSync(samples: Array(repeating: 0.1, count: 25_600))
        let mid = try Data(contentsOf: rec4.wavURL)
        let midSize = Int(mid.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) })
        XCTAssertGreaterThanOrEqual(midSize, 32_000)
        rec4.finish()
        let end = try Data(contentsOf: rec4.wavURL)
        let endSize = Int(end.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) })
        XCTAssertEqual(endSize, 51_200)
        XCTAssertEqual(end.count, 44 + 51_200)
    }

    func testMeetingRecordWriterMergedSeparatePauseStopAndFailure() throws {
        let root = tempDir("writer")
        defer { try? FileManager.default.removeItem(at: root) }
        let t0 = Date(timeIntervalSince1970: 1_767_000_000)

        // 合并 3 列 + 原位改 + 暂停标记 + footer
        let folder = root.appendingPathComponent("m1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let w = MeetingRecordWriter(folderURL: folder)
        w.markStart(at: t0, collection: "电脑内部", recognition: "合并成一路")
        w.appendCue(logRow: 1, at: t0.addingTimeInterval(2.4), source: "第一句", target: "First", origin: nil)
        w.appendCue(logRow: 2, at: t0.addingTimeInterval(5.1), source: "第二句", target: "Second", origin: nil)
        XCTAssertTrue(w.updateTarget(logRow: 1, target: "First revised"))
        w.markPause(at: t0.addingTimeInterval(10))
        w.markModify("关闭 外部", at: t0.addingTimeInterval(12))
        w.markResume(at: t0.addingTimeInterval(20), collection: "电脑内部", recognition: "合并成一路", meetingOn: true)
        let count = w.markStop(at: t0.addingTimeInterval(90), durationSeconds: 90)
        let lines = w.textSnapshot().split(separator: "\n").map(String.init)
        let cueLines = lines.filter { !$0.hasPrefix("#") }
        XCTAssertEqual(cueLines.count, 2)
        XCTAssertTrue(cueLines.allSatisfy { $0.split(separator: "\t", omittingEmptySubsequences: false).count == 3 })
        XCTAssertTrue(cueLines.first?.contains("First revised") ?? false)
        XCTAssertTrue(lines.first?.contains("开始｜采集：电脑内部｜识别：合并成一路｜会议模式：开") ?? false)
        XCTAssertTrue(lines.contains { $0.contains("修改：关闭 外部") })
        XCTAssertTrue(lines.last?.contains("停止｜时长") ?? false)
        XCTAssertEqual(count, 2)
        // 停止后忽略
        w.appendCue(logRow: 3, at: t0.addingTimeInterval(91), source: "迟到", target: "Late", origin: nil)
        XCTAssertFalse(w.textSnapshot().contains("迟到"))
        XCTAssertEqual(w.cueCount, 2)

        // 迟到打开会议
        let folder2 = root.appendingPathComponent("m2", isDirectory: true)
        try FileManager.default.createDirectory(at: folder2, withIntermediateDirectories: true)
        let w2 = MeetingRecordWriter(folderURL: folder2)
        w2.markLateMeetingStart(at: t0)
        XCTAssertTrue(w2.textSnapshot().contains("会议模式在暂停期间打开（此前未录音）"))

        // 分开 4 列
        let folder3 = root.appendingPathComponent("m3", isDirectory: true)
        try FileManager.default.createDirectory(at: folder3, withIntermediateDirectories: true)
        let w3 = MeetingRecordWriter(folderURL: folder3, separateColumn: true)
        w3.markStart(at: t0, collection: "电脑内部 + 外部", recognition: "分开识别并标来源")
        w3.appendCue(logRow: 1, at: t0.addingTimeInterval(1), source: "Computer line", target: "电脑译文", origin: .system)
        w3.appendCue(logRow: 2, at: t0.addingTimeInterval(2), source: "现场一句", target: "Mic translation", origin: .mic)
        let cols = w3.textSnapshot().split(separator: "\n").map(String.init)
            .filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        XCTAssertEqual(cols.count, 2)
        XCTAssertTrue(cols.allSatisfy { $0.count == 4 })
        XCTAssertEqual(cols[0][1], "电脑")
        XCTAssertEqual(cols[1][1], "现场")

        // 写失败钩子
        let folder4 = root.appendingPathComponent("m4", isDirectory: true)
        try FileManager.default.createDirectory(at: folder4, withIntermediateDirectories: true)
        let w4 = MeetingRecordWriter(folderURL: folder4)
        var err: String?
        w4.onWriteError = { err = $0 }
        try FileManager.default.removeItem(at: folder4)
        w4.markPause(at: t0)
        XCTAssertNotNil(err)
    }

    // MARK: A：环形缓冲 / 混音收尾 / 仅外部朗读不被误抑制（2026-12-28）

    func testMicrophoneRingBufferPrimaryReadAndOverflow() {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                channels: 2, interleaved: false)!
        let ring = MicrophoneRingBuffer(sampleRate: 48_000, channels: 2, seconds: 0.2)
        XCTAssertEqual(ring.capacityFrames, 9_600)
        XCTAssertEqual(ring.availableFrames, 0)

        let b1 = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 100)!
        b1.frameLength = 100
        for i in 0..<100 {
            b1.floatChannelData![0][i] = Float(i) * 0.01
            b1.floatChannelData![1][i] = 0.99
        }
        ring.write(b1)
        XCTAssertEqual(ring.availableFrames, 100)
        let read = ring.readMonoPrimary(maxFrames: 100)
        XCTAssertEqual(read.count, 100)
        XCTAssertEqual(read[10], 0.1, accuracy: 1e-5)
        // 只取主通道，不混入第二通道
        XCTAssertLessThan(read.max() ?? 0, 1.0)
        XCTAssertEqual(ring.availableFrames, 0)

        // 溢出只丢最旧帧，不爆容量；droppedFrames 记录丢弃
        let big = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 12_000)!
        big.frameLength = 12_000
        for i in 0..<12_000 { big.floatChannelData![0][i] = Float(i + 1) }
        ring.write(big)
        XCTAssertGreaterThan(ring.droppedFrames, 0)
        XCTAssertEqual(ring.availableFrames, ring.capacityFrames)
        let tail = ring.readMonoPrimary(maxFrames: ring.capacityFrames)
        XCTAssertEqual(tail.last, 12_000)
    }

    func testSystemAudioRingBufferInterleavedAndOverflow() {
        let ring = SystemAudioRingBuffer(sampleRate: 48000, channels: 2, seconds: 0.2)
        XCTAssertEqual(ring.capacityFrames, 9600)
        let frames = 12000
        var input = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            input[f * 2] = Float(f)
            input[f * 2 + 1] = Float(f) + 0.5
        }
        input.withUnsafeBytes { raw in
            ring.write(interleavedBytes: raw.baseAddress!, byteSize: raw.count,
                       bytesPerFrame: 8, frames: frames)
        }
        XCTAssertEqual(ring.availableFrames, 9600)
        XCTAssertEqual(ring.droppedFrames, 2400)
        let out = ring.read(maxFrames: 10000)
        XCTAssertEqual(out.count, 9600 * 2)
        // 溢出只保留最新 9600 帧：第一帧是原帧 2400，最后一帧是 11999。
        XCTAssertEqual(out[0], 2400)
        XCTAssertEqual(out[1], 2400.5)
        XCTAssertEqual(out[out.count - 2], 11999)
        XCTAssertEqual(out[out.count - 1], 11999.5)
        XCTAssertEqual(ring.availableFrames, 0)
        XCTAssertTrue(ring.read(maxFrames: 10).isEmpty)
    }

    func testCaptureMixerFlushDrainsTail() {
        var blocks: [[Float]] = []
        let m = CaptureMixer(autoStart: false) { blocks.append(PCM16kConverter.samples(of: $0)) }
        m.ingest(samples: sine(100, amplitude: 0.4), source: .system)
        XCTAssertTrue(blocks.isEmpty)
        m.flush()
        XCTAssertEqual(blocks.reduce(0) { $0 + $1.count }, 100)
        m.stop()
    }

    func testEchoGuardOnlyExternalNoReferenceNotSuppressedDuringTTS() {
        let g = EchoGuard()
        let mic = sine(320, amplitude: 0.5)
        let out = g.process(mic: mic, isTTSActive: true)
        XCTAssertFalse(out.suppressed)
        XCTAssertEqual(out.samples.count, mic.count)
        let inE = EchoGuard.energy(mic)
        let outE = EchoGuard.energy(out.samples)
        XCTAssertEqual(outE, inE, accuracy: 1e-5)
        XCTAssertFalse(g.isSuppressed)
    }
}