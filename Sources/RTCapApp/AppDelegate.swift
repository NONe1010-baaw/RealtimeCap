import AppKit
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI
import RTProbes

/// 去掉 App 菜单里的「服务」子菜单。
///
/// SwiftUI 会给每个 macOS App 装上系统默认菜单,其中「服务」对普通用户只有一个
/// 「没有服务可应用」和一个「服务设置…」—— 对看剧字幕这种单一用途的工具,
/// 这两项永远是灰的,留着只是噪音。要移除必须在 AppKit 层动手:
/// SwiftUI 的 Commands 只能往后追加,删不掉系统预置项。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []
    private var isTerminatingFromSignal = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 兜底：App 内有往子进程 stdin 写音频的管道（本地识别桥），对端退出后继续写会发 SIGPIPE，
        // 默认处置是直接杀进程（2026-12-27 实测崩过）。忽略之，写失败由写入方 catch 成错误。
        signal(SIGPIPE, SIG_IGN)
        installTerminationSignalHandlers()
        // P1-1：启动先清掉上次异常退出（SIGKILL/崩溃）遗留的本应用 llama-server ledger 精确匹配项。
        let keys: [Int: String] = [
            8088: LocalLLMTranslator.key(for: .qwen3_0_8b),
            8089: LocalLLMTranslator.key(for: .qwen3_4b),
            8090: LocalLLMTranslator.key(for: .qwen3_4b_official),
            8091: LocalLLMTranslator.key(for: .qwen3_0_8b_uncensored),
        ]
        let cleaned = LlamaServerSupervisor.cleanupStaleLedger(reason: "应用启动清理上次遗留", currentKeys: keys)
        if cleaned > 0 { Log.write("llm: 启动清理遗留 llama-server \(cleaned) 个") }
        removeServicesMenu()
        applyDefaultWindowSizeOnce()
    }

    /// SIGTERM/SIGINT 不再让进程直接死掉（否则 applicationWillTerminate 不执行、llama-server 变孤儿）：
    /// 忽略默认处置并转成 NSApp.terminate，让正常退出清理路径执行（防重入）。
    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                guard let self, !self.isTerminatingFromSignal else { return }
                self.isTerminatingFromSignal = true
                Log.write("app: 收到终止信号 \(sig)，走正常退出清理")
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    /// 主窗口默认 1080×720（最小 920×600）。
    ///
    /// `.defaultSize` 只在窗口第一次被创建时生效,之后由系统的窗口恢复机制接管;
    /// 实测升级后仍是旧的 880×640。所以这里做一次显式迁移,并记住已经迁过 ——
    /// 用户后来自己拉过的尺寸不会被每次启动重置。
    private func applyDefaultWindowSizeOnce() {
        let key = "didInitWindowSizeV3"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard let w = NSApp.windows.first(where: { $0.title == "实时翻译" }) else { return }
            guard let screen = w.screen ?? NSScreen.main else { return }
            let visible = screen.visibleFrame
            var f = w.frame
            let old = f.size
            f.size = NSSize(width: 1080, height: 720)
            f.size.width = min(f.size.width, visible.width)
            f.size.height = min(f.size.height, visible.height)
            f.origin.x += (old.width - f.size.width) / 2
            f.origin.y += (old.height - f.size.height) / 2
            f.origin.x = min(max(f.origin.x, visible.minX), visible.maxX - f.size.width)
            f.origin.y = min(max(f.origin.y, visible.minY), visible.maxY - f.size.height)
            w.setFrame(f, display: true)
            UserDefaults.standard.set(true, forKey: key)
            Log.write(String(format: "window: 主窗口迁移为 %.0fx%.0f", f.size.width, f.size.height))
        }
    }

    /// 样式是防抖写盘的(拖滑块时每 400ms 才落一次),
    /// 所以退出时必须强制 flush 一次,否则最后一次调整可能丢。
    func applicationWillTerminate(_ notification: Notification) {
        // 退出时停掉本应用拉起的全部 llama-server（外部 8088 不在 spawned 表，绝不误杀）。
        LocalLLMTranslator.shutdownAllSpawnedServers(reason: "应用退出")
        MainActor.assumeIsolated {
            let model = AppModel.shared
            model.styleStore.flush()
            // 退出时收尾采集与会议：停源、写停止标记、关 WAV（放在删临时流水之前）
            if model.isRunning { model.pipeline.session.stop(reason: "应用退出") }
        }
        // 字幕流水只属于本次会话:正常退出就删掉,和"关闭后不保留"对齐。
        SubtitleLog.shared.endSession()
    }

    /// SwiftUI 在某些状态变化后会重建菜单,每次激活都再确认一次(幂等、开销可忽略)。
    func applicationDidBecomeActive(_ notification: Notification) {
        removeServicesMenu()
    }

    private func removeServicesMenu() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }

        // 用身份匹配而不是标题匹配:标题会随系统语言变化(服务 / Services)
        let services = NSApp.servicesMenu
        var removed = false
        for item in appMenu.items {
            let isServices = (services != nil && item.submenu === services)
                || item.title == "服务" || item.title == "Services"
            guard isServices else { continue }
            if let idx = appMenu.items.firstIndex(of: item) {
                appMenu.removeItem(at: idx)
                removed = true
            }
            break
        }
        guard removed else { return }
        NSApp.servicesMenu = nil
        // 删掉后避免留下连续分隔线或结尾分隔线
        var seenSeparator = true
        var i = 0
        while i < appMenu.items.count {
            let item = appMenu.items[i]
            if item.isSeparatorItem {
                if seenSeparator {
                    appMenu.removeItem(at: i)
                    continue
                }
                seenSeparator = true
            } else {
                seenSeparator = false
            }
            i += 1
        }

        Log.write("menu: 应用菜单 = \(appMenu.items.map { $0.isSeparatorItem ? "---" : $0.title })")
    }
}
