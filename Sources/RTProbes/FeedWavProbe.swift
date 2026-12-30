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

@MainActor
extension ProbeHost {
    // MARK: 文件回放探针（RTCAP_FEEDWAV）

    public func beginFileFeed(_ path: String) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            trace("feedwav: 打不开 \(path)")
            errorText = "打不开音频文件 \(path)"
            return
        }
        let src = file.processingFormat
        guard let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                      channels: 2, interleaved: true),
              let conv = AVAudioConverter(from: src, to: dst) else {
            trace("feedwav: 转换器创建失败 \(src)")
            return
        }
        feedFile = file
        feedConv = conv
        feedDst = dst
        clockStart.reset()
        clockStart.mark()
        trace("feedwav: 开始喂 \(path) [\(src.sampleRate)Hz \(src.channelCount)ch → 48k 2ch 交错]")
        isRunning = true
        // 文件回放探针模拟正式采集的“监听中”生命周期：与 beginCapture 正常路径一致置 live，
        // 否则主窗口空态会误显示“开始播放后点按「开始」”，测试路径与产品路径分叉。
        pipeline.stage.displayState = .live
        status = "监听中 · 文件回放"
        startEndpoint()
        if overlayOn { showOverlay() }
        let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.feedTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        feedTimer = t
    }

    public func feedTick() {
        guard let file = feedFile, let conv = feedConv, let dst = feedDst else { return }
        let srcFmt = file.processingFormat
        let n = AVAudioFrameCount(srcFmt.sampleRate * 0.1)
        guard let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: n) else { return }
        do {
            try file.read(into: buf, frameCount: n)
        } catch {
            if (error as NSError).code == -39 {   // eofErr：正常读完
                feedTimer?.invalidate(); feedTimer = nil
                trace("feedwav: 读完")
            } else {
                trace("feedwav: 读失败 \(error)")
                feedTimer?.invalidate(); feedTimer = nil
            }
            return
        }
        if buf.frameLength == 0 {
            feedTimer?.invalidate(); feedTimer = nil
            trace("feedwav: 读完")
            return
        }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 48000 / srcFmt.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap) else { return }
        var err: NSError?
        var fed = false
        conv.convert(to: out, error: &err) { _, st in
            if fed { st.pointee = .noDataNow; return nil }   // 流式：不能给 .endOfStream，否则转换器认为输入结束
            fed = true
            st.pointee = .haveData
            return buf
        }
        if out.frameLength > 0 { asrFeed.ingest(out) }
    }
}
