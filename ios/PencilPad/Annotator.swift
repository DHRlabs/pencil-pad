import Foundation
import Observation

/// Annotate (Mouse mode, window target): the Pencil draws red marks over the window instead of driving the mouse. The Mac owns
/// the marks; after every hello, window choice and Clear it sends all of them (`reset`, the marks, `synced`) and this side shows
/// exactly that. A stroke is drawn here at once for feel and sent in batches; if the Mac refuses it (`drop`) it comes back out.
/// web/app.js's Annotate section, with the same messages (AGENTS.md).
@MainActor
@Observable
final class Annotator {
    private static let color = "#ff453a", size = 0.0065   // one strong red, a medium width (a fraction of the window's width)
    private static let batch = 0.04, ptsCap = 1000

    private(set) var on = false
    /// The Mac's marks for the current target choice have fully arrived.
    private(set) var ready = false
    private(set) var revision = 0
    private(set) var saving = false

    var hasMarks: Bool { _ = revision; return !marks.items.isEmpty }

    @ObservationIgnored let marks = BoardModel()
    @ObservationIgnored var send: (String) -> Void = { _ in }
    @ObservationIgnored var isReady: () -> Bool = { false }
    @ObservationIgnored var gen: () -> Int? = { nil }
    @ObservationIgnored var toast: (String, Bool) -> Void = { _, _ in }
    @ObservationIgnored var redraw: () -> Void = {}
    @ObservationIgnored var slideOff: () -> Void = {}
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored var reconnect: () -> Void = {}

    @ObservationIgnored private var live: Int?
    @ObservationIgnored private var pending: [[Double]] = []
    @ObservationIgnored private var last: [Double]?
    @ObservationIgnored private var flushItem: DispatchWorkItem?
    @ObservationIgnored private var save: (rid: Int, next: Bool, item: DispatchWorkItem)?
    @ObservationIgnored private var clearing: (saved: String, item: DispatchWorkItem)?
    @ObservationIgnored private var rid = 0

    var isLive: Bool { live != nil }

    private func ui() {
        revision += 1
        changed()
        redraw()
    }

    // MARK: Switching

    func toggle(windowTarget: Bool) {
        if on { off(); return }
        guard isReady(), ready, windowTarget else { return }
        on = true
        send(#"{"t":"annot","op":"on","gen":\#(gen() ?? 0)}"#)   // the Mac says if this window cannot be marked
        ui()
    }

    func off() {
        lift(nil)
        on = false
        ui()
    }

    /// Every mark gone from this side. (The Mac is told by whoever calls this, or already knows.)
    private func wipe() {
        lift(nil)
        marks.apply(["op": "reset"])
        ui()
    }

    /// Another window or a screen became the target: no marks, Annotate off.
    func drop() {
        guard on || !marks.items.isEmpty else { return }
        off()
        wipe()
    }

    func notReady() {
        ready = false
        finishClear(confirmed: false)
        ui()
    }

    /// The socket is gone: nothing is drawn, cleared or saved until the next hello has matched the marks up.
    func macLost() {
        ready = false
        if let s = save { s.item.cancel(); save = nil; saving = false; toast("Connection lost during the save", false) }
        finishClear(confirmed: false)
        ui()
    }

    // MARK: Messages out

    private func frame(_ o: [String: Any]) {
        var m = o
        m["t"] = "annot"
        if let g = gen() { m["gen"] = g }
        guard let data = try? JSONSerialization.data(withJSONObject: m), let text = String(data: data, encoding: .utf8) else { return }
        send(text)
    }

    private func apply(_ o: [String: Any]) {
        marks.apply(o)
        frame(o)
        if o["op"] as? String != "pts" { ui() } else { redraw() }
    }

    func clear() {
        guard ready else { return }
        wipe()
        ready = false   // the Mac answers with its (now empty) marks
        frame(["op": "clear"])
        ui()
    }

    /// Next page saves the picture and waits for the Mac to confirm zero marks.
    func saveMarks(next: Bool) {
        guard isReady(), ready else { toast("Not connected to the Mac", false); return }
        guard save == nil else { return }
        lift(nil)
        rid += 1
        frame(["op": "save", "rid": rid])
        toast("Saving…", true)
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.save = nil
                self?.saving = false
                self?.toast("The Mac did not confirm the save", false)
            }
        }
        save = (rid, next, item)
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: item)
    }

    private func finishClear(confirmed: Bool) {
        guard let clear = clearing else { return }
        clear.item.cancel()
        clearing = nil
        saving = false
        toast(confirmed ? clear.saved : "\(clear.saved). The marks were not confirmed cleared", false)
    }

    // MARK: Pencil. Points are 0 to 1 of the window.

    func down(_ first: [Double], pressure: Double) {
        guard ready, save?.next != true else { return }   // Next page is saving these marks; nothing is added until they are cleared
        guard first[0].isFinite, first[1].isFinite, gen() != nil else { return }
        pending = []
        let id = marks.nextId()
        live = id
        last = [first[0], first[1], pressure]
        apply(["op": "begin", "id": id, "tool": "pen", "color": Self.color, "size": Self.size, "pts": [last!]])
    }

    /// A point is kept only if it moved.
    func move(_ pts: [(x: Double, y: Double, p: Double)]) {
        var fresh: [[Double]] = []
        for e in pts {
            guard e.x.isFinite, e.y.isFinite else { continue }
            if let l = last, l[0] == e.x, l[1] == e.y { continue }
            last = [e.x, e.y, e.p]
            fresh.append(last!)
        }
        grow(fresh)
    }

    private func grow(_ fresh: [[Double]]) {
        guard let id = live, !fresh.isEmpty else { return }
        marks.apply(["op": "pts", "id": id, "pts": fresh])
        pending.append(contentsOf: fresh)
        redraw()
        if flushItem == nil {
            let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flushPending() } }
            flushItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.batch, execute: item)
        }
    }

    /// Sends the points gathered since the last batch (already drawn here).
    private func flushPending() {
        flushItem?.cancel()
        flushItem = nil
        guard let id = live, !pending.isEmpty else { return }
        let pts = pending
        pending = []
        var i = 0
        while i < pts.count { frame(["op": "pts", "id": id, "pts": Array(pts[i..<min(i + Self.ptsCap, pts.count)])]); i += Self.ptsCap }
    }

    /// The Pencil lifted, or this side is letting go of it: finish the open stroke. A genuine lift draws to where the Pencil came off.
    func lift(_ final: (x: Double, y: Double)?) {
        guard let id = live else { return }
        if let f = final, f.x.isFinite, f.y.isFinite, !(last?[0] == f.x && last?[1] == f.y) {
            let p = last?[2] ?? 0.5
            last = [f.x, f.y, p]
            grow([last!])
        }
        flushPending()
        apply(["op": "end", "id": id])
        live = nil
        last = nil
    }

    private func forget(_ id: Int) {
        guard live == id else { return }
        flushItem?.cancel()
        flushItem = nil
        live = nil
        pending = []
        last = nil
    }

    /// A stroke ended where the Mac's cap is: this side's copy is cut to the Mac's points.
    private func cut(_ id: Int, _ len: Int) {
        let ops = marks.toOps().filter { $0["op"] as? String != "bg" }
        marks.apply(["op": "reset"])
        var kept = 0
        for var o in ops {
            if jint(o["id"]) == id, let op = o["op"] as? String, op == "begin" || op == "pts" {
                let room = len - kept
                if room <= 0 { continue }
                let pts = (o["pts"] as? [[Double]]) ?? []
                o["pts"] = Array(pts.prefix(room))
                kept += min(room, pts.count)
            }
            marks.apply(o)
        }
        marks.apply(["op": "end", "id": id])
    }

    // MARK: Messages in

    func onMessage(_ m: [String: Any]) {
        let op = m["op"] as? String
        if op == "done" {   // an answer belongs to the save it names; a late one for an earlier save is not news
            guard let s = save, s.rid == jint(m["rid"]) else { return }
            s.item.cancel()
            save = nil
            let saved = "Saved to Desktop: \((m["name"] as? String) ?? "PencilPad Annotation.png")"
            if m["ok"] as? Bool != true {
                saving = false
                toast(m["why"] as? String ?? "Save failed", false)
            } else if s.next, ready, jint(m["gen"]) == gen() {
                let item = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.finishClear(confirmed: false)
                        self.reconnect()
                    }
                }
                clearing = (saved, item)
                ready = false
                toast("Clearing marks…", true)
                frame(["op": "clear"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: item)
            } else {
                saving = false
                toast(s.next ? "\(saved). The marks were not cleared" : saved, false)
            }
            ui()
            return
        }
        guard jint(m["gen"]) == gen() else { return }   // about a target choice this side is not showing
        switch op {
        case "reset":   // the Mac's marks follow, whole, ended by `synced`
            if clearing != nil { slideOff() }
            wipe()
            ready = false
            ui()
        case "begin", "pts", "end":   // only the Mac's own marks come this way, and only before `synced`
            if ready { break }
            marks.apply(m)
            if op == "begin" { ui() } else { redraw() }
        case "synced":
            if marks.items.count != jint(m["n"]) {   // not what the Mac says it holds: start the match-up again rather than guess
                toast("Marks out of step with the Mac; reconnecting", false)
                reconnect()
                break
            }
            ready = true
            finishClear(confirmed: marks.items.isEmpty)
            ui()
        case "drop":   // the Mac took no part in this stroke: it comes back out
            if m["kind"] as? String == "dup" { break }   // it already holds a stroke with this id, the one drawn first: that one stays
            guard let id = jint(m["id"]) else { break }
            forget(id)
            marks.apply(["op": "erase", "ids": [id]])
            ui()
            if m["kind"] as? String == "cap" { toast((m["why"] as? String) ?? "Too many marks", false) }
            else if m["kind"] as? String == "window" { toast((m["why"] as? String) ?? "This window can't be marked", false); off() }
        case "cut":   // a stroke ended at the Mac's cap
            guard let id = jint(m["id"]) else { break }
            forget(id)
            cut(id, jint(m["len"]) ?? 1)
            redraw()
            toast((m["why"] as? String) ?? "Too many points; the mark ended here", false)
        case "refused":
            toast((m["why"] as? String) ?? "This window can't be marked", false)
            off()
        default:
            break
        }
    }
}
