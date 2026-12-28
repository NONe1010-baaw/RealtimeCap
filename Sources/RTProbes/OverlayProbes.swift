import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI

@MainActor
extension ProbeHost {

    // MARK: 浮层过渡验收探针（RTCAP_ANIMPROBE，2026-12-27 第三版：原地交叉淡化）

    private func emitAnimPhase(_ name: String) {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        trace("animprobe: phase=\(name) t=\(ms) window=\(overlay.windowNumber)")
    }


    /// 2026-12-27 第三版「原地交叉淡化」过渡验收探针（RTCAP_ANIMPROBE=YES）。
    ///
    /// 分阶段驱动：旧配置兼容 → 首次显示（只淡入）→ 同句增长 / 变灰（原地换字、无过渡）
    /// → 换句（新块原地 0→1，老块原地 1→0，同时同长 0.30s）→ 快速连续换句（0.1s × 3，最多两块）
    /// → 清屏（当前块 + 正在淡出的老块一起淡出）→ 直接切换（无过渡、不保留老块）
    /// → 预览浮层（只淡入 / 只淡出）。
    /// 每阶段打 `animprobe: phase=<名> t=<毫秒> window=<窗口号>`；浮层逐帧打
    /// `animprobe: f= t= kind= blocks= cur{a= r= tb= ov= n=} old{...} oldphase= rem=`；
    /// 另有 `oldconf` / `old-remove` / `ev blockWillBeReplaced` / `ev reconcile` 事件行。
    /// 外部脚本用 `screencapture -l <窗口号>` 以 ≥10 帧/秒抓帧，配合日志逐帧核对。
    ///
    /// 走的是正式路径（直接改 currentSource/currentTarget、pushCurrentUp、clearOnScreen、previewOverlay），
    /// 不另写一套假布局。
    public func runAnimProbe() {
        Task { @MainActor in
            animProbeActive = true
            defer { animProbeActive = false }
            let orig = styleStore.style
            var st = orig
            st.transition.mode = .fade
            st.transition.duration = 0.30
            st.hold.mode = .fixed
            st.hold.seconds = 1.6
            st.showTarget = true
            st.showSource = true
            st.size.dynamicLines = true
            st.size.maxLines = 2
            st.position.autoWidth = false
            st.position.maxWidthRatio = 0.62
            st.position.includeSystemBars = false
            st.position.anchor = .bottomCenter
            st.position.offsetX = 0.5
            st.position.offsetY = 0.4
            styleStore.style = st
            if !overlayOn { overlayOn = true }
            if !overlay.isVisible { showOverlay() }
            overlay.applyStyle(styleStore.style)
            try? await Task.sleep(nanoseconds: 300_000_000)

            // 0) 旧配置兼容：缺 oldFadeDuration → 默认 0.80；越界 → 夹到 2.00；label=交叉淡化
            do {
                let oldJSON = #"{"mode":"fade","schemaVersion":2,"duration":0.30}"#.data(using: .utf8)!
                let dec = try JSONDecoder().decode(TransitionStyle.self, from: oldJSON)
                let clampJSON = #"{"mode":"fade","oldFadeDuration":9}"#.data(using: .utf8)!
                let clamped = try JSONDecoder().decode(TransitionStyle.self, from: clampJSON)
                trace(String(format: "animprobe: oldconf missing=%.2f clamped=%.2f label=%@",
                             dec.oldFadeDuration, clamped.oldFadeDuration, TransitionStyle.Mode.fade.label))
            } catch {
                trace("animprobe: oldconf error=\(error)")
            }

            // 1) 首句：屏上空的 → 只做淡入（原地、最终位置与尺寸），无老块
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 400_000_000)
            fullShownAt = 0
            emitAnimPhase("firstShow")
            currentSource = "First line appears at its final position."
            currentTarget = "第一句：只做淡入，不做位移或尺寸动画。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 2) 同句内增长：原地换字，框向上长（不动透明度、不产生淡入淡出）
            emitAnimPhase("sameGrow")
            currentSource = "First line appears at its final position, and then the same sentence grows much longer to wrap into two lines."
            currentTarget = "第一句：同句内文字变长、换行时，框直接换成新尺寸——底部锚点边固定不动，向上长，已有文字不跳动，不做淡入淡出。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 3) 同句内译文变灰（投机译文）→ 原地换色，不做过渡
            emitAnimPhase("sameProvisional")
            targetIsProvisional = true
            try? await Task.sleep(nanoseconds: 400_000_000)
            targetIsProvisional = false
            try? await Task.sleep(nanoseconds: 500_000_000)

            // 4) 换句（交叉淡化）：新块原地 0→1、老块原地 1→0，同时进行 0.30s，块不移动
            emitAnimPhase("nextSentence")
            pushCurrentUp()
            currentSource = "The second sentence appears in place while the first one fades out."
            currentTarget = "第二句：新块原地淡入、老块原地淡出，只变透明度，块不移动。"
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            // 5) 快速连续换句（0.1s 间隔）：始终最多两块；新句一来立刻丢弃正在淡出的老块，用当前块当新老块
            emitAnimPhase("rapid")
            pushCurrentUp()
            currentSource = "Rapid A replaces the previous block."
            currentTarget = "快速连换 A：第一下。"
            try? await Task.sleep(nanoseconds: 100_000_000)
            pushCurrentUp()
            currentSource = "Rapid B arrives before the fade finishes."
            currentTarget = "快速连换 B：第二下，上一块立刻被替换成老块。"
            try? await Task.sleep(nanoseconds: 100_000_000)
            pushCurrentUp()
            currentSource = "Rapid C is the final one."
            currentTarget = "快速连换 C：第三下，最后停在第二块与第三块。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 6) 清屏：新句上来 0.10s（两块都还在淡入/淡出中）就清屏 → 当前块 + 老块一起淡出
            emitAnimPhase("clear")
            pushCurrentUp()
            currentSource = "Clear test: a new sentence arrives, then the whole overlay is cleared mid-fade."
            currentTarget = "清屏测试：新句上来后还没淡完就清屏，两块一起淡出。"
            // 等新块真的开始淡入并走到 ≥0.15 再清屏（原先固定 sleep 100ms：机器负载高时 reconcile 还没跑
            // 就清了，清屏瞬间当前块 alpha=0，测不到「当前块 + 老块一起淡出」；纯探针时机，不改浮层行为）。
            let clearWaitStart = Date()
            var sawFadeIn = false
            while Date().timeIntervalSince(clearWaitStart) < 0.30 {
                let a = overlay.probeCurrentAlpha
                if !sawFadeIn, a < 0.95 { sawFadeIn = true }
                if sawFadeIn, a >= 0.15 { break }
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 7) 直接切换：没有任何淡入淡出，也不保留老块
            var cutStyle = st
            cutStyle.transition.mode = .cut
            styleStore.style = cutStyle
            emitAnimPhase("cut")
            currentSource = "Cut mode: sentence one."
            currentTarget = "直接切换：第一句。"
            try? await Task.sleep(nanoseconds: 600_000_000)
            pushCurrentUp()
            currentSource = "Cut mode: sentence two replaces it in one frame."
            currentTarget = "直接切换：第二句，同帧替换。"
            try? await Task.sleep(nanoseconds: 600_000_000)

            // 8) 切回 fade 后清屏（单块淡出）
            emitAnimPhase("restore")
            clearOnScreen()
            styleStore.style = st
            try? await Task.sleep(nanoseconds: 900_000_000)

            // 9) 预览浮层：空屏→只淡入；预览结束只淡出
            emitAnimPhase("preview")
            previewOverlay(seconds: 1.2)
            try? await Task.sleep(nanoseconds: 2_600_000_000)

            clearOnScreen()
            styleStore.style = orig
            styleStore.flush()
            try? await Task.sleep(nanoseconds: 80_000_000)
            emitAnimPhase("done")
        }
    }


    /// 「点击穿透命中区」验收探针（RTCAP_MOUSEPROBE=YES，2026-12-27）。
    ///
    /// 复现用户设置（鼠标穿透=关，要拖字幕）：画布是整块透明大窗口，只有落在字幕块上的鼠标才算命中。
    /// 这里不走合成点击（会点到用户正在用的浮层），只做两件真实的事：
    ///   1) 用浮层同一套几何问「画布空白点 / 字幕块中心点」算不算命中 → hitBlank 应为 0、hitBlock 应为 1；
    ///   2) 等 30Hz 轮询跑起来后，核对面板真实的 ignoresMouseEvents == !命中(当前鼠标位置)。
    public func runMouseProbe() {
        Task { @MainActor in
            let orig = styleStore.style
            let wasCT = clickThrough
            var st = orig
            st.position.autoWidth = false
            st.position.maxWidthRatio = 0.5
            st.position.includeSystemBars = false
            st.position.anchor = .bottomCenter
            st.position.offsetX = 0.5
            st.position.offsetY = 0.3
            styleStore.style = st
            if !overlayOn { overlayOn = true }
            if !overlay.isVisible { showOverlay() }
            clickThrough = false          // 用户的设置：要拖字幕 → 鼠标穿透关
            currentSource = "Mouse probe: click on the block to drag it."
            currentTarget = "鼠标探针：只有字幕块接收鼠标，画布空白处照常穿透。"
            targetIsProvisional = false
            try? await Task.sleep(nanoseconds: 600_000_000)

            let canvas = overlay.canvasRectForProbe
            let block = overlay.currentBlockRectForProbe ?? .zero
            let blockPt = NSPoint(x: block.midX, y: block.midY)
            // 画布左下角往里 12pt：在画布内、又离字幕块很远 → 应算空白（穿透）
            let blankPt = NSPoint(x: canvas.minX + 12, y: canvas.minY + 12)
            let hitBlock = overlay.probeMouseHits(blockPt)
            let hitBlank = overlay.probeMouseHits(blankPt)

            // 等轮询按当前鼠标位置接管一次，再核对面板真实状态
            try? await Task.sleep(nanoseconds: 250_000_000)
            let mouse = NSEvent.mouseLocation
            let mouseHit = overlay.probeMouseHits(mouse)
            let ignores = overlay.ignoresMouseEventsForProbe
            let expected = !mouseHit
            trace("mouseprobe: hitBlock=\(hitBlock ? 1 : 0) hitBlank=\(hitBlank ? 1 : 0) canvas=\(Int(canvas.width))x\(Int(canvas.height)) block=\(Int(block.width))x\(Int(block.height))")
            trace("mouseprobe: tick mouseHit=\(mouseHit ? 1 : 0) ignores=\(ignores ? 1 : 0) expected=\(expected ? 1 : 0) match=\(ignores == expected ? 1 : 0)")
            trace("mouseprobe: ct=\(clickThrough ? 1 : 0) done")

            clickThrough = wasCT
            styleStore.style = orig
            clearOnScreen()
        }
    }


    /// 「九宫格定位」验收。
    ///
    /// 位置算法是纯几何,不需要真采集;这里把 9 个锚点 × 3 个格内位置全算一遍,
    /// 由外部脚本断言:格不重叠且拼满、边列/边排能贴到边界、中心始终落在本格内。
    /// 用固定尺寸,避免断言依赖当前字号。
    public func runPositionProbe() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let full = screen.frame
        let size = CGSize(width: 800, height: 120)

        for bars in [false, true] {
            let area = bars ? full : visible
            var base = PositionStyle()
            base.includeSystemBars = bars
            for anchor in PositionStyle.Anchor.allCases {
                base.anchor = anchor
                let cell = base.cell(in: area)
                for (ox, oy) in [(0.0, 0.0), (0.5, 0.5), (1.0, 1.0)] {
                    var p = base
                    p.offsetX = ox
                    p.offsetY = oy
                    let c = p.center(for: size, in: area)
                    trace(String(format:
                        "posprobe: bars=%d anchor=%@ ox=%.2f oy=%.2f "
                        + "area=(%.1f,%.1f,%.1f,%.1f) cell=(%.1f,%.1f,%.1f,%.1f) "
                        + "center=(%.1f,%.1f) size=(%.0f,%.0f) "
                        + "visible=(%.1f,%.1f,%.1f,%.1f) full=(%.1f,%.1f,%.1f,%.1f)",
                        bars ? 1 : 0, anchor.rawValue, ox, oy,
                        area.minX, area.minY, area.width, area.height,
                        cell.minX, cell.minY, cell.width, cell.height,
                        c.x, c.y, size.width, size.height,
                        visible.minX, visible.minY, visible.width, visible.height,
                        full.minX, full.minY, full.width, full.height))
                }
            }
        }
        for bars in [false, true] {
            let area = bars ? full : visible
            var p = PositionStyle()
            p.includeSystemBars = bars
            let auto = p.maxWidth(forAreaWidth: area.width)
            p.autoWidth = false
            p.maxWidthRatio = 0.7
            let manual = p.maxWidth(forAreaWidth: area.width)
            trace(String(format: "posprobe: width bars=%d auto=%.1f manual=%.1f area=%.1f",
                        bars ? 1 : 0, auto, manual, area.width))
        }
        trace("posprobe: done")
    }
}
