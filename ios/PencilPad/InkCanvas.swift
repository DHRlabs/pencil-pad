import UIKit

/// Draws a `BoardModel` into a view. Finished items live in a cached bitmap that is rebuilt only when something already
/// drawn changes (undo, erase, clear, background, resize, an image arriving); an item still being drawn goes on top each
/// frame. `.board` paints the background and pictures too; `.marks` paints only the ink, over a part of a bigger whole (the
/// window) that starts at `offset`, as Annotate does.
@MainActor
final class InkCanvas: UIView {
    enum Style { case board, marks }

    private let model: BoardModel
    private let style: Style
    var image: (String) -> UIImage? = { _ in nil }
    /// Drawn above everything, in the view's points (the shape being dragged, the eraser ring).
    var overlay: ((CGContext, CGSize) -> Void)?
    /// `.marks`: the whole window's size in points, and where this view's top-left sits in it.
    var whole = CGSize.zero { didSet { if whole != oldValue { setNeedsDisplay() } } }
    var offset = CGPoint.zero { didSet { if offset != oldValue { setNeedsDisplay() } } }

    private var base: UIImage?
    private var baseKey = ""
    private var baseGen = -1
    private var baked = 0

    init(model: BoardModel, style: Style) {
        self.model = model
        self.style = style
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = style == .board
        backgroundColor = style == .board ? .black : .clear
        contentMode = .redraw
        clipsToBounds = true
        layer.cornerRadius = style == .board ? 8 : 0
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Lets go of the cached bitmap (no marks: no backing).
    func release() {
        base = nil
        baseKey = ""
        baseGen = -1
        baked = 0
    }

    private func geometry() -> (w: Double, h: Double, ox: Double, oy: Double) {
        if style == .board { return (Double(bounds.width), Double(bounds.height), 0, 0) }
        return (Double(whole.width), Double(whole.height), Double(offset.x), Double(offset.y))
    }

    private func render(into ctx: CGContext, from first: Int, to last: Int, _ g: (w: Double, h: Double, ox: Double, oy: Double)) {
        ctx.saveGState()
        ctx.translateBy(x: CGFloat(-g.ox), y: CGFloat(-g.oy))
        let bg = style == .board ? model.bg : "ink"
        if first < last { for i in first..<last { BoardDraw.drawItem(ctx, g.w, g.h, model.items[i], bg) } }
        ctx.restoreGState()
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
        let g = geometry()
        guard g.w > 0, g.h > 0 else { return }
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let key = "\(bounds.size) \(scale) \(g.w)x\(g.h) \(g.ox),\(g.oy) \(model.bg)"
        let list = model.items
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = style == .board
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: fmt)
        if key != baseKey || model.gen != baseGen {
            baseKey = key
            baseGen = model.gen
            baked = 0
            base = renderer.image { r in
                if style == .board {
                    BoardDraw.drawBackground(r.cgContext, g.w, g.h, model.bg)
                    BoardDraw.drawImages(r.cgContext, g.w, g.h, list, image)
                }
            }
        }
        var upTo = baked
        while upTo < list.count && list[upTo].ended { upTo += 1 }
        if upTo > baked, let old = base {
            let from = baked
            base = renderer.image { r in
                old.draw(at: .zero)
                render(into: r.cgContext, from: from, to: upTo, g)
            }
            baked = upTo
        }
        base?.draw(at: .zero)
        if baked < list.count { render(into: ctx, from: baked, to: list.count, g) }
        overlay?(ctx, bounds.size)
    }
}
