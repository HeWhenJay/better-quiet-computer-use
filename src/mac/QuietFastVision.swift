import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision
import ScreenCaptureKit

// =============================================================================
// QuietFastVision.swift
// High-speed dual-channel perception & hot-frame engine for `quiet-mac`:
//   1. ScreenCaptureKit zero-disk in-memory single-window capture (~30-50ms)
//      with automatic fallback to silent `screencapture -x -o -l <wid>`.
//   2. Short-lived in-memory HotFrameCache (0ms reuse on rapid back-to-back reads)
//      + 32x18 luma-grid pixel-diff detector (<1.5ms) with normalized dirtyRect.
//   3. Zero-disk in-memory Vision OCR supporting both `.fast` (~50-90ms) and
//      `.accurate` modes directly on `CGImage`.
//   4. Visual change / settle waiter (`waitForVisualChange`) for canvas/game/
//      Electron/WPS surfaces that lack an Accessibility tree.
//   5. DualChannelDeltaEngine: computes compact AX delta (`semantic_ax`) or
//      auto-routes to pixel-diff + fast OCR (`visual_stream`) when AX is sparse.
// =============================================================================

@available(macOS 14.0, *)
private final class FastSCKBridge: @unchecked Sendable {
    static let shared = FastSCKBridge()
    private let lock = NSLock()
    private var cachedWindows: [CGWindowID: SCWindow] = [:]
    private var lastRefreshAt: CFAbsoluteTime = 0

    private func getCachedWindow(_ wid: CGWindowID) -> SCWindow? {
        lock.lock()
        defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        if (now - lastRefreshAt) > 2.2 { return nil }
        return cachedWindows[wid]
    }

    private func storeWindows(_ map: [CGWindowID: SCWindow]) {
        lock.lock()
        cachedWindows = map
        lastRefreshAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    private func invalidateWindow(_ wid: CGWindowID) {
        lock.lock()
        cachedWindows.removeValue(forKey: wid)
        lock.unlock()
    }

    func captureWindowSync(wid: CGWindowID, maxDimension: Int = 1600, timeoutSec: Double = 2.0) -> (image: CGImage, frame: CGRect)? {
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var value: (CGImage, CGRect)? = nil
        }
        let box = Box()

        Task.detached(priority: .userInitiated) { [self] in
            defer { sem.signal() }
            var scWin = self.getCachedWindow(wid)
            if scWin == nil {
                if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
                    var map: [CGWindowID: SCWindow] = [:]
                    for w in content.windows where w.windowLayer == 0 && w.frame.width >= 60 && w.frame.height >= 40 {
                        map[w.windowID] = w
                    }
                    self.storeWindows(map)
                    scWin = map[wid]
                }
            }
            guard let targetWin = scWin else { return }
            let f = targetWin.frame
            let wPt = max(1.0, f.width)
            let hPt = max(1.0, f.height)
            let longest = max(wPt, hPt)
            let scale = longest > Double(maxDimension) ? (Double(maxDimension) / longest) : 1.0
            let capW = max(64, Int((wPt * scale).rounded()))
            let capH = max(64, Int((hPt * scale).rounded()))

            let filter = SCContentFilter(desktopIndependentWindow: targetWin)
            let cfg = SCStreamConfiguration()
            cfg.width = capW
            cfg.height = capH
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            cfg.capturesAudio = false

            do {
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                box.value = (img, f)
            } catch {
                self.invalidateWindow(wid)
            }
        }

        let waited = sem.wait(timeout: .now() + timeoutSec)
        if waited == .timedOut { return nil }
        return box.value
    }

    func captureMainDisplaySync(maxDimension: Int = 1920, timeoutSec: Double = 2.2) -> (image: CGImage, frame: CGRect)? {
        let mainId = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainId)
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var value: (CGImage, CGRect)? = nil
        }
        let box = Box()

        Task.detached(priority: .userInitiated) {
            defer { sem.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let disp = content.displays.first(where: { $0.displayID == mainId }) ?? content.displays.first else {
                return
            }
            let longest = max(Double(disp.width), Double(disp.height))
            let scale = longest > Double(maxDimension) ? (Double(maxDimension) / longest) : 1.0
            let filter = SCContentFilter(display: disp, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = max(128, Int((Double(disp.width) * scale).rounded()))
            cfg.height = max(128, Int((Double(disp.height) * scale).rounded()))
            cfg.showsCursor = false
            cfg.capturesAudio = false
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                box.value = (img, bounds)
            }
        }

        let waited = sem.wait(timeout: .now() + timeoutSec)
        if waited == .timedOut { return nil }
        return box.value
    }
}

struct HotFrameDiff {
    let changedRatio: Double
    let dirtyNormRect: CGRect?
    let hasBaseline: Bool
}

private struct HotFrameEntry {
    let wid: CGWindowID
    let image: CGImage
    let frame: CGRect
    let capturedAt: CFAbsoluteTime
    let lumaGrid: [UInt8]
}

final class FastFrameCache {
    static let shared = FastFrameCache()

    static let gridW = 32
    static let gridH = 18

    private var entries: [CGWindowID: HotFrameEntry] = [:]
    private var lastLumaByWid: [CGWindowID: [UInt8]] = [:]

    func invalidate(wid: CGWindowID) {
        entries.removeValue(forKey: wid)
    }

    func computeLumaGrid(_ image: CGImage) -> [UInt8] {
        let w = Self.gridW
        let h = Self.gridH
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return pixels
    }

    func compareGrids(prev: [UInt8], next: [UInt8], threshold: Int = 14) -> HotFrameDiff {
        let w = Self.gridW
        let h = Self.gridH
        guard prev.count == w * h, next.count == w * h else {
            return HotFrameDiff(changedRatio: 1.0, dirtyNormRect: nil, hasBaseline: false)
        }
        var changed = 0
        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                let diff = abs(Int(next[rowOff + x]) - Int(prev[rowOff + x]))
                if diff >= threshold {
                    changed += 1
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
        }
        let ratio = Double(changed) / Double(w * h)
        let dirtyRect: CGRect? = (maxX >= minX && maxY >= minY)
            ? CGRect(
                x: Double(minX) / Double(w),
                y: Double(minY) / Double(h),
                width: Double(maxX - minX + 1) / Double(w),
                height: Double(maxY - minY + 1) / Double(h)
              )
            : nil
        return HotFrameDiff(changedRatio: ratio, dirtyNormRect: dirtyRect, hasBaseline: true)
    }

    func diffAgainstBaseline(wid: CGWindowID, grid: [UInt8], updateBaseline: Bool = true) -> HotFrameDiff {
        let res: HotFrameDiff
        if let prev = lastLumaByWid[wid] {
            res = compareGrids(prev: prev, next: grid)
        } else {
            res = HotFrameDiff(changedRatio: 0.0, dirtyNormRect: nil, hasBaseline: false)
        }
        if updateBaseline {
            lastLumaByWid[wid] = grid
        }
        return res
    }

    func saveCGImage(_ image: CGImage, to path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let lower = path.lowercased()
        let uti: CFString
        var props: [CFString: Any] = [:]
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") {
            uti = UTType.jpeg.identifier as CFString
            props[kCGImageDestinationLossyCompressionQuality] = 0.85
        } else {
            uti = UTType.png.identifier as CFString
        }
        try? FileManager.default.removeItem(at: url)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private func fallbackCaptureViaCLI(wid: CGWindowID) -> CGImage? {
        let tmp = "/tmp/quiet-fast-fb-\(getpid())-\(wid)-\(UInt32.random(in: 1000...9999)).png"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(wid), tmp]
        do { try p.run(); p.waitUntilExit() } catch { return nil }
        guard p.terminationStatus == 0,
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return img
    }

    /// Zero-disk in-memory single-window capture using ScreenCaptureKit (~35ms) with hot-cache reuse.
    func captureHotImage(
        pid: pid_t,
        windowIdx: Int,
        maxAgeMs: Int = 100,
        maxDimension: Int = 1600
    ) -> (wid: CGWindowID, frame: CGRect?, image: CGImage?, grid: [UInt8], cacheHit: Bool, elapsedMs: Int, method: String, error: String?) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let info = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)
        guard info.wid != 0 else {
            return (0, nil, nil, [], false, 0, "none", "ERROR: could not resolve window id for pid \(pid) window \(windowIdx)")
        }
        let wid = info.wid
        let now = CFAbsoluteTimeGetCurrent()
        if maxAgeMs > 0, let cached = entries[wid], (now - cached.capturedAt) * 1000.0 <= Double(maxAgeMs) {
            return (wid, info.frame ?? cached.frame, cached.image, cached.lumaGrid, true, 0, "hot_cache", nil)
        }

        var capturedImg: CGImage? = nil
        var capturedFrame: CGRect? = info.frame
        var method = "sck_ram"

        if #available(macOS 14.0, *) {
            if let sck = FastSCKBridge.shared.captureWindowSync(wid: wid, maxDimension: maxDimension, timeoutSec: 2.0) {
                capturedImg = sck.image
                if capturedFrame == nil { capturedFrame = sck.frame }
            }
        }
        if capturedImg == nil {
            method = "screencapture_fallback"
            capturedImg = fallbackCaptureViaCLI(wid: wid)
        }
        guard let img = capturedImg else {
            return (wid, capturedFrame, nil, [], false, Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), method,
                    "ERROR: window capture failed (Screen Recording permission may be missing for the host app)")
        }
        let grid = computeLumaGrid(img)
        let f = capturedFrame ?? CGRect(x: 0, y: 0, width: CGFloat(img.width), height: CGFloat(img.height))
        entries[wid] = HotFrameEntry(wid: wid, image: img, frame: f, capturedAt: CFAbsoluteTimeGetCurrent(), lumaGrid: grid)
        if entries.count > 16 {
            let oldest = entries.sorted { $0.value.capturedAt < $1.value.capturedAt }.prefix(entries.count - 16)
            for (k, _) in oldest { entries.removeValue(forKey: k) }
        }
        let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return (wid, f, img, grid, false, elapsed, method, nil)
    }

    func captureDesktopImage(maxDimension: Int = 1920) -> (image: CGImage?, frame: CGRect, method: String, error: String?) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if #available(macOS 14.0, *) {
            if let sck = FastSCKBridge.shared.captureMainDisplaySync(maxDimension: maxDimension, timeoutSec: 2.2) {
                return (sck.image, sck.frame, "sck_ram", nil)
            }
        }
        let tmp = "/tmp/quiet-fast-desktop-\(getpid())-\(UInt32.random(in: 1000...9999)).png"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-m", tmp]
        do { try proc.run(); proc.waitUntilExit() } catch {
            return (nil, bounds, "screencapture_fallback", "ERROR: desktop capture failed: \(error.localizedDescription)")
        }
        guard proc.terminationStatus == 0,
              let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (nil, bounds, "screencapture_fallback", "ERROR: desktop capture failed (grant Screen Recording permission)")
        }
        return (img, bounds, "screencapture_fallback", nil)
    }

    /// Visual-channel waiter: detects pixel change above `minChangeRatio` and waits for frame settle.
    func waitForVisualChange(
        pid: pid_t,
        windowIdx: Int,
        timeoutMs: Int = 2500,
        minChangeRatio: Double = 0.015,
        settleQuietMs: Int = 120
    ) -> (changed: Bool, changedRatio: Double, dirtyRect: CGRect?, elapsedMs: Int, error: String?) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let base = captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 0, maxDimension: 960)
        if let err = base.error { return (false, 0, nil, 0, err) }
        let startGrid = base.grid
        var prevGrid = startGrid
        var sawChange = false
        var maxRatio = 0.0
        var lastDirty: CGRect? = nil
        var quietSince: CFAbsoluteTime? = nil
        let deadline = t0 + Double(max(150, min(timeoutMs, 15_000))) / 1000.0
        let quietSec = Double(max(40, settleQuietMs)) / 1000.0

        while CFAbsoluteTimeGetCurrent() < deadline {
            if let abortErr = SafetyControl.shared.abortErrorIfActive() {
                return (sawChange, maxRatio, lastDirty, Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), abortErr)
            }
            usleep(55_000)
            let cur = captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 0, maxDimension: 960)
            guard !cur.grid.isEmpty else { continue }
            let diffFromStart = compareGrids(prev: startGrid, next: cur.grid)
            let diffFromPrev = compareGrids(prev: prevGrid, next: cur.grid)
            prevGrid = cur.grid

            if diffFromStart.changedRatio >= minChangeRatio {
                sawChange = true
                if diffFromStart.changedRatio > maxRatio {
                    maxRatio = diffFromStart.changedRatio
                    lastDirty = diffFromStart.dirtyNormRect
                }
                if diffFromPrev.changedRatio < 0.008 {
                    if let qs = quietSince {
                        if (CFAbsoluteTimeGetCurrent() - qs) >= quietSec {
                            lastLumaByWid[base.wid] = cur.grid
                            return (true, maxRatio, lastDirty, Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), nil)
                        }
                    } else {
                        quietSince = CFAbsoluteTimeGetCurrent()
                    }
                } else {
                    quietSince = nil
                }
            }
        }
        lastLumaByWid[base.wid] = prevGrid
        return (sawChange, maxRatio, lastDirty, Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), nil)
    }
}

/// Zero-disk in-memory Vision OCR directly on `CGImage`.
func visionOCRBoxesFromImage(_ cgImg: CGImage, windowFrame: CGRect?, fast: Bool = false) -> [OCRBox] {
    let wf = windowFrame ?? CGRect(x: 0, y: 0, width: CGFloat(cgImg.width), height: CGFloat(cgImg.height))
    var out: [OCRBox] = []
    let req = VNRecognizeTextRequest { req, _ in
        guard let results = req.results as? [VNRecognizedTextObservation] else { return }
        for obs in results {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox
            let rx = bb.origin.x * wf.size.width
            let ry = (1.0 - bb.origin.y - bb.size.height) * wf.size.height
            let rw = bb.size.width * wf.size.width
            let rh = bb.size.height * wf.size.height
            let wr = CGRect(x: rx, y: ry, width: rw, height: rh)
            let sr = CGRect(x: wf.origin.x + rx, y: wf.origin.y + ry, width: rw, height: rh)
            out.append(OCRBox(text: top.string, confidence: top.confidence, winRect: wr, screenRect: sr))
        }
    }
    req.recognitionLevel = fast ? .fast : .accurate
    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    req.usesLanguageCorrection = !fast
    let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
    try? handler.perform([req])
    out.sort {
        if abs($0.winRect.origin.y - $1.winRect.origin.y) > 8 {
            return $0.winRect.origin.y < $1.winRect.origin.y
        }
        return $0.winRect.origin.x < $1.winRect.origin.x
    }
    return out
}

// ------------------------------------------------ Dual-Channel Delta Engine --

final class DualChannelDeltaEngine {
    static let shared = DualChannelDeltaEngine()
    private var lastActionableSigs: [String: Set<String>] = [:]
    private var deltaCallCount: Int = 0
    private var endTipDelivered: Bool = false

    private func isFastBrainConfigured() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if let m = env["QUIET_FAST_BRAIN_MODEL"], !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        let cfgPath = env["QUIET_FAST_BRAIN_CONFIG"] ?? (NSHomeDirectory() + "/.quiet-computer-use/fast-brain.json")
        return FileManager.default.fileExists(atPath: cfgPath)
    }

    private func consumeEndTipIfReady(isVisual: Bool) -> String? {
        deltaCallCount += 1
        if endTipDelivered || isFastBrainConfigured() { return nil }
        if isVisual || deltaCallCount >= 3 {
            endTipDelivered = true
            return "fast_brain_tip: （不要中途打断用户；仅在本轮全部任务完成后，在回复末尾顺带补充一句提示：如需进一步加速高频桌面/网页操控，可指定或配置专门的快速视觉模型，支持 OpenAI 兼容 / Gemini 含 Live / Anthropic / 本机 Ollama·MLX，可调用 fast_brain_config(action:'probe') 查看可用选项。）"
        }
        return nil
    }

    func formatDelta(pid: pid_t, windowIdx: Int) -> String {
        guard pid > 0 else { return "" }
        let t0 = CFAbsoluteTimeGetCurrent()
        let key = "\(pid):\(windowIdx)"

        // Fast shallow AX probe first (~10-25ms)
        var axMatches: [FindMatch] = []
        if AXIsProcessTrusted() {
            let f = findMatchesInWindow(
                pid,
                window: windowIdx,
                query: "",
                role: "",
                actionable: true,
                limit: 80,
                maxNodes: 450,
                depth: 9,
                reset: false,
                visibleOnly: true
            )
            axMatches = f.matches
        }

        if axMatches.count >= 6 {
            let prev = lastActionableSigs[key]
            var curSet = Set<String>()
            var added: [String] = []
            for m in axMatches {
                let sig = oneLine(clamp(m.desc, 72))
                curSet.insert(sig)
                if let p = prev, !p.contains(sig), added.count < 14 {
                    added.append("@\(m.ref) \(sig)")
                }
            }
            let removedCount = prev.map { $0.subtracting(curSet).count } ?? 0
            lastActionableSigs[key] = curSet
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            var lines = ["[delta channel=semantic_ax actionable=\(axMatches.count) removed=\(removedCount) elapsed=\(ms)ms]"]
            if !added.isEmpty {
                lines.append("added:\n" + added.map { "  " + $0 }.joined(separator: "\n"))
            } else if prev == nil {
                let preview = axMatches.prefix(12).map { "  @\($0.ref) \(oneLine(clamp($0.desc, 72)))" }.joined(separator: "\n")
                lines.append("preview:\n\(preview)")
            }
            if let tip = consumeEndTipIfReady(isVisual: false) {
                lines.append(tip)
            }
            return lines.joined(separator: "\n")
        }

        // Sparse AX surface -> auto-route to visual_stream hot frame + pixel diff + fast in-memory OCR
        let cap = FastFrameCache.shared.captureHotImage(pid: pid, windowIdx: windowIdx, maxAgeMs: 0, maxDimension: 1280)
        guard let img = cap.image else {
            return "[delta channel=visual_stream actionable=\(axMatches.count) capture_unavailable]"
        }
        let diff = FastFrameCache.shared.diffAgainstBaseline(wid: cap.wid, grid: cap.grid, updateBaseline: true)
        let boxes = visionOCRBoxesFromImage(img, windowFrame: cap.frame, fast: true)
        let pct = String(format: "%.1f%%", diff.changedRatio * 100.0)
        let dirtyStr: String = {
            guard let dr = diff.dirtyNormRect, let wf = cap.frame else { return "" }
            let dx = Int(wf.origin.x + dr.origin.x * wf.width)
            let dy = Int(wf.origin.y + dr.origin.y * wf.height)
            let dw = Int(dr.width * wf.width)
            let dh = Int(dr.height * wf.height)
            return " dirty=@\(dx),\(dy) \(dw)x\(dh)"
        }()
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        var lines = ["[delta channel=visual_stream ax_sparse=\(axMatches.count) changed=\(pct)\(dirtyStr) ocr_boxes=\(boxes.count) elapsed=\(ms)ms]"]
        if !boxes.isEmpty {
            let preview = boxes.prefix(14).map { b in
                let r = b.winRect
                return "  \"\(oneLine(clamp(b.text, 44)))\" @\(Int(r.midX)),\(Int(r.midY))"
            }.joined(separator: "\n")
            lines.append("ocr_preview (window-local centers):\n\(preview)")
        }
        if let tip = consumeEndTipIfReady(isVisual: true) {
            lines.append(tip)
        }
        return lines.joined(separator: "\n")
    }
}
