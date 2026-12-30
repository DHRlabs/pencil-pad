import AppKit
import CryptoKit
import Foundation
import ImageIO
import Network

/// One export for one client. Its deadline passing and its client going both stop it before it reaches the Desktop or the clipboard.
final class ExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: DispatchTime
    private var ended = false
    private var committed = false
    @MainActor var task: Task<Void, Never>?
    @MainActor var timer: DispatchWorkItem?

    init(seconds: Int) { deadline = .now() + .seconds(seconds) }

    /// Still wanted and on time. Asked before each step of the work.
    var inTime: Bool { lock.withLock { !ended && (committed || DispatchTime.now() < deadline) } }

    /// Claims delivery before changing the clipboard or moving a file. The work then finishes and answers.
    func commit() -> Bool {
        lock.withLock {
            committed = !ended && DispatchTime.now() < deadline
            return committed
        }
    }

    /// The deadline, or the client going. False once delivery has begun.
    func end() -> Bool {
        lock.withLock {
            guard !ended, !committed else { return false }
            ended = true
            return true
        }
    }
}

@MainActor
final class Client {
    let id: Int
    let conn: NWConnection
    var authed = false
    var ended = false
    let opened = ProcessInfo.processInfo.systemUptime
    var lastFrame = ProcessInfo.processInfo.systemUptime
    /// The Board window's `pageLoads` when this connection was last asked to replay (-1: never).
    var boardReplayed = -1
    /// What this connection must prove it can sign: 32 random bytes, sent in a `challenge` as soon as the socket opens.
    let nonce = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    var challenged = false
    /// The target choice whose marks this connection was last sent whole (nil: none yet).
    var annotSynced: Int?
    /// Pictures asked for and not yet sent, oldest first: one goes out at a time.
    var pictures: [String] = []
    var sendingPictures = false
    /// The picture this connection is giving the Mac, part by part.
    var upload: (k: String, n: Int, next: Int, data: Data)?
    /// Exports asked for and not yet answered.
    var jobs: [ExportJob] = []
    /// Version of the page's wire protocol, from its hello: 2 tags what it asks to see (`rev`) and expects tagged frames; a page whose
    /// hello has no `v` (main's) gets main's frames and has its `rev` ignored.
    var version = 1
    /// This connection as the asker of window choices (see `ChoiceAsker`).
    let asker = ChoiceAsker()

    init(id: Int, conn: NWConnection) {
        self.id = id
        self.conn = conn
    }
}

/// WebSocket on 8711. Speaks the AGENTS.md protocol; one authenticated client at a time, newest wins.
@MainActor
final class SocketServer {
    nonisolated static let port: NWEndpoint.Port = NWEndpoint.Port(rawValue: HTTPServer.port.rawValue + 1)!
    nonisolated static let serviceType = "_pencilpad._tcp"
    /// Silence that releases a held button.
    static let silenceLimit: TimeInterval = 2
    /// Time allowed to send a valid hello, and silence that closes a logged-in client.
    static let idleLimit: TimeInterval = 10

    private let targets: Targets
    private let pen: Pen
    private var listener: NWListener?
    private var watchdog: DispatchSourceTimer?
    private var clients: [Int: Client] = [:]
    private var nextID = 1
    /// The Board window. Its replies (state, replay requests) go to the active client.
    private lazy var board = makeBoard()
    /// A Save all in progress: the pages' ops as they arrive from the iPad, by page number (0 first).
    private var pageSave: (client: Int, rid: Int, pages: [Int: [[String: Any]]])?
    /// Shows where the iPad is zoomed to.
    private lazy var outline = RegionOutline(targets: targets)
    /// Mouse mode's Annotate: the marks over the window target.
    private lazy var annotation: Annotation = {
        let annotation = Annotation(targets: targets)
        annotation.onTargetGone = { [weak self] in self?.targets.followWindow(force: true) }  // the app is asked; a window that is gone drops the target
        annotation.onFrame = { [weak self] rect, window in self?.targets.adoptFrame(rect, of: window) }  // a resize the window server saw reaches Show and the page
        return annotation
    }()
    /// Streams the target area to the iPad while it asks for it.
    private lazy var projection = Projection(
        targets: targets, outline: outline,
        reply: { [weak self] owner, ok, why in
            guard let self, let c = active, c.id == owner else { return }
            send(c, why.map { ["t": "show", "ok": ok, "why": $0] } ?? ["t": "show", "ok": ok])
        },
        sendFrame: { [weak self] owner, data in
            guard let self, let c = active, c.id == owner else { return }
            sendBinary(c, data)
        })
    /// When the Pencil last reached the Mac (a hover, touch, move or lift, or a zoom change).
    private var lastContact = ProcessInfo.processInfo.systemUptime
    /// The Pencil has reached the Mac in the last few seconds: only then is a window target's frame read in the background.
    private var pencilActive = false
    private static let quietAfter: TimeInterval = 5
    /// Total time a covered pen-down may take to come forward, counted from when the down arrived (queue wait included).
    nonisolated private static let raiseLimit: DispatchTimeInterval = .milliseconds(500)
    /// Most input messages held behind one waiting pen-down; one more drops the tap.
    private static let queueLimit = 1024
    private struct Down {
        let x: Double
        let y: Double
        let pressure: Double
        let tilt: (Double, Double)
        let right: Bool
    }
    private enum InputEvent {
        case hover(x: Double?, y: Double?)
        case down(Down)
        case move(x: Double?, y: Double?, pressure: Double, tilt: (Double, Double))
        case up(x: Double?, y: Double?)
        case key(String)
    }
    /// The socket arrival time stays with the event through replay.
    private struct Input {
        let event: InputEvent
        let arrived: DispatchTime
    }
    /// A pen-down waiting for a covered window target to come forward. Every input that arrives meanwhile waits behind it, in
    /// arrival order, and is replayed in that order once the click has been posted at the final frame.
    private struct PendingDown {
        let id: Int
        let clientID: Int
        let generation: Int
        let down: Down
        let arrived: DispatchTime
        var deadline: DispatchTime { arrived + SocketServer.raiseLimit }
        var queue: [Input] = []
    }
    private var pendingDown: PendingDown? {
        didSet { targets.inputQueued = pendingDown != nil || replayingInput }
    }
    private var replayingInput = false {
        didSet { targets.inputQueued = pendingDown != nil || replayingInput }
    }
    private var nextDownID = 0
    /// The one authenticated client. While there is one, App Nap is held off so input never lags.
    private(set) var active: Client? {
        didSet {
            if active != nil, appNapHold == nil {
                appNapHold = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "PencilPad iPad connected")
                log.notice("activity begun: App Nap held off while client \(self.active?.id ?? 0) is connected")
            } else if active == nil, let hold = appNapHold {
                ProcessInfo.processInfo.endActivity(hold)
                appNapHold = nil
                log.notice("activity ended: no client connected")
            }
        }
    }
    private var appNapHold: NSObjectProtocol?

    init(targets: Targets, pen: Pen) {
        self.targets = targets
        self.pen = pen
        targets.onChange = { [weak self] in  // a moved or resized window, another target
            self?.projection.retarget()
        }
        targets.onChoice = { [weak self] in  // every choice, even one that picked the same bounds again: its marks and its picture start over
            self?.cancelPendingDown()
            self?.annotation.targetChosen()
            self?.projection.choose()
        }
        targets.onFollowChange = { [weak self] in self?.pushTarget() }  // the window was resized, or went away
    }

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true  // small input and ping frames go out at once
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        // Apple's direct link (AWDL) too, so a native iPad app reaches this socket with no shared Wi-Fi network.
        params.includePeerToPeer = true
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 * 1024
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        do {
            let listener = try NWListener(using: params, on: Self.port)
            // Bonjour: the native iPad app finds this Mac by service type. No name means the Mac's computer name;
            // PENCILPAD_SERVICE_NAME overrides it so a test copy cannot be mistaken for the real one.
            let serviceName = ProcessInfo.processInfo.environment["PENCILPAD_SERVICE_NAME"].flatMap { $0.isEmpty ? nil : $0 }
            listener.service = NWListener.Service(name: serviceName, type: Self.serviceType)
            listener.serviceRegistrationUpdateHandler = { change in
                switch change {
                case .add(let endpoint): log.notice("bonjour: advertising \(String(describing: endpoint), privacy: .public)")
                case .remove(let endpoint): log.notice("bonjour: withdrew \(String(describing: endpoint), privacy: .public)")
                @unknown default: break
                }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: log.notice("socket listening on port \(Self.port.rawValue)")
                case .failed(let error): log.error("socket listener failed: \(error, privacy: .public)")
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                MainActor.assumeIsolated { self?.accept(conn) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            log.error("socket listener could not start: \(error, privacy: .public)")
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.resume()
        watchdog = timer
    }

    func pushScreens() {
        guard let c = active else { return }
        send(c, ["t": "screens", "screens": targets.screens.map(\.json)])
    }

    func pushTarget(why: String? = nil) {
        guard let c = active else { return }
        sendTarget(c, why: why)
    }

    /// The target, and right behind it, when a choice has been made since this connection last had its marks, the marks of that choice.
    private func sendTarget(_ c: Client, why: String? = nil) {
        var msg: [String: Any] = ["t": "target", "target": targetJSON()]
        msg["why"] = why
        send(c, msg)
        if c.annotSynced != targets.generation { syncAnnot(c) }
    }

    /// The target as the page hears it: with the number of the choice that made it, which stamps every annot message.
    private func targetJSON() -> [String: Any] {
        var json = targets.pageTarget.json
        json["gen"] = targets.generation
        return json
    }

    // MARK: Annotate

    /// One Annotate message of the page's body, stamped with the target choice it is about.
    private func annotMessage(_ body: [String: Any], gen: Any) -> [String: Any] {
        var msg = body
        msg["t"] = "annot"
        msg["gen"] = gen
        return msg
    }

    /// The page is sent the Mac's marks for the current target choice, whole: a reset, every mark as begin, pts and end ops
    /// (frames well under 60 KB), then one message naming the choice and the count. The page shows exactly that.
    private func syncAnnot(_ c: Client) {
        let gen = targets.generation
        c.annotSynced = gen
        send(c, annotMessage(["op": "reset"], gen: gen))
        for op in annotation.syncOps() { send(c, annotMessage(op, gen: gen)) }
        send(c, annotMessage(["op": "synced", "n": annotation.strokes], gen: gen))
    }

    /// begin, pts and end draw; clear empties; save writes the window's picture with the marks; on asks whether the window can
    /// be marked. Every one carries `gen`, the target choice the page is showing; one for another choice is dropped before
    /// anything looks at it. The marks are the Pencil in use, so they keep the window's frame fresh like a hover does.
    private func handleAnnot(_ c: Client, _ msg: [String: Any]) {
        let op = msg["op"] as? String
        let gen = (msg["gen"] as? NSNumber).flatMap { Int(exactly: $0.doubleValue) }
        guard gen == targets.generation else {
            log.notice("client \(c.id): annot \(op ?? "", privacy: .public) is for another target choice; dropped")
            switch op {
            case "save":  // the page is waiting for its answer
                send(c, ["t": "annot", "op": "done", "rid": msg["rid"] ?? NSNull(), "ok": false, "why": "The window changed before the save; nothing was saved", "gen": msg["gen"] ?? NSNull()])
            case "begin", "pts", "end":
                send(c, annotMessage(["op": "drop", "id": msg["id"] ?? NSNull(), "kind": "stale"], gen: msg["gen"] ?? NSNull()))
            case "clear", "on":  // no stroke to name; the page hears that it was for another choice (and its next sync is on its way)
                send(c, annotMessage(["op": "drop", "kind": "stale", "why": "That was for another window choice"], gen: msg["gen"] ?? NSNull()))
            default:
                break
            }
            return
        }
        switch op {
        case "begin", "pts", "end":
            lastContact = ProcessInfo.processInfo.systemUptime
            if !pencilActive {
                pencilActive = true
                targets.followWindow(force: true)
            }
            if let reply = annotation.apply(msg) { send(c, annotMessage(reply, gen: targets.generation)) }
        case "clear":
            annotation.clear()
            syncAnnot(c)
        case "on":
            if let why = annotation.refusal { send(c, annotMessage(["op": "refused", "why": why], gen: targets.generation)) }
        case "save":
            let rid = msg["rid"] ?? NSNull()
            let (frozen, finish) = annotation.beginSave()  // the window, the choice and the marks are fixed here, before anything else is read
            Task {
                let (name, why) = await finish()
                log.notice("annotate save: \(name ?? "failed: \(why ?? "")", privacy: .public)")
                send(c, name.map { ["t": "annot", "op": "done", "rid": rid, "ok": true, "name": $0, "gen": frozen] }
                    ?? ["t": "annot", "op": "done", "rid": rid, "ok": false, "why": why ?? "Save failed", "gen": frozen])
            }
        default:
            log.debug("client \(c.id): unknown annot op \(op ?? "", privacy: .public)")
        }
    }

    // MARK: Board

    private func makeBoard() -> BoardWindow {
        let board = BoardWindow()
        board.onReplay = { [weak self] in
            guard let self, let c = active else { return }
            askReplay(c)
        }
        board.onHidden = { [weak self] in
            guard let self, let c = active else { return }
            send(c, ["t": "board", "op": "state", "open": false])
        }
        return board
    }

    /// Asks the iPad page to send the whole board again, and remembers that this connection has it.
    private func askReplay(_ c: Client) {
        c.boardReplayed = board.pageLoads
        send(c, ["t": "board", "op": "replay"])
    }

    /// Tells a connection where the window stands, and brings its board up to date: whenever the window is
    /// showing with its page loaded and this connection has not replayed into that page load, it is asked to.
    /// The one place that decides; login, the open message and the menu all end here.
    private func reportBoard(to c: Client) {
        send(c, ["t": "board", "op": "state", "open": board.isShown])
        if board.isShown, board.loaded, c.boardReplayed != board.pageLoads { askReplay(c) }
    }

    /// Shows the window and reports it to the active connection. Shared by the open message and the menu.
    private func presentBoard(raise: Bool = false) {
        board.show(raise: raise)
        if let c = active { reportBoard(to: c) }
    }

    /// Menu bar: show the Board window, in front.
    func showBoard() {
        presentBoard(raise: true)
    }

    private func handleBoard(_ c: Client, _ msg: [String: Any]) {
        switch msg["op"] as? String {
        case "open":
            presentBoard()
        case "close":
            board.hide()
            send(c, ["t": "board", "op": "state", "open": false])
        case "bg":
            board.apply(msg)
        case "copy", "save":
            exportBoard(c, what: msg["op"] as? String ?? "", rid: msg["rid"] ?? NSNull())
        case "paste":
            pasteImage(c)
        default:
            log.debug("client \(c.id): unknown board op \(msg["op"] as? String ?? "", privacy: .public)")
        }
    }

    /// Stores the image on the Mac clipboard and tells the iPad its id and size, or why there is none.
    /// The page then places it with an `image` op; the file is served to both boards by id.
    private func pasteImage(_ c: Client) {
        let sources = BoardImages.clipboard()  // read here; decoding a big screenshot happens off the main actor
        Task {
            let result = await Task.detached { BoardImages.store(sources) }.value
            switch result {
            case .success(let image):
                log.notice("board paste: stored \(image.k, privacy: .public) \(image.w)x\(image.h)")
                send(c, ["t": "board", "op": "pasted", "ok": true, "img": image.k, "w": image.w, "h": image.h])
            case .failure(let failure):
                log.notice("board paste: \(failure.why, privacy: .public)")
                send(c, ["t": "board", "op": "pasted", "ok": false, "why": failure.why])
            }
        }
    }

    // MARK: Pictures (the native iPad app, over this authenticated socket)

    /// `img` with no op asks for a stored picture; `check` asks whether the Mac has one; `put` gives it one it lacks.
    private func handleImage(_ c: Client, _ msg: [String: Any]) {
        guard let k = msg["k"] as? String, BoardImages.isValid(k) else { return }
        switch msg["op"] as? String {
        case nil:
            guard c.pictures.count < 256, !c.pictures.contains(k) else { return }
            c.pictures.append(k)
            sendPictures(c)
        case "check":
            send(c, ["t": "img", "op": "have", "k": k, "ok": BoardImages.has(k), "rid": msg["rid"] ?? NSNull()])
        case "put":
            takePicture(c, k, msg)
        default:
            break
        }
    }

    /// Base64 parts, each sent after the one before has gone. No parts: there is no such picture.
    private func sendPictures(_ c: Client) {
        guard !c.sendingPictures else { return }
        c.sendingPictures = true
        Task {
            while c === active, !c.pictures.isEmpty {
                let k = c.pictures.removeFirst()
                guard let data = await Task.detached(operation: { BoardImages.data(k) }).value, !data.isEmpty else {
                    send(c, ["t": "img", "k": k])
                    continue
                }
                let size = 384 * 1024, n = (data.count + size - 1) / size
                for i in 0..<n where c === active {
                    let part = data.subdata(in: i * size..<min((i + 1) * size, data.count)).base64EncodedString()
                    await withCheckedContinuation { done in
                        write(c.conn, ["t": "img", "k": k, "i": i, "n": n, "data": part]) { done.resume() }
                    }
                }
            }
            c.sendingPictures = false
        }
    }

    /// Parts in order, bounded; anything else drops the upload. The last one stores the picture and is answered.
    private func takePicture(_ c: Client, _ k: String, _ msg: [String: Any]) {
        func refuse() {
            c.upload = nil
            send(c, ["t": "img", "op": "have", "k": k, "ok": false, "rid": msg["rid"] ?? NSNull()])
        }
        guard let n = Self.integer(msg["n"], in: 1...4096), let i = Self.integer(msg["i"], in: 0...(n - 1)),
              let part = (msg["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return refuse() }
        if i == 0 { c.upload = (k, n, 0, Data()) }
        guard c.upload?.k == k, c.upload?.n == n, c.upload?.next == i,
              (c.upload?.data.count ?? 0) + part.count <= BoardImages.byteLimit else { return refuse() }
        c.upload?.next += 1
        c.upload?.data.append(part)
        guard i == n - 1, let data = c.upload?.data else { return }
        c.upload = nil
        Task {
            let ok = await Task.detached { BoardImages.keep(data, as: k) }.value
            log.notice("board picture \(k, privacy: .public) from the iPad: \(ok ? "stored" : "refused", privacy: .public), \(data.count) bytes")
            if ok { board.apply(["t": "picture", "k": k]) }  // the window may remember that it could not load it
            send(c, ["t": "img", "op": "have", "k": k, "ok": ok, "rid": msg["rid"] ?? NSNull()])
        }
    }

    /// Every ink message goes to the window unchanged; it applies exactly what the iPad applied.
    private func forwardInk(_ msg: [String: Any]) {
        log.debug("board: forwarding ink \(msg["op"] as? String ?? "", privacy: .public)")
        board.apply(msg)
    }

    /// Renders the board and copies it or saves it, then reports done with the request's `rid`. A window page that is
    /// not up, or has not had its reset since it loaded, fails at once; the iPad page opens the window and
    /// answers the replay before exporting.
    private func exportBoard(_ c: Client, what: String, rid: Any) {
        let reply: [String: Any] = ["t": "board", "op": "done", "what": what, "rid": rid, "ok": false, "name": ""]
        guard board.loaded, board.ready else {
            let why = board.loaded ? "the window page has not had its reset yet" : "the window page is not loaded"
            log.notice("board \(what, privacy: .public): failed, \(why, privacy: .public)")
            send(c, reply)
            return
        }
        let tooLong = what == "copy" ? "The Mac took too long. The copy did not finish" : "The Mac took too long. Nothing was saved"
        start(c, reply, seconds: Self.exportLimit, tooLong: tooLong) { [board] job in
            do {
                let data = try await board.png()
                if what == "save" {
                    let name = try await Task.detached {
                        try Self.saveToDesktop(kind: "Board", suffix: ".png", job: job) { try data.write(to: $0) }
                    }.value
                    log.notice("board save: \(name, privacy: .public), \(data.count) bytes")
                    return ["ok": true, "name": name]
                }
                let ok = await withCheckedContinuation { continuation in
                    Self.clipboardWrites.async {
                        let clipboard = NSPasteboard.general
                        guard job.commit() else { continuation.resume(returning: false); return }
                        clipboard.clearContents()
                        continuation.resume(returning: clipboard.setData(data, forType: .png))
                    }
                }
                log.notice("board copy: \(ok ? "ok" : "failed", privacy: .public), \(data.count) bytes")
                return ["ok": ok]
            } catch BoardWindow.RenderError.missingPicture {
                return ["why": "A pasted picture could not be read"]
            } catch {
                log.error("board \(what, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return [:]
            }
        }
    }

    /// The most the Mac spends on a Copy or Save.
    private static let exportLimit = 30
    private static let clipboardWrites = DispatchQueue(label: "PencilPad clipboard writes")
    nonisolated private static let desktopMoves = NSLock()

    /// Runs one export and answers it once: with what `work` returns, or with `tooLong` when its time is up. Running out of
    /// time does nothing else. A client that goes takes its exports with it.
    private func start(_ c: Client, _ reply: [String: Any], seconds: Int, tooLong: String,
                       work: @escaping @MainActor (ExportJob) async -> [String: Any]) {
        let job = ExportJob(seconds: seconds)
        c.jobs.append(job)
        @MainActor func answer(_ result: [String: Any]) {
            guard let i = c.jobs.firstIndex(where: { $0 === job }) else { return }
            job.timer?.cancel()
            job.timer = nil
            c.jobs.remove(at: i)
            send(c, reply.merging(result) { $1 })
        }
        let late: [String: Any] = ["ok": false, "why": tooLong]
        job.task = Task {
            let result = await work(job)
            answer(job.inTime ? result : late)
        }
        let timer = DispatchWorkItem {
            MainActor.assumeIsolated {
                guard job.end() else { return }
                job.task?.cancel()
                log.notice("export: failed, deadline")
                answer(late)
            }
        }
        job.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: timer)
    }

    /// "PencilPad <kind> <yyyy-MM-dd at HH.mm.ss>" in local time: what Desktop saves are named, before any extension.
    nonisolated private static func desktopStem(_ kind: String, date: Date) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")  // the format is part of the name, not the locale
        clock.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "PencilPad \(kind) \(clock.string(from: date))"
    }

    /// `build` makes a file or folder in a private temporary folder, which is then moved to the Desktop in one step, as
    /// "PencilPad <kind> <time><suffix>"; a taken name gets " 2", " 3". Returns that name. Nothing on the Desktop is ever
    /// deleted or overwritten, and a `job` out of time moves nothing.
    nonisolated static func saveToDesktop(kind: String, suffix: String, date: Date = Date(), job: ExportJob? = nil,
                                         build: (URL) throws -> Void) throws -> String {
        let files = FileManager.default
        let desktop = files.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: desktop, create: true)
        defer { try? files.removeItem(at: staging) }
        let item = staging.appendingPathComponent("item")
        try build(item)
        _ = try files.contentsOfDirectory(atPath: desktop.path)  // resolve Desktop permission before claiming delivery
        let stem = desktopStem(kind, date: date)
        return try desktopMoves.withLock {
            var n = 1
            var destination = desktop.appendingPathComponent(stem + suffix)
            while files.fileExists(atPath: destination.path) {
                n += 1
                destination = desktop.appendingPathComponent("\(stem) \(n)" + suffix)
            }
            guard job?.commit() ?? true else { throw CancellationError() }
            try files.moveItem(at: item, to: destination)
            return destination.lastPathComponent
        }
    }

    // MARK: Pages (Save all)

    /// The iPad sends its kept pages and the current one as `begin`, `ops` (each page's ops in frames under 60 KB) and `save`.
    /// Each page is drawn on a board of its own in the Board window's page, then the folder is written; the answer is `done`.
    private func handlePages(_ c: Client, _ msg: [String: Any]) {
        guard let rid = Self.integer(msg["rid"], in: 0...Int(Int32.max)) else { return }
        func done(_ fields: [String: Any]) { send(c, ["t": "pages", "op": "done", "rid": rid].merging(fields) { $1 }) }
        switch msg["op"] as? String {
        case "begin":
            pageSave = (c.id, rid, [:])
        case "ops":
            guard pageSave?.client == c.id, pageSave?.rid == rid,
                  let i = Self.integer(msg["i"], in: 0...9999), let ops = msg["ops"] as? [[String: Any]] else { return }
            pageSave?.pages[i, default: []].append(contentsOf: ops)
        case "save":
            guard let saving = pageSave, saving.client == c.id, saving.rid == rid else { return }
            pageSave = nil
            guard let n = Self.integer(msg["n"], in: 1...10000), saving.pages.count == n,
                  (0..<n).allSatisfy({ saving.pages[$0]?.isEmpty == false }) else {
                done(["ok": false, "why": "The pages did not all reach the Mac; nothing was saved"])
                return
            }
            // The save was heard whole (every page, the count, this request).
            let reply: [String: Any] = ["t": "pages", "op": "done", "rid": rid, "ok": false]
            start(c, reply, seconds: min(100, Self.exportLimit + 2 * n), tooLong: "The Mac took too long. Nothing was saved") { [board] job in
                guard board.loaded else { return ["why": "The Board window is not ready; nothing was saved"] }
                var pngs: [Data] = []
                for i in 0..<n {
                    guard job.inTime else { return [:] }
                    do {
                        pngs.append(try await board.png(of: saving.pages[i] ?? []))
                    } catch BoardWindow.RenderError.missingPicture {
                        return ["why": "A pasted picture on page \(i + 1) could not be read; nothing was saved"]
                    } catch {
                        return ["why": "Page \(i + 1) could not be drawn; nothing was saved"]
                    }
                }
                do {
                    let drawn = pngs
                    let name = try await Task.detached {
                        try Self.saveToDesktop(kind: "Pages", suffix: "", job: job) { try Self.writePages(drawn, to: $0) }
                    }.value
                    log.notice("pages save: \(n) pages to \(name, privacy: .public)")
                    return ["ok": true, "name": name, "n": n]
                } catch {
                    log.error("pages save failed: \(error.localizedDescription, privacy: .public)")
                    return ["why": "Could not write to the Desktop (\(error.localizedDescription)); nothing was saved"]
                }
            }
        default:
            log.debug("client \(c.id): unknown pages op \(msg["op"] as? String ?? "", privacy: .public)")
        }
    }

    /// Makes `folder` with `Page 01.png`, `Page 02.png`, ... and `Pages.pdf` (one page each, in order).
    nonisolated private static func writePages(_ pngs: [Data], to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let width = max(2, String(pngs.count).count)
        for (i, data) in pngs.enumerated() {
            let page = String(repeating: "0", count: width - String(i + 1).count) + String(i + 1)
            try data.write(to: folder.appendingPathComponent("Page \(page).png"))
        }
        try pdf(of: pngs).write(to: folder.appendingPathComponent("Pages.pdf"))
    }

    /// One 16:9 PDF page per PNG, in order.
    nonisolated private static func pdf(of pngs: [Data]) throws -> Data {
        struct Failure: LocalizedError { var errorDescription: String? { "the PDF could not be made" } }
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        guard let consumer = CGDataConsumer(data: out), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw Failure() }
        for data in pngs {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure() }
            context.beginPDFPage(nil)
            context.draw(image, in: box)
            context.endPDFPage()
        }
        context.closePDF()
        return out as Data
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        let c = Client(id: nextID, conn: conn)
        nextID += 1
        clients[c.id] = c
        log.notice("client \(c.id) connected from \(String(describing: conn.endpoint), privacy: .public)")
        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.sendChallenge(c)
                case .failed(let error): self?.end(c, reason: "failed: \(error)", closeFrame: false)
                case .cancelled: self?.end(c, reason: "cancelled", closeFrame: false)
                default: break
                }
            }
        }
        conn.start(queue: .main)
        receive(c)
    }

    private func receive(_ c: Client) {
        c.conn.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, !c.ended else { return }
                let arrived = DispatchTime.now()
                if let error {
                    self.end(c, reason: "receive error: \(error)", closeFrame: false)
                    return
                }
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard let meta else {
                    self.end(c, reason: "connection closed by peer", closeFrame: false)
                    return
                }
                c.lastFrame = ProcessInfo.processInfo.systemUptime  // every frame counts, pings included
                switch meta.opcode {
                case .close:
                    self.end(c, reason: "close frame from peer", closeFrame: false)
                    return
                case .text, .binary:
                    self.handle(c, data ?? Data(), arrived: arrived)
                default:
                    break
                }
                if !c.ended { self.receive(c) }
            }
        }
    }

    /// The only way a client ends. If it is the active client, its held button is released first.
    /// `farewell` ("denied", "replaced") is sent as {"t": farewell} just before the close frame.
    private func end(_ c: Client, reason: String, farewell: String? = nil, closeFrame: Bool) {
        guard !c.ended else { return }
        c.ended = true
        clients[c.id] = nil
        c.asker.leave()  // this client's picks still waiting on an app must not raise a window for nobody (the menu's are not touched)
        for job in c.jobs {
            job.timer?.cancel()
            job.timer = nil
            if job.end() { job.task?.cancel() }
        }
        c.jobs = []
        if active === c {
            active = nil
            cancelPendingDown()
            pen.release(reason: "client \(c.id) \(reason)")
            targets.publishDeferredFrame()
            outline.reset()
            projection.hide()
            annotation.closeOpen()
        }
        if pageSave?.client == c.id { pageSave = nil }
        log.notice("client \(c.id) closed: \(reason, privacy: .public)")
        let conn = c.conn
        conn.stateUpdateHandler = nil  // breaks the Client <-> handler cycle; the clients dictionary was the owner
        // Frames only go out on a finished WebSocket handshake; otherwise they would queue forever.
        guard closeFrame, case .ready = conn.state else {
            conn.cancel()
            return
        }
        if let farewell { write(conn, ["t": farewell]) }
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = .protocolCode(.normalClosure)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        conn.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        // A connection that has not proven the token within 10 s is closed.
        for c in Array(clients.values) where !c.authed && now - c.opened >= Self.idleLimit {
            end(c, reason: "no valid hello within \(Int(Self.idleLimit)) s", closeFrame: true)
        }
        targets.publishDeferredFrame()
        guard let c = active else { return }
        if pencilActive, pen.held == nil, now - lastContact >= Self.quietAfter {
            pencilActive = false
            if targets.current.id == "window" { log.notice("follow: Pencil quiet for \(Int(Self.quietAfter)) s; background window reads paused") }
        }
        if pendingDown == nil, pencilActive { targets.followWindow() }  // keeps a window target's frame fresh while the Pencil is in use
        let silent = now - c.lastFrame
        if silent >= Self.idleLimit {
            // A logged-in client silent for 10 s is gone; end() releases any held button first.
            end(c, reason: "silent for \(String(format: "%.2f", silent)) s", closeFrame: true)
        } else if silent >= Self.silenceLimit {
            // Stuck-button watchdog: silent for 2 s mid-stroke loses the held button, and a tap still waiting to come forward.
            if pendingDown != nil {
                log.notice("client \(c.id) silent for \(String(format: "%.2f", silent)) s; waiting pen-down dropped")
                dropPendingDown()
            }
            if pen.held != nil {
                pen.release(reason: "client \(c.id) silent for \(String(format: "%.2f", silent)) s")
                targets.publishDeferredFrame()
            }
        }
    }

    // MARK: Protocol

    private func handle(_ c: Client, _ data: Data, arrived: DispatchTime) {
        guard let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = msg["t"] as? String
        else {
            log.error("client \(c.id): frame is not a protocol message")
            if !c.authed { deny(c, why: "first frame is not a protocol message") }
            return
        }

        guard c.authed else {
            guard t == "hello" else {
                deny(c, why: "first frame was not hello")
                return
            }
            if let proof = msg["proof"] as? String {
                // The native WebSocket client proves the token by authenticating the challenge.
                if Self.proofIsValid(proof, nonce: c.nonce, challenged: c.challenged) {
                    c.version = Self.integer(msg["v"], in: 0...2) == 2 ? 2 : 1
                    authenticate(c)
                } else {
                    deny(c, why: c.challenged ? "wrong proof" : "proof without a challenge")
                }
            } else if let token = msg["token"] as? String, Self.tokenIsValid(token) {
                c.version = Self.integer(msg["v"], in: 0...2) == 2 ? 2 : 1
                authenticate(c)  // the web page cannot sign over http, so it still sends the token
            } else {
                deny(c, why: "wrong token")
            }
            return
        }
        guard c === active else { return }

        /// Wire numbers; anything missing or non-finite counts as absent.
        func num(_ key: String) -> Double? {
            guard let value = (msg[key] as? NSNumber)?.doubleValue, value.isFinite else { return nil }
            return value
        }
        let x = num("x"), y = num("y")
        let pressure = num("p") ?? 0
        let tilt = (num("tx") ?? 0, num("ty") ?? 0)
        func input(_ event: InputEvent) { route(c, Input(event: event, arrived: arrived)) }

        switch t {
        case "hover":
            input(.hover(x: x, y: y))
        case "down":
            guard let x, let y, msg["gen"] == nil || num("gen").flatMap({ Int(exactly: $0) }) == targets.generation else { return }
            input(.down(Down(x: x, y: y, pressure: pressure, tilt: tilt, right: msg["b"] as? String == "right")))
        case "move":
            input(.move(x: x, y: y, pressure: pressure, tilt: tilt))
        case "up":
            input(.up(x: x, y: y))
        case "target":
            cancelPendingDown()
            targets.followWindow(force: true)  // a fresh read is on its way; a resize is pushed when it lands
            // Every request is answered with the target, even when nothing changed, so the page stays in sync.
            // Choosing a window talks to other apps, so its answer comes when that is done; the rest answer now.
            if let id = msg["id"] as? String, id == "window" {
                if msg["pick"] != nil {
                    // A pick that is not a whole number cannot name a listed window: nothing changes.
                    if let n = num("pick").flatMap({ Int(exactly: $0) }) {
                        targets.pick(window: n, asker: c.asker) { [weak self] choice in self?.replyTarget(c, why: choice.why) }
                    } else {
                        log.error("client \(c.id): window pick is not a whole number")
                        replyTarget(c)
                    }
                } else {
                    targets.selectFrontWindow(asker: c.asker) { [weak self] choice in self?.replyTarget(c, why: choice.why) }
                }
            } else {
                if let id = msg["id"] as? String { targets.select(id) }
                replyTarget(c)
            }
        case "windows":
            // Built on the Accessibility queue; pings, hover and down keep flowing meanwhile, and if a newer request
            // overtakes this one only the newer is answered.
            targets.requestWindowList { [weak self] list in
                guard let self, !c.ended, c === active else { return }
                send(c, ["t": "windows", "list": list])
            }
        case "region":
            // The part of the target the iPad is zoomed to. Pencil coordinates already arrive mapped into it;
            // the Mac only draws it for a moment.
            if let rx = x, let ry = y, let rw = num("w"), let rh = num("h") {
                guard let rev = pageRev(c, msg) else { return }
                let w = min(max(rw, 0.01), 1), h = min(max(rh, 0.01), 1)
                outline.set(CGRect(x: min(max(rx, 0), 1 - w), y: min(max(ry, 0), 1 - h), width: w, height: h))
                projection.region(rev: rev)  // pictures of the old part are never sent under this rev
                lastContact = ProcessInfo.processInfo.systemUptime  // the outline was just on show
            }
        case "show":
            // Project the target area onto the iPad as w x h pixel frames, or stop.
            if msg["on"] as? Bool == true {
                if let w = num("w").flatMap({ Int(exactly: $0.rounded()) }), let h = num("h").flatMap({ Int(exactly: $0.rounded()) }) {
                    guard let rev = pageRev(c, msg) else { return }
                    projection.show(owner: c.id, w: w, h: h, rev: rev, tagged: c.version == 2)
                }
            } else {
                projection.hide()
            }
        case "frame":
            if let n = num("ack"), n >= 0, n <= Double(UInt32.max) { projection.ack(UInt32(n)) }
        case "key":
            if let name = msg["name"] as? String { input(.key(name)) }
        case "ping":
            send(c, ["t": "pong"])
        case "board":
            cancelPendingDown()
            handleBoard(c, msg)
        case "ink":
            cancelPendingDown()
            forwardInk(msg)
        case "annot":
            cancelPendingDown()
            handleAnnot(c, msg)
        case "pages":
            handlePages(c, msg)
        case "img":
            handleImage(c, msg)
        case "hello":
            break
        default:
            log.debug("client \(c.id): unknown message \(t, privacy: .public)")
        }
    }

    /// Records accepted Pencil contact and returns true when the Pencil came back after more than 10 seconds away.
    private func recordPencilContact() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let returning = now - lastContact > 10
        lastContact = now
        if !pencilActive {
            pencilActive = true
            if targets.current.id == "window" { log.notice("follow: Pencil active again; background window reads resumed") }
        }
        return returning
    }

    /// PencilPad's own click-through overlays (the zoom outline and Annotate marks), ignored when checking if a window is covered.
    private func ignoredOverlayWindowIDs() -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        if let id = outline.windowID { ids.insert(id) }
        if let id = annotation.overlayWindowID { ids.insert(id) }
        return ids
    }

    // MARK: Pen input

    /// Pencil input waits behind a pen-down that is still bringing its window forward; otherwise it is acted on now.
    /// False when a tap was dropped (it and everything queued behind it is gone): a replay stops there.
    @discardableResult
    private func route(_ c: Client, _ input: Input) -> Bool {
        guard let count = pendingDown?.queue.count else { return perform(c, input) }
        guard count < Self.queueLimit else {
            log.notice("client \(c.id): too much input behind a waiting pen-down; dropped")
            dropPendingDown(toast: c)
            return false
        }
        pendingDown?.queue.append(input)
        return true
    }

    /// Acts on one input at the target's frame as it is now. False when it dropped a tap.
    private func perform(_ c: Client, _ input: Input) -> Bool {
        func mapped(_ x: Double?, _ y: Double?) -> CGPoint? {
            x.flatMap { x in y.map { y in targets.current.point(x: x, y: y) } }
        }
        switch input.event {
        case .hover(let x, let y):
            if pen.held != nil {
                pen.release(reason: "hover arrived while button held")
                targets.publishDeferredFrame()
            }
            targets.followWindow()
            if recordPencilContact() { outline.flash() }
            if let at = mapped(x, y) { pen.hover(at) }
        case .down(let down):
            if pen.held != nil { pen.release(reason: "down arrived while button held") }
            let ignored = ignoredOverlayWindowIDs()
            switch targets.prepareForDown(x: down.x, y: down.y, ignoring: ignored) {
            case .unavailable:
                log.notice("down dropped: target window \(self.targets.current.name, privacy: .public) is not readable")
                send(c, ["t": "toast", "why": Self.notForwardMessage])
                return false
            case .ready:
                post(down, arrived: input.arrived)
            case .covered:
                nextDownID += 1
                let id = nextDownID
                let pending = PendingDown(id: id, clientID: c.id, generation: targets.generation, down: down, arrived: input.arrived)
                pendingDown = pending
                guard DispatchTime.now() < pending.deadline else {
                    finishPendingDown(id)
                    return false
                }
                DispatchQueue.main.asyncAfter(deadline: pending.deadline) { [weak self] in
                    MainActor.assumeIsolated { self?.finishPendingDown(id) }
                }
                targets.bringForwardForDown(x: down.x, y: down.y, ignoring: ignored, asker: c.asker, deadline: pending.deadline) { [weak self] outcome in
                    self?.finishPendingDown(id, outcome: outcome)
                }
            }
        case .move(let x, let y, let pressure, let tilt):
            guard pen.held != nil else { return true }
            _ = recordPencilContact()
            if let at = mapped(x, y) { pen.move(at, pressure: pressure, tilt: tilt) }
        case .up(let x, let y):
            guard pen.held != nil else { return true }
            _ = recordPencilContact()
            if let at = mapped(x, y) { pen.up(at) } else { pen.release(reason: "up without coordinates") }
            targets.publishDeferredFrame()  // a frame the click adopted, or a resize seen while the button was held
        case .key(let name):
            pen.key(name)
        }
        return true
    }

    /// Posts the down at the target's current frame, then flashes the zoom outline if the Pencil is coming back.
    @discardableResult
    private func post(_ down: Down, arrived: DispatchTime, before deadline: DispatchTime? = nil) -> Bool {
        let target = targets.current
        let point = target.point(x: down.x, y: down.y)
        let region = outline.region ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard pen.down(point, page: CGPoint(x: down.x, y: down.y), target: target, region: region,
                       pressure: down.pressure, tilt: down.tilt, right: down.right, arrived: arrived, before: deadline) else { return false }
        if recordPencilContact() { outline.flash() }
        return true
    }

    private static let notForwardMessage = "The window could not be brought forward"

    /// Drops the waiting pen-down and everything queued behind it: no click, no key, nothing posted later. With a client, it is
    /// told once why. A raise still running is cancelled and its answer is ignored.
    private func dropPendingDown(toast c: Client? = nil) {
        guard pendingDown != nil else { return }
        pendingDown = nil
        targets.cancelPendingDownRaise()
        if pen.held != nil { pen.release(reason: "waiting pen-down dropped") }
        if let c { send(c, ["t": "toast", "why": Self.notForwardMessage]) }
        targets.followWindow(force: true)
        targets.publishDeferredFrame()
    }

    private func cancelPendingDown() { dropPendingDown() }

    private func dropTimedOutDown(_ c: Client) {
        log.notice("down dropped: target window \(self.targets.current.name, privacy: .public) did not come forward in time")
        dropPendingDown(toast: c)
    }

    /// The timer and raise result resolve the same pending tap on the main actor.
    private func finishPendingDown(_ id: Int, outcome: DownRaiseOutcome? = nil) {
        guard let pending = pendingDown, pending.id == id, let c = active, c.id == pending.clientID, !c.ended else { return }
        guard pending.generation == targets.generation else { dropPendingDown(); return }
        guard let outcome, DispatchTime.now() < pending.deadline else {
            dropTimedOutDown(c)
            return
        }
        switch outcome {
        case .cancelled:
            dropPendingDown()
        case .failed:
            log.notice("down dropped: target window \(self.targets.current.name, privacy: .public) could not be brought forward")
            dropPendingDown(toast: c)
        case .ready(let rect):
            targets.adoptDownFrame(rect)
            guard post(pending.down, arrived: pending.arrived, before: pending.deadline) else {
                if DispatchTime.now() >= pending.deadline { dropTimedOutDown(c) } else { dropPendingDown(toast: c) }
                return
            }
            replayingInput = true
            pendingDown = nil
            for input in pending.queue {
                if !route(c, input) { break }  // another covered tap queues the rest behind itself
            }
            replayingInput = false
            targets.followWindow(force: true)
            targets.publishDeferredFrame()
        }
    }

    /// A JSON number that is a whole number inside `range` (not a Boolean, a fraction, or out of range), else nil. Checked before any
    /// conversion, so no value from the wire can trap.
    nonisolated static func integer(_ any: Any?, in range: ClosedRange<Int>) -> Int? {
        guard let n = any as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), d >= Double(range.lowerBound), d <= Double(range.upperBound) else { return nil }
        return Int(d)
    }

    /// The `rev` on a `show` or `region` from a v2 page, as the 16 bits that ride on frames (0 for main's page, whose `rev` is
    /// ignored). A v2 page's message with no usable `rev` (not a whole number from 0 to 2^31) is ignored.
    private func pageRev(_ c: Client, _ msg: [String: Any]) -> UInt16? {
        guard c.version == 2 else { return 0 }
        guard let rev = Self.integer(msg["rev"], in: 0...(1 << 31)) else {
            log.notice("client \(c.id): \(msg["t"] as? String ?? "", privacy: .public) without a usable rev; ignored")
            return nil
        }
        return UInt16(truncatingIfNeeded: rev)
    }

    private func replyTarget(_ c: Client, why: String? = nil) {
        guard !c.ended else { return }
        sendTarget(c, why: why)
    }

    private func sendChallenge(_ c: Client) {
        guard !c.ended, !c.authed, !c.challenged else { return }
        c.challenged = true
        send(c, ["t": "challenge", "nonce": c.nonce.base64EncodedString()])
    }

    /// HMAC-SHA256 with the token's UTF-8 bytes as the key and the nonce as the message; compared in constant time.
    private static func proofIsValid(_ proof: String, nonce: Data, challenged: Bool) -> Bool {
        guard challenged, let given = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: nonce, using: SymmetricKey(data: Data(Settings.token.utf8)))
    }

    /// The raw token from the page, also compared in constant time (both sides are signed with a throwaway key first).
    private static func tokenIsValid(_ given: String) -> Bool {
        let key = SymmetricKey(size: .bits256)
        let expected = HMAC<SHA256>.authenticationCode(for: Data(Settings.token.utf8), using: key)
        return HMAC<SHA256>.isValidAuthenticationCode(expected, authenticating: Data(given.utf8), using: key)
    }

    private func authenticate(_ c: Client) {
        if let old = active, old !== c {
            end(old, reason: "replaced by newer client \(c.id)", farewell: "replaced", closeFrame: true)
        }
        c.authed = true
        c.lastFrame = ProcessInfo.processInfo.systemUptime
        active = c
        log.notice("hello accepted: client \(c.id)")
        send(c, ["t": "hello", "screens": targets.screens.map(\.json), "target": targetJSON()])
        reportBoard(to: c)  // the page never relies on a remembered window state
        syncAnnot(c)  // the marks outlive a connection; the page is given them whole
    }

    private func deny(_ c: Client, why: String) {
        log.notice("hello denied: client \(c.id) (\(why, privacy: .public))")
        end(c, reason: "denied", farewell: "denied", closeFrame: true)
    }

    private func send(_ c: Client, _ msg: [String: Any]) {
        guard !c.ended else { return }
        write(c.conn, msg)
    }

    /// One projection frame: a 4-byte big-endian number, then the JPEG.
    private func sendBinary(_ c: Client, _ data: Data) {
        guard !c.ended else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
        c.conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
            if let error { log.error("frame send failed: \(error, privacy: .public)") }
        })
    }

    private func write(_ conn: NWConnection, _ msg: [String: Any], then: (@Sendable () -> Void)? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { then?(); return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
            if let error { log.error("send failed: \(error, privacy: .public)") }
            then?()
        })
    }
}
