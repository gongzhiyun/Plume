import AppKit
import QuartzCore
import ScreenCaptureKit
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers
import Vision
import os

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    static var underMouse: NSScreen? {
        screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main ?? screens.first
    }
}

private enum AppPolicy {
    static func isPrivate(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return ["keychainaccess", "passwords", "1password", "onepassword", "bitwarden", "securityagent"]
            .contains(where: id.contains)
    }

    static func blocksLaunch(_ bundle: String) -> Bool {
        let id = bundle.lowercased()
        return id == Bundle.main.bundleIdentifier?.lowercased() || isPrivate(id) ||
            ["terminal", "iterm", "scripteditor", "ghostty", "dev.warp.", "net.kovidgoyal.kitty",
             "alacritty", "wezterm", "com.apple.automator", "com.apple.shortcuts"].contains(where: id.contains)
    }
}

struct ScreenFrame {
    let jpeg: Data
    let preview: [UInt8]
    let image: CGImage

    // A few isolated pixels can change just from the caret or the menu bar clock.
    func changed(since prior: [UInt8]) -> Bool {
        guard preview.count == prior.count else { return true }
        var changes = 0
        for i in preview.indices where abs(Int(preview[i]) - Int(prior[i])) > 12 {
            changes += 1
            if changes >= 8 { return true }
        }
        return false
    }
}

private actor ScreenCaptureCache {
    private struct Entry {
        let filter: SCContentFilter
        let width: Int
        let height: Int
    }

    private var entries: [CGDirectDisplayID: Entry] = [:]

    func invalidate() {
        entries.removeAll()
    }

    func warm(displayID: CGDirectDisplayID) async {
        guard entries[displayID] == nil else { return }
        _ = try? await entry(for: displayID, forceRefresh: false)
    }

    private func entry(for displayID: CGDirectDisplayID, forceRefresh: Bool) async throws -> Entry {
        if !forceRefresh, let cached = entries[displayID] { return cached }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let excluded = content.applications.filter {
            $0.processID == getpid() || AppPolicy.isPrivate($0.bundleIdentifier)
        }
        var matched: Entry?
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            let item = Entry(filter: filter, width: display.width, height: display.height)
            entries[display.displayID] = item
            if display.displayID == displayID { matched = item }
        }
        guard let matched else {
            throw Notice("屏幕已切换，请重新唤起轻羽。")
        }
        return matched
    }

    func capture(displayID: CGDirectDisplayID) async throws -> ScreenFrame {
        try Task.checkCancellation()
        let target = try await entry(for: displayID, forceRefresh: false)
        let image: CGImage
        do {
            image = try await grab(target)
        } catch {
            try Task.checkCancellation()
            guard CGPreflightScreenCaptureAccess(),
                  (error as? SCStreamError)?.code != .userDeclined else { throw error }
            entries.removeValue(forKey: displayID)
            let refreshed = try await entry(for: displayID, forceRefresh: true)
            image = try await grab(refreshed)
        }
        try Task.checkCancellation()

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Notice("这次没能读取画面，请再试一次。")
        }
        // Keep the original pixels for local OCR. Only resize the model's copy.
        CGImageDestinationAddImage(dest, image, [
            kCGImageDestinationImageMaxPixelSize: 1152,
            kCGImageDestinationLossyCompressionQuality: 0.78
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Notice("这次没能读取画面，请再试一次。")
        }
        let width = 160, height = 100
        var preview = [UInt8](repeating: 0, count: width * height)
        try preview.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw Notice("无法核对画面变化，已停止。")
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return ScreenFrame(jpeg: output as Data, preview: preview, image: image)
    }

    private func grab(_ target: Entry) async throws -> CGImage {
        try Task.checkCancellation()
        let config = SCStreamConfiguration()
        let scale = min(1.0, 1536.0 / Double(max(target.width, target.height)))
        config.width = max(1, Int(Double(target.width) * scale))
        config.height = max(1, Int(Double(target.height) * scale))
        config.showsCursor = true
        config.capturesAudio = false
        config.scalesToFit = true
        return try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: config)
    }
}

private actor AppIndex {
    private var stamp: [TimeInterval] = []
    private var nameToBundles: [String: Set<String>] = [:]
    private var built = false

    private func watchedFolders() -> [URL] {
        var folders = FileManager.default.urls(for: .applicationDirectory,
                                               in: [.localDomainMask, .systemDomainMask, .userDomainMask])
        for path in ["/System/Applications/Utilities", "/Applications/Utilities"] {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) { folders.append(url) }
        }
        return folders
    }

    private func currentStamp(for folders: [URL]) -> [TimeInterval] {
        folders.map { url in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            return date?.timeIntervalSinceReferenceDate ?? 0
        }
    }

    func warm() {
        rebuildIfNeeded()
    }

    func lookup(_ name: String) -> String? {
        rebuildIfNeeded()
        guard let matches = nameToBundles[name.lowercased()], matches.count == 1 else { return nil }
        return matches.first
    }

    private func rebuildIfNeeded() {
        let folders = watchedFolders()
        let nowStamp = currentStamp(for: folders)
        if built && nowStamp == stamp { return }

        let files = FileManager.default
        var appURLs: [URL] = []
        for folder in folders {
            if let urls = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                         options: .skipsHiddenFiles) {
                appURLs.append(contentsOf: urls.filter { $0.pathExtension == "app" })
            }
        }
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if files.fileExists(atPath: finder.path) { appURLs.append(finder) }

        var table: [String: Set<String>] = [:]
        for url in appURLs {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                  !AppPolicy.blocksLaunch(id),
                  bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { continue }

            var candidates: [String] = [url.deletingPathExtension().lastPathComponent]
            let display = files.displayName(atPath: url.path)
            candidates.append(display.hasSuffix(".app") ? String(display.dropLast(4)) : display)
            if let s = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String { candidates.append(s) }
            if let s = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String { candidates.append(s) }

            // Index Simplified Chinese localized names even when macOS UI language is English.
            if let loctableURL = bundle.url(forResource: "InfoPlist", withExtension: "loctable"),
               let loctable = NSDictionary(contentsOf: loctableURL) as? [String: [String: Any]] {
                for locale in ["zh_CN", "zh-Hans"] {
                    if let dict = loctable[locale] {
                        if let s = dict["CFBundleDisplayName"] as? String { candidates.append(s) }
                        if let s = dict["CFBundleName"] as? String { candidates.append(s) }
                    }
                }
            } else {
                for lproj in ["zh_CN.lproj", "zh-Hans.lproj"] {
                    let stringsURL = url.appendingPathComponent("Contents/Resources/\(lproj)/InfoPlist.strings")
                    if let dict = NSDictionary(contentsOf: stringsURL) as? [String: Any] {
                        if let s = dict["CFBundleDisplayName"] as? String { candidates.append(s) }
                        if let s = dict["CFBundleName"] as? String { candidates.append(s) }
                    }
                }
            }

            for raw in candidates {
                let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty { table[key, default: []].insert(id) }
            }
        }

        if table["设置"] == nil, table["系统设置"]?.contains("com.apple.systempreferences") == true {
            table["设置"] = ["com.apple.systempreferences"]
        }

        nameToBundles = table
        stamp = nowStamp
        built = true
    }
}

@MainActor
enum Desktop {
    static var canSee: Bool { CGPreflightScreenCaptureAccess() }
    static var canControl: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }
    static let marker: Int64 = 0x48594452
    static let chromeBundle = "com.google.Chrome"
    private static let captureCache = ScreenCaptureCache()
    private static let appIndex = AppIndex()
    private final class TimedGate<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var continuation: CheckedContinuation<T?, Never>?
        private var done = false
        private var early: T??

        func attach(_ c: CheckedContinuation<T?, Never>) {
            let immediate: T?? = lock.withLock {
                if done { return early }
                continuation = c
                return nil
            }
            if let result = immediate { c.resume(returning: result) }
        }

        func finish(_ value: T?) {
            let c: CheckedContinuation<T?, Never>? = lock.withLock {
                guard !done else { return nil }
                done = true
                if let current = continuation {
                    continuation = nil
                    return current
                }
                early = .some(value)
                return nil
            }
            c?.resume(returning: value)
        }
    }

    nonisolated private static let ocrState = OSAllocatedUnfairLock(initialState: (started: false, ready: false))

    static func settings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)!)
    }

    static func warmApps() {
        Task.detached(priority: .utility) {
            await appIndex.warm()
        }
    }

    /// Compiles and caches the Apple Vision zh-Hans/en-US model once in the background
    /// so interactive clicks never stall on first-run CoreML/ANE compilation.
    static func warmOCR() {
        let shouldStart = ocrState.withLock { state -> Bool in
            if state.started { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }
        DispatchQueue.global(qos: .utility).async {
            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
                                      bytesPerRow: 64, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let blank = ctx.makeImage() else { return }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            _ = try? VNImageRequestHandler(cgImage: blank, options: [:]).perform([request])
            ocrState.withLock { $0.ready = true }
        }
    }

    /// Runs blocking C/AX/Vision work off the cooperative pool with a hard wall-clock timeout.
    nonisolated private static func timed<T: Sendable>(
        milliseconds: Int,
        work: @escaping @Sendable () -> T?
    ) async -> T? {
        let gate = TimedGate<T>()
        let timeout = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(milliseconds))
            gate.finish(nil)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            gate.finish(work())
        }
        return await withTaskCancellationHandler {
            let val = await withCheckedContinuation { gate.attach($0) }
            timeout.cancel()
            return val
        } onCancel: {
            timeout.cancel()
            gate.finish(nil)
        }
    }

    static func warmCapture(for screen: NSScreen?) {
        guard let displayID = screen?.displayID, canSee else { return }
        Task.detached(priority: .utility) {
            await captureCache.warm(displayID: displayID)
        }
    }

    static func invalidateCaptureCache() {
        Task.detached(priority: .utility) {
            await captureCache.invalidate()
        }
    }

    static func workScreen(for app: NSRunningApplication?, fallback: NSScreen?) throws -> NSScreen {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw Notice("当前没有可用的屏幕。") }
        if screens.count > 1, let app,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] {
            for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier &&
                                         window[kCGWindowLayer as String] as? Int == 0 {
                // Chrome also publishes one-pixel helper windows and thin menu strips at layer zero.
                guard (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                      let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                      var rect = CGRect(dictionaryRepresentation: bounds),
                      rect.width >= 48, rect.height >= 48 else { continue }
                rect.origin.y = primary.frame.maxY - rect.maxY
                let areas = screens.map { screen in
                    let overlap = rect.intersection(screen.frame)
                    return (screen, overlap.width * overlap.height)
                }
                if let best = areas.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
            }
        }
        if let id = fallback?.displayID, let screen = screens.first(where: { $0.displayID == id }) { return screen }
        return primary
    }

    static func capture(_ screen: NSScreen, app: NSRunningApplication?) async throws -> (frame: ScreenFrame, focus: String?) {
        func checkPrivacy() throws {
            try Task.checkCancellation()
            guard let app, app == NSWorkspace.shared.frontmostApplication else {
                throw Notice("前台应用已切换，请重试。")
            }
            guard !IsSecureEventInputEnabled(), !AppPolicy.isPrivate(app.bundleIdentifier ?? "") else {
                throw Notice("当前是敏感窗口或安全输入状态，已暂停截屏。")
            }
            guard canSee else { throw Notice("录屏权限已关闭，请重新开启屏幕共享。") }
        }
        try checkPrivacy()
        guard let id = screen.displayID else { throw Notice("屏幕已切换，请重新唤起轻羽。") }
        async let focus = focusSummary(for: app)
        let frame = try await captureCache.capture(displayID: id)
        let summary = await focus
        try checkPrivacy()
        return (frame, summary)
    }

    static func location(x: Double?, y: Double?, on screen: NSScreen) throws -> CGPoint {
        guard let x, let y, (0...1000).contains(x), (0...1000).contains(y) else {
            throw Notice("没有找到准确的屏幕位置，已停止。")
        }
        let frame = screen.frame
        guard frame.width > 0, frame.height > 0 else { throw Notice("屏幕已切换，请重新唤起轻羽。") }
        return CGPoint(x: frame.minX + min(x * frame.width / 1000, frame.width - 1),
                       y: frame.maxY - min(y * frame.height / 1000, frame.height - 1))
    }

    nonisolated private static func axString(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success,
              let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func axRect(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    nonisolated private static func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    nonisolated private static func focusedElement(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let element = axElement(ref) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.05)
        return element
    }

    // Only check the field's role here. Its contents are not needed for dispatch.
    static func waitForInput(in app: NSRunningApplication, limit: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        let pid = app.processIdentifier
        repeat {
            try await Task.sleep(for: .milliseconds(25))
            try checkTarget(app)
            let ready = await timed(milliseconds: 50) {
                guard let element = focusedElement(pid),
                      let role = axString(element, kAXRoleAttribute) else { return false }
                return ["AXSearchField", "AXTextField", "AXTextArea", "AXComboBox"].contains(role)
                    && axString(element, kAXSubroleAttribute) != "AXSecureTextField"
            }
            if ready == true { return true }
        } while ContinuousClock.now < deadline
        return false
    }

    /// Reads only the focused UI element off-main with a hard 100ms cap so UI/capture never stalls.
    private static func focusSummary(for app: NSRunningApplication?) async -> String? {
        guard canControl, !IsSecureEventInputEnabled(), let app,
              app.processIdentifier != getpid(),
              !AppPolicy.isPrivate(app.bundleIdentifier ?? "") else { return nil }
        let pid = app.processIdentifier
        return await timed(milliseconds: 100) {
            guard let el = focusedElement(pid) else { return nil }
            let role = axString(el, kAXRoleAttribute) ?? ""
            let subrole = axString(el, kAXSubroleAttribute) ?? ""
            if subrole == "AXSecureTextField" { return "密码框（安全输入）" }

            let kind: String
            let isInput: Bool
            switch role {
            case "AXSearchField": kind = "搜索框"; isInput = true
            case "AXTextField", "AXTextArea", "AXComboBox": kind = "输入框"; isInput = true
            case "AXButton", "AXPopUpButton", "AXMenuButton": kind = "按钮"; isInput = false
            case "AXTabButton": kind = "标签页"; isInput = false
            case "AXCheckBox", "AXRadioButton": kind = "选项"; isInput = false
            default: return nil
            }

            let name = (axString(el, kAXTitleAttribute) ?? axString(el, kAXPlaceholderValueAttribute)
                        ?? axString(el, kAXDescriptionAttribute)).map { String($0.prefix(18)) }
            var detail = name.map { "\(kind)「\($0)」" } ?? kind
            if isInput {
                let textCount = axString(el, kAXValueAttribute)?.count ?? 0
                detail += textCount > 0 ? "（已有\(textCount)字）" : "（空）"
            }
            return detail
        }
    }

    /// Softly snaps a click point onto the exact pixel center of a compact native AX control (off-main, 100ms hard cap).
    private static func refineWithAX(at point: CGPoint, app: NSRunningApplication?, on screen: NSScreen) async -> CGPoint? {
        guard canControl, let app,
              let primary = NSScreen.screens.first,
              let q = try? quartz(point) else { return nil }
        let pid = app.processIdentifier
        let primaryMaxY = primary.frame.maxY
        let screenFrame = screen.frame
        return await timed(milliseconds: 100) {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.06)
            var hitRef: AXUIElement?
            guard AXUIElementCopyElementAtPosition(appEl, Float(q.x), Float(q.y), &hitRef) == .success,
                  var el = hitRef else { return nil }
            AXUIElementSetMessagingTimeout(el, 0.04)

            let clickableRoles: Set<String> = [
                "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
                "AXMenuButton", "AXMenuItem", "AXTabButton", "AXLink",
                "AXDisclosureTriangle", "AXIncrementor"
            ]
            var role = axString(el, kAXRoleAttribute) ?? ""
            if ["AXStaticText", "AXImage"].contains(role) {
                var parentRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                   let parent = axElement(parentRef) {
                    AXUIElementSetMessagingTimeout(parent, 0.04)
                    let parentRole = axString(parent, kAXRoleAttribute) ?? ""
                    if clickableRoles.contains(parentRole) {
                        el = parent
                        role = parentRole
                    }
                }
            }
            guard clickableRoles.contains(role), let rect = axRect(el) else { return nil }
            guard (10...260).contains(rect.width), (10...80).contains(rect.height),
                  rect.insetBy(dx: -10, dy: -10).contains(q) else { return nil }
            let cx = rect.midX, cy = rect.midY
            guard hypot(cx - q.x, cy - q.y) <= 22 else { return nil }
            let snapped = CGPoint(x: cx, y: primaryMaxY - cy)
            return screenFrame.contains(snapped) ? snapped : nil
        }
    }

    /// Runs Apple Vision OCR only after background warmup completes, on a small ROI patch with a hard 200ms cap.
    private static func refineWithOCR(targetText: String, near approx: CGPoint,
                                      in image: CGImage, screenFrame: CGRect) async -> CGPoint? {
        guard ocrState.withLock({ $0.ready }) else {
            warmOCR()
            return nil
        }
        let needle = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, needle.count <= 40,
              screenFrame.width > 0, screenFrame.height > 0 else { return nil }
        let imgW = Double(image.width), imgH = Double(image.height)
        guard imgW > 0, imgH > 0 else { return nil }

        let px = ((approx.x - screenFrame.minX) / screenFrame.width) * imgW
        let py = ((screenFrame.maxY - approx.y) / screenFrame.height) * imgH
        let hw = max(120.0, imgW * 0.11)
        let hh = max(75.0, imgH * 0.11)
        let x0 = floor(max(0, px - hw))
        let y0 = floor(max(0, py - hh))
        let x1 = ceil(min(imgW, px + hw))
        let y1 = ceil(min(imgH, py + hh))
        let cropRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard cropRect.width >= 16, cropRect.height >= 16,
              let cropped = image.cropping(to: cropRect) else { return nil }

        return await timed(milliseconds: 200) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let results = request.results, !results.isEmpty else { return nil }

            var best: (point: CGPoint, exact: Bool, distance: Double)?
            for obs in results {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let text = candidate.string
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let box: CGRect
                let exact: Bool
                if trimmed.caseInsensitiveCompare(needle) == .orderedSame {
                    box = obs.boundingBox
                    exact = true
                } else if let range = text.range(of: needle, options: .caseInsensitive),
                          let subBox = try? candidate.boundingBox(for: range)?.boundingBox {
                    box = subBox
                    exact = false
                } else {
                    continue
                }
                // Vision boundingBox uses bottom-left origin in normalized [0, 1] crop coordinates.
                let fullX = cropRect.minX + Double(box.midX) * cropRect.width
                let fullY = cropRect.minY + (1.0 - Double(box.midY)) * cropRect.height
                let appKitPt = CGPoint(
                    x: screenFrame.minX + (fullX / imgW) * screenFrame.width,
                    y: screenFrame.maxY - (fullY / imgH) * screenFrame.height
                )
                guard screenFrame.contains(appKitPt) else { continue }
                let dist = hypot(appKitPt.x - approx.x, appKitPt.y - approx.y)
                guard dist <= 140 else { continue }
                if let current = best {
                    if (exact && !current.exact) || (exact == current.exact && dist < current.distance) {
                        best = (appKitPt, exact, dist)
                    }
                } else {
                    best = (appKitPt, exact, dist)
                }
            }
            return best?.point
        }
    }

    static func refinedLocation(for step: Step, app: NSRunningApplication?,
                                frame: ScreenFrame?, on screen: NSScreen) async throws -> CGPoint {
        let base = try location(x: step.x, y: step.y, on: screen)
        let clicking = [.click, .doubleClick, .rightClick].contains(step.action)
        guard clicking || step.action == .point || step.action == .circle else { return base }
        // Look up the fallback in parallel. A matching label still takes priority.
        async let snapped = clicking ? refineWithAX(at: base, app: app, on: screen) : nil
        if let targetText = step.targetText, !targetText.isEmpty, let image = frame?.image,
           let ocrPoint = await refineWithOCR(targetText: targetText, near: base, in: image, screenFrame: screen.frame) {
            return ocrPoint
        }
        return await snapped ?? base
    }

    // AppKit positions are bottom-up. Quartz events use the top of the main display.
    static func quartz(_ p: CGPoint) throws -> CGPoint {
        guard let primary = NSScreen.screens.first else { throw Notice("当前没有可用的屏幕。") }
        return CGPoint(x: p.x, y: primary.frame.maxY - p.y)
    }

    static func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cgSessionEventTap)
    }

    enum PointerFeedback {
        case move(CGPoint, speed: Double)
        case click(CGPoint, right: Bool)
        case scroll(CGPoint)
    }

    private static let eventError = Notice("无法创建输入事件，请检查设备控制权限。")

    private static func mouseEvent(_ kind: CGEventType, at position: CGPoint,
                                   right: Bool = false, count: Int64 = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: position,
                                  mouseButton: right ? .right : .left) else { throw eventError }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        return event
    }

    private final class DisplayTicks: NSObject {
        let frames = AsyncStream<CFTimeInterval>.makeStream(bufferingPolicy: .bufferingNewest(1))

        @objc func tick(_ link: CADisplayLink) {
            frames.continuation.yield(link.targetTimestamp)
        }
    }

    // Sample one ease-in/out curve for travel, dragging and scrolling. Cap the
    // time advanced by a late frame so a busy main thread cannot cause a jump.
    private static func animate(on screen: NSScreen, duration: TimeInterval,
                                check: () throws -> Void,
                                update: (Double, Double) throws -> Void) async throws {
        let ticks = DisplayTicks()
        let link = screen.displayLink(target: ticks, selector: #selector(DisplayTicks.tick(_:)))
        let fps = Float(screen.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
        let maxDelta = max(screen.minimumRefreshInterval, 1.0 / 60)
        var previous = CACurrentMediaTime()
        var elapsed = 0.0
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        for await timestamp in ticks.frames.stream {
            try check()
            elapsed += min(maxDelta, max(0, timestamp - previous))
            previous = timestamp
            let t = min(1, elapsed / duration)
            try update(t * t * (3 - 2 * t), 4 * t * (1 - t))
            if t == 1 { return }
        }
        throw CancellationError()
    }

    private static func glide(to target: CGPoint, on screen: NSScreen,
                              check: () throws -> Void,
                              onFeedback: (PointerFeedback) -> Void) async throws {
        let origin = NSEvent.mouseLocation
        let dx = target.x - origin.x
        let dy = target.y - origin.y
        let dist = hypot(dx, dy)
        guard dist >= 6 else {
            post(try mouseEvent(.mouseMoved, at: try quartz(target)))
            onFeedback(.move(target, speed: 0))
            return
        }
        // Subtle organic arc perpendicular to the travel direction (gently bowed upward in AppKit coords).
        var nx = -dy / dist
        var ny = dx / dist
        if ny < 0 { nx = -nx; ny = -ny }
        let bow = min(46.0, dist * 0.11)
        let control = CGPoint(x: (origin.x + target.x) * 0.5 + nx * bow,
                              y: (origin.y + target.y) * 0.5 + ny * bow)
        let duration = min(0.17, max(0.065, 0.05 + dist / 8200))
        onFeedback(.move(origin, speed: 0))
        try await animate(on: screen, duration: duration, check: check) { u, speed in
            let inv = 1.0 - u
            let pt = CGPoint(
                x: inv * inv * origin.x + 2 * inv * u * control.x + u * u * target.x,
                y: inv * inv * origin.y + 2 * inv * u * control.y + u * u * target.y
            )
            post(try mouseEvent(.mouseMoved, at: try quartz(pt)))
            onFeedback(.move(pt, speed: speed))
        }
    }

    static func pointer(_ step: Step, at point: CGPoint, on screen: NSScreen,
                        check: () throws -> Void,
                        onFeedback: (PointerFeedback) -> Void = { _ in }) async throws {
        let right = step.action == .rightClick
        switch step.action {
        case .scroll:
            guard let dy = step.dy, abs(dy) <= 1800, abs(dy) >= 1 else { throw Notice("滚动距离无效。") }
            try await glide(to: point, on: screen, check: check, onFeedback: onFeedback)
            try check()
            let start = try quartz(point)
            onFeedback(.scroll(point))
            let total = Int32(-dy)
            var sent: Int32 = 0
            let duration = min(0.20, 0.055 + abs(dy) / 7400)
            try await animate(on: screen, duration: duration, check: check) { progress, _ in
                // Round cumulative displacement so subpixel deltas never get lost.
                let position = Int32((Double(total) * progress).rounded())
                guard position != sent else { return }
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: position - sent, wheel2: 0, wheel3: 0) else { throw eventError }
                event.location = start
                post(event)
                sent = position
            }
        case .drag:
            let endPoint = try location(x: step.x2, y: step.y2, on: screen)
            try await glide(to: point, on: screen, check: check, onFeedback: onFeedback)
            try check()
            let start = try quartz(point)
            let up = try mouseEvent(.leftMouseUp, at: start)
            onFeedback(.click(point, right: false))
            post(try mouseEvent(.leftMouseDown, at: start))
            defer { post(up) }
            let dragDist = hypot(endPoint.x - point.x, endPoint.y - point.y)
            let duration = min(0.27, max(0.12, 0.09 + dragDist / 5600))
            try await animate(on: screen, duration: duration, check: check) { u, speed in
                let pt = CGPoint(x: point.x + u * (endPoint.x - point.x),
                                 y: point.y + u * (endPoint.y - point.y))
                let q = try quartz(pt)
                post(try mouseEvent(.leftMouseDragged, at: q))
                up.location = q
                onFeedback(.move(pt, speed: speed))
            }
            onFeedback(.click(endPoint, right: false))
        case .rightClick, .click, .doubleClick:
            try await glide(to: point, on: screen, check: check, onFeedback: onFeedback)
            try check()
            let start = try quartz(point)
            let count: Int64 = step.action == .doubleClick ? 2 : 1
            for index in 1...count {
                if index > 1 {
                    try await Task.sleep(for: .milliseconds(65))
                    try check()
                }
                onFeedback(.click(point, right: right))
                let down = try mouseEvent(right ? .rightMouseDown : .leftMouseDown, at: start, right: right, count: index)
                let up = try mouseEvent(right ? .rightMouseUp : .leftMouseUp, at: start, right: right, count: index)
                post(down)
                post(up)
            }
        default: break
        }
    }

    static let shortcuts: [String: (CGKeyCode, CGEventFlags)] = [
        "cmd+a": (0, .maskCommand), "cmd+s": (1, .maskCommand), "cmd+f": (3, .maskCommand),
        "cmd+z": (6, .maskCommand), "cmd+shift+z": (6, [.maskCommand, .maskShift]),
        "cmd+x": (7, .maskCommand), "cmd+c": (8, .maskCommand), "cmd+v": (9, .maskCommand),
        "cmd+w": (13, .maskCommand), "cmd+t": (17, .maskCommand), "cmd+n": (45, .maskCommand),
        "cmd+l": (37, .maskCommand), "cmd++": (24, .maskCommand), "cmd+-": (27, .maskCommand),
        "cmd+0": (29, .maskCommand), "return": (36, []), "escape": (53, []),
        "tab": (48, []), "shift+tab": (48, .maskShift), "space": (49, []), "delete": (51, []),
        "left": (123, []), "right": (124, []), "up": (126, []), "down": (125, []),
        "home": (115, []), "end": (119, []), "pageup": (116, []), "pagedown": (121, [])
    ]

    private static func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [], text: [UInt16] = []) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw eventError }
        for event in [down, up] {
            event.flags = flags
            if !text.isEmpty { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            post(event)
        }
    }

    static func key(_ name: String) throws {
        guard let (code, flags) = shortcuts[name.lowercased()] else { throw Notice("请手动按下这个快捷键。") }
        try sendKey(code, flags: flags)
    }

    static func type(_ value: String, check: () throws -> Void) async throws {
        guard !value.isEmpty, value.utf16.count <= 8000 else { throw Notice("输入内容为空或过长。") }
        var rest = value[...]
        var buffer: [UInt16] = []
        buffer.reserveCapacity(20)
        while !rest.isEmpty {
            try check()
            buffer.removeAll(keepingCapacity: true)
            while let ch = rest.first, buffer.count + ch.utf16.count <= 20 {
                buffer.append(contentsOf: ch.utf16)
                rest.removeFirst()
            }
            guard !buffer.isEmpty else { throw Notice("这段文字里有无法模拟输入的字符。") }
            try sendKey(0, text: buffer)
            if !rest.isEmpty { try await Task.sleep(for: .milliseconds(4)) }
        }
    }

    static func checkTarget(_ app: NSRunningApplication?) throws {
        guard let app, app.processIdentifier != getpid(), app == NSWorkspace.shared.frontmostApplication else {
            throw Notice("前台应用已改变，已停止操作。")
        }
        let bundle = (app.bundleIdentifier ?? "").lowercased()
        guard canControl else { throw Notice("设备控制权限已关闭，已停止操作。") }
        if AppPolicy.blocksLaunch(bundle) || bundle == "com.apple.systempreferences" {
            throw Notice("这个应用需要你亲自操作。")
        }
        if IsSecureEventInputEnabled() { throw Notice("当前是安全输入状态，请亲自操作。") }
    }

    // Only a whole, unambiguous launch command can skip the screenshot and model round trip.
    nonisolated static func launchTarget(for request: String) async -> String? {
        guard let match = request.wholeMatch(of: #/(?:请)?(?:帮我)?(?:打开|启动|切到|切换到)\s*(.+?)[。！!？?]?/#) else {
            return nil
        }
        let name = match.1.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return await appIndex.lookup(name)
    }

    // Only complete, unambiguous homepage requests bypass the screen-driven workflow.
    static func chromeSite(for request: String) -> String? {
        guard let match = request.wholeMatch(of: #/(?i)(?:请)?(?:帮我)?\s*(?:在|用|使用|通过)?\s*(?:(?:google\s*)?chrome(?:浏览器)?|谷歌浏览器)\s*(?:上|中|里)?\s*(?:帮我)?(?:打开|访问)\s*(?:https:\/\/)?(youtube|[a-z0-9.-]+\.[a-z]{2,})\/?[。！!？?]?/#) else { return nil }
        return String(match.1)
    }

    static func homepage(for site: String) throws -> URL {
        let host = site.lowercased() == "youtube" ? "www.youtube.com" : site.lowercased()
        guard host.wholeMatch(of: #/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}/#) != nil,
              let url = URL(string: "https://\(host)/") else {
            throw Notice("请提供网站首页域名，例如 youtube.com。")
        }
        return url
    }

    static func open(_ id: String, site: String? = nil) async throws -> String {
        guard !AppPolicy.blocksLaunch(id),
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            throw Notice("无法直接打开这个应用，请先手动打开。")
        }
        let config = NSWorkspace.OpenConfiguration()
        if let site {
            guard id == chromeBundle else { throw Notice("请指定使用 Chrome 打开网站。") }
            let destination = try homepage(for: site)
            let app = try await NSWorkspace.shared.open([destination], withApplicationAt: url, configuration: config)
            return app.localizedName ?? "Chrome"
        }
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return app.localizedName ?? id
    }

    @discardableResult
    static func waitForFrontmost(_ bundleID: String, maxMilliseconds: Int = 2500) async throws -> NSRunningApplication {
        let deadline = ContinuousClock.now + .milliseconds(maxMilliseconds)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let app = NSWorkspace.shared.frontmostApplication, app.isFinishedLaunching,
               app.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame {
                try await Task.sleep(for: .milliseconds(50))
                return app
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Notice("应用尚未切到前台，已暂停操作。")
    }
}
