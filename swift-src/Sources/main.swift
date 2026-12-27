import AppKit
import Foundation

if CommandLine.arguments.contains("--worker") {
    runBridgeWorker()
    exit(0)
}

if let diagnoseIndex = CommandLine.arguments.firstIndex(of: "--diagnose") {
    let report = CodexDiagnostics.build()
    let next = diagnoseIndex + 1
    if next < CommandLine.arguments.count && !CommandLine.arguments[next].hasPrefix("--") {
        let url = URL(fileURLWithPath: CommandLine.arguments[next])
        try? report.write(to: url, atomically: true, encoding: .utf8)
    } else {
        print(report, terminator: "")
    }
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
