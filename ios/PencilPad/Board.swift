import Foundation
import Observation
import UIKit

/// Board mode: the Pencil draws on a 16:9 board that mirrors the Mac's Board window. web/app.js's Board section written
/// natively, speaking the same `ink`, `board` and `pages` messages (AGENTS.md), so the Mac side stays one implementation.
/// The iPad owns the board: it applies every op here, keeps a snapshot, and sends each op to the Mac.
@MainActor
@Observable
final class BoardController {
    static let colors = ["#ffffff", "#000000", "#ff453a", "#ff9f0a", "#ffd60a", "#32d74b", "#0a84ff", "#bf5af2"]
    static let sizes: [(name: String, value: Double)] = [("S", 0.0028), ("M", 0.0048), ("L", 0.0078)]
    static let tools = ["pen", "marker", "eraser", "shape", "text", "note"]
    static let shapeNames = ["line": "Line", "arrow": "Arrow", "rect": "Rectangle", "ellipse": "Ellipse"]
    private static let eraseR = 0.014, ptsCap = 1000, eraseCap = 4000, minShape = 0.006
    private static let textSizes: [Double: Double] = [0.0028: 0.032, 0.0048: 0.048, 0.0078: 0.075]
    private static let noteH = 0.16, noteW = (0.16 * 9 / 16 * 1e5).rounded() / 1e5
    private static let split = 40000, pasteFit = 0.8
    private static let imagePartsMax = 256   // of 384 KB each, well past the biggest picture the Mac stores
    private static let exportNames = ["copy": "Copy", "save": "Save", "pages": "Save all"]

    struct Editing: Equatable, Hashable, Codable {
        let kind: String        // "text" or "note"
        let x: Double, y: Double, w: Double, h: Double
        let size: Double
        let color: String
    }

    // MARK: What the screen shows

    private(set) var tool = "pen"
    private(set) var shapeKind = "line"
    private(set) var color = "#ffffff"
    private(set) var size = 0.0048
    private(set) var editing: Editing?
    /// Bumps when the board or the pile changes, so the toolbar's Undo, Redo and page count follow.
    private(set) var revision = 0
    private(set) var pileCount = 0
    private(set) var boardOpen: Bool?

    var canUndo: Bool { _ = revision; return model.canUndo() }
    var canRedo: Bool { _ = revision; return model.canRedo() }
    var hasInk: Bool { _ = revision; return !model.items.isEmpty }
    var pageNumber: Int { pileCount + 1 }
    /// How many pages Save all would write.
    var saveAllCount: Int { _ = revision; return pileCount + (model.items.isEmpty ? 0 : 1) }
    var background: String { _ = revision; return model.bg }
    var isPlacing: Bool { placing != nil }

    // MARK: Wiring

    @ObservationIgnored let model = BoardModel()
    @ObservationIgnored var send: (String) -> Void = { _ in }
    @ObservationIgnored var isReady: () -> Bool = { false }
    @ObservationIgnored var toast: (String, Bool) -> Void = { _, _ in }
    @ObservationIgnored var redraw: () -> Void = {}
    @ObservationIgnored var slideOff: () -> Void = {}
    @ObservationIgnored var onEditing: () -> Void = {}

    @ObservationIgnored private var liveId: Int?
    @ObservationIgnored private var pending: [[Double]] = []
    @ObservationIgnored private var erasing = false
    @ObservationIgnored private var eraseSet: [Int] = []
    @ObservationIgnored private(set) var shapeDrag: (x0: Double, y0: Double, x1: Double, y1: Double)?
    @ObservationIgnored private var placing: (x: Double, y: Double, sx: Double, sy: Double, moved: Bool)?
    /// Where the Pencil touches the board, 0 to 1, for the eraser ring (nil: not touching).
    @ObservationIgnored private(set) var tip: (x: Double, y: Double)?
    @ObservationIgnored private var saveItem: DispatchWorkItem?
    @ObservationIgnored private var saveDeferred = false
    @ObservationIgnored private var saveFailed = false
    @ObservationIgnored private var penDown = false
    // Export: Copy, Save and Save all wait until the Mac window is open and has been replayed into.
    @ObservationIgnored private var stateOnConn = false
    @ObservationIgnored private var replayAnswered = false
    @ObservationIgnored private var pendingExport: (what: String, item: DispatchWorkItem)?
    @ObservationIgnored private var pendingSave: DispatchWorkItem?
    @ObservationIgnored private var pagesSaving: (rid: Int, kept: [URL], count: Int, item: DispatchWorkItem)?
    @ObservationIgnored private var pagesRid = 0
    // Pictures
    @ObservationIgnored private var images: [String: UIImage] = [:]
    @ObservationIgnored private var imageState: [String: String] = [:]   // "loading" | "failed"
    @ObservationIgnored private var imageParts: [String: (next: Int, data: Data)] = [:]

    init() {
        let d = UserDefaults.standard
        if let t = d.string(forKey: "pencilpad.btool"), Self.tools.contains(t) { tool = t }
        if let s = d.string(forKey: "pencilpad.bshape"), BoardLimits.shapes.contains(s) { shapeKind = s }
        if let c = d.string(forKey: "pencilpad.bcolor"), Self.colors.contains(c) { color = c }
        if let v = d.object(forKey: "pencilpad.bsize") as? Double, Self.sizes.contains(where: { $0.value == v }) { size = v }
        pileCount = (try? BoardStore.keptPages().count) ?? 0
        // The board survives launches: restore the snapshot, closing any stroke that was open.
        if let saved = BoardStore.loadBoard() {
            for o in saved { model.apply(o) }
            for s in model.items { model.apply(["op": "end", "id": s.id]) }
        }
        model.onImageAdded = { [weak self] k in self?.loadImage(k) }
        for k in model.imageIds() { loadImage(k) }
        restoreDraft()
    }

    func image(_ id: String) -> UIImage? { images[id] }

    // MARK: Settings

    func setTool(_ t: String) {
        tool = t
        UserDefaults.standard.set(t, forKey: "pencilpad.btool")
    }

    /// Shape is one button: the first tap picks it, each tap after that picks the next kind.
    func tapShape() {
        if tool == "shape" {
            let all = BoardLimits.shapes
            shapeKind = all[(all.firstIndex(of: shapeKind)! + 1) % all.count]
            UserDefaults.standard.set(shapeKind, forKey: "pencilpad.bshape")
        }
        setTool("shape")
    }

    func setColor(_ c: String) {
        color = c
        UserDefaults.standard.set(c, forKey: "pencilpad.bcolor")
    }

    func setSize(_ v: Double) {
        size = v
        UserDefaults.standard.set(v, forKey: "pencilpad.bsize")
    }

    /// White ink on the light boards draws black, and black ink on the dark boards draws white.
    private var inkColor: String {
        let light = model.bg == "white" || model.bg == "grid"
        return light ? (color == "#ffffff" ? "#000000" : color) : (color == "#000000" ? "#ffffff" : color)
    }

    // MARK: Ops: apply here, remember, send

    private func wire(_ o: [String: Any]) -> String? {
        let msg: [String: Any] = o["op"] as? String == "bg" ? ["t": "board", "op": "bg", "bg": o["bg"] ?? "dark"] : o.merging(["t": "ink"]) { a, _ in a }
        guard let data = try? JSONSerialization.data(withJSONObject: msg), let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    func inkOp(_ o: [String: Any]) {
        model.apply(o)
        if isReady(), let text = wire(o) { send(text) }
        let op = o["op"] as? String
        if op != "pts" && op != "begin" && op != "next" { saveSoon() }
        if op != "pts" { revision += 1 }
        redraw()
    }

    private func saveSoon() {
        saveItem?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
        saveItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Writes what is still waiting for the save timer, as the web page does when it is hidden, and any text still being typed.
    func flushSave() {
        if saveItem != nil || saveDeferred { saveNow() }
        guard let e = editing else { return }
        do { try BoardStore.saveDraft(Draft(editing: e, text: draft)) } catch { log.error("draft not saved: \(error.localizedDescription, privacy: .public)") }
    }

    struct Draft: Codable {
        let editing: Editing
        let text: String
    }

    private func restoreDraft() {
        guard let saved: Draft = BoardStore.loadDraft() else { return }
        editing = saved.editing
        draft = saved.text
    }

    func saveNow() {
        saveItem?.cancel()
        saveItem = nil
        if penDown { saveDeferred = true; return }   // never stall a stroke; the lift saves
        saveDeferred = false
        do { try BoardStore.saveBoard(model.toOps()) } catch {
            if !saveFailed { saveFailed = true; toast("Board is too big to keep on this iPad", false) }
        }
    }

    // MARK: The Mac's side of the board

    /// The Mac window asked for the whole board (when its page loads, and when a connection opens it). The history collapses to
    /// exactly what the replay carries, here and there, so undo and redo stay identical on both sides.
    private func sendReplay() {
        guard isReady() else { return }
        let ops = model.rebase()
        send(#"{"t":"ink","op":"reset"}"#)
        for o in ops { if let text = wire(o) { send(text) } }
        saveSoon()
        revision += 1
        redraw()
    }

    func requestOpen() { send(#"{"t":"board","op":"open"}"#) }

    func onBoard(_ m: [String: Any]) {
        switch m["op"] as? String {
        case "replay":
            sendReplay()
            replayAnswered = true
            checkExport()
        case "state":
            boardOpen = (m["open"] as? Bool) ?? false
            stateOnConn = true
            checkExport()
            revision += 1
        case "pasted":
            if m["ok"] as? Bool == true { placeImage(m) } else { toast((m["why"] as? String) ?? "Nothing to paste", false) }
        case "done":
            switch m["what"] as? String {
            case "save":
                pendingSave?.cancel()
                pendingSave = nil
                toast(m["ok"] as? Bool == true ? "Saved to Desktop: \((m["name"] as? String) ?? "PencilPad Board.png")" : (m["why"] as? String ?? "Save failed"), false)
            case "copy":
                toast(m["ok"] as? Bool == true ? "Copied to Mac clipboard" : (m["why"] as? String ?? "Copy failed"), false)
            default:
                break
            }
        default:
            break
        }
    }

    func onPages(_ m: [String: Any]) {
        guard m["op"] as? String == "done", let saving = pagesSaving, saving.rid == jint(m["rid"]) else { return }
        saving.item.cancel()
        pagesSaving = nil
        guard m["ok"] as? Bool == true else { toast((m["why"] as? String) ?? "Save failed", false); return }
        guard jint(m["n"]) == saving.count, let name = m["name"] as? String, !name.isEmpty else {
            toast("The Mac did not confirm the expected pages. Your pages are still on this iPad", false)
            return
        }
        var remaining = 0
        for url in saving.kept {
            do {
                try FileManager.default.removeItem(at: url)
                pileCount -= 1
            } catch {
                remaining += 1
            }
        }
        revision += 1
        let n = saving.count
        let saved = "Saved \(n) page\(n == 1 ? "" : "s") to Desktop: \(name)"
        toast(remaining == 0 ? saved : "\(saved). Some exported pages are still in the iPad’s list", false)
    }

    /// The socket is gone: what the Mac window is doing now is unknown until the next hello brings a state.
    func macLost() {
        stateOnConn = false
        replayAnswered = false
        boardOpen = nil
        imageParts = [:]
        for (k, s) in imageState where s == "loading" { imageState[k] = nil }   // asked again on the next connection
        if let p = pendingExport {
            p.item.cancel()
            pendingExport = nil
            toast("Connection lost before \(Self.exportNames[p.what] ?? p.what) could start", false)
        }
        if let s = pendingSave { s.cancel(); pendingSave = nil; toast("Connection lost during the save", false) }
        if let p = pagesSaving { p.item.cancel(); pagesSaving = nil; toast("Connection lost during the save", false) }
        revision += 1
    }

    // MARK: Copy, Save, Save all

    private var exportReady: Bool { isReady() && stateOnConn && boardOpen == true && replayAnswered }

    func exportBoard(_ what: String) {
        finishEditor()   // typed text belongs to the page on screen, as on the web page
        guard isReady() else { toast("Not connected to the Mac", false); return }
        if what == "save", pendingSave != nil { return }
        if what == "pages", pagesSaving != nil { return }
        if let p = pendingExport {
            if p.what != what {
                toast("Still opening the board for \(Self.exportNames[p.what] ?? p.what). Try again in a moment", false)
            }
            return
        }
        if exportReady { sendExport(what); return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingExport = nil
                self?.toast("The Board window did not open on the Mac", false)
            }
        }
        pendingExport = (what, item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: item)
        toast("Opening board…", false)
        requestOpen()
    }

    private func checkExport() {
        guard let p = pendingExport, exportReady else { return }
        p.item.cancel()
        pendingExport = nil
        sendExport(p.what)
    }

    private func sendExport(_ what: String) {
        if what == "pages" { sendPages(); return }
        send(#"{"t":"board","op":"\#(what)"}"#)
        guard what == "save" else { return }
        toast("Saving…", true)
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingSave = nil
                self?.toast("The Mac did not confirm the save", false)
            }
        }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: item)
    }

    func saveAll() { exportBoard("pages") }

    private func sendPages() {
        let kept: [URL]
        var list: [[[String: Any]]]
        do {
            kept = try BoardStore.keptPages()
            list = try kept.map(BoardStore.loadPage)
        } catch {
            toast("Your kept pages could not be read. Nothing was saved", false)
            return
        }
        pileCount = kept.count
        if !model.items.isEmpty { list.append(model.toOps()) }
        guard !list.isEmpty else { toast("No pages to save", false); return }
        pagesRid = pagesRid == Int(Int32.max) ? 1 : pagesRid + 1
        let rid = pagesRid
        func frame(_ o: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: o), let text = String(data: data, encoding: .utf8) { send(text) }
        }
        frame(["t": "pages", "op": "begin", "rid": rid])
        for (i, ops) in list.enumerated() {
            var part: [[String: Any]] = [], bytes = 0
            func flush() {
                if !part.isEmpty { frame(["t": "pages", "op": "ops", "rid": rid, "i": i, "ops": part]) }
                part = []
                bytes = 0
            }
            for o in ops {
                let n = (try? JSONSerialization.data(withJSONObject: o).count) ?? 0
                if bytes + n > Self.split { flush() }
                part.append(o)
                bytes += n
            }
            flush()
        }
        frame(["t": "pages", "op": "save", "rid": rid, "n": list.count])
        toast("Saving pages…", true)
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pagesSaving = nil
                self?.toast("The Mac did not confirm the save", false)
            }
        }
        pagesSaving = (rid, kept, list.count, item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: item)
    }

    // MARK: Next page

    func nextPage() {
        finishEditor()   // typed text belongs to this page
        guard !model.items.isEmpty else { toast("This page is empty", false); return }
        lift()   // an open stroke or shape ends on this page
        do {
            pileCount = try BoardStore.savePage(model.toOps())
        } catch {
            toast("This page could not be kept on this iPad, so it stays on the board", false)
            return
        }
        slideOff()
        inkOp(["op": "next"])   // the Mac window slides its copy off and empties too
        saveNow()
    }

    // MARK: Paste

    func paste() {
        finishEditor()
        guard isReady() else { toast("Not connected to the Mac", false); return }
        send(#"{"t":"board","op":"paste"}"#)
    }

    /// Centered, as large as fits in 80% of the board, keeping the picture's shape.
    private func placeImage(_ m: [String: Any]) {
        guard let img = m["img"] as? String, let pw = jsize(m["w"]), let ph = jsize(m["h"]) else { return }
        let s = min(Self.pasteFit * 16 / pw, Self.pasteFit * 9 / ph)
        let w = pw * s / 16, h = ph * s / 9
        inkOp(["op": "image", "id": model.nextId(), "img": img, "x": r5((1 - w) / 2), "y": r5((1 - h) / 2), "w": r5(w), "h": r5(h)])
    }

    /// Asked for over the socket the Mac has already authenticated, so the token never travels with it.
    private func loadImage(_ k: String) {
        guard images[k] == nil, imageState[k] == nil, isReady() else { return }
        imageState[k] = "loading"
        send(#"{"t":"img","k":"\#(k)"}"#)
    }

    /// The picture arrives as base64 parts, in order. A reply with no usable part means the Mac has no such picture.
    func onImage(_ m: [String: Any]) {
        guard let k = m["k"] as? String, imageState[k] == "loading" else { return }
        var got = imageParts[k] ?? (next: 0, data: Data())
        guard let n = jint(m["n"]), (1...Self.imagePartsMax).contains(n), jint(m["i"]) == got.next, got.next < n,
              let part = (m["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { imageDone(k, nil); return }
        got.data.append(part)
        got.next += 1
        if got.next < n { imageParts[k] = got; return }
        imageParts[k] = nil
        let data = got.data
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = UIImage(data: data)?.preparingForDisplay()
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.imageDone(k, image) } }
        }
    }

    private func imageDone(_ k: String, _ image: UIImage?) {
        imageParts[k] = nil
        if let image { images[k] = image; imageState[k] = nil } else { imageState[k] = "failed"; log.notice("image \(k, privacy: .public): not loaded") }
        model.touch()
        redraw()
    }

    /// A connection came up: pictures that failed for want of a Mac are asked for again.
    func retryImages() {
        for (k, s) in imageState where s == "failed" { imageState[k] = nil }
        for k in model.imageIds() { loadImage(k) }
    }

    // MARK: Buttons

    func undo() { editorDrop(); inkOp(["op": "undo"]) }
    func redo() { editorDrop(); inkOp(["op": "redo"]) }
    func clear() { finishEditor(); inkOp(["op": "clear"]) }

    func cycleBackground() {
        finishEditor()
        let all = BoardLimits.bgs
        inkOp(["op": "bg", "bg": all[(all.firstIndex(of: model.bg)! + 1) % all.count]])
    }

    // MARK: Pencil -> ink. Coordinates are 0 to 1 of the board; `sx`, `sy` are screen points (for the tap test).

    private func pressure(_ p: Double) -> Double { p > 0 ? (p * 1000).rounded() / 1000 : 0.5 }

    func down(x: Double, y: Double, p: Double, sx: Double, sy: Double) {
        guard editing == nil else { return }
        penDown = true
        tip = (x, y)
        pending = []
        switch tool {
        case "eraser":
            erasing = true
            eraseSet = []
            eraseAt(x, y)
        case "shape":
            shapeDrag = (x, y, x, y)
        case "text", "note":
            placing = (x, y, sx, sy, false)
        default:
            let id = model.nextId()
            liveId = id
            inkOp(["op": "begin", "id": id, "tool": tool, "color": inkColor, "size": size, "pts": [[x, y, pressure(p)]]])
        }
        redraw()
    }

    func move(_ s: [(x: Double, y: Double, p: Double, sx: Double, sy: Double)]) {
        for e in s {
            if erasing { eraseAt(e.x, e.y) }
            else if shapeDrag != nil { shapeDrag?.x1 = e.x; shapeDrag?.y1 = e.y }
            else if let pl = placing { if hypot(e.sx - pl.sx, e.sy - pl.sy) > 40 { placing?.moved = true } }
            else if liveId != nil {
                if let last = pending.last, last[0] == e.x, last[1] == e.y { continue }
                pending.append([e.x, e.y, pressure(e.p)])
            }
        }
        if let l = s.last { tip = (l.x, l.y) }
        redraw()
    }

    /// Once per touch event: at most one erase op and one pts op, as the page sends them per frame.
    func flush() {
        if !eraseSet.isEmpty {
            let ids = eraseSet
            eraseSet = []
            var i = 0
            while i < ids.count { inkOp(["op": "erase", "ids": Array(ids[i..<min(i + Self.eraseCap, ids.count)])]); i += Self.eraseCap }
        }
        if let id = liveId, !pending.isEmpty {
            let pts = pending
            pending = []
            var i = 0
            while i < pts.count { inkOp(["op": "pts", "id": id, "pts": Array(pts[i..<min(i + Self.ptsCap, pts.count)])]); i += Self.ptsCap }
        }
    }

    /// The Pencil lifted. A tap with the Text or Note tool opens the editor where it touched.
    func up() {
        let tapped = placing.flatMap { $0.moved ? nil : $0 }
        lift()
        if let t = tapped { openEditor(tool, t.x, t.y) }
    }

    /// Finishes any open stroke, shape or eraser drag: sends what is pending, ends the stroke, forgets it.
    func lift() {
        flush()
        erasing = false
        if let id = liveId { inkOp(["op": "end", "id": id]); liveId = nil }
        if let d = shapeDrag {
            shapeDrag = nil
            if hypot(d.x1 - d.x0, (d.y1 - d.y0) * BoardLimits.hOverW) >= Self.minShape {
                inkOp(["op": "shape", "id": model.nextId(), "kind": shapeKind, "x0": d.x0, "y0": d.y0, "x1": d.x1, "y1": d.y1, "color": inkColor, "size": size])
            }
        }
        placing = nil
        pending = []
        tip = nil
        penDown = false
        if saveDeferred { saveSoon() }
        redraw()
    }

    private func eraseAt(_ x: Double, _ y: Double) {
        for id in model.hitTest(x, y, Self.eraseR) where !eraseSet.contains(id) { eraseSet.append(id) }
    }

    /// The shape being dragged and the eraser ring, drawn over the board.
    func drawOverlay(_ ctx: CGContext, _ size: CGSize) {
        let w = Double(size.width), h = Double(size.height)
        if let d = shapeDrag {
            let it = Item(.shape, id: -1)
            it.shape = shapeKind; it.color = inkColor; it.size = self.size
            it.x0 = d.x0; it.y0 = d.y0; it.x1 = d.x1; it.y1 = d.y1
            BoardDraw.drawShape(ctx, w, h, it, model.bg)
        }
        if let t = tip, tool == "eraser" {
            let light = model.bg == "white" || model.bg == "grid"
            ctx.saveGState()
            ctx.setStrokeColor(light ? UIColor(red: 20 / 255, green: 24 / 255, blue: 40 / 255, alpha: 0.55).cgColor : UIColor(white: 1, alpha: 0.6).cgColor)
            ctx.setLineWidth(1.2)
            let r = CGFloat(Self.eraseR * w)
            ctx.strokeEllipse(in: CGRect(x: CGFloat(t.x * w) - r, y: CGFloat(t.y * h) - r, width: 2 * r, height: 2 * r))
            ctx.restoreGState()
        }
    }

    // MARK: Text and sticky note editor

    private var noteColor: String { color == "#ffffff" ? "#ffd60a" : color }

    private func openEditor(_ kind: String, _ X: Double, _ Y: Double) {
        finishEditor()
        if kind == "note" {
            let w = Self.noteW, h = Self.noteH
            editing = Editing(kind: kind, x: r5(min(1 - w, max(0, X - w / 2))), y: r5(min(1 - h, max(0, Y - h / 2))), w: w, h: h, size: 0, color: noteColor)
        } else {
            editing = Editing(kind: kind, x: X, y: Y, w: 0, h: 0, size: Self.textSizes[size] ?? 0.048, color: inkColor)
        }
        onEditing()
    }

    /// Text typed so far, kept by the editor so a tap on the toolbar can finish it first.
    @ObservationIgnored var draft = ""

    func commitEditor(_ text: String) {
        guard let e = editing else { return }
        editing = nil
        draft = ""
        BoardStore.removeDraft()
        onEditing()
        let t = text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }   // empty text cancels
        if e.kind == "note" {   // the font size and line breaks are decided here, once, and travel in the op
            let L = TextMeasure.fitNote(t, e.w, e.h)
            inkOp(["op": "note", "id": model.nextId(), "x": e.x, "y": e.y, "w": e.w, "h": e.h, "text": t, "color": e.color,
                   "fs": (L.fs * 1e5).rounded() / 1e5, "lines": L.lines])
        } else {
            inkOp(["op": "text", "id": model.nextId(), "x": e.x, "y": e.y, "text": t, "color": e.color, "size": e.size])
        }
    }

    func cancelEditor() {
        guard editing != nil else { return }
        editing = nil
        draft = ""
        BoardStore.removeDraft()
        onEditing()
    }

    /// A tap on the toolbar finishes the text being typed.
    func finishEditor() { if editing != nil { commitEditor(draft) } }
    private func editorDrop() { cancelEditor() }
}
