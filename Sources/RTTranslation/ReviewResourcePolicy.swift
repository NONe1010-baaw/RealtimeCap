import Foundation
import Darwin
import RTModel

/// 复核模型资源保护（2026-12-30 阶段四）：
/// 设置页显示复核模型当前内存占用/系统可用内存；当低内存、低电量、低电量模式或 ≤8GB 小内存机器时，
/// 自动把 4B 复核降为同风格（官方→官方 0.8B / 无审查→无审查 0.8B）的 0.8B 复核，避免 16GB M2 上
/// 4B 复核 + ASR + 翻译一起把内存打满、swap 暴涨拖死识别与翻译。
public struct ReviewResourceSnapshot: Equatable, Sendable {
    public let totalMemoryBytes: UInt64
    public let availableMemoryBytes: UInt64
    public let lowPowerModeEnabled: Bool
    public let onBattery: Bool
    public let batteryPercent: Int?

    public init(totalMemoryBytes: UInt64, availableMemoryBytes: UInt64,
                lowPowerModeEnabled: Bool, onBattery: Bool, batteryPercent: Int?) {
        self.totalMemoryBytes = totalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.onBattery = onBattery
        self.batteryPercent = batteryPercent
    }

    public var totalGB: Double { Double(totalMemoryBytes) / 1_073_741_824.0 }
    public var availableGB: Double { Double(availableMemoryBytes) / 1_073_741_824.0 }
}

public struct EffectiveReviewTarget: Equatable, Sendable {
    public let base: ReviewModelTarget
    public let target: ReviewModelTarget
    /// 实际发生降级时，原 4B 模型
    public let downgradedFrom: TranslateTransformerModel?
    /// 实际发生降级的原因
    public let downgradeReason: String?
    /// 资源触发降级、但对应 0.8B 模型未安装，无法自动降级时的原因
    public let unavailableReason: String?

    public var didDowngrade: Bool { downgradedFrom != nil }
}

public enum ReviewResourcePolicy {

    /// 可用内存低于 1.5GB 视为低内存（4B 复核常驻约 2.8GB，继续拉 4B 会触发大量 swap）。
    public static let lowAvailableMemoryBytes: UInt64 = 1_500_000_000
    /// ≤8GB 统一机（MacBook Air M1 8GB 等）不启用 4B 复核，固定降 0.8B。
    public static let smallMachineMemoryBytes: UInt64 = 8 * 1_073_741_824
    /// 电池模式下低于等于 20% 视为低电量。
    public static let lowBatteryPercent = 20

    /// 从 Mach VM 统计取总内存与可用内存（free + inactive + speculative，可回收口径）。
    public static func memoryBytes() -> (total: UInt64, available: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intp in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intp, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (total, 0) }
        let page = UInt64(vm_kernel_page_size)
        let free = UInt64(stats.free_count)
        let inactive = UInt64(stats.inactive_count)
        let speculative = UInt64(stats.speculative_count)
        return (total, (free + inactive + speculative) * page)
    }

    /// 解析 `pmset -g batt` 输出（单独拆成纯函数便于单测）。
    /// 例：`Now drawing from 'Battery Power'` + `-InternalBattery-0 (id=...) 15%; discharging ...`
    public static func parsePMSet(_ output: String) -> (onBattery: Bool, percent: Int?) {
        let onBattery = output.contains("'Battery Power'")
        var percent: Int?
        if let r = output.range(of: #"\b(\d{1,3})%"#, options: .regularExpression) {
            percent = Int(output[r].dropLast())
        }
        return (onBattery, percent)
    }

    public static func snapshot() -> ReviewResourceSnapshot {
        let mem = memoryBytes()
        let pmset = runPMSet()
        let parsed = parsePMSet(pmset)
        return ReviewResourceSnapshot(totalMemoryBytes: mem.total,
                                      availableMemoryBytes: mem.available,
                                      lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                      onBattery: parsed.onBattery,
                                      batteryPercent: parsed.percent)
    }

    private static func runPMSet() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "batt"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static let cacheLock = NSLock()
    private static var cache: (snapshot: ReviewResourceSnapshot, at: Date)?

    /// 带 2 秒缓存的快照（复核调用与设置页 5s 轮询共用，避免频繁 spawn pmset）。
    public static func cachedSnapshot(forceRefresh: Bool = false, maxAge: TimeInterval = 2.0) -> ReviewResourceSnapshot {
        cacheLock.lock()
        if !forceRefresh, let c = cache, Date().timeIntervalSince(c.at) < maxAge {
            cacheLock.unlock()
            return c.snapshot
        }
        cacheLock.unlock()
        let s = snapshot()
        cacheLock.lock()
        cache = (s, Date())
        cacheLock.unlock()
        return s
    }

    /// 触发自动降 0.8B 的原因列表（空 = 资源充足，继续用 4B）。
    public static func downgradeReasons(for s: ReviewResourceSnapshot) -> [String] {
        var out: [String] = []
        if s.totalMemoryBytes > 0, s.totalMemoryBytes <= smallMachineMemoryBytes {
            out.append(String(format: "物理内存 %.0fGB", s.totalGB))
        }
        if s.availableMemoryBytes > 0, s.availableMemoryBytes < lowAvailableMemoryBytes {
            out.append(String(format: "可用内存 %.1fGB", s.availableGB))
        }
        if s.lowPowerModeEnabled { out.append("系统低电量模式") }
        if s.onBattery, let p = s.batteryPercent, p <= lowBatteryPercent {
            out.append("电池电量 \(p)%")
        }
        return out
    }

    public static func downgradeReason(for s: ReviewResourceSnapshot) -> String? {
        let r = downgradeReasons(for: s)
        return r.isEmpty ? nil : r.joined(separator: "、")
    }

    /// 4B → 同风格 0.8B：官方 4B → 官方 0.8B；无审查 4B → 无审查 0.8B；其余原样返回。
    public static func downgradedModel(for model: TranslateTransformerModel) -> TranslateTransformerModel {
        switch model {
        case .qwen3_4b_official: return .qwen3_0_8b
        case .qwen3_4b: return .qwen3_0_8b_uncensored
        default: return model
        }
    }

    public static func effectiveTarget(base: ReviewModelTarget,
                                       translationModel: TranslateTransformerModel,
                                       snapshot: ReviewResourceSnapshot,
                                       isInstalled: (TranslateTransformerModel) -> Bool = { LocalLLMTranslator.modelInstalled($0) }) -> EffectiveReviewTarget {
        let isBig = base.model == .qwen3_4b || base.model == .qwen3_4b_official
        guard isBig, let reason = downgradeReason(for: snapshot) else {
            return EffectiveReviewTarget(base: base, target: base, downgradedFrom: nil,
                                         downgradeReason: nil, unavailableReason: nil)
        }
        let small = downgradedModel(for: base.model)
        guard isInstalled(small) else {
            return EffectiveReviewTarget(base: base, target: base, downgradedFrom: nil,
                                         downgradeReason: nil,
                                         unavailableReason: "\(reason)；对应 0.8B 模型 \(small.label) 未安装，暂无法自动降级")
        }
        let target = ReviewModelTarget(preference: base.preference, model: small,
                                       isInstalled: true,
                                       sharesTranslationServer: small == translationModel)
        return EffectiveReviewTarget(base: base, target: target, downgradedFrom: base.model,
                                     downgradeReason: reason, unavailableReason: nil)
    }
}
