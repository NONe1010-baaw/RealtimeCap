import AVFoundation
import Foundation
import RTCore

// MARK: - 参数

var localeID = "zh-CN"
var targetID = "en-US"
var runSeconds = 20.0
var useLowLatency = true
var minInterval = 0.9
var minGrowth = 8

var args = Array(CommandLine.arguments.dropFirst())
while let flag = args.first {
    args.removeFirst()
    switch flag {
    case "--locale":
        if let v = args.first { localeID = v; args.removeFirst() }
    case "--target":
        if let v = args.first { targetID = v; args.removeFirst() }
    case "--seconds":
        if let v = args.first, let d = Double(v) { runSeconds = d; args.removeFirst() }
    case "--strategy":
        if let v = args.first { useLowLatency = (v != "high"); args.removeFirst() }
    case "--interval":
        if let v = args.first, let d = Double(v) { minInterval = d; args.removeFirst() }
    case "--help", "-h":
        print("""
        用法: rtcap [选项]
          --locale <id>          识别语言 (默认 zh-CN)
          --target <id>          目标语言 (默认 en-US)
          --seconds <n>          采集时长秒 (默认 20)
          --strategy <low|high>  翻译策略 (默认 low)
          --interval <sec>       投机翻译最小间隔 (默认 0.9)
        """)
        exit(0)
    default:
        break
    }
}

let started = Date()
func now() -> Double { Date().timeIntervalSince(started) }
func stamp() -> String { String(format: "%6.2fs", now()) }

// MARK: - 统计

final class Collector: @unchecked Sendable {
    struct Row {
        let kind: String      // "投机" 或 "定稿"
        let rangeEnd: Double
        let asrLatency: Double
        let mtLatency: Double
        let e2e: Double
        let source: String
        let target: String
    }

    private let lock = NSLock()
    private var rows: [Row] = []

    func add(_ row: Row) {
        lock.lock(); rows.append(row); lock.unlock()
    }

    func snapshot() -> [Row] {
        lock.lock(); defer { lock.unlock() }
        return rows.sorted { $0.rangeEnd < $1.rangeEnd }
    }
}

let collector = Collector()

/// 防抖闸门:避免每个 volatile 都发起翻译把队列打满
final class TranslateGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var lastFire = -1.0
    private var lastText = ""

    func shouldFire(_ text: String, at t: Double, interval: Double, growth: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if busy { return false }
        if text == lastText { return false }
        if !lastText.isEmpty && text.count < lastText.count { return false }
        let grewEnough = text.count - lastText.count >= growth
        let waitedEnough = t - lastFire >= interval
        guard grewEnough || waitedEnough else { return false }
        busy = true
        lastFire = t
        lastText = text
        return true
    }

    func release() {
        lock.lock(); busy = false; lock.unlock()
    }
}

let gate = TranslateGate()

/// 音频时间轴 0 点对应的 wall clock 时刻
/// 音频时间轴 0 点。必须取「第一个缓冲到达」的时刻:
/// 识别器的 range 从它收到的第一个缓冲开始计,而 tap.start() 到首个缓冲之间
/// 还有模型加载与线程调度——按 tap.start() 记,识别延迟会虚高(实测差 6 秒)。
final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var value: Double = 0

    func markIfNeeded(_ t: Double) {
        lock.lock()
        if !started { started = true; value = t }
        lock.unlock()
    }

    var audioOffset: Double {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
let clockBox = ClockBox()

final class Counters: @unchecked Sendable {
    var partials = 0
    var finals = 0
    var debugPrinted = 0
    var skipped = 0
    var translateErrors = 0
}
let counters = Counters()

func percentile(_ values: [Double], _ p: Double) -> Double? {
    let v = values.filter { $0.isFinite }.sorted()
    guard !v.isEmpty else { return nil }
    if v.count == 1 { return v[0] }
    let idx = p * Double(v.count - 1)
    let lo = Int(idx.rounded(.down))
    let hi = Int(idx.rounded(.up))
    if lo == hi { return v[lo] }
    let w = idx - Double(lo)
    return v[lo] * (1 - w) + v[hi] * w
}

func fmt(_ v: Double?) -> String {
    guard let v, v.isFinite else { return "   —" }
    return String(format: "%5.0f", v * 1000)
}

// MARK: - 语言对预检

let sourceLang = Locale.Language(identifier: localeID)
let targetLang = Locale.Language(identifier: targetID)

print("=== RealtimeCap P0 验证 ===")
print("识别 \(localeID) → 翻译 \(targetID) · 策略 \(useLowLatency ? "lowLatency" : "highFidelity") · 投机间隔 \(minInterval)s")

let pairStatus = await LanguageTranslator.status(source: sourceLang, target: targetLang)
print("翻译语言对状态: \(pairStatus)")
if pairStatus == .unsupported {
    print("语言对不受支持,退出")
    exit(2)
}

var translator: LanguageTranslator?
do {
    translator = try LanguageTranslator(source: sourceLang, target: targetLang, lowLatency: useLowLatency)
} catch {
    print("翻译器初始化失败: \(error)")
}

// 用一次真实翻译探测可用性(同时完成预热)
if let translator {
    do {
        let probe = try await translator.translate("测试")
        print(String(format: "翻译探测成功: \"测试\" → \"%@\" (%.0fms)", probe.targetText, probe.elapsed * 1000))
    } catch {
        print("⚠️ 翻译探测失败: \(error)")
    }
}

// MARK: - 识别

let transcriber = StreamTranscriber(locale: Locale(identifier: localeID)) { event in
    switch event {
    case .log(let msg):
        print("[\(stamp())] \(msg)")

    case .failure(let msg):
        print("[\(stamp())] ⚠️ \(msg)")

    case .result(let t):
        let text = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        if !t.isSettled {
            counters.partials += 1
            if counters.debugPrinted < 5 {
                counters.debugPrinted += 1
                print(String(format: "[%@] vol  range=%.2f–%.2f  fin=%.2f valid=%@  %@",
                             stamp(), t.rangeStart, t.rangeEnd, t.finalizationTime,
                             t.finalizationValid ? "Y" : "N", text))
            }
        }

        guard let translator else { return }

        let arrival = now()
        let audioEnd = t.rangeEnd
        let kind = t.isSettled ? "定稿" : "投机"

        guard t.isSettled || gate.shouldFire(text, at: arrival, interval: minInterval, growth: minGrowth) else {
            counters.skipped += 1
            return
        }

        let isSpeculative = !t.isSettled
        Task {
            // Keep the gate occupied for the lifetime of the translation. A defer
            // scoped inside `if` runs immediately, reopening the gate before the
            // async request has finished.
            defer { if isSpeculative { gate.release() } }
            do {
                let out = try await translator.translate(text)
                let offset = clockBox.audioOffset
                let asr = arrival - offset - audioEnd
                let e2e = asr + out.elapsed
                collector.add(.init(
                    kind: kind,
                    rangeEnd: audioEnd,
                    asrLatency: asr,
                    mtLatency: out.elapsed,
                    e2e: e2e,
                    source: text,
                    target: out.targetText))
                print(String(format: "[%@] %@  asr=%@ms  mt=%@ms  e2e=%@ms\n            %@\n         → %@",
                             stamp(), kind, fmt(asr), fmt(out.elapsed), fmt(e2e), text, out.targetText))
            } catch {
                counters.translateErrors += 1
                print("[\(stamp())] 翻译失败: \(error)")
            }
        }
    }
}

do {
    try await transcriber.prepare()
} catch {
    print("识别器准备失败: \(error)")
    exit(3)
}

// MARK: - 采集

let tap = SystemAudioTap { buffer in
    clockBox.markIfNeeded(now())
    transcriber.ingest(buffer)
}

do {
    try tap.start()
    if let f = tap.format { print("采集启动: \(f)  @\(stamp())") }
} catch {
    print("采集启动失败: \(error)")
    exit(4)
}

print("--- 采集 \(Int(runSeconds)) 秒 ---")
try? await Task.sleep(nanoseconds: UInt64(runSeconds * 1_000_000_000))

tap.stop()
print("[\(stamp())] 采集已停止 · 回调 \(tap.callbackCount) 次 / \(tap.totalFrames) 帧")
transcriber.finish()

// 等在途翻译收尾
try? await Task.sleep(nanoseconds: 4_000_000_000)

// MARK: - 汇总

let rows = collector.snapshot()
let asrSamples = rows.map(\.asrLatency).filter { $0.isFinite }
let mtSamples = rows.map(\.mtLatency).filter { $0.isFinite }
let e2eSamples = rows.map(\.e2e).filter { $0.isFinite }

print("")
print("=== 明细 · \(rows.count) 条 ===")
print("")
for r in rows {
    print("[\(r.kind)] 源: \(r.source)")
    print("        译: \(r.target)")
    print(String(format: "        asr=%@  mt=%@  e2e=%@",
                 fmt(r.asrLatency), fmt(r.mtLatency), fmt(r.e2e)))
    print("")
}

print("=== 延迟统计(毫秒)===")
func line(_ name: String, _ vals: [Double]) {
    guard !vals.isEmpty else { print("\(name): 无样本"); return }
    print(String(format: "%-8@ n=%-3d  P50=%@  P95=%@  max=%@",
                 name as NSString, vals.count,
                 fmt(percentile(vals, 0.5)),
                 fmt(percentile(vals, 0.95)),
                 fmt(vals.max())))
}
line("识别段", asrSamples)
line("翻译段", mtSamples)
line("端到端", e2eSamples)

print("")
print("volatile=\(counters.partials) final=\(counters.finals) 跳过=\(counters.skipped) 翻译错误=\(counters.translateErrors)")

let report: [String: Any] = [
    "locale": localeID,
    "target": targetID,
    "strategy": useLowLatency ? "lowLatency" : "highFidelity",
    "pairStatus": "\(pairStatus)",
    "rows": rows.count,
    "volatileUpdates": counters.partials,
    "finalResults": counters.finals,
    "skippedByGate": counters.skipped,
    "translateErrors": counters.translateErrors,
    "asr": [
        "p50": (percentile(asrSamples, 0.5) ?? -1) * 1000,
        "p95": (percentile(asrSamples, 0.95) ?? -1) * 1000,
        "max": (asrSamples.max() ?? -1) * 1000
    ],
    "mt": [
        "p50": (percentile(mtSamples, 0.5) ?? -1) * 1000,
        "p95": (percentile(mtSamples, 0.95) ?? -1) * 1000,
        "max": (mtSamples.max() ?? -1) * 1000
    ],
    "e2e": [
        "p50": (percentile(e2eSamples, 0.5) ?? -1) * 1000,
        "p95": (percentile(e2eSamples, 0.95) ?? -1) * 1000,
        "max": (e2eSamples.max() ?? -1) * 1000
    ],
    "pairs": rows.map {
        [
            "kind": $0.kind,
            "source": $0.source,
            "target": $0.target,
            "asrMs": $0.asrLatency * 1000,
            "mtMs": $0.mtLatency * 1000,
            "e2eMs": $0.e2e * 1000
        ] as [String: Any]
    }
]

if let data = try? JSONSerialization.data(withJSONObject: report,
                                          options: [.prettyPrinted, .sortedKeys]) {
    let path = "/tmp/rtcap_\(localeID)_\(targetID).json"
    try? data.write(to: URL(fileURLWithPath: path))
    print("报告: \(path)")
}

exit(0)
