import AppKit
import AVFoundation
import OSLog
import SystemExtensions

final class MenuApp: NSObject, NSApplicationDelegate, NSMenuDelegate, OSSystemExtensionRequestDelegate {
    private enum OutputState { case idle, starting, running, stopping }

    private let preferences = UserDefaults.standard
    private let menu = NSMenu()
    private var statusItem: NSStatusItem!
    private var capture: CaptureController!
    private var phase = "摄像头未启动"
    private var outputState: OutputState = .idle
    private var permissionAttempt = 0
    private var deviceID: String?
    private var endpoint: CameraEndpoint = .obs
    private var enabled = false
    private var modelAssets: URL?
    private var statistics: CameraStatistics?
    private var readback: String?
    private var correctionOptions = CorrectionOptions()
    private var framing: Framing = .original
    private var nativeExtension = false
    private var extensionRequest: OSSystemExtensionRequest?
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundle = Bundle.main
        if CommandLine.arguments.contains("--menu-smoke-test") {
            print("Menu application did launch.")
        }
        nativeExtension = bundle.object(forInfoDictionaryKey: "EmbeddedCameraExtension") as? Bool ?? false
        deviceID = preferences.string(forKey: "CameraID")
        endpoint = preferences.string(forKey: "OutputEndpoint").flatMap(CameraEndpoint.init(rawValue:))
            ?? (CMIODevice.find(.eyeContact) == nil ? .obs : .eyeContact)
        if let choice = CommandLine.arguments.drop(while: { $0 != "--camera-output" }).dropFirst().first,
           let requested = CameraEndpoint(rawValue: choice) {
            endpoint = requested
        }
        correctionOptions.strength = preferences.string(forKey: "CorrectionStrength")
            .flatMap(CorrectionStrength.init(rawValue:)) ?? .standard
        correctionOptions.range = preferences.string(forKey: "CorrectionRange")
            .flatMap(CorrectionRange.init(rawValue:)) ?? .standard
        correctionOptions.protectOcclusion = preferences.object(forKey: "ProtectOcclusion") as? Bool ?? true
        framing = preferences.string(forKey: "Framing").flatMap(Framing.init(rawValue:)) ?? .original
        modelAssets = [bundle.resourceURL, preferences.url(forKey: "ModelAssets")].compactMap { $0 }
            .first(where: EyeContactModel.isAvailable(in:))
        capture = CaptureController(resources: bundle.resourceURL!) { [weak self] event in self?.accept(event) }
        capture.setCorrectionOptions(correctionOptions)
        capture.setFraming(framing)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()
        rebuildMenu()
        if CommandLine.arguments.contains("--menu-smoke-test") {
            precondition(menu.items.first?.title == "Eye Contact \(version)")
            precondition(menu.item(withTitle: "视线校正")?.state == .off)
            precondition(menu.item(withTitle: "处理流程") == nil)
            precondition(menu.item(withTitle: "校正设置") != nil)
            precondition(menu.item(withTitle: "复制运行诊断")?.action == #selector(copyDiagnostics))
            precondition(["eye", "eye.fill", "eye.slash"].allSatisfy {
                NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil
            })
            print("Status item and menu initialized.")
            print("Eye Contact \(version) · optimized pipeline · local gaze models \(modelAssets == nil ? "missing" : "available").")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
        } else if CommandLine.arguments.contains("--enable-correction") {
            toggleEffect()
        }
    }

    func menuWillOpen(_ menu: NSMenu) { rebuildMenu() }

    private func item(_ title: String, _ action: Selector? = nil, value: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        return item
    }

    private func rebuildMenu() {
        let cameras = CaptureController.cameras()
        if !cameras.contains(where: { $0.uniqueID == deviceID }) { deviceID = cameras.first?.uniqueID }
        menu.removeAllItems()
        menu.addItem(item("Eye Contact \(version)"))
        menu.addItem(.separator())
        let effect = item("视线校正", #selector(toggleEffect))
        effect.state = enabled ? .on : .off
        menu.addItem(effect)
        let summary = item(phase)
        summary.toolTip = statistics?.summary ?? phase
        menu.addItem(summary)
        if modelAssets == nil {
            menu.addItem(item("添加本地模型…", #selector(selectModels)))
        }
        menu.addItem(.separator())

        let correction = item("校正设置")
        let correctionMenu = NSMenu()
        let strengthItem = item("强度")
        let strengthMenu = NSMenu()
        for choice in CorrectionStrength.allCases {
            let title: String
            switch choice {
            case .standard: title = "标准"
            case .moderate: title = "适中"
            case .gentle: title = "轻柔"
            }
            let row = item(title, #selector(selectStrength(_:)), value: choice.rawValue)
            row.state = correctionOptions.strength == choice ? .on : .off
            strengthMenu.addItem(row)
        }
        strengthItem.submenu = strengthMenu
        correctionMenu.addItem(strengthItem)

        let rangeItem = item("范围")
        let rangeMenu = NSMenu()
        for choice in CorrectionRange.allCases {
            let row = item(choice == .standard ? "标准" : "较窄", #selector(selectRange(_:)), value: choice.rawValue)
            row.state = correctionOptions.range == choice ? .on : .off
            rangeMenu.addItem(row)
        }
        rangeItem.submenu = rangeMenu
        correctionMenu.addItem(rangeItem)

        let protection = item("遮挡保护", #selector(toggleOcclusionProtection))
        protection.state = correctionOptions.protectOcclusion ? .on : .off
        protection.toolTip = "眼区纹理不足时暂停校正"
        correctionMenu.addItem(protection)
        correction.submenu = correctionMenu
        menu.addItem(correction)

        let settings = item("设备设置")
        let settingsMenu = NSMenu()
        settings.submenu = settingsMenu

        let cameraItem = item("输入摄像头")
        let cameraMenu = NSMenu()
        if cameras.isEmpty { cameraMenu.addItem(item("未找到摄像头")) }
        for camera in cameras {
            let row = item(camera.localizedName, #selector(selectCamera(_:)), value: camera.uniqueID)
            row.state = camera.uniqueID == deviceID ? .on : .off
            cameraMenu.addItem(row)
        }
        cameraItem.submenu = cameraMenu
        settingsMenu.addItem(cameraItem)

        let framingItem = item("居中裁切")
        let framingMenu = NSMenu()
        for choice in Framing.allCases {
            let row = item(choice.title, #selector(selectFraming(_:)), value: choice.rawValue)
            row.state = choice == framing ? .on : .off
            framingMenu.addItem(row)
        }
        framingItem.submenu = framingMenu
        settingsMenu.addItem(framingItem)

        let outputItem = item("虚拟摄像头")
        let outputs = NSMenu()
        for choice in CameraEndpoint.allCases {
            let camera = CMIODevice.find(choice)
            let available = camera != nil
            let row = item(camera?.name ?? "\(choice.rawValue)（未启用）",
                           camera != nil ? #selector(selectOutput(_:)) : nil, value: choice.rawValue)
            row.state = endpoint == choice && available ? .on : .off
            outputs.addItem(row)
        }
        if nativeExtension {
            outputs.addItem(.separator())
            outputs.addItem(item("启用 Eye Contact Camera", #selector(activateExtension)))
        }
        outputs.addItem(item("打开摄像头扩展设置", #selector(openExtensionSettings)))
        outputItem.submenu = outputs
        settingsMenu.addItem(outputItem)
        if outputState == .starting || outputState == .running {
            settingsMenu.addItem(.separator())
            settingsMenu.addItem(item("重新启动摄像头", #selector(restartCamera)))
            settingsMenu.addItem(item("停止摄像头", #selector(stopCamera)))
        } else if outputState == .idle {
            settingsMenu.addItem(item("启动原画面", #selector(startPassthrough)))
        }
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(item("复制运行诊断", #selector(copyDiagnostics)))
        if outputState == .running {
            menu.addItem(item("测试虚拟摄像头", #selector(testVirtualCamera)))
            if let readback { menu.addItem(item(readback)) }
        }
        let quit = item("退出 Eye Contact", #selector(quitApp))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func refreshIcon() {
        let symbol = outputState == .running ? (enabled ? "eye.fill" : "eye.slash") : "eye"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Eye Contact")
        statusItem.button?.toolTip = "Eye Contact \(version) · \(phase)"
    }

    @objc private func toggleEffect() {
        guard modelAssets != nil else {
            selectModels()
            return
        }
        switch outputState {
        case .idle:
            enabled = true
            start()
        case .starting:
            stopCamera()
        case .running:
            enabled.toggle()
            capture.setCorrectionEnabled(enabled)
            phase = enabled ? "等待可校正眼区" : "校正已关 · 输出原画面"
            refreshIcon()
        case .stopping:
            break
        }
    }

    @objc private func startPassthrough() {
        guard outputState == .idle else { return }
        enabled = false
        start()
    }

    @objc private func restartCamera() { restartIfNeeded() }

    @objc private func copyDiagnostics() {
        let text = "Eye Contact \(version) · \(endpoint.rawValue)\n\(phase)"
            + (statistics.map { "\n\($0.summary)" } ?? "")
            + (readback.map { "\n\($0)" } ?? "")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func testVirtualCamera() {
        guard !testingOutput else { return }
        testingOutput = true
        let selected = endpoint
        readback = "正在测试虚拟摄像头…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: String
            do { result = try SelfTest.checkVirtualCamera(endpoint: selected) }
            catch { result = "虚拟摄像头读回失败 · \(error.localizedDescription)" }
            Logger(subsystem: "local.nveye2mac.EyeContact", category: "Camera")
                .notice("\(result, privacy: .public)")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.testingOutput = false
                guard self.endpoint == selected, self.outputState == .running else { return }
                self.readback = result
            }
        }
    }

    private var testingOutput = false

    @objc private func selectModels() {
        let panel = NSOpenPanel()
        panel.title = "选择本地 Core ML 模型文件夹"
        panel.message = "文件夹应包含 encoder 和 decoder。原版人脸前端可放在 frontend 子目录。"
        panel.prompt = "选取"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let folder = panel.url else { return }
            guard EyeContactModel.isAvailable(in: folder) else {
                self.phase = "所选目录缺少 encoder 或 decoder Core ML 模型"
                self.refreshIcon()
                return
            }
            self.preferences.set(folder, forKey: "ModelAssets")
            self.modelAssets = folder
            self.enabled = true
            if self.outputState == .idle { self.start() }
            else { self.restartIfNeeded() }
        }
    }

    @objc private func stopCamera() {
        enabled = false
        stop(restarting: false)
    }

    private func stop(restarting: Bool) {
        restart = restarting
        permissionAttempt += 1
        outputState = .stopping
        statistics = nil
        readback = nil
        phase = restarting ? "正在切换摄像头…" : "正在停止…"
        capture.stop()
        refreshIcon()
    }

    private func start() {
        guard let deviceID else { accept(.failed("未找到可用的输入摄像头")); return }
        if CMIODevice.find(endpoint) == nil, let available = CameraEndpoint.allCases.first(where: { CMIODevice.find($0) != nil }) {
            endpoint = available
        }
        guard CMIODevice.find(endpoint) != nil else {
            accept(.failed("请先启用 Eye Contact、OBS 或 GhaustCam 的摄像头扩展"))
            return
        }
        outputState = .starting
        phase = "正在启动 \(endpoint.rawValue)…"
        refreshIcon()
        permissionAttempt += 1
        let attempt = permissionAttempt
        let choice = endpoint
        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self, attempt == self.permissionAttempt else { return }
                guard allowed else {
                    self.accept(.failed("请在系统设置「隐私与安全性 → 摄像头」允许 Eye Contact"))
                    return
                }
                self.capture.setCorrectionEnabled(self.enabled)
                self.capture.start(deviceID: deviceID, endpoint: choice, modelAssets: self.modelAssets)
            }
        }
    }

    @objc private func selectCamera(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, id != deviceID else { return }
        deviceID = id
        preferences.set(id, forKey: "CameraID")
        restartIfNeeded()
    }

    @objc private func selectStrength(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = CorrectionStrength(rawValue: value) else { return }
        correctionOptions.strength = choice
        preferences.set(value, forKey: "CorrectionStrength")
        capture.setCorrectionOptions(correctionOptions)
    }

    @objc private func selectFraming(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = Framing(rawValue: value) else { return }
        framing = choice
        preferences.set(value, forKey: "Framing")
        capture.setFraming(choice)
    }

    @objc private func selectRange(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = CorrectionRange(rawValue: value) else { return }
        correctionOptions.range = choice
        preferences.set(value, forKey: "CorrectionRange")
        capture.setCorrectionOptions(correctionOptions)
    }

    @objc private func toggleOcclusionProtection() {
        correctionOptions.protectOcclusion.toggle()
        preferences.set(correctionOptions.protectOcclusion, forKey: "ProtectOcclusion")
        capture.setCorrectionOptions(correctionOptions)
    }

    @objc private func selectOutput(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = CameraEndpoint(rawValue: value),
              choice != endpoint else { return }
        endpoint = choice
        preferences.set(value, forKey: "OutputEndpoint")
        restartIfNeeded()
    }

    private var restart = false

    private func restartIfNeeded() {
        guard outputState == .running || outputState == .starting else { return }
        stop(restarting: true)
    }

    private func accept(_ event: CaptureController.Event) {
        switch event {
        case .running:
            guard outputState == .starting else { return }
            outputState = .running
            phase = enabled ? "等待可校正眼区" : "校正已关 · 输出原画面"
            if CommandLine.arguments.contains("--check-live-output") { testVirtualCamera() }
        case .recovering:
            guard outputState == .running || outputState == .starting else { return }
            outputState = .starting
            statistics = nil
            phase = "正在重新连接摄像头…"
        case let .statistics(stats):
            guard outputState == .running else { return }
            statistics = stats
            let state = enabled ? (stats.corrected ? "正在校正" : "等待可校正眼区") : "输出原画面"
            phase = "\(state) · \(Int(stats.outputFPS.rounded())) fps"
        case .stopped:
            outputState = .idle
            phase = "摄像头未启动"
            if restart {
                restart = false
                start()
            }
        case let .failed(message):
            guard outputState != .stopping else { return }
            outputState = .idle
            enabled = false
            restart = false
            statistics = nil
            phase = message
        }
        refreshIcon()
    }

    @objc private func openExtensionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func activateExtension() {
        guard nativeExtension, extensionRequest == nil,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: bundleID + ".camera-extension", queue: .main
        )
        request.delegate = self
        extensionRequest = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        phase = "请在「登录项与扩展 → 摄像头扩展」中批准"
        refreshIcon()
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension replacement: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        extensionRequest = nil
        if result == .completed {
            phase = "Eye Contact Camera 已启用"
            endpoint = .eyeContact
            preferences.set(endpoint.rawValue, forKey: "OutputEndpoint")
            restartIfNeeded()
        } else {
            phase = "摄像头扩展将在重新启动后生效"
        }
        refreshIcon()
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        extensionRequest = nil
        phase = "启用摄像头扩展失败 · \(error.localizedDescription)"
        refreshIcon()
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { capture?.shutdown() }
}
