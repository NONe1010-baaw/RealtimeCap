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


    /// 老句上移过渡验收探针（RTCAP_ANIMPROBE=YES）。
    ///
    /// 分阶段驱动：旧配置兼容 → 首次显示（只淡入）→ 同句增长 / 变灰（原地换字、无过渡）
    /// → 换句未读够（新块 0→1；老块一帧上移到新块正上方 8pt，保持清晰约 1.1s 后 0.8s 淡出）
    /// → 老块保持期间当前块变高（老块瞬时上让、间距仍 8pt）
    /// → 老块补翻回填（原地改字、重新补足 1.6s 再淡出）
    /// → 换句已读够（老块上移后立刻开始 0.8s 淡出，没有 hold 帧）
    /// → 快速连续换句（0.1s × 3，始终最多两块，老块一帧补到完全清晰）
    /// → 清屏（当前块 + 上方老块一起淡出）→ 直接切换（无过渡、不保留老块）
    /// → 恢复后清屏（单块淡出）→ 关保留上一句（不保留老块）→ 顶部锚点无空间（不保留老块）
    /// → 预览浮层（只淡入 / 只淡出）。
    /// 每阶段打 `animprobe: phase=<名> t=<毫秒> window=<窗口号>`；浮层逐帧打
    /// `animprobe: f= t= kind= blocks= cur{a= r= tb= ov= n=} old{...} oldphase= rem=`；
    /// 另有 `oldconf` / `old-shift` / `old-hold` / `old-fade begin` / `old-update` / `old-remove`
    /// / `ev blockWillBeReplaced` / `ev reconcile` 事件行。
    /// 外部脚本用 `screencapture -l <窗口号>` 抓帧，配合日志逐帧核对。
    ///
    /// 走的是正式路径（直接改 currentSource/currentTarget、pushCurrentUp、clearOnScreen、previewOverlay），
    /// 不另写一套假布局。
    public func runAnimProbe() {
        Task { @MainActor in
            animProbeActive = true
            // 换句会触发补念。逐帧测量时关闭朗读，避免音色加载阻塞主线程。
            let wasSpeechEnabled = speech.enabled
            speech.enabled = false
            defer {
                speech.enabled = wasSpeechEnabled
                animProbeActive = false
            }
            let orig = styleStore.style
            var st = orig
            st.transition.mode = .fade
            st.transition.duration = 0.30
            st.transition.oldFadeDuration = 0.80
            st.hold.mode = .fixed
            st.hold.seconds = 1.6
            st.hold.keepPrevious = true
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

            // 0) 旧配置兼容：缺 oldFadeDuration → 默认 0.80；越界 → 夹到 2.00；label=老句上移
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

            // 1) 首句：屏上空的 → 只做淡入（原地、最终尺寸），无老块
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

            // 4) 换句（未读够）：新块原地 0→1；老块一帧上移到新块正上方 +8pt，
            //    保持清晰（需求 1.6s，已完整显示约 0.5s → 约 1.1s）后再 0.8s 淡出
            emitAnimPhase("nextSentence")
            fullShownAt = RuntimeClock.now() - 0.50
            pushCurrentUp()
            currentSource = "The second sentence appears in place while the first one moves above it."
            currentTarget = "第二句：新块原地淡入，老块上移到上方保持清晰，读够再淡出。"
            try? await Task.sleep(nanoseconds: 400_000_000)

            // 5) 老块保持期间当前句变长撑高：老块跟着瞬时上让，间距仍 8pt、不叠字、不打断 hold
            emitAnimPhase("sameGrowOld")
            currentSource = "The second sentence grows much taller than the first version did while the previous block is still kept above it on screen, so the old block shifts upward instantly to keep the same eight-point gap without overlapping any text."
            currentTarget = "第二句：当前句变高时，上方老块跟着瞬时上让，始终保持 8pt 间距、不叠字。"
            try? await Task.sleep(nanoseconds: 250_000_000)

            // 6) 老块补翻回填：原地改字（a 仍 1），从改字这一刻重新补足 1.6s 再淡出（0.8s）
            emitAnimPhase("oldUpdate")
            previousTarget = "第一句：补翻回来的完整译文，文字长度与旧译文不同。"
            previousTargetIsProvisional = false
            // 1.6s 保持 + 0.8s 淡出 + 2.1s 余量：给截图像素验证留足「老块已移除」窗口（抗低抓帧率）
            try? await Task.sleep(nanoseconds: 4_500_000_000)

            // 7) 换句（已读够）：老块上移后立刻开始 0.8s 淡出，没有 hold 帧
            emitAnimPhase("nextRead")
            fullShownAt = RuntimeClock.now() - 5.0
            pushCurrentUp()
            currentSource = "The third sentence arrives after the previous one was read long enough."
            currentTarget = "第三句：上一句已读够，上移后立刻淡出。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 8) 快速连续换句（0.1s 间隔）：始终最多两块；新句一来立刻用当前块替换老块并一帧补到完全清晰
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

            // 9) 清屏：新句上来 0.10s 左右就清屏 → 当前块 + 上方老块一起淡出
            emitAnimPhase("clear")
            pushCurrentUp()
            currentSource = "Clear test: a new sentence arrives, then the whole overlay is cleared mid-fade."
            currentTarget = "清屏测试：新句上来后还没淡完就清屏，两块一起淡出。"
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

            // 10) 两次换句都早于读完时间，长句应比短句多停留，全程只有一块。
            var cutStyle = st
            cutStyle.transition.mode = .cut
            styleStore.style = cutStyle
            emitAnimPhase("cut")
            currentSource = "Cut mode: sentence one."
            currentTarget = "好的。"
            try? await Task.sleep(nanoseconds: 250_000_000)
            pushCurrentUp()
            currentSource = "Cut mode: sentence two replaces it in one frame."
            currentTarget = "这是更长的一段字幕，要留出更多时间读完。"
            try? await Task.sleep(nanoseconds: 850_000_000)
            pushCurrentUp()
            currentSource = "Cut mode: sentence three."
            currentTarget = "第三句。"
            try? await Task.sleep(nanoseconds: 2_000_000_000)

            // 11) 切回 fade 后清屏（单块淡出）
            emitAnimPhase("restore")
            clearOnScreen()
            styleStore.style = st
            try? await Task.sleep(nanoseconds: 900_000_000)

            // 12) 关闭「保留上一句」：换句不保留老块
            var offStyle = st
            offStyle.hold.keepPrevious = false
            styleStore.style = offStyle
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 350_000_000)
            currentSource = "Keep previous off: sentence one."
            currentTarget = "保留上一句关闭：第一句。"
            try? await Task.sleep(nanoseconds: 550_000_000)
            fullShownAt = RuntimeClock.now() - 0.20
            emitAnimPhase("keepPrevOff")
            pushCurrentUp()
            currentSource = "Keep previous off: sentence two."
            currentTarget = "保留上一句关闭：第二句，不保留老块。"
            try? await Task.sleep(nanoseconds: 750_000_000)

            // 13) 顶部锚点上方没空间：换句时不保留老块（避免叠字/出屏）
            emitAnimPhase("topNoSpace")
            styleStore.style = st
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 350_000_000)
            var topStyle = st
            topStyle.position.anchor = .topCenter
            topStyle.position.offsetX = 0.5
            topStyle.position.offsetY = 1.0
            styleStore.style = topStyle
            currentSource = "Top anchor: sentence one at the top edge."
            currentTarget = "顶部锚点：第一句贴近屏幕上边。"
            try? await Task.sleep(nanoseconds: 550_000_000)
            fullShownAt = RuntimeClock.now() - 0.20
            pushCurrentUp()
            currentSource = "Top anchor: sentence two replaces sentence one."
            currentTarget = "顶部锚点：第二句替换第一句，上方没空间就不保留老块。"
            try? await Task.sleep(nanoseconds: 750_000_000)

            styleStore.style = st
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 400_000_000)

            // 14) 只显示译文：新句尚在等译文，老块仍需上移；长过渡不能拖慢灰字预览。
            emitAnimPhase("targetOnly")
            var only = st
            only.showSource = false
            only.transition.duration = 1.0
            styleStore.style = only
            currentSource = "Previous line"
            currentTarget = "上一句译文。"
            try? await Task.sleep(nanoseconds: 400_000_000)
            fullShownAt = 0
            pushCurrentUp()
            currentSource = "Next line"
            targetIsProvisional = true
            try? await Task.sleep(nanoseconds: 250_000_000)
            currentTarget = "新句预览译文。"
            try? await Task.sleep(nanoseconds: 350_000_000)
            emitAnimPhase("visibility")
            for (src, tgt) in [(false, true), (true, false), (true, true)] {
                var flags = st
                flags.showSource = src
                flags.showTarget = tgt
                styleStore.style = flags
                try? await Task.sleep(nanoseconds: 100_000_000)
                let cur = overlay.stage.current?.lines
                let old = overlay.stage.outgoing?.lines
                let matches = cur?.source == (src ? "Next line" : "")
                    && cur?.target == (tgt ? "新句预览译文。" : "")
                    && old?.source == (src ? "Previous line" : "")
                    && old?.target == (tgt ? "上一句译文。" : "")
                trace("animprobe: visibility source=\(src) target=\(tgt) matches=\(matches)")
            }
            styleStore.style = st
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 450_000_000)

            // 15) 预览浮层：空屏→只淡入；预览结束只淡出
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
    /// 复现用户设置（鼠标穿透=关，要拖字幕）：主画布永远不接收事件，独立命中窗口只覆盖当前字幕块。
    /// 不走合成点击（会点到用户正在用的浮层），只做两件真实的事：
    ///   1) 用浮层同一套几何问「画布空白点 / 字幕块中心点」算不算命中 → hitBlank 应为 0、hitBlock 应为 1；
    ///   2) 核对命中窗口真实帧覆盖字幕块中心、不覆盖画布空白，且 ignoresMouseEvents == false。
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

            // 事件驱动命中窗口：命中窗口应只覆盖字幕块，不覆盖画布空白，且当前可接收事件。
            try? await Task.sleep(nanoseconds: 250_000_000)
            let hitRegion = overlay.hitRegionRectForProbe
            let regionCoversBlock = hitRegion?.contains(blockPt) ?? false
            let regionCoversBlank = hitRegion?.contains(blankPt) ?? true
            let ignores = overlay.ignoresMouseEventsForProbe
            let expected = false
            trace("mouseprobe: hitBlock=\(hitBlock ? 1 : 0) hitBlank=\(hitBlank ? 1 : 0) canvas=\(Int(canvas.width))x\(Int(canvas.height)) block=\(Int(block.width))x\(Int(block.height))")
            trace("mouseprobe: tick mouseHit=\(regionCoversBlock ? 1 : 0) ignores=\(ignores ? 1 : 0) expected=\(expected ? 1 : 0) match=\((regionCoversBlock && !regionCoversBlank && ignores == expected) ? 1 : 0)")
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
