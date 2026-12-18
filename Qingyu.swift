import SwiftUI
import Observation
import AVFoundation
import Carbon.HIToolbox
import QuartzCore

struct MarkModel {
    let step: Step
    let size: CGSize
    let target: CGPoint
    let screen: CGSize
}

struct TrailSample {
    let point: CGPoint
    let time: CFTimeInterval
}

struct ClickRipple {
    enum Kind { case click, rightClick, scroll }
    let center: CGPoint
    let time: CFTimeInterval
    let kind: Kind
}

struct GlideModel {
    let screen: CGSize
    var cursor: CGPoint
    var speed: Double = 0
    var trail: [TrailSample] = []
    var ripples: [ClickRipple] = []
    var pressedUntil: CFTimeInterval = 0
    var fadeStart: CFTimeInterval?
}

@MainActor
@Observable
final class OverlayState {
    var model: MarkModel?
    var glide: GlideModel?
}

@main
@MainActor
@Observable
final class Qingyu: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = Qingyu()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    enum Prompt { case screen, control, permissionMic, confirm, resume }
    var prompt: Prompt? {
        didSet {
            if prompt != nil { cancelStatusDismiss() }
            updatePermissionTimer()
        }
    }
    var status = ""
    var running = false {
        didSet { updateActivityMonitor() }
    }
    var streamingAnswer = false
    var sharing = false
    var listening = false
    var activeField = false
    var hover = false
    var bubbleHover = false
    var draft = "" {
        didSet {
            if oldValue.isEmpty && !draft.isEmpty { agent.prepare() }
        }
    }
    var level: Float = 0
    var focusID = 0
    var canSee = Desktop.canSee
    var canControl = Desktop.canControl
    var compact: Bool {
        ((running && !streamingAnswer) || (listening && !streamingAnswer && status.isEmpty)) && !activeField && draft.isEmpty && prompt == nil
    }

    @ObservationIgnored private let agent = Antigravity()
    @ObservationIgnored private let voice = Voice()
    @ObservationIgnored private let panel = FloatingPanel()
    @ObservationIgnored private let overlay = FloatingPanel(overlay: true)
    @ObservationIgnored private let overlayState = OverlayState()
    @ObservationIgnored private var screen = NSScreen.underMouse
    @ObservationIgnored private var barSize = CGSize(width: 342, height: 58)
    @ObservationIgnored private var barAnchor: [Double] = [0.5, 0]
    @ObservationIgnored private var item: NSStatusItem!
    @ObservationIgnored private var hotKey: EventHotKeyRef?
    @ObservationIgnored private var permissionTimer: Timer?
    @ObservationIgnored private var activityMonitor: Any?
    @ObservationIgnored private var lastEscape = -2.0
    @ObservationIgnored private var userActivity = 0
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored private var overlayFadeTask: Task<Void, Never>?
    @ObservationIgnored private var statusDismissTask: Task<Void, Never>?
    @ObservationIgnored private var statusDismissDelay: TimeInterval?
    @ObservationIgnored private var waitForUser: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var micPending = false
    @ObservationIgnored private var lastRequest = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        let host = NSHostingView(rootView: Bar(app: self))
        host.sizingOptions = []
        panel.contentView = host
        panel.delegate = self
        panel.title = "轻羽"

        let overlayHost = NSHostingView(rootView: MarkOverlay(state: overlayState))
        overlayHost.sizingOptions = []
        overlay.contentView = overlayHost

        voice.level = { [weak self] in self?.level = $0 }
        voice.failed = { [weak self] message in
            self?.listening = false
            self?.showTransientStatus(message, duration: 6)
        }
        voice.phrase = { [weak self] audio in
            self?.begin("请听取本次语音指令。", voiceData: audio)
        }
        setupMenu()
        setupKeys()

        let pref = UserDefaults.standard
        if let savedAnchor = pref.array(forKey: "barAnchor") as? [Double], savedAnchor.count == 2 {
            barAnchor = savedAnchor
        }
        sharing = canSee && pref.bool(forKey: "shareScreen")
        if pref.object(forKey: "shareScreen") == nil {
            explainScreen()
        }
        Desktop.warmApps()
        Desktop.warmOCR()
        show()
    }

    private func updatePermissionTimer() {
        let needsPolling = (prompt == .screen || prompt == .control)
        if needsPolling && permissionTimer == nil {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPermissions() }
            }
        } else if !needsPolling {
            permissionTimer?.invalidate()
            permissionTimer = nil
        }
    }

    private func updateActivityMonitor() {
        if running && activityMonitor == nil {
            activityMonitor = NSEvent.addGlobalMonitorForEvents(matching: [
                .leftMouseDown, .rightMouseDown, .scrollWheel, .leftMouseDragged
            ]) { [weak self] e in
                guard let self, self.panel.isVisible, self.running,
                      e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Desktop.marker else { return }
                self.userActivity += 1
            }
        } else if !running, let monitor = activityMonitor {
            NSEvent.removeMonitor(monitor)
            activityMonitor = nil
        }
    }

    private func cancelStatusDismiss() {
        statusDismissTask?.cancel()
        statusDismissTask = nil
    }

    func clearStatus() {
        cancelStatusDismiss()
        statusDismissDelay = nil
        bubbleHover = false
        status = ""
    }

    func setBubbleHover(_ hovering: Bool) {
        guard bubbleHover != hovering else { return }
        bubbleHover = hovering
        if hovering {
            cancelStatusDismiss()
        } else if !status.isEmpty, !running, prompt == nil {
            scheduleStatusDismiss(after: min(statusDismissDelay ?? 3.5, 3.0))
        }
    }

    private func showTransientStatus(_ text: String, duration: TimeInterval) {
        cancelStatusDismiss()
        status = text
        statusDismissDelay = duration
        scheduleStatusDismiss(after: duration)
    }

    private func scheduleStatusDismiss(after delay: TimeInterval) {
        cancelStatusDismiss()
        guard !status.isEmpty, !running, prompt == nil, !bubbleHover else { return }
        statusDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self,
                  !self.running, self.prompt == nil, !self.bubbleHover else { return }
            self.clearStatus()
        }
    }

    private func setupMenu() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "轻羽")
        item.button?.toolTip = "轻羽 · ⌃⌥空格"
        item.button?.action = #selector(menuClick)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func menuClick() {
        if NSApp.currentEvent?.type != .rightMouseUp { toggle(); return }
        let menu = NSMenu()
        let title = menu.addItem(withTitle: "Gemini 4 Hydrogen · Low", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(.separator())
        for (name, action) in [("显示或收起    ⌃⌥空格", #selector(toggle)),
                               ("新对话", #selector(newChat)),
                               ("屏幕录制权限", #selector(screenSettings)),
                               ("辅助功能权限", #selector(controlSettings)),
                               ("退出轻羽", #selector(quit))] {
            menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = self
        }
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func screenSettings() { Desktop.settings("ScreenCapture") }
    @objc private func controlSettings() {
        // The SDK exposes this option key as a mutable global.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        Desktop.settings("Accessibility")
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func newChat() {
        silence()
        cancelTurn(rewarm: true)
        draft = ""
        clearStatus()
        lastRequest = ""
        show()
    }

    private func setupKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { (NSApp.delegate as? Qingyu)?.toggle() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: 0x48594452, id: 1)
        let code = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id,
                                       GetApplicationEventTarget(), 0, &hotKey)
        if code != noErr { showTransientStatus("⌃⌥空格被占用，请点菜单栏的箭头图标。", duration: 8) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if e.keyCode == kVK_Space,
               e.modifierFlags.intersection([.command, .control, .option, .shift]) == [.control, .option] {
                if !e.isARepeat { self.toggle() }
                return nil
            }
            if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                if e.keyCode == kVK_ANSI_D {
                    if !e.isARepeat { self.toggleVoice() }
                    return nil
                }
                if e.keyCode == kVK_ANSI_N {
                    if !e.isARepeat { self.newChat() }
                    return nil
                }
            }
            if e.keyCode == kVK_Escape && !e.isARepeat {
                if let editor = self.panel.firstResponder as? NSTextView, editor.hasMarkedText() { return e }
                self.escape(e.timestamp)
                return nil
            }
            return e
        }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.panel.isVisible,
                  e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Desktop.marker else { return }
            if e.keyCode == kVK_Escape && !e.isARepeat {
                self.escape(e.timestamp)
            } else if self.running {
                self.userActivity += 1
            }
        }
    }

    private func escape(_ time: TimeInterval) {
        if running || listening {
            if time - lastEscape <= 1 { stop() }
            lastEscape = time
        } else if !draft.isEmpty { draft = "" }
        else if prompt != nil { dismissPrompt() }
        else if !status.isEmpty { clearStatus() }
        else { hide() }
    }

    func windowDidResignKey(_ notification: Notification) { activeField = false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        cancelStatusDismiss()
        overlayFadeTask?.cancel()
        overlayFadeTask = nil
        silence()
        turn?.cancel()
        turn = nil
        waitForUser?.resume(returning: false)
        waitForUser = nil
        agent.terminate()
    }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if running { stop() }
        hideOverlay()
        screen = .underMouse
        Desktop.invalidateCaptureCache()
        if sharing { Desktop.warmCapture(for: screen) }
        fit(barSize)
    }

    @objc func toggle() { panel.isVisible ? hide() : show() }
    private func show() {
        screen = .underMouse
        refreshPermissions()
        fit(barSize)
        focus()
        agent.prepare()
        if sharing { Desktop.warmCapture(for: screen) }
    }

    func focus() {
        panel.makeKeyAndOrderFront(nil)
        activeField = true
        focusID += 1
    }

    func hide() {
        hover = false
        if running || listening || micPending {
            silence()
            cancelTurn(rewarm: true)
        }
        if prompt == nil { clearStatus() }
        hideOverlay()
        panel.orderOut(nil)
    }

    private func showOverlay(on screen: NSScreen) {
        let frame = screen.frame
        if overlay.frame != frame {
            overlay.setFrame(frame, display: true)
        }
        overlay.orderFrontRegardless()
    }

    private func hideOverlay() {
        overlayFadeTask?.cancel()
        overlayFadeTask = nil
        overlayState.model = nil
        overlayState.glide = nil
        overlay.orderOut(nil)
    }

    func fit(_ size: CGSize) {
        barSize = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard let area = screen?.visibleFrame, area.width > 0, area.height > 0 else { return }
        // Keep the top centre of the bar fixed when a reply opens or the bar folds.
        let x = area.minX + area.width * barAnchor[0] - barSize.width / 2
        let y = area.maxY - area.height * barAnchor[1] - barSize.height - 4
        let origin = CGPoint(x: max(area.minX, min(round(x), area.maxX - barSize.width)),
                             y: max(area.minY, min(round(y), area.maxY - barSize.height)))
        let targetFrame = NSRect(origin: origin, size: barSize)
        guard panel.frame != targetFrame else { return }
        panel.setFrame(targetFrame, display: true)
        panel.invalidateShadow()
    }

    func finishDrag() {
        guard let display = panel.screen ?? screen else { return }
        if screen?.displayID != display.displayID {
            if running { userActivity += 1 }
            screen = display
            if sharing { Desktop.warmCapture(for: screen) }
        }
        let area = display.visibleFrame
        guard area.width > 0, area.height > 0 else { return }
        barAnchor = [min(1, max(0, (panel.frame.midX - area.minX) / area.width)),
                     min(1, max(0, (area.maxY - panel.frame.maxY - 4) / area.height))]
        UserDefaults.standard.set(barAnchor, forKey: "barAnchor")
        fit(barSize)
    }

    private func refreshPermissions() {
        let recording = Desktop.canSee, control = Desktop.canControl
        if recording != canSee { canSee = recording }
        if control != canControl { canControl = control }
        if !canSee && sharing { sharing = false }
    }

    var buttonTitle: String {
        switch prompt {
        case .screen: return canSee ? "共享屏幕" : "允许录屏"
        case .control: return canControl ? "继续" : "开启辅助功能"
        case .permissionMic: return "打开麦克风设置"
        case .confirm: return "确认执行"
        case .resume: return "继续"
        case nil: return ""
        }
    }

    private func explainScreen() {
        prompt = .screen
        status = "开启后，会将前台窗口所在屏幕的截图发给 Antigravity 的 Hydrogen。找不到窗口时使用轻羽所在屏幕。"
    }

    func toggleScreen() {
        if running {
            silence()
            cancelTurn(rewarm: true)
        }
        if sharing {
            sharing = false
            UserDefaults.standard.set(false, forKey: "shareScreen")
            agent.reset(rewarm: true)
            hideOverlay()
            prompt = nil
            showTransientStatus("仅文字和语音", duration: 2.5)
        } else {
            refreshPermissions()
            if canSee {
                sharing = true
                UserDefaults.standard.set(true, forKey: "shareScreen")
                Desktop.warmCapture(for: screen)
                prompt = nil
                showTransientStatus("已开启屏幕共享", duration: 2.0)
            } else {
                explainScreen()
            }
        }
    }

    func dismissPrompt() {
        if prompt == .screen { UserDefaults.standard.set(false, forKey: "shareScreen") }
        if running {
            silence()
            cancelTurn(rewarm: true)
        }
        prompt = nil
        clearStatus()
        focus()
    }

    func accept() {
        refreshPermissions()
        switch prompt {
        case .screen:
            if !canSee {
                if !CGRequestScreenCaptureAccess() { screenSettings() }
                refreshPermissions()
                guard canSee else {
                    status = "请在系统设置中允许轻羽录屏。已允许但仍未生效时，请退出并重新打开轻羽。"
                    return
                }
            }
            sharing = true
            UserDefaults.standard.set(true, forKey: "shareScreen")
            Desktop.warmCapture(for: screen)
        case .control:
            if !canControl { controlSettings(); return }
        case .permissionMic: Desktop.settings("Microphone"); return
        case .confirm, .resume: break
        case nil: return
        }
        prompt = nil
        clearStatus()
        if let wait = waitForUser {
            waitForUser = nil
            releaseFocus()
            wait.resume(returning: true)
        } else { focus() }
    }

    func toggleVoice() {
        if listening || micPending {
            silence()
            focus()
            return
        }
        guard waitForUser == nil else { return }
        micPending = true
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard micPending else { return }
            micPending = false
            guard granted else {
                prompt = .permissionMic
                status = "在系统设置里允许轻羽使用麦克风。"
                return
            }
            do {
                try voice.start()
                agent.prepare()
                if sharing { Desktop.warmCapture(for: screen) }
                listening = true
                prompt = nil
                if !running { clearStatus() }
                releaseFocus()
            } catch { showTransientStatus(error.localizedDescription, duration: 6) }
        }
    }

    private func silence() {
        micPending = false
        voice.stop()
        listening = false
    }

    private func releaseFocus() {
        activeField = false
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    private func cancelTurn(rewarm: Bool = true) {
        cancelStatusDismiss()
        statusDismissDelay = nil
        bubbleHover = false
        turn?.cancel()
        turn = nil
        waitForUser?.resume(returning: false)
        waitForUser = nil
        agent.reset(rewarm: rewarm)
        hideOverlay()
        panel.ignoresMouseEvents = false
        prompt = nil
        streamingAnswer = false
        running = false
    }

    func stop() {
        lastEscape = -2
        silence()
        cancelTurn(rewarm: true)
        showTransientStatus("已停止", duration: 2.5)
        if panel.isVisible { focus() }
    }

    private func askUser(_ kind: Prompt, _ message: String) async throws {
        if listening { silence() }
        streamingAnswer = false
        status = message
        prompt = kind
        let proceed = await withCheckedContinuation { waitForUser = $0 }
        if !proceed { throw CancellationError() }
        try Task.checkCancellation()
    }

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        begin(text, voiceData: nil)
    }

    private func begin(_ text: String, voiceData: Data?) {
        let previous = running ? lastRequest : ""
        if running { cancelTurn(rewarm: true) }
        cancelStatusDismiss()
        statusDismissDelay = nil
        bubbleHover = false
        lastRequest = voiceData == nil ? text : ""
        lastEscape = -2
        prompt = nil
        streamingAnswer = false
        running = true
        status = "正在思考"
        hideOverlay()
        releaseFocus()
        agent.prepare()
        turn = Task {
            let didAct: Bool
            do {
                let instruction = previous.isEmpty ? text : "上次未完成的任务：\(previous)\n现在用户要求：\(text)"
                didAct = try await perform(instruction, audio: voiceData)
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled { return }
                agent.reset(rewarm: true)
                streamingAnswer = false
                running = false
                turn = nil
                silence()
                showTransientStatus(error.localizedDescription, duration: 6)
                if !listening && panel.isVisible && draft.isEmpty && !activeField {
                    panel.orderFrontRegardless()
                }
                return
            }
            streamingAnswer = false
            running = false
            turn = nil
            if !status.isEmpty && prompt == nil {
                let delay: TimeInterval = didAct
                    ? min(5.5, max(3.5, 2.5 + Double(status.count) / 18.0))
                    : min(18.0, max(5.0, 3.5 + Double(status.count) / 15.0))
                statusDismissDelay = delay
                scheduleStatusDismiss(after: delay)
            }
            if !listening && panel.isVisible && draft.isEmpty && !activeField {
                panel.orderFrontRegardless()
            }
        }
    }

    private func mark(_ step: Step, point: CGPoint, on screen: NSScreen) {
        overlayFadeTask?.cancel()
        overlayFadeTask = nil
        overlayState.glide = nil
        let frame = screen.frame
        let target = CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
        let size = step.action == .circle
            ? CGSize(width: max(28, min(1000, step.w ?? 65) * frame.width / 1000),
                     height: max(24, min(1000, step.h ?? 40) * frame.height / 1000))
            : CGSize(width: 30, height: 30)
        overlayState.model = MarkModel(step: step, size: size, target: target, screen: frame.size)
        showOverlay(on: screen)
    }

    private func updateGlide(_ feedback: Desktop.PointerFeedback, on screen: NSScreen) {
        overlayFadeTask?.cancel()
        overlayFadeTask = nil
        overlayState.model = nil
        let frame = screen.frame
        func local(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
        }
        let now = CACurrentMediaTime()
        var glide: GlideModel
        if let existing = overlayState.glide, existing.screen == frame.size {
            glide = existing
        } else {
            glide = GlideModel(screen: frame.size, cursor: .zero)
        }
        glide.fadeStart = nil
        switch feedback {
        case .move(let point, let speed):
            let p = local(point)
            glide.cursor = p
            glide.speed = speed
            glide.trail.append(TrailSample(point: p, time: now))
            glide.trail.removeAll { now - $0.time > 0.24 }
            if glide.trail.count > 40 {
                glide.trail.removeFirst(glide.trail.count - 40)
            }
        case .click(let point, let right):
            let p = local(point)
            glide.cursor = p
            glide.speed = 0
            glide.pressedUntil = now + 0.085
            glide.ripples.append(ClickRipple(center: p, time: now, kind: right ? .rightClick : .click))
            glide.ripples.removeAll { now - $0.time > 0.35 }
        case .scroll(let point):
            let p = local(point)
            glide.cursor = p
            glide.speed = 0
            glide.ripples.append(ClickRipple(center: p, time: now, kind: .scroll))
            glide.ripples.removeAll { now - $0.time > 0.35 }
        }
        overlayState.glide = glide
        showOverlay(on: screen)
    }

    private func finishGlideOverlay() {
        guard var glide = overlayState.glide else {
            hideOverlay()
            return
        }
        glide.fadeStart = CACurrentMediaTime()
        glide.speed = 0
        overlayState.glide = glide
        overlayFadeTask?.cancel()
        overlayFadeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, let self else { return }
            self.overlayState.glide = nil
            if self.overlayState.model == nil {
                self.overlay.orderOut(nil)
            }
            self.overlayFadeTask = nil
        }
    }

    private func openApp(_ bundle: String, site: String? = nil) async throws {
        try Task.checkCancellation()
        let name = try await Desktop.open(bundle, site: site)
        try Task.checkCancellation()
        status = site.map { "已在 \(name) 打开 \($0)" } ?? "已打开\(name)"
    }

    private func perform(_ request: String, audio: Data?) async throws -> Bool {
        if audio == nil, let site = Desktop.chromeSite(for: request) {
            try await openApp(Desktop.chromeBundle, site: site)
            return true
        }
        if audio == nil, let bundle = await Desktop.launchTarget(for: request) {
            try await openApp(bundle)
            return true
        }
        var message = "用户请求：\(request)"
        var screenChanges = 0
        var acted = false
        var lastAction: (step: Step, preview: [UInt8], app: NSRunningApplication, screen: NSScreen, stalled: Int)?
        for index in 0..<18 {
            try Task.checkCancellation()
            let previous = lastAction
            lastAction = nil
            streamingAnswer = false
            var epoch = userActivity
            let app = NSWorkspace.shared.frontmostApplication
            status = sharing ? "正在看屏幕" : "正在思考"
            let display = sharing ? try Desktop.workScreen(for: app, fallback: screen) : nil
            let frame: ScreenFrame?
            if let display {
                frame = try await Desktop.capture(display, app: app)
            } else {
                frame = nil
            }
            try Task.checkCancellation()
            let focusLine: String
            if sharing, let summary = await Desktop.focusSummary(for: app) {
                focusLine = "\n当前焦点：\(summary)"
            } else {
                focusLine = ""
            }
            let context = sharing
                ? "附当前截图。前台应用：\(app?.localizedName ?? "")（\(app?.bundleIdentifier ?? "")）\(focusLine)"
                : "此次没有截图，屏幕共享已关闭。"
            let step = try await agent.ask(message + "\n" + context, audio: index == 0 ? audio : nil, screen: frame?.jpeg) { [weak self] partial in
                guard let self, self.running else { return }
                if !self.streamingAnswer { self.streamingAnswer = true }
                self.status = partial
            }
            try Task.checkCancellation()
            switch step.action {
            case .answer:
                status = step.label
                return acted
            case .clear:
                streamingAnswer = false
                hideOverlay()
                status = ""
                return false
            case .screen:
                streamingAnswer = false
                if sharing { throw Notice("暂时看不清目标，请把它移到当前屏幕。") }
                try await askUser(.screen, step.label)
                message = "已开启屏幕共享，请继续刚才的请求。"
                continue
            case .open:
                streamingAnswer = false
                guard let bundle = step.bundle else { throw Notice("请先手动打开这个应用。") }
                if step.needsConfirmation { try await askUser(.confirm, "确认执行「\(step.label)」？") }
                status = step.label
                try await openApp(bundle, site: step.site)
                acted = true
                if step.openOnly == true { return true }
                message = "已打开 \(bundle)。\(step.site.map { "已请求打开 \($0)。" } ?? "")请核对画面并继续。"
                try await Desktop.waitForFrontmost(bundle)
                continue
            case .wait:
                streamingAnswer = false
                status = step.label
                try await Task.sleep(for: .seconds(1))
                message = "已等候，请核对画面。"
                continue
            default:
                streamingAnswer = false
            }
            guard let display, let frame else {
                try await askUser(.screen, "需要查看当前画面才能继续。允许把当前屏幕截图发给 Antigravity 的 Hydrogen 吗？")
                message = "请按最新截图重新定位。"
                continue
            }
            if [.point, .circle, .note].contains(step.action) {
                guard app == NSWorkspace.shared.frontmostApplication else { throw Notice("前台应用已切换，请重试。") }
                let p = try await Desktop.refinedLocation(for: step, app: app, frame: frame, on: display)
                mark(step, point: p, on: display)
                status = ""
                return false
            }
            if !Desktop.canControl {
                try await askUser(.control, "允许轻羽使用辅助功能后，就能按你的指令点击和输入。授权后请切回原窗口。")
                message = "请核对当前画面后继续。"
                continue
            }
            if epoch != userActivity || app != NSWorkspace.shared.frontmostApplication || activeField {
                try await askUser(.resume, "你已接手，自动操作已暂停。")
                message = "用户刚才手动操作过，请重新核对画面后继续。"
                continue
            }
            guard let app else { throw Notice("请先切到要操作的应用。") }
            var stalled = 0
            if let previous, previous.app == app, previous.screen.displayID == display.displayID,
               step.repeats(previous.step), !frame.changed(since: previous.preview) {
                stalled = previous.stalled + 1
                if stalled >= 2 { throw Notice("已尝试两次，画面没有变化，请检查目标。") }
            }
            try Desktop.checkTarget(app)
            if step.action == .batch, let substeps = step.steps {
                if step.confirm == true {
                    try await askUser(.confirm, "确认执行「\(step.label)」？")
                    epoch = userActivity
                }
                var completed: [String] = []
                var interrupted = false
                var screenChanged = false
                for (subIndex, sub) in substeps.enumerated() {
                    try Task.checkCancellation()
                    if epoch != userActivity || app != NSWorkspace.shared.frontmostApplication || activeField {
                        try await askUser(.resume, "你已接手，自动操作已暂停。")
                        interrupted = true
                        break
                    }
                    try Desktop.checkTarget(app)
                    if sub.needsConfirmation {
                        if [.click, .doubleClick, .rightClick, .drag, .scroll].contains(sub.action) {
                            let p = try await Desktop.refinedLocation(for: sub, app: app, frame: frame, on: display)
                            mark(sub, point: p, on: display)
                        }
                        try await askUser(.confirm, "确认执行「\(sub.label)」？")
                        epoch = userActivity
                    }
                    status = sub.label
                    if sub.action == .wait {
                        try await Task.sleep(for: .milliseconds(700))
                        completed.append(sub.label)
                        continue
                    }
                    guard try await execute(sub, app: app, epoch: epoch, on: display, frame: frame) else {
                        screenChanged = true
                        break
                    }
                    acted = true
                    completed.append(sub.label)
                    if subIndex + 1 < substeps.count {
                        let nextAction = substeps[subIndex + 1].action
                        let gapMs: Int
                        switch sub.action {
                        case .click, .doubleClick, .rightClick:
                            gapMs = (nextAction == .type || nextAction == .key) ? 120 : 80
                        case .type: gapMs = 60
                        case .key: gapMs = 80
                        default: gapMs = 150
                        }
                        try await Task.sleep(for: .milliseconds(gapMs))
                    }
                }
                if interrupted {
                    let done = completed.isEmpty ? "" : "此前已完成：\(completed.joined(separator: " → "))。"
                    message = "用户刚才手动操作过，\(done)请重新核对画面后继续。"
                    continue
                }
                if screenChanged {
                    screenChanges += 1
                    if screenChanges >= 2 {
                        try await askUser(.resume, "目标窗口正在切换屏幕，请等窗口稳定后继续。")
                        screenChanges = 0
                    }
                    let done = completed.isEmpty ? "刚才的操作尚未执行。" : "此前已完成：\(completed.joined(separator: " → "))。"
                    message = "\(done)窗口位置已变化，请根据最新截图重新定位，继续原任务。"
                    continue
                }
                screenChanges = 0
                lastAction = (step, frame.preview, app, display, stalled)
                try await Task.sleep(for: .milliseconds(220))
                message = "本地已连续执行 \(completed.count) 步（\(completed.joined(separator: " → "))）。请检查最新画面，完成后回答用户。"
                continue
            }
            if step.needsConfirmation {
                if [.click, .doubleClick, .rightClick, .drag, .scroll].contains(step.action) {
                    let p = try await Desktop.refinedLocation(for: step, app: app, frame: frame, on: display)
                    mark(step, point: p, on: display)
                }
                try await askUser(.confirm, "确认执行「\(step.label)」？")
                epoch = userActivity
            }
            status = step.label
            guard try await execute(step, app: app, epoch: epoch, on: display, frame: frame) else {
                screenChanges += 1
                if screenChanges >= 2 {
                    try await askUser(.resume, "目标窗口正在切换屏幕，请等窗口稳定后继续。")
                    screenChanges = 0
                }
                message = "刚才的操作尚未执行。窗口位置已变化，请根据最新截图重新定位，继续原任务。"
                continue
            }
            acted = true
            screenChanges = 0
            lastAction = (step, frame.preview, app, display, stalled)
            let settleMs = (step.action == .type || step.action == .key) ? 90 : 220
            try await Task.sleep(for: .milliseconds(settleMs))
            message = "本地已执行 \(step.action.rawValue)（\(step.label)）。请检查最新画面，完成后回答用户。"
        }
        throw Notice("已暂停长任务。需要继续时，请告诉我。")
    }

    // A changed display invalidates the plan. Return false before posting any events so we can replan.
    private func execute(_ step: Step, app: NSRunningApplication, epoch: Int,
                         on display: NSScreen, frame: ScreenFrame?) async throws -> Bool {
        func check() throws {
            try Task.checkCancellation()
            if epoch != userActivity || activeField { throw Notice("检测到手动操作，已停止。") }
            try Desktop.checkTarget(app)
        }

        defer {
            panel.ignoresMouseEvents = false
        }
        hideOverlay()
        try check()
        let current = try Desktop.workScreen(for: app, fallback: display)
        guard current.displayID == display.displayID else { return false }
        switch step.action {
        case .type:
            guard let text = step.value else { throw Notice("缺少要输入的文字。") }
            try await Desktop.type(text, check: check)
        case .key:
            try Desktop.key(step.key ?? "")
        default:
            let p = try await Desktop.refinedLocation(for: step, app: app, frame: frame, on: display)
            try check()
            panel.ignoresMouseEvents = true
            do {
                try await Desktop.pointer(step, at: p, on: display, check: check) { feedback in
                    self.updateGlide(feedback, on: display)
                }
            } catch {
                hideOverlay()
                throw error
            }
            finishGlideOverlay()
        }
        return true
    }
}
