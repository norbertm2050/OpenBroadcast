import AppKit
import AVFoundation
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
    private var correctionFlow: CorrectionFlow = .optimized
    private var availableFlows = [CorrectionFlow.optimized]
    private var correctionOptions = CorrectionOptions()
    private var nativeExtension = false
    private var extensionRequest: OSSystemExtensionRequest?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundle = Bundle.main
        if CommandLine.arguments.contains("--menu-smoke-test") {
            print("Menu application did launch.")
        }
        nativeExtension = bundle.object(forInfoDictionaryKey: "EmbeddedCameraExtension") as? Bool ?? false
        deviceID = preferences.string(forKey: "CameraID")
        endpoint = preferences.string(forKey: "OutputEndpoint").flatMap(CameraEndpoint.init(rawValue:))
            ?? (CMIODevice.find(.eyeContact) == nil ? .obs : .eyeContact)
        correctionOptions.strength = preferences.string(forKey: "CorrectionStrength")
            .flatMap(CorrectionStrength.init(rawValue:)) ?? .standard
        correctionOptions.range = preferences.string(forKey: "CorrectionRange")
            .flatMap(CorrectionRange.init(rawValue:)) ?? .standard
        correctionOptions.protectOcclusion = preferences.object(forKey: "ProtectOcclusion") as? Bool ?? true
        correctionFlow = preferences.string(forKey: "CorrectionFlow").flatMap(CorrectionFlow.init(rawValue:)) ?? .optimized
        if let resources = bundle.resourceURL, NativeGazeFrontend.isAvailable(in: resources) {
            availableFlows.append(.nvidia)
        }
        if availableFlows.contains(.nvidia), CommandLine.arguments.contains("--native-flow") {
            correctionFlow = .nvidia
            preferences.set(correctionFlow.rawValue, forKey: "CorrectionFlow")
        } else if CommandLine.arguments.contains("--optimized-flow") {
            correctionFlow = .optimized
            preferences.set(correctionFlow.rawValue, forKey: "CorrectionFlow")
        }
        if !availableFlows.contains(correctionFlow) { correctionFlow = .optimized }
        capture = CaptureController(resources: bundle.resourceURL!) { [weak self] event in self?.accept(event) }
        capture.setCorrectionOptions(correctionOptions)
        capture.setCorrectionFlow(correctionFlow)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()
        rebuildMenu()
        if CommandLine.arguments.contains("--menu-smoke-test") {
            precondition(menu.items.first?.action == #selector(toggleEffect))
            precondition(menu.items.first?.state == .off)
            let actions = menu.items.filter { $0.submenu == nil }.compactMap(\.action)
            precondition(actions == [#selector(toggleEffect), #selector(quitApp)])
            let modes = menu.item(withTitle: "处理流程")?.submenu?.items ?? []
            precondition(modes.count == availableFlows.count)
            precondition(modes.first(where: { $0.state == .on })?.representedObject as? String == correctionFlow.rawValue)
            precondition((menu.item(withTitle: "校正设置") != nil) == (correctionFlow == .optimized))
            print("Status item and menu initialized.")
            print("The only primary control is 视线校正, initially off.")
            print("Available correction flows: \(availableFlows.map(\.rawValue).joined(separator: ", ")).")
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
        let effect = item("视线校正", #selector(toggleEffect))
        effect.state = enabled ? .on : .off
        menu.addItem(effect)
        let summary = item(phase)
        summary.toolTip = phase
        menu.addItem(summary)
        menu.addItem(.separator())

        let flow = item("处理流程")
        let flowMenu = NSMenu()
        for choice in availableFlows {
            let row = item(choice.title, #selector(selectFlow(_:)), value: choice.rawValue)
            row.state = correctionFlow == choice ? .on : .off
            flowMenu.addItem(row)
        }
        flow.submenu = flowMenu
        menu.addItem(flow)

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
        if correctionFlow == .optimized { menu.addItem(correction) }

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

        let outputItem = item("虚拟摄像头")
        let outputs = NSMenu()
        for choice in CameraEndpoint.allCases {
            let available = CMIODevice.find(choice) != nil
            let row = item(available ? choice.rawValue : "\(choice.rawValue)（未启用）",
                           available ? #selector(selectOutput(_:)) : nil, value: choice.rawValue)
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
            settingsMenu.addItem(item("停止摄像头", #selector(stopCamera)))
        }
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = item("退出 Eye Contact", #selector(quitApp))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func refreshIcon() {
        let symbol = outputState == .running ? (enabled ? "eye.fill" : "video.fill") : "eye"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Eye Contact")
        statusItem.button?.toolTip = "Eye Contact · \(correctionFlow.title) · \(phase)"
    }

    @objc private func toggleEffect() {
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

    @objc private func stopCamera() {
        enabled = false
        stop(restarting: false)
    }

    private func stop(restarting: Bool) {
        restart = restarting
        permissionAttempt += 1
        outputState = .stopping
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
            accept(.failed("请先启用 OBS Virtual Camera 或本应用的摄像头扩展"))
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
                self.capture.start(deviceID: deviceID, endpoint: choice)
            }
        }
    }

    @objc private func selectCamera(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, id != deviceID else { return }
        deviceID = id
        preferences.set(id, forKey: "CameraID")
        restartIfNeeded()
    }

    @objc private func selectFlow(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = CorrectionFlow(rawValue: value),
              choice != correctionFlow else { return }
        correctionFlow = choice
        preferences.set(value, forKey: "CorrectionFlow")
        capture.setCorrectionFlow(choice)
        if enabled && outputState == .running { phase = "等待可校正眼区" }
        refreshIcon()
    }

    @objc private func selectStrength(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let choice = CorrectionStrength(rawValue: value) else { return }
        correctionOptions.strength = choice
        preferences.set(value, forKey: "CorrectionStrength")
        capture.setCorrectionOptions(correctionOptions)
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
        case let .statistics(fps, corrected):
            guard outputState == .running else { return }
            let state = enabled ? (corrected ? "正在校正" : "等待可校正眼区") : "校正已关 · 输出原画面"
            phase = "\(state) · \(Int(fps.rounded())) fps"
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
