import UIKit

/// The board's renderer: the drawing half of web/board-core.js, in Core Graphics. Every function draws into the current
/// UIKit context (top-left origin) on a board `w` by `h` points, so the iPad draws what the Mac's Board window draws.
@MainActor
enum BoardDraw {
    private static func isLight(_ bg: String) -> Bool { bg == "white" || bg == "grid" }

    /// White ink on a light board draws black and black ink on a dark board draws white.
    static func inkOn(_ color: String, _ bg: String) -> UIColor {
        let c = isLight(bg) ? (color == "#ffffff" ? "#000000" : color) : (color == "#000000" ? "#ffffff" : color)
        return UIColor(hex: c)
    }

    /// Pen width at every point: a causal smoothing of the pressure curve.
    private static func penWidths(_ pts: [Pt], _ base: Double) -> [Double] {
        var out = [Double](repeating: 0, count: pts.count)
        var w = 0.0
        for (i, pt) in pts.enumerated() {
            let p = pt.p > 0 ? pt.p : 0.5
            let target = base * (0.22 + 0.78 * pow(p, 0.6))
            w = i > 0 ? w + 0.35 * (target - w) : target
            out[i] = max(0.8, w)
        }
        return out
    }

    static func drawStroke(_ ctx: CGContext, _ w: Double, _ h: Double, _ s: Item, _ bg: String) {
        let pts = s.pts, n = pts.count
        guard n > 0 else { return }
        let color = inkOn(s.color, bg).cgColor
        let marker = s.tool == "marker"
        let base = max(1, s.size * w * (marker ? 2.2 : 1))
        func X(_ i: Int) -> CGFloat { CGFloat(pts[i].x * w) }
        func Y(_ i: Int) -> CGFloat { CGFloat(pts[i].y * h) }
        func mx(_ i: Int) -> CGFloat { (X(i) + X(i + 1)) / 2 }
        func my(_ i: Int) -> CGFloat { (Y(i) + Y(i + 1)) / 2 }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineJoin(.round)
        if marker {
            ctx.setAlpha(0.35)
            ctx.setBlendMode(isLight(bg) ? .multiply : .screen)
            ctx.setLineCap(.butt)
            ctx.setLineWidth(CGFloat(base))
            if n == 1 {
                ctx.fillEllipse(in: CGRect(x: X(0) - CGFloat(base / 2), y: Y(0) - CGFloat(base / 2), width: CGFloat(base), height: CGFloat(base)))
            } else {
                ctx.beginPath()
                ctx.move(to: CGPoint(x: X(0), y: Y(0)))
                if n > 2 { for i in 1..<(n - 1) { ctx.addQuadCurve(to: CGPoint(x: mx(i), y: my(i)), control: CGPoint(x: X(i), y: Y(i))) } }
                ctx.addLine(to: CGPoint(x: X(n - 1), y: Y(n - 1)))
                ctx.strokePath()
            }
            return
        }
        ctx.setLineCap(.round)
        let sw = penWidths(pts, base)
        if n == 1 {
            let d = CGFloat(sw[0])
            ctx.fillEllipse(in: CGRect(x: X(0) - d / 2, y: Y(0) - d / 2, width: d, height: d))
            return
        }
        func piece(_ width: Double, _ x0: CGFloat, _ y0: CGFloat, _ c: CGPoint?, _ x1: CGFloat, _ y1: CGFloat) {
            ctx.setLineWidth(CGFloat(width))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            if let c { ctx.addQuadCurve(to: CGPoint(x: x1, y: y1), control: c) } else { ctx.addLine(to: CGPoint(x: x1, y: y1)) }
            ctx.strokePath()
        }
        if n == 2 {
            piece((sw[0] + sw[1]) / 2, X(0), Y(0), nil, X(1), Y(1))
        } else {
            piece(sw[0], X(0), Y(0), nil, mx(0), my(0))
            for i in 1..<(n - 1) { piece(sw[i], mx(i - 1), my(i - 1), CGPoint(x: X(i), y: Y(i)), mx(i), my(i)) }
            piece(sw[n - 1], mx(n - 2), my(n - 2), nil, X(n - 1), Y(n - 1))
        }
    }

    static func drawBackground(_ ctx: CGContext, _ w: Double, _ h: Double, _ bg: String) {
        let full = CGRect(x: 0, y: 0, width: w, height: h)
        if bg == "white" || bg == "grid" {
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(full)
        } else if bg == "dots" {
            ctx.setFillColor(UIColor(hex: "#10131a").cgColor)
            ctx.fill(full)
        } else {
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [UIColor(hex: "#12151d").cgColor, UIColor(hex: "#0c0e15").cgColor] as CFArray
            if let g = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h), options: [])
            }
        }
        guard bg == "grid" || bg == "dots" else { return }
        let cell = w / 32   // 32 by 18 cells on a 16:9 board
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if bg == "grid" {
            ctx.setStrokeColor(UIColor(red: 70 / 255, green: 80 / 255, blue: 105 / 255, alpha: 0.22).cgColor)
            ctx.setLineWidth(CGFloat(max(1, w / 1600)))
            ctx.beginPath()
            var x = cell
            while x < w - 0.5 { ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: h)); x += cell }
            var y = cell
            while y < h - 0.5 { ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: w, y: y)); y += cell }
            ctx.strokePath()
        } else {
            ctx.setFillColor(UIColor(red: 235 / 255, green: 240 / 255, blue: 1, alpha: 0.22).cgColor)
            let r = max(1.1, w / 900)
            var y = cell / 2
            while y < h {
                var x = cell / 2
                while x < w {
                    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                    x += cell
                }
                y += cell
            }
        }
    }

    static func drawShape(_ ctx: CGContext, _ w: Double, _ h: Double, _ s: Item, _ bg: String) {
        let lw = max(1, s.size * w), color = inkOn(s.color, bg).cgColor
        let x0 = s.x0 * w, y0 = s.y0 * h, x1 = s.x1 * w, y1 = s.y1 * h
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(CGFloat(lw))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        switch s.shape {
        case "rect":
            ctx.stroke(CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0)))
        case "ellipse":
            let r = CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
            if r.width > 0 || r.height > 0 { ctx.strokeEllipse(in: r) }
        case "arrow":
            let len = hypot(x1 - x0, y1 - y0)
            if len < 1 {
                ctx.fillEllipse(in: CGRect(x: x1 - lw / 2, y: y1 - lw / 2, width: lw, height: lw))
            } else {
                let ux = (x1 - x0) / len, uy = (y1 - y0) / len
                let head = min(len, max(lw * 4.5, w * 0.012))
                let bx = x1 - ux * head * 0.8, by = y1 - uy * head * 0.8
                ctx.beginPath()
                ctx.move(to: CGPoint(x: x0, y: y0))
                ctx.addLine(to: CGPoint(x: bx, y: by))
                ctx.strokePath()
                ctx.beginPath()
                ctx.move(to: CGPoint(x: x1, y: y1))
                ctx.addLine(to: CGPoint(x: x1 - ux * head - uy * head * 0.5, y: y1 - uy * head + ux * head * 0.5))
                ctx.addLine(to: CGPoint(x: x1 - ux * head + uy * head * 0.5, y: y1 - uy * head - ux * head * 0.5))
                ctx.closePath()
                ctx.fillPath()
            }
        default:
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.strokePath()
        }
    }

    /// Draws one line of text with its alphabetic baseline at `baseline` (the same placement every engine agrees on).
    private static func drawLine(_ text: String, x: Double, baseline: Double, size: Double, weight: UIFont.Weight, color: UIColor) {
        let font = TextMeasure.font(size, weight)
        (text as NSString).draw(at: CGPoint(x: x, y: baseline - Double(font.ascender)), withAttributes: [.font: font, .foregroundColor: color])
    }

    static func drawText(_ ctx: CGContext, _ w: Double, _ h: Double, _ it: Item, _ bg: String) {
        let b = TextMeasure.textBox(it)
        let color = inkOn(it.color, bg)
        for (i, l) in b.lines.enumerated() {
            drawLine(l, x: it.x * w, baseline: (it.y + (Double(i) * BoardLimits.lineH + BoardLimits.textBase) * it.size) * h,
                     size: it.size * h, weight: BoardLimits.textWeight, color: color)
        }
    }

    /// A tint of a note's color: each channel moves 70% of the way to white.
    static func noteTint(_ hex: String) -> UIColor {
        let n = Int(hex.dropFirst(), radix: 16) ?? 0xffd60a
        func t(_ v: Int) -> CGFloat { CGFloat(v + Int((Double(255 - v) * 0.7).rounded())) / 255 }
        return UIColor(red: t((n >> 16) & 255), green: t((n >> 8) & 255), blue: t(n & 255), alpha: 1)
    }

    static func drawNote(_ ctx: CGContext, _ w: Double, _ h: Double, _ it: Item) {
        let x = it.x * w, y = it.y * h, cw = it.w * w, ch = it.h * h, r = min(cw, ch) * 0.05
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let card = UIBezierPath(roundedRect: CGRect(x: x, y: y, width: cw, height: ch), cornerRadius: r)
        ctx.setShadow(offset: CGSize(width: 0, height: h * 0.006), blur: h * 0.014, color: UIColor(white: 0, alpha: 0.4).cgColor)
        ctx.setFillColor(noteTint(it.color).cgColor)
        ctx.addPath(card.cgPath)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(card.cgPath)
        ctx.clip()   // the text never leaves the card, however long it is
        let L = TextMeasure.noteLayout(it)
        let color = UIColor(hex: "#2a2a2c")
        for (i, l) in L.lines.enumerated() {
            drawLine(l, x: x + L.pad * h, baseline: y + (L.pad + (Double(i) * BoardLimits.noteLineH + BoardLimits.noteBase) * L.fs) * h,
                     size: L.fs * h, weight: BoardLimits.noteWeight, color: color)
        }
    }

    /// One item above the images, in creation order.
    static func drawItem(_ ctx: CGContext, _ w: Double, _ h: Double, _ it: Item, _ bg: String) {
        switch it.kind {
        case .stroke: drawStroke(ctx, w, h, it, bg)
        case .shape: drawShape(ctx, w, h, it, bg)
        case .text: drawText(ctx, w, h, it, bg)
        case .note: drawNote(ctx, w, h, it)
        case .image: break
        }
    }

    /// Every image that has loaded, under everything else.
    static func drawImages(_ ctx: CGContext, _ w: Double, _ h: Double, _ items: [Item], _ image: (String) -> UIImage?) {
        for it in items where it.kind == .image {
            guard let img = image(it.img) else { continue }
            ctx.saveGState()
            ctx.interpolationQuality = .high
            img.draw(in: CGRect(x: it.x * w, y: it.y * h, width: it.w * w, height: it.h * h))
            ctx.restoreGState()
        }
    }
}

extension UIColor {
    convenience init(hex: String) {
        let n = Int(hex.dropFirst(), radix: 16) ?? 0xffffff
        self.init(red: CGFloat((n >> 16) & 255) / 255, green: CGFloat((n >> 8) & 255) / 255, blue: CGFloat(n & 255) / 255, alpha: 1)
    }
}
