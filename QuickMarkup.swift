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

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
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
        NSBezierPath(rect: bounds).fill()
        guard let orig = sel, let s = shown else { return }

        // zoomed / panned content, clipped to the selection frame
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

        let o = NSBezierPath(rect: s.insetBy(dx: -0.5, dy: -0.5))
        o.lineWidth = 1
        NSColor(white: 1, alpha: 0.75).setStroke()
        o.stroke()

        guard drawingPhase && !selecting else { return }
        drawToolbar()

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
    var tbW: CGFloat = 760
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
        rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .size(-1))); cx += slot
        let labelX = cx; cx += 68
        rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .size(1))); cx += slot
        let total = cx + inset

        tbW = total
        if tbPos == nil { tbPos = toolbarTarget() }
        let x = tbPos?.x ?? 0, y = tbPos?.y ?? 0
        let items = rel.map { (NSRect(x: $0.0.minX + x, y: $0.0.minY + y, width: $0.0.width, height: $0.0.height), $0.1) }
        return (NSRect(x: x, y: y, width: total, height: h), items,
                NSRect(x: x + labelX, y: y + inset, width: 68, height: slot), NSPoint(x: x + cx, y: y + h / 2))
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
                p.move(to: NSPoint(x: c.x - 5.5, y: c.y)); p.line(to: NSPoint(x: c.x + 5.5, y: c.y))
                if d > 0 { p.move(to: NSPoint(x: c.x, y: c.y - 5.5)); p.line(to: NSPoint(x: c.x, y: c.y + 5.5)) }
                p.stroke()
            }
        }
        let px = sizePx(sizeIdx)
        let label = px < 10000 ? "\(Int(px)) px" : px < 1e6 ? "\(Int(px / 1000))k px" : px < 1e9 ? "\(Int(px / 1e6))M px" : "\(Int(px / 1e9))G px"
        drawCentered(label, font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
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

var hotKeyAction: ((UInt32) -> Void)?

final class App: NSObject, NSApplicationDelegate {
    var status: NSStatusItem!
    var busy = false
    var window: Panel?

    func applicationDidFinishLaunching(_ n: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "pencil.tip.crop.circle", accessibilityDescription: "QuickMarkup")
        let m = NSMenu()
        m.addItem(withTitle: "Capture", action: #selector(capture), keyEquivalent: "").target = self
        m.addItem(.separator())
        m.addItem(withTitle: "Quit QuickMarkup", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = m

        hotKeyAction = { [weak self] id in
            switch id {
            case 1: self?.capture()
            case 2: (self?.window?.contentView as? Canvas)?.handleEscape()
            case 3: (self?.window?.contentView as? Canvas)?.handleReturn()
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

    // While the overlay is up, Esc and Return are registered as system hotkeys, so they work on the very
    // first press even if the overlay window has not become the key window yet.
    var overlayKeys: [EventHotKeyRef] = []
    func registerOverlayKeys() {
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

    @objc func capture() {
        guard !busy else { return }
        busy = true
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
        let f = screen.frame
        let cgY = NSScreen.screens[0].frame.height - f.maxY
        let tmp = NSTemporaryDirectory() + "qm-\(UUID().uuidString).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(cgY)),\(Int(f.width)),\(Int(f.height))", tmp]
        do { try p.run(); p.waitUntilExit() } catch { busy = false; return }
        show(tmp, screen: screen)
    }

    func show(_ path: String, screen: NSScreen) {
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let data = FileManager.default.contents(atPath: path),
              let rep = NSBitmapImageRep(data: data),
              let img = NSImage(data: data) else { busy = false; return }
        let f = screen.frame
        let canvas = Canvas(image: img, pixelsWide: rep.pixelsWide, size: f.size)
        let w = Panel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .screenSaver
        w.hasShadow = false
        w.isOpaque = true
        w.backgroundColor = .black
        w.acceptsMouseMovedEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.contentView = canvas
        w.isReleasedWhenClosed = false
        canvas.onDone = { [weak self] ok in
            self?.unregisterOverlayKeys()
            if ok, let rep = canvas.flattened(), let png = rep.representation(using: .png, properties: [:]) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setData(png, forType: .png)
                captureSound?.stop(); captureSound?.play()
            }
            self?.window?.orderOut(nil)
            self?.window = nil
            self?.busy = false
        }
        window = w
        registerOverlayKeys()
        NSApp.activate(ignoringOtherApps: true)
        w.setFrame(f, display: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(canvas)
        canvas.mousePos = canvas.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        w.invalidateCursorRects(for: canvas)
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
