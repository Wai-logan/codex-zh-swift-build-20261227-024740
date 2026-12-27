import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    // NSWindow does not retain its NSWindowController. Keep the controller alive for the
    // lifetime of the application, otherwise every target/action and the polling timer
    // silently disappear while the window remains visible but completely unresponsive.
    private var controller: MainWindowController?
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = MainWindowController()
        self.controller = controller
        window = controller.window
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
