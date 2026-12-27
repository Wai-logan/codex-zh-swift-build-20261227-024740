import Foundation

enum CodexDiagnostics {
    static func build() -> String {
        var lines: [String] = []
        lines.append("Codex-ZH / Codex 汉化助手 macOS 诊断报告")
        lines.append("时间(UTC): \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("应用版本: \(appVersion())")
        lines.append("")

        let info = MacDetector.detect()
        lines.append("[Codex]")
        lines.append("installed=\(info.installed) version=\(info.version) running=\(info.runningCount) zhPack=\(info.hasChinesePack)")
        lines.append("appPath=\(info.appPath)")
        lines.append("executable=\(info.executablePath)")
        lines.append("codexHome=\(MacPaths.codexHome.path)")
        lines.append("locale=\(CodexConfig.readLocale() ?? "(none)")")
        lines.append("")

        let bridge = BridgeManager.status()
        lines.append("[Bridge status]")
        lines.append("configured=\(bridge.configured) running=\(bridge.running) certificateTrusted=\(bridge.certificateTrusted) proxyApplied=\(bridge.proxyApplied)")
        lines.append("port=\(bridge.port) rewrites=\(bridge.rewrites) initializeRequests=\(bridge.initializeRequests)")
        lines.append("startedAt=\(bridge.startedAt)")
        lines.append("problem=\(bridge.problem)")
        lines.append("lastError=\(bridge.lastError)")
        if let state = BridgeStore.readState() {
            lines.append("upstreamHost=\(state.upstreamHost) upstreamPort=\(state.upstreamPort)")
            lines.append("upstreamAddresses=\((state.upstreamAddresses ?? []).joined(separator: ","))")
            for service in state.services {
                lines.append("service=\(service.service) savedWeb=\(service.webEnabled ? "on" : "off") savedSecure=\(service.secureEnabled ? "on" : "off") savedAuto=\(service.autoEnabled ? "on" : "off")")
            }
        }
        lines.append("")

        lines.append("[Runtime stats]")
        if let stats = BridgeRuntimeStore.read(),
           let data = try? JSONEncoder().encode(stats),
           let text = String(data: data, encoding: .utf8) {
            lines.append(text)
        } else {
            lines.append("(none)")
        }
        lines.append("")

        lines.append("[Recent bridge events]")
        let logURL = MacPaths.supportDirectory.appendingPathComponent("bridge-events.log")
        if let text = try? String(contentsOf: logURL, encoding: .utf8) {
            let recent = text.components(separatedBy: .newlines).suffix(80)
            lines.append(contentsOf: recent)
        } else {
            lines.append("(none)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appVersion() -> String {
        let bundle = Bundle.main
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }
}
