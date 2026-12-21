import AppKit
import ApplicationServices
import CoreGraphics

/// One display. All geometry is CGDisplayBounds: global space, top-left origin, points.
struct Screen: Equatable {
    let id: String  // display UUID
    let name: String
    let bounds: CGRect
    let main: Bool

    var json: [String: Any] {
        ["id": id, "name": name, "w": bounds.width, "h": bounds.height, "main": main]
    }

    static func all() -> [Screen] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
                  let uuidString = CFUUIDCreateString(nil, uuid) as String?
            else { return nil }
            let displayID = CGDirectDisplayID(number.uint32Value)
            return Screen(id: uuidString, name: screen.localizedName,
                          bounds: CGDisplayBounds(displayID), main: CGDisplayIsMain(displayID) != 0)
        }
    }
}

/// The rect Pencil coordinates map into: a screen, or a window (which keeps following that window).
struct Target: Equatable {
    let id: String  // screen UUID or "window"
    let name: String
    let rect: CGRect
    /// A window target's app name, so the page can label its chip without taking `name` apart.
    var app: String? = nil

    var json: [String: Any] {
        var json: [String: Any] = ["id": id, "name": name, "w": rect.width, "h": rect.height]
        if let app { json["app"] = app }
        return json
    }

    /// x, y are 0...1 in the target, top-left origin. Clamped to the rect so the cursor never leaves it.
    func point(x: Double, y: Double) -> CGPoint {
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        let px = rect.minX + cx * rect.width, py = rect.minY + cy * rect.height
        return CGPoint(x: min(max(px, rect.minX), rect.maxX - 1),
                       y: min(max(py, rect.minY), rect.maxY - 1))
    }
}

/// An Accessibility element carried between queues. The Accessibility API may be used from any thread.
struct AXBox: @unchecked Sendable { let element: AXUIElement }

/// Numbers requests so an older one can tell, from any thread, that a newer one has overtaken it.
final class LatestRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; latest += 1; return latest }
    func isCurrent(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return n == latest }
}

/// Whoever asked for a window choice (one client). When it goes, only its own choices still waiting on an app are over; a
/// choice made from the Mac's menu has no asker and is never cancelled this way. Read from the Accessibility queue.
final class ChoiceAsker: @unchecked Sendable {
    private let lock = NSLock()
    private var gone = false
    func leave() { lock.lock(); defer { lock.unlock() }; gone = true }
    var hasLeft: Bool { lock.lock(); defer { lock.unlock() }; return gone }
}

/// A window from the Accessibility list, as the page's picker shows it and as a pick acts on it.
struct WindowInfo: @unchecked Sendable {
    let pid: pid_t
    let app: String
    let title: String
    let rect: CGRect
    let element: AXUIElement
    let front: Bool  // the frontmost app's focused window
}

enum WindowChoice {
    case selected, unavailable, missingWindowID

    var why: String? {
        self == .missingWindowID ? "This window could not be identified. Pick another window or a screen" : nil
    }
}

/// Result of checking the window server stack for a window target at a normalized click point.
enum DownWindowState: Equatable, Sendable {
    /// Target is on screen, owned by the expected app, has a valid frame, and is uncovered at the click point.
    case ready(CGRect)
    /// Target is on screen with a valid frame, but another normal-layer window covers the click point.
    case covered(CGRect)
    /// Target is not on screen, changed owner, or has no readable frame.
    case unavailable
}

/// Immediate pre-click verdict on the main actor.
enum DownPreparation: Equatable {
    /// Ready to click now (screen target, or window target already uncovered at the click point).
    case ready
    /// Window target is on screen but covered at the click point and must be brought forward first.
    case covered
    /// Window target is not on screen or its frame cannot be read; drop the down.
    case unavailable
}

/// Result of bringing a covered window target forward before posting a click.
enum DownRaiseOutcome: Equatable, Sendable {
    case ready, failed, cancelled
}

@MainActor
final class Targets {
    private let pen: Pen
    private(set) var screens: [Screen]
    /// Every target change (page pick, menu pick, display fallback) lifts a held button first,
    /// so a stroke never continues into a different rect.
    private(set) var current: Target {
        didSet {
            if current != oldValue {
                pen.release(reason: "target changed to \(current.name)")
                onChange?()
            }
            if current.id != "window" { followed = nil }
        }
    }
    /// Told whenever the target changes: another target, or the same window moved or resized.
    var onChange: (@MainActor () -> Void)?
    /// The app that owns the window target.
    var windowPID: pid_t? { current.id == "window" ? followed?.pid : nil }
    /// The window server's number for the window target: the one name that tells two windows of
    /// one app apart however alike their title and frame are.
    var windowID: CGWindowID? { current.id == "window" ? followed?.windowID : nil }
    /// Moves on each time a window is made the target, so "the same window" can be told from "another window".
    private(set) var windowSerial = 0
    /// Numbers every target choice (a screen, the front window, a pick, a window that went away), starting from a random
    /// base so a page that outlives a relaunch never mistakes the new count for its own. It rides the `target` and `annot`
    /// messages: the Mac drops any mark stamped with another number.
    private(set) var generation = Int.random(in: 1 << 20..<1 << 30)
    /// The Accessibility element of the window target, kept so the target follows that window.
    private var followed: (element: AXUIElement, pid: pid_t, windowID: CGWindowID)?
    /// Earliest time the followed window's frame is read again while only hovering.
    private var nextRead: TimeInterval = 0
    /// An app that did not answer is not asked again before this, not even for a Pencil down.
    private var retryAfter: TimeInterval = 0
    /// The window server showed a resize of this window while a button was held (see `adoptFrame`). Only that it did: the size
    /// that counts is read again at release.
    private var resizedWhileHeld: CGWindowID?
    /// The window list the page last asked for. Pick ids index into it until the next list.
    private var listed: [Int: WindowInfo] = [:]
    /// Which list request is the newest; an older one that finishes later is dropped, not answered.
    private let listRequests = LatestRequest()
    /// Counts target choices (a screen, the front window, a window pick). A window choice takes a while when the app is slow
    /// to answer; it only takes effect if no newer choice arrived meanwhile.
    private let choices = LatestRequest()
    /// Numbers tap-driven raises for covered windows so a newer tap, target change, or cancel stops an older poll at once.
    private let downRaises = LatestRequest()
    /// A covered pen-down is waiting for its raise. The frame the stroke will use is settled by that raise, so nothing else
    /// changes or publishes the target's frame until the stroke is over (set and cleared by the socket server).
    var downPending = false
    /// A click adopted a new frame for the window (a raise or a refreshed read changed its size). The page hears it once the
    /// stroke has ended, so the page's drawing area and zoom mapping stay one thing from the first point to the lift.
    private var frameChangeUnpublished = false
    /// A button is held, or a covered pen-down is waiting for its raise: the frame stays as the stroke started it.
    private var strokeFrameLocked: Bool { pen.held != nil || downPending }
    /// A follow read is out on the Accessibility queue; no second one goes until it is back.
    private var followInFlight = false
    /// Told when a window target's resize, or its disappearance, changed what the page shows.
    var onFollowChange: (@MainActor () -> Void)?
    /// Told after every target choice (see `generation`), even one that picked what was already the target.
    var onChoice: (@MainActor () -> Void)?

    init(pen: Pen) {
        self.pen = pen
        let screens = Screen.all()
        self.screens = screens
        current = Self.preferred(screens).map { Target(id: $0.id, name: $0.name, rect: $0.bounds) }
            ?? Target(id: "none", name: "No screen", rect: CGDisplayBounds(CGMainDisplayID()))
    }

    /// The saved screen when it is connected, else main for now. Never writes the saved choice:
    /// only an explicit pick in select() does, so a screen that drops out is picked back up when it returns.
    private static func preferred(_ screens: [Screen]) -> Screen? {
        let savedID = Settings.targetScreenID
        if let saved = screens.first(where: { $0.id == savedID }) { return saved }
        if let savedID {
            log.notice("target: saved screen \(savedID, privacy: .public) is not connected; using main for now, saved choice kept")
        }
        return screens.first { $0.main } ?? screens.first
    }

    /// Pick a screen by UUID (persisted). Returns false if nothing changed. A window is chosen with
    /// `selectFrontWindow` or `pick(window:)`, which talk to other apps and so never run on the main thread.
    @discardableResult
    func select(_ id: String) -> Bool {
        _ = choices.next()
        _ = downRaises.next()
        guard let screen = screens.first(where: { $0.id == id }) else {
            log.error("target: unknown screen id \(id, privacy: .public); keeping \(self.current.name, privacy: .public)")
            return false
        }
        if current.id == screen.id { return true }  // already the target: the picture, marks and stream stay as they are
        current = Target(id: screen.id, name: screen.name, rect: screen.bounds)
        Settings.targetScreenID = screen.id
        log.notice("target: \(self.current.name, privacy: .public) \(self.current.id, privacy: .public) rect \(NSStringFromRect(self.current.rect), privacy: .public)")
        choose()
        return true
    }

    /// Re-read displays. Returns which parts changed so the caller can push them to the page.
    func refresh() -> (screens: Bool, target: Bool) {
        let fresh = Screen.all()
        let screensChanged = fresh != screens
        screens = fresh
        // A window target stays put; a screen target follows the saved choice (back to it when it returns).
        guard current.id != "window", let want = Self.preferred(fresh) else { return (screensChanged, false) }
        let old = current
        current = Target(id: want.id, name: want.name, rect: want.bounds)  // didSet releases a held button on change
        if current != old {
            log.notice("target: now \(self.current.name, privacy: .public) rect \(NSStringFromRect(self.current.rect), privacy: .public)")
        }
        return (screensChanged, current != old)
    }

    // MARK: Windows (Accessibility API; global top-left points, the same space as CGDisplayBounds)
    //
    // Every Accessibility call is made on one background queue (AXWindows.queue). An app that stops answering costs its
    // 0.5 s timeout there and never on the main thread, so pings, hover and down keep flowing. The main actor only stores
    // what comes back, and it alone changes the target.

    /// Builds the list of windows a person can point the Pencil at (front to back) on the Accessibility queue, then
    /// stores it for `pick(window:)` and hands it to `done`. Ids are 1...n and last until the next list. If a newer
    /// request overtakes this one, this one is dropped and never answered.
    func requestWindowList(_ done: @escaping @MainActor ([[String: Any]]) -> Void) {
        let mine = listRequests.next(), requests = listRequests
        let me = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isTerminated }
            .map { AXWindows.App(pid: $0.processIdentifier, name: $0.localizedName ?? "App") }
        AXWindows.queue.async { [weak self] in
            let started = DispatchTime.now().uptimeNanoseconds
            guard let found = AXWindows.list(apps: apps, frontPID: frontPID, isCurrent: { requests.isCurrent(mine) }) else {
                log.notice("window list: request \(mine) was overtaken by a newer one; dropped")
                return
            }
            log.notice("window list: \(found.count) windows from \(apps.count) apps built in \(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6, format: .fixed(precision: 1)) ms, off the main thread")
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finishList(found, request: mine, done) } }
        }
    }

    private func finishList(_ found: [WindowInfo], request: Int, _ done: @MainActor ([[String: Any]]) -> Void) {
        guard listRequests.isCurrent(request) else { return }
        listed = [:]
        done(found.enumerated().map { n, info in
            listed[n + 1] = info
            let isCurrent = current.id == "window" && followed.map { CFEqual($0.element, info.element) } == true
            return ["id": n + 1, "app": info.app, "title": info.title, "w": Int(info.rect.width.rounded()),
                    "h": Int(info.rect.height.rounded()), "front": info.front, "current": isCurrent]
        })
    }

    /// Makes the front app's focused window the target (read now, not persisted).
    /// `asker` is whoever asked (nil: the Mac's menu); a choice whose asker has gone is not applied, and takes no further
    /// Accessibility step once that is known.
    func selectFrontWindow(asker: ChoiceAsker? = nil, _ done: @escaping @MainActor (WindowChoice) -> Void) {
        let mine = choices.next(), choices = choices
        _ = downRaises.next()
        let live: @Sendable () -> Bool = { choices.isCurrent(mine) && asker?.hasLeft != true }
        guard let front = NSWorkspace.shared.frontmostApplication else {
            log.error("target window: no frontmost app; keeping previous target")
            done(.unavailable)
            return
        }
        let pid = front.processIdentifier, name = front.localizedName ?? "App"
        AXWindows.queue.async { [weak self] in
            // A newer choice that is already in makes this one pointless: skip the Accessibility calls altogether, and
            // look again after each blocking read.
            var box = live() ? AXWindows.focusedWindow(pid: pid, name: name) : nil
            if !live() { box = nil }
            let target = box.flatMap { AXWindows.windowTarget($0.element, app: name) }
            let windowID = live() && target != nil ? box.flatMap { AXWindows.windowID($0.element) } : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { done(.unavailable); return }
                    guard live() else {  // a newer choice came in, or the asker left, while this one waited on the app
                        log.notice("target: front window choice overtaken or its client is gone; not applied")
                        done(.unavailable)
                        return
                    }
                    guard let box, let target else { done(.unavailable); return }
                    guard let windowID else {
                        log.error("target window: no window id for \(name, privacy: .public); keeping previous target")
                        done(.missingWindowID)
                        return
                    }
                    self.current = target
                    self.follow(box.element, pid, windowID: windowID)
                    log.notice("target: \(self.current.name, privacy: .public) \(self.current.id, privacy: .public) rect \(NSStringFromRect(self.current.rect), privacy: .public)")
                    done(.selected)
                }
            }
        }
    }

    /// Makes window `n` of the latest list the target and brings it to the front: restore it if minimized,
    /// activate its app, raise it, make it the app's main window. A window without a server id cannot be targeted.
    func pick(window n: Int, asker: ChoiceAsker? = nil, _ done: @escaping @MainActor (WindowChoice) -> Void) {
        let mine = choices.next(), choices = choices
        _ = downRaises.next()
        let live: @Sendable () -> Bool = { choices.isCurrent(mine) && asker?.hasLeft != true }
        guard let info = listed[n] else {
            log.error("target: unknown window id \(n); keeping \(self.current.name, privacy: .public)")
            done(.unavailable)
            return
        }
        AXWindows.queue.async { [weak self] in
            // Everything the pick needs to be accepted is read first. A pick that will be refused unhides, raises and
            // activates nothing. A hidden app's windows still answer position and size, so no unhide is needed to read them.
            let windowID = live() ? AXWindows.windowID(info.element) : nil
            let target = windowID != nil && live() ? AXWindows.windowTarget(info.element, app: info.app) : nil
            let codes = target.flatMap { _ -> (frontmost: AXError, raised: AXError, main: AXError)? in
                if let running = NSRunningApplication(processIdentifier: info.pid), running.isHidden, live() {
                    running.unhide()
                }
                return AXWindows.raise(info, isCurrent: live)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { done(.unavailable); return }
                    guard live() else {  // a newer choice came in, or the asker left, while this one waited on the app
                        log.notice("target: window pick \(n) overtaken or its client is gone; not applied")
                        done(.unavailable)
                        return
                    }
                    guard let windowID else {
                        log.error("target window: no window id for \(info.app, privacy: .public); keeping previous target")
                        done(.missingWindowID)
                        return
                    }
                    guard let target, let codes else { done(.unavailable); return }  // nothing was raised or activated
                    let activated = NSRunningApplication(processIdentifier: info.pid)?.activate() ?? false
                    log.notice("pick \(n): \(info.app, privacy: .public) frontmost \(codes.frontmost.rawValue) raise \(codes.raised.rawValue) main \(codes.main.rawValue) activate \(activated)")
                    if windowID == self.windowID { done(.selected); return }  // already the target window
                    self.current = target
                    self.follow(info.element, info.pid, windowID: windowID)
                    log.notice("target: \(self.current.name, privacy: .public) picked from the window list, rect \(NSStringFromRect(self.current.rect), privacy: .public)")
                    done(.selected)
                }
            }
        }
    }

    /// Starts following a window: its frame is read fresh, and no earlier timeout counts against it.
    private func follow(_ element: AXUIElement, _ pid: pid_t, windowID: CGWindowID) {
        followed = (element, pid, windowID)
        windowSerial += 1
        nextRead = 0
        retryAfter = 0
        choose()
    }

    /// A target choice took effect: marks and pictures made for the one before are no longer this one's.
    private func choose() {
        _ = downRaises.next()
        generation += 1
        resizedWhileHeld = nil
        frameChangeUnpublished = false
        onChoice?()
    }

    /// Stops any in-flight tap-driven raise from polling further or delivering its result.
    func cancelPendingDownRaise() {
        _ = downRaises.next()
    }

    /// A window target follows its window. Its frame is read on the Accessibility queue, at most every 250 ms (`force`
    /// skips that wait), and the answer is applied here when it comes back; nothing on the main thread waits for it.
    /// Never while a button is held, so a window that moves mid-drag cannot release it. Only a definite answer ends the
    /// target: a window or app that no longer exists drops it to the main screen, the same fallback a vanished display
    /// takes. A busy app that does not answer keeps the last frame and is not asked again for a second.
    func followWindow(force: Bool = false) {
        guard current.id == "window", let followed, !strokeFrameLocked, !followInFlight else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= retryAfter, force || now >= nextRead else { return }
        nextRead = now + 0.25
        followInFlight = true
        let serial = windowSerial, box = AXBox(element: followed.element), pid = followed.pid
        AXWindows.queue.async { [weak self] in
            let read = AXWindows.frame(of: box.element)
            let rect = read.rect, error = read.error
            let running = NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyFollow(rect, error, appRunning: running, serial: serial) } }
        }
    }

    /// The window server's own reading of the window target's frame (the Annotate overlay's reader). A resize it sees reaches
    /// the page and Show even while the Pencil is quiet. Not while a button is held (it is published on release), and a gap under
    /// 2 points is the two sources disagreeing about the border, not a resize.
    func adoptFrame(_ rect: CGRect, of window: CGWindowID) {
        guard current.id == "window", windowID == window, rect.width >= 1, rect.height >= 1,
              abs(rect.width - current.rect.width) >= 2 || abs(rect.height - current.rect.height) >= 2 else { return }
        // While a button is held the geometry the drag started in stays. The reader will not say it again, so only the fact is
        // kept: on release the size is read afresh (see `publishDeferredFrame`), never an intermediate one remembered here.
        guard !strokeFrameLocked else { resizedWhileHeld = window; return }
        resizedWhileHeld = nil
        current = Target(id: current.id, name: current.name, rect: rect, app: current.app)
        onFollowChange?()
    }

    /// The stroke is over (no button held, no covered pen-down waiting). A frame a click adopted is published now. A resize seen
    /// while a button was held is applied as the window's size is now, read from the window server (if it is back where it
    /// started, nothing is published).
    func publishDeferredFrame() {
        guard !strokeFrameLocked else { return }
        if frameChangeUnpublished {
            frameChangeUnpublished = false
            onFollowChange?()
        }
        guard let window = resizedWhileHeld else { return }
        guard let now = Self.serverFrame(of: window) else { return }  // unread: keep the note, the next tick retries
        resizedWhileHeld = nil
        adoptFrame(now, of: window)
    }

    /// Normal window layer (excludes the menu bar, Dock, status items, floating panels, and desktop widgets).
    nonisolated private static let normalWindowLayer = Int(CGWindowLevelForKey(.normalWindow))
    /// The window server's frame for one window (no Accessibility call, so a hung app cannot stall it), or nil if it has none.
    private static func serverFrame(of window: CGWindowID, visibleOwner: pid_t? = nil) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]] ?? []
        guard let entry = list.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window }),
              let bounds = entry[kCGWindowBounds as String] as? NSDictionary else { return nil }
        if let visibleOwner {
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == visibleOwner,
                  (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true else { return nil }
        }
        return CGRect(dictionaryRepresentation: bounds as CFDictionary)
    }

    /// True if the window still exists in the window server under `ownerPID`.
    nonisolated private static func windowExists(_ window: CGWindowID, ownerPID: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]] ?? []
        return list.contains {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownerPID
        }
    }

    /// Reads the on-screen window stack front to back and checks whether `window` (owned by `ownerPID`) is visible
    /// and uncovered at normalized `(x, y)`. Ignores non-normal layers and `ignoring` (PencilPad's own overlays).
    nonisolated static func inspectWindow(
        _ window: CGWindowID,
        ownerPID: pid_t,
        atX x: Double,
        y: Double,
        ignoring: Set<CGWindowID>
    ) -> DownWindowState {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return inspectWindowStack(list, window: window, ownerPID: ownerPID, atX: x, y: y, ignoring: ignoring)
    }

    /// Pure evaluation of a front-to-back window server list against `window` and normalized `(x, y)`.
    nonisolated static func inspectWindowStack(
        _ list: [[String: Any]],
        window: CGWindowID,
        ownerPID: pid_t,
        atX x: Double,
        y: Double,
        ignoring: Set<CGWindowID>
    ) -> DownWindowState {
        guard let targetIndex = list.firstIndex(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window }) else {
            return .unavailable
        }
        let targetEntry = list[targetIndex]
        guard (targetEntry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownerPID,
              (targetEntry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              let targetBounds = targetEntry[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: targetBounds as CFDictionary),
              rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.width >= 1, rect.height >= 1 else {
            return .unavailable
        }
        let clickPoint = Target(id: "window", name: "", rect: rect).point(x: x, y: y)
        for entry in list[..<targetIndex] {
            if let num = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value, ignoring.contains(num) { continue }
            guard (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == normalWindowLayer else { continue }
            if let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { continue }
            guard let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let other = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  other.minX.isFinite, other.minY.isFinite, other.width.isFinite, other.height.isFinite,
                  other.width >= 1, other.height >= 1 else { continue }
            if other.contains(clickPoint) { return .covered(rect) }
        }
        return .ready(rect)
    }

    private func adoptDownFrame(_ rect: CGRect) {
        let old = current.rect
        if rect != old {
            current = Target(id: current.id, name: current.name, rect: rect, app: current.app)
            if abs(rect.width - old.width) >= 2 || abs(rect.height - old.height) >= 2 { frameChangeUnpublished = true }
        }
    }

    /// Checks whether a pen-down at normalized `(x, y)` can click now, needs the target window raised first, or must be dropped.
    /// Makes no Accessibility calls when the target is a screen or already uncovered at the click point.
    func prepareForDown(x: Double, y: Double, ignoring: Set<CGWindowID>) -> DownPreparation {
        guard current.id == "window" else { return .ready }
        guard let followed else {
            followWindow(force: true)
            return .unavailable
        }
        switch Self.inspectWindow(followed.windowID, ownerPID: followed.pid, atX: x, y: y, ignoring: ignoring) {
        case .ready(let rect):
            adoptDownFrame(rect)
            return .ready
        case .covered:
            return .covered
        case .unavailable:
            followWindow(force: true)
            return .unavailable
        }
    }

    /// Raises the target window and activates its app off the main thread, then polls until it is uncovered at normalized
    /// `(x, y)` on its fresh frame. Adopts the refreshed frame before reporting `.ready`. `within` is what is left of the
    /// tap's budget, counted from when the down arrived, so the polling stops with it; the caller's own timer drops the tap
    /// even if this job is still waiting behind other Accessibility work.
    func bringForwardForDown(
        x: Double,
        y: Double,
        ignoring: Set<CGWindowID>,
        asker: ChoiceAsker,
        within: TimeInterval,
        _ done: @escaping @MainActor (DownRaiseOutcome) -> Void
    ) {
        guard current.id == "window", let followed else {
            done(.failed)
            return
        }
        let mine = downRaises.next(), raises = downRaises
        let gen = generation, serial = windowSerial
        let box = AXBox(element: followed.element), pid = followed.pid, winID = followed.windowID
        let live: @Sendable () -> Bool = { raises.isCurrent(mine) && !asker.hasLeft }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(within, 0) * 1e9)
        let activated = NSRunningApplication(processIdentifier: pid)?.activate() ?? false
        AXWindows.queue.async { [weak self] in
            guard live() else {
                DispatchQueue.main.async { MainActor.assumeIsolated { done(.cancelled) } }
                return
            }
            guard DispatchTime.now().uptimeNanoseconds < deadline else {  // the tap's time ran out while this waited its turn
                DispatchQueue.main.async { MainActor.assumeIsolated { done(.failed) } }
                return
            }
            let codes = AXWindows.raiseForDown(element: box.element, pid: pid, isCurrent: live)
            guard live() else {
                DispatchQueue.main.async { MainActor.assumeIsolated { done(.cancelled) } }
                return
            }
            var state = Self.inspectWindow(winID, ownerPID: pid, atX: x, y: y, ignoring: ignoring)
            while live() {
                if case .ready = state { break }
                if case .unavailable = state, !Self.windowExists(winID, ownerPID: pid) { break }
                if DispatchTime.now().uptimeNanoseconds >= deadline { break }
                Thread.sleep(forTimeInterval: 0.015)
                state = Self.inspectWindow(winID, ownerPID: pid, atX: x, y: y, ignoring: ignoring)
            }
            let finalState = state
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, live(), self.generation == gen, self.windowSerial == serial,
                          self.current.id == "window", self.windowID == winID else {
                        done(.cancelled)
                        return
                    }
                    if case .ready = finalState {
                        switch Self.inspectWindow(winID, ownerPID: pid, atX: x, y: y, ignoring: ignoring) {
                        case .ready(let freshRect):
                            self.adoptDownFrame(freshRect)
                            done(.ready)
                            return
                        case .unavailable:
                            self.followWindow(force: true)
                            log.notice("down raise: target window \(self.current.name, privacy: .public) became unreadable right after raise")
                            done(.failed)
                            return
                        case .covered:
                            log.notice("down raise: target window \(self.current.name, privacy: .public) was covered again before click")
                            done(.failed)
                            return
                        }
                    }
                    if case .unavailable = finalState { self.followWindow(force: true) }
                    let ax = codes.map { "frontmost \($0.frontmost.rawValue) raise \($0.raised.rawValue) main \($0.main.rawValue)" } ?? "cancelled"
                    log.notice("down raise failed for \(self.current.name, privacy: .public): \(ax, privacy: .public) activate \(activated)")
                    done(.failed)
                }
            }
        }
    }

    private func applyFollow(_ rect: CGRect?, _ error: AXError, appRunning: Bool, serial: Int) {
        followInFlight = false
        // Another window by now, or a button is held: this answer is dropped and the next read will do.
        guard serial == windowSerial, current.id == "window", !strokeFrameLocked else { return }
        if let rect, rect.width >= 1, rect.height >= 1 {
            guard rect != current.rect else { return }
            let resized = rect.size != current.rect.size
            current = Target(id: current.id, name: current.name, rect: rect, app: current.app)
            if resized { onFollowChange?() }
            return
        }
        guard error == .invalidUIElement || !appRunning else {
            retryAfter = ProcessInfo.processInfo.systemUptime + 1
            log.error("target window: no answer for \(self.current.name, privacy: .public) (AXError \(error.rawValue)); keeping its last frame")
            return
        }
        guard let main = screens.first(where: \.main) ?? screens.first else { return }
        log.notice("target: window \(self.current.name, privacy: .public) is gone; back to \(main.name, privacy: .public)")
        current = Target(id: main.id, name: main.name, rect: main.bounds)  // didSet releases a held button and drops the window
        choose()
        onFollowChange?()
    }
}

/// The window-server number of an Accessibility window (not in the public headers; the same call window managers use).
/// Looked up by name. A system without it can still launch and target screens.
private let axWindowNumber: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }  // RTLD_DEFAULT
    return unsafeBitCast(symbol, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
}()

/// All the Accessibility reads and actions on other apps' windows. Nothing here touches the Targets' state, so it all
/// runs on `queue`, one call after another; the 0.5 s messaging timeout bounds what a stuck app can cost.
private enum AXWindows {
    static let queue = DispatchQueue(label: "pencilpad.ax", qos: .userInitiated)

    struct App: Sendable {
        let pid: pid_t
        let name: String
    }

    /// The window list, front to back, or nil if `isCurrent` says a newer request has overtaken this one. Minimized and
    /// tiny (under 80 x 80 points) windows are left out, and an app that stops answering is skipped after its first timeout.
    static func list(apps: [App], frontPID: pid_t?, isCurrent: () -> Bool) -> [WindowInfo]? {
        // On-screen windows, front to back. Owner pid and bounds need no Screen Recording permission; names would.
        let stack: [(pid: pid_t, rect: CGRect)] =
            (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { entry in
                guard (entry[kCGWindowLayer as String] as? Int) == 0,
                      let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
                else { return nil }
                return (pid, rect)
            }
        var taken = Set<Int>()
        var found: [(info: WindowInfo, place: Int)] = []
        for app in apps {
            if !isCurrent() { return nil }
            let axApp = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.5)  // one stuck app costs at most half a second
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement]
            else { continue }
            var focusedRef: CFTypeRef?
            if app.pid == frontPID { _ = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) }
            for window in windows {
                AXUIElementSetMessagingTimeout(window, 0.5)
                let role = attribute(window, kAXRoleAttribute), minimized = attribute(window, kAXMinimizedAttribute)
                let frame = frame(of: window)
                // An app that stopped answering would cost half a second per read: leave the rest of its windows.
                if [role.error, minimized.error, frame.error].contains(.cannotComplete) {
                    log.error("window list: \(app.name, privacy: .public) stopped answering; skipping its other windows")
                    break
                }
                // Finder's desktop is listed among its windows but is a scroll area, not a window.
                guard (role.value as? String) == kAXWindowRole, (minimized.value as? Bool) != true,
                      let rect = frame.rect, rect.width >= 80, rect.height >= 80 else { continue }
                // The first unclaimed on-screen window of this app with the same bounds is this one's place in the stack.
                let place = stack.indices.first { i in
                    !taken.contains(i) && stack[i].pid == app.pid
                        && abs(stack[i].rect.minX - rect.minX) < 2 && abs(stack[i].rect.minY - rect.minY) < 2
                        && abs(stack[i].rect.width - rect.width) < 2 && abs(stack[i].rect.height - rect.height) < 2
                }
                if let place { taken.insert(place) }
                found.append((WindowInfo(pid: app.pid, app: app.name, title: windowTitle(window), rect: rect, element: window,
                                         front: focusedRef.map { CFEqual($0, window) } ?? false),
                              place ?? Int.max))  // not on this Space or hidden: after the ones on screen
            }
        }
        let order = found.indices.sorted { a, b in
            let (x, y) = (found[a], found[b])
            if x.info.front != y.info.front { return x.info.front }
            return x.place != y.place ? x.place < y.place : a < b
        }
        return order.map { found[$0].info }
    }

    /// The window the app is focused on.
    static func focusedWindow(pid: pid_t, name: String) -> AXBox? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef)
        guard err == .success, let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            log.error("target window: cannot read focused window of \(name, privacy: .public) (AXError \(err.rawValue), trusted \(AXIsProcessTrusted())); keeping previous target")
            return nil
        }
        return AXBox(element: windowRef as! AXUIElement)
    }

    /// A window as a target: named "<App>: <title>" (the title cut to 40 characters), frame read now.
    static func windowTarget(_ window: AXUIElement, app: String) -> Target? {
        AXUIElementSetMessagingTimeout(window, 0.5)
        guard let rect = frame(of: window).rect, rect.width >= 1, rect.height >= 1 else {
            log.error("target window: cannot read position/size of \(app, privacy: .public) window; keeping previous target")
            return nil
        }
        let title = String(windowTitle(window).prefix(40)).trimmingCharacters(in: .whitespaces)
        return Target(id: "window", name: title.isEmpty ? app : "\(app): \(title)", rect: rect, app: app)
    }

    /// Restores the window if minimized, then makes its app frontmost, raises it and makes it the app's main window.
    /// `isCurrent` is asked between the steps; once it says no (a newer choice came in) the rest are skipped.
    static func raise(_ info: WindowInfo, isCurrent: () -> Bool) -> (frontmost: AXError, raised: AXError, main: AXError) {
        let skipped = AXError.cannotComplete
        guard isCurrent() else { return (skipped, skipped, skipped) }
        if isMinimized(info.element), isCurrent() {  // the read can take a while: the asker may have gone meanwhile
            AXUIElementSetAttributeValue(info.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        let axApp = AXUIElementCreateApplication(info.pid)
        AXUIElementSetMessagingTimeout(axApp, 0.5)
        guard isCurrent() else { return (skipped, skipped, skipped) }
        // The app's own Frontmost attribute is what a background (accessory) app can rely on to activate another app.
        let frontmost = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard isCurrent() else { return (frontmost, skipped, skipped) }
        let raised = AXUIElementPerformAction(info.element, kAXRaiseAction as CFString)
        guard isCurrent() else { return (frontmost, raised, skipped) }
        let main = AXUIElementSetAttributeValue(info.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        return (frontmost, raised, main)
    }

    /// Raises an already on-screen window for a pen-down using short Accessibility timeouts so a slow app cannot stall input.
    static func raiseForDown(
        element: AXUIElement,
        pid: pid_t,
        isCurrent: () -> Bool
    ) -> (frontmost: AXError, raised: AXError, main: AXError)? {
        guard isCurrent() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.15)
        AXUIElementSetMessagingTimeout(element, 0.15)
        defer { AXUIElementSetMessagingTimeout(element, 0.5) }
        let frontmost = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if frontmost == .cannotComplete || frontmost == .invalidUIElement {
            return (frontmost, .cannotComplete, .cannotComplete)
        }
        guard isCurrent() else { return nil }
        let raised = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        if raised == .cannotComplete || raised == .invalidUIElement {
            return (frontmost, raised, .cannotComplete)
        }
        guard isCurrent() else { return nil }
        let main = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        return (frontmost, raised, main)
    }

    /// The window server's number for an Accessibility window, or nil when the system will not say.
    static func windowID(_ window: AXUIElement) -> CGWindowID? {
        var id = CGWindowID(0)
        guard let call = axWindowNumber else { return nil }
        return call(window, &id) == .success && id != 0 ? id : nil
    }

    /// The window's frame, or the AX error that stopped the read.
    static func frame(of window: AXUIElement) -> (rect: CGRect?, error: AXError) {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef)
        if err == .success { err = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) }
        var origin = CGPoint.zero, size = CGSize.zero
        guard err == .success, let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID(),
              AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        else { return (nil, err == .success ? .failure : err) }
        return (CGRect(origin: origin, size: size), .success)
    }

    /// One attribute: its value, or the AX error that stopped the read (`.cannotComplete` is an app that stopped answering).
    static func attribute(_ element: AXUIElement, _ name: String) -> (value: CFTypeRef?, error: AXError) {
        var ref: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &ref)
        return (error == .success ? ref : nil, error)
    }

    /// The one place a window title is cleaned (em dashes out, ends trimmed), so the list and the target name agree.
    static func windowTitle(_ window: AXUIElement) -> String {
        guard let title = attribute(window, kAXTitleAttribute).value as? String else { return "" }
        return title.replacingOccurrences(of: "\u{2014}", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isMinimized(_ window: AXUIElement) -> Bool {
        (attribute(window, kAXMinimizedAttribute).value as? Bool) == true
    }
}
