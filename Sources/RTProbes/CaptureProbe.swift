import AppKit
import AVFoundation
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI

/// 采集来源 / 会议模式 / 暂停 / 抗干扰 / 分开识别 的自动化探针。
///
/// 这些探针只做确定性自检（不依赖真实 TCC 弹窗与外放环境）：
/// - 设置默认值、旧配置兼容、落盘回读、监听锁；
/// - 混音器合成缓冲（单路、两路、限幅、断流、漂移）；
/// - 会议录音 WAV 头/帧数/回填、会议记录格式（合并 3 列 / 分开 4 列）、暂停标记顺序；
/// - 回声门 E1–E4；
/// - 分开识别双车道：注入事件 → 两条车道各自出句、来源标签、L3 ±3s 现场去重。
///
/// 真实麦克风/系统音频/朗读外放属于人工手测项（见方案 §11.5）。
@MainActor
public extension ProbeHost {

    // MARK: - 入口（RTCAP_* 探针键）

    func runCaptureProbe() {
        Task { @MainActor in
            var p = ProbeRecorder(host: self, prefix: "captureprobe")
            await self.captureProbeSettings(&p)
            self.captureProbeMixer(&p)
            await self.captureProbeDoubleOff(&p)
            self.captureProbeLanes(&p)
            p.finish()
        }
    }

    func runMeetingProbe() {
        Task { @MainActor in
            var p = ProbeRecorder(host: self, prefix: "meetingprobe")
            self.meetingProbeCore(&p)
            await self.meetingProbeFolderAndWriter(&p)
            self.meetingProbeWriteFailure(&p)
            p.finish()
        }
    }

    func runPauseProbe() {
        Task { @MainActor in
            var p = ProbeRecorder(host: self, prefix: "pauseprobe")
            await self.pauseProbeLock(&p)
            self.pauseProbeMarkers(&p)
            p.finish()
        }
    }

    func runEchoProbe() {
        Task { @MainActor in
            var p = ProbeRecorder(host: self, prefix: "echoprobe")
            self.echoProbeE1E4(&p)
            self.echoProbeE8(&p)
            p.finish()
        }
    }

    // MARK: - 通用小工具

    private func probeMakeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        guard let buf = PCM16kConverter.buffer(samples: samples) else {
            fatalError("无法创建 16k 合成缓冲")
        }
        return buf
    }

    private func probeSine(_ frames: Int, freq: Double = 440, amplitude: Float = 0.5) -> [Float] {
        (0..<frames).map { i in
            amplitude * Float(sin(2.0 * Double.pi * freq * Double(i) / 16_000.0))
        }
    }

    // MARK: - verify-capture

    private func captureProbeSettings(_ p: inout ProbeRecorder) async {
        let suite = "rtcap.probe.capture.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let s = SettingsStore(defaults: d)
        p.check("new-defaults",
                s.captureSystemOn && !s.captureMicOn && !s.meetingModeOn
                    && s.dualCaptureMode == .mix && s.echoGuardOn)
        // 旧配置（没写过这些键）应等价默认
        let old = SettingsStore(defaults: d)
        p.check("old-config-compat",
                old.captureSystemOn && !old.captureMicOn && !old.meetingModeOn
                    && old.dualCaptureMode == .mix && old.echoGuardOn)

        s.captureSystemOn = false
        s.captureMicOn = true
        s.meetingModeOn = true
        s.dualCaptureMode = .separate
        s.echoGuardOn = false
        let s2 = SettingsStore(defaults: d)
        p.check("write-readback",
                !s2.captureSystemOn && s2.captureMicOn && s2.meetingModeOn
                    && s2.dualCaptureMode == .separate && !s2.echoGuardOn)

        // 监听中锁：四键拒绝修改
        let s3 = SettingsStore(defaults: d)
        s3.captureLocked = true
        s3.captureSystemOn = true
        s3.captureMicOn = false
        s3.meetingModeOn = false
        s3.dualCaptureMode = .mix
        p.check("locked-rejects",
                !s3.captureSystemOn && s3.captureMicOn && s3.meetingModeOn
                    && s3.dualCaptureMode == .separate)
        s3.captureLocked = false
        s3.captureMicOn = false
        p.check("unlocked-allows", !s3.captureMicOn)
        d.removePersistentDomain(forName: suite)

    }

    private func captureProbeMixer(_ p: inout ProbeRecorder) {
        // 1) 只有 A：输出=A，帧数一致
        let frames = 8_000
        var blocks: [[Float]] = []
        let mixA = CaptureMixer(autoStart: false) { buf in
            blocks.append(PCM16kConverter.samples(of: buf))
        }
        mixA.ingest(samples: probeSine(frames, amplitude: 0.5), source: .system)
        for _ in 0..<25 { mixA.tick() }
        let outFramesA = blocks.reduce(0) { $0 + $1.count }
        let peakA = blocks.flatMap { $0 }.map { abs($0) }.max() ?? 0
        p.check("mixer-single-A", outFramesA == frames && peakA > 0.3 && peakA <= 0.85,
                "frames=\(outFramesA) peak=\(peakA)")
        mixA.stop()

        // 2) 两路 0.8 正弦叠加 → 软限幅后峰值 ≤ 1.0
        blocks = []
        let mixClip = CaptureMixer(autoStart: false) { buf in
            blocks.append(PCM16kConverter.samples(of: buf))
        }
        let loud = probeSine(frames, freq: 440, amplitude: 0.8)
        mixClip.ingest(samples: loud, source: .system)
        mixClip.ingest(samples: probeSine(frames, freq: 660, amplitude: 0.8), source: .mic)
        for _ in 0..<25 { mixClip.tick() }
        let peakClip = blocks.flatMap { $0 }.map { abs($0) }.max() ?? 0
        let outFramesBoth = blocks.reduce(0) { $0 + $1.count }
        p.check("mixer-both-clip", outFramesBoth == frames && peakClip <= 1.0 && peakClip > 0.5,
                "frames=\(outFramesBoth) peak=\(peakClip)")
        mixClip.stop()

        // 3) 漂移对齐：B 比 A 少 300ms，输出帧数按短者对齐，且发生 drift 丢弃
        blocks = []
        let mixDrift = CaptureMixer(autoStart: false) { buf in
            blocks.append(PCM16kConverter.samples(of: buf))
        }
        let aSamples = probeSine(16_000, freq: 440, amplitude: 0.5)   // 1.0s
        let bSamples = probeSine(11_200, freq: 440, amplitude: 0.5)   // 0.7s
        mixDrift.ingest(samples: aSamples, source: .system)
        mixDrift.ingest(samples: bSamples, source: .mic)
        for _ in 0..<50 { mixDrift.tick() }
        let outDrift = blocks.reduce(0) { $0 + $1.count }
        let driftDrops = mixDrift.driftDrops
        p.check("mixer-drift-align", outDrift == 11_200 && driftDrops > 0,
                "out=\(outDrift) drops=\(driftDrops)")
        mixDrift.stop()

        // 4) 只有 A 有输入（B FIFO 空）时不能误丢 A
        blocks = []
        let mixGap = CaptureMixer(autoStart: false) { buf in
            blocks.append(PCM16kConverter.samples(of: buf))
        }
        mixGap.ingest(samples: probeSine(8_000, amplitude: 0.4), source: .system)
        for _ in 0..<25 { mixGap.tick() }
        let gapOut = blocks.reduce(0) { $0 + $1.count }
        p.check("mixer-b-offline-keeps-a", gapOut == 8_000 && mixGap.driftDrops == 0,
                "out=\(gapOut) drops=\(mixGap.driftDrops)")
        mixGap.stop()
    }

    private func captureProbeDoubleOff(_ p: inout ProbeRecorder) async {
        let suite = "rtcap.probe.off.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let s = SettingsStore(defaults: d)
        s.captureSystemOn = false
        s.captureMicOn = false
        let cap = CaptureSession(settings: s, speechLight: nil)
        let started = try? await cap.start(at: Date())
        p.check("double-off-start-return",
                started == false && !cap.active && cap.systemTap == nil
                    && cap.micCapture == nil && cap.lastMeetingFolder == nil)
        d.removePersistentDomain(forName: suite)
    }

    private func captureProbeLanes(_ p: inout ProbeRecorder) {
        let c0 = pipeline.recorder.cues.count
        pipeline.finishSeparateLanes()
        pipeline.recentSystemTexts.removeAll()
        let sys = RecognitionLane(origin: .system, coordinator: pipeline)
        let mic = RecognitionLane(origin: .mic, coordinator: pipeline)
        pipeline.lanes[.system] = sys
        pipeline.lanes[.mic] = mic

        // 电脑一句
        pipeline.handle(.result(ASRResult(text: "The computer says hello", rangeStart: 0, rangeEnd: 1,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .system)
        let capSys = pipeline.stage.laneCaptions[.system]?.source ?? ""
        pipeline.commitLane(.system, final: true)
        let cue1 = pipeline.recorder.cues.last
        p.check("lane-system", capSys.contains("computer") && cue1?.origin == .system
                && (cue1?.source.contains("computer") ?? false) && cue1?.origin?.displayName == "电脑",
                "cap=\(capSys) origin=\(cue1?.origin?.rawValue ?? "nil")")
        p.check("stage-label-system", cue1?.origin?.fullName == "电脑内部")

        // 现场一句
        pipeline.handle(.result(ASRResult(text: "现场说了一句话", rangeStart: 0, rangeEnd: 1,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .mic)
        let capMic = pipeline.stage.laneCaptions[.mic]?.source ?? ""
        pipeline.commitLane(.mic, final: true)
        let cue2 = pipeline.recorder.cues.last
        p.check("lane-mic", capMic.contains("现场") && cue2?.origin == .mic
                && (cue2?.source.contains("现场") ?? false) && cue2?.origin?.displayName == "现场",
                "cap=\(capMic) origin=\(cue2?.origin?.rawValue ?? "nil")")
        p.check("lane-count-distinct", pipeline.recorder.cues.count == c0 + 2 && cue2?.origin != cue1?.origin)

        // L3：现场重复电脑 ±3s 内的句子 → 丢弃，不落历史
        pipeline.handle(.result(ASRResult(text: "Echo test sentence", rangeStart: 0, rangeEnd: 1,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .system)
        pipeline.commitLane(.system, final: true)
        let cBefore = pipeline.recorder.cues.count
        pipeline.handle(.result(ASRResult(text: "Echo test sentence", rangeStart: 0, rangeEnd: 1,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .mic)
        pipeline.commitLane(.mic, final: true)
        p.check("lane-L3-dedup", pipeline.recorder.cues.count == cBefore,
                "before=\(cBefore) after=\(pipeline.recorder.cues.count)")

        // 双车道互不串句：两条当前句同时存在，stage 各自保存
        pipeline.handle(.result(ASRResult(text: "电脑第二句", rangeStart: 1, rangeEnd: 2,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .system)
        pipeline.handle(.result(ASRResult(text: "现场第二句", rangeStart: 1, rangeEnd: 2,
                                          finalizationTime: RuntimeClock.now(), asrLatency: 0.1, isSettled: false)),
                        origin: .mic)
        let both = pipeline.stage.laneCaptions
        p.check("lane-both-current",
                both[.system]?.source == "电脑第二句" && both[.mic]?.source == "现场第二句",
                "sys=\(both[.system]?.source ?? "") mic=\(both[.mic]?.source ?? "")")
        pipeline.finishSeparateLanes()
        p.check("lane-finish-clears", pipeline.lanes.isEmpty && pipeline.stage.laneCaptions.isEmpty)
    }

    // MARK: - verify-meeting

    private func meetingProbeCore(_ p: inout ProbeRecorder) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-meeting-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1.5s 音频 → 录音.wav 头/帧数
        let date = Date(timeIntervalSince1970: 1_767_000_000)
        guard let rec = try? MeetingRecorder(root: root, date: date, create: true) else {
            p.check("recorder-create", false, "创建失败")
            return
        }
        let samples = probeSine(24_000, amplitude: 0.25)
        rec.appendSync(samples: samples)
        rec.finish()
        let wavData = (try? Data(contentsOf: rec.wavURL)) ?? Data()
        let riff = String(data: wavData.prefix(4), encoding: .ascii) ?? ""
        let wave = String(data: wavData.subdata(in: 8..<12), encoding: .ascii) ?? ""
        let channels = wavData.count >= 24 ? wavData.subdata(in: 22..<24).withUnsafeBytes { $0.load(as: UInt16.self) } : 0
        let rate = wavData.count >= 28 ? wavData.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self) } : 0
        let bits = wavData.count >= 36 ? wavData.subdata(in: 34..<36).withUnsafeBytes { $0.load(as: UInt16.self) } : 0
        let dataSize = wavData.count >= 44 ? Int(wavData.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) }) : -1
        p.check("recorder-wav-format",
                riff == "RIFF" && wave == "WAVE" && channels == 1 && rate == 16_000 && bits == 16
                    && dataSize == 24_000 * 2 && wavData.count == 44 + 48_000 && rec.framesWritten == 24_000,
                "riff=\(riff) ch=\(channels) rate=\(rate) bits=\(bits) data=\(dataSize) frames=\(rec.framesWritten)")
        p.check("recorder-folder-name", rec.folderURL.lastPathComponent.hasPrefix("2025-")
                && FileManager.default.fileExists(atPath: rec.folderURL.path))

        // 重名 → -2
        guard let rec2 = try? MeetingRecorder(root: root, date: date, create: true) else {
            p.check("recorder-collision", false, "第二次创建失败")
            return
        }
        p.check("recorder-collision", rec2.folderURL.lastPathComponent.hasSuffix("-2"),
                "name=\(rec2.folderURL.lastPathComponent)")
        rec2.finish()

        // 1.6s 不 stop 直接读：头已经回填 ≥ 1.0s（头回填/崩溃安全）
        let root2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-meeting-head-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root2) }
        if let rec3 = try? MeetingRecorder(root: root2, date: date.addingTimeInterval(10), create: true) {
            rec3.appendSync(samples: Array(repeating: 0.1, count: 25_600))  // 1.6s
            let mid = (try? Data(contentsOf: rec3.wavURL)) ?? Data()
            let midSize = mid.count >= 44 ? Int(mid.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) }) : -1
            p.check("recorder-header-backfill", midSize >= 32_000, "midDataBytes=\(midSize)")
            rec3.finish()
            let end = (try? Data(contentsOf: rec3.wavURL)) ?? Data()
            let endSize = end.count >= 44 ? Int(end.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) }) : -1
            p.check("recorder-finish-exact", endSize == 25_600 * 2 && end.count == 44 + 51_200,
                    "endDataBytes=\(endSize)")
        } else {
            p.check("recorder-header-backfill", false, "创建失败")
        }

        // 暂停不写、继续追加，帧数=两段之和
        let root3 = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-meeting-pause-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root3) }
        if let rec4 = try? MeetingRecorder(root: root3, date: date.addingTimeInterval(20), create: true) {
            rec4.appendSync(samples: probeSine(8_000, amplitude: 0.2))
            rec4.suspend()
            rec4.appendSync(samples: probeSine(8_000, amplitude: 0.2))
            rec4.resume()
            rec4.appendSync(samples: probeSine(8_000, amplitude: 0.2))
            rec4.finish()
            let d4 = (try? Data(contentsOf: rec4.wavURL)) ?? Data()
            let size4 = d4.count >= 44 ? Int(d4.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self) }) : -1
            p.check("recorder-pause-appends-same-file", rec4.framesWritten == 16_000 && size4 == 32_000,
                    "frames=\(rec4.framesWritten) data=\(size4)")
        }
    }

    private func meetingProbeFolderAndWriter(_ p: inout ProbeRecorder) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-writer-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("meeting", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // 合并/单源：3 列 + updateTarget 原位改 + 标记 + 停止 footer
        let w = MeetingRecordWriter(folderURL: folder)
        let t0 = Date(timeIntervalSince1970: 1_767_000_000)
        w.markStart(at: t0, collection: "电脑内部", recognition: "合并成一路")
        w.appendCue(logRow: 1, at: t0.addingTimeInterval(2.4), source: "第一句", target: "First", origin: nil)
        w.appendCue(logRow: 2, at: t0.addingTimeInterval(5.1), source: "第二句", target: "Second", origin: nil)
        _ = w.updateTarget(logRow: 1, target: "First revised")
        w.markPause(at: t0.addingTimeInterval(10))
        w.markModify("关闭 外部", at: t0.addingTimeInterval(12))
        w.markResume(at: t0.addingTimeInterval(20), collection: "电脑内部", recognition: "合并成一路", meetingOn: true)
        let count = w.markStop(at: t0.addingTimeInterval(90), durationSeconds: 90)
        let text = w.textSnapshot()
        let lines = text.split(separator: "\n").map(String.init)
        let cueLines = lines.filter { !$0.hasPrefix("#") }
        let header = lines.first ?? ""
        let colsOK = cueLines.count == 2 && cueLines.allSatisfy { $0.split(separator: "\t", omittingEmptySubsequences: false).count == 3 }
        let revised = cueLines.first?.contains("First revised") ?? false
        p.check("writer-start-marker", header.contains("开始｜采集：电脑内部｜识别：合并成一路｜会议模式：开"), header)
        p.check("writer-3-cols", colsOK && revised, "cueLines=\(cueLines.count) revised=\(revised)")
        p.check("writer-pause-markers",
                lines.contains { $0.contains("暂停") && $0.hasPrefix("# ") }
                    && lines.contains { $0.contains("修改：关闭 外部") }
                    && lines.contains { $0.contains("继续｜采集：电脑内部｜识别：合并成一路｜会议模式：开") },
                "lines=\(lines.count)")
        let footer = lines.last ?? ""
        p.check("writer-stop-footer", footer.contains("停止｜时长") && footer.contains("共 \(count) 句") && count == 2, footer)
        p.check("writer-file-exists", FileManager.default.fileExists(atPath: w.fileURL.path))
        // 停止后再写不变
        w.appendCue(logRow: 3, at: t0.addingTimeInterval(91), source: "迟到", target: "Late", origin: nil)
        let after = w.textSnapshot()
        p.check("writer-stopped-ignores", !after.contains("迟到") && w.cueCount == 2)

        // 暂停中会议关→开：迟到打开标注 + 新文件
        let folder2 = root.appendingPathComponent("meeting2", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder2, withIntermediateDirectories: true)
        let w2 = MeetingRecordWriter(folderURL: folder2)
        w2.markLateMeetingStart(at: t0)
        let lateText = w2.textSnapshot()
        p.check("writer-late-meeting", lateText.contains("会议模式在暂停期间打开（此前未录音）"), lateText)

        // 分开模式：4 列，来源 电脑/现场
        let folder3 = root.appendingPathComponent("meeting3", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder3, withIntermediateDirectories: true)
        let w3 = MeetingRecordWriter(folderURL: folder3, separateColumn: true)
        w3.markStart(at: t0, collection: "电脑内部 + 外部", recognition: "分开识别并标来源")
        w3.appendCue(logRow: 1, at: t0.addingTimeInterval(1), source: "Computer line", target: "电脑译文", origin: .system)
        w3.appendCue(logRow: 2, at: t0.addingTimeInterval(2), source: "现场一句", target: "Mic translation", origin: .mic)
        let lines3 = w3.textSnapshot().split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
        let cols3 = lines3.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        p.check("writer-separate-4-cols",
                cols3.count == 2 && cols3.allSatisfy { $0.count == 4 }
                    && cols3[0].count == 4 && cols3[0][1] == "电脑" && cols3[1][1] == "现场",
                "lines=\(cols3.map { $0.joined(separator: "|") })")

        // 关闭会议模式：不建目录（CaptureSession meetingModeOn=false 不创建 lastMeetingFolder）
        let suite = "rtcap.probe.meeting.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let s = SettingsStore(defaults: d)
        s.captureSystemOn = false
        s.captureMicOn = false
        s.meetingModeOn = true
        let cap = CaptureSession(settings: s, speechLight: nil)
        let res = try? await cap.start(at: Date())
        _ = res
        // 双关时会议开关不允许创建任何目录
        p.check("meeting-off-no-folder", cap.lastMeetingFolder == nil && !cap.active)
        d.removePersistentDomain(forName: suite)
    }

    private func meetingProbeWriteFailure(_ p: inout ProbeRecorder) {
        // 写入失败注入：目录删掉后写标记应触发 onWriteError，不崩溃。
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-writer-fail-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("m", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let w = MeetingRecordWriter(folderURL: folder)
        var errMsg: String?
        w.onWriteError = { errMsg = $0 }
        try? FileManager.default.removeItem(at: folder)
        w.markPause(at: Date())
        p.check("writer-write-failure-hook", errMsg != nil, "err=\(errMsg ?? "nil")")
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - verify-pause（可确定性覆盖部分）

    private func pauseProbeLock(_ p: inout ProbeRecorder) async {
        let suite = "rtcap.probe.pause.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let s = SettingsStore(defaults: d)
        s.captureLocked = true
        s.captureMicOn = true
        s.dualCaptureMode = .separate
        s.meetingModeOn = true
        p.check("listen-locked", !s.captureMicOn && s.dualCaptureMode == .mix && !s.meetingModeOn)
        s.captureLocked = false
        s.captureMicOn = true
        s.dualCaptureMode = .separate
        s.meetingModeOn = true
        let s2 = SettingsStore(defaults: d)
        p.check("pause-unlock-persists",
                s2.captureMicOn && s2.dualCaptureMode == .separate && s2.meetingModeOn)
        d.removePersistentDomain(forName: suite)

        // 都关时继续被拒绝：CaptureSession.resume 返回 false 且仍暂停
        let s3 = SettingsStore(defaults: d)
        s3.captureSystemOn = false
        s3.captureMicOn = false
        let cap = CaptureSession(settings: s3, speechLight: nil)
        let resumed = try? await cap.resume(at: Date(), startedAt: Date())
        p.check("both-off-resume-return", resumed == false && !cap.paused == true && !cap.active,
                "resumed=\(String(describing: resumed))")
    }

    private func pauseProbeMarkers(_ p: inout ProbeRecorder) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-pause-markers-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("m", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let w = MeetingRecordWriter(folderURL: folder)
        let t0 = Date(timeIntervalSince1970: 1_767_000_000)
        w.markStart(at: t0, collection: "电脑内部 + 外部", recognition: "合并成一路")
        w.markPause(at: t0.addingTimeInterval(30))
        w.markModify("关闭 外部", at: t0.addingTimeInterval(40))
        w.markModify("双源识别 → 分开识别并标来源", at: t0.addingTimeInterval(48))
        w.markModify("会议模式 → 关", at: t0.addingTimeInterval(55))
        w.markResume(at: t0.addingTimeInterval(60), collection: "电脑内部", recognition: "合并成一路", meetingOn: false)
        _ = w.markStop(at: t0.addingTimeInterval(100), durationSeconds: 100)
        let lines = w.textSnapshot().split(separator: "\n").map(String.init)
        let order = ["开始", "暂停", "修改：关闭 外部", "修改：双源识别 → 分开识别并标来源", "修改：会议模式 → 关", "继续｜", "停止｜"]
        var idx = -1
        var ordered = true
        for key in order {
            if let hit = lines.firstIndex(where: { $0.contains(key) && $0.hasPrefix("# ") }), hit > idx {
                idx = hit
            } else { ordered = false }
        }
        p.check("marker-order", ordered && lines.allSatisfy { $0.hasPrefix("# ") }, "lines=\(lines)")
        let stampOK = lines.filter { $0.hasPrefix("# ") }.allSatisfy { line in
            let rest = line.dropFirst(2)
            return rest.count >= 8 && rest[rest.index(rest.startIndex, offsetBy: 2)] == ":" &&
                rest[rest.index(rest.startIndex, offsetBy: 5)] == ":"
        }
        p.check("marker-hms-stamp", stampOK)
    }

    // MARK: - verify-echo

    private func echoProbeE1E4(_ p: inout ProbeRecorder) {
        var rng = ProbeLCG(state: 12345)
        let block = 320

        // E1：mic = 0.5×ref 延迟 40ms（2 帧），输出能量较输入低 ≥20 dB，suppressed=true
        do {
            let g = EchoGuard()
            var refs: [[Float]] = []
            var inEnergy: Float = 0
            var outEnergy: Float = 0
            var suppressedCount = 0
            for t in 0..<120 {
                let r = (0..<block).map { _ in rng.next() }
                refs.append(r)
                g.pushReferenceBlock(r)
                let mic: [Float]
                if t >= 2 {
                    mic = refs[t - 2].map { $0 * 0.5 }
                } else {
                    mic = [Float](repeating: 0, count: block)
                }
                let out = g.process(mic: mic, isTTSActive: false)
                if t >= 20 {
                    inEnergy += EchoGuard.energy(mic)
                    outEnergy += EchoGuard.energy(out.samples)
                    if out.suppressed { suppressedCount += 1 }
                }
            }
            let gainDB = 10 * log10(max(1e-9, inEnergy) / max(1e-9, outEnergy))
            p.check("echo-E1-suppressed", suppressedCount >= 90 && gainDB >= 20,
                    "suppressed=\(suppressedCount) gainDB=\(String(format: "%.1f", gainDB))")
        }

        // E2：不相关（独立噪声）→ 不压低（能量差 ≤ 1 dB）
        do {
            var rng2 = ProbeLCG(state: 999)
            let g = EchoGuard()
            var inEnergy: Float = 0
            var outEnergy: Float = 0
            var suppressedCount = 0
            for t in 0..<80 {
                let r = (0..<block).map { _ in rng.next() }
                g.pushReferenceBlock(r)
                let mic = (0..<block).map { _ in rng2.next() * 0.4 }
                let out = g.process(mic: mic, isTTSActive: false)
                if t >= 10 {
                    inEnergy += EchoGuard.energy(mic)
                    outEnergy += EchoGuard.energy(out.samples)
                    if out.suppressed { suppressedCount += 1 }
                }
            }
            let lossDB = 10 * log10(max(1e-9, inEnergy) / max(1e-9, outEnergy))
            p.check("echo-E2-uncorrelated-pass", suppressedCount == 0 && lossDB <= 1.0,
                    "suppressed=\(suppressedCount) lossDB=\(String(format: "%.2f", lossDB))")
        }

        // E3：同幅度不相关 → 不整段压死
        do {
            var rng3 = ProbeLCG(state: 424242)
            var rng4 = ProbeLCG(state: 13579)
            let g = EchoGuard()
            var inEnergy: Float = 0
            var outEnergy: Float = 0
            var suppressedCount = 0
            for t in 0..<80 {
                let r = (0..<block).map { _ in rng3.next() * 0.5 }
                g.pushReferenceBlock(r)
                let mic = (0..<block).map { _ in rng4.next() * 0.5 }
                let out = g.process(mic: mic, isTTSActive: false)
                if t >= 10 {
                    inEnergy += EchoGuard.energy(mic)
                    outEnergy += EchoGuard.energy(out.samples)
                    if out.suppressed { suppressedCount += 1 }
                }
            }
            let lossDB = 10 * log10(max(1e-9, inEnergy) / max(1e-9, outEnergy))
            p.check("echo-E3-same-level-not-killed", suppressedCount == 0 && lossDB <= 1.0,
                    "suppressed=\(suppressedCount) lossDB=\(String(format: "%.2f", lossDB))")
        }

        // E4：TTS 朗读窗口压低，结束后 300ms 恢复
        do {
            var rng5 = ProbeLCG(state: 777)
            let g = EchoGuard()
            var suppressedDuringTTS = 0
            for t in 0..<10 {
                g.pushReferenceBlock([Float](repeating: 0, count: block))
                let mic = (0..<block).map { _ in rng5.next() * 0.4 }
                let out = g.process(mic: mic, isTTSActive: true)
                if out.suppressed { suppressedDuringTTS += 1 }
                _ = t
            }
            var recoveredBlock = -1
            var lastEnergyRatio: Float = 0
            for t in 0..<25 {
                g.pushReferenceBlock([Float](repeating: 0, count: block))
                let mic = (0..<block).map { _ in rng5.next() * 0.4 }
                let out = g.process(mic: mic, isTTSActive: false)
                let eIn = EchoGuard.energy(mic)
                let eOut = EchoGuard.energy(out.samples)
                if !out.suppressed && recoveredBlock < 0 {
                    recoveredBlock = t
                    lastEnergyRatio = eIn > 0 ? eOut / eIn : 0
                }
            }
            p.check("echo-E4-tts-hangover-recover",
                    suppressedDuringTTS == 10 && recoveredBlock >= 10 && recoveredBlock <= 20 && lastEnergyRatio > 0.8,
                    "suppressedTTS=\(suppressedDuringTTS) recoveredAt=\(recoveredBlock) ratio=\(lastEnergyRatio)")
        }
    }

    private func echoProbeE8(_ p: inout ProbeRecorder) {
        // E8 的降级逻辑是 MicrophoneCapture.start() 里 setVoiceProcessingEnabled 抛错 → 记 note 继续。
        // 真实音频引擎无法在无设备环境注入异常，这里验证降级说明文案能通过 CaptureStatusSnapshot 透出。
        let snap = CaptureStatusSnapshot(
            systemOn: true, micOn: false, meetingOn: false, dualMode: .mix, echoGuardOn: true,
            isPaused: false, echoSuppressed: false, mixFrames: 0, micBuffers: 0, systemBuffers: 0,
            voiceProcessingApplied: false, voiceProcessingNote: "测试降级", meetingFolder: nil)
        let idle = CaptureStatusSnapshot()
        p.check("echo-E8-degrade-note-field",
                snap.voiceProcessingNote == "测试降级" && idle.voiceProcessingNote == nil)
    }
}

/// 探针输出小帮手：统一 `prefix: PASS/FAIL` 行，脚本按行断言。
@MainActor
private struct ProbeRecorder {
    let host: ProbeHost
    let prefix: String
    var failures = 0

    init(host: ProbeHost, prefix: String) {
        self.host = host
        self.prefix = prefix
    }

    mutating func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if ok {
            host.trace("\(prefix): PASS \(name)")
        } else {
            failures += 1
            host.trace("\(prefix): FAIL \(name) \(detail)")
        }
    }

    func finish() {
        host.trace("\(prefix): done failures=\(failures)")
    }
}

private struct ProbeLCG {
    var state: UInt32
    mutating func next() -> Float {
        state = state &* 1664525 &+ 1013904223
        let v = Float((state >> 8) & 0x00FF_FFFF) / Float(0x00FF_FFFF)
        return v * 2 - 1
    }
}
