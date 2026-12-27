import Foundation

let appName = "Codex 汉化助手"
let authorURL = URL(string: "https://wai-sms.top/desk")!

struct InstallInfo: Equatable {
    var installed = false
    var version = ""
    var appPath = ""
    var executablePath = ""
    var runningCount = 0
    var hasChinesePack = false
}

struct MacRestartResult {
    var wasRunning = false
    var cacheReset = false
    var cacheBackupPaths: [String] = []
    var cacheError = ""
}

struct CommandResult {
    var status: Int32
    var stdout: String
    var stderr: String
    var success: Bool { status == 0 }
}

enum SystemTool {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 20) -> CommandResult {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = error
        do {
            try process.run()
            var outData = Data()
            var errData = Data()
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outData = output.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = error.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                process.terminate()
                let terminateDeadline = Date().addingTimeInterval(1)
                while process.isRunning && Date() < terminateDeadline {
                    Thread.sleep(forTimeInterval: 0.03)
                }
                _ = readGroup.wait(timeout: .now() + 2)
                return CommandResult(status: -1, stdout: "", stderr: "命令执行超时")
            }
            _ = readGroup.wait(timeout: .now() + 2)
            let out = String(data: outData, encoding: .utf8) ?? ""
            let err = String(data: errData, encoding: .utf8) ?? ""
            return CommandResult(status: process.terminationStatus, stdout: out, stderr: err)
        } catch {
            return CommandResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
    }

    static func runAdmin(script: String, name: String) throws {
        let dir = MacPaths.supportDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scriptURL = dir.appendingPathComponent(name)
        try ("#!/bin/sh\nset -e\n" + script + "\n").write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        let escaped = scriptURL.path.replacingOccurrences(of: "\"", with: "\\\"")
        let result = run("/usr/bin/osascript", [
            "-e", "do shell script \"/bin/sh \\\"\(escaped)\\\"\" with administrator privileges"
        ], timeout: 120)
        if !result.success {
            throw AppError.message(result.stderr.isEmpty ? "未获得管理员授权" : result.stderr)
        }
    }
}

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let value): return value }
    }
}

enum MacPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let supportDirectory = home.appendingPathComponent("Library/Application Support/Codex-ZH", isDirectory: true)
    static let stateURL = supportDirectory.appendingPathComponent("bridge-state.json")
    static let runtimeStatsURL = supportDirectory.appendingPathComponent("bridge-stats.json")
    static let installPreferenceURL = supportDirectory.appendingPathComponent("installation.txt")
    static let rootCertificateURL = supportDirectory.appendingPathComponent("root.pem")
    static let leafCertificateURL = supportDirectory.appendingPathComponent("leaf.pem")
    static let leafKeyURL = supportDirectory.appendingPathComponent("leaf.key")
    static let launchAgentURL = home.appendingPathComponent("Library/LaunchAgents/top.wai-sms.codex-zh.bridge.plist")

    static var codexHome: URL {
        if let value = ProcessInfo.processInfo.environment["CODEX_HOME"], !value.isEmpty {
            return URL(fileURLWithPath: value)
        }
        return home.appendingPathComponent(".codex", isDirectory: true)
    }

    static var configURL: URL { codexHome.appendingPathComponent("config.toml") }
}

// Codex keeps Statsig layer results in Chromium IndexedDB. A cache written before the
// bridge existed can retain enable_i18n=false even when the next response enables it.
// Rename the UI cache while Codex is closed so the next launch asks /v1/initialize again.
enum CodexUiCache {
    static func invalidateStatsigCaches() -> (backups: [String], errors: [String]) {
        let fileManager = FileManager.default
        let appSupport = MacPaths.home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let roots = [
            appSupport.appendingPathComponent("Codex", isDirectory: true),
            appSupport.appendingPathComponent("ChatGPT", isDirectory: true),
            appSupport.appendingPathComponent("Codex Desktop", isDirectory: true),
            appSupport.appendingPathComponent("OpenAI", isDirectory: true)
        ]
        var candidates: [URL] = []
        for root in roots where fileManager.fileExists(atPath: root.path) {
            findIndexedDb(under: root, depth: 6, into: &candidates)
        }
        var backups: [String] = []
        var errors: [String] = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())
        for (index, source) in candidates.enumerated() {
            let name = "IndexedDB.codexzh-backup-\(stamp)-\(index)"
            let destination = source.deletingLastPathComponent().appendingPathComponent(name)
            if fileManager.fileExists(atPath: destination.path) { continue }
            do {
                try fileManager.moveItem(at: source, to: destination)
                backups.append(destination.path)
            } catch {
                errors.append("\(source.path): \(error.localizedDescription)")
            }
        }
        return (backups, errors)
    }

    private static func findIndexedDb(under directory: URL, depth: Int, into result: inout [URL]) {
        guard depth >= 0 else { return }
        if directory.lastPathComponent == "IndexedDB" {
            if !result.contains(directory) { result.append(directory) }
            return
        }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return }
        for child in children {
            let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory { findIndexedDb(under: child, depth: depth - 1, into: &result) }
        }
    }
}

enum MacDetector {
    static func detect() -> InstallInfo {
        var candidates: [URL] = []
        let home = MacPaths.home
        let roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")] +
            [URL(fileURLWithPath: "/Users/Shared/Applications")]
        for root in roots {
            for name in ["Codex.app", "ChatGPT.app", "OpenAI Codex.app", "Codex Desktop.app"] {
                let url = root.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { candidates.append(url) }
            }
            if let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                for url in children where url.pathExtension == "app" {
                    let lower = url.lastPathComponent.lowercased()
                    if (lower.contains("codex") || lower.contains("chatgpt")) && !candidates.contains(url) {
                        candidates.append(url)
                    }
                }
            }
        }
        for name in ["CODEX_DESKTOP_PATH", "CODEX_APP_PATH"] {
            if let path = ProcessInfo.processInfo.environment[name], !path.isEmpty {
                candidates.insert(URL(fileURLWithPath: path), at: 0)
            }
        }
        if let saved = try? String(contentsOf: MacPaths.installPreferenceURL, encoding: .utf8) {
            candidates.insert(URL(fileURLWithPath: saved.trimmingCharacters(in: .whitespacesAndNewlines)), at: 0)
        }
        for candidate in candidates {
            if let info = inspect(candidate) { return withRunningCount(info) }
        }
        return InstallInfo()
    }

    static func inspect(_ candidate: URL) -> InstallInfo? {
        var app = candidate
        while app.pathExtension != "app" && app.path != "/" { app.deleteLastPathComponent() }
        guard app.pathExtension == "app", FileManager.default.fileExists(atPath: app.path) else { return nil }
        let contents = app.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        let macos = contents.appendingPathComponent("MacOS")
        guard let executable = ["ChatGPT", "Codex", "OpenAI Codex", "Codex Desktop"]
            .map({ macos.appendingPathComponent($0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        guard let asar = findFile(startingAt: resources, name: "app.asar", depth: 4) else { return nil }
        var version = ""
        if let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
           let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let plist = object as? [String: Any] {
            version = plist["CFBundleShortVersionString"] as? String ?? ""
        }
        return InstallInfo(
            installed: true, version: version, appPath: app.path, executablePath: executable.path,
            runningCount: 0, hasChinesePack: containsAsarToken(asar, "zh-CN")
        )
    }

    private static func findFile(startingAt root: URL, name: String, depth: Int) -> URL? {
        guard depth >= 0 else { return nil }
        let direct = root.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        guard let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        for child in children {
            let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDirectory { continue }
            if let found = findFile(startingAt: child, name: name, depth: depth - 1) { return found }
        }
        return nil
    }

    private static func containsAsarToken(_ url: URL, _ token: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 16), prefix.count == 16 else { return false }
        let bytes = [UInt8](prefix)
        let length = Int32(bitPattern:
            UInt32(bytes[12]) |
            (UInt32(bytes[13]) << 8) |
            (UInt32(bytes[14]) << 16) |
            (UInt32(bytes[15]) << 24)
        )
        guard length > 0, length < 16_000_000, let data = try? handle.read(upToCount: Int(length)) else { return false }
        return String(data: data, encoding: .utf8)?.localizedCaseInsensitiveContains(token) ?? false
    }

    static func processRows() -> [(pid: Int32, path: String)] {
        let result = SystemTool.run("/bin/ps", ["-axo", "pid=,comm="])
        var rows: [(Int32, String)] = []
        for line in result.stdout.split(separator: "\n") {
            let text = String(line).trimmingCharacters(in: .whitespaces)
            guard let space = text.firstIndex(of: " "), let pid = Int32(text[..<space]) else { continue }
            let path = String(text[text.index(after: space)...]).trimmingCharacters(in: .whitespaces)
            if path.localizedCaseInsensitiveContains("codex") || path.localizedCaseInsensitiveContains("chatgpt") {
                rows.append((pid, path))
            }
        }
        return rows
    }

    static func runningPIDs(for info: InstallInfo) -> [Int32] {
        guard info.installed else { return [] }
        let root = info.appPath.hasSuffix("/") ? info.appPath : info.appPath + "/"
        return processRows().filter { $0.path.hasPrefix(root) }.map { $0.pid }
    }

    static func withRunningCount(_ info: InstallInfo) -> InstallInfo {
        var value = info
        value.runningCount = runningPIDs(for: info).count
        return value
    }

    static func restart(_ info: InstallInfo) throws -> MacRestartResult {
        guard info.installed else { throw AppError.message("未检测到可重启的 Codex。") }
        let pids = runningPIDs(for: info)
        var result = MacRestartResult()
        result.wasRunning = !pids.isEmpty
        if !pids.isEmpty {
            _ = SystemTool.run("/bin/kill", ["-TERM"] + pids.map(String.init))
            if !waitUntilStopped(info, timeout: 4) {
                let remaining = runningPIDs(for: info)
                if !remaining.isEmpty { _ = SystemTool.run("/bin/kill", ["-KILL"] + remaining.map(String.init)) }
                if !waitUntilStopped(info, timeout: 4) { throw AppError.message("无法完全关闭 Codex。") }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if BridgeStore.readState() != nil {
            let cache = CodexUiCache.invalidateStatsigCaches()
            result.cacheBackupPaths = cache.backups
            result.cacheReset = !cache.backups.isEmpty
            result.cacheError = cache.errors.joined(separator: "\n")
        }
        let opened = SystemTool.run("/usr/bin/open", ["-na", info.appPath])
        guard opened.success else { throw AppError.message(opened.stderr) }
        return result
    }

    private static func waitUntilStopped(_ info: InstallInfo, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if runningPIDs(for: info).isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.12)
        }
        return runningPIDs(for: info).isEmpty
    }

    static func saveManual(_ url: URL) throws -> InstallInfo {
        guard let info = inspect(url) else { throw AppError.message("所选应用不是有效的 Codex macOS 应用。") }
        try FileManager.default.createDirectory(at: MacPaths.supportDirectory, withIntermediateDirectories: true)
        try info.appPath.write(to: MacPaths.installPreferenceURL, atomically: true, encoding: .utf8)
        return info
    }
}
