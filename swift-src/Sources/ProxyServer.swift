import Foundation
import Darwin

private let targetHost = "ab.chatgpt.com"
private let bridgeLogLock = NSLock()
private let runtimeStatsLock = NSLock()
private var currentRuntimeStats = BridgeRuntimeStats()

private func bridgeLog(_ message: String) {
    bridgeLogLock.lock()
    defer { bridgeLogLock.unlock() }
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(stamp)] \(message)\n"
    let url = MacPaths.supportDirectory.appendingPathComponent("bridge-events.log")
    try? FileManager.default.createDirectory(at: MacPaths.supportDirectory, withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: url.path),
       let handle = try? FileHandle(forWritingTo: url) {
        try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
        try? handle.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

private func resetRuntimeStats(port: Int) {
    runtimeStatsLock.lock()
    defer { runtimeStatsLock.unlock() }
    currentRuntimeStats = BridgeRuntimeStats(
        startedAt: ISO8601DateFormatter().string(from: Date()),
        port: port, initializeRequests: 0, rewrites: 0, rewriteFailures: 0,
        lastPath: "", lastError: ""
    )
    BridgeRuntimeStore.write(currentRuntimeStats)
}

private func recordBridgeRequest(path: String, initialize: Bool, rewrote: Bool) {
    runtimeStatsLock.lock()
    defer { runtimeStatsLock.unlock() }
    if initialize {
        currentRuntimeStats.initializeRequests += 1
        currentRuntimeStats.lastPath = path
        if rewrote {
            currentRuntimeStats.rewrites += 1
            currentRuntimeStats.lastError = ""
        } else {
            currentRuntimeStats.rewriteFailures += 1
            currentRuntimeStats.lastError = "上游响应未包含可改写的 Statsig JSON"
        }
    }
    BridgeRuntimeStore.write(currentRuntimeStats)
}

func runBridgeWorker() {
    signal(SIGPIPE, SIG_IGN)
    guard let state = BridgeStore.readState() else { return }
    resetRuntimeStats(port: state.port)
    let server = socket(AF_INET, SOCK_STREAM, 0)
    guard server >= 0 else { return }
    var yes: Int32 = 1
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(state.port).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(server, 32) == 0 else {
        bridgeLog("worker failed to bind port \(state.port)")
        close(server)
        return
    }
    bridgeLog("worker listening on 127.0.0.1:\(state.port), upstream=\(state.upstreamHost):\(state.upstreamPort), savedAddresses=\((state.upstreamAddresses ?? []).joined(separator: ","))")
    while true {
        var clientAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &clientAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(server, $0, &length) }
        }
        if client < 0 { continue }
        Thread.detachNewThread {
            handleProxyClient(client, state: state)
        }
    }
}

private func handleProxyClient(_ client: Int32, state: BridgeState) {
    defer { close(client) }
    guard let head = readHTTPHead(fd: client, limit: 65_536),
          let first = head.components(separatedBy: "\r\n").first else { return }
    let parts = first.split(separator: " ").map(String.init)
    guard parts.count >= 2 else { return }
    if parts[0].uppercased() == "CONNECT" {
        let authority = parts[1]
        guard let colon = authority.lastIndex(of: ":"), let port = Int(authority[authority.index(after: colon)...]) else { return }
        let host = String(authority[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.lowercased() == targetHost && port == 443 {
            handleLocalizedTarget(client: client, state: state)
        } else {
            tunnelConnection(client: client, host: host, port: port, state: state)
        }
    } else {
        handlePlainHTTP(client: client, head: head, state: state)
    }
}

private func handleLocalizedTarget(client: Int32, state: BridgeState) {
    guard sendAll(client, Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) else { return }
    guard FileManager.default.fileExists(atPath: MacPaths.leafCertificateURL.path),
          FileManager.default.fileExists(atPath: MacPaths.leafKeyURL.path) else { return }

    let port = temporaryPort()
    let server = Process()
    let serverInput = Pipe()
    let serverOutput = Pipe()
    let serverError = Pipe()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    // macOS /usr/bin/openssl is LibreSSL, where s_server -accept takes only a port number
    // (passing "127.0.0.1:<port>" fails to parse). Process lifetime is bounded by defer below.
    server.arguments = [
        "s_server", "-quiet", "-accept", "\(port)",
        "-cert", MacPaths.leafCertificateURL.path, "-key", MacPaths.leafKeyURL.path,
        "-no_ticket", "-naccept", "1"
    ]
    server.standardInput = serverInput
    server.standardOutput = serverOutput
    server.standardError = serverError
    do { try server.run() } catch {
        bridgeLog("openssl s_server start failed: \(error)")
        return
    }
    guard let internalFD = connectWithRetry(host: "127.0.0.1", port: port, attempts: 80, process: server) else {
        if server.isRunning { server.terminate() }
        server.waitUntilExit()
        let stderrText = readPipeText(serverError.fileHandleForReading)
        bridgeLog("could not connect to local openssl s_server on port \(port)\(stderrText.isEmpty ? "" : ": \(stderrText)")")
        return
    }
    defer { close(internalFD) }
    let relayGroup = DispatchGroup()
    relayGroup.enter()
    Thread.detachNewThread {
        copyFD(client, internalFD)
        relayGroup.leave()
    }
    relayGroup.enter()
    Thread.detachNewThread {
        copyFD(internalFD, client)
        relayGroup.leave()
    }

    guard let started = startUpstreamTLS(state: state) else {
        bridgeLog("openssl s_client start failed for all upstream candidates")
        serverInput.fileHandleForWriting.closeFile()
        if server.isRunning { server.terminate() }
        return
    }
    let upstream = started.process
    let upstreamInput = started.input
    let upstreamOutput = started.output
    let upstreamError = started.error
    let proxyRelay = started.proxyRelay

    defer {
        serverInput.fileHandleForWriting.closeFile()
        upstreamInput.fileHandleForWriting.closeFile()
        if upstream.isRunning { upstream.terminate() }
        if server.isRunning { server.terminate() }
        proxyRelay?.cancel()
    }

    guard let requestHead = readHTTPHead(handle: serverOutput.fileHandleForReading, limit: 131_072),
          let firstLine = requestHead.components(separatedBy: "\r\n").first else { return }
    let requestParts = firstLine.split(separator: " ").map(String.init)
    guard requestParts.count >= 3 else { return }
    let contentLength = headerValue(requestHead, "Content-Length").flatMap(Int.init) ?? 0
    let transferEncoding = headerValue(requestHead, "Transfer-Encoding") ?? ""
    let requestBody: Data
    if transferEncoding.lowercased().contains("chunked") {
        requestBody = readChunkedBody(handle: serverOutput.fileHandleForReading, limit: 16 * 1024 * 1024)
    } else {
        requestBody = contentLength > 0
            ? readExact(handle: serverOutput.fileHandleForReading, length: contentLength) : Data()
    }
    let rewrittenRequest = rewriteRequest(requestHead, bodyCount: requestBody.count)
    upstreamInput.fileHandleForWriting.write(Data(rewrittenRequest.utf8))
    if !requestBody.isEmpty { upstreamInput.fileHandleForWriting.write(requestBody) }

    let upstreamWatchdog = DispatchWorkItem {
        if upstream.isRunning {
            bridgeLog("upstream s_client timed out after 20s; terminating")
            upstream.terminate()
        }
        proxyRelay?.cancel()
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20, execute: upstreamWatchdog)
    let upstreamData = upstreamOutput.fileHandleForReading.readDataToEndOfFile()
    upstreamWatchdog.cancel()
    if upstreamData.isEmpty {
        if upstream.isRunning { upstream.terminate() }
        upstream.waitUntilExit()
        let stderrText = readPipeText(upstreamError.fileHandleForReading)
        if !stderrText.isEmpty {
            bridgeLog("upstream s_client returned empty response: \(stderrText)")
        }
    }
    let rewritten = rewriteResponse(upstreamData, path: requestParts[1])
    let cleanPath = requestParts[1].components(separatedBy: "?").first ?? requestParts[1]
    recordBridgeRequest(path: cleanPath, initialize: rewritten.initialize, rewrote: rewritten.rewrote)
    bridgeLog("relay path=\(cleanPath) upstreamBytes=\(upstreamData.count) responseBytes=\(rewritten.data.count) initialize=\(rewritten.initialize) rewrote=\(rewritten.rewrote)")
    serverInput.fileHandleForWriting.write(rewritten.data)
    serverInput.fileHandleForWriting.closeFile()
    upstreamInput.fileHandleForWriting.closeFile()
    _ = relayGroup.wait(timeout: .now() + 3)
}

private final class LocalProxyRelay {
    let port: Int
    private let listenFD: Int32
    private let remoteFD: Int32
    private let lock = NSLock()
    private var listenClosed = false
    private var remoteClosed = false

    init?(state: BridgeState, targetHost: String, targetPort: Int) {
        guard let remote = openTunnel(host: targetHost, port: targetPort, state: state) else {
            return nil
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else {
            close(remote)
            return nil
        }
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            close(listener)
            close(remote)
            return nil
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listener, $0, &length)
            }
        }
        self.port = Int(UInt16(bigEndian: address.sin_port))
        self.listenFD = listener
        self.remoteFD = remote

        Thread.detachNewThread {
            var peerAddress = sockaddr_in()
            var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let localClient = withUnsafeMutablePointer(to: &peerAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(self.listenFD, $0, &peerLength)
                }
            }
            self.closeListen()
            if localClient >= 0 {
                relay(localClient, self.remoteFD)
                close(localClient)
            }
            self.closeRemote()
        }
    }

    func cancel() {
        closeListen()
        closeRemote()
    }

    private func closeListen() {
        lock.lock()
        let shouldClose = !listenClosed
        listenClosed = true
        lock.unlock()
        if shouldClose {
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
        }
    }

    private func closeRemote() {
        lock.lock()
        let shouldClose = !remoteClosed
        remoteClosed = true
        lock.unlock()
        if shouldClose {
            shutdown(remoteFD, SHUT_RDWR)
            close(remoteFD)
        }
    }
}

private struct UpstreamTLSConnection {
    let process: Process
    let input: Pipe
    let output: Pipe
    let error: Pipe
    let proxyRelay: LocalProxyRelay?
}

private func startUpstreamTLS(state: BridgeState) -> UpstreamTLSConnection? {
    // macOS /usr/bin/openssl is LibreSSL, which does not support `s_client -proxy`.
    // When an upstream HTTP proxy is configured, open the CONNECT tunnel ourselves and
    // feed it to `s_client` through a one-shot loopback socket so SNI and TLS cert
    // verification still run cleanly against ab.chatgpt.com.
    if state.upstreamPort > 0 && !state.upstreamHost.isEmpty {
        guard let proxyRelay = LocalProxyRelay(state: state, targetHost: targetHost, targetPort: 443) else {
            bridgeLog("upstream HTTP proxy tunnel failed: \(state.upstreamHost):\(state.upstreamPort)")
            return nil
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = [
            "s_client", "-quiet", "-connect", "127.0.0.1:\(proxyRelay.port)",
            "-servername", targetHost, "-verify_return_error", "-CAfile", "/etc/ssl/cert.pem"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
        do {
            try process.run()
            bridgeLog("upstream s_client connect=127.0.0.1:\(proxyRelay.port) viaProxy=\(state.upstreamHost):\(state.upstreamPort)")
            return UpstreamTLSConnection(process: process, input: input, output: output, error: error, proxyRelay: proxyRelay)
        } catch {
            proxyRelay.cancel()
            bridgeLog("openssl s_client start failed via proxy: \(error.localizedDescription)")
            return nil
        }
    }

    var candidates: [String] = []
    var addresses = (state.upstreamAddresses ?? []).filter { MacUpstreamResolver.isUsableIPv4($0) }
    if addresses.isEmpty { addresses = MacUpstreamResolver.resolve(targetHost) }
    for address in addresses where !candidates.contains("\(address):443") {
        candidates.append("\(address):443")
    }
    // Last-resort normal resolver path. It remains safe because macOS does not rewrite hosts.
    if candidates.isEmpty { candidates.append("\(targetHost):443") }

    var index = 0
    for refreshPass in 0...1 {
        while index < candidates.count {
            let connect = candidates[index]
            index += 1
            if connect != "\(targetHost):443" {
                let host = String(connect.dropLast(4))
                if let test = connectTCP(host: host, port: 443) {
                    close(test)
                } else {
                    bridgeLog("direct upstream candidate unreachable: \(connect)")
                    continue
                }
            }
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            let error = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = [
                "s_client", "-quiet", "-connect", connect,
                "-servername", targetHost, "-verify_return_error", "-CAfile", "/etc/ssl/cert.pem"
            ]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = error
            do {
                try process.run()
                bridgeLog("upstream s_client connect=\(connect) proxy=false")
                return UpstreamTLSConnection(process: process, input: input, output: output, error: error, proxyRelay: nil)
            } catch {
                bridgeLog("openssl s_client start failed connect=\(connect): \(error.localizedDescription)")
            }
        }
        // Stored addresses may become stale. Refresh once through system DNS/DoH only
        // after every saved candidate failed.
        if refreshPass == 1 { break }
        for address in MacUpstreamResolver.resolve(targetHost) {
            let connect = "\(address):443"
            if !candidates.contains(connect) {
                candidates.append(connect)
            }
        }
    }
    return nil
}

private func tunnelConnection(client: Int32, host: String, port: Int, state: BridgeState) {
    guard let remote = openTunnel(host: host, port: port, state: state) else {
        _ = sendAll(client, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8))
        return
    }
    defer { close(remote) }
    guard sendAll(client, Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) else { return }
    let group = DispatchGroup()
    group.enter()
    Thread.detachNewThread {
        copyFD(client, remote)
        shutdown(remote, SHUT_WR)
        group.leave()
    }
    copyFD(remote, client)
    shutdown(client, SHUT_WR)
    _ = group.wait(timeout: .now() + 30)
}

private func handlePlainHTTP(client: Int32, head: String, state: BridgeState) {
    if state.upstreamPort > 0, let proxy = connectTCP(host: state.upstreamHost, port: state.upstreamPort) {
        defer { close(proxy) }
        _ = sendAll(proxy, Data(head.utf8))
        relay(proxy, client)
        return
    }
    guard let first = head.components(separatedBy: "\r\n").first else { return }
    let parts = first.split(separator: " ").map(String.init)
    guard parts.count >= 3, let url = URL(string: parts[1]), let host = url.host else {
        _ = sendAll(client, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8))
        return
    }
    let port = url.port ?? (url.scheme == "https" ? 443 : 80)
    guard let remote = connectTCP(host: host, port: port) else {
        _ = sendAll(client, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8))
        return
    }
    defer { close(remote) }
    let path = url.path.isEmpty ? "/" : url.path
    let query = url.query.map { "?" + $0 } ?? ""
    var lines = head.components(separatedBy: "\r\n")
    lines[0] = "\(parts[0]) \(path)\(query) \(parts[2])"
    lines.removeAll { $0.lowercased().hasPrefix("proxy-connection:") }
    _ = sendAll(remote, Data(lines.joined(separator: "\r\n").utf8))
    relay(remote, client)
}

private func openTunnel(host: String, port: Int, state: BridgeState) -> Int32? {
    if state.upstreamPort > 0 {
        guard let proxy = connectTCP(host: state.upstreamHost, port: state.upstreamPort) else { return nil }
        let request = "CONNECT \(host):\(port) HTTP/1.1\r\nHost: \(host):\(port)\r\n\r\n"
        guard sendAll(proxy, Data(request.utf8)), let response = readHTTPHead(fd: proxy, limit: 32_768),
              response.contains(" 200") else {
            close(proxy)
            return nil
        }
        return proxy
    }
    return connectTCP(host: host, port: port)
}

private func relay(_ first: Int32, _ second: Int32) {
    let group = DispatchGroup()
    group.enter()
    Thread.detachNewThread {
        copyFD(first, second)
        shutdown(second, SHUT_WR)
        group.leave()
    }
    copyFD(second, first)
    shutdown(first, SHUT_WR)
    _ = group.wait(timeout: .now() + 30)
}

private func copyFD(_ source: Int32, _ destination: Int32) {
    var buffer = [UInt8](repeating: 0, count: 32_768)
    while true {
        let count = buffer.withUnsafeMutableBytes { recv(source, $0.baseAddress, $0.count, 0) }
        if count <= 0 { break }
        var offset = 0
        while offset < count {
            let sent = buffer[offset...].withUnsafeBytes { send(destination, $0.baseAddress, count - offset, 0) }
            if sent <= 0 { return }
            offset += sent
        }
    }
}

private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        var offset = 0
        while offset < data.count {
            let sent = send(fd, base.advanced(by: offset), data.count - offset, 0)
            if sent <= 0 { return false }
            offset += sent
        }
        return true
    }
}

private func readHTTPHead(fd: Int32, limit: Int) -> String? {
    var data = Data()
    while data.count < limit {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, 0)
        if count <= 0 { break }
        data.append(byte)
        if data.count >= 4 && data.suffix(4) == Data([13, 10, 13, 10]) { break }
    }
    return data.isEmpty ? nil : String(data: data, encoding: .utf8)
}

private func readHTTPHead(handle: FileHandle, limit: Int) -> String? {
    var data = Data()
    while data.count < limit {
        let chunk = handle.readData(ofLength: 1)
        if chunk.isEmpty { break }
        data.append(chunk)
        if data.count >= 4 && data.suffix(4) == Data([13, 10, 13, 10]) { break }
    }
    return data.isEmpty ? nil : String(data: data, encoding: .utf8)
}

private func rewriteRequest(_ head: String, bodyCount: Int) -> String {
    var lines = head.components(separatedBy: "\r\n").filter { !$0.isEmpty }
    guard !lines.isEmpty else { return head }
    lines.removeAll {
        let lower = $0.lowercased()
        return lower.hasPrefix("accept-encoding:") || lower.hasPrefix("connection:") ||
            lower.hasPrefix("proxy-connection:") || lower.hasPrefix("content-length:") ||
            lower.hasPrefix("transfer-encoding:")
    }
    lines.append("Accept-Encoding: identity")
    lines.append("Connection: close")
    lines.append("Content-Length: \(bodyCount)")
    return lines.joined(separator: "\r\n") + "\r\n\r\n"
}

private struct RewriteOutcome {
    var data: Data
    var initialize: Bool
    var rewrote: Bool
}

private func syntheticInitializeResponse() -> Data {
    let layer: [String: Any] = [
        "name": "72216192", "rule_id": "default", "id_type": "userID", "group_name": "default",
        "value": ["enable_i18n": true, "locale_source": "IDE"],
        "explicit_parameters": ["enable_i18n", "locale_source"], "is_user_in_experiment": false
    ]
    let payload: [String: Any] = [
        "feature_gates": [String: Any](), "dynamic_configs": [String: Any](), "layer_configs": ["72216192": layer],
        "param_stores": [String: Any](), "sdk_flags": [String: Any](), "time": Int(Date().timeIntervalSince1970),
        "has_updates": true
    ]
    guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
        return Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    var output = Data(("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n" +
        "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
    output.append(body)
    return output
}

private func rewriteResponse(_ data: Data, path: String) -> RewriteOutcome {
    let initialize = path.hasPrefix("/v1/initialize")
    guard let range = data.range(of: Data([13, 10, 13, 10])) else {
        if initialize {
            return RewriteOutcome(data: syntheticInitializeResponse(), initialize: true, rewrote: true)
        }
        return RewriteOutcome(
            data: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
            initialize: false, rewrote: false
        )
    }
    let headData = data[..<range.lowerBound]
    var body = Data(data[range.upperBound...])
    let head = String(data: headData, encoding: .utf8) ?? ""
    var lines = head.components(separatedBy: "\r\n").filter { !$0.isEmpty }
    if let transfer = headerValue(head, "Transfer-Encoding"), transfer.lowercased().contains("chunked") {
        body = dechunk(body)
    }
    var rewrote = false
    if initialize, var json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
        var layers = json["layer_configs"] as? [String: Any] ?? [:]
        layers["72216192"] = [
            "name": "72216192", "rule_id": "default", "id_type": "userID", "group_name": "default",
            "value": ["enable_i18n": true, "locale_source": "IDE"],
            "explicit_parameters": ["enable_i18n", "locale_source"], "is_user_in_experiment": false
        ]
        json["layer_configs"] = layers
        json["has_updates"] = true
        if let changed = try? JSONSerialization.data(withJSONObject: json) {
            body = changed
            rewrote = true
        }
    }
    if initialize && !rewrote {
        return RewriteOutcome(data: syntheticInitializeResponse(), initialize: true, rewrote: true)
    }
    lines.removeAll {
        let lower = $0.lowercased()
        return lower.hasPrefix("content-length:") || lower.hasPrefix("transfer-encoding:") ||
            (rewrote && lower.hasPrefix("content-encoding:")) || lower.hasPrefix("connection:")
    }
    lines.append("Content-Length: \(body.count)")
    lines.append("Connection: close")
    var output = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    output.append(body)
    return RewriteOutcome(data: output, initialize: initialize, rewrote: rewrote)
}

private func headerValue(_ head: String, _ name: String) -> String? {
    for line in head.components(separatedBy: "\r\n") {
        if let colon = line.firstIndex(of: ":") {
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            if key == name.lowercased() {
                return String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
        }
    }
    return nil
}

private func dechunk(_ data: Data) -> Data {
    var input = Array(data)
    var output = Data()
    var index = 0
    while index < input.count {
        var line = Data()
        while index < input.count {
            let byte = input[index]
            index += 1
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                break
            }
            line.append(byte)
        }
        guard let text = String(data: line, encoding: .ascii) else { break }
        let sizeText = text.split(separator: ";").first.map(String.init) ?? ""
        guard let size = Int(sizeText, radix: 16), size >= 0 else { break }
        if size == 0 { break }
        guard index + size <= input.count else { break }
        output.append(contentsOf: input[index..<(index + size)])
        index += size + 2
    }
    return output
}

private func temporaryPort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    _ = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return Int(UInt16(bigEndian: address.sin_port))
}

private func readExact(handle: FileHandle, length: Int) -> Data {
    var data = Data()
    data.reserveCapacity(length)
    while data.count < length {
        let chunk = handle.readData(ofLength: length - data.count)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    return data
}

private func readChunkedBody(handle: FileHandle, limit: Int) -> Data {
    var output = Data()
    while true {
        guard let line = readLine(handle: handle, limit: 8192) else { break }
        let sizeText = line.split(separator: ";").first.map(String.init) ?? ""
        guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
            break
        }
        if size == 0 {
            while let trailer = readLine(handle: handle, limit: 8192), !trailer.isEmpty { }
            break
        }
        if output.count + size > limit { break }
        let chunk = readExact(handle: handle, length: size)
        output.append(chunk)
        if chunk.count < size { break }
        let ending = readExact(handle: handle, length: 2)
        if ending.count < 2 { break }
    }
    return output
}

private func readLine(handle: FileHandle, limit: Int) -> String? {
    var bytes = Data()
    while bytes.count < limit {
        let byte = handle.readData(ofLength: 1)
        if byte.isEmpty { return bytes.isEmpty ? nil : String(data: bytes, encoding: .ascii) }
        if byte[byte.startIndex] == 10 {
            if bytes.last == 13 { bytes.removeLast() }
            return String(data: bytes, encoding: .ascii)
        }
        bytes.append(byte)
    }
    return nil
}

private func readPipeText(_ handle: FileHandle) -> String {
    let data = handle.readDataToEndOfFile()
    guard !data.isEmpty else { return "" }
    return (String(data: data, encoding: .utf8) ?? "")
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func connectWithRetry(host: String, port: Int, attempts: Int, process: Process? = nil) -> Int32? {
    for _ in 0..<attempts {
        if let process = process, !process.isRunning { return nil }
        if let fd = connectTCP(host: host, port: port) { return fd }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return nil
}

private func connectTCP(host: String, port: Int) -> Int32? {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return nil }
    defer { freeaddrinfo(first) }
    var cursor: UnsafeMutablePointer<addrinfo>? = first
    while let info = cursor {
        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        if fd >= 0 {
            if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { return fd }
            close(fd)
        }
        cursor = info.pointee.ai_next
    }
    return nil
}
