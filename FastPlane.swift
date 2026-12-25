import AppKit
import ApplicationServices
import AudioToolbox
import Carbon.HIToolbox
import CoreAudio
import Foundation
import os

/// L0 deterministic zero-LLM control plane (5–30ms).
/// Handles macOS native hardware/appearance/window controls, System Settings deep links,
/// site-specific search URL templates, full-Mac AXMenuBar fuzzy press, and browser AppleEvents.
@MainActor
enum FastPlane {
    // MARK: - System Settings Deep Links

    private static let settingsPanes: [(keywords: [String], url: String, title: String)] = [
        (["无线局域网", "wi-fi", "wifi", "无线网"], "x-apple.systempreferences:com.apple.Wi-Fi-Settings.extension", "Wi-Fi 设置"),
        (["蓝牙", "bluetooth"], "x-apple.systempreferences:com.apple.BluetoothSettings", "蓝牙设置"),
        (["网络", "network"], "x-apple.systempreferences:com.apple.Network", "网络设置"),
        (["通知", "notifications"], "x-apple.systempreferences:com.apple.preference.notifications", "通知设置"),
        (["声音", "音效", "音频", "sound"], "x-apple.systempreferences:com.apple.Sound-Settings.extension", "声音设置"),
        (["专注模式", "勿扰模式", "focus"], "x-apple.systempreferences:com.apple.Focus-Settings.extension", "专注模式"),
        (["屏幕使用时间", "screen time"], "x-apple.systempreferences:com.apple.Screen-Time-Settings.extension", "屏幕使用时间"),
        (["软件更新", "系统更新", "software update"], "x-apple.systempreferences:com.apple.Software-Update-Settings.extension", "软件更新"),
        (["存储空间", "储存空间", "storage"], "x-apple.systempreferences:com.apple.settings.Storage", "存储空间"),
        (["隔空投送", "airdrop", "接力", "handoff"], "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension", "隔空投送与接力"),
        (["登录项", "开机启动", "login items"], "x-apple.systempreferences:com.apple.LoginItems-Settings.extension", "登录项"),
        (["语言与地区", "语言设置", "language"], "x-apple.systempreferences:com.apple.Localization-Settings.extension", "语言与地区"),
        (["日期与时间", "时间设置", "date"], "x-apple.systempreferences:com.apple.Date-Time-Settings.extension", "日期与时间"),
        (["通用", "general"], "x-apple.systempreferences:com.apple.systempreferences.GeneralSettings", "通用设置"),
        (["外观", "appearance"], "x-apple.systempreferences:com.apple.Appearance-Settings.extension", "外观设置"),
        (["显示器", "屏幕分辨率", "显示设置", "displays"], "x-apple.systempreferences:com.apple.Displays-Settings.extension", "显示器设置"),
        (["壁纸", "墙纸", "wallpaper"], "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension", "壁纸设置"),
        (["桌面与程序坞", "程序坞", "dock"], "x-apple.systempreferences:com.apple.Desktop-Settings.extension", "桌面与程序坞"),
        (["电池", "省电", "battery"], "x-apple.systempreferences:com.apple.Battery", "电池设置"),
        (["锁定屏幕", "锁屏", "lock screen"], "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension", "锁定屏幕"),
        (["触控 id", "触控id", "touch id", "指纹"], "x-apple.systempreferences:com.apple.Touch-ID-Settings.extension", "触控 ID 与密码"),
        (["定位服务", "位置服务", "定位权限", "location"], "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices", "定位服务"),
        (["屏幕录制", "录屏权限", "screen recording"], "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture", "屏幕录制权限"),
        (["辅助功能权限"], "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility", "辅助功能权限"),
        (["辅助功能", "accessibility"], "x-apple.systempreferences:com.apple.Accessibility", "辅助功能"),
        (["麦克风权限", "麦克风设置"], "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone", "麦克风权限"),
        (["相机权限", "摄像头权限"], "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera", "相机权限"),
        (["完全磁盘访问", "磁盘权限"], "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles", "完全磁盘访问权限"),
        (["隐私与安全性", "隐私设置", "安全性与隐私", "privacy"], "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension", "隐私与安全性"),
        (["键盘", "输入法", "keyboard"], "x-apple.systempreferences:com.apple.Keyboard-Settings.extension", "键盘设置"),
        (["触控板", "trackpad"], "x-apple.systempreferences:com.apple.Trackpad-Settings.extension", "触控板设置"),
        (["鼠标", "mouse"], "x-apple.systempreferences:com.apple.Mouse-Settings.extension", "鼠标设置"),
        (["打印机", "扫描仪", "printers"], "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension", "打印机与扫描仪")
    ]

    /// Finds a direct System Settings deep link if the user explicitly asks to open a settings pane.
    static func systemSettingsDeepLink(for request: String) -> (url: URL, title: String)? {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.wholeMatch(of: #/(?i)(?:请)?(?:帮我)?(?:打开|进入|跳到|前往|查看)\s*(?:系统设置(?:里|中)?的?)?\s*(.+?)(?:设置|页面|面板)?[。！!？?]?/#) else {
            return nil
        }
        let target = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        for pane in settingsPanes {
            if pane.keywords.contains(where: { target == $0 || trimmed.lowercased().contains($0) && target.count <= $0.count + 4 }) {
                if let url = URL(string: pane.url) { return (url, pane.title) }
            }
        }
        return nil
    }

    // MARK: - Site Search URL Templates

    private static let searchSites: [(names: [String], display: String, template: String)] = [
        (["b站", "哔哩哔哩", "bilibili"], "B 站", "https://search.bilibili.com/all?keyword=%@"),
        (["youtube", "油管"], "YouTube", "https://www.youtube.com/results?search_query=%@"),
        (["github"], "GitHub", "https://github.com/search?q=%@"),
        (["google", "谷歌"], "Google", "https://www.google.com/search?q=%@"),
        (["百度", "baidu"], "百度", "https://www.baidu.com/s?wd=%@"),
        (["知乎", "zhihu"], "知乎", "https://www.zhihu.com/search?type=content&q=%@"),
        (["小红书", "xiaohongshu"], "小红书", "https://www.xiaohongshu.com/search_result?keyword=%@"),
        (["豆瓣", "douban"], "豆瓣", "https://www.douban.com/search?q=%@"),
        (["淘宝", "taobao"], "淘宝", "https://s.taobao.com/search?q=%@"),
        (["京东", "jd"], "京东", "https://search.jd.com/Search?keyword=%@"),
        (["维基百科", "wikipedia", "wiki"], "Wikipedia", "https://zh.wikipedia.org/w/index.php?search=%@"),
        (["微博", "weibo"], "微博", "https://s.weibo.com/weibo?q=%@"),
        (["抖音", "douyin"], "抖音", "https://www.douyin.com/search/%@"),
        (["x", "twitter", "推特"], "X", "https://x.com/search?q=%@")
    ]

    private static func trySiteSearch(_ request: String) async throws -> String? {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        // Skip multi-step compound requests (e.g. "在 B 站搜周杰伦并播放第一个") so L1/L2/L3 handle the follow-up.
        if trimmed.contains(#/(?:然后|并且|接着|并(?:播放|打开|点击|下载|保存|点赞|关注|发给)|打开第|点第|播放第)/#) {
            return nil
        }
        guard let match = trimmed.wholeMatch(of: #/(?i)(?:请)?(?:帮我)?(?:在|用|上|去)\s*(b站|哔哩哔哩|bilibili|youtube|油管|github|google|谷歌|百度|baidu|知乎|zhihu|小红书|xiaohongshu|豆瓣|douban|淘宝|taobao|京东|jd|维基百科|wikipedia|wiki|微博|weibo|抖音|douyin|twitter|推特|x)\s*(?:上|里|中)?\s*(?:搜(?:索|一下)?|查(?:找|一下)?|找(?:一下)?)\s*(.+?)[。！!？?]?/#) else {
            return nil
        }
        let siteRaw = String(match.1).lowercased()
        let query = String(match.2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 120,
              let entry = searchSites.first(where: { $0.names.contains(siteRaw) }),
              let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: String(format: entry.template, encoded)) else {
            return nil
        }
        let config = NSWorkspace.OpenConfiguration()
        _ = try await NSWorkspace.shared.open(url, configuration: config)
        return "已在\(entry.display)搜索「\(query)」"
    }

    // MARK: - CoreAudio Native Volume & Mute (< 1ms)

    nonisolated private static func defaultOutputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    nonisolated private static func setMute(_ muted: Bool) -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(dev, &addr) else { return false }
        var val: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &val) == noErr
    }

    nonisolated private static func getVolume() -> Float32? {
        guard let dev = defaultOutputDevice() else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &vol) == noErr else { return nil }
        return vol
    }

    nonisolated private static func setVolume(_ target: Float32) -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var clamped = max(0, min(1, target))
        let size = UInt32(MemoryLayout<Float32>.size)
        if clamped > 0 { _ = setMute(false) }
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &clamped) == noErr
    }

    private static func tryAudioControl(_ trimmed: String) -> String? {
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:静音|关闭声音|关掉声音|声音关掉|调成静音)[。！!]?/#) != nil {
            if setMute(true) { return "已静音" }
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:取消静音|解除静音|打开声音|恢复声音)[。！!]?/#) != nil {
            if setMute(false) { return "已取消静音" }
        }
        if let m = trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:音量|声音)(?:调到|设为|调成|设置为)\s*(\d{1,3})\s*%?[。！!]?/#),
           let pct = Int(m.1), (0...100).contains(pct) {
            if setVolume(Float32(pct) / 100.0) { return "已将音量设为 \(pct)%" }
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:音量|声音)(?:调大|放大|增大|提高|大一点|高一点|加一点|调高)[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?(?:调大|调高)(?:一点)?(?:音量|声音)[。！!]?/#) != nil {
            if let cur = getVolume() {
                let next = min(1.0, cur + 0.12)
                if setVolume(next) { return "音量已调至 \(Int((next * 100).rounded()))%" }
            }
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:音量|声音)(?:调小|减小|降低|小一点|低一点|减一点|调低)[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?(?:调小|调低)(?:一点)?(?:音量|声音)[。！!]?/#) != nil {
            if let cur = getVolume() {
                let next = max(0.0, cur - 0.12)
                if setVolume(next) { return "音量已调至 \(Int((next * 100).rounded()))%" }
            }
        }
        return nil
    }

    // MARK: - Media Keys (< 2ms)

    private static func postMediaKey(_ keyType: Int) {
        for flag in [0x0A, 0x0B] {
            let data1 = (keyType << 16) | (flag << 8)
            if let ev = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flag << 8)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1
            )?.cgEvent {
                Desktop.post(ev)
            }
        }
    }

    private static func tryMediaControl(_ trimmed: String) -> String? {
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:暂停|暂停播放|暂停音乐|继续播放|播放音乐|播放\/暂停)[。！!]?/#) != nil {
            postMediaKey(16) // NX_KEYTYPE_PLAY
            return "已切换播放/暂停"
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:下一首|下一曲|切歌|切下一首)[。！!]?/#) != nil {
            postMediaKey(17) // NX_KEYTYPE_NEXT
            return "已切至下一首"
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:上一首|上一曲|切上一首)[。！!]?/#) != nil {
            postMediaKey(18) // NX_KEYTYPE_PREVIOUS
            return "已切至上一首"
        }
        return nil
    }

    // MARK: - Dark Mode Toggle (~15ms via native AppleEvents)

    private static func runAppleScript(_ source: String, timeoutMs: Int = 600) async -> String? {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            func finish(_ val: String?) {
                let shouldResume = done.withLock { finished -> Bool in
                    if finished { return false }
                    finished = true
                    return true
                }
                if shouldResume { continuation.resume(returning: val) }
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                finish(nil)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var err: NSDictionary?
                let script = NSAppleScript(source: source)
                let res = script?.executeAndReturnError(&err)
                if err != nil {
                    finish(nil)
                } else {
                    finish(res?.stringValue ?? "")
                }
            }
        }
    }

    private static func tryAppearanceControl(_ trimmed: String) async -> String? {
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:打开|开启|启用|切到|切换到)(?:深色|暗黑|夜间)模式[。！!]?/#) != nil {
            if await runAppleScript(#"tell application "System Events" to tell appearance preferences to set dark mode to true"#) != nil {
                return "已开启深色模式"
            }
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:关闭|退出|取消)(?:深色|暗黑|夜间)模式[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?(?:切回|切换到|打开|开启)(?:浅色|亮色|日间)模式[。！!]?/#) != nil {
            if await runAppleScript(#"tell application "System Events" to tell appearance preferences to set dark mode to false"#) != nil {
                return "已切换至浅色模式"
            }
        }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?切换(?:深色|暗黑|浅色|外观)模式[。！!]?/#) != nil {
            if await runAppleScript(#"tell application "System Events" to tell appearance preferences to set dark mode to not dark mode"#) != nil {
                return "已切换深浅外观"
            }
        }
        return nil
    }

    // MARK: - Native AX Window Tiling (~3ms)

    private enum WindowTile { case left, right, top, bottom, maximize, center, nextScreen, minimize }

    private static func parseWindowTile(_ trimmed: String) -> WindowTile? {
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:放|移到|靠|贴)?(?:左半屏|左边|左侧|左半边)[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?左半屏[。！!]?/#) != nil { return .left }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:放|移到|靠|贴)?(?:右半屏|右边|右侧|右半边)[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?右半屏[。！!]?/#) != nil { return .right }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:放|移到|靠)?(?:上半屏|上边)[。！!]?/#) != nil { return .top }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:放|移到|靠)?(?:下半屏|下边)[。！!]?/#) != nil { return .bottom }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:最大化|铺满(?:屏幕)?|全屏铺满)[。！!]?/#) != nil
            || trimmed.wholeMatch(of: #/请?(?:帮我)?最大化窗口[。！!]?/#) != nil { return .maximize }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口居中[。！!]?/#) != nil { return .center }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?(?:把)?(?:当前)?窗口(?:移到|放到|换到)(?:另一个屏幕|副屏|下一块屏)[。！!]?/#) != nil { return .nextScreen }
        if trimmed.wholeMatch(of: #/请?(?:帮我)?最小化(?:当前)?窗口[。！!]?/#) != nil { return .minimize }
        return nil
    }

    private static func tryWindowControl(_ trimmed: String, app: NSRunningApplication?, fallbackScreen: NSScreen?) throws -> String? {
        guard let tile = parseWindowTile(trimmed), let app, Desktop.canControl else { return nil }
        try Desktop.checkTarget(app)
        if tile == .minimize {
            try Desktop.key("cmd+m")
            return "已最小化窗口"
        }
        guard let primary = NSScreen.screens.first else { return nil }
        let currentScreen = (try? Desktop.workScreen(for: app, fallback: fallbackScreen)) ?? primary
        let targetScreen: NSScreen
        if tile == .nextScreen {
            let screens = NSScreen.screens
            guard screens.count > 1,
                  let idx = screens.firstIndex(where: { $0.displayID == currentScreen.displayID }) else {
                return "当前只有一块屏幕"
            }
            targetScreen = screens[(idx + 1) % screens.count]
        } else {
            targetScreen = currentScreen
        }

        let vis = targetScreen.visibleFrame
        let qOriginY = primary.frame.maxY - vis.maxY
        let targetRect: CGRect
        let statusText: String
        switch tile {
        case .left:
            targetRect = CGRect(x: vis.minX, y: qOriginY, width: floor(vis.width / 2), height: vis.height)
            statusText = "已将窗口靠左分屏"
        case .right:
            let half = floor(vis.width / 2)
            targetRect = CGRect(x: vis.minX + half, y: qOriginY, width: vis.width - half, height: vis.height)
            statusText = "已将窗口靠右分屏"
        case .top:
            targetRect = CGRect(x: vis.minX, y: qOriginY, width: vis.width, height: floor(vis.height / 2))
            statusText = "已将窗口置于上半屏"
        case .bottom:
            let half = floor(vis.height / 2)
            targetRect = CGRect(x: vis.minX, y: qOriginY + half, width: vis.width, height: vis.height - half)
            statusText = "已将窗口置于下半屏"
        case .maximize:
            targetRect = CGRect(x: vis.minX, y: qOriginY, width: vis.width, height: vis.height)
            statusText = "已铺满屏幕"
        case .center:
            let w = min(vis.width * 0.72, 1180)
            let h = min(vis.height * 0.78, 820)
            targetRect = CGRect(x: vis.minX + (vis.width - w) / 2, y: qOriginY + (vis.height - h) / 2, width: w, height: h)
            statusText = "已将窗口居中"
        case .nextScreen:
            let w = min(vis.width * 0.82, 1280)
            let h = min(vis.height * 0.84, 860)
            targetRect = CGRect(x: vis.minX + (vis.width - w) / 2, y: qOriginY + (vis.height - h) / 2, width: w, height: h)
            statusText = "已将窗口移至另一块屏幕"
        case .minimize:
            return nil
        }

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.06)
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) != .success {
            _ = AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winRef)
        }
        guard let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        let windowEl = winRef as! AXUIElement
        AXUIElementSetMessagingTimeout(windowEl, 0.05)

        var pos = targetRect.origin
        var size = targetRect.size
        guard let posVal = AXValueCreate(.cgPoint, &pos),
              let sizeVal = AXValueCreate(.cgSize, &size) else { return nil }
        _ = AXUIElementSetAttributeValue(windowEl, kAXPositionAttribute as CFString, posVal)
        let sizeErr = AXUIElementSetAttributeValue(windowEl, kAXSizeAttribute as CFString, sizeVal)
        _ = AXUIElementSetAttributeValue(windowEl, kAXPositionAttribute as CFString, posVal)
        return sizeErr == .success ? statusText : nil
    }

    // MARK: - Browser AppleEvents Fast Actions (~15ms)

    private static func tryBrowserFastAction(_ trimmed: String, app: NSRunningApplication?) async -> String? {
        guard let bundle = app?.bundleIdentifier?.lowercased() else { return nil }
        let isChrome = bundle == "com.google.chrome" || bundle == "com.brave.browser" || bundle == "com.microsoft.edgemac"
        let isSafari = bundle == "com.apple.safari"
        guard isChrome || isSafari else { return nil }

        if trimmed.wholeMatch(of: #/请?(?:帮我)?复制(?:当前)?(?:网页)?(?:链接|网址|地址|url)[。！!]?/#) != nil {
            let script = isSafari
                ? #"tell application "Safari" to return URL of current tab of front window"#
                : #"tell application "Google Chrome" to return URL of active tab of front window"#
            if let url = await runAppleScript(script, timeoutMs: 300), !url.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
                return "已复制当前网址"
            }
        }
        return nil
    }

    // MARK: - Full-Mac AXMenuBar Fuzzy Index & Direct AXPress (< 5ms)

    private struct MenuEntry: @unchecked Sendable {
        let title: String
        let normalized: String
        let path: String
        let element: AXUIElement
    }

    private struct MenuCacheState {
        var pid: pid_t = 0
        var builtAt: ContinuousClock.Instant = .now
        var entries: [MenuEntry] = []
    }

    nonisolated private static let menuCache = OSAllocatedUnfairLock(initialState: MenuCacheState())

    private static let destructiveMenuKeywords = [
        "删除", "抹掉", "清空", "废纸篓", "卸载", "注销", "退出", "关机", "重启", "睡眠", "锁定屏幕",
        "付款", "支付", "购买", "转账", "delete", "erase", "empty trash", "quit", "shut down", "restart"
    ]

    nonisolated private static func normalizeMenuText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    nonisolated private static func scanMenuBar(pid: pid_t) -> [MenuEntry] {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.05)
        var barRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barRef) == .success,
              let barRef, CFGetTypeID(barRef) == AXUIElementGetTypeID() else { return [] }
        let bar = barRef as! AXUIElement
        var topRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &topRef) == .success,
              let topItems = topRef as? [AXUIElement], topItems.count > 1 else { return [] }

        let attrs: [CFString] = [
            kAXTitleAttribute as CFString,
            kAXEnabledAttribute as CFString,
            kAXChildrenAttribute as CFString
        ]
        var entries: [MenuEntry] = []
        entries.reserveCapacity(140)
        let deadline = ContinuousClock.now + .milliseconds(85)

        func walkMenu(_ menuEl: AXUIElement, prefix: String, depth: Int) {
            guard depth <= 2, entries.count < 260, ContinuousClock.now < deadline else { return }
            AXUIElementSetMessagingTimeout(menuEl, 0.025)
            var childRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menuEl, kAXChildrenAttribute as CFString, &childRef) == .success,
                  let items = childRef as? [AXUIElement] else { return }
            for item in items.prefix(48) {
                if ContinuousClock.now >= deadline || entries.count >= 260 { break }
                AXUIElementSetMessagingTimeout(item, 0.02)
                var valsRef: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, attrs as CFArray, [], &valsRef) == .success,
                      let vals = valsRef as? [AnyObject], vals.count == 3 else { continue }
                guard let title = vals[0] as? String, !title.isEmpty else { continue }
                let enabled = (vals[1] as? Bool) ?? ((vals[1] as? NSNumber)?.boolValue ?? true)
                let subChildren = vals[2] as? [AXUIElement] ?? []
                if let subMenu = subChildren.first {
                    walkMenu(subMenu, prefix: prefix.isEmpty ? title : "\(prefix) › \(title)", depth: depth + 1)
                } else if enabled {
                    let norm = normalizeMenuText(title)
                    guard norm.count >= 2 else { continue }
                    entries.append(MenuEntry(
                        title: title,
                        normalized: norm,
                        path: prefix.isEmpty ? title : "\(prefix) › \(title)",
                        element: item
                    ))
                }
            }
        }

        // Skip index 0 (Apple system menu) to keep matching scoped to app commands.
        for top in topItems.dropFirst().prefix(12) {
            if ContinuousClock.now >= deadline { break }
            AXUIElementSetMessagingTimeout(top, 0.02)
            var titleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(top, kAXTitleAttribute as CFString, &titleRef)
            let topTitle = (titleRef as? String) ?? ""
            var subRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(top, kAXChildrenAttribute as CFString, &subRef) == .success,
               let subList = subRef as? [AXUIElement], let menu = subList.first {
                walkMenu(menu, prefix: topTitle, depth: 0)
            }
        }
        return entries
    }

    /// Background prefetch of the frontmost app's full AXMenuBar (called while typing/speaking).
    static func prefetchMenuBar(for app: NSRunningApplication?) {
        guard Desktop.canControl, !IsSecureEventInputEnabled(), let app,
              app.processIdentifier != getpid(),
              !Desktop.isAuthOrPrivate(app) else { return }
        let pid = app.processIdentifier
        let fresh = menuCache.withLock { c -> Bool in
            c.pid == pid && !c.entries.isEmpty && Perf.ms(since: c.builtAt) < 25_000
        }
        guard !fresh else { return }
        DispatchQueue.global(qos: .utility).async {
            let scanned = scanMenuBar(pid: pid)
            menuCache.withLock { $0 = MenuCacheState(pid: pid, builtAt: .now, entries: scanned) }
        }
    }

    private static func tryMenuBarCommand(_ trimmed: String, app: NSRunningApplication?) async throws -> String? {
        guard Desktop.canControl, let app, app.processIdentifier != getpid() else { return nil }
        // Only match direct short command phrases without multi-step conjunctions or screen questions.
        guard trimmed.count <= 22,
              !trimmed.contains(#/(?:然后|并且|接着|之后|什么|为什么|怎么|哪里|哪儿|帮我看|帮我找|解释|翻译|总结)/#) else {
            return nil
        }
        let cleaned = trimmed
            .replacing(#/^(?:请)?(?:帮我)?(?:点击|点一下|点|执行|打开菜单|菜单里?点|菜单)?\s*/#, with: "")
            .replacing(#/[。！!？?]+$/#, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = normalizeMenuText(cleaned)
        guard needle.count >= 2 else { return nil }
        if destructiveMenuKeywords.contains(where: { needle.contains($0) }) { return nil }

        try Desktop.checkTarget(app)
        let pid = app.processIdentifier
        var entries = menuCache.withLock { c -> [MenuEntry] in
            (c.pid == pid && Perf.ms(since: c.builtAt) < 25_000) ? c.entries : []
        }
        if entries.isEmpty {
            entries = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let scanned = scanMenuBar(pid: pid)
                    menuCache.withLock { $0 = MenuCacheState(pid: pid, builtAt: .now, entries: scanned) }
                    cont.resume(returning: scanned)
                }
            }
        }
        guard !entries.isEmpty else { return nil }

        // Require exact normalized match (or unique unambiguous tight match when needle >= 3 chars).
        let exact = entries.filter { $0.normalized == needle }
        let chosen: MenuEntry?
        if exact.count == 1 {
            chosen = exact.first
        } else if exact.isEmpty, needle.count >= 3 {
            let tight = entries.filter {
                ($0.normalized.hasPrefix(needle) || $0.normalized.contains(needle)) && $0.normalized.count <= needle.count + 3
            }
            chosen = tight.count == 1 ? tight.first : nil
        } else {
            chosen = nil
        }
        guard let target = chosen else { return nil }
        if destructiveMenuKeywords.contains(where: { target.normalized.contains($0) }) { return nil }

        let ok: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                AXUIElementSetMessagingTimeout(target.element, 0.05)
                var enabledRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(target.element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                   let enabled = enabledRef as? Bool, !enabled {
                    cont.resume(returning: false)
                    return
                }
                let err = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
                cont.resume(returning: err == .success)
            }
        }
        return ok ? "已执行「\(target.title)」" : nil
    }

    // MARK: - Model-Accessible MenuBar Discovery & Invocation (P1 Native Bridge)

    /// Lists available menu bar commands for the frontmost app (optionally filtered by keywords).
    static func listMenuCommands(for app: NSRunningApplication?, query: String? = nil, limit: Int = 36) async -> [String] {
        guard Desktop.canControl, let app, app.processIdentifier != getpid(),
              !Desktop.isAuthOrPrivate(app) else { return [] }
        let pid = app.processIdentifier
        var entries = menuCache.withLock { c -> [MenuEntry] in
            (c.pid == pid && Perf.ms(since: c.builtAt) < 25_000) ? c.entries : []
        }
        if entries.isEmpty {
            entries = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let scanned = scanMenuBar(pid: pid)
                    menuCache.withLock { $0 = MenuCacheState(pid: pid, builtAt: .now, entries: scanned) }
                    cont.resume(returning: scanned)
                }
            }
        }
        let q = normalizeMenuText(query ?? "")
        let filtered: [MenuEntry]
        if q.isEmpty {
            filtered = entries
        } else {
            let tokens = (query ?? "").lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "›" || $0 == ">" || $0 == "/" }).map(String.init)
            filtered = entries.filter { entry in
                let full = normalizeMenuText(entry.path)
                return entry.normalized.contains(q) || full.contains(q)
                    || (!tokens.isEmpty && tokens.allSatisfy { full.contains(normalizeMenuText($0)) })
            }
        }
        return filtered.prefix(limit).map { $0.path }
    }

    /// Invokes a menu bar command by title or path (e.g. "导出为 PDF" or "文件 › 导出为 PDF").
    static func invokeMenuCommand(query: String, for app: NSRunningApplication?) async throws -> Result<String, Notice> {
        guard Desktop.canControl, let app, app.processIdentifier != getpid() else {
            return .failure(Notice("辅助功能权限未开启或无前台应用。"))
        }
        try Desktop.checkTarget(app)
        let q = normalizeMenuText(query)
        guard !q.isEmpty else {
            let all = await listMenuCommands(for: app, query: nil, limit: 40)
            return .success("当前应用可用菜单项：\(all.joined(separator: "｜"))")
        }
        let pid = app.processIdentifier
        var entries = menuCache.withLock { c -> [MenuEntry] in
            (c.pid == pid && Perf.ms(since: c.builtAt) < 25_000) ? c.entries : []
        }
        if entries.isEmpty {
            entries = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let scanned = scanMenuBar(pid: pid)
                    menuCache.withLock { $0 = MenuCacheState(pid: pid, builtAt: .now, entries: scanned) }
                    cont.resume(returning: scanned)
                }
            }
        }
        guard !entries.isEmpty else {
            return .failure(Notice("未读取到当前应用的菜单栏项。"))
        }
        let exact = entries.filter { $0.normalized == q || normalizeMenuText($0.path) == q }
        let chosen: MenuEntry?
        if exact.count == 1 {
            chosen = exact[0]
        } else {
            let contains = entries.filter { $0.normalized.contains(q) || normalizeMenuText($0.path).contains(q) }
            if contains.count == 1 {
                chosen = contains[0]
            } else if contains.count > 1 {
                let sample = contains.prefix(8).map(\.path).joined(separator: "｜")
                return .success("找到多个匹配菜单项，请指定更完整路径：\(sample)")
            } else {
                let sample = entries.prefix(20).map(\.path).joined(separator: "｜")
                return .failure(Notice("未找到菜单「\(query)」。部分可用菜单：\(sample)"))
            }
        }
        guard let target = chosen else {
            return .failure(Notice("未找到菜单「\(query)」。"))
        }
        let ok: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                AXUIElementSetMessagingTimeout(target.element, 0.06)
                var enabledRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(target.element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                   let enabled = enabledRef as? Bool, !enabled {
                    cont.resume(returning: false)
                    return
                }
                let err = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
                cont.resume(returning: err == .success)
            }
        }
        return ok ? .success("已触发菜单「\(target.path)」") : .failure(Notice("菜单项「\(target.path)」当前不可用或无法点击。"))
    }

    // MARK: - Quick Synchronous Check for Dynamic Voice Endpointing

    /// Fast heuristic check used by Voice streaming ASR to cut silence hangover from 500ms down to ~180ms
    /// as soon as a complete unambiguous L0 command has been spoken.
    nonisolated static func looksLikeInstantCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2, t.count <= 18 else { return false }
        return t.wholeMatch(of: #/请?(?:帮我)?(?:刷新(?:页面|一下)?|(?:新建|关闭|恢复)标签页?|下(?:一个|个)标签页?|上(?:一个|个)标签页?|后退|前进|返回上一页|放大|缩小|复制|粘贴|全选|撤销|重做|保存|回车|静音|取消静音|暂停|继续播放|下一首|上一首|左半屏|右半屏|最大化窗口|最小化窗口|(?:向|往)[上下](?:滚(?:动)?|滑(?:动)?)(?:一点|一下|一页)?|(?:打开|启动|切到|切换到).{1,10}|(?:音量|声音)(?:调大|调小|调高|调低|大一点|小一点)|(?:打开|关闭|切换)(?:深色|浅色|暗黑)模式)[。！!]?/#) != nil
    }

    // MARK: - Unified L0 Entrypoint

    /// Runs all deterministic L0 fast paths (5–30ms). Returns a user-facing completion string on hit, or `nil` on miss.
    static func tryExecute(_ request: String, app: NSRunningApplication?, fallbackScreen: NSScreen?) async throws -> String? {
        let start = ContinuousClock.now
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let msg = tryAudioControl(trimmed) {
            Perf.log.info("l0_hit kind=audio ms=\(Perf.ms(since: start))")
            return msg
        }
        if let msg = tryMediaControl(trimmed) {
            Perf.log.info("l0_hit kind=media ms=\(Perf.ms(since: start))")
            return msg
        }
        if let msg = try tryWindowControl(trimmed, app: app, fallbackScreen: fallbackScreen) {
            Perf.log.info("l0_hit kind=window ms=\(Perf.ms(since: start))")
            return msg
        }
        if let msg = await tryAppearanceControl(trimmed) {
            Perf.log.info("l0_hit kind=appearance ms=\(Perf.ms(since: start))")
            return msg
        }
        if let deepLink = systemSettingsDeepLink(for: trimmed) {
            let config = NSWorkspace.OpenConfiguration()
            _ = try await NSWorkspace.shared.open(deepLink.url, configuration: config)
            Perf.log.info("l0_hit kind=settings_deeplink ms=\(Perf.ms(since: start))")
            return "已打开\(deepLink.title)"
        }
        if let msg = try await trySiteSearch(trimmed) {
            Perf.log.info("l0_hit kind=site_search ms=\(Perf.ms(since: start))")
            return msg
        }
        if let msg = await tryBrowserFastAction(trimmed, app: app) {
            Perf.log.info("l0_hit kind=browser_ae ms=\(Perf.ms(since: start))")
            return msg
        }
        if let msg = try await tryMenuBarCommand(trimmed, app: app) {
            Perf.log.info("l0_hit kind=menubar_ax ms=\(Perf.ms(since: start))")
            return msg
        }
        return nil
    }
}
