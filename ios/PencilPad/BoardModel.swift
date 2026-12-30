import Foundation
import UIKit

/// The board's ink model: web/board-core.js (createBoard) written in Swift. It applies the same `ink` ops as the wire
/// protocol in AGENTS.md, keeps the same undo history, and answers the same hit tests, so the iPad, the Mac's Board
/// window and a saved page all hold the same board.

struct Pt: Equatable {
    var x: Double, y: Double, p: Double
}

final class Item {
    enum Kind { case stroke, shape, text, note, image }
    let kind: Kind
    let id: Int
    var tool = "pen"
    var color = "#ffffff"
    var size = 0.0048
    var pts: [Pt] = []
    var ended = false
    var shape = "line"
    var x0 = 0.0, y0 = 0.0, x1 = 0.0, y1 = 0.0
    var x = 0.0, y = 0.0, w = 0.0, h = 0.0
    var text = ""
    var img = ""
    /// The line breaks and font size a note op carried (nil: measure here).
    var given: (fs: Double, lines: [String])?
    var box: (lines: [String], w: Double, h: Double)?
    var lay: (lines: [String], fs: Double, pad: Double)?

    init(_ kind: Kind, id: Int) {
        self.kind = kind
        self.id = id
    }
}

enum BoardLimits {
    static let bgs = ["dark", "white", "grid", "dots"]
    static let shapes = ["line", "arrow", "rect", "ellipse"]
    static let hOverW = 9.0 / 16.0
    static let ptsChunk = 512
    static let textMax = 2000, noteMax = 600
    static let textWeight = UIFont.Weight.semibold, noteWeight = UIFont.Weight.medium
    static let lineH = 1.25, noteLineH = 1.2
    static let textBase = 0.98, noteBase = 0.956

    /// `new` held to the label's or note's limit, counted in UTF-16 units as the web page's `maxlength` does. What was
    /// just put into `old` is cut, not the end of what was already there.
    static func capped(_ new: String, _ kind: String, after old: String = "") -> String {
        let limit = kind == "note" ? noteMax : textMax
        var over = new.utf16.count - limit
        guard over > 0 else { return new }
        let a = Array(old), b = Array(new)
        var head = 0, tail = 0
        while head < min(a.count, b.count), a[head] == b[head] { head += 1 }
        while tail < min(a.count, b.count) - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        var put = b[head..<b.count - tail]
        while over > 0, let last = put.popLast() { over -= last.utf16.count }
        let out = String(b[..<head]) + String(put) + String(b[(b.count - tail)...])
        return over > 0 ? capped(out, kind) : out
    }
}

@inline(__always) private func finite(_ v: Double) -> Bool { v.isFinite }

/// A JSON number (never a Boolean), else the default.
func jnum(_ any: Any?, _ d: Double) -> Double {
    guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return d }
    let v = n.doubleValue
    return v.isFinite ? v : d
}

func jint(_ any: Any?) -> Int? {
    guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    let v = n.doubleValue
    return v.isFinite && v == v.rounded() && abs(v) < 9e15 ? Int(v) : nil
}

/// A width or height from the Mac: a finite number from 1 to 100,000, else nil. Anything else could later trap an Int conversion.
func jsize(_ any: Any?) -> Double? {
    let v = jnum(any, 0)
    return v >= 1 && v <= 100_000 ? v : nil
}

private func hexColor(_ any: Any?, _ d: String) -> String {
    guard let s = any as? String, s.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil else { return d }
    return s.lowercased()
}

private func sanitizePts(_ any: Any?) -> [Pt] {
    guard let list = any as? [Any] else { return [] }
    var out: [Pt] = []
    for e in list {
        guard let a = e as? [Any], a.count >= 2, let x = a[0] as? NSNumber, let y = a[1] as? NSNumber,
              CFGetTypeID(x) != CFBooleanGetTypeID(), CFGetTypeID(y) != CFBooleanGetTypeID() else { continue }
        let xv = x.doubleValue, yv = y.doubleValue
        guard xv.isFinite, yv.isFinite else { continue }
        out.append(Pt(x: r5(clamp01(xv)), y: r5(clamp01(yv)), p: r5(clamp01(a.count > 2 ? jnum(a[2], 0.5) : 0.5))))
    }
    return out
}

// MARK: Text measuring

@MainActor
enum TextMeasure {
    private static var widths: [String: Double] = [:]
    static func font(_ size: Double, _ weight: UIFont.Weight) -> UIFont { .systemFont(ofSize: CGFloat(size), weight: weight) }

    /// Width of `str` when the font size is 1.
    static func ems(_ str: String, _ weight: UIFont.Weight) -> Double {
        let key = "\(weight.rawValue)|\(str)"
        if let v = widths[key] { return v }
        let v = Double((str as NSString).size(withAttributes: [.font: font(100, weight)]).width) / 100
        if widths.count > 20000 { widths.removeAll() }
        widths[key] = v
        return v
    }

    static func wrapLines(_ text: String, _ fs: Double, _ maxW: Double) -> [String] {
        var out: [String] = []
        func fits(_ s: String) -> Bool { ems(s, BoardLimits.noteWeight) * fs <= maxW }
        for para in text.components(separatedBy: "\n") {
            var line = ""
            for word in para.components(separatedBy: " ") {
                let joined = line.isEmpty ? word : line + " " + word
                if fits(joined) { line = joined; continue }
                if !line.isEmpty { out.append(line); line = "" }
                if fits(word) { line = word; continue }
                var chunk = ""
                for ch in word {
                    if chunk.isEmpty || fits(chunk + String(ch)) { chunk += String(ch) } else { out.append(chunk); chunk = String(ch) }
                }
                line = chunk
            }
            out.append(line)
        }
        return out
    }

    /// The sticky note's wrapped lines and the largest font size (down to a floor) whose text fits inside the card's padding.
    static func fitNote(_ text: String, _ w: Double, _ h: Double) -> (lines: [String], fs: Double, pad: Double) {
        let cw = w * 16 / 9, ch = h, pad = min(cw, ch) * 0.1
        let iw = cw - 2 * pad, ih = ch - 2 * pad, floor = ch * 0.07
        var fs = ch * 0.24
        var lines: [String]
        while true {
            lines = wrapLines(text, fs, iw)
            if Double(lines.count) * fs * BoardLimits.noteLineH <= ih || fs <= floor { break }
            fs = max(floor, fs * 0.92)
        }
        return (lines, fs, pad)
    }

    static func textBox(_ it: Item) -> (lines: [String], w: Double, h: Double) {
        if let b = it.box { return b }
        let lines = it.text.components(separatedBy: "\n")
        var w = 0.0
        for l in lines { w = max(w, ems(l, BoardLimits.textWeight) * it.size) }
        let b = (lines: lines, w: w, h: Double(lines.count) * it.size * BoardLimits.lineH)
        it.box = b
        return b
    }

    static func noteLayout(_ it: Item) -> (lines: [String], fs: Double, pad: Double) {
        if let l = it.lay { return l }
        let pad = min(it.w * 16 / 9, it.h) * 0.1
        let l: (lines: [String], fs: Double, pad: Double)
        if let g = it.given { l = (g.lines, g.fs, pad) } else { l = fitNote(it.text, it.w, it.h) }
        it.lay = l
        return l
    }
}

// MARK: Model

@MainActor
final class BoardModel {
    enum Step {
        case add(Item)
        case erase([(item: Item, index: Int)])
    }

    private(set) var items: [Item] = []
    private var byId: [Int: Item] = [:]
    private var undoStack: [Step] = [], redoStack: [Step] = []
    private(set) var bg = "dark"
    private var idSeq = 0
    /// Bumps whenever anything already drawn changes (the canvas rebuilds its cached layer).
    private(set) var gen = 0
    /// A picture was placed on the board.
    var onImageAdded: ((String) -> Void)?

    /// Something outside the model changed how it draws (a picture finished loading).
    func touch() { gen += 1 }
    func canUndo() -> Bool { !undoStack.isEmpty }
    func canRedo() -> Bool { !redoStack.isEmpty }
    func nextId() -> Int { idSeq }
    func item(_ id: Int) -> Item? { byId[id] }

    private func addItem(_ s: Item) {
        items.append(s)
        byId[s.id] = s
    }

    private func removeIds(_ ids: [Int]) -> [(item: Item, index: Int)] {
        let set = Set(ids)
        var gone: [(item: Item, index: Int)] = []
        for (i, s) in items.enumerated() where set.contains(s.id) { gone.append((s, i)) }
        for g in gone.reversed() {
            items.remove(at: g.index)
            byId[g.item.id] = nil
        }
        return gone
    }

    private func insertItems(_ gone: [(item: Item, index: Int)]) {
        for g in gone {
            if byId[g.item.id] != nil { continue }
            items.insert(g.item, at: min(g.index, items.count))
            byId[g.item.id] = g.item
        }
    }

    private func pushStep(_ s: Step) {
        undoStack.append(s)
        redoStack.removeAll()
    }

    private func addAndPush(_ n: Item) {
        addItem(n)
        if n.id >= idSeq { idSeq = n.id + 1 }
        pushStep(.add(n))
        gen += 1
    }

    private func stepDo(_ st: Step) {
        switch st {
        case .add(let s): if byId[s.id] == nil { addItem(s) }
        case .erase(let list): _ = removeIds(list.map { $0.item.id })
        }
    }

    private func stepUndo(_ st: Step) {
        switch st {
        case .add(let s):
            if let cur = byId[s.id], let i = items.firstIndex(where: { $0 === cur }) {
                items.remove(at: i)
                byId[s.id] = nil
            }
        case .erase(let list): insertItems(list)
        }
    }

    /// Image ids still on the board or in its history.
    func imageIds() -> Set<String> {
        var keep = Set<String>()
        func note(_ s: Item) { if s.kind == .image { keep.insert(s.img) } }
        items.forEach(note)
        for st in undoStack + redoStack {
            switch st {
            case .add(let s): note(s)
            case .erase(let l): l.forEach { note($0.item) }
            }
        }
        return keep
    }

    /// Image ids on the board now.
    func shownImageIds() -> Set<String> { Set(items.filter { $0.kind == .image }.map(\.img)) }

    /// One ink or bg message, exactly as it crossed the wire. Anything else is ignored.
    func apply(_ m: [String: Any]) {
        guard let op = m["op"] as? String else { return }
        switch op {
        case "reset":
            items.removeAll(); byId.removeAll(); bg = "dark"; idSeq = 0
            undoStack.removeAll(); redoStack.removeAll(); gen += 1
        case "next":
            items.removeAll(); byId.removeAll(); idSeq = 0
            undoStack.removeAll(); redoStack.removeAll(); gen += 1
        case "bg":
            if let b = m["bg"] as? String, BoardLimits.bgs.contains(b), b != bg { bg = b; gen += 1 }
        case "begin":
            let pts = sanitizePts(m["pts"])
            guard let id = jint(m["id"]) else { return }
            if let s = byId[id] {
                guard s.kind == .stroke else { return }
                s.pts.append(contentsOf: pts)
                if s.ended { gen += 1 }
                return
            }
            let n = Item(.stroke, id: id)
            n.tool = (m["tool"] as? String) == "marker" ? "marker" : "pen"
            n.color = hexColor(m["color"], "#ffffff")
            n.size = min(0.05, max(0.0005, jnum(m["size"], 0.0048)))
            n.pts = pts
            addItem(n)
            if id >= idSeq { idSeq = id + 1 }
            pushStep(.add(n))
        case "image":
            guard let id = jint(m["id"]), byId[id] == nil, let img = m["img"] as? String, BoardStore.isPictureId(img) else { return }
            let n = Item(.image, id: id)
            n.img = img
            n.x = r5(clamp01(jnum(m["x"], 0))); n.y = r5(clamp01(jnum(m["y"], 0)))
            n.w = r5(min(1, max(0.001, jnum(m["w"], 0.8)))); n.h = r5(min(1, max(0.001, jnum(m["h"], 0.8))))
            n.ended = true
            addAndPush(n)
            onImageAdded?(img)
        case "shape":
            guard let id = jint(m["id"]), byId[id] == nil, let kind = m["kind"] as? String, BoardLimits.shapes.contains(kind) else { return }
            let n = Item(.shape, id: id)
            n.shape = kind
            n.x0 = r5(clamp01(jnum(m["x0"], 0))); n.y0 = r5(clamp01(jnum(m["y0"], 0)))
            n.x1 = r5(clamp01(jnum(m["x1"], 0))); n.y1 = r5(clamp01(jnum(m["y1"], 0)))
            n.color = hexColor(m["color"], "#ffffff")
            n.size = min(0.05, max(0.0005, jnum(m["size"], 0.0048)))
            n.ended = true
            addAndPush(n)
        case "text":
            guard let id = jint(m["id"]), byId[id] == nil, let text = m["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let n = Item(.text, id: id)
            n.x = r5(clamp01(jnum(m["x"], 0))); n.y = r5(clamp01(jnum(m["y"], 0)))
            n.text = String(text.prefix(BoardLimits.textMax))
            n.color = hexColor(m["color"], "#ffffff")
            n.size = r5(min(0.2, max(0.01, jnum(m["size"], 0.048))))
            n.ended = true
            addAndPush(n)
        case "note":
            guard let id = jint(m["id"]), byId[id] == nil, let text = m["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let n = Item(.note, id: id)
            n.x = r5(clamp01(jnum(m["x"], 0))); n.y = r5(clamp01(jnum(m["y"], 0)))
            n.w = r5(min(1, max(0.02, jnum(m["w"], 0.09)))); n.h = r5(min(1, max(0.03, jnum(m["h"], 0.16))))
            n.text = String(text.prefix(BoardLimits.noteMax))
            n.color = hexColor(m["color"], "#ffd60a")
            n.ended = true
            if let lines = m["lines"] as? [Any], let fs = (m["fs"] as? NSNumber)?.doubleValue, fs.isFinite, fs > 0 {
                n.given = (r5(min(0.2, max(0.005, fs))), lines.prefix(80).map { ($0 as? String).map { String($0.prefix(300)) } ?? "" })
            }
            addAndPush(n)
        case "pts":
            guard let id = jint(m["id"]), let s = byId[id], s.kind == .stroke else { return }
            let pts = sanitizePts(m["pts"])
            if !pts.isEmpty {
                s.pts.append(contentsOf: pts)
                if s.ended { gen += 1 }
            }
        case "end":
            if let id = jint(m["id"]), let s = byId[id] { s.ended = true }
        case "erase":
            let ids = ((m["ids"] as? [Any]) ?? []).compactMap { jint($0) }.filter { byId[$0] != nil }
            if ids.isEmpty { return }
            pushStep(.erase(removeIds(ids)))
            gen += 1
        case "clear":
            if items.isEmpty { return }
            pushStep(.erase(items.enumerated().map { ($0.element, $0.offset) }))
            items.removeAll(); byId.removeAll(); gen += 1
        case "undo":
            guard let st = undoStack.popLast() else { return }
            stepUndo(st); redoStack.append(st); gen += 1
        case "redo":
            guard let st = redoStack.popLast() else { return }
            stepDo(st); undoStack.append(st); gen += 1
        default:
            break
        }
    }

    /// Ops that rebuild the current board: bg, then every live item. A stroke still open is replayed without its end.
    func toOps() -> [[String: Any]] {
        var ops: [[String: Any]] = [["op": "bg", "bg": bg]]
        for s in items {
            switch s.kind {
            case .image:
                ops.append(["op": "image", "id": s.id, "img": s.img, "x": s.x, "y": s.y, "w": s.w, "h": s.h])
            case .shape:
                ops.append(["op": "shape", "id": s.id, "kind": s.shape, "x0": s.x0, "y0": s.y0, "x1": s.x1, "y1": s.y1, "color": s.color, "size": s.size])
            case .text:
                ops.append(["op": "text", "id": s.id, "x": s.x, "y": s.y, "text": s.text, "color": s.color, "size": s.size])
            case .note:
                let l = TextMeasure.noteLayout(s)
                ops.append(["op": "note", "id": s.id, "x": s.x, "y": s.y, "w": s.w, "h": s.h, "text": s.text, "color": s.color, "fs": r5(l.fs), "lines": l.lines])
            case .stroke:
                let head: [String: Any] = ["op": "begin", "id": s.id, "tool": s.tool, "color": s.color, "size": s.size]
                if s.pts.isEmpty { ops.append(head.merging(["pts": [Any]()]) { $1 }) }
                var i = 0
                while i < s.pts.count {
                    let chunk = s.pts[i..<min(i + BoardLimits.ptsChunk, s.pts.count)].map { [$0.x, $0.y, $0.p] }
                    ops.append(i == 0 ? head.merging(["pts": chunk]) { $1 } : ["op": "pts", "id": s.id, "pts": chunk])
                    i += BoardLimits.ptsChunk
                }
                if s.ended { ops.append(["op": "end", "id": s.id]) }
            }
        }
        return ops
    }

    /// Collapse the history to exactly what a replay carries: reset, then the ops applied back. Returns the ops.
    func rebase() -> [[String: Any]] {
        let ops = toOps()
        apply(["op": "reset"])
        for o in ops { apply(o) }
        return ops
    }

    // MARK: Hit tests (the eraser). All in board-width units: x as is, y scaled by 9/16, so distances are true.

    private func distToSeg(_ px: Double, _ py: Double, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Double {
        let dx = bx - ax, dy = by - ay, len2 = dx * dx + dy * dy
        let t = len2 > 0 ? min(1, max(0, ((px - ax) * dx + (py - ay) * dy) / len2)) : 0
        return hypot(ax + t * dx - px, ay + t * dy - py)
    }

    private func distToBox(_ px: Double, _ py: Double, _ x0: Double, _ y0: Double, _ w: Double, _ h: Double) -> Double {
        hypot(max(x0 - px, 0, px - (x0 + w)), max(y0 - py, 0, py - (y0 + h)))
    }

    private func hitShape(_ s: Item, _ x: Double, _ ay: Double, _ r: Double) -> Bool {
        let reach = r + s.size / 2 + 0.001
        let ax = s.x0, bx = s.x1, cy0 = s.y0 * BoardLimits.hOverW, cy1 = s.y1 * BoardLimits.hOverW
        if s.shape == "line" || s.shape == "arrow" { return distToSeg(x, ay, ax, cy0, bx, cy1) <= reach }
        if s.shape == "rect" {
            return distToSeg(x, ay, ax, cy0, bx, cy0) <= reach || distToSeg(x, ay, bx, cy0, bx, cy1) <= reach
                || distToSeg(x, ay, bx, cy1, ax, cy1) <= reach || distToSeg(x, ay, ax, cy1, ax, cy0) <= reach
        }
        let cx = (ax + bx) / 2, cy = (cy0 + cy1) / 2, rx = abs(bx - ax) / 2, ry = abs(cy1 - cy0) / 2
        var px = cx + rx, py = cy
        for i in 1...48 {
            let a = Double(i) / 48 * 2 * .pi
            let qx = cx + rx * cos(a), qy = cy + ry * sin(a)
            if distToSeg(x, ay, px, py, qx, qy) <= reach { return true }
            px = qx; py = qy
        }
        return false
    }

    /// Items within `r` (a fraction of the board width) of x, y: a stroke by its path, a shape by its outline, a text label
    /// or sticky note by its box. Pasted images are never taken.
    func hitTest(_ x: Double, _ y: Double, _ r: Double) -> [Int] {
        let ay = y * BoardLimits.hOverW
        var ids: [Int] = []
        for s in items {
            switch s.kind {
            case .image: continue
            case .shape:
                if hitShape(s, x, ay, r) { ids.append(s.id) }
            case .text:
                let b = TextMeasure.textBox(s)
                if distToBox(x, ay, s.x, s.y * BoardLimits.hOverW, b.w * BoardLimits.hOverW, b.h * BoardLimits.hOverW) <= r + 0.001 { ids.append(s.id) }
            case .note:
                if distToBox(x, ay, s.x, s.y * BoardLimits.hOverW, s.w, s.h * BoardLimits.hOverW) <= r + 0.001 { ids.append(s.id) }
            case .stroke:
                let pts = s.pts
                guard let first = pts.first else { continue }
                let reach = r + s.size * (s.tool == "marker" ? 2.2 : 1) / 2 + 0.001, lim2 = reach * reach
                var px = first.x, py = first.y * BoardLimits.hOverW
                var hit = (px - x) * (px - x) + (py - ay) * (py - ay) <= lim2
                var i = 1
                while i < pts.count && !hit {
                    let qx = pts[i].x, qy = pts[i].y * BoardLimits.hOverW
                    let dx = qx - px, dy = qy - py, len2 = dx * dx + dy * dy
                    let t = len2 > 0 ? min(1, max(0, ((x - px) * dx + (ay - py) * dy) / len2)) : 0
                    let cx = px + t * dx - x, cy = py + t * dy - ay
                    hit = cx * cx + cy * cy <= lim2
                    px = qx; py = qy
                    i += 1
                }
                if hit { ids.append(s.id) }
            }
        }
        return ids
    }
}
