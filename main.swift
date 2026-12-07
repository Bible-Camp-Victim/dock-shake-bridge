//
//  dock-shake-bridge
//
//  Lets Droppy's shake-to-open file tray work for files and folders dragged
//  out of a Dock stack (the Downloads fan, grid or list).
//
//  Why: Droppy notices a file drag when the system drag pasteboard changes
//  while the mouse button is down, and only then watches for a shake. Drags
//  that start in a Dock stack use the Dock's own private pasteboard, so that
//  pasteboard never changes and the shake is ignored (Droppy only reacts
//  later, when the pointer reaches the notch).
//
//  What it does: when a press that started on a Dock stack turns into a drag
//  and the drag pasteboard has not changed, it writes the dragged item's file
//  URL to the drag pasteboard once. Droppy then sees a file drag and the shake
//  opens the tray. The drop itself still carries the Dock's real data.
//
//  It needs no permissions. With Accessibility it names the exact item; without
//  it, it writes the stack's folder, which only Droppy's drag detection reads.
//

import AppKit
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

let verbose = CommandLine.arguments.contains("--verbose")
func log(_ text: @autoclosure () -> String) {
    guard verbose else { return }
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print(f.string(from: Date()), text())
}

let dragPasteboard = NSPasteboard(name: .drag)

/// The Dock's process id, refreshed when the Dock restarts.
func dockPID() -> pid_t? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
}

/// Whether a Dock stack (fan, grid or list) is open on the screen under a
/// point (top-left coordinates). An open stack is drawn in a Dock window that
/// covers the whole screen and catches every click until it closes; the strip
/// of Dock icons is a window of its own, so rearranging Dock icons while no
/// stack is open is left alone. The topmost window is not used: Notification
/// Center keeps a transparent full-screen window above the Dock while a banner
/// shows.
func isStackOpen(at point: CGPoint, dock: pid_t) -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
    let height = NSScreen.screens.first?.frame.height ?? 0
    return list.contains { window in
        guard (window[kCGWindowOwnerPID as String] as? pid_t) == dock,
              let b = window[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
        let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard rect.contains(point) else { return false }
        return NSScreen.screens.contains { screen in
            // Screen frames are in Cocoa coordinates; compare sizes and the
            // flipped origin.
            let flipped = CGRect(x: screen.frame.minX, y: height - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
            return rect.width >= flipped.width * 0.9 && rect.height >= flipped.height * 0.9 && flipped.intersects(rect)
        }
    }
}

/// The file URL of the Dock item under a point, if Accessibility is allowed.
func dockItemURL(at point: CGPoint) -> URL? {
    guard AXIsProcessTrusted(), !CommandLine.arguments.contains("--no-ax") else { return nil }
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success,
          let element else { return nil }
    var value: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success {
        if let url = value as? URL { return url }
        if let string = value as? String { return URL(string: string) }
    }
    return nil
}

/// Stand-in when the exact item is unknown: the folder of the Downloads stack.
let fallbackURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    ?? URL(fileURLWithPath: NSHomeDirectory())

// MARK: The watch

struct Press {
    let start: NSPoint          // Cocoa coordinates
    let startTopLeft: CGPoint   // CoreGraphics coordinates
    let changeCount: Int
    let itemURL: URL?
    var movedAt: Date?
    var nudged = false
    /// When the drag pasteboard was last written, and the count it left.
    var lastNudge: Date?
    var ownCount: Int?
    var renewed = false
    let pressedAt = Date()
    /// Shake tracking: horizontal direction, distance since it last flipped,
    /// and when it last flipped.
    var lastX: CGFloat = 0
    var direction: CGFloat = 0
    var travel: CGFloat = 0
    var lastReversal: Date?
}

/// Droppy sometimes clears its drag state once, about two seconds after the
/// press ("stuck drag" reset), which also forgets the nudge. One renewal after
/// that keeps the shake working for slow drags. Measured limits on the
/// renewal: Droppy needs a moment after a pasteboard change before it counts a
/// shake, a change mid-shake makes it start counting again, and a change after
/// the tray has opened leaves Droppy refusing the tray on later drags. So it
/// happens at most once, only while the pointer is not shaking, and never once
/// the tray has been seen.
let renewAfter: TimeInterval = CommandLine.arguments.firstIndex(of: "--renew-after").flatMap { i in i + 1 < CommandLine.arguments.count ? TimeInterval(CommandLine.arguments[i + 1]) : nil } ?? 2.4

/// Whether Droppy's file tray is on screen: a Droppy window above the notch
/// shelf's level (the shelf itself sits at level 100).
func trayIsOpen() -> Bool {
    guard let droppy = NSRunningApplication.runningApplications(withBundleIdentifier: "iordv.Droppy").first?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
    return list.contains { window in
        (window[kCGWindowOwnerPID as String] as? pid_t) == droppy
            && ((window[kCGWindowLayer as String] as? Int) ?? 0) > 100
            && ((window[kCGWindowAlpha as String] as? CGFloat) ?? 0) > 0.05
    }
}

var press: Press?
var wasDown = false

func topLeft(_ p: NSPoint) -> CGPoint {
    let height = NSScreen.screens.first?.frame.height ?? 0
    return CGPoint(x: p.x, y: height - p.y)
}

func tick() {
    let down = NSEvent.pressedMouseButtons & 1 == 1
    let location = NSEvent.mouseLocation
    defer { wasDown = down }

    if down && !wasDown {
        press = nil
        let point = topLeft(location)
        guard let dock = dockPID(), isStackOpen(at: point, dock: dock) else { return }
        press = Press(start: location, startTopLeft: point, changeCount: dragPasteboard.changeCount, itemURL: dockItemURL(at: point), lastX: location.x)
        log("press on Dock stack at \(Int(point.x)),\(Int(point.y)) item=\(press?.itemURL?.path ?? "unknown")")
        return
    }
    if !down {
        if press != nil { log("released") }
        press = nil
        return
    }
    guard var current = press else { return }
    // Follow the shake: a change of horizontal direction after 15 points.
    let dx = location.x - current.lastX
    current.lastX = location.x
    if abs(dx) > 0.5 {
        let sign: CGFloat = dx > 0 ? 1 : -1
        if sign == current.direction { current.travel += abs(dx) }
        else {
            if current.travel >= 15 { current.lastReversal = Date() }
            current.direction = sign
            current.travel = abs(dx)
        }
    }
    press = current
    if current.nudged {
        guard !current.renewed else { return }
        // Once the tray is open the nudge has done its job.
        if trayIsOpen() {
            current.renewed = true
            press = current
            log("tray open, no renewal")
            return
        }
        guard Date().timeIntervalSince(current.pressedAt) >= renewAfter else { return }
        // A new pasteboard change mid-shake makes Droppy start counting the
        // shake again, so renew only once the pointer is not shaking.
        if let reversal = current.lastReversal, Date().timeIntervalSince(reversal) < 0.4 { return }
        // Renew only while the pasteboard still holds what this tool wrote.
        guard let own = current.ownCount, dragPasteboard.changeCount == own else { return }
        current.renewed = true
        write(current.itemURL ?? fallbackURL, into: &current, renewal: true)
        press = current
        return
    }
    let distance = hypot(location.x - current.start.x, location.y - current.start.y)
    if current.movedAt == nil {
        if distance > 10 { current.movedAt = Date(); press = current }
        return
    }
    // Give the Dock a moment: if it filled the public drag pasteboard itself,
    // Droppy already sees the drag and nothing needs doing.
    guard Date().timeIntervalSince(current.movedAt!) > 0.12 else { return }
    current.nudged = true
    press = current
    if dragPasteboard.changeCount != current.changeCount {
        log("Dock wrote the drag pasteboard itself, nothing to do")
        return
    }
    write(current.itemURL ?? fallbackURL, into: &current, renewal: false)
    press = current
}

/// Each write is made by a short-lived copy of this program. Measured on
/// 2026-12-06 with the helper running as a LaunchAgent: repeated writes from
/// the one long-running process opened Droppy's tray only on the first drag,
/// the same writes from a new process opened it every time.
func write(_ url: URL, into current: inout Press, renewal: Bool) {
    let writer = Process()
    writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    writer.arguments = ["--write", url.path]
    var ok = false
    do {
        try writer.run()
        writer.waitUntilExit()
        ok = writer.terminationStatus == 0
    } catch {
        log("writer failed to start: \(error)")
    }
    current.lastNudge = Date()
    current.ownCount = dragPasteboard.changeCount
    log("\(renewal ? "renewed" : "nudged") drag pasteboard with \(url.path) ok=\(ok) changeCount=\(dragPasteboard.changeCount)")
}

// Sleep until the left button goes down anywhere (a global monitor needs no
// permission for mouse events), then follow the press at 60 Hz until release.
// Idle cost is zero wakeups. `--poll` keeps the old 20 Hz polling instead.
var pressTimer: Timer?
func followPress() {
    guard pressTimer == nil else { return }
    tick()
    pressTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { timer in
        tick()
        if NSEvent.pressedMouseButtons & 1 == 0 {
            timer.invalidate()
            pressTimer = nil
        }
    }
    RunLoop.main.add(pressTimer!, forMode: .common)
}

var idleTimer: Timer?
func schedule() {
    idleTimer?.invalidate()
    let interval = NSEvent.pressedMouseButtons & 1 == 1 ? 1.0 / 60 : 1.0 / 20
    idleTimer = Timer(timeInterval: interval, repeats: false) { _ in tick(); schedule() }
    RunLoop.main.add(idleTimer!, forMode: .common)
}

// `--write PATH`: put PATH on the drag pasteboard and exit. NSURL also writes
// the older file types Droppy looks for.
if let index = CommandLine.arguments.firstIndex(of: "--write"), index + 1 < CommandLine.arguments.count {
    let pasteboard = NSPasteboard(name: .drag)
    let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    // Hand every type over now rather than on request: this process exits.
    let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    pasteboard.declareTypes([.fileURL, filenames, .URL], owner: nil)
    var written = pasteboard.setString(url.absoluteString, forType: .fileURL)
    written = pasteboard.setPropertyList([url.path], forType: filenames) && written
    written = pasteboard.setString(url.absoluteString, forType: .URL) && written
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    exit(written ? 0 : 1)
}

log("dock-shake-bridge started, accessibility=\(AXIsProcessTrusted())")
var monitor: Any?
if !CommandLine.arguments.contains("--poll") {
    monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { _ in followPress() }
}
if monitor == nil { schedule() }
log("mode: \(monitor == nil ? "polling" : "event-driven")")
// Run as an app with no Dock icon or menu bar: Droppy ignored drag
// pasteboard changes made by a bare background process started by launchd.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.run()
