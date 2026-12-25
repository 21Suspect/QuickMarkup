import Cocoa
import Carbon.HIToolbox

// QuickMarkup: a hotkey screenshot tool for macOS.
// Hotkey -> drag a region -> draw on it -> Return = annotated image on the clipboard.
// Default hotkey is Cmd+Shift+2. Change it with:
//   defaults write com.local.quickmarkup hotkeyKey -int 20      (20 = the "3" key, 21 = "4")

enum Kind: Int { case pen = 0, arrow, rect, circle, text, fill, picker, eraser }
struct Stroke { var kind: Kind; var color: NSColor; var lw: CGFloat; var pts: [NSPoint]; var straight = false; var text = ""; var fill: NSImage? = nil; var mask: [Bool] = []; var maskWidth = 0 }
enum Item { case tool(Kind), color(Int), size(Int) }

// keys 1...9 then 0
let palette: [NSColor] = [
    NSColor(srgbRed: 1, green: 0.15, blue: 0.15, alpha: 1),   // 1 red
    NSColor(srgbRed: 1, green: 0.55, blue: 0, alpha: 1),      // 2 orange
    NSColor(srgbRed: 1, green: 0.85, blue: 0, alpha: 1),      // 3 yellow
    NSColor(srgbRed: 0.1, green: 0.8, blue: 0.2, alpha: 1),   // 4 green
    NSColor(srgbRed: 0, green: 0.8, blue: 0.9, alpha: 1),     // 5 cyan
    NSColor(srgbRed: 0.1, green: 0.45, blue: 1, alpha: 1),    // 6 blue
    NSColor(srgbRed: 0.6, green: 0.3, blue: 0.95, alpha: 1),  // 7 purple
    NSColor(srgbRed: 1, green: 0.35, blue: 0.7, alpha: 1),    // 8 pink
    NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1),         // 9 black
    NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),         // 0 white
]
// pen sizes in output pixels
let sizesPx: [CGFloat] = [1, 2, 3, 4, 6, 8, 10, 12, 16, 20, 24, 32, 40, 48, 64, 80, 96, 128, 192, 256]
// past the end of the table every step is 25 % bigger, without a practical limit
func sizePx(_ i: Int) -> CGFloat {
    i < sizesPx.count ? sizesPx[i] : (sizesPx[sizesPx.count - 1] * pow(1.25, CGFloat(i - sizesPx.count + 1))).rounded()
}
let maxSizeIdx = sizesPx.count + 80     // about 10 billion px; only there so the number cannot overflow
let ud = UserDefaults.standard

// The real macOS screenshot crosshair (black cross + translucent circle), loaded from the system itself.
let systemShotCursor: NSCursor = {
    let dir = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/Versions/A/Resources/cursors/screenshotselection/"
    if let img = NSImage(contentsOfFile: dir + "cursor.pdf") {
        img.size = NSSize(width: 32, height: 32)
        return NSCursor(image: img, hotSpot: NSPoint(x: 15, y: 15))
    }
    return .crosshair
}()
// The real "Screen Capture" sound.
let captureSound = NSSound(contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif", byReference: false)

final class Canvas: NSView {
    let image: NSImage
    let pw: Int
    var strokes: [Stroke] = []
    var current: Stroke?
    var sel: NSRect?
    var selStart = NSPoint.zero
    var selecting = false
    var drawingPhase = false
    var zoom: CGFloat = 1
    var pan = NSPoint.zero
    var mousePos: NSPoint?
    var onDone: ((Bool) -> Void)?

    var tool: Kind = .pen
    var colorIdx: Int = 0      // red
    var sizeIdx: Int = 6       // 10 px
    var picked: NSColor?       // colour taken with the eyedropper; overrides the palette
    var color: NSColor { picked ?? palette[colorIdx] }
    var history: [[Stroke]] = []          // snapshots for Cmd+Z (covers drawing, filling and erasing)
    var toolBeforePicker: Kind = .pen
    var erasing: NSPoint?                 // last content point of an eraser drag
    var erasedInDrag = false
    var picking = false
    var onPark: (() -> Void)?             // Tab: shrink into the corner
    var live = false                      // after a park: the area outside the frame is the real, live screen
    var chrome: CGFloat = 1               // opacity of the outline and toolbar (they fade in once the thumbnail has landed)
    var chromeTimer: Timer?
    var hideSelContent = false            // while the thumbnail flies back, only the thumbnail shows the picture

    init(image: NSImage, pixelsWide: Int, size: NSSize) {
        self.image = image
        self.pw = pixelsWide
        super.init(frame: NSRect(origin: .zero, size: size))
        colorIdx = max(0, min(palette.count - 1, colorIdx))
        sizeIdx = max(0, min(maxSizeIdx, sizeIdx))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: drawingPhase ? .crosshair : systemShotCursor) }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }

    var pxScale: CGFloat { CGFloat(pw) / bounds.width }          // output pixels per point
    var lineWidth: CGFloat { sizePx(sizeIdx) / pxScale }         // content points

    // MARK: geometry helpers
    func toContent(_ p: NSPoint) -> NSPoint {
        guard let s = sel else { return p }
        return NSPoint(x: s.minX + (p.x - s.minX - pan.x) / zoom, y: s.minY + (p.y - s.minY - pan.y) / zoom)
    }
    // where the selection is currently displayed (moved / scaled as one piece)
    var shown: NSRect? {
        guard let s = sel else { return nil }
        return NSRect(x: s.minX + pan.x, y: s.minY + pan.y, width: s.width * zoom, height: s.height * zoom)
    }
    func setView(zoom z: CGFloat, pan p: NSPoint) {
        let old = shown
        let oldTB = toolbarLayout()?.bg
        zoom = max(0.1, min(40, z))
        pan = p
        if let s = sel {
            let w = s.width * zoom, h = s.height * zoom
            pan.x = max(40 - w - s.minX, min(bounds.width - 40 - s.minX, pan.x))
            pan.y = max(40 - h - s.minY, min(bounds.height - 40 - s.minY, pan.y))
        }
        if let t = oldTB { setNeedsDisplay(t.insetBy(dx: -40, dy: -40)) }
        retargetToolbar()
        if let o = old { setNeedsDisplay(o.insetBy(dx: -6, dy: -6)) }
        if let n = shown { setNeedsDisplay(n.insetBy(dx: -6, dy: -6)) }
        if let m = mousePos { setNeedsDisplay(NSRect(x: m.x - 140, y: m.y - 140, width: 280, height: 280)) }
    }
    func zoomAt(_ p: NSPoint, to z: CGFloat) {
        guard let s = sel else { return }
        let c = toContent(p)
        let nz = max(0.1, min(40, z))
        setView(zoom: nz, pan: NSPoint(x: p.x - s.minX - (c.x - s.minX) * nz, y: p.y - s.minY - (c.y - s.minY) * nz))
    }
    func toggleFit() {
        guard let s = sel else { return }
        if zoom != 1 || pan != .zero { setView(zoom: 1, pan: .zero); return }
        let z = min((bounds.width - 60) / s.width, (bounds.height - 120) / s.height)
        let ox = (bounds.width - s.width * z) / 2
        let oy = max(20, (bounds.height - 70 - s.height * z) / 2)
        setView(zoom: z, pan: NSPoint(x: ox - s.minX, y: oy - s.minY))
    }
    func invalidateSel() {
        if let f = shown { setNeedsDisplay(f.insetBy(dx: -4, dy: -4)) } else { needsDisplay = true }
    }
    func snap(_ a: NSPoint, _ b: NSPoint) -> NSPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 0 else { return b }
        let step = CGFloat.pi / 4
        let ang = (atan2(dy, dx) / step).rounded() * step
        return NSPoint(x: a.x + len * cos(ang), y: a.y + len * sin(ang))
    }
    func square(_ a: NSPoint, _ b: NSPoint) -> NSPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        let m = max(abs(dx), abs(dy))
        return NSPoint(x: a.x + (dx < 0 ? -m : m), y: a.y + (dy < 0 ? -m : m))
    }
    func points(_ s: Stroke) -> [NSPoint] {
        guard s.straight, s.pts.count > 1, let f = s.pts.first, let l = s.pts.last else { return s.pts }
        switch s.kind {
        case .pen, .arrow: return [f, l]
        case .rect, .circle: return [f, square(f, l)]
        case .text, .fill, .picker, .eraser: return s.pts
        }
    }

    // MARK: drawing
    func drawContent(_ b: NSRect) {
        image.draw(in: b, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        for s in strokes + (current.map { [$0] } ?? []) { draw(s) }
    }

    func textAttrs(_ s: Stroke) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 14 / pxScale + s.lw * 1.6, weight: .semibold), .foregroundColor: s.color]
    }

    func drawCaret() {
        guard let c = current, c.kind == .text, let o = c.pts.first else { return }
        let a = textAttrs(c)
        let lines = c.text.components(separatedBy: "\n")
        let lh = ("Ag" as NSString).size(withAttributes: a).height
        let lastW = ((lines.last ?? "") as NSString).size(withAttributes: a).width
        c.color.setFill()
        NSBezierPath(rect: NSRect(x: o.x + lastW, y: o.y + lh * CGFloat(lines.count - 1), width: 1.5 / zoom, height: lh)).fill()
    }

    // MARK: undo, eraser, eyedropper, fill bucket
    func addStroke(_ st: Stroke) { history.append(strokes); strokes.append(st) }
    func undo() {
        guard let last = history.popLast() else { return }
        strokes = last
        invalidateSel()
    }

    func distance(_ p: NSPoint, _ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
        let t = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
        return hypot(p.x - a.x - t * dx, p.y - a.y - t * dy)
    }
    func near(_ p: NSPoint, _ line: [NSPoint], _ r: CGFloat) -> Bool {
        if line.count == 1 { return hypot(p.x - line[0].x, p.y - line[0].y) <= r }
        return zip(line, line.dropFirst()).contains { distance(p, $0.0, $0.1) <= r }
    }
    func hit(_ st: Stroke, _ p: NSPoint, _ radius: CGFloat) -> Bool {
        let pts = points(st)
        guard let f = pts.first, let l = pts.last else { return false }
        let r = radius + st.lw / 2
        switch st.kind {
        case .pen: return near(p, pts, r)
        case .arrow:
            let ang = atan2(l.y - f.y, l.x - f.x), head = max(12, st.lw * 4)
            let h1 = NSPoint(x: l.x - head * cos(ang - .pi / 6), y: l.y - head * sin(ang - .pi / 6))
            let h2 = NSPoint(x: l.x - head * cos(ang + .pi / 6), y: l.y - head * sin(ang + .pi / 6))
            return near(p, [f, l], r) || near(p, [h1, l, h2], r)
        case .rect:
            return near(p, [f, NSPoint(x: l.x, y: f.y), l, NSPoint(x: f.x, y: l.y), f], r)
        case .circle:
            let cx = (f.x + l.x) / 2, cy = (f.y + l.y) / 2, a = abs(l.x - f.x) / 2, b = abs(l.y - f.y) / 2
            let ring = (0...96).map { i -> NSPoint in
                let t = CGFloat(i) / 96 * 2 * .pi
                return NSPoint(x: cx + a * cos(t), y: cy + b * sin(t))
            }
            return near(p, ring, r)
        case .text:
            let size = (st.text as NSString).size(withAttributes: textAttrs(st))
            return NSRect(origin: f, size: size).insetBy(dx: -radius, dy: -radius).contains(p)
        case .fill:
            guard let area = sel, area.contains(p), st.maskWidth > 0 else { return false }
            let x = Int((p.x - area.minX) * pxScale), y = Int((p.y - area.minY) * pxScale)
            let i = y * st.maskWidth + x
            return x >= 0 && x < st.maskWidth && i >= 0 && i < st.mask.count && st.mask[i]
        case .picker, .eraser: return false
        }
    }
    var eraserRadius: CGFloat { max(4 / zoom, lineWidth / 2) }
    /// Removes every stroke touched on the way from a to b (sampled, so fast drags cannot jump over a line).
    func erase(from a: NSPoint, to b: NSPoint) {
        let r = eraserRadius
        let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y) / max(1 / zoom, r / 2)))
        let samples = (0...steps).map { i -> NSPoint in
            let t = CGFloat(i) / CGFloat(steps)
            return NSPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        let kept = strokes.filter { st in !samples.contains { hit(st, $0, r) } }
        guard kept.count != strokes.count else { return }
        if !erasedInDrag { history.append(strokes); erasedInDrag = true }
        strokes = kept
        invalidateSel()
    }

    /// The selected area with everything drawn so far, at output resolution (row 0 = top), in the screenshot's colour space.
    func composite() -> CGContext? {
        guard let s = sel else { return nil }
        let ow = Int((s.width * pxScale).rounded()), oh = Int((s.height * pxScale).rounded())
        guard ow > 0, oh > 0 else { return nil }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        func make(_ cs: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: ow * 4, space: cs, bitmapInfo: info)
        }
        let own = image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.colorSpace
        guard let cg = own.flatMap({ $0.model == .rgb ? make($0) : nil }) ?? make(CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        cg.translateBy(x: 0, y: CGFloat(oh))
        cg.scaleBy(x: pxScale, y: -pxScale)
        cg.translateBy(x: -s.minX, y: -s.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        drawContent(bounds)
        NSGraphicsContext.restoreGraphicsState()
        return cg
    }
    func pixel(at p: NSPoint, in cg: CGContext) -> (x: Int, y: Int)? {
        guard let s = sel else { return nil }
        let x = Int((p.x - s.minX) * pxScale), y = Int((p.y - s.minY) * pxScale)
        guard x >= 0, y >= 0, x < cg.width, y < cg.height else { return nil }
        return (x, y)
    }
    func pickColor(at p: NSPoint) {
        guard let cg = composite(), let q = pixel(at: p, in: cg), let data = cg.data, let cs = cg.colorSpace else { return }
        let px = data.assumingMemoryBound(to: UInt8.self) + q.y * cg.bytesPerRow + q.x * 4
        let parts = [CGFloat(px[0]) / 255, CGFloat(px[1]) / 255, CGFloat(px[2]) / 255, 1]
        if let c = CGColor(colorSpace: cs, components: parts), let ns = NSColor(cgColor: c) { picked = ns; needsDisplay = true }
    }
    /// Flood fill of the area of similar colour around p.
    func fill(at p: NSPoint) {
        guard let cg = composite(), let q = pixel(at: p, in: cg), let data = cg.data, let cs = cg.colorSpace,
              let target = color.cgColor.converted(to: cs, intent: .defaultIntent, options: nil)?.components, target.count >= 3 else { return }
        let w = cg.width, h = cg.height
        let buf = data.assumingMemoryBound(to: UInt8.self)
        let row = cg.bytesPerRow
        let seed = buf + q.y * row + q.x * 4
        let r0 = Int(seed[0]), g0 = Int(seed[1]), b0 = Int(seed[2])
        let tolerance = 40
        func similar(_ x: Int, _ y: Int) -> Bool {
            let px = buf + y * row + x * 4
            return abs(Int(px[0]) - r0) <= tolerance && abs(Int(px[1]) - g0) <= tolerance && abs(Int(px[2]) - b0) <= tolerance
        }
        var mask = [Bool](repeating: false, count: w * h)
        var stack = [(q.x, q.y)]
        while let (sx, y) = stack.popLast() {
            if mask[y * w + sx] { continue }
            var l = sx, r = sx
            while l > 0, !mask[y * w + l - 1], similar(l - 1, y) { l -= 1 }
            while r < w - 1, !mask[y * w + r + 1], similar(r + 1, y) { r += 1 }
            for x in l...r { mask[y * w + x] = true }
            for ny in [y - 1, y + 1] where ny >= 0 && ny < h {
                var inRun = false
                for x in l...r {
                    let open = !mask[ny * w + x] && similar(x, ny)
                    if open && !inRun { stack.append((x, ny)) }
                    inRun = open
                }
            }
        }
        // grow by one pixel so the soft (anti-aliased) edge of lines is covered too
        var grown = mask
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] {
                if x > 0 { grown[y * w + x - 1] = true }
                if x < w - 1 { grown[y * w + x + 1] = true }
                if y > 0 { grown[(y - 1) * w + x] = true }
                if y < h - 1 { grown[(y + 1) * w + x] = true }
            }
        }
        guard let out = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let od = out.data?.assumingMemoryBound(to: UInt8.self) else { return }
        let rgba = [UInt8((target[0] * 255).rounded()), UInt8((target[1] * 255).rounded()), UInt8((target[2] * 255).rounded()), 255]
        for i in 0..<(w * h) {
            for k in 0..<4 { od[i * 4 + k] = grown[i] ? rgba[k] : 0 }
        }
        guard let img = out.makeImage(), let s = sel else { return }
        addStroke(Stroke(kind: .fill, color: color, lw: 0, pts: [p], fill: NSImage(cgImage: img, size: s.size), mask: grown, maskWidth: w))
        invalidateSel()
    }

    func selectTool(_ k: Kind) {
        if current?.kind == .text { commitText() }
        if k == .picker && tool != .picker { toolBeforePicker = tool }
        tool = k
        needsDisplay = true
    }

    func commitText() {
        if let c = current, c.kind == .text {
            if !c.text.isEmpty { addStroke(c) }
            current = nil
            invalidateSel()
        }
    }

    func handleEscape() {
        if let c = current, c.kind == .text { current = nil; invalidateSel(); return }   // Esc while typing = drop the text
        onDone?(false)
    }

    func handleReturn() {
        if let c = current, c.kind == .text { commitText(); return }                      // Return while typing = finish the text
        if drawingPhase { onDone?(true) }
    }

    func draw(_ s: Stroke) {
        let lw = s.lw
        let pts = points(s)
        s.color.setStroke()
        s.color.setFill()
        let path = NSBezierPath()
        path.lineWidth = lw
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = pts.first else { return }
        switch s.kind {
        case .pen:
            if pts.count == 1 {
                NSBezierPath(ovalIn: NSRect(x: first.x - lw / 2, y: first.y - lw / 2, width: lw, height: lw)).fill()
                return
            }
            path.move(to: first)
            for p in pts.dropFirst() { path.line(to: p) }
            path.stroke()
        case .text:
            (s.text as NSString).draw(at: first, withAttributes: textAttrs(s))
        case .fill:
            if let area = sel { s.fill?.draw(in: area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        case .picker, .eraser: return
        case .rect, .circle:
            guard let last = pts.last else { return }
            let r = NSRect(x: min(first.x, last.x), y: min(first.y, last.y),
                           width: abs(first.x - last.x), height: abs(first.y - last.y))
            if s.kind == .rect { path.appendRect(r) } else { path.appendOval(in: r) }
            path.stroke()
        case .arrow:
            guard let last = pts.last, hypot(last.x - first.x, last.y - first.y) > 2 else { return }
            let ang = atan2(last.y - first.y, last.x - first.x)
            let head = max(12, lw * 4)
            path.move(to: first)
            path.line(to: last)
            path.stroke()
            let h = NSBezierPath()
            h.lineWidth = lw
            h.lineCapStyle = .round
            h.lineJoinStyle = .round
            h.move(to: NSPoint(x: last.x - head * cos(ang - .pi / 6), y: last.y - head * sin(ang - .pi / 6)))
            h.line(to: last)
            h.line(to: NSPoint(x: last.x - head * cos(ang + .pi / 6), y: last.y - head * sin(ang + .pi / 6)))
            h.stroke()
        }
    }

    /// Fades the outline and toolbar (not the picture) in or out.
    func fadeChrome(to target: CGFloat, duration: CFTimeInterval) {
        chromeTimer?.invalidate()
        let from = chrome, t0 = CACurrentMediaTime()
        let tm = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            let k = min(1, (CACurrentMediaTime() - t0) / max(0.001, duration))
            self.chrome = from + (target - from) * CGFloat(k * k * (3 - 2 * k))
            self.invalidateSel()
            if let t = self.toolbarLayout()?.bg { self.setNeedsDisplay(t.insetBy(dx: -40, dy: -40)) }
            if k >= 1 { timer.invalidate(); self.chromeTimer = nil }
        }
        RunLoop.main.add(tm, forMode: .common)
        chromeTimer = tm
    }

    override func draw(_ dirtyRect: NSRect) {
        if live {
            NSColor.clear.setFill()
            bounds.fill(using: .copy)
        } else {
            image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        }
        if !drawingPhase {
            if selecting, let s = sel {
                // fill/outline values measured from a reference capture of the real tool
                NSColor(white: 0.48, alpha: 0.31).setFill()
                NSBezierPath(rect: s).fill()
                let o = NSBezierPath(rect: s.insetBy(dx: 0.5, dy: 0.5))
                o.lineWidth = 1
                NSColor(white: 1, alpha: 0.75).setStroke()
                o.stroke()
            }
            drawCoordLabel()
            return
        }
        NSColor(white: 0.48, alpha: 0.31).setFill()
        let tint = NSBezierPath(rect: bounds)
        if hideSelContent, let hole = shown { tint.append(NSBezierPath(rect: hole)); tint.windingRule = .evenOdd }   // the flying thumbnail owns that area
        tint.fill()
        guard let orig = sel, let s = shown else { return }

        // zoomed / panned content, clipped to the selection frame
        if !hideSelContent {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: s).addClip()
            if let cg = NSGraphicsContext.current?.cgContext {
                cg.translateBy(x: orig.minX + pan.x, y: orig.minY + pan.y)
                cg.scaleBy(x: zoom, y: zoom)
                cg.translateBy(x: -orig.minX, y: -orig.minY)
            }
            NSGraphicsContext.current?.imageInterpolation = zoom > 4 ? .none : .high
            drawContent(bounds)
            drawCaret()
            NSGraphicsContext.restoreGraphicsState()
        }

        if !hideSelContent {
            let o = NSBezierPath(rect: s.insetBy(dx: -0.5, dy: -0.5))
            o.lineWidth = 1
            NSColor(white: 1, alpha: 0.75 * chrome).setStroke()
            o.stroke()
        }

        guard drawingPhase && !selecting else { return }
        if chrome > 0.01 {
            let cg = NSGraphicsContext.current?.cgContext
            if chrome < 1 { cg?.setAlpha(chrome); cg?.beginTransparencyLayer(auxiliaryInfo: nil) }
            drawToolbar()
            if chrome < 1 { cg?.endTransparencyLayer(); cg?.setAlpha(1) }
        }

        // brush size ring
        if ![.text, .fill, .picker].contains(tool), let m = mousePos, s.contains(m), !(toolbarLayout()?.bg.contains(m) ?? false) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: s).addClip()
            let d = max(2, (tool == .eraser ? eraserRadius * 2 : lineWidth) * zoom)
            let r = NSRect(x: m.x - d / 2, y: m.y - d / 2, width: d, height: d)
            let ring = NSBezierPath(ovalIn: r)
            ring.lineWidth = 2.5
            NSColor.black.withAlphaComponent(0.55).setStroke()
            ring.stroke()
            ring.lineWidth = 1
            NSColor.white.setStroke()
            ring.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    // MARK: system-style coordinate label (bottom right of the cursor)
    func labelText() -> String? {
        guard let m = mousePos else { return nil }
        if selecting, let s = sel { return "\(Int(s.width))\n\(Int(s.height))" }
        return "\(Int(m.x))\n\(Int(m.y))"
    }
    func labelRect() -> NSRect? {
        guard let m = mousePos, let t = labelText() else { return nil }
        let a = labelAttrs()
        let sz = (t as NSString).size(withAttributes: a)
        var x = m.x + 10, y = m.y + 6
        if x + sz.width + 6 > bounds.width { x = m.x - 10 - sz.width }
        if y + sz.height + 6 > bounds.height { y = m.y - 6 - sz.height }
        return NSRect(x: x, y: y, width: sz.width, height: sz.height)
    }
    func labelAttrs() -> [NSAttributedString.Key: Any] {
        let sh = NSShadow()
        sh.shadowColor = NSColor.white.withAlphaComponent(0.6)
        sh.shadowBlurRadius = 1.5
        sh.shadowOffset = .zero
        let ps = NSMutableParagraphStyle(); ps.alignment = .left; ps.lineSpacing = 0
        return [.font: NSFont.systemFont(ofSize: 9.5, weight: .semibold), .foregroundColor: NSColor(white: 0.1, alpha: 1), .shadow: sh, .paragraphStyle: ps]
    }
    func drawCoordLabel() {
        guard let r = labelRect(), let t = labelText() else { return }
        (t as NSString).draw(in: r, withAttributes: labelAttrs())
    }

    // MARK: toolbar
    // MARK: toolbar placement: always on screen, best spot for the visible part of the frame, eased (never jumps)
    var tbPos: NSPoint?
    var tbW: CGFloat = 700
    var tbLink: CADisplayLink?     // ticks at the display's own refresh rate (60 / 120 Hz ProMotion)
    var tbLast: CFTimeInterval = 0
    let tbH: CGFloat = 40

    func toolbarTarget() -> NSPoint {
        let w = tbW, h = tbH
        guard let s = shown else { return NSPoint(x: 6, y: 6) }
        let screen = bounds.insetBy(dx: 6, dy: 6)
        var a = s.intersection(screen)
        if a.isNull || a.width < 1 || a.height < 1 {
            let cx = max(screen.minX, min(screen.maxX, s.midX)), cy = max(screen.minY, min(screen.maxY, s.midY))
            a = NSRect(x: cx, y: cy, width: 0, height: 0)
        }
        let x = max(6, min(a.midX - w / 2, bounds.width - w - 6))
        var y = a.maxY + 10                                   // below the frame
        if y + h > bounds.height - 6 { y = a.minY - 10 - h }   // else above it
        if y < 6 { y = a.maxY - h - 10 }                       // else inside, at the bottom of what is visible
        y = max(6, min(y, bounds.height - h - 6))
        return NSPoint(x: x, y: y)
    }

    func retargetToolbar() {
        guard drawingPhase, tbPos != nil else { return }
        if tbLink == nil {
            let l = displayLink(target: self, selector: #selector(tickToolbar(_:)))
            l.add(to: .main, forMode: .common)
            tbLast = CACurrentMediaTime()
            tbLink = l
        }
    }

    func stopToolbarLink() { tbLink?.invalidate(); tbLink = nil }

    @objc func tickToolbar(_ link: CADisplayLink) {
        guard let cur = tbPos else { stopToolbarLink(); return }
        let now = link.timestamp
        let dt = max(0.001, min(0.05, now - tbLast))
        tbLast = now
        let k = 1 - exp(-dt * 18)          // same feel at any refresh rate
        let tgt = toolbarTarget()
        let oldRect = NSRect(x: cur.x, y: cur.y, width: tbW, height: tbH)
        var n = NSPoint(x: cur.x + (tgt.x - cur.x) * k, y: cur.y + (tgt.y - cur.y) * k)
        let done = abs(tgt.x - n.x) < 0.5 && abs(tgt.y - n.y) < 0.5
        if done { n = tgt }
        tbPos = n
        setNeedsDisplay(oldRect.insetBy(dx: -40, dy: -40))
        setNeedsDisplay(NSRect(x: n.x, y: n.y, width: tbW, height: tbH).insetBy(dx: -40, dy: -40))
        if done { stopToolbarLink() }
    }

    // Layout grid (pt): height 40, 4 inset all round, 32 pt circular slots, so the selected-tool circle is
    // concentric with the pill's end caps. Colour slots 28, groups separated by a 14 pt gap with a hairline.
    func toolbarLayout() -> (bg: NSRect, items: [(NSRect, Item)], label: NSRect, hint: NSPoint)? {
        guard drawingPhase, sel != nil else { return nil }
        let h = tbH, inset: CGFloat = 4, slot = h - 2 * inset, gap: CGFloat = 14
        var rel: [(NSRect, Item)] = []
        var cx = inset
        for k in [Kind.pen, .arrow, .rect, .circle, .text, .fill, .picker, .eraser] { rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .tool(k))); cx += slot }
        cx += gap
        for i in 0..<palette.count { rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .color(i))); cx += slot }
        cx += gap
        let step: CGFloat = 24, labelW: CGFloat = 44           // compact: [−] 10 px [+]
        rel.append((NSRect(x: cx, y: inset, width: step, height: slot), .size(-1))); cx += step
        let labelX = cx; cx += labelW
        rel.append((NSRect(x: cx, y: inset, width: step, height: slot), .size(1))); cx += step
        let total = cx + inset

        tbW = total
        if tbPos == nil { tbPos = toolbarTarget() }
        let x = tbPos?.x ?? 0, y = tbPos?.y ?? 0
        let items = rel.map { (NSRect(x: $0.0.minX + x, y: $0.0.minY + y, width: $0.0.width, height: $0.0.height), $0.1) }
        return (NSRect(x: x, y: y, width: total, height: h), items,
                NSRect(x: x + labelX, y: y + inset, width: labelW, height: slot), NSPoint(x: x + cx, y: y + h / 2))
    }

    /// Draws a string so its ink is centred on `c`: horizontally by the real glyph bounds (digits differ in width),
    /// vertically by the cap height (so every number shares one baseline).
    func drawCentered(_ str: String, font: NSFont, color: NSColor, at c: NSPoint) {
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: str, attributes: a))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let top = c.y + font.capHeight / 2 - font.ascender
        (str as NSString).draw(at: NSPoint(x: c.x - ink.midX, y: top), withAttributes: a)
    }

    func drawToolbar() {
        guard let t = toolbarLayout() else { return }
        let r = t.bg.height / 2
        let pill = NSBezierPath(roundedRect: t.bg, xRadius: r, yRadius: r)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor.black.withAlphaComponent(0.35)
        sh.shadowBlurRadius = 14
        sh.shadowOffset = NSSize(width: 0, height: -4)
        sh.set()
        NSColor(white: 0.13, alpha: 0.88).setFill()
        pill.fill()
        NSGraphicsContext.restoreGraphicsState()
        let edge = NSBezierPath(roundedRect: t.bg.insetBy(dx: 0.5, dy: 0.5), xRadius: r - 0.5, yRadius: r - 0.5)
        edge.lineWidth = 1
        NSColor(white: 1, alpha: 0.14).setStroke()
        edge.stroke()

        // hairline dividers, centred in the gaps between the groups
        var lastKind = -1
        NSColor(white: 1, alpha: 0.16).setFill()
        for (ir, item) in t.items {
            var k = 0
            switch item { case .tool: k = 0; case .color: k = 1; case .size: k = 2 }
            if lastKind != -1 && k != lastKind {
                NSBezierPath(rect: NSRect(x: ir.minX - 7 - 0.5, y: t.bg.midY - 9, width: 1, height: 18)).fill()
            }
            lastKind = k
        }

        for (ir, item) in t.items {
            let c = NSPoint(x: ir.midX, y: ir.midY)
            switch item {
            case .tool(let k):
                if k == tool {
                    NSColor(white: 1, alpha: 0.22).setFill()
                    let d = min(ir.width, ir.height)
                    NSBezierPath(ovalIn: NSRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)).fill()
                }
                NSColor.white.setStroke()
                let p = NSBezierPath(); p.lineWidth = 1.7; p.lineCapStyle = .round; p.lineJoinStyle = .round
                func symbol(_ name: String) {
                    let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular).applying(.init(paletteColors: [.white]))
                    if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                        let sz = img.size
                        img.draw(in: NSRect(x: c.x - sz.width / 2, y: c.y - sz.height / 2, width: sz.width, height: sz.height),
                                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                }
                switch k {
                case .pen: symbol("pencil")
                case .eraser: symbol("eraser")
                case .picker: symbol("eyedropper")
                case .fill:   // no paint bucket in SF Symbols, so it is drawn: tilted pail, handle and a drop
                    p.move(to: NSPoint(x: c.x - 8, y: c.y)); p.line(to: NSPoint(x: c.x - 1, y: c.y - 7))
                    p.line(to: NSPoint(x: c.x + 6, y: c.y)); p.line(to: NSPoint(x: c.x - 1, y: c.y + 7)); p.close()
                    p.move(to: NSPoint(x: c.x - 8, y: c.y)); p.line(to: NSPoint(x: c.x + 6, y: c.y))
                    p.move(to: NSPoint(x: c.x - 1, y: c.y - 7)); p.line(to: NSPoint(x: c.x - 4, y: c.y - 10))
                    NSColor.white.setFill()
                    let drop = NSBezierPath()
                    drop.move(to: NSPoint(x: c.x + 8.5, y: c.y + 1.5))
                    drop.curve(to: NSPoint(x: c.x + 8.5, y: c.y + 8), controlPoint1: NSPoint(x: c.x + 12, y: c.y + 5.5), controlPoint2: NSPoint(x: c.x + 11, y: c.y + 8))
                    drop.curve(to: NSPoint(x: c.x + 8.5, y: c.y + 1.5), controlPoint1: NSPoint(x: c.x + 6, y: c.y + 8), controlPoint2: NSPoint(x: c.x + 5, y: c.y + 5.5))
                    drop.fill()
                case .arrow:
                    p.move(to: NSPoint(x: c.x - 8, y: c.y + 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y - 7))
                    p.move(to: NSPoint(x: c.x + 1, y: c.y - 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y - 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y))
                case .text: symbol("textformat")
                case .rect:
                    p.appendRoundedRect(NSRect(x: c.x - 8, y: c.y - 6, width: 16, height: 12), xRadius: 1.5, yRadius: 1.5)
                case .circle:
                    p.appendOval(in: NSRect(x: c.x - 7.5, y: c.y - 7.5, width: 15, height: 15))
                }
                p.stroke()
                if k == .picker, let pc = picked {      // shows the colour that is currently picked
                    let dot = NSBezierPath(ovalIn: NSRect(x: c.x + 3, y: c.y + 3, width: 10, height: 10))
                    pc.setFill(); dot.fill()
                    NSColor.white.setStroke(); dot.lineWidth = 1; dot.stroke()
                }
            case .color(let i):
                if i == colorIdx && picked == nil {
                    NSColor(white: 1, alpha: 0.22).setFill()
                    let sd = min(ir.width, ir.height)
                    NSBezierPath(ovalIn: NSRect(x: c.x - sd / 2, y: c.y - sd / 2, width: sd, height: sd)).fill()
                }
                let d: CGFloat = 18
                let o = NSBezierPath(ovalIn: NSRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
                palette[i].setFill(); o.fill()
                NSColor(white: 1, alpha: 0.28).setStroke(); o.lineWidth = 0.5; o.stroke()
                drawCentered(i == 9 ? "0" : "\(i + 1)", font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                             color: i == 9 ? NSColor(white: 0, alpha: 0.7) : NSColor.white, at: c)
            case .size(let d):
                let p = NSBezierPath(); p.lineWidth = 1.8; p.lineCapStyle = .round
                NSColor.white.setStroke()
                p.move(to: NSPoint(x: c.x - 5, y: c.y)); p.line(to: NSPoint(x: c.x + 5, y: c.y))
                if d > 0 { p.move(to: NSPoint(x: c.x, y: c.y - 5)); p.line(to: NSPoint(x: c.x, y: c.y + 5)) }
                p.stroke()
            }
        }
        let px = sizePx(sizeIdx)
        let label = px < 10000 ? "\(Int(px)) px" : px < 1e6 ? "\(Int(px / 1000))k px" : px < 1e9 ? "\(Int(px / 1e6))M px" : "\(Int(px / 1e9))G px"
        drawCentered(label, font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                     color: .white, at: NSPoint(x: t.label.midX, y: t.label.midY))
    }

    func apply(_ item: Item) {
        switch item {
        case .tool(let k): selectTool(k)
        case .color(let i): colorIdx = i; picked = nil
        case .size(let d): sizeIdx = max(0, min(maxSizeIdx, sizeIdx + d))
        }
        if var c = current, c.kind == .text { c.color = color; c.lw = lineWidth; current = c }
        needsDisplay = true
    }

    // MARK: mouse
    func clamp(_ p: NSPoint) -> NSPoint {
        NSPoint(x: max(0, min(bounds.width, p.x)), y: max(0, min(bounds.height, p.y)))
    }

    func moveRing(to p: NSPoint?) {
        guard let s = shown else { return }
        func rr(_ m: NSPoint) -> NSRect {
            let d = max(6, lineWidth * zoom) + 8
            return NSRect(x: m.x - d / 2, y: m.y - d / 2, width: d, height: d).intersection(s.insetBy(dx: -4, dy: -4))
        }
        if let old = mousePos { setNeedsDisplay(rr(old)) }
        mousePos = p
        if let n = p { setNeedsDisplay(rr(n)) }
    }

    func moveLabel(to p: NSPoint) {
        if let r = labelRect() { setNeedsDisplay(r.insetBy(dx: -12, dy: -12)) }
        mousePos = p
        if let r = labelRect() { setNeedsDisplay(r.insetBy(dx: -12, dy: -12)) }
    }

    override func mouseMoved(with e: NSEvent) {
        guard drawingPhase else { moveLabel(to: convert(e.locationInWindow, from: nil)); return }
        moveRing(to: convert(e.locationInWindow, from: nil))
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if drawingPhase, let t = toolbarLayout(), t.bg.contains(p) {
            for (r, item) in t.items where r.contains(p) { apply(item) }
            return
        }
        if drawingPhase, let s = shown, s.contains(p) {
            if current?.kind == .text { commitText() }          // clicking elsewhere finishes the text
            if tool == .text {
                current = Stroke(kind: .text, color: color, lw: lineWidth, pts: [toContent(p)])
                mousePos = p
                needsDisplay = true
                return
            }
            if tool == .eraser {
                let cp = toContent(p)
                erasing = cp; erasedInDrag = false
                erase(from: cp, to: cp)
                moveRing(to: p)
                return
            }
            if tool == .picker { picking = true; pickColor(at: toContent(p)); return }
            if tool == .fill { fill(at: toContent(p)); return }
            var st = Stroke(kind: tool, color: color, lw: lineWidth, pts: [toContent(p)])
            st.straight = e.modifierFlags.contains(.shift)
            current = st
            mousePos = p
        } else if drawingPhase {
            return   // clicking outside the frame does nothing (never starts a new selection)
        } else {
            selStart = clamp(p)
            sel = nil
            strokes = []
            history = []
            zoom = 1
            pan = .zero
            selecting = true
            stopToolbarLink(); tbPos = nil
            drawingPhase = false
            window?.invalidateCursorRects(for: self)
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if selecting {
            let q = clamp(p)
            sel = NSRect(x: min(selStart.x, q.x), y: min(selStart.y, q.y), width: abs(selStart.x - q.x), height: abs(selStart.y - q.y)).integral
            mousePos = q
            needsDisplay = true
        } else if let last = erasing {
            let cp = toContent(p)
            erase(from: last, to: cp)
            erasing = cp
            moveRing(to: p)
        } else if picking {
            if shown?.contains(p) == true { pickColor(at: toContent(p)) }
        } else if var c = current, c.kind != .text {
            let cp = toContent(p)
            if c.kind == .pen { c.pts.append(cp) } else { c.pts = [c.pts[0], cp] }
            c.straight = e.modifierFlags.contains(.shift)
            current = c
            mousePos = p
            invalidateSel()
        }
    }

    override func mouseUp(with e: NSEvent) {
        if selecting {
            selecting = false
            if let s = sel, s.width >= 4, s.height >= 4 { drawingPhase = true } else { sel = nil }
            mousePos = convert(e.locationInWindow, from: nil)
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        } else if erasing != nil {
            erasing = nil
        } else if picking {
            picking = false
            selectTool(toolBeforePicker)          // straight back to drawing with the new colour
        } else if var c = current, c.kind != .text {
            c.straight = e.modifierFlags.contains(.shift)
            c.pts = points(c)
            c.straight = false
            addStroke(c)
            current = nil
            invalidateSel()
        }
    }

    override func flagsChanged(with e: NSEvent) {
        if current != nil {
            current?.straight = e.modifierFlags.contains(.shift)
            invalidateSel()
        }
    }

    // two-finger scroll = pan, pinch = zoom, two-finger double-tap = toggle zoom
    override func scrollWheel(with e: NSEvent) {
        guard drawingPhase, !selecting else { return }
        setView(zoom: zoom, pan: NSPoint(x: pan.x + e.scrollingDeltaX, y: pan.y + e.scrollingDeltaY))
    }

    override func magnify(with e: NSEvent) {
        guard drawingPhase, !selecting else { return }
        zoomAt(convert(e.locationInWindow, from: nil), to: zoom * (1 + e.magnification))
    }

    override func smartMagnify(with e: NSEvent) {
        guard drawingPhase, !selecting else { return }
        toggleFit()
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 48 {                                   // Tab: park the screenshot in the corner
            if drawingPhase, !picking, erasing == nil, current == nil || current?.kind == .text { onPark?() }
            return
        }
        if var c = current, c.kind == .text {
            if e.keyCode == 53 { handleEscape(); return }
            if e.keyCode == 36 || e.keyCode == 76 {
                if e.modifierFlags.contains(.shift) { c.text += "\n"; current = c; invalidateSel() } else { commitText() }
                return
            }
            if e.keyCode == 51 { if !c.text.isEmpty { c.text.removeLast(); current = c; invalidateSel() }; return }
            if e.modifierFlags.contains(.command) {
                if e.charactersIgnoringModifiers == "v", let str = NSPasteboard.general.string(forType: .string) { c.text += str; current = c; invalidateSel() }
                return
            }
            if let chs = e.characters, !chs.isEmpty,
               chs.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 && !(0xF700...0xF8FF).contains($0.value) }) {
                c.text += chs; current = c; invalidateSel()
            }
            return
        }
        if e.keyCode == 36 || e.keyCode == 76 { handleReturn(); return }
        if e.keyCode == 53 { handleEscape(); return }
        guard let ch = e.charactersIgnoringModifiers?.lowercased() else { return }
        if e.modifierFlags.contains(.command) {
            if ch == "z" { undo() }
            return
        }
        if let n = Int(ch), n >= 0, n <= 9 { colorIdx = n == 0 ? 9 : n - 1; picked = nil }
        else if ch == "w" { sizeIdx = min(maxSizeIdx, sizeIdx + 1) }
        else if ch == "s" { sizeIdx = max(0, sizeIdx - 1) }
        else if ch == "p" || ch == "q" { selectTool(.pen) }
        else if ch == "a" { selectTool(.arrow) }
        else if ch == "r" { selectTool(.rect) }
        else if ch == "c" { selectTool(.circle) }
        else if ch == "t" { selectTool(.text) }
        else if ch == "f" { selectTool(.fill) }
        else if ch == "i" { selectTool(.picker) }
        else if ch == "e" { selectTool(.eraser) }
        else { return }
        needsDisplay = true
    }

    // MARK: output (always the originally selected region at full resolution)
    func flattened() -> NSBitmapImageRep? {
        guard let s = sel else { return nil }
        let scale = pxScale
        let ow = Int((s.width * scale).rounded()), oh = Int((s.height * scale).rounded())
        guard ow > 0, oh > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: ow, pixelsHigh: oh,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let base = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = s.size
        let cg = base.cgContext
        cg.translateBy(x: 0, y: CGFloat(oh))
        cg.scaleBy(x: scale, y: -scale)
        cg.translateBy(x: -s.minX, y: -s.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        drawContent(bounds)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Small always-on-top picture of the parked screenshot (bottom right corner).
final class ThumbPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    let thumb: ThumbView
    init(frame: NSRect, image: CGImage, corner: CGFloat) {
        thumb = ThumbView(frame: NSRect(origin: .zero, size: frame.size), image: image, corner: corner)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = thumb
    }
}

final class ThumbView: NSView {
    var onEdit: (() -> Void)?, onCopy: (() -> Void)?, onDiscard: (() -> Void)?
    var onDragBegan: (() -> Void)?, onDragMoved: ((NSRect) -> Void)?, onDragEnded: (() -> Void)?
    let closeButton = NSView()
    private var downOnClose = false
    private var didDrag = false
    private var dragMouse = NSPoint.zero, dragOrigin = NSPoint.zero

    init(frame: NSRect, image: CGImage, corner: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        layer?.contents = image
        layer?.contentsGravity = .resize
        layer?.minificationFilter = .trilinear
        layer?.magnificationFilter = .linear
        layer?.masksToBounds = true
        layer?.cornerRadius = corner
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.75).cgColor
        closeButton.wantsLayer = true
        closeButton.frame = NSRect(x: 8, y: frame.height - 28, width: 20, height: 20)
        closeButton.autoresizingMask = [.maxXMargin, .minYMargin]
        closeButton.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.78).cgColor
        closeButton.layer?.cornerRadius = 10
        closeButton.layer?.borderWidth = 0.5
        closeButton.layer?.borderColor = NSColor(white: 1, alpha: 0.35).cgColor
        closeButton.alphaValue = 0
        let cross = CAShapeLayer()
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 6.5, y: 6.5)); path.addLine(to: CGPoint(x: 13.5, y: 13.5))
        path.move(to: CGPoint(x: 13.5, y: 6.5)); path.addLine(to: CGPoint(x: 6.5, y: 13.5))
        cross.path = path
        cross.strokeColor = NSColor.white.cgColor
        cross.lineWidth = 1.6
        cross.lineCap = .round
        closeButton.layer?.addSublayer(cross)
        addSubview(closeButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setCorner(_ r: CGFloat, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        guard let l = layer else { return }
        let a = CABasicAnimation(keyPath: "cornerRadius")
        a.fromValue = l.cornerRadius; a.toValue = r; a.duration = duration; a.timingFunction = timing
        l.cornerRadius = r
        l.add(a, forKey: "cornerRadius")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }
    override func mouseEntered(with e: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.15; closeButton.animator().alphaValue = 1 } }
    override func mouseExited(with e: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; closeButton.animator().alphaValue = 0 } }
    override func mouseDown(with e: NSEvent) {
        downOnClose = closeButton.frame.insetBy(dx: -4, dy: -4).contains(convert(e.locationInWindow, from: nil))
        didDrag = false
        dragMouse = NSEvent.mouseLocation
        dragOrigin = window?.frame.origin ?? .zero
    }
    override func mouseDragged(with e: NSEvent) {
        guard !downOnClose, let w = window else { return }
        let m = NSEvent.mouseLocation
        if !didDrag {
            guard hypot(m.x - dragMouse.x, m.y - dragMouse.y) > 4 else { return }     // a click is not a drag
            didDrag = true
            onDragBegan?()
            NSCursor.closedHand.push()
        }
        w.setFrameOrigin(NSPoint(x: dragOrigin.x + m.x - dragMouse.x, y: dragOrigin.y + m.y - dragMouse.y))
        onDragMoved?(w.frame)
    }
    override func mouseUp(with e: NSEvent) {
        if didDrag { didDrag = false; NSCursor.pop(); onDragEnded?(); return }
        let p = convert(e.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if downOnClose { if closeButton.frame.insetBy(dx: -4, dy: -4).contains(p) { onDiscard?() } } else { onEdit?() }
    }
    override func rightMouseDown(with e: NSEvent) {
        let m = NSMenu()
        for (title, sel) in [("Continue editing", #selector(menuEdit)), ("Copy to clipboard", #selector(menuCopy)), ("Discard", #selector(menuDiscard))] {
            m.addItem(withTitle: title, action: sel, keyEquivalent: "").target = self
        }
        NSMenu.popUpContextMenu(m, with: e, for: self)
    }
    @objc func menuEdit() { onEdit?() }
    @objc func menuCopy() { onCopy?() }
    @objc func menuDiscard() { onDiscard?() }
}

var hotKeyAction: ((UInt32) -> Void)?

/// One screenshot: its full-screen editing overlay and, while parked, its little always-on-top thumbnail.
final class Session {
    let canvas: Canvas
    let window: Panel
    var thumb: ThumbPanel?
    var base = NSRect.zero          // where the thumbnail wants to be (before the Dock gets out of the way)
    var target = NSRect.zero        // where it is heading / resting now
    var parked = false
    var esc: [Int: Int] = [:]   // escape direction chosen per obstacle (sticky, so corners cannot make it flip back and forth)
    var pos: NSPoint?               // exact (sub-point) position while easing; window frames themselves are rounded
    var flying = false              // a park / unpark glide owns the thumbnail right now
    init(canvas: Canvas, window: Panel) { self.canvas = canvas; self.window = window }
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var status: NSStatusItem!
    let finderCut = FinderCut()
    var finderCutItem: NSMenuItem!
    var trustTimer: Timer?
    var finderCutOn: Bool { ud.object(forKey: "finderCut") as? Bool ?? true }
    var busy = false                     // a capture is being taken or an overlay is up
    var active: Session?                 // the screenshot being edited right now
    var parkedSessions: [Session] = []   // any number of parked screenshots
    var animating = false                // a park / unpark glide is running
    var dragging = false
    var dockShowing = false
    var dockTimer: Timer?
    let dockExtent: CGFloat = 72         // estimated height of the Dock; macOS does not tell other apps its exact size
    let glide = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)     // fast start, long soft landing
    let glideTime: CFTimeInterval = 0.45

    func applicationDidFinishLaunching(_ n: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "pencil.tip.crop.circle", accessibilityDescription: "QuickMarkup")
        let m = NSMenu()
        m.addItem(withTitle: "Capture", action: #selector(capture), keyEquivalent: "").target = self
        finderCutItem = m.addItem(withTitle: "", action: #selector(toggleFinderCut), keyEquivalent: "")
        finderCutItem.target = self
        m.delegate = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit QuickMarkup", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = m
        menuNeedsUpdate(m)
        if finderCutOn { enableFinderCut() }

        hotKeyAction = { [weak self] id in
            switch id {
            case 1: self?.capture()
            case 2: self?.active?.canvas.handleEscape()
            case 3: self?.active?.canvas.handleReturn()
            default: break
            }
        }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
            var hk = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { hotKeyAction?(id) }
            return noErr
        }, 1, &spec, nil, nil)
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(ud.object(forKey: "hotkeyKey") as? Int ?? kVK_ANSI_2), UInt32(cmdKey | shiftKey),
                            EventHotKeyID(signature: OSType(0x514D4B31), id: 1),
                            GetApplicationEventTarget(), 0, &ref)
    }

    // MARK: Cmd+X in Finder
    func menuNeedsUpdate(_ menu: NSMenu) {
        let waiting = finderCutOn && !finderCut.running
        finderCutItem.title = waiting ? "Cut Files with ⌘X: Allow in Accessibility…" : "Cut Files with ⌘X in Finder"
        finderCutItem.state = !finderCutOn ? .off : waiting ? .mixed : .on
    }

    /// Asks for the permission if needed and starts as soon as it is granted.
    func enableFinderCut() {
        let ask = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(ask) { finderCut.start() }
        trustTimer?.invalidate(); trustTimer = nil
        guard !finderCut.running else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            self?.finderCut.start()
            if self?.finderCut.running != false { t.invalidate() }
        }
    }

    @objc func toggleFinderCut() {
        if finderCutOn && !finderCut.running { enableFinderCut(); return }
        ud.set(!finderCutOn, forKey: "finderCut")
        if finderCutOn { enableFinderCut() } else { trustTimer?.invalidate(); finderCut.stop() }
    }

    // While an overlay is up, Esc and Return are registered as system hotkeys, so they work on the very
    // first press even if the overlay window has not become the key window yet.
    var overlayKeys: [EventHotKeyRef] = []
    func registerOverlayKeys() {
        guard overlayKeys.isEmpty else { return }
        for (code, id) in [(kVK_Escape, 2), (kVK_Return, 3), (kVK_ANSI_KeypadEnter, 3)] {
            var r: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(code), 0, EventHotKeyID(signature: OSType(0x514D4B31), id: UInt32(id)),
                                   GetApplicationEventTarget(), 0, &r) == noErr, let r = r { overlayKeys.append(r) }
        }
    }
    func unregisterOverlayKeys() {
        overlayKeys.forEach { UnregisterEventHotKey($0) }
        overlayKeys = []
    }

    /// Where the selected picture is on screen right now (AppKit screen coordinates).
    func screenRect(of canvas: Canvas) -> NSRect? {
        guard let s = canvas.shown, let w = canvas.window else { return nil }
        let f = w.frame
        return NSRect(x: f.minX + s.minX, y: f.maxY - s.maxY, width: s.width, height: s.height)
    }

    // MARK: where parked thumbnails live
    // Every thumbnail has a wish position (`base`). New ones wish for the bottom right corner. The layout then keeps every
    // thumbnail one margin (20 pt, the same as the distance to the screen edge) away from all others, like magnets
    // that repel: the newest (or the one you are dragging) holds its place and older ones are pushed away.
    let margin: CGFloat = 20
    var draggedSession: Session?
    var thumbLink: CADisplayLink?
    var thumbLast: CFTimeInterval = 0
    var thumbQuiet = 0
    var activity: NSObjectProtocol?      // keeps macOS from throttling (App Nap) the app while thumbnails glide

    func screen(at r: NSRect) -> NSScreen {
        let c = NSPoint(x: r.midX, y: r.midY)
        return NSScreen.screens.first { NSMouseInRect(c, $0.frame, false) } ?? NSScreen.main!
    }
    func thumbSize(for size: NSSize) -> NSSize {
        var k = min(1, 300 / size.width, 220 / size.height)
        k = max(k, min(1, 72 / max(1, min(size.width, size.height))))
        return NSSize(width: max(24, (size.width * k).rounded()), height: max(24, (size.height * k).rounded()))
    }
    func spawnFrame(size: NSSize, on scr: NSScreen) -> NSRect {
        let vf = scr.visibleFrame
        return NSRect(x: vf.maxX - margin - size.width, y: vf.minY + margin, width: size.width, height: size.height)
    }
    func clampToScreen(_ r: NSRect) -> NSRect {
        let vf = screen(at: r).visibleFrame.insetBy(dx: 6, dy: 6)
        var o = r
        o.origin.x = max(vf.minX, min(o.origin.x, vf.maxX - o.width))
        o.origin.y = max(vf.minY, min(o.origin.y, vf.maxY - o.height))
        return o
    }
    /// Magnet: close to a corner or edge margin of the usable area, it settles exactly on it.
    func snapped(_ r: NSRect) -> NSRect {
        var o = clampToScreen(r)
        let vf = screen(at: o).visibleFrame, pull: CGFloat = 36
        if abs(o.minX - (vf.minX + margin)) < pull { o.origin.x = vf.minX + margin }
        if abs(o.maxX - (vf.maxX - margin)) < pull { o.origin.x = vf.maxX - margin - o.width }
        if abs(o.minY - (vf.minY + margin)) < pull { o.origin.y = vf.minY + margin }
        if abs(o.maxY - (vf.maxY - margin)) < pull { o.origin.y = vf.maxY - margin - o.height }
        return o
    }

    /// Where a thumbnail may rest: the usable screen minus one margin on every side (and minus the Dock while it is up).
    func restArea(for r: NSRect) -> NSRect {
        let scr = screen(at: r), f = scr.frame
        var a = scr.visibleFrame.insetBy(dx: margin, dy: margin)
        if dockShowing {
            switch dockEdge() {
            case "left":  a.origin.x = max(a.minX, f.minX + dockExtent + 8); a.size.width = scr.visibleFrame.maxX - margin - a.minX
            case "right": a.size.width = min(a.maxX, f.maxX - dockExtent - 8) - a.minX
            default:      a.origin.y = max(a.minY, f.minY + dockExtent + 8); a.size.height = scr.visibleFrame.maxY - margin - a.minY
            }
        }
        return a
    }
    func tooClose(_ a: NSRect, _ b: NSRect) -> Bool {
        a.minX < b.maxX + margin - 0.01 && b.minX < a.maxX + margin - 0.01 && a.minY < b.maxY + margin - 0.01 && b.minY < a.maxY + margin - 0.01
    }
    func clamp(_ r: NSRect, to a: NSRect) -> NSRect {
        var o = r
        o.origin.x = max(a.minX, min(o.origin.x, a.maxX - o.width))
        o.origin.y = max(a.minY, min(o.origin.y, a.maxY - o.height))
        return o
    }
    // MARK: particle simulation
    // Thumbnails are soft particles. Dragged / arriving ones are fixed obstacles. Everything else is pushed out of their
    // margin zone a little each frame (never a jump), is pulled back toward its wish spot when nothing is in the way,
    // and is kept inside the usable screen. Because it is stepped continuously, motion is always smooth.
    func relayout(dragged: Session? = nil) { startThumbLink() }

    /// How deep `a` sits inside the keep-apart zone around `b` (negative = just outside it), and the cheapest direction
    /// to leave it in. Directions that would squeeze `a` against the edge of its area are avoided when another one has room.
    func intrusion(_ a: NSRect, _ b: NSRect, area: NSRect, prefer: Int?) -> (pen: CGFloat, dx: CGFloat, dy: CGFloat, dir: Int)? {
        let px = min(a.maxX + margin - b.minX, b.maxX + margin - a.minX)
        let py = min(a.maxY + margin - b.minY, b.maxY + margin - a.minY)
        guard px > -0.5, py > -0.5 else { return nil }
        // need to move: left, right, down, up
        let options: [(need: CGFloat, dx: CGFloat, dy: CGFloat, room: CGFloat)] = [
            (a.maxX + margin - b.minX, -1, 0, a.minX - area.minX),
            (b.maxX + margin - a.minX, 1, 0, area.maxX - a.maxX),
            (a.maxY + margin - b.minY, 0, -1, a.minY - area.minY),
            (b.maxY + margin - a.minY, 0, 1, area.maxY - a.maxY),
        ]
        var idx: Int
        if let p = prefer, options[p].room >= 1 || options[p].need <= 0 {
            idx = p                                                              // keep going the way we started
        } else {
            let roomy = options.indices.filter { options[$0].room >= min(options[$0].need, 40) }
            idx = (roomy.isEmpty ? Array(options.indices) : roomy).min { options[$0].need < options[$1].need }!
        }
        let o = options[idx]
        return (max(o.need, 0), o.dx, o.dy, idx)
    }

    func startThumbLink() {
        guard thumbLink == nil else { return }
        let l = (NSScreen.main ?? NSScreen.screens[0]).displayLink(target: self, selector: #selector(tickThumbs(_:)))
        l.add(to: .main, forMode: .common)
        thumbLast = CACurrentMediaTime()
        thumbLink = l
        thumbQuiet = 0
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Gliding thumbnails")
    }
    func stopThumbLink() {
        thumbLink?.invalidate(); thumbLink = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    @objc func tickThumbs(_ link: CADisplayLink) {
        let dt = max(0.001, min(0.05, link.timestamp - thumbLast))
        thumbLast = link.timestamp
        let all = parkedSessions.filter { $0.thumb != nil }
        let dyn = all.filter { !$0.flying && $0 !== draggedSession }
        var fixed: [NSRect] = all.filter { $0.flying }.map { $0.target }          // arriving ones count at their destination
        if let d = draggedSession?.thumb { fixed.append(d.frame) }
        for s in dyn {                                                           // follow anything else that moved a thumbnail
            let f = s.thumb!.frame.origin
            if s.pos == nil || abs(s.pos!.x - f.x) > 1 || abs(s.pos!.y - f.y) > 1 { s.pos = f }
        }
        let steps = 3, h = CGFloat(dt) / CGFloat(steps)
        let pairGain = 1 - exp(-h * 120), wallGain = 1 - exp(-h * 14), homeGain = 1 - exp(-h * 7)
        let cap = 3000 * h                                                       // nothing ever moves faster than 3000 pt/s
        var moved: CGFloat = 0
        for _ in 0..<steps {
            let rects = dyn.map { NSRect(origin: $0.pos!, size: $0.thumb!.frame.size) }
            var corr = [NSPoint](repeating: .zero, count: dyn.count)
            for i in dyn.indices {
                let r = rects[i], area = restArea(for: dyn[i].base)
                var touching = false
                var seen = Set<Int>()
                func push(_ o: NSRect, _ key: Int) {
                    guard let c = intrusion(r, o, area: area, prefer: dyn[i].esc[key]) else { return }
                    dyn[i].esc[key] = c.dir; seen.insert(key)
                    touching = true
                    if c.pen > 0 {
                        let m = min(c.pen * pairGain, cap)
                        corr[i].x += c.dx * m; corr[i].y += c.dy * m
                    }
                }
                for j in dyn.indices where j > i { push(rects[j], j) }           // newer ones keep their place, older give way
                for (k, o) in fixed.enumerated() { push(o, 1000 + k) }
                dyn[i].esc = dyn[i].esc.filter { seen.contains($0.key) }          // forget directions once clear of that obstacle
                if r.minX < area.minX { corr[i].x += (area.minX - r.minX) * wallGain }
                if r.maxX > area.maxX { corr[i].x -= (r.maxX - area.maxX) * wallGain }
                if r.minY < area.minY { corr[i].y += (area.minY - r.minY) * wallGain }
                if r.maxY > area.maxY { corr[i].y -= (r.maxY - area.maxY) * wallGain }
                if !touching {                                                    // free: drift back toward the wish spot
                    let goal = clamp(dyn[i].base, to: area)
                    let dist = hypot(goal.minX - r.minX, goal.minY - r.minY)
                    let want = min(1000 * h, max(dist * homeGain, min(dist, 80 * h)))      // eases in, never stalls short of the spot
                    let d = dist > 0 ? NSPoint(x: (goal.minX - r.minX) / dist * want, y: (goal.minY - r.minY) / dist * want) : .zero
                    corr[i].x += d.x; corr[i].y += d.y
                }
                let len = hypot(corr[i].x, corr[i].y)
                if len > cap { corr[i].x *= cap / len; corr[i].y *= cap / len }
            }
            for i in dyn.indices {
                let area = restArea(for: dyn[i].base), sz = dyn[i].thumb!.frame.size
                var np = NSPoint(x: dyn[i].pos!.x + corr[i].x, y: dyn[i].pos!.y + corr[i].y)
                np.x = min(max(np.x, area.minX), max(area.minX, area.maxX - sz.width))       // never leaves the screen margin
                np.y = min(max(np.y, area.minY), max(area.minY, area.maxY - sz.height))
                let cur = dyn[i].pos!, step = hypot(np.x - cur.x, np.y - cur.y)
                if step > cap { np = NSPoint(x: cur.x + (np.x - cur.x) * cap / step, y: cur.y + (np.y - cur.y) * cap / step) }   // clamp stays smooth too
                dyn[i].pos = np
                moved += hypot(corr[i].x, corr[i].y)
            }
        }
        for s in dyn { s.thumb!.setFrameOrigin(NSPoint(x: (s.pos!.x * 2).rounded() / 2, y: (s.pos!.y * 2).rounded() / 2)) }
        if moved < 0.02 && draggedSession == nil && !all.contains(where: { $0.flying }) { thumbQuiet += 1 } else { thumbQuiet = 0 }
        if thumbQuiet > 20 { stopThumbLink() }
    }

    // MARK: the Dock (an auto-hidden Dock slides over the corner when you touch the screen edge)
    func dockEdge() -> String {
        (CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String) ?? "bottom"
    }
    func dockAutoHides() -> Bool {
        (CFPreferencesCopyAppValue("autohide" as CFString, "com.apple.dock" as CFString) as? Bool) ?? false
    }
    func updateDockState() {
        guard !dragging, !animating, !parkedSessions.isEmpty else { return }
        var showing = dockShowing
        if !dockAutoHides() { showing = false }                      // a fixed Dock is already outside the usable area
        else {
            let m = NSEvent.mouseLocation
            let f = screen(at: NSRect(x: m.x, y: m.y, width: 0, height: 0)).frame
            let dist: CGFloat
            switch dockEdge() {
            case "left": dist = m.x - f.minX
            case "right": dist = f.maxX - m.x
            default: dist = m.y - f.minY
            }
            if !showing && dist <= 2 { showing = true }                // touching the edge brings the Dock up
            else if showing && dist > dockExtent + 14 { showing = false }
        }
        if showing != dockShowing { dockShowing = showing; relayout() }
    }
    func startDockWatch() {
        guard dockTimer == nil else { return }
        let tm = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in self?.updateDockState() }
        RunLoop.main.add(tm, forMode: .common)
        dockTimer = tm
    }
    func stopDockWatchIfIdle() {
        if parkedSessions.isEmpty { dockTimer?.invalidate(); dockTimer = nil; dockShowing = false }
    }

    func thumbDragBegan(_ s: Session) {
        dragging = true
        draggedSession = s
        if let i = parkedSessions.firstIndex(where: { $0 === s }) { parkedSessions.append(parkedSessions.remove(at: i)) }   // newest = holds its place
    }
    func thumbDragMoved(_ s: Session, _ frame: NSRect) {
        s.base = frame
        relayout(dragged: s)                  // the others flee while you drag
    }
    func thumbDragEnded(_ s: Session) {
        guard let t = s.thumb else { return }
        dragging = false
        draggedSession = nil
        s.base = snapped(t.frame)
        s.pos = nil
        startThumbLink()                      // the dragged one now glides into the snapped spot, the others make room
    }

    /// Other parked thumbnails step aside while a screenshot is being edited (they would only float above it).
    func hideParked(animated: Bool) {
        for s in parkedSessions {
            guard let t = s.thumb, t.isVisible else { continue }
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.18; t.animator().alphaValue = 0 },
                                                     completionHandler: { if self.active != nil { t.orderOut(nil) } })
            } else { t.alphaValue = 0; t.orderOut(nil) }
        }
    }
    func showParked() {
        for s in parkedSessions {
            guard let t = s.thumb else { continue }
            if !t.isVisible { t.alphaValue = 0; t.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.25; t.animator().alphaValue = 1 }
        }
    }

    // MARK: park / unpark / finish
    func makeThumb(for s: Session, from start: NSRect, image cg: CGImage) -> ThumbPanel {
        let t = ThumbPanel(frame: start, image: cg, corner: 0)
        t.thumb.onEdit = { [weak self, weak s] in if let s = s { self?.unpark(s) } }
        t.thumb.onDiscard = { [weak self, weak s] in if let s = s { self?.finishParked(s, copy: false) } }
        t.thumb.onCopy = { [weak self, weak s] in if let s = s { self?.finishParked(s, copy: true) } }
        t.thumb.onDragBegan = { [weak self, weak s] in if let s = s { self?.thumbDragBegan(s) } }
        t.thumb.onDragMoved = { [weak self, weak s] f in if let s = s { self?.thumbDragMoved(s, f) } }
        t.thumb.onDragEnded = { [weak self, weak s] in if let s = s { self?.thumbDragEnded(s) } }
        return t
    }

    func park() {
        guard !animating, let s = active, s.canvas.drawingPhase, let start = screenRect(of: s.canvas) else { return }
        let canvas = s.canvas, w = s.window
        canvas.commitText()
        guard let cg = canvas.flattened()?.cgImage else { return }
        let sz = thumbSize(for: start.size)
        s.base = spawnFrame(size: sz, on: w.screen ?? NSScreen.main!)       // new ones always start in the bottom right corner
        let t = makeThumb(for: s, from: start, image: cg)
        s.thumb = t
        s.flying = true
        parkedSessions.append(s)                                           // newest: it keeps the corner, the others make room
        let target = s.base
        s.target = target
        startThumbLink()
        animating = true
        canvas.hideSelContent = true                  // the outline must not stay behind: the thumbnail carries its own
        canvas.fadeChrome(to: 0, duration: 0.12)
        unregisterOverlayKeys()                       // Esc / Return must go back to the other apps
        canvas.stopToolbarLink()
        t.orderFrontRegardless()                      // sits exactly on top of the picture, so nothing jumps
        t.thumb.setCorner(12, duration: glideTime, timing: glide)
        showParked()                                  // the others fade back in and glide aside while this one arrives
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = glideTime
            ctx.timingFunction = glide
            ctx.allowsImplicitAnimation = true
            t.animator().setFrame(target, display: true)
            w.animator().alphaValue = 0               // the frozen screen melts away, the real one shows through
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            w.orderOut(nil)
            t.invalidateShadow()
            s.parked = true
            s.flying = false
            s.pos = nil
            if self.active === s { self.active = nil }
            self.busy = false
            self.animating = false
            self.startDockWatch()
            self.startThumbLink()
        })
        NSApp.deactivate()                            // keyboard focus back to the app you were using
    }

    func unpark(_ s: Session) {
        guard s.parked, !animating, active == nil, !busy, let t = s.thumb,
              let target = screenRect(of: s.canvas) else { return }
        let canvas = s.canvas, w = s.window
        animating = true
        busy = true
        active = s
        s.flying = true
        parkedSessions.removeAll { $0 === s }
        hideParked(animated: true)
        relayout()                                    // the others close the gap (unseen: they are fading out)
        canvas.live = true                            // outside the frame: the real screen, not the old picture
        canvas.chromeTimer?.invalidate(); canvas.chrome = 0                       // no outline / toolbar until it has landed
        canvas.hideSelContent = true                  // the flying thumbnail is the picture until it lands
        canvas.needsDisplay = true
        w.alphaValue = 0
        registerOverlayKeys()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(canvas)
        t.orderFrontRegardless()
        w.invalidateCursorRects(for: canvas)
        t.thumb.setCorner(0, duration: glideTime, timing: glide)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = glideTime
            ctx.timingFunction = glide
            ctx.allowsImplicitAnimation = true
            t.animator().setFrame(target, display: true)
            w.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            canvas.hideSelContent = false
            canvas.needsDisplay = true
            canvas.displayIfNeeded()
            canvas.fadeChrome(to: 1, duration: 0.22)   // outline and toolbar fade in once it has landed
            t.orderOut(nil)
            s.thumb = nil
            s.parked = false
            s.flying = false
            self?.animating = false
            self?.stopDockWatchIfIdle()
            canvas.mousePos = canvas.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        })
    }

    /// Done with a parked screenshot without editing it again (copy it, or throw it away). The others glide into the gap.
    func finishParked(_ s: Session, copy: Bool) {
        guard s.parked, let t = s.thumb else { return }
        if copy { copyToClipboard(s.canvas) }
        s.flying = true
        parkedSessions.removeAll { $0 === s }
        relayout()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            t.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            t.orderOut(nil)
            s.thumb = nil
            s.parked = false
            self?.stopDockWatchIfIdle()
        })
    }

    func copyToClipboard(_ canvas: Canvas) {
        guard let rep = canvas.flattened(), let png = rep.representation(using: .png, properties: [:]) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(png, forType: .png)
        captureSound?.stop(); captureSound?.play()
    }

    @objc func capture() {
        guard !busy, !animating else { return }
        busy = true
        hideParked(animated: false)                   // parked thumbnails must not end up inside the new screenshot
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
        let f = screen.frame
        let cgY = NSScreen.screens[0].frame.height - f.maxY
        let tmp = NSTemporaryDirectory() + "qm-\(UUID().uuidString).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(cgY)),\(Int(f.width)),\(Int(f.height))", tmp]
        do { try p.run(); p.waitUntilExit() } catch { busy = false; showParked(); return }
        show(tmp, screen: screen)
    }

    func show(_ path: String, screen: NSScreen) {
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let data = FileManager.default.contents(atPath: path),
              let rep = NSBitmapImageRep(data: data),
              let img = NSImage(data: data) else { busy = false; showParked(); return }
        let f = screen.frame
        let canvas = Canvas(image: img, pixelsWide: rep.pixelsWide, size: f.size)
        let w = Panel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .screenSaver
        w.hasShadow = false
        w.isOpaque = false                  // the picture is drawn opaque; see-through only after a park
        w.backgroundColor = .clear
        w.acceptsMouseMovedEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.contentView = canvas
        w.isReleasedWhenClosed = false
        let s = Session(canvas: canvas, window: w)
        canvas.onDone = { [weak self, weak s] ok in
            guard let self = self else { return }
            self.unregisterOverlayKeys()
            if ok { self.copyToClipboard(canvas) }
            w.orderOut(nil)
            if self.active === s { self.active = nil }
            self.busy = false
            self.showParked()
        }
        canvas.onPark = { [weak self] in self?.park() }
        active = s
        registerOverlayKeys()
        NSApp.activate(ignoringOtherApps: true)
        w.setFrame(f, display: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(canvas)
        canvas.mousePos = canvas.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        w.invalidateCursorRects(for: canvas)
    }
}


// MARK: - Finder cut and paste (Windows-style Cmd+X)
// Finder can move files (Cmd+C, then Cmd+Option+V) but has no Cmd+X for them. An event tap turns Cmd+X into
// Cmd+C, remembers what that put on the clipboard, and turns the next Cmd+V into Cmd+Option+V ("Move Item Here").
// Needs the Accessibility permission. Text fields (renaming, search) keep the normal shortcuts.
final class FinderCut {
    var pasteboard = NSPasteboard.general
    /// True when the keys go to files in Finder, not to a text field or to another app.
    var filesFocused: () -> Bool = FinderCut.finderFilesFocused
    /// Types a shortcut for the user. A new keystroke, because Finder ignores one that was rewritten in place.
    var send: (Int, CGEventFlags) -> Void = FinderCut.type
    private static let ownEvent: Int64 = 0x514D4B31
    private(set) var cutCount: Int?      // clipboard change count that holds the cut files
    private var pendingFrom: Int?        // change count before Finder answered our Cmd+C
    private var swallowRepeat = false    // a held Cmd+V must not paste a second time
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var running: Bool { tap != nil }

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let callback: CGEventTapCallBack = { _, type, event, ref in
            let me = Unmanaged<FinderCut>.fromOpaque(ref!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                // never keep a tap alive without permission
                if AXIsProcessTrusted(), let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) } else { me.stop() }
                return Unmanaged.passUnretained(event)
            }
            return me.handle(event).map { Unmanaged.passUnretained($0) }
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                                        callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil; source = nil; cutCount = nil; pendingFrom = nil
    }

    static func type(_ code: Int, _ flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: ownEvent)
            e.post(tap: .cgSessionEventTap)
        }
    }

    /// Returns the event to deliver, or nil to drop it (when another keystroke is sent in its place).
    func handle(_ e: CGEvent) -> CGEvent? {
        if e.getIntegerValueField(.eventSourceUserData) == FinderCut.ownEvent { return e }
        let mods = e.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        guard mods == .maskCommand,
              let key = NSEvent(cgEvent: e)?.charactersIgnoringModifiers?.lowercased(),
              key == "x" || key == "c" || key == "v" else { return e }
        let isRepeat = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if key == "v" && isRepeat && swallowRepeat { return nil }
        swallowRepeat = false
        guard filesFocused() else { return e }
        switch key {
        case "x":
            if isRepeat { return nil }
            cutCount = nil
            pendingFrom = pasteboard.changeCount
            awaitCopy(tries: 60)
            send(kVK_ANSI_C, .maskCommand)
            return nil
        case "c":                        // a plain copy cancels the cut
            cutCount = nil; pendingFrom = nil
        default:
            confirmCopy()
            guard let cut = cutCount, cut == pasteboard.changeCount else { return e }
            cutCount = nil; swallowRepeat = true
            send(kVK_ANSI_V, [.maskCommand, .maskAlternate])
            clearAfterMove(cut)
            return nil
        }
        return e
    }

    /// Finder fills the clipboard a moment after the keystroke. Nothing selected means nothing arrives.
    private func awaitCopy(tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, self.pendingFrom != nil else { return }
            self.confirmCopy()
            if self.pendingFrom == nil { return }
            if tries > 1 { self.awaitCopy(tries: tries - 1) } else { self.pendingFrom = nil }
        }
    }

    private func confirmCopy() {
        guard let before = pendingFrom, pasteboard.changeCount != before,
              pasteboard.availableType(from: [.fileURL]) != nil else { return }
        cutCount = pasteboard.changeCount
        pendingFrom = nil
    }

    /// Like Windows: cut files paste once. (Finder has read the clipboard long before this runs.)
    private func clearAfterMove(_ count: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let pb = self?.pasteboard, pb.changeCount == count else { return }
            pb.clearContents()
        }
    }

    static func finderFilesFocused() -> Bool {
        guard NSApp.keyWindow == nil,        // QuickMarkup's own overlay is not typing into Finder
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == "com.apple.finder" else { return false }
        let finder = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(finder, 0.2)
        var focused: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(finder, kAXFocusedUIElementAttribute as CFString, &focused)
        if err == .noValue { return true }
        guard err == .success, let el = focused else { return false }   // unsure: leave the keys alone
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXRoleAttribute as CFString, &role) == .success,
              let r = role as? String else { return false }
        return ![kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(r)
    }
}

// MARK: - README screenshots (renders the real UI onto a fake desktop; needs no permissions)
func renderDemo(_ dir: String) {
    _ = NSApplication.shared
    let W: CGFloat = 1280, H: CGFloat = 800
    let pxW = Int(W * 2), pxH = Int(H * 2)

    func makeRep() -> NSBitmapImageRep {
        let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH, bitsPerSample: 8, samplesPerPixel: 4,
                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return r
    }
    func flipped(_ rep: NSBitmapImageRep) -> NSGraphicsContext {
        let cg = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
        cg.translateBy(x: 0, y: CGFloat(pxH))
        cg.scaleBy(x: 2, y: -2)
        return NSGraphicsContext(cgContext: cg, flipped: true)
    }
    func text(_ t: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ col: NSColor = NSColor(white: 0.15, alpha: 1)) {
        NSAttributedString(string: t, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: col]).draw(at: NSPoint(x: x, y: y))
    }

    // fake desktop with a dashboard window
    let bgRep = makeRep()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = flipped(bgRep)
    NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.2, blue: 0.45, alpha: 1), ending: NSColor(srgbRed: 0.62, green: 0.32, blue: 0.62, alpha: 1))!
        .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: 35)
    let win = NSRect(x: 100, y: 60, width: 1080, height: 690)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow(); sh.shadowBlurRadius = 30; sh.shadowColor = NSColor.black.withAlphaComponent(0.35); sh.shadowOffset = NSSize(width: 0, height: -10); sh.set()
    NSColor.white.setFill(); NSBezierPath(roundedRect: win, xRadius: 12, yRadius: 12).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor(white: 0.95, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: win.minX, y: win.minY, width: win.width, height: 44), xRadius: 12, yRadius: 12).fill()
    NSRect(x: win.minX, y: win.minY + 30, width: win.width, height: 14).fill()
    for (i, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
        c.setFill(); NSBezierPath(ovalIn: NSRect(x: win.minX + 18 + CGFloat(i) * 22, y: win.minY + 15, width: 13, height: 13)).fill()
    }
    text("Q3 Sales Dashboard", win.midX - 70, win.minY + 13, 14, .semibold)
    NSColor(white: 0.97, alpha: 1).setFill(); NSRect(x: win.minX, y: win.minY + 44, width: 170, height: win.height - 44).fill()
    for i in 0..<7 {
        NSColor(white: i == 1 ? 0.78 : 0.86, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: win.minX + 24, y: win.minY + 80 + CGFloat(i) * 38, width: 110 - CGFloat(i % 3) * 20, height: 12), xRadius: 6, yRadius: 6).fill()
    }
    text("Revenue by region", 300, 118, 24, .bold)
    text("Quarter to date, in millions", 300, 152, 13, .regular, NSColor(white: 0.5, alpha: 1))
    let heights: [CGFloat] = [150, 210, 180, 330, 240, 120]
    let names = ["NA", "EMEA", "APAC", "LATAM", "DACH", "ANZ"]
    for (i, h) in heights.enumerated() {
        let x = 310 + CGFloat(i) * 88
        NSColor(srgbRed: 0.25, green: 0.5, blue: 0.95, alpha: i == 3 ? 1 : 0.55).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: 590 - h, width: 60, height: h), xRadius: 5, yRadius: 5).fill()
        text(names[i], x + 8, 600, 12, .regular, NSColor(white: 0.45, alpha: 1))
    }
    NSColor(white: 0.85, alpha: 1).setFill(); NSRect(x: 290, y: 590, width: 560, height: 1).fill()
    for i in 0..<8 {
        NSColor(white: 0.9, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 900, y: 150 + CGFloat(i) * 34, width: i % 3 == 2 ? 150 : 220, height: 11), xRadius: 5.5, yRadius: 5.5).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    bgRep.size = NSSize(width: W, height: H)
    let bg = NSImage(size: NSSize(width: W, height: H))
    bg.addRepresentation(bgRep)

    func scene(_ name: String, _ config: (Canvas) -> Void) {
        let c = Canvas(image: bg, pixelsWide: pxW, size: NSSize(width: W, height: H))
        c.drawingPhase = true
        config(c)
        let out = makeRep()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flipped(out)
        c.draw(c.bounds)
        NSGraphicsContext.restoreGraphicsState()
        out.size = NSSize(width: W, height: H)
        try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name))
    }
    func wavy(_ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat) -> [NSPoint] {
        stride(from: x0, through: x1, by: 4).map { NSPoint(x: $0, y: y + 4 * sin($0 / 9)) }
    }

    // 1: select + draw
    scene("select-and-draw.png") { c in
        c.sel = NSRect(x: 270, y: 90, width: 620, height: 540)
        c.strokes = [
            Stroke(kind: .circle, color: palette[0], lw: 5, pts: [NSPoint(x: 535, y: 200), NSPoint(x: 675, y: 330)]),
            Stroke(kind: .arrow, color: palette[0], lw: 5, pts: [NSPoint(x: 800, y: 190), NSPoint(x: 685, y: 262)]),
            Stroke(kind: .pen, color: palette[5], lw: 4, pts: wavy(300, 505, 152 + 22)),
        ]
        c.mousePos = NSPoint(x: 700, y: 400)
    }
    // 2: the whole square zoomed to fill the display
    scene("zoom-and-pan.png") { c in
        c.sel = NSRect(x: 270, y: 90, width: 620, height: 540)
        c.strokes = [
            Stroke(kind: .circle, color: palette[0], lw: 5, pts: [NSPoint(x: 535, y: 200), NSPoint(x: 675, y: 330)]),
            Stroke(kind: .arrow, color: palette[0], lw: 5, pts: [NSPoint(x: 800, y: 190), NSPoint(x: 685, y: 262)]),
        ]
        c.toggleFit()
        c.mousePos = NSPoint(x: 700, y: 330)
    }
    // 3: shapes, colors, sizes
    scene("shapes-and-colors.png") { c in
        c.sel = NSRect(x: 280, y: 100, width: 600, height: 520)
        c.tool = .rect; c.colorIdx = 5; c.sizeIdx = 4
        c.strokes = [
            Stroke(kind: .rect, color: palette[5], lw: 3, pts: [NSPoint(x: 295, y: 245), NSPoint(x: 860, y: 612)]),
            Stroke(kind: .circle, color: palette[3], lw: 4, pts: [NSPoint(x: 545, y: 228), NSPoint(x: 665, y: 330)]),
            Stroke(kind: .pen, color: palette[1], lw: 6, pts: [NSPoint(x: 300, y: 190), NSPoint(x: 560, y: 190)]),
            Stroke(kind: .arrow, color: palette[7], lw: 4, pts: [NSPoint(x: 810, y: 290), NSPoint(x: 735, y: 345)]),
        ]
        c.mousePos = NSPoint(x: 760, y: 450)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--render-demo"), i + 1 < CommandLine.arguments.count {
    renderDemo(CommandLine.arguments[i + 1])
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
