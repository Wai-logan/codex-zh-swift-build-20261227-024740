import AppKit

private let ink = NSColor(srgbRed: 0.91, green: 0.95, blue: 0.98, alpha: 1)
private let subInk = NSColor(srgbRed: 0.62, green: 0.69, blue: 0.78, alpha: 1)
private let mutedInk = NSColor(srgbRed: 0.49, green: 0.59, blue: 0.70, alpha: 1)
private let canvasColor = NSColor(srgbRed: 0.059, green: 0.09, blue: 0.137, alpha: 1)
private let cardColor = NSColor(srgbRed: 0.082, green: 0.125, blue: 0.184, alpha: 1)
private let cardLine = NSColor(srgbRed: 0.153, green: 0.22, blue: 0.306, alpha: 1)
private let inputColor = NSColor(srgbRed: 0.051, green: 0.09, blue: 0.145, alpha: 1)
private let blueColor = NSColor(srgbRed: 0.2, green: 0.49, blue: 0.97, alpha: 1)
private let greenColor = NSColor(srgbRed: 0.122, green: 0.78, blue: 0.592, alpha: 1)
private let orangeColor = NSColor(srgbRed: 1, green: 0.624, blue: 0.263, alpha: 1)

final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let size = cellSize(forBounds: rect)
        return NSRect(x: rect.minX, y: rect.minY + max(0, (rect.height - size.height) / 2),
                      width: rect.width, height: min(size.height, rect.height))
    }
}

final class CardView: NSView {
    init(frame: NSRect, radius: CGFloat = 13) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = cardColor.cgColor
        layer?.borderColor = cardLine.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = radius
    }

    required init?(coder: NSCoder) { fatalError() }
}

final class MainWindowController: NSWindowController {
    private let versionLabel = makeLabel("", size: 12, color: mutedInk, alignment: .right)
    private let statusLabel = makeLabel("检测中", size: 12, color: subInk, weight: .semibold, alignment: .center)
    private let headline = makeLabel("正在检测 Codex 环境…", size: 15, color: ink, weight: .semibold)
    private let note = makeLabel("请稍候", size: 12.5, color: subInk)
    private let statusPill = CardView(frame: .zero, radius: 15)
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scanButton = NativeButton("重新检测", symbol: "arrow.clockwise", primary: false)
    private let restartButton = NativeButton("重启 Codex", symbol: "power", primary: false)
    private let restoreButton = NativeButton("恢复默认", symbol: "arrow.uturn.backward", primary: false)
    private let applyButton = NativeButton("一键汉化", symbol: "bolt.fill", primary: true)
    private let diagnoseButton = NSButton(title: "导出诊断", target: nil, action: nil)
    private var timer: Timer?
    private var current = InstallInfo()
    private var signature = ""
    private var busy = false
    private var polling = false
    private var trafficMonitoring = false
    private var trafficBaseline = 0
    private var trafficStartedAt = Date()
    private var trafficWarningShown = false
    private var trafficDelivered = false
    private var previousCodexRunning = false
    private var stoppedRewritesBaseline = 0
    private var lastHealthKey = ""
    private let previewMode = ProcessInfo.processInfo.environment["CODEX_ZH_MAC_PREVIEW"] == "1"

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 556, height: 500),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = appName
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = canvasColor
        window.isReleasedWhenClosed = false
        window.center()
        buildInterface()
        setupActions()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    private func buildInterface() {
        guard let root = window?.contentView else { return }
        root.wantsLayer = true
        root.layer?.backgroundColor = canvasColor.cgColor

        let logo = CardView(frame: NSRect(x: 26, y: 392, width: 44, height: 44), radius: 10)
        logo.layer?.backgroundColor = blueColor.cgColor
        logo.layer?.borderColor = NSColor(srgbRed: 0.494, green: 0.698, blue: 1, alpha: 1).cgColor
        let logoImage = imageView(symbol: "cpu", color: .white, size: 27)
        logoImage.frame = NSRect(x: 8, y: 8, width: 28, height: 28)
        logo.addSubview(logoImage)
        root.addSubview(logo)

        root.addSubview(fixedLabel("Codex 汉化助手", frame: NSRect(x: 82, y: 408, width: 300, height: 32),
                                  size: 21, color: ink, weight: .semibold))
        root.addSubview(fixedLabel("桌面版中文开关 · 更新后仍生效 · 可一键恢复",
                                   frame: NSRect(x: 83, y: 386, width: 345, height: 22), size: 12, color: subInk))

        let author = NSButton(title: "wai制作", target: self, action: #selector(openAuthor))
        author.frame = NSRect(x: 420, y: 422, width: 112, height: 24)
        author.isBordered = false
        author.alignment = .center
        author.attributedTitle = NSAttributedString(string: "wai制作", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: mutedInk
        ])
        root.addSubview(author)

        statusPill.frame = NSRect(x: 420, y: 380, width: 112, height: 30)
        statusPill.layer?.cornerRadius = 15
        statusLabel.frame = NSRect(x: 0, y: 0, width: 112, height: 30)
        statusLabel.cell = VerticallyCenteredTextFieldCell(textCell: statusLabel.stringValue)
        configure(statusLabel.cell as? NSTextFieldCell, text: statusLabel.stringValue, size: 12, color: subInk,
                  weight: .semibold, alignment: .center)
        statusPill.addSubview(statusLabel)
        root.addSubview(statusPill)

        let configCard = CardView(frame: NSRect(x: 26, y: 204, width: 504, height: 168))
        root.addSubview(configCard)
        configCard.addSubview(fixedLabel("Codex 配置目录", frame: NSRect(x: 20, y: 127, width: 160, height: 24),
                                         size: 14, color: ink, weight: .semibold))
        versionLabel.frame = NSRect(x: 166, y: 127, width: 318, height: 24)
        versionLabel.cell = VerticallyCenteredTextFieldCell(textCell: "")
        configure(versionLabel.cell as? NSTextFieldCell, text: "", size: 12, color: mutedInk, alignment: .right)
        versionLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(chooseInstall)))
        configCard.addSubview(versionLabel)

        let pathBox = CardView(frame: NSRect(x: 20, y: 75, width: 464, height: 36), radius: 8)
        pathBox.layer?.backgroundColor = inputColor.cgColor
        pathBox.layer?.borderColor = NSColor(srgbRed: 0.184, green: 0.263, blue: 0.357, alpha: 1).cgColor
        let pathLabel = makeLabel(previewMode ? "/Users/wai/.codex/config.toml" : MacPaths.configURL.path,
                                  size: 12.5, color: NSColor(srgbRed: 0.357, green: 0.643, blue: 1, alpha: 1))
        pathLabel.frame = NSRect(x: 12, y: 0, width: 440, height: 36)
        pathBox.addSubview(pathLabel)
        configCard.addSubview(pathBox)

        let divider = NSView(frame: NSRect(x: 20, y: 68, width: 464, height: 1))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = cardLine.cgColor
        configCard.addSubview(divider)

        configCard.addSubview(fixedLabel("汉化语言", frame: NSRect(x: 20, y: 20, width: 86, height: 32),
                                         size: 14, color: ink, weight: .semibold))
        languagePopup.frame = NSRect(x: 108, y: 20, width: 328, height: 32)
        languagePopup.addItems(withTitles: ["简体中文 (zh-CN) · 推荐", "繁體中文 · 台灣 (zh-TW)", "繁體中文 · 香港 (zh-HK)"])
        languagePopup.controlSize = .large
        languagePopup.font = NSFont.systemFont(ofSize: 13)
        configCard.addSubview(languagePopup)
        configCard.addSubview(fixedLabel("macOS 原生桥接 · 不改安装包 · 可一键恢复",
                                         frame: NSRect(x: 20, y: 2, width: 450, height: 20), size: 11.5, color: subInk))

        let infoCard = CardView(frame: NSRect(x: 26, y: 74, width: 504, height: 114))
        root.addSubview(infoCard)
        headline.frame = NSRect(x: 20, y: 67, width: 374, height: 28)
        headline.cell = VerticallyCenteredTextFieldCell(textCell: "")
        configure(headline.cell as? NSTextFieldCell, text: "", size: 15, color: ink, weight: .semibold)
        infoCard.addSubview(headline)
        note.frame = NSRect(x: 20, y: 12, width: 464, height: 52)
        note.cell = VerticallyCenteredTextFieldCell(textCell: "")
        configure(note.cell as? NSTextFieldCell, text: "", size: 12.5, color: subInk)
        infoCard.addSubview(note)

        diagnoseButton.frame = NSRect(x: 404, y: 67, width: 82, height: 28)
        diagnoseButton.isBordered = false
        diagnoseButton.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        diagnoseButton.contentTintColor = subInk
        diagnoseButton.attributedTitle = NSAttributedString(string: "导出诊断", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: subInk
        ])
        diagnoseButton.alignment = .center
        diagnoseButton.target = self
        diagnoseButton.action = #selector(exportDiagnostics)
        infoCard.addSubview(diagnoseButton)

        for button in [scanButton, restartButton, restoreButton, applyButton] {
            root.addSubview(button)
        }
        scanButton.frame = NSRect(x: 26, y: 18, width: 104, height: 42)
        restartButton.frame = NSRect(x: 138, y: 18, width: 118, height: 42)
        restoreButton.frame = NSRect(x: 264, y: 18, width: 110, height: 42)
        applyButton.frame = NSRect(x: 382, y: 18, width: 148, height: 42)
        applyButton.isEnabled = false
        restoreButton.isEnabled = false
        restartButton.isEnabled = false
    }

    private func setupActions() {
        scanButton.target = self
        scanButton.action = #selector(scanClicked)
        restartButton.target = self
        restartButton.action = #selector(restartClicked)
        restoreButton.target = self
        restoreButton.action = #selector(restoreClicked)
        applyButton.target = self
        applyButton.action = #selector(applyClicked)

        DispatchQueue.main.async {
            if self.previewMode {
                self.showPreviewState()
            } else {
                self.runAction(0)
                self.timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    self?.poll()
                }
                RunLoop.main.add(self.timer!, forMode: .common)
            }
        }
    }

    @objc private func openAuthor() {
        NSWorkspace.shared.open(authorURL)
    }

    @objc private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = "导出 Codex-ZH 诊断报告"
        panel.nameFieldStringValue = "Codex-ZH-诊断.txt"
        panel.allowedFileTypes = ["txt"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let report = CodexDiagnostics.build()
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "诊断报告已导出"
                    alert.informativeText = url.path + "\n\n报告不包含登录凭据，可发给维护者定位问题。"
                    alert.runModal()
                }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "导出失败"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }

    @objc private func scanClicked() { runAction(0) }
    @objc private func applyClicked() { runAction(1) }
    @objc private func restoreClicked() { runAction(2) }
    @objc private func restartClicked() { runAction(3) }

    @objc private func chooseInstall() {
        if busy || current.installed { return }
        let panel = NSOpenPanel()
        panel.title = "选择 Codex.app"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedFileTypes = ["app"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try MacDetector.saveManual(url)
                DispatchQueue.main.async { self.runAction(0) }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "不是有效的 Codex 应用"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }

    private func poll() {
        if previewMode || busy || polling { return }
        polling = true
        DispatchQueue.global(qos: .userInitiated).async {
            let info = MacDetector.detect()
            let bridge = BridgeManager.status()
            DispatchQueue.main.async {
                self.polling = false
                let newSignature = self.installationSignature(info)
                let changed = !self.signature.isEmpty && newSignature != self.signature
                self.signature = newSignature
                self.current = info
                self.updateInstallLabel(info)
                self.restartButton.isEnabled = info.installed && !self.busy
                if changed { self.runAction(0) }
                if !self.busy { self.monitorBridgeTraffic(bridge, running: info.runningCount > 0) }
            }
        }
    }

    private func monitorBridgeTraffic(_ bridge: BridgeStatus, running: Bool) {
        guard bridge.configured else {
            lastHealthKey = ""
            trafficMonitoring = false
            trafficDelivered = false
            trafficWarningShown = false
            previousCodexRunning = running
            return
        }
        if !bridge.healthy {
            let key = "bad|\(bridge.problem)|\(bridge.rewrites)"
            if key != lastHealthKey {
                let problem = bridge.problem.isEmpty ? "本机桥接未完整生效。" : bridge.problem
                setStatus("桥接失效", "macOS 中文桥接未完整生效",
                          problem + "\n请点击“一键汉化”自动修复；仍无效可点信息卡右上角“导出诊断”。", 2)
                lastHealthKey = key
            }
            trafficMonitoring = false
            previousCodexRunning = running
            stoppedRewritesBaseline = bridge.rewrites
            return
        }
        lastHealthKey = ""
        if !running {
            stoppedRewritesBaseline = bridge.rewrites
            trafficDelivered = false
            trafficWarningShown = false
            if !trafficMonitoring { previousCodexRunning = false }
            return
        }
        if !previousCodexRunning && !trafficMonitoring && !trafficDelivered && !trafficWarningShown {
            trafficMonitoring = true
            trafficBaseline = stoppedRewritesBaseline
            trafficStartedAt = Date()
        }
        previousCodexRunning = true
        guard trafficMonitoring else { return }
        if bridge.rewrites > trafficBaseline {
            trafficMonitoring = false
            trafficDelivered = true
            trafficWarningShown = false
            setStatus("中文已送达", "本次启动已收到中文开关",
                      "本机桥接已改写 /v1/initialize，Codex 已获得 enable_i18n=true。\n若窗口仍为英文，请等待界面加载完成或导出诊断报告。", 1)
            return
        }
        if Date().timeIntervalSince(trafficStartedAt) >= 10 {
            trafficMonitoring = false
            trafficWarningShown = true
            let detail = bridge.lastError.isEmpty ? "" : "\n最近错误：\(bridge.lastError)"
            setStatus("尚未生效", "Codex 尚未进入中文桥接",
                      "桥接正在运行，但本次启动尚未收到新的 /v1/initialize 请求。\(detail)\n请完全退出 Codex 后点击“重启 Codex”；仍无效请导出诊断。", 2)
        }
    }

    private func runAction(_ mode: Int) {
        if busy { return }
        if mode == 3 && current.installed && current.runningCount > 0 {
            let alert = NSAlert()
            alert.messageText = "重启 Codex"
            alert.informativeText = "将关闭并重新启动 Codex。尚未发送的输入可能不会保留，是否继续？"
            alert.addButton(withTitle: "继续重启")
            alert.addButton(withTitle: "取消")
            if alert.runModal() != .alertFirstButtonReturn { return }
        }
        busy = true
        setButtons(false)
        if mode == 0 {
            setStatus("检测中", "正在检查 Codex 应用与配置…", "自动扫描 /Applications、~/Applications 和运行中的进程。", 0)
        } else if mode == 1 {
            setStatus("启用中", "正在安装本机桥接并启用中文…", "macOS 可能要求钥匙串授权和管理员密码来设置代理。", 0)
        } else if mode == 2 {
            setStatus("还原中", "正在恢复代理、证书与语言配置…", "模型、项目和 MCP 配置会保留。", 0)
        } else {
            setStatus("重启中", "正在关闭并重新启动 Codex…", "只会处理当前检测到的 Codex.app。", 0)
        }
        let requestedLocale = selectedLocale()
        let restartInfo = current

        DispatchQueue.global(qos: .userInitiated).async {
            var errorText: String?
            var restartResult = MacRestartResult()
            var rewritesBeforeRestart = 0
            do {
                if mode == 1 {
                    try CodexConfig.apply(requestedLocale)
                    try BridgeManager.enable()
                } else if mode == 2 {
                    try BridgeManager.disable()
                    try CodexConfig.restore()
                } else if mode == 3 {
                    rewritesBeforeRestart = BridgeManager.status().rewrites
                    restartResult = try MacDetector.restart(restartInfo)
                }
            } catch { errorText = error.localizedDescription }
            let info = MacDetector.detect()
            let bridge = BridgeManager.status()
            let locale = CodexConfig.readLocale()
            DispatchQueue.main.async {
                self.busy = false
                self.current = info
                self.signature = self.installationSignature(info)
                self.updateInstallLabel(info)
                self.setButtons(true, bridge: bridge, locale: locale)
                if let message = errorText {
                    let title = mode == 1 ? "汉化未完成" : mode == 2 ? "恢复未完成" : mode == 3 ? "重启未完成" : "检测未完成"
                    self.setStatus("操作失败", title, message, 2)
                    if mode != 0 {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = title
                        alert.informativeText = message
                        alert.runModal()
                    }
                    return
                }
                let chinese = (locale ?? "").lowercased().hasPrefix("zh")
                if mode == 1 {
                    self.trafficDelivered = false
                    self.trafficWarningShown = false
                    self.lastHealthKey = ""
                    if info.runningCount == 0 && bridge.healthy {
                        self.trafficMonitoring = true
                        self.trafficBaseline = 0
                        self.trafficStartedAt = Date()
                        self.previousCodexRunning = false
                    } else {
                        self.trafficMonitoring = false
                    }
                } else if mode == 2 {
                    self.trafficMonitoring = false
                    self.trafficDelivered = false
                    self.trafficWarningShown = false
                    self.lastHealthKey = ""
                } else if mode == 3 {
                    self.trafficMonitoring = bridge.healthy
                    self.trafficBaseline = rewritesBeforeRestart
                    self.trafficStartedAt = Date()
                    self.trafficDelivered = false
                    self.trafficWarningShown = false
                    self.previousCodexRunning = true
                    self.lastHealthKey = ""
                }
                if mode == 3 {
                    var message = restartResult.wasRunning ? "已关闭并重新启动 Codex。" : "Codex 原本未运行，现已启动。"
                    if restartResult.cacheReset {
                        message += "\n已重建界面语言缓存，Codex 会重新获取中文开关。"
                    } else if !restartResult.cacheError.isEmpty {
                        message += "\n界面缓存未能移除：\(restartResult.cacheError)"
                    }
                    if bridge.healthy {
                        message += "\n正在验证新的 /v1/initialize 请求，结果会在几秒内自动显示。"
                    } else {
                        message += "\n当前未检测到可用中文桥接；本次仅重启 Codex。"
                    }
                    self.setStatus("已重启", restartResult.wasRunning ? "Codex 已重启" : "Codex 已启动", message, 0)
                } else if mode == 2 {
                    self.setStatus("已恢复", "已恢复原代理与默认语言", "本地证书和登录启动项已移除，其他配置保持不变。", 0)
                } else if mode == 1 {
                    self.setStatus("已汉化", "中文资源开关已启用" + (chinese ? "：" + self.localeName(locale ?? "") : ""),
                                   "点击“重启 Codex”后会重建语言缓存并获取中文开关；无系统代理时直接使用保存的上游 IP。桥接会随登录自动启动。",
                                   bridge.healthy ? 1 : 2)
                } else if chinese && bridge.healthy {
                    self.setStatus("已汉化", "当前已启用：" + self.localeName(locale ?? ""),
                                   "本机桥接正常（端口 \(bridge.port)），Codex 更新后仍保持中文。", 1)
                } else if bridge.configured && !bridge.healthy {
                    self.setStatus("待修复", "检测到本机桥接未就绪", bridge.problem + "\n重新点击“一键汉化”可自动修复。", 2)
                } else if !info.installed {
                    self.setStatus("未安装", "未检测到 Codex macOS 应用", "请先安装 Codex，或点击版本状态文字手动选择 Codex.app。", 2)
                } else {
                    self.setStatus("未汉化", "已检测到 Codex \(info.version)，点击一键汉化",
                                   (info.hasChinesePack ? "已确认应用内包含中文资源；" : "未确认应用内中文资源；") +
                                   (info.runningCount > 0 ? "当前正在运行。" : "当前未运行。") + "\n状态每 2 秒自动刷新。", 0)
                }
            }
        }
    }

    private func setButtons(_ enabled: Bool, bridge: BridgeStatus? = nil, locale: String? = nil) {
        scanButton.isEnabled = enabled
        languagePopup.isEnabled = enabled
        applyButton.isEnabled = enabled && current.installed
        restartButton.isEnabled = enabled && current.installed
        if !enabled { restoreButton.isEnabled = false }
        else {
            let currentLocale = locale ?? CodexConfig.readLocale() ?? ""
            let configured = bridge?.configured ?? (BridgeStore.readState() != nil)
            restoreButton.isEnabled = currentLocale.lowercased().hasPrefix("zh") || configured
        }
    }

    private func setStatus(_ badge: String, _ title: String, _ body: String, _ tone: Int) {
        statusLabel.stringValue = badge
        configure(statusLabel.cell as? NSTextFieldCell, text: badge, size: 12, color: tone == 1 ? greenColor : tone == 2 ? orangeColor : subInk,
                  weight: .semibold, alignment: .center)
        headline.stringValue = title
        note.stringValue = body
        if tone == 1 {
            statusPill.layer?.backgroundColor = NSColor(srgbRed: 0.071, green: 0.22, blue: 0.184, alpha: 1).cgColor
            statusPill.layer?.borderColor = NSColor(srgbRed: 0.133, green: 0.412, blue: 0.341, alpha: 1).cgColor
        } else if tone == 2 {
            statusPill.layer?.backgroundColor = NSColor(srgbRed: 0.231, green: 0.145, blue: 0.106, alpha: 1).cgColor
            statusPill.layer?.borderColor = NSColor(srgbRed: 0.412, green: 0.239, blue: 0.157, alpha: 1).cgColor
        } else {
            statusPill.layer?.backgroundColor = NSColor(srgbRed: 0.098, green: 0.165, blue: 0.251, alpha: 1).cgColor
            statusPill.layer?.borderColor = NSColor(srgbRed: 0.188, green: 0.278, blue: 0.4, alpha: 1).cgColor
        }
    }

    private func updateInstallLabel(_ info: InstallInfo) {
        if info.installed {
            versionLabel.stringValue = "已安装 \(info.version)" + (info.runningCount > 0 ? " · 运行中" : " · 未运行")
            versionLabel.textColor = info.runningCount > 0 ? NSColor(srgbRed: 0.357, green: 0.682, blue: 1, alpha: 1) : mutedInk
        } else {
            versionLabel.stringValue = "未检测到 Codex · 点击选择"
            versionLabel.textColor = orangeColor
        }
    }

    private func selectedLocale() -> String {
        switch languagePopup.indexOfSelectedItem { case 1: return "zh-TW"; case 2: return "zh-HK"; default: return "zh-CN" }
    }

    private func localeName(_ code: String) -> String {
        code == "zh-TW" ? "繁體中文（台灣）" : code == "zh-HK" ? "繁體中文（香港）" : "简体中文 (zh-CN)"
    }

    private func installationSignature(_ info: InstallInfo) -> String {
        info.installed ? "\(info.appPath)|\(info.version)" : "missing"
    }

    private func showPreviewState() {
        current = InstallInfo(installed: true, version: "26.1218.51550", appPath: "/Applications/Codex.app",
                              executablePath: "/Applications/Codex.app/Contents/MacOS/ChatGPT", runningCount: 4, hasChinesePack: true)
        signature = installationSignature(current)
        updateInstallLabel(current)
        scanButton.isEnabled = true
        applyButton.isEnabled = true
        languagePopup.isEnabled = true
        restartButton.isEnabled = true
        restoreButton.isEnabled = false
        setStatus("未汉化", "已检测到 Codex 26.1218.51550，点击一键汉化",
                  "已确认应用内包含中文资源；当前正在运行。\n状态每 2 秒自动刷新。", 0)
    }
}

final class NativeButton: NSButton {
    private let primary: Bool
    private let labelTitle: String

    init(_ title: String, symbol: String, primary: Bool) {
        self.primary = primary
        self.labelTitle = title
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        imagePosition = .imageLeading
        imageHugsTitle = true
        alignment = .center
        applyVisualState()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool {
        didSet { applyVisualState() }
    }

    private func applyVisualState() {
        let enabled = isEnabled
        alphaValue = enabled ? 1.0 : 0.42
        let background: NSColor
        let border: NSColor
        let foreground: NSColor
        if primary {
            background = enabled ? greenColor : NSColor(srgbRed: 0.14, green: 0.24, blue: 0.26, alpha: 1)
            border = enabled ? NSColor(srgbRed: 0.294, green: 0.902, blue: 0.733, alpha: 1) : cardLine
            foreground = enabled ? NSColor(srgbRed: 0.027, green: 0.071, blue: 0.106, alpha: 1) : mutedInk
        } else {
            background = NSColor(srgbRed: 0.075, green: 0.122, blue: 0.184, alpha: 1)
            border = cardLine
            foreground = enabled ? ink : mutedInk
        }
        layer?.backgroundColor = background.cgColor
        layer?.borderColor = border.cgColor
        contentTintColor = foreground
        attributedTitle = NSAttributedString(string: labelTitle, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: primary ? .semibold : .regular),
            .foregroundColor: foreground
        ])
    }
}

private func configure(_ cell: NSTextFieldCell?, text: String, size: CGFloat, color: NSColor,
                       weight: NSFont.Weight = .regular, alignment: NSTextAlignment = .left) {
    guard let cell else { return }
    cell.stringValue = text
    cell.font = NSFont.systemFont(ofSize: size, weight: weight)
    cell.textColor = color
    cell.alignment = alignment
    cell.lineBreakMode = .byWordWrapping
    cell.wraps = true
}

private func makeLabel(_ text: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular,
                       alignment: NSTextAlignment = .left) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.stringValue = text
    field.cell = VerticallyCenteredTextFieldCell(textCell: text)
    configure(field.cell as? NSTextFieldCell, text: text, size: size, color: color, weight: weight, alignment: alignment)
    field.drawsBackground = false
    field.isBezeled = false
    field.isEditable = false
    field.isSelectable = false
    return field
}

private func fixedLabel(_ text: String, frame: NSRect, size: CGFloat, color: NSColor,
                        weight: NSFont.Weight = .regular) -> NSTextField {
    let label = makeLabel(text, size: size, color: color, weight: weight)
    label.frame = frame
    return label
}

private func imageView(symbol: String, color: NSColor, size: CGFloat) -> NSImageView {
    let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ??
        NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)!
    let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
    let image = base.withSymbolConfiguration(configuration) ?? base
    let view = NSImageView(image: image)
    view.contentTintColor = color
    return view
}
