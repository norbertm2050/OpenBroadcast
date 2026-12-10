import AppKit
import AVFoundation
import OSLog
import SystemExtensions

private final class CropSliderView: NSView {
    let slider: NSSlider
    private let valueLabel = NSTextField(labelWithString: "")
    private let change: (Framing) -> Void

    init(framing: Framing, change: @escaping (Framing) -> Void) {
        self.change = change
        slider = NSSlider(value: framing.areaPercent, minValue: 20, maxValue: 100, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 224, height: 76))
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.frame = NSRect(x: 16, y: 51, width: 192, height: 18)
        addSubview(valueLabel)
        slider.isContinuous = true
        slider.numberOfTickMarks = 9
        slider.tickMarkPosition = .below
        slider.allowsTickMarkValuesOnly = false
        slider.target = self
        slider.action = #selector(moved(_:))
        slider.frame = NSRect(x: 13, y: 20, width: 198, height: 30)
        slider.setAccessibilityLabel("居中裁切，保留中心面积")
        addSubview(slider)
        for (text, x) in [("20%", CGFloat(16)), ("60%", CGFloat(95)), ("100%", CGFloat(174))] {
            let note = NSTextField(labelWithString: text)
            note.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            note.textColor = .secondaryLabelColor
            note.alignment = x == 16 ? .left : (x == 174 ? .right : .center)
            note.frame = NSRect(x: x, y: 4, width: 34, height: 15)
            addSubview(note)
        }
        display(framing)
    }

    required init?(coder: NSCoder) { fatalError("Not supported") }

    private func display(_ framing: Framing) {
        valueLabel.stringValue = String(format: "保留中心面积 %.1f%%", framing.areaPercent)
        slider.setAccessibilityValueDescription(valueLabel.stringValue)
    }

    @objc private func moved(_ sender: NSSlider) {
        let choice = Framing(areaPercent: sender.doubleValue)
        display(choice)
        change(choice)
    }
}

private final class ReadbackTicket {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isActive: Bool { lock.withLock { !cancelled } }
}

// Merely enumerating devices must never change an explicit choice. Only an
// unconfigured camera may fall back automatically to the first available input.
private func resolveCamera(_ preference: String?, available: [String]) -> String? {
    if let preference { return available.contains(preference) ? preference : nil }
    return available.first
}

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
    private var correctionWarning: String?
    private var explicitlySelectedOutput = false
    private var readback: String?
    private var correctionOptions = CorrectionOptions()
    private var framing: Framing = .original
    private var captureResolution: CaptureResolution = .p720
    private var cropPreviewTimer: Timer?
    private var cropSaveTimer: Timer?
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
        explicitlySelectedOutput = preferences.string(forKey: "OutputEndpoint").flatMap(CameraEndpoint.init(rawValue:)) != nil
        if let choice = CommandLine.arguments.drop(while: { $0 != "--camera-output" }).dropFirst().first,
           let requested = CameraEndpoint(rawValue: choice) {
            endpoint = requested
            explicitlySelectedOutput = true
        }
        captureResolution = preferences.string(forKey: "CaptureResolution").flatMap(CaptureResolution.init(rawValue:)) ?? .p720
        correctionOptions.strength = preferences.string(forKey: "CorrectionStrength")
            .flatMap(CorrectionStrength.init(rawValue:)) ?? .standard
        correctionOptions.range = preferences.string(forKey: "CorrectionRange")
            .flatMap(CorrectionRange.init(rawValue:)) ?? .standard
        correctionOptions.protectOcclusion = preferences.object(forKey: "ProtectOcclusion") as? Bool ?? true
        framing = Framing(savedPercent: preferences.object(forKey: "FramingAreaPercent") as? NSNumber,
                          legacy: preferences.string(forKey: "Framing"))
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
            let resolutionMenu = menu.item(withTitle: "设备设置")?.submenu?
                .item(withTitle: "采集分辨率")?.submenu
            precondition(resolutionMenu?.items.compactMap { $0.representedObject as? String }
                         == CaptureResolution.allCases.map(\.rawValue))
            precondition(resolutionMenu?.items.filter { $0.state == .on }.count == 1)
            precondition(menu.item(withTitle: "复制运行诊断")?.action == #selector(copyDiagnostics))
            precondition(["eye", "eye.fill", "eye.slash"].allSatisfy {
                NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil
            })
            // Exercise the real NSMenu layout, including long runtime and readback strings.
            precondition(resolveCamera("detached", available: ["other"]) == nil)
            precondition(resolveCamera("chosen", available: ["other","chosen"]) == "chosen")
            precondition(resolveCamera(nil, available: ["other"]) == "other")
            let savedDevice = deviceID
            deviceID = "test-unavailable-camera"
            rebuildMenu()
            precondition(deviceID == "test-unavailable-camera")
            deviceID = savedDevice
            let previousRead = ReadbackTicket()
            activeReadback = previousRead
            invalidateReadback()
            let nextRead = ReadbackTicket()
            activeReadback = nextRead
            precondition(!previousRead.isActive && activeReadback !== previousRead && nextRead.isActive)
            invalidateReadback()
            let idleWidth = menu.size.width
            let savedPhase = phase
            phase = String(repeating: "虚拟摄像头出现错误 Camera unavailable: ", count: 12)
            readback = "OBS Virtual Camera received 149 frames at 1280x720 in 5.00 s (29.8 fps)."
            outputState = .running
            rebuildMenu()
            let runningWidth = menu.size.width
            precondition(runningWidth <= 250 && idleWidth <= 250)
            precondition(menu.item(withTitle: "查看读回结果…")?.toolTip == readback)
            precondition(menu.items.contains { $0.toolTip == phase })
            guard let crop = menu.item(withTitle: "设备设置")?.submenu?.item(withTitle: "居中裁切")?
                .submenu?.items.first?.view as? CropSliderView else { preconditionFailure("Missing crop control") }
            precondition(crop.slider.isContinuous && !crop.slider.allowsTickMarkValuesOnly)
            precondition(crop.slider.minValue == 20 && crop.slider.maxValue == 100)
            precondition(Framing(savedPercent: nil, legacy: "double").areaPercent == 25)
            precondition(abs(Framing(savedPercent: nil, legacy: "closer").zoom - 1.5) < 0.0001)
            precondition(Framing(areaPercent: .nan) == .original)
            precondition(Framing(areaPercent: -5).areaPercent == 20)
            let savedFraming = framing
            crop.slider.doubleValue = 57.4
            precondition(crop.slider.sendAction(crop.slider.action!, to: crop.slider.target))
            precondition(abs(framing.areaPercent - 57.4) < 0.0001)
            precondition(abs(1 / (framing.zoom * framing.zoom) - 0.574) < 0.0001)
            // This self-test must not change the user's saved crop or camera configuration.
            cropPreviewTimer?.invalidate(); cropPreviewTimer = nil
            cropSaveTimer?.invalidate(); cropSaveTimer = nil
            framing = savedFraming; outputState = .idle; phase = savedPhase; readback = nil
            print("Native menu width: idle \(idleWidth) pt, long status/readback \(runningWidth) pt; crop 57.4% OK.")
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

    // Native menu width follows the longest title, including errors supplied by
    // devices/frameworks. Bound by measured points, not a character count.
    private func compactItem(_ title: String, _ action: Selector? = nil, value: String? = nil) -> NSMenuItem {
        let single = title.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        let chars = Array(single.prefix(256))
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        let limit: CGFloat = 156
        let full = String(chars)
        let displayed: String
        if chars.count == 256 || width(full) > limit {
            var low = 0, high = chars.count
            while low < high {
                let i = (low + high + 1) / 2
                if width(String(chars.prefix(i)) + "…") <= limit { low = i } else { high = i - 1 }
            }
            displayed = String(chars.prefix(low)) + "…"
        } else {
            displayed = full
        }
        let result = item(displayed, action, value: value)
        if displayed != title { result.toolTip = title }
        return result
    }

    private func rebuildMenu() {
        let devices = CMIODevice.devices()
        let cameras = CaptureController.cameras(among: devices)
        menu.removeAllItems()
        menu.addItem(item("Eye Contact \(version)"))
        menu.addItem(.separator())
        let effect = item("视线校正", #selector(toggleEffect))
        effect.state = enabled ? .on : .off
        menu.addItem(effect)
        let summary = compactItem(phase)
        summary.toolTip = phase + (statistics.map { "\n\($0.summary)" } ?? "")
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
        let automatic = item("自动选择", #selector(selectAutomaticCamera))
        automatic.state = deviceID == nil ? .on : .off
        cameraMenu.addItem(automatic)
        if let deviceID, !cameras.contains(where: { $0.uniqueID == deviceID }) {
            let missing = item("已选摄像头不在线")
            missing.state = .on
            cameraMenu.addItem(missing)
        } else if cameras.isEmpty { cameraMenu.addItem(item("未找到摄像头")) }
        for camera in cameras {
            let row = compactItem(camera.localizedName, #selector(selectCamera(_:)), value: camera.uniqueID)
            row.state = camera.uniqueID == deviceID ? .on : .off
            cameraMenu.addItem(row)
        }
        cameraItem.submenu = cameraMenu
        settingsMenu.addItem(cameraItem)

        let resolutionItem = item("采集分辨率")
        let resolutions = NSMenu()
        for choice in CaptureResolution.allCases {
            let row = item(choice.title, #selector(selectResolution(_:)), value: choice.rawValue)
            row.state = captureResolution == choice ? .on : .off
            row.toolTip = "只调整采集尺寸，虚拟摄像头输出尺寸不变"
            resolutions.addItem(row)
        }
        resolutionItem.submenu = resolutions
        settingsMenu.addItem(resolutionItem)

        let framingItem = item("居中裁切")
        let framingMenu = NSMenu()
        let control = NSMenuItem()
        control.view = CropSliderView(framing: framing) { [weak self] value in self?.selectFraming(value) }
        framingMenu.addItem(control)
        framingItem.submenu = framingMenu
        settingsMenu.addItem(framingItem)

        let outputItem = item("虚拟摄像头")
        let outputs = NSMenu()
        for choice in CameraEndpoint.allCases {
            let camera = CMIODevice.find(choice, among: devices)
            let available = camera != nil
            let row = compactItem(camera?.name ?? "\(choice.rawValue)（未启用）",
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
            if let readback {
                let result = item(testingOutput ? "正在测试…" : "查看读回结果…", testingOutput ? nil : #selector(showReadback))
                result.toolTip = readback
                menu.addItem(result)
            }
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
            correctionWarning = nil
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
            + (correctionWarning.flatMap { $0 == phase ? nil : "\n\($0)" } ?? "")
            + (readback.map { "\n\($0)" } ?? "")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func testVirtualCamera() {
        guard outputState == .running, activeReadback == nil else { return }
        let ticket = ReadbackTicket()
        activeReadback = ticket
        let selected = endpoint
        let controller = capture!
        let probe = controller.latencyProbe
        let compare = !didCompareSinkDepths && selected == .obs && CommandLine.arguments.contains("--compare-sink-depths")
        if compare { didCompareSinkDepths = true }
        readback = "正在测试虚拟摄像头…"
        readbackQueue.async { [weak self] in
            guard ticket.isActive else { return }
            let result: String
            do {
                if compare {
                    result = try SelfTest.compareSinkDepths(endpoint: selected, capture: controller, isCurrent: { ticket.isActive }) { row in
                        guard ticket.isActive else { return }
                        Logger(subsystem: "local.nveye2mac.EyeContact", category: "Camera").notice("\(row, privacy: .public)")
                    }
                } else { result = try SelfTest.checkVirtualCamera(endpoint: selected, probe: probe, isCurrent: { ticket.isActive }) }
            }
            catch { result = "虚拟摄像头读回失败 · \(error.localizedDescription)" }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeReadback === ticket, ticket.isActive,
                      self.endpoint == selected, self.outputState == .running else { return }
                self.activeReadback = nil
                self.readback = result
                Logger(subsystem: "local.nveye2mac.EyeContact", category: "Camera")
                    .notice("\(result, privacy: .public)")
            }
        }
    }

    private let readbackQueue = DispatchQueue(label: "local.eyecontact.readback-test", qos: .userInitiated)
    private var activeReadback: ReadbackTicket?
    private var testingOutput: Bool { activeReadback != nil }
    private func invalidateReadback() {
        activeReadback?.cancel()
        activeReadback = nil
        readback = nil
    }

    private var didCompareSinkDepths = false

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
        correctionWarning = nil
        statistics = nil
        invalidateReadback()
        phase = restarting ? "正在切换摄像头…" : "正在停止…"
        capture.stop()
        refreshIcon()
    }

    private func start() {
        invalidateReadback()
        correctionWarning = nil
        let devices = CMIODevice.devices()
        let inputs = CaptureController.cameras(among: devices).map(\.uniqueID)
        guard let deviceID = resolveCamera(deviceID, available: inputs) else {
            accept(.failed(deviceID == nil ? "未找到可用的输入摄像头" : "已选摄像头不在线，请重新连接或选择其他输入"))
            return
        }
        if !explicitlySelectedOutput, CMIODevice.find(endpoint, among: devices) == nil, let available = CameraEndpoint.allCases.first(where: { CMIODevice.find($0, among: devices) != nil }) {
            endpoint = available
        }
        guard CMIODevice.find(endpoint, among: devices) != nil else {
            let message = explicitlySelectedOutput ? "已选虚拟摄像头不可用，请重新启用或选择其他输出" : "请先启用 Eye Contact、OBS 或 GhaustCam 的摄像头扩展"
            accept(.failed(message))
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
                self.capture.start(deviceID: deviceID, endpoint: choice, modelAssets: self.modelAssets,
                                   resolution: self.captureResolution)
            }
        }
    }

    @objc private func selectResolution(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let choice = CaptureResolution(rawValue: raw), choice != captureResolution else { return }
        captureResolution = choice
        preferences.set(raw, forKey: "CaptureResolution")
        restartIfNeeded()
    }

    @objc private func selectAutomaticCamera() {
        guard deviceID != nil else { return }
        deviceID = nil
        preferences.removeObject(forKey: "CameraID")
        restartIfNeeded()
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

    private func selectFraming(_ choice: Framing) {
        guard framing != choice else { return }
        framing = choice
        // Preview the latest position at most once per video frame. There is
        // no polling timer when idle; the final trailing position is applied.
        if cropPreviewTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.cropPreviewTimer = nil
                self.capture.setFraming(self.framing)
            }
            cropPreviewTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        cropSaveTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
            self?.persistCrop()
        }
        cropSaveTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func persistCrop() {
        guard let timer = cropSaveTimer else { return }
        timer.invalidate()
        cropSaveTimer = nil
        preferences.set(framing.areaPercent, forKey: "FramingAreaPercent")
    }

    @objc private func showReadback() {
        guard let readback else { return }
        let alert = NSAlert()
        alert.messageText = "虚拟摄像头读回结果"
        alert.informativeText = readback
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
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
        explicitlySelectedOutput = true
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
            phase = correctionWarning ?? (enabled ? "等待可校正眼区" : "校正已关 · 输出原画面")
            if CommandLine.arguments.contains("--check-live-output") { testVirtualCamera() }
        case .recovering:
            guard outputState == .running || outputState == .starting else { return }
            invalidateReadback()
            correctionWarning = nil
            outputState = .starting
            statistics = nil
            phase = "正在重新连接摄像头…"
        case let .correctionUnavailable(message):
            guard outputState == .running || outputState == .starting else { return }
            enabled = false
            correctionWarning = "校正暂不可用，输出原画面 · " + message
            phase = correctionWarning!
        case let .statistics(stats):
            guard outputState == .running else { return }
            statistics = stats
            let state = enabled ? (stats.corrected ? "正在校正" : "等待可校正眼区") : "输出原画面"
            phase = stats.outputStalled ? "虚拟摄像头未接收" : (correctionWarning ?? "\(state) · \(Int(stats.outputFPS.rounded())) fps")
        case .stopped:
            correctionWarning = nil
            invalidateReadback()
            outputState = .idle
            phase = "摄像头未启动"
            if restart {
                restart = false
                start()
            }
        case let .failed(message):
            guard outputState != .stopping else { return }
            correctionWarning = nil
            invalidateReadback()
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
            explicitlySelectedOutput = true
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
    func applicationWillTerminate(_ notification: Notification) {
        cropPreviewTimer?.invalidate()
        persistCrop()
        capture?.shutdown()
    }
}
