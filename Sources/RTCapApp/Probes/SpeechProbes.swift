import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI

@MainActor
extension AppModel {

    func runEchoTest() {
        Task {
            TranslationEngine.writeLog("echotest: 进程清单 \(AudioProcesses.describeAll())")

            struct Case {
                let name: String
                let excluded: [AudioObjectID]
                let external: Bool     // true = 由另一个进程发声,验证排除是否「只排自己」
            }

            let me = AudioProcesses.objectID(forPID: getpid())
            var cases: [Case] = [Case(name: "不排除任何进程", excluded: [], external: false)]
            if let me {
                cases.append(Case(name: "只排除自己", excluded: [me], external: false))
                // 关键对照:排掉自己之后,别的进程的声音必须还能采到,
                // 否则「排除」可能把整个 tap 弄哑了,结论会被误读成成功。
                cases.append(Case(name: "排除自己 + 外部进程 say", excluded: [me], external: true))
            }
            cases.append(Case(name: "排除自己 + 语音合成守护", excluded: AudioProcesses.selfAndSpeechSynthesisIDs(), external: false))

            for c in cases {
                let meter = Meter()
                let tap = SystemAudioTap(excludedProcessIDs: c.excluded) { meter.feed($0) }
                do { try tap.start() } catch {
                    TranslationEngine.writeLog("echotest: \(c.name) 启动失败 \(error)")
                    continue
                }

                var external: Process?
                if c.external {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                    p.arguments = ["外部进程的声音也应该被采集到"]
                    try? p.run()
                    external = p
                } else {
                    speech.speak("这是一段回声测试语音,用来验证采集会不会拾取应用自身的声音。",
                                 targetLocale: "zh-Hans", force: true)
                }

                try? await Task.sleep(nanoseconds: 6_000_000_000)
                tap.stop()
                external?.terminate()
                TranslationEngine.writeLog(String(
                    format: "echotest: %@ | excluded=%d peak=%.4f callbacks=%d",
                    c.name, c.excluded.count, meter.peak, meter.callbacks))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            TranslationEngine.writeLog("echotest: done")
        }
    }


    /// 验证「字幕定稿 → 朗读」这条真实链路,包括新句打断旧句。
    func runTTSProbe() {
        Task {
            TranslationEngine.writeLog("ttsprobe: 开始, enabled=\(speech.enabled) rate=\(speech.rate) speaking=\(speech.speaking)")

            currentSource = "First line from the recognizer."
            currentTarget = "第一句:这是一段相当长的译文,用来占住朗读通道,好观察下一句是否会把它打断。"
            currentAsrMs = 500
            currentMtMs = 300
            commitCurrent(final: true)
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            TranslationEngine.writeLog(String(
                format: "ttsprobe: 第 1 句 speaking=%@ latency=%.0fms count=%d",
                speech.speaking ? "yes" : "no", speech.startLatencyMs, speech.spokenCount))

            currentSource = "Second line arrives before the first finishes."
            currentTarget = "第二句来得比第一句念完更早,应该直接把第一句掐掉。"
            commitCurrent(final: true)
            try? await Task.sleep(nanoseconds: 2_500_000_000)

            TranslationEngine.writeLog(String(
                format: "ttsprobe: 第 2 句 speaking=%@ latency=%.0fms count=%d",
                speech.speaking ? "yes" : "no", speech.startLatencyMs, speech.spokenCount))
            TranslationEngine.writeLog("ttsprobe: done")
        }
    }


    // MARK: 朗读停顿验收

    /// 量「字幕出现 → 第一次出声」这段等待。
    ///
    /// 同一段模拟对白(partial 每 0.25 秒往前推一段,总长约 3 秒)跑两遍:
    /// - 对照组 A:旧的「定稿才念」,partial 一律不念,等静音判据到了再一次性开口
    /// - 实验组 B:新的「边说边念」,译文每推进一段就接念
    ///
    /// 只比这一件事,不掺 ASR/MT 的耗时 —— 停顿是朗读调度造成的,
    /// 不是识别或翻译慢造成的,分开量才说得清。
    func runGapProbe() {
        Task {
            let wasEnabled = speech.enabled
            speech.enabled = true
            defer { speech.enabled = wasEnabled }

            let partials = [
                "我们需要",
                "我们需要谈谈",
                "我们需要谈谈昨晚",
                "我们需要谈谈昨晚发生的事",
                "我们需要谈谈昨晚发生的事,因为",
                "我们需要谈谈昨晚发生的事,因为它改变",
                "我们需要谈谈昨晚发生的事,因为它改变了我们所",
                "我们需要谈谈昨晚发生的事,因为它改变了我们所以为"
            ]
            let step = 0.25

            // A:定稿才念
            speech.stop()
            spokenText = ""
            lastSpeakAt = -1
            let a0 = Date()
            for p in partials {
                currentTarget = p
                try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            }
            // 旧逻辑的开口条件就是这句静音判据
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            speech.speak(partials.last!, targetLocale: targetLocale)
            let aSound = await firstSound(from: a0, timeout: 5)
            let aGap = aSound.map { $0.timeIntervalSince(a0) * 1000 } ?? -1
            TranslationEngine.writeLog(String(
                format: "gapprobe: A 定稿才念 | 开口 %.0fms count=%d", aGap, speech.spokenCount))
            speech.stop()
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            // B:边说边念
            speech.stop()
            spokenText = ""
            lastSpeakAt = -1
            let b0 = Date()
            var bSound: Date?
            for p in partials {
                currentTarget = p
                speakIncrementally()
                let until = Date().addingTimeInterval(step)
                while Date() < until {
                    if bSound == nil, speech.speaking { bSound = Date() }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            if bSound == nil, speech.speaking { bSound = Date() }
            let bGap = bSound.map { $0.timeIntervalSince(b0) * 1000 } ?? -1
            TranslationEngine.writeLog(String(
                format: "gapprobe: B 边说边念 | 开口 %.0fms count=%d backlog=%d",
                bGap, speech.spokenCount, speech.backlogChars))

            // 句子定稿时补齐尾巴,不该重复念已念部分
            let dst = partials.last! + "的一切。"
            let tail = unspokenTail(of: dst)
            TranslationEngine.writeLog(String(
                format: "gapprobe: 定稿尾部 %d 字(整句 %d 字,已念 %d 字)",
                tail.count, dst.count, spokenText.count))
            speech.append(tail, targetLocale: targetLocale)
            spokenText = ""
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            speech.stop()
            TranslationEngine.writeLog("gapprobe: done")
        }
    }


    /// 等第一次真的出声,返回出声时刻。
    private func firstSound(from t0: Date, timeout: Double) async -> Date? {
        while Date().timeIntervalSince(t0) < timeout {
            if speech.speaking { return Date() }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }
}

// MARK: 回声自激对照实验用的电平计（原 AppModel.swift 文件末尾的 Meter，纯搬运）

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var peak: Float = 0
    private(set) var callbacks = 0

    func feed(_ buffer: AVAudioPCMBuffer) {
        var m: Float = 0
        if let data = buffer.floatChannelData {
            let ch = Int(buffer.format.channelCount)
            let frames = Int(buffer.frameLength)
            if buffer.format.isInterleaved {
                let p = data[0]
                for i in 0..<(frames * ch) { m = max(m, abs(p[i])) }
            } else {
                for c in 0..<ch {
                    let p = data[c]
                    for i in 0..<frames { m = max(m, abs(p[i])) }
                }
            }
        }
        lock.lock()
        peak = max(peak, m)
        callbacks += 1
        lock.unlock()
    }
}
