import AppKit
import Foundation

if CommandLine.arguments.contains("--worker") {
    runBridgeWorker()
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
