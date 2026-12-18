import Foundation
import ApplicationServices
import AppKit
import CoreGraphics
import Vision

// =============================================================================
// QuietPerception.swift
// Branch: feat/mac-visual-perception
// Zero-dependency MIT-clean visual UI & icon region detector (analogous to
// cua-perception) combining:
//   1. Apple Vision OCR (text labels)
//   2. Apple Vision Contours + Rectangles + Objectness Saliency (icon/button boxes)
//   3. Accessibility actionable element bounds fusion
//   4. Non-maximum suppression (NMS) + reading-order @v1..@vN assignment
//   5. High-contrast Set-of-Mark (SoM) annotated PNG rendering
//   6. Freshness-checked capture_id registry & optional external endpoint hook
//      (QUIET_PERCEPTION_ENDPOINT) for local CoreML/OmniParser augmentation.
// =============================================================================

struct VisualRegion {
    let ref: String           // "@v1", "@v2", ...
    let index: Int            // 1, 2, ...
    let kind: String          // "text" | "icon" | "control" | "ax" | "external"
    let label: String         // OCR text / AX title / external class label / "(icon)"
    let confidence: Double
    let localRect: CGRect     // Top-left relative to window/image points
    let screenRect: CGRect    // Quartz global screen coordinates
    let pid: pid_t
    let wid: CGWindowID
    let windowFrame: CGRect
    let axRef: String?        // Optional matched @aN ref
    let captureId: String
}

final class VisualRegionStore {
    static let shared = VisualRegionStore()

    private var regionsByRef: [String: VisualRegion] = [:]
    private var captureCreatedAt: [String: Date] = [:]
    private var captureSeq: Int = 0
    private var lastCaptureId: String = ""

    func mintCaptureId() -> String {
        captureSeq += 1
        let cid = "vcap_\(Int(Date().timeIntervalSince1970))_\(captureSeq)"
        captureCreatedAt[cid] = Date()
        lastCaptureId = cid
        // Keep bounded history
        if captureCreatedAt.count > 40 {
            let sorted = captureCreatedAt.sorted { $0.value < $1.value }
            for (k, _) in sorted.prefix(captureCreatedAt.count - 40) {
                captureCreatedAt.removeValue(forKey: k)
            }
        }
        return cid
    }

    func replaceRegions(_ list: [VisualRegion]) {
        regionsByRef.removeAll(keepingCapacity: true)
        for r in list {
            regionsByRef[r.ref] = r
            regionsByRef["v\(r.index)"] = r
        }
    }

    func resolve(_ rawRef: String) -> VisualRegion? {
        let key = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = regionsByRef[key] { return r }
        let stripped = key.hasPrefix("@") ? String(key.dropFirst()) : key
        return regionsByRef[stripped] ?? regionsByRef["@\(stripped)"]
    }

    func validateCaptureFreshness(_ captureId: String, maxAgeSeconds: TimeInterval = 45.0) -> String? {
        guard !captureId.isEmpty else { return nil }
        guard let created = captureCreatedAt[captureId] else {
            return "ERROR: unknown capture_id '\(captureId)' — re-run `perceive` first"
        }
        let age = Date().timeIntervalSince(created)
        if age > maxAgeSeconds {
            return "ERROR: stale capture_id '\(captureId)' (age \(String(format: "%.1f", age))s > \(Int(maxAgeSeconds))s) — re-run `perceive` before acting"
        }
        return nil
    }
}

private struct RawVisualCandidate {
    let kind: String
    let label: String
    let confidence: Double
    let localRect: CGRect   // Top-left window-point coords
    let priority: Int       // Higher wins during NMS merge
    let axRef: String?
}

private func rectIoU(_ a: CGRect, _ b: CGRect) -> Double {
    let inter = a.intersection(b)
    if inter.isNull || inter.width <= 0 || inter.height <= 0 { return 0 }
    let interArea = Double(inter.width * inter.height)
    let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
    return unionArea > 0 ? (interArea / unionArea) : 0
}

private func rectContainsRatio(_ outer: CGRect, _ inner: CGRect) -> Double {
    let inter = outer.intersection(inner)
    if inter.isNull || inter.width <= 0 || inter.height <= 0 { return 0 }
    let innerArea = Double(inner.width * inner.height)
    return innerArea > 0 ? Double(inter.width * inter.height) / innerArea : 0
}

private func visionNormToLocalTopLeft(_ norm: CGRect, winSize: CGSize) -> CGRect {
    let x = norm.origin.x * winSize.width
    let y = (1.0 - norm.origin.y - norm.size.height) * winSize.height
    let w = norm.size.width * winSize.width
    let h = norm.size.height * winSize.height
    return CGRect(x: x, y: y, width: w, height: h)
}

/// Extract text, icon contours, button rectangles, and salient visual objects
/// directly using zero-dependency macOS Vision frameworks.
private func detectNativeVisualCandidates(
    cgImg: CGImage,
    winFrame: CGRect,
    includeIcons: Bool,
    fast: Bool = false
) -> [RawVisualCandidate] {
    let winSize = winFrame.size
    var out: [RawVisualCandidate] = []
    let minDim: CGFloat = 10.0
    let maxW = winSize.width * 0.85
    let maxH = winSize.height * 0.75

    // 1. Vision OCR text regions (in-memory CGImage, zero disk round-trip)
    let textReq = VNRecognizeTextRequest()
    textReq.recognitionLevel = fast ? .fast : .accurate
    textReq.usesLanguageCorrection = false
    textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

    var requests: [VNRequest] = [textReq]

    // 2. Icon/button visual detectors (zero external model dependency)
    let rectReq = VNDetectRectanglesRequest()
    let contourReq = VNDetectContoursRequest()
    let saliencyReq = VNGenerateObjectnessBasedSaliencyImageRequest()

    let runHeavyIcons = includeIcons && !fast
    if includeIcons {
        rectReq.maximumObservations = fast ? 24 : 48
        rectReq.minimumConfidence = 0.45
        rectReq.minimumAspectRatio = 0.12
        rectReq.maximumAspectRatio = 1.0
        rectReq.minimumSize = 0.012
        requests.append(rectReq)
    }
    if runHeavyIcons {
        contourReq.contrastAdjustment = 1.8
        contourReq.detectsDarkOnLight = true
        contourReq.maximumImageDimension = 960
        requests.append(contourReq)

        requests.append(saliencyReq)
    }

    let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
    try? handler.perform(requests)

    // Collect OCR boxes (priority 3)
    if let obsList = textReq.results {
        for obs in obsList {
            guard let top = obs.topCandidates(1).first else { continue }
            let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !txt.isEmpty else { continue }
            let r = visionNormToLocalTopLeft(obs.boundingBox, winSize: winSize)
            guard r.width >= 6 && r.height >= 6 else { continue }
            out.append(RawVisualCandidate(
                kind: "text",
                label: txt,
                confidence: Double(top.confidence),
                localRect: r,
                priority: 3,
                axRef: nil
            ))
        }
    }

    if includeIcons {
        // Collect rectangle buttons/inputs/cards (priority 2)
        if let rects = rectReq.results {
            for obs in rects {
                let r = visionNormToLocalTopLeft(obs.boundingBox, winSize: winSize)
                guard r.width >= minDim, r.height >= minDim, r.width <= maxW, r.height <= maxH else { continue }
                let isIconSized = r.width <= 72 && r.height <= 72 && max(r.width / max(r.height, 1), r.height / max(r.width, 1)) <= 2.2
                out.append(RawVisualCandidate(
                    kind: isIconSized ? "icon" : "control",
                    label: isIconSized ? "(icon)" : "(control)",
                    confidence: Double(obs.confidence),
                    localRect: r,
                    priority: 2,
                    axRef: nil
                ))
            }
        }

        // Collect icon-sized high-contrast contours (priority 2 — ideal for toolbar/glyph icons)
        if let contourObs = contourReq.results?.first {
            let topCount = min(contourObs.topLevelContourCount, 240)
            for idx in 0..<topCount {
                guard let c = try? contourObs.contour(at: idx) else { continue }
                let bb = c.normalizedPath.boundingBox
                let r = visionNormToLocalTopLeft(bb, winSize: winSize)
                // Focus contours specifically on small/medium UI icon & compact button sizes (12..96pt)
                guard r.width >= 12 && r.height >= 12 && r.width <= 96 && r.height <= 96 else { continue }
                let aspect = max(r.width / r.height, r.height / r.width)
                guard aspect <= 3.5 else { continue }
                out.append(RawVisualCandidate(
                    kind: "icon",
                    label: "(icon)",
                    confidence: 0.72,
                    localRect: r,
                    priority: 2,
                    axRef: nil
                ))
            }
        }

        // Collect objectness salient items (priority 1)
        if let salObs = saliencyReq.results?.first, let objs = salObs.salientObjects {
            for obj in objs.prefix(24) {
                let r = visionNormToLocalTopLeft(obj.boundingBox, winSize: winSize)
                guard r.width >= 14 && r.height >= 14 && r.width <= maxW * 0.6 && r.height <= maxH * 0.6 else { continue }
                out.append(RawVisualCandidate(
                    kind: "icon",
                    label: "(salient)",
                    confidence: Double(obj.confidence),
                    localRect: r,
                    priority: 1,
                    axRef: nil
                ))
            }
        }
    }

    return out
}

/// Optional external OmniParser / CoreML HTTP detection endpoint hook.
/// Expects JSON response: { "regions": [ { "x": ..., "y": ..., "w": ..., "h": ..., "label": "...", "kind": "icon"|"text", "confidence": 0.9 } ] }
/// Coordinates may be normalized [0..1] (top-left) or pixels matching the image.
private func detectExternalPerceptionCandidates(
    endpoint: String,
    imagePath: String,
    winFrame: CGRect
) -> (candidates: [RawVisualCandidate], error: String?) {
    guard let url = URL(string: endpoint),
          let imgData = try? Data(contentsOf: URL(fileURLWithPath: imagePath)) else {
        return ([], "invalid endpoint or unreadable image")
    }
    var req = URLRequest(url: url, timeoutInterval: 8.0)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let payload: [String: Any] = [
        "image_path": imagePath,
        "image_base64": imgData.base64EncodedString(),
        "width": Int(winFrame.width),
        "height": Int(winFrame.height),
    ]
    req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

    let sem = DispatchSemaphore(value: 0)
    var respData: Data? = nil
    var respErr: String? = nil
    let task = URLSession.shared.dataTask(with: req) { data, _, err in
        if let err = err { respErr = err.localizedDescription }
        respData = data
        sem.signal()
    }
    task.resume()
    if sem.wait(timeout: .now() + 9.0) == .timedOut {
        task.cancel()
        return ([], "external perception endpoint timed out (9s)")
    }
    if let err = respErr { return ([], err) }
    guard let data = respData,
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let regs = obj["regions"] as? [[String: Any]] else {
        return ([], "external perception endpoint returned unexpected JSON (expected {regions:[...]})")
    }

    var out: [RawVisualCandidate] = []
    for item in regs {
        let rx = (item["x"] as? NSNumber)?.doubleValue ?? 0
        let ry = (item["y"] as? NSNumber)?.doubleValue ?? 0
        let rw = (item["w"] as? NSNumber)?.doubleValue ?? (item["width"] as? NSNumber)?.doubleValue ?? 0
        let rh = (item["h"] as? NSNumber)?.doubleValue ?? (item["height"] as? NSNumber)?.doubleValue ?? 0
        guard rw > 0 && rh > 0 else { continue }
        let normalized = (rx <= 1.0 && ry <= 1.0 && rw <= 1.0 && rh <= 1.0)
        let rect = normalized
            ? CGRect(x: rx * winFrame.width, y: ry * winFrame.height, width: rw * winFrame.width, height: rh * winFrame.height)
            : CGRect(x: rx, y: ry, width: rw, height: rh)
        let label = (item["label"] as? String) ?? "(external)"
        let kind = (item["kind"] as? String) ?? "external"
        let conf = (item["confidence"] as? NSNumber)?.doubleValue ?? 0.9
        out.append(RawVisualCandidate(kind: kind, label: label, confidence: conf, localRect: rect, priority: 4, axRef: nil))
    }
    return (out, nil)
}

/// Collect bounded actionable AX elements inside the window for hybrid AX + Vision fusion.
private func collectAXVisualCandidates(pid: pid_t, windowIdx: Int, winFrame: CGRect, maxNodes: Int = 400) -> [RawVisualCandidate] {
    let appEl = axApp(pid)
    _ = ensureAppAccessibilityEnabled(pid, appEl: appEl)
    let wins = axWindows(appEl)
    guard windowIdx >= 0 && windowIdx < wins.count else { return [] }
    let winEl = wins[windowIdx]
    let wInfo = resolveWindowIdAndFrame(pid, windowIdx: windowIdx)

    var out: [RawVisualCandidate] = []
    var visited = 0

    func dfs(_ el: AXUIElement, depth: Int) {
        if visited >= maxNodes || depth > 10 { return }
        visited += 1
        let role = axString(el, kAXRoleAttribute as String) ?? ""
        let acts = axActions(el)
        let isActionable = acts.contains("AXPress") || acts.contains("AXConfirm") || acts.contains("AXShowMenu") || isValueSettable(el)
            || role == "AXButton" || role == "AXLink" || role == "AXPopUpButton" || role == "AXMenuButton"
            || role == "AXCheckBox" || role == "AXRadioButton" || role == "AXTextField" || role == "AXTextArea"
            || role == "AXTab" || role == "AXToolbarButton"

        if isActionable, let f = axFrame(el), f.width >= 8, f.height >= 8,
           f.width <= winFrame.width * 0.85, f.height <= winFrame.height * 0.75 {
            let local = CGRect(x: f.origin.x - winFrame.origin.x, y: f.origin.y - winFrame.origin.y, width: f.width, height: f.height)
            if local.maxX > 0 && local.maxY > 0 && local.minX < winFrame.width && local.minY < winFrame.height {
                let d = describe(el).text
                let label = extractPrimaryLabel(el)
                let finalLabel = label.isEmpty ? (role.isEmpty ? "(ax)" : role.replacingOccurrences(of: "AX", with: "")) : label
                let aRef = registerRef(el, desc: d, pid: pid, wid: wInfo.wid)
                out.append(RawVisualCandidate(
                    kind: "ax",
                    label: finalLabel,
                    confidence: 1.0,
                    localRect: local,
                    priority: 4,
                    axRef: aRef
                ))
            }
        }
        for c in axChildren(el) {
            if visited >= maxNodes { break }
            dfs(c, depth: depth + 1)
        }
    }

    dfs(winEl, depth: 0)
    return out
}

/// Merge overlapping boxes via priority-weighted NMS and sort in reading order.
private func fuseAndRankCandidates(
    _ raw: [RawVisualCandidate],
    maxRegions: Int
) -> [RawVisualCandidate] {
    // Sort by priority desc, confidence desc, smaller tight boxes preferred when tied
    let sorted = raw.sorted { a, b in
        if a.priority != b.priority { return a.priority > b.priority }
        if abs(a.confidence - b.confidence) > 0.05 { return a.confidence > b.confidence }
        return (a.localRect.width * a.localRect.height) < (b.localRect.width * b.localRect.height)
    }

    var kept: [RawVisualCandidate] = []
    for cand in sorted {
        var merged = false
        for (idx, ex) in kept.enumerated() {
            let iou = rectIoU(ex.localRect, cand.localRect)
            let innerInEx = rectContainsRatio(ex.localRect, cand.localRect)
            let exInCand = rectContainsRatio(cand.localRect, ex.localRect)
            if iou > 0.45 || (innerInEx > 0.80 && cand.priority <= ex.priority) || (exInCand > 0.85 && ex.priority > cand.priority) {
                // Enrich existing AX/icon box with OCR label if missing
                if (ex.label.hasPrefix("(") || ex.label == "Button") && !cand.label.hasPrefix("(") {
                    kept[idx] = RawVisualCandidate(
                        kind: ex.kind,
                        label: cand.label,
                        confidence: max(ex.confidence, cand.confidence),
                        localRect: ex.localRect,
                        priority: ex.priority,
                        axRef: ex.axRef ?? cand.axRef
                    )
                }
                merged = true
                break
            }
        }
        if !merged {
            kept.append(cand)
            if kept.count >= maxRegions { break }
        }
    }

    // Sort in intuitive reading order (top-to-bottom banded by 18pt rows, then left-to-right)
    return kept.sorted { a, b in
        let rowA = Int(a.localRect.origin.y / 18.0)
        let rowB = Int(b.localRect.origin.y / 18.0)
        if rowA != rowB { return rowA < rowB }
        return a.localRect.origin.x < b.localRect.origin.x
    }
}

/// Render Set-of-Mark (SoM) numbered overlay onto a PNG for direct multimodal selection.
private func renderSetOfMarkImage(
    cgImg: CGImage,
    outputPath: String,
    regions: [VisualRegion],
    winSize: CGSize
) -> Bool {

    let pixW = cgImg.width
    let pixH = cgImg.height
    guard pixW > 0, pixH > 0 else { return false }

    let scaleX = CGFloat(pixW) / max(winSize.width, 1.0)
    let scaleY = CGFloat(pixH) / max(winSize.height, 1.0)

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixW,
        pixelsHigh: pixH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
    guard let bitmap = rep, let gCtx = NSGraphicsContext(bitmapImageRep: bitmap) else {
        return false
    }

    NSGraphicsContext.saveGraphicsState()
    // Use flipped top-left coordinate system so text draws upright natively.
    let flippedCtx = NSGraphicsContext(cgContext: gCtx.cgContext, flipped: true)
    NSGraphicsContext.current = flippedCtx

    let cg = flippedCtx.cgContext
    // Draw original image upright inside flipped context
    cg.saveGState()
    cg.translateBy(x: 0, y: CGFloat(pixH))
    cg.scaleBy(x: 1, y: -1)
    cg.draw(cgImg, in: CGRect(x: 0, y: 0, width: pixW, height: pixH))
    cg.restoreGState()

    let badgeFontSize = max(11.0, min(16.0, 12.0 * scaleX))
    let font = NSFont.boldSystemFont(ofSize: badgeFontSize)
    var usedBadgeRects: [CGRect] = []

    for r in regions {
        let bx = r.localRect.origin.x * scaleX
        let by = r.localRect.origin.y * scaleY
        let bw = r.localRect.width * scaleX
        let bh = r.localRect.height * scaleY
        let box = CGRect(x: bx, y: by, width: bw, height: bh)

        let strokeColor: NSColor
        switch r.kind {
        case "ax":       strokeColor = NSColor(calibratedRed: 0.13, green: 0.59, blue: 0.95, alpha: 0.88) // Blue
        case "text":     strokeColor = NSColor(calibratedRed: 0.13, green: 0.77, blue: 0.37, alpha: 0.85) // Green
        case "icon":     strokeColor = NSColor(calibratedRed: 0.96, green: 0.52, blue: 0.08, alpha: 0.92) // Orange
        case "external": strokeColor = NSColor(calibratedRed: 0.66, green: 0.33, blue: 0.97, alpha: 0.92) // Purple
        default:         strokeColor = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 0.85) // Red
        }

        // Draw crisp thin bounding box
        let border = NSBezierPath(roundedRect: box, xRadius: 3.0, yRadius: 3.0)
        border.lineWidth = max(1.5, 1.5 * scaleX)
        strokeColor.setStroke()
        border.stroke()

        // Draw high-contrast numbered badge at top-left (shift right/down slightly if colliding)
        let tagStr = "\(r.index)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let txtSize = tagStr.size(withAttributes: attrs)
        let padX = 4.0 * scaleX
        let padY = 1.5 * scaleY
        let tagW = txtSize.width + padX * 2
        let tagH = txtSize.height + padY * 2

        var badgeRect = CGRect(
            x: max(1.0, min(CGFloat(pixW) - tagW - 1.0, bx)),
            y: max(1.0, by - tagH + 2.0),
            width: tagW,
            height: tagH
        )
        // Simple collision avoidance with previous badges
        for prev in usedBadgeRects {
            if badgeRect.intersects(prev) {
                badgeRect.origin.x = min(CGFloat(pixW) - tagW - 1.0, bx + max(0, bw - tagW))
                if badgeRect.intersects(prev) {
                    badgeRect.origin.y = min(CGFloat(pixH) - tagH - 1.0, by + 2.0)
                }
            }
        }
        usedBadgeRects.append(badgeRect)

        let badgeBg = NSBezierPath(roundedRect: badgeRect, xRadius: 3.0 * scaleX, yRadius: 3.0 * scaleY)
        strokeColor.withAlphaComponent(0.95).setFill()
        badgeBg.fill()

        tagStr.draw(at: CGPoint(x: badgeRect.origin.x + padX, y: badgeRect.origin.y + padY), withAttributes: attrs)
    }

    NSGraphicsContext.restoreGraphicsState()
    guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
        return false
    }
    do {
        try pngData.write(to: URL(fileURLWithPath: outputPath))
        return true
    } catch {
        return false
    }
}

// --------------------------------------------------- Public Tool & Helpers --

func toolPerceive(
    pid: pid_t,
    windowIdx: Int,
    scope: String,
    includeIcons: Bool,
    includeAX: Bool,
    annotate: Bool,
    maxRegions: Int,
    backend: String,
    endpointOverride: String,
    outputPath: String?,
    fast: Bool = false
) -> String {
    if let err = SafetyControl.shared.abortErrorIfActive() { return err }
    let t0 = CFAbsoluteTimeGetCurrent()

    let isDesktop = (scope.lowercased() == "desktop")
    if !isDesktop {
        guard pid > 0 else { return "ERROR: pid is required for `perceive` when scope='window'" }
        if let err = SafetyControl.shared.sensitiveBlockError(pid: pid) { return err }
    }

    let targetFrame: CGRect
    let targetWid: CGWindowID
    let capturedImg: CGImage
    let captureMethod: String
    var dirtySummary = ""

    if isDesktop {
        let dcap = FastFrameCache.shared.captureDesktopImage(maxDimension: fast ? 1440 : 1920)
        if let err = dcap.error { return err }
        guard let img = dcap.image else { return "ERROR: desktop capture returned empty image" }
        capturedImg = img
        targetFrame = dcap.frame
        targetWid = 0
        captureMethod = dcap.method
    } else {
        let hot = FastFrameCache.shared.captureHotImage(
            pid: pid,
            windowIdx: windowIdx,
            maxAgeMs: fast ? 100 : 0,
            maxDimension: fast ? 1280 : 1600
        )
        if let err = hot.error { return err }
        guard let img = hot.image, let f = hot.frame else {
            return "ERROR: unable to capture window frame for pid=\(pid)"
        }
        capturedImg = img
        targetFrame = f
        targetWid = hot.wid
        captureMethod = hot.method
        let diff = FastFrameCache.shared.diffAgainstBaseline(wid: targetWid, grid: hot.grid, updateBaseline: true)
        if diff.hasBaseline {
            dirtySummary = " changed=\(String(format: "%.1f%%", diff.changedRatio * 100.0))"
        }
    }

    var candidates: [RawVisualCandidate] = []
    var backendUsed = fast ? "native-vision-fast" : "native-vision"
    var extNote = ""

    let envEndpoint = ProcessInfo.processInfo.environment["QUIET_PERCEPTION_ENDPOINT"] ?? ""
    let endpoint = endpointOverride.isEmpty ? envEndpoint : endpointOverride
    let wantExternal = (backend.lowercased() == "external" || backend.lowercased() == "hybrid") && !endpoint.isEmpty

    if wantExternal {
        let rawPath = "/tmp/quiet-mac-perceive-raw-\(pid)-\(windowIdx)-\(Int(Date().timeIntervalSince1970)).png"
        defer { try? FileManager.default.removeItem(atPath: rawPath) }
        if FastFrameCache.shared.saveCGImage(capturedImg, to: rawPath) {
            let ext = detectExternalPerceptionCandidates(endpoint: endpoint, imagePath: rawPath, winFrame: targetFrame)
            if !ext.candidates.isEmpty {
                candidates.append(contentsOf: ext.candidates)
                backendUsed = (backend.lowercased() == "external") ? "external" : "hybrid(external+native)"
            } else if let e = ext.error {
                extNote = " [external fallback: \(e)]"
            }
        }
    }

    if backend.lowercased() != "external" || candidates.isEmpty {
        candidates.append(contentsOf: detectNativeVisualCandidates(cgImg: capturedImg, winFrame: targetFrame, includeIcons: includeIcons, fast: fast))
    }

    var axCount = 0
    if includeAX && !isDesktop && pid > 0 {
        let axCands = collectAXVisualCandidates(pid: pid, windowIdx: windowIdx, winFrame: targetFrame)
        axCount = axCands.count
        candidates.append(contentsOf: axCands)
    }
    let channel = (!isDesktop && axCount >= 6) ? "semantic_ax+visual" : "visual_stream"

    let limit = max(10, min(150, maxRegions))
    let fused = fuseAndRankCandidates(candidates, maxRegions: limit)
    let captureId = VisualRegionStore.shared.mintCaptureId()

    var regions: [VisualRegion] = []
    for (idx, c) in fused.enumerated() {
        let n = idx + 1
        let screenRect = CGRect(
            x: targetFrame.origin.x + c.localRect.origin.x,
            y: targetFrame.origin.y + c.localRect.origin.y,
            width: c.localRect.width,
            height: c.localRect.height
        )
        regions.append(VisualRegion(
            ref: "@v\(n)",
            index: n,
            kind: c.kind,
            label: c.label,
            confidence: c.confidence,
            localRect: c.localRect,
            screenRect: screenRect,
            pid: isDesktop ? 0 : pid,
            wid: targetWid,
            windowFrame: targetFrame,
            axRef: c.axRef,
            captureId: captureId
        ))
    }
    VisualRegionStore.shared.replaceRegions(regions)

    let outPath = outputPath ?? "/tmp/quiet-mac-perceive-\(isDesktop ? "desktop" : "\(pid)-\(windowIdx)").png"
    var annotatedSaved = false
    if annotate {
        annotatedSaved = renderSetOfMarkImage(cgImg: capturedImg, outputPath: outPath, regions: regions, winSize: targetFrame.size)
    } else if outputPath != nil {
        annotatedSaved = FastFrameCache.shared.saveCGImage(capturedImg, to: outPath)
    }

    let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    if !isDesktop {
        CursorBridge.shared.emit(
            kind: "shot",
            rect: targetFrame,
            label: "视觉定位 \(regions.count) 区域",
            app: appName(pid),
            pid: pid,
            wid: targetWid,
            winRect: targetFrame
        )
    }

    var lines: [String] = []
    let ownerDesc = isDesktop ? "desktop" : "\(appName(pid)) pid=\(pid) wid=\(targetWid)"
    lines.append("perceive: \(ownerDesc) channel=\(channel) method=\(captureMethod)\(dirtySummary) regions=\(regions.count) backend=\(backendUsed)\(extNote) elapsed=\(elapsedMs)ms capture_id=\(captureId)")
    if annotatedSaved {
        lines.append("annotated_image: \(outPath) (Set-of-Mark numbered badges 1..\(regions.count); inspect visually or click directly via `press(ref: \"@vN\")`)")
    }
    for r in regions {
        let lr = r.localRect
        let axTag = r.axRef.map { " ax=\($0)" } ?? ""
        lines.append("\(r.ref) [\(r.kind)] \"\(clamp(oneLine(r.label), 48))\" local=(\(Int(lr.origin.x)),\(Int(lr.origin.y)) \(Int(lr.width))x\(Int(lr.height)))\(axTag)")
    }
    return lines.joined(separator: "\n")
}

/// Click a `@vN` visual region registered by `perceive` without stealing focus.
func pressVisualRegion(
    _ ref: String,
    captureId: String,
    button: CGMouseButton,
    clickCount: Int,
    forceCoord: Bool
) -> String? {
    guard let region = VisualRegionStore.shared.resolve(ref) else {
        return nil
    }
    if let staleErr = VisualRegionStore.shared.validateCaptureFreshness(captureId) {
        return staleErr
    }
    if region.pid > 0 {
        if let err = SafetyControl.shared.sensitiveBlockError(pid: region.pid) { return err }
    }

    // Prefer underlying AX ref if fused and left single-click without forced coordinate click
    if !forceCoord, button == .left, clickCount == 1, let axRef = region.axRef, resolve(axRef) != nil {
        let r = toolPress(axRef, action: "", autoFallback: true, expect: "", button: "left", clickCount: 1, fallbackClick: true)
        if !r.hasPrefix("ERROR") {
            return r + " (via \(region.ref) -> \(axRef))"
        }
    }

    guard region.pid > 0, region.wid > 0 else {
        return "ERROR: visual region \(region.ref) belongs to desktop scope without target pid/wid; pass explicit window pid to avoid global pointer hijacking"
    }

    let pt = CGPoint(x: region.screenRect.midX, y: region.screenRect.midY)
    let label = "视觉点击 \(region.ref) \(clamp(region.label, 18))"
    CursorBridge.shared.emit(
        kind: "press",
        rect: region.screenRect,
        point: pt,
        label: label,
        app: appName(region.pid),
        pid: region.pid,
        wid: region.wid,
        winRect: region.windowFrame
    )
    QuietBackgroundDispatcher.shared.postSilentClick(
        pid: region.pid,
        windowId: region.wid,
        windowOrigin: region.windowFrame.origin,
        globalPoint: pt,
        button: button,
        clickCount: clickCount
    )
    return "ok: silent visual click on \(region.ref) [\(region.kind)] \"\(clamp(oneLine(region.label), 32))\" at (\(Int(pt.x)),\(Int(pt.y))) on \(appName(region.pid)) wid=\(region.wid)"
}

let PERCEPTION_TOOLS: [[String: Any]] = [
    [
        "name": "perceive",
        "description": "Zero-dependency native visual & icon region detector (MIT-clean counterpart to `cua-perception`). Combines Apple Vision OCR, icon contours, rectangles, saliency, and AX controls into numbered `@v1..@vN` regions, mints a freshness-checked `capture_id`, and saves a Set-of-Mark (SoM) annotated PNG so pure icon / custom canvas buttons without text or AX labels can be clicked directly via `press(ref: \"@vN\")`. Optionally connects to `QUIET_PERCEPTION_ENDPOINT` (e.g., local CoreML/OmniParser).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "pid": ["type": "number", "description": "Process id from `apps` (required when scope='window')"],
                "window": ["type": "number", "description": "Window index (0-based), default 0"],
                "scope": ["type": "string", "description": "window (default) | desktop"],
                "include_icons": ["type": "boolean", "description": "Detect icon contours, rectangles & salient visual objects (default true)"],
                "include_ax": ["type": "boolean", "description": "Fuse actionable AX control bounds with visual detections (default true)"],
                "annotate": ["type": "boolean", "description": "Draw high-contrast Set-of-Mark numbered boxes onto output PNG (default true)"],
                "fast": ["type": "boolean", "description": "Fast hot-frame mode (~80-150ms): uses ScreenCaptureKit in-memory frame + fast Vision OCR and skips heavy contour/saliency passes (default false)"],
                "max_regions": ["type": "number", "description": "Max fused regions to return (10-150, default 60)"],
                "backend": ["type": "string", "description": "native (default: zero-dependency Apple Vision) | hybrid | external (uses QUIET_PERCEPTION_ENDPOINT)"],
                "endpoint": ["type": "string", "description": "Optional external detector HTTP endpoint override"],
                "path": ["type": "string", "description": "Optional output PNG path"],
            ],
        ],
    ],
]

func dispatchPerceptionTool(_ name: String, _ a: [String: Any]) -> [String: Any]? {
    guard name == "perceive" || name == "parse_visual_regions" else { return nil }
    func num(_ k: String, _ d: Int) -> Int { (a[k] as? NSNumber).map { $0.intValue } ?? d }
    func str(_ k: String) -> String { (a[k] as? String) ?? "" }
    func flag(_ k: String, _ d: Bool) -> Bool { (a[k] as? Bool) ?? d }

    let r = toolPerceive(
        pid: pid_t(num("pid", 0)),
        windowIdx: num("window", 0),
        scope: str("scope").isEmpty ? "window" : str("scope"),
        includeIcons: flag("include_icons", true),
        includeAX: flag("include_ax", true),
        annotate: flag("annotate", true),
        maxRegions: num("max_regions", 60),
        backend: str("backend").isEmpty ? "native" : str("backend"),
        endpointOverride: str("endpoint"),
        outputPath: a["path"] as? String,
        fast: flag("fast", false)
    )
    return textResult(r, isError: r.hasPrefix("ERROR"))
}
