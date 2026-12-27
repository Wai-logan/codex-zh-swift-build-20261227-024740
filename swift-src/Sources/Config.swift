import Foundation

enum CodexConfig {
    static func readLocale() -> String? {
        guard let text = try? String(contentsOf: MacPaths.configURL, encoding: .utf8) else { return nil }
        var inDesktop = false
        var value: String?
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inDesktop = line.replacingOccurrences(of: " ", with: "") == "[desktop]"
                continue
            }
            if inDesktop, line.hasPrefix("localeOverride") {
                value = firstQuotedValue(in: line)
            } else if !inDesktop, line.hasPrefix("desktop.localeOverride") {
                value = firstQuotedValue(in: line)
            }
        }
        return value
    }

    private static func firstQuotedValue(in line: String) -> String? {
        let parts = line.components(separatedBy: "\"")
        return parts.count >= 2 ? parts[1] : nil
    }

    static func apply(_ locale: String) throws {
        try FileManager.default.createDirectory(at: MacPaths.codexHome, withIntermediateDirectories: true)
        let old = (try? String(contentsOf: MacPaths.configURL, encoding: .utf8)) ?? ""
        var lines = old.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inDesktop = false
        var replaced = false
        var insertIndex: Int?
        for index in lines.indices {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inDesktop = line.replacingOccurrences(of: " ", with: "") == "[desktop]"
                if inDesktop { insertIndex = index + 1 }
                continue
            }
            if inDesktop && line.hasPrefix("localeOverride") {
                lines[index] = "localeOverride = \"\(locale)\""
                replaced = true
            } else if !inDesktop && line.hasPrefix("desktop.localeOverride") {
                lines[index] = "desktop.localeOverride = \"\(locale)\""
                replaced = true
            }
        }
        if !replaced {
            if let index = insertIndex {
                lines.insert("localeOverride = \"\(locale)\"", at: index)
            } else {
                if !lines.isEmpty && !lines.last!.isEmpty { lines.append("") }
                lines.append("[desktop]")
                lines.append("localeOverride = \"\(locale)\"")
            }
        }
        let output = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
        try writeAtomically(output, to: MacPaths.configURL)
    }

    static func restore() throws {
        guard let old = try? String(contentsOf: MacPaths.configURL, encoding: .utf8) else { return }
        var kept: [String] = []
        var inDesktop = false
        var inSection = false
        for raw in old.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inSection = true
                inDesktop = trimmed.replacingOccurrences(of: " ", with: "") == "[desktop]"
                kept.append(raw)
                continue
            }
            if inDesktop && trimmed.hasPrefix("localeOverride") { continue }
            if !inSection && trimmed.hasPrefix("desktop.localeOverride") { continue }
            kept.append(raw)
        }
        let output = kept.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
        if output != old { try writeAtomically(output, to: MacPaths.configURL) }
    }

    private static func writeAtomically(_ text: String, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".config.\(UUID().uuidString).tmp")
        try text.write(to: temp, atomically: false, encoding: .utf8)
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: temp) }
        else { try FileManager.default.moveItem(at: temp, to: url) }
    }
}
