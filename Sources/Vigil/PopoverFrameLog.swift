import AppKit

/// Diagnostic for occasional panel/popup jumps: logs each popover window frame change at info, so
/// `log show --last 30m --info --predicate 'subsystem == "com.leon.vigil"'` keeps it. Events only.
@MainActor
enum PopoverFrameLog {
    private static var frames: [ObjectIdentifier: NSRect] = [:]

    static func install(panel: @escaping @MainActor () -> NSWindow?) {
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                nonisolated(unsafe) let window = note.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let window, String(describing: type(of: window)).contains("Popover") else { return }
                    let id = ObjectIdentifier(window), old = frames[id], new = window.frame
                    guard old != new else { return }
                    frames[id] = new
                    let role = window === panel() ? "panel" : "popup"
                    let reason = old.map { "top \(new.maxY - $0.maxY) height \(new.height - $0.height)" } ?? "first"
                    popoverLog.info("frame \(role, privacy: .public) \(name == NSWindow.didMoveNotification ? "move" : "resize", privacy: .public) \(NSStringFromRect(new), privacy: .public) \(reason, privacy: .public)")
                }
            }
        }
    }
}
