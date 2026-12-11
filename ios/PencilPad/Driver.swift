#if DEBUG
import Foundation
import UIKit

/// A scripted run for a Simulator, which has no Apple Pencil and takes no synthetic touches. `-debugScript <file.json>` is a
/// list of steps that call what the toolbar and the Pencil call (`Session`, `BoardController`, `Annotator`), so the real
/// app talks to a real Mac. Debug builds only; a release build has none of this.
@MainActor
enum Driver {
    static func start(_ session: Session) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.lastIndex(of: "-debugScript"), i + 1 < args.count,
              let data = FileManager.default.contents(atPath: args[i + 1]),
              let steps = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        Task { @MainActor in
            for step in steps { await run(step, session) }
            log.notice("driver: finished \(steps.count) steps")
        }
    }

    private static func sleep(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private static func pts(_ any: Any?) -> [(Double, Double, Double)] {
        ((any as? [[Double]]) ?? []).map { ($0[0], $0[1], $0.count > 2 ? $0[2] : 0.4) }
    }

    private static func sample(_ s: Session, _ p: (Double, Double, Double)) -> Session.Sample {
        Session.Sample(x: s.area.minX + CGFloat(p.0) * s.area.width, y: s.area.minY + CGFloat(p.1) * s.area.height, p: p.2, tx: 0, ty: 0)
    }

    private static func run(_ step: [String: Any], _ s: Session) async {
        let what = step["do"] as? String ?? ""
        let v = step["v"] as? String ?? ""
        log.notice("driver: \(what, privacy: .public) \(v, privacy: .public)")
        switch what {
        case "wait":
            await sleep((step["s"] as? Double) ?? 1)
        case "waitLive":
            for _ in 0..<200 where !s.isLive { await sleep(0.1) }
        case "demo":
            s.startDemo()
        case "mode":
            s.setMode(v == "board" ? .board : .mouse)
        case "tool":
            s.board.setTool(v)
        case "shape":
            while s.board.shapeKind != v { s.board.tapShape() }
        case "color":
            s.board.setColor(v)
        case "size":
            s.board.setSize((step["n"] as? Double) ?? 0.0048)
        case "stroke":   // the Pencil goes down, moves along `pts` (0 to 1 of the active area), and lifts
            if s.mode == .mouse && !s.annot.on {   // that would click on the Mac: only a run that named its scratch window may
                guard Debug.onlyApp != nil else { log.notice("driver: stroke skipped, it would drive the Mac's mouse"); return }
            }
            let list = pts(step["pts"])
            guard let first = list.first else { return }
            let gap = ((step["ms"] as? Double) ?? 8) / 1000
            if s.penDown(sample(s, first)) {
                for chunk in stride(from: 1, to: list.count, by: 4) {
                    s.penMoved(list[chunk..<min(chunk + 4, list.count)].map { sample(s, $0) })
                    await sleep(gap)
                }
                s.penUp(sample(s, list.last ?? first))
            }
        case "hold":
            if s.mode == .mouse && !s.annot.on && Debug.onlyApp == nil { return }   // Pencil down, then it stays down for `s` seconds
            let list = pts(step["pts"])
            guard let first = list.first else { return }
            if s.penDown(sample(s, first)) {
                await sleep((step["s"] as? Double) ?? 1)
                s.penUp(sample(s, list.last ?? first))
            }
        case "type":   // the editor's text is committed as Done would
            await sleep(0.2)
            s.board.commitEditor((step["text"] as? String) ?? "")
        case "press":
            switch v {
            case "undo": s.board.undo()
            case "redo": s.board.redo()
            case "clear": s.board.clear()
            case "bg": s.board.cycleBackground()
            case "next": s.board.nextPage()
            case "saveall": s.board.saveAll()
            case "save": s.board.exportBoard("save")
            case "copy": s.board.exportBoard("copy")
            case "paste": s.board.paste()
            case "annotate": s.toggleAnnotate()
            case "annotsave": s.annot.saveMarks(next: false)
            case "annotnext": s.annot.saveMarks(next: true)
            case "annotclear": s.annot.clear()
            case "show": s.toggleShow()
            case "zoom": s.toggleZoom()
            default: break
            }
        case "pickApp":   // the Mac's window list, then the first window of that app
            s.toggleWindows()
            for _ in 0..<80 where !s.windowsLoaded { await sleep(0.1) }
            if let w = s.windows.first(where: { $0.app == v }) { s.pick(window: w.id) } else { log.notice("driver: no window of \(v, privacy: .public): \(s.windows.map(\.app).joined(separator: ","), privacy: .public)") }
        case "image":   // a picture already stored on the Mac under id `v`, placed as a paste would
            s.board.inkOp(["op": "image", "id": s.board.model.nextId(), "img": v, "x": 0.55, "y": 0.45, "w": 0.4, "h": 0.4])
        case "chip":
            s.tapChip(v)
        default:
            break
        }
    }
}
#endif
