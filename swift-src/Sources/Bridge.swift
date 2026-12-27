import Foundation
import Darwin

struct ProxyServiceState: Codable {
    var service: String
    var webEnabled: Bool
    var webServer: String
    var webPort: Int
    var secureEnabled: Bool
    var secureServer: String
    var securePort: Int
    var autoEnabled: Bool
    var autoURL: String
    var socksEnabled: Bool
}

struct BridgeState: Codable {
    var active: Bool
    var port: Int
    var upstreamHost: String
    var upstreamPort: Int
    var upstreamAddresses: [String]?
    var services: [ProxyServiceState]
    var workerExecutable: String
}

struct BridgeStatus {
    var configured = false
    var running = false
    var certificateTrusted = false
    var proxyApplied = false
    var port = 0
    var problem = ""
    var rewrites = 0
    var initializeRequests = 0
    var lastError = ""
    var startedAt = ""
    var healthy: Bool { configured && running && certificateTrusted && proxyApplied && lastError.isEmpty }
}

struct BridgeRuntimeStats: Codable {
    var startedAt = ""
    var port = 0
    var initializeRequests = 0
    var rewrites = 0
    var rewriteFailures = 0
    var lastPath = ""
    var lastError = ""
}

enum BridgeStore {
    static func readState() -> BridgeState? {
        guard let data = try? Data(contentsOf: MacPaths.stateURL),
              let state = try? JSONDecoder().decode(BridgeState.self, from: data),
              state.active else { return nil }
        return state
    }

    static func writeState(_ state: BridgeState) throws {
        try FileManager.default.createDirectory(at: MacPaths.supportDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: MacPaths.stateURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: MacPaths.stateURL.path)
    }
}

enum BridgeRuntimeStore {
    static func read() -> BridgeRuntimeStats? {
        guard let data = try? Data(contentsOf: MacPaths.runtimeStatsURL) else { return nil }
        return try? JSONDecoder().decode(BridgeRuntimeStats.self, from: data)
    }

    static func write(_ stats: BridgeRuntimeStats) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(stats) else { return }
        try? FileManager.default.createDirectory(at: MacPaths.supportDirectory, withIntermediateDirectories: true)
        try? data.write(to: MacPaths.runtimeStatsURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: MacPaths.runtimeStatsURL.path)
    }
}

// The macOS worker normally uses the user's existing HTTP proxy. When there is no proxy,
// it must leave the system untouched and connect directly to ab.chatgpt.com. Resolve both
// the system resolver and DNS-over-HTTPS so a stale/poisoned local DNS answer cannot strand
// the no-proxy path.
enum MacUpstreamResolver {
    // Stable Cloudflare anycast addresses for ab.chatgpt.com. These are preferred when the
    // local resolver is stale or hijacked on a Mac with no configured proxy.
    private static let knownAddresses = ["104.18.32.47", "172.64.155.209"]

    static func resolve(_ host: String) -> [String] {
        var known: [String] = []
        var system: [String] = []
        var doh: [String] = []
        for address in knownAddresses { appendUsable(address, to: &known) }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var answer: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo(host, "443", &hints, &answer) == 0, let first = answer {
            defer { freeaddrinfo(first) }
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let info = cursor {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen,
                               &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let address = buffer.withUnsafeBufferPointer { pointer in
                        String(cString: pointer.baseAddress!)
                    }
                    appendUsable(address, to: &system)
                }
                cursor = info.pointee.ai_next
            }
        }
        for endpoint in [
            "https://8.8.8.8/resolve?name=\(host)&type=A",
            "https://1.1.1.1/dns-query?name=\(host)&type=A"
        ] {
            let result = SystemTool.run("/usr/bin/curl", [
                "-fsSL", "--max-time", "4", "-H", "accept: application/dns-json", endpoint
            ], timeout: 7)
            guard result.success, let data = result.stdout.data(using: .utf8) else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let root = object as? [String: Any],
                  let answers = root["Answer"] as? [[String: Any]] else { continue }
            for item in answers {
                if let address = item["data"] as? String { appendUsable(address, to: &doh) }
            }
        }
        // Prefer known/queried public answers; append system DNS only as a last resort.
        var merged: [String] = []
        for address in known + doh + system where !merged.contains(address) { merged.append(address) }
        return merged
    }

    static func isUsableIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        if parts[0] == 0 || parts[0] == 10 || parts[0] == 127 || parts[0] >= 224 { return false }
        if parts[0] == 169 && parts[1] == 254 { return false }
        if parts[0] == 172 && parts[1] >= 16 && parts[1] <= 31 { return false }
        if parts[0] == 192 && parts[1] == 168 { return false }
        return true
    }

    private static func appendUsable(_ address: String, to list: inout [String]) {
        guard isUsableIPv4(address), !list.contains(address) else { return }
        list.append(address)
    }
}

enum MacCertificate {
    static func ensure() throws {
        if FileManager.default.fileExists(atPath: MacPaths.leafCertificateURL.path),
           FileManager.default.fileExists(atPath: MacPaths.leafKeyURL.path),
           isTrusted(),
           isLeafCertificateValid() { return }
        remove()
        try FileManager.default.createDirectory(at: MacPaths.supportDirectory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: MacPaths.supportDirectory.path)

        let rootConfig = MacPaths.supportDirectory.appendingPathComponent("root.cnf")
        let leafConfig = MacPaths.supportDirectory.appendingPathComponent("leaf.cnf")
        let rootKey = MacPaths.supportDirectory.appendingPathComponent("root.key")
        let leafCSR = MacPaths.supportDirectory.appendingPathComponent("leaf.csr")
        try """
        [req]
        distinguished_name=dn
        x509_extensions=v3_ca
        prompt=no
        [dn]
        CN=Codex-ZH Local Root
        [v3_ca]
        basicConstraints=critical,CA:TRUE
        keyUsage=critical,keyCertSign,cRLSign
        subjectKeyIdentifier=hash

        """.write(to: rootConfig, atomically: true, encoding: .utf8)
        let root = SystemTool.run("/usr/bin/openssl", [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "3650",
            "-keyout", rootKey.path, "-out", MacPaths.rootCertificateURL.path, "-config", rootConfig.path
        ])
        guard root.success else { throw AppError.message("生成根证书失败：\(root.stderr)") }

        try """
        [req]
        distinguished_name=dn
        prompt=no
        [dn]
        CN=ab.chatgpt.com
        [v3_leaf]
        basicConstraints=CA:FALSE
        keyUsage=digitalSignature,keyEncipherment
        extendedKeyUsage=serverAuth
        subjectAltName=DNS:ab.chatgpt.com

        """.write(to: leafConfig, atomically: true, encoding: .utf8)
        let csr = SystemTool.run("/usr/bin/openssl", [
            "req", "-newkey", "rsa:2048", "-nodes", "-sha256", "-keyout", MacPaths.leafKeyURL.path,
            "-out", leafCSR.path, "-config", leafConfig.path
        ])
        guard csr.success else { throw AppError.message("生成站点证书请求失败：\(csr.stderr)") }
        // macOS 10.15+ (Apple HT210176) rejects TLS leaf certificates whose validity exceeds
        // 825 days even when signed by a user-trusted local root CA.
        let leaf = SystemTool.run("/usr/bin/openssl", [
            "x509", "-req", "-in", leafCSR.path, "-CA", MacPaths.rootCertificateURL.path,
            "-CAkey", rootKey.path, "-CAcreateserial", "-out", MacPaths.leafCertificateURL.path,
            "-days", "800", "-sha256", "-extfile", leafConfig.path, "-extensions", "v3_leaf"
        ])
        guard leaf.success else { throw AppError.message("签发站点证书失败：\(leaf.stderr)") }
        try? FileManager.default.removeItem(at: rootKey)
        try? FileManager.default.removeItem(at: leafCSR)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: MacPaths.leafKeyURL.path)

        let keychain = MacPaths.home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        let trusted = SystemTool.run("/usr/bin/security", [
            "add-trusted-cert", "-r", "trustRoot", "-k", keychain, MacPaths.rootCertificateURL.path
        ], timeout: 60)
        guard trusted.success else { throw AppError.message("无法信任本地根证书：\(trusted.stderr)") }
    }

    static func isTrusted() -> Bool {
        guard FileManager.default.fileExists(atPath: MacPaths.rootCertificateURL.path) else { return false }
        let keychain = MacPaths.home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        let result = SystemTool.run("/usr/bin/security", [
            "find-certificate", "-c", "Codex-ZH Local Root", keychain
        ])
        return result.success && result.stdout.contains("Codex-ZH Local Root")
    }

    static func isLeafCertificateValid() -> Bool {
        guard FileManager.default.fileExists(atPath: MacPaths.leafCertificateURL.path) else { return false }
        let result = SystemTool.run("/usr/bin/openssl", [
            "x509", "-in", MacPaths.leafCertificateURL.path, "-noout", "-startdate", "-enddate"
        ])
        guard result.success else { return false }
        var notBefore: Date?
        var notAfter: Date?
        for line in result.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("notBefore=") {
                notBefore = parseOpenSSLDate(String(trimmed.dropFirst("notBefore=".count)))
            } else if trimmed.hasPrefix("notAfter=") {
                notAfter = parseOpenSSLDate(String(trimmed.dropFirst("notAfter=".count)))
            }
        }
        guard let start = notBefore, let end = notAfter else { return false }
        let now = Date()
        let validitySeconds = end.timeIntervalSince(start)
        let maxAppleValidity: TimeInterval = 825 * 24 * 60 * 60
        let renewThreshold: TimeInterval = 30 * 24 * 60 * 60
        return start <= now.addingTimeInterval(300) &&
            end.timeIntervalSince(now) > renewThreshold &&
            validitySeconds > 0 &&
            validitySeconds <= maxAppleValidity
    }

    private static func parseOpenSSLDate(_ raw: String) -> Date? {
        let normalized = raw
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .joined(separator: " ")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["MMM d HH:mm:ss yyyy zzz", "MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: normalized) { return date }
        }
        return nil
    }

    static func remove() {
        if FileManager.default.fileExists(atPath: MacPaths.rootCertificateURL.path) {
            _ = SystemTool.run("/usr/bin/security", ["remove-trusted-cert", MacPaths.rootCertificateURL.path])
        }
        let keychain = MacPaths.home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        _ = SystemTool.run("/usr/bin/security", ["delete-certificate", "-c", "Codex-ZH Local Root", keychain])
        for url in [MacPaths.rootCertificateURL, MacPaths.leafCertificateURL, MacPaths.leafKeyURL,
                    MacPaths.supportDirectory.appendingPathComponent("leaf.cnf"),
                    MacPaths.supportDirectory.appendingPathComponent("root.cnf"),
                    MacPaths.supportDirectory.appendingPathComponent("root.srl")] {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

enum SystemProxy {
    static func capture(replacingLocalBridge previous: BridgeState? = nil) throws
        -> (services: [ProxyServiceState], upstreamHost: String, upstreamPort: Int) {
        let listed = SystemTool.run("/usr/sbin/networksetup", ["-listallnetworkservices"])
        guard listed.success else { throw AppError.message("无法读取网络服务：\(listed.stderr)") }
        var result: [ProxyServiceState] = []
        var upstreamHost = ""
        var upstreamPort = 0
        for raw in listed.stdout.components(separatedBy: .newlines) {
            let service = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if service.isEmpty || service.hasPrefix("An asterisk") || service.hasPrefix("*") { continue }
            let web = SystemTool.run("/usr/sbin/networksetup", ["-getwebproxy", service]).stdout
            let secure = SystemTool.run("/usr/sbin/networksetup", ["-getsecurewebproxy", service]).stdout
            let auto = SystemTool.run("/usr/sbin/networksetup", ["-getautoproxyurl", service]).stdout
            let socks = SystemTool.run("/usr/sbin/networksetup", ["-getsocksfirewallproxy", service]).stdout
            let webState = parseProxy(web)
            let secureState = parseProxy(secure)
            let autoState = parseAuto(auto)
            var state = ProxyServiceState(
                service: service, webEnabled: webState.enabled, webServer: webState.server, webPort: webState.port,
                secureEnabled: secureState.enabled, secureServer: secureState.server, securePort: secureState.port,
                autoEnabled: autoState.enabled, autoURL: autoState.url,
                socksEnabled: value(in: socks, key: "Enabled").lowercased() == "yes"
            )
            if let previous = previous,
               let original = previous.services.first(where: { $0.service == service }) {
                // If this service still points at our worker, keep the pre-bridge state we
                // remembered for it instead of mistaking 127.0.0.1:<workerPort> for an
                // upstream proxy and creating a loop.
                let webStillUsesBridge =
                    webState.enabled && isLocalBridge(webState.server, webState.port, previous.port)
                let secureStillUsesBridge =
                    secureState.enabled && isLocalBridge(secureState.server, secureState.port, previous.port)
                if webStillUsesBridge {
                    state.webEnabled = original.webEnabled
                    state.webServer = original.webServer
                    state.webPort = original.webPort
                }
                if secureStillUsesBridge {
                    state.secureEnabled = original.secureEnabled
                    state.secureServer = original.secureServer
                    state.securePort = original.securePort
                }
                if webStillUsesBridge || secureStillUsesBridge {
                    state.autoEnabled = original.autoEnabled
                    state.autoURL = original.autoURL
                }
            }
            result.append(state)
            if state.webEnabled && !state.webServer.isEmpty {
                upstreamHost = state.webServer
                upstreamPort = state.webPort
            }
            if state.secureEnabled && !state.secureServer.isEmpty {
                upstreamHost = state.secureServer
                upstreamPort = state.securePort
            }
            if state.autoEnabled && !state.autoURL.isEmpty {
                throw AppError.message("检测到 PAC 自动代理。请先改用固定 HTTP/HTTPS 代理后再启用。")
            }
            if web.contains("Authenticated: Yes") || secure.contains("Authenticated: Yes") {
                throw AppError.message("暂不支持需要用户名密码的系统代理。")
            }
        }
        guard !result.isEmpty else { throw AppError.message("未找到可配置的 macOS 网络服务。") }
        if upstreamPort == 0 && result.contains(where: { $0.socksEnabled }) {
            throw AppError.message("检测到 SOCKS 代理，请改用固定 HTTP/HTTPS 代理。")
        }
        return (result, upstreamHost, upstreamPort)
    }

    private static func isLocalBridge(_ server: String, _ port: Int, _ workerPort: Int) -> Bool {
        server == "127.0.0.1" && port == workerPort
    }

    static func takeOver(_ state: BridgeState) throws {
        var script = ""
        for service in state.services {
            let s = shellQuote(service.service)
            script += "/usr/sbin/networksetup -setwebproxy \(s) 127.0.0.1 \(state.port)\n"
            script += "/usr/sbin/networksetup -setsecurewebproxy \(s) 127.0.0.1 \(state.port)\n"
            script += "/usr/sbin/networksetup -setautoproxystate \(s) off\n"
            script += "/usr/sbin/networksetup -setwebproxystate \(s) on\n"
            script += "/usr/sbin/networksetup -setsecurewebproxystate \(s) on\n"
        }
        try SystemTool.runAdmin(script: script, name: "apply-proxy.sh")
    }

    static func restore(_ state: BridgeState) throws {
        var script = ""
        for service in state.services {
            let s = shellQuote(service.service)
            if service.webEnabled {
                script += "/usr/sbin/networksetup -setwebproxy \(s) \(shellQuote(service.webServer)) \(service.webPort) || true\n"
                script += "/usr/sbin/networksetup -setwebproxystate \(s) on || true\n"
            } else {
                if !service.webServer.isEmpty {
                    script += "/usr/sbin/networksetup -setwebproxy \(s) \(shellQuote(service.webServer)) \(service.webPort) || true\n"
                }
                script += "/usr/sbin/networksetup -setwebproxystate \(s) off || true\n"
            }
            if service.secureEnabled {
                script += "/usr/sbin/networksetup -setsecurewebproxy \(s) \(shellQuote(service.secureServer)) \(service.securePort) || true\n"
                script += "/usr/sbin/networksetup -setsecurewebproxystate \(s) on || true\n"
            } else {
                if !service.secureServer.isEmpty {
                    script += "/usr/sbin/networksetup -setsecurewebproxy \(s) \(shellQuote(service.secureServer)) \(service.securePort) || true\n"
                }
                script += "/usr/sbin/networksetup -setsecurewebproxystate \(s) off || true\n"
            }
            if !service.autoURL.isEmpty {
                script += "/usr/sbin/networksetup -setautoproxyurl \(s) \(shellQuote(service.autoURL)) || true\n"
            }
            script += "/usr/sbin/networksetup -setautoproxystate \(s) \(service.autoEnabled ? "on" : "off") || true\n"
        }
        try SystemTool.runAdmin(script: script, name: "restore-proxy.sh")
    }

    static func isApplied(_ state: BridgeState) -> Bool {
        guard !state.services.isEmpty else { return false }
        let existing = currentServiceNames()
        let relevant = existing.isEmpty
            ? state.services
            : state.services.filter { existing.contains($0.service) }
        return !relevant.isEmpty && relevant.allSatisfy { serviceIsPointingToBridge($0.service, state: state) }
    }

    static func hasAnyApplied(_ state: BridgeState) -> Bool {
        let existing = currentServiceNames()
        return state.services.contains {
            (existing.isEmpty || existing.contains($0.service)) &&
                serviceIsPointingToBridge($0.service, state: state)
        }
    }

    private static func currentServiceNames() -> Set<String> {
        let listed = SystemTool.run("/usr/sbin/networksetup", ["-listallnetworkservices"]).stdout
        var result = Set<String>()
        for raw in listed.components(separatedBy: .newlines) {
            let service = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !service.isEmpty && !service.hasPrefix("An asterisk") && !service.hasPrefix("*") {
                result.insert(service)
            }
        }
        return result
    }

    private static func serviceIsPointingToBridge(_ service: String, state: BridgeState) -> Bool {
        let result = SystemTool.run("/usr/sbin/networksetup", ["-getsecurewebproxy", service]).stdout
        let proxy = parseProxy(result)
        return proxy.enabled && isLocalBridge(proxy.server, proxy.port, state.port)
    }

    private static func parseProxy(_ text: String) -> (enabled: Bool, server: String, port: Int) {
        (value(in: text, key: "Enabled").lowercased() == "yes", value(in: text, key: "Server"), Int(value(in: text, key: "Port")) ?? 0)
    }

    private static func parseAuto(_ text: String) -> (enabled: Bool, url: String) {
        (value(in: text, key: "Enabled").lowercased() == "yes", value(in: text, key: "URL"))
    }

    private static func value(in text: String, key: String) -> String {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix(key.lowercased() + ":") {
                return String(trimmed.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }
}

enum LaunchAgent {
    static func install(executable: String) throws {
        let directory = MacPaths.launchAgentURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let log = MacPaths.supportDirectory.appendingPathComponent("bridge.log").path
        let safeExecutable = BridgeManager.xmlEscape(executable)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>top.wai-sms.codex-zh.bridge</string>
        <key>ProgramArguments</key><array><string>\(safeExecutable)</string><string>--worker</string></array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        <key>StandardOutPath</key><string>\(BridgeManager.xmlEscape(log))</string>
        <key>StandardErrorPath</key><string>\(BridgeManager.xmlEscape(log))</string>
        </dict></plist>
        """
        try plist.write(to: MacPaths.launchAgentURL, atomically: true, encoding: .utf8)
        let domain = "gui/\(getuid())"
        _ = SystemTool.run("/bin/launchctl", ["bootout", domain, MacPaths.launchAgentURL.path])
        let result = SystemTool.run("/bin/launchctl", ["bootstrap", domain, MacPaths.launchAgentURL.path])
        guard result.success else { throw AppError.message("无法启动后台桥接：\(result.stderr)") }
    }

    static func remove() {
        _ = SystemTool.run("/bin/launchctl", ["bootout", "gui/\(getuid())", MacPaths.launchAgentURL.path])
        try? FileManager.default.removeItem(at: MacPaths.launchAgentURL)
    }
}

enum BridgeManager {
    static func status() -> BridgeStatus {
        var value = BridgeStatus()
        guard let state = BridgeStore.readState() else { return value }
        value.configured = true
        value.port = state.port
        let rootTrusted = MacCertificate.isTrusted()
        let leafValid = MacCertificate.isLeafCertificateValid()
        value.certificateTrusted = rootTrusted && leafValid
        value.running = probe(port: state.port)
        value.proxyApplied = SystemProxy.isApplied(state)
        if let stats = BridgeRuntimeStore.read() {
            value.rewrites = stats.rewrites
            value.initializeRequests = stats.initializeRequests
            value.lastError = stats.lastError
            value.startedAt = stats.startedAt
        }
        if !rootTrusted { value.problem = "本地根证书尚未受信任" }
        else if !leafValid { value.problem = "本地站点证书有效期超过 macOS 限制或即将过期，请重新点击“一键汉化”自动更新" }
        else if !value.running { value.problem = "后台桥接未运行，请重新点击“一键汉化”" }
        else if !value.proxyApplied { value.problem = "macOS 系统代理未指向本机桥接" }
        else if !value.lastError.isEmpty { value.problem = value.lastError }
        return value
    }

    static func enable() throws {
        var state: BridgeState
        if let existing = BridgeStore.readState() {
            let captured = try SystemProxy.capture(replacingLocalBridge: existing)
            state = existing
            state.active = true
            state.services = captured.services
            state.upstreamHost = captured.upstreamHost
            state.upstreamPort = captured.upstreamPort
            state.upstreamAddresses = captured.upstreamPort == 0
                ? MacUpstreamResolver.resolve("ab.chatgpt.com") : nil
        } else {
            let captured = try SystemProxy.capture()
            state = BridgeState(
                active: true, port: freePort(), upstreamHost: captured.upstreamHost, upstreamPort: captured.upstreamPort,
                upstreamAddresses: captured.upstreamPort == 0
                    ? MacUpstreamResolver.resolve("ab.chatgpt.com") : nil,
                services: captured.services, workerExecutable: ""
            )
        }
        if state.upstreamPort == 0 && (state.upstreamAddresses ?? []).isEmpty {
            state.upstreamAddresses = MacUpstreamResolver.resolve("ab.chatgpt.com")
        }
        try MacCertificate.ensure()
        state.workerExecutable = try prepareExecutable()
        try BridgeStore.writeState(state)
        var proxyTaken = false
        do {
            try SystemProxy.takeOver(state)
            proxyTaken = true
            try LaunchAgent.install(executable: state.workerExecutable)
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline && !probe(port: state.port) { Thread.sleep(forTimeInterval: 0.1) }
            guard probe(port: state.port) else { throw AppError.message("后台桥接未能启动。") }
            if MacDetector.detect().runningCount == 0 {
                _ = CodexUiCache.invalidateStatsigCaches()
            }
        } catch {
            // Never leave macOS pointing at a dead loopback bridge when enabling fails
            // after the proxy settings were already changed.
            LaunchAgent.remove()
            if proxyTaken || SystemProxy.hasAnyApplied(state) {
                try? SystemProxy.restore(state)
            }
            throw error
        }
    }

    static func disable() throws {
        LaunchAgent.remove()
        guard let state = BridgeStore.readState() else { return }
        if SystemProxy.hasAnyApplied(state) { try SystemProxy.restore(state) }
        MacCertificate.remove()
        try? FileManager.default.removeItem(at: MacPaths.stateURL)
        try? FileManager.default.removeItem(at: MacPaths.runtimeStatsURL)
    }

    private static func prepareExecutable() throws -> String {
        let current = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard let range = current.range(of: ".app/Contents/MacOS/") else { return current }
        let app = String(current[..<range.lowerBound]) + ".app"
        let programs = MacPaths.home.appendingPathComponent("Applications", isDirectory: true)
        if app.hasPrefix("/Applications/") || app.hasPrefix(programs.path + "/") { return current }
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        let destination = programs.appendingPathComponent("Codex 汉化助手.app")
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: app), to: destination)
        _ = SystemTool.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destination.path], timeout: 10)
        let suffix = String(current[range.upperBound...])
        return destination.appendingPathComponent("Contents").appendingPathComponent("MacOS")
            .appendingPathComponent(URL(fileURLWithPath: suffix).lastPathComponent).path
    }

    private static func freePort() -> Int {
        // Prefer a stable non-ephemeral range so a reboot does not hand the remembered
        // worker port to another application before the LaunchAgent starts.
        for port in 19480...19580 where canBindLoopback(port) {
            return port
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 9480 }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { return 9480 }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private static func canBindLoopback(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }

    static func probe(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return result == 0
    }

    fileprivate static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
