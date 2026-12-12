import Cocoa
import Carbon.HIToolbox

// QuickMarkup: a hotkey screenshot tool for macOS.
// Hotkey -> drag a region -> draw on it -> Return = annotated image on the clipboard.
// Default hotkey is Cmd+Shift+2. Change it with:
//   defaults write com.local.quickmarkup hotkeyKey -int 20      (20 = the "3" key, 21 = "4")

enum Kind: Int { case pen = 0, arrow, rect, circle }
struct Stroke { var kind: Kind; var color: NSColor; var lw: CGFloat; var pts: [NSPoint]; var straight = false }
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

    init(image: NSImage, pixelsWide: Int, size: NSSize) {
        self.image = image
        self.pw = pixelsWide
        super.init(frame: NSRect(origin: .zero, size: size))
        colorIdx = max(0, min(palette.count - 1, colorIdx))
        sizeIdx = max(0, min(sizesPx.count - 1, sizeIdx))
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
    var lineWidth: CGFloat { sizesPx[sizeIdx] / pxScale }         // content points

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
        }
    }

    // MARK: drawing
    func drawContent(_ b: NSRect) {
        image.draw(in: b, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        for s in strokes + (current.map { [$0] } ?? []) { draw(s) }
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
        NSGraphicsContext.restoreGraphicsState()

        let o = NSBezierPath(rect: s.insetBy(dx: -0.5, dy: -0.5))
        o.lineWidth = 1
        NSColor(white: 1, alpha: 0.75).setStroke()
        o.stroke()

        guard drawingPhase && !selecting else { return }
        drawToolbar()

        // brush size ring
        if let m = mousePos, s.contains(m), !(toolbarLayout()?.bg.contains(m) ?? false) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: s).addClip()
            let d = max(2, lineWidth * zoom)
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
    var tbW: CGFloat = 640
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
        for k in [Kind.pen, .arrow, .rect, .circle] { rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .tool(k))); cx += slot }
        cx += gap
        for i in 0..<palette.count { rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .color(i))); cx += slot }
        cx += gap
        rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .size(-1))); cx += slot
        let labelX = cx; cx += 56
        rel.append((NSRect(x: cx, y: inset, width: slot, height: slot), .size(1))); cx += slot
        let total = cx + inset

        tbW = total
        if tbPos == nil { tbPos = toolbarTarget() }
        let x = tbPos?.x ?? 0, y = tbPos?.y ?? 0
        let items = rel.map { (NSRect(x: $0.0.minX + x, y: $0.0.minY + y, width: $0.0.width, height: $0.0.height), $0.1) }
        return (NSRect(x: x, y: y, width: total, height: h), items,
                NSRect(x: x + labelX, y: y + inset, width: 56, height: slot), NSPoint(x: x + cx, y: y + h / 2))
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
                switch k {
                case .pen:
                    let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular).applying(.init(paletteColors: [.white]))
                    if let img = (NSImage(systemSymbolName: "pencil", accessibilityDescription: nil))?.withSymbolConfiguration(cfg) {
                        let sz = img.size
                        img.draw(in: NSRect(x: c.x - sz.width / 2, y: c.y - sz.height / 2, width: sz.width, height: sz.height),
                                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                case .arrow:
                    p.move(to: NSPoint(x: c.x - 8, y: c.y + 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y - 7))
                    p.move(to: NSPoint(x: c.x + 1, y: c.y - 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y - 7)); p.line(to: NSPoint(x: c.x + 8, y: c.y))
                case .rect:
                    p.appendRoundedRect(NSRect(x: c.x - 8, y: c.y - 6, width: 16, height: 12), xRadius: 1.5, yRadius: 1.5)
                case .circle:
                    p.appendOval(in: NSRect(x: c.x - 7.5, y: c.y - 7.5, width: 15, height: 15))
                }
                p.stroke()
            case .color(let i):
                if i == colorIdx {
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
        drawCentered("\(Int(sizesPx[sizeIdx])) px", font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                     color: .white, at: NSPoint(x: t.label.midX, y: t.label.midY))
    }

    func apply(_ item: Item) {
        switch item {
        case .tool(let k): tool = k
        case .color(let i): colorIdx = i
        case .size(let d): sizeIdx = max(0, min(sizesPx.count - 1, sizeIdx + d))
        }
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
            var st = Stroke(kind: tool, color: palette[colorIdx], lw: lineWidth, pts: [toContent(p)])
            st.straight = e.modifierFlags.contains(.shift)
            current = st
            mousePos = p
        } else if drawingPhase {
            return   // clicking outside the frame does nothing (never starts a new selection)
        } else {
            selStart = clamp(p)
            sel = nil
            strokes = []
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
        } else if var c = current {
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
        } else if var c = current {
            c.straight = e.modifierFlags.contains(.shift)
            c.pts = points(c)
            c.straight = false
            strokes.append(c)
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
        if e.keyCode == 36 || e.keyCode == 76 { if drawingPhase { onDone?(true) }; return }
        if e.keyCode == 53 { onDone?(false); return }
        guard let ch = e.charactersIgnoringModifiers?.lowercased() else { return }
        if e.modifierFlags.contains(.command) {
            if ch == "z", !strokes.isEmpty { strokes.removeLast(); invalidateSel() }
            return
        }
        if let n = Int(ch), n >= 0, n <= 9 { colorIdx = n == 0 ? 9 : n - 1 }
        else if ch == "w" { sizeIdx = min(sizesPx.count - 1, sizeIdx + 1) }
        else if ch == "s" { sizeIdx = max(0, sizeIdx - 1) }
        else if ch == "p" || ch == "q" { tool = .pen }
        else if ch == "a" { tool = .arrow }
        else if ch == "r" { tool = .rect }
        else if ch == "c" { tool = .circle }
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

var hotKeyAction: (() -> Void)?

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

        hotKeyAction = { [weak self] in self?.capture() }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { hotKeyAction?() }
            return noErr
        }, 1, &spec, nil, nil)
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(ud.object(forKey: "hotkeyKey") as? Int ?? kVK_ANSI_2), UInt32(cmdKey | shiftKey),
                            EventHotKeyID(signature: OSType(0x514D4B31), id: 1),
                            GetApplicationEventTarget(), 0, &ref)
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
