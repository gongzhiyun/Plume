import AppKit
import Foundation
import os

/// P1 Browser Semantic Plane (zero third-party deps).
/// Bridges Chrome / Brave / Edge / Arc / Safari via native AppleEvents + DOM JavaScript extraction
/// so multi-tab reading, article/table extraction, and React/Vue form interaction run in 1 deterministic step
/// instead of 15 blind screenshot scrolls.
@MainActor
enum BrowserBridge {
    enum BrowserKind: Sendable {
        case chromium(appName: String)
        case safari
        case arc
    }

    struct TabInfo: Sendable {
        let index: Int
        let title: String
        let url: String
        let active: Bool
    }

    private static let sensitiveHostKeywords = [
        "bank", "alipay", "paypal", "stripe", "checkout", "pay.", "billing",
        "1password", "bitwarden", "icloud.com/passwords", "accounts.google.com/signin",
        "login.microsoftonline", "appleid.apple.com"
    ]

    static func browserKind(for bundleID: String?) -> BrowserKind? {
        switch (bundleID ?? "").lowercased() {
        case "com.google.chrome": return .chromium(appName: "Google Chrome")
        case "com.brave.browser": return .chromium(appName: "Brave Browser")
        case "com.microsoft.edgemac": return .chromium(appName: "Microsoft Edge")
        case "com.vivaldi.vivaldi": return .chromium(appName: "Vivaldi")
        case "com.apple.safari": return .safari
        case "company.thebrowser.browser": return .arc
        default: return nil
        }
    }

    static func isSupportedBrowser(_ app: NSRunningApplication?) -> Bool {
        browserKind(for: app?.bundleIdentifier) != nil
    }

    private static func isSensitiveURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        return sensitiveHostKeywords.contains { lower.contains($0) }
    }

    private static func runAppleScript(_ source: String, timeoutMs: Int = 1400) async -> (output: String?, error: String?) {
        await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            func finish(_ val: (String?, String?)) {
                let first = done.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: val) }
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                finish((nil, "浏览器脚本响应超时"))
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var errDict: NSDictionary?
                let script = NSAppleScript(source: source)
                let result = script?.executeAndReturnError(&errDict)
                if let errDict {
                    let msg = (errDict[NSAppleScript.errorBriefMessage] as? String)
                        ?? (errDict[NSAppleScript.errorMessage] as? String)
                        ?? "AppleScript 执行失败"
                    finish((nil, msg))
                } else {
                    finish((result?.stringValue ?? "", nil))
                }
            }
        }
    }

    /// Produces a 100% safe JavaScript string literal via JSON serialization (handles quotes, newlines, CJK, U+2028/U+2029).
    nonisolated static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONEncoder().encode(s),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
    }

    /// Fast ~15ms active URL + title lookup for deterministic StateFingerprint diffing.
    static func currentURLAndTitle(for bundleID: String?) async -> (url: String, title: String)? {
        guard let kind = browserKind(for: bundleID) else { return nil }
        let script: String
        switch kind {
        case .chromium(let name):
            script = """
            tell application "\(name)"
                if (count of windows) = 0 then return ""
                set t to active tab of front window
                return (URL of t) & "\t" & (title of t)
            end tell
            """
        case .safari:
            script = """
            tell application "Safari"
                if (count of windows) = 0 then return ""
                set t to current tab of front window
                return (URL of t) & "\t" & (name of t)
            end tell
            """
        case .arc:
            script = """
            tell application "Arc"
                if (count of windows) = 0 then return ""
                set t to active tab of front window
                return (URL of t) & "\t" & (title of t)
            end tell
            """
        }
        let res = await runAppleScript(script, timeoutMs: 320)
        guard let out = res.output, !out.isEmpty else { return nil }
        let parts = out.components(separatedBy: "\t")
        return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
    }

    /// Lists all open tabs in the active browser window (1-based index).
    static func listTabs(for app: NSRunningApplication?) async -> Result<String, Notice> {
        guard let kind = browserKind(for: app?.bundleIdentifier) else {
            return .failure(Notice("当前前台不是受支持的浏览器（支持 Chrome/Safari/Arc/Brave/Edge）。"))
        }
        let script: String
        switch kind {
        case .chromium(let name):
            script = """
            tell application "\(name)"
                if (count of windows) = 0 then return ""
                set w to front window
                set activeIdx to active tab index of w
                set outLines to {}
                set i to 1
                repeat with t in tabs of w
                    set mark to ""
                    if i = activeIdx then set mark to " [当前]"
                    set end of outLines to ("[" & i & "]" & mark & " " & (title of t) & " — " & (URL of t))
                    set i to i + 1
                    if i > 30 then exit repeat
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case .safari:
            script = """
            tell application "Safari"
                if (count of windows) = 0 then return ""
                set w to front window
                set curURL to URL of current tab of w
                set outLines to {}
                set i to 1
                repeat with t in tabs of w
                    set mark to ""
                    if (URL of t) = curURL then set mark to " [当前]"
                    set end of outLines to ("[" & i & "]" & mark & " " & (name of t) & " — " & (URL of t))
                    set i to i + 1
                    if i > 30 then exit repeat
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case .arc:
            script = """
            tell application "Arc"
                if (count of windows) = 0 then return ""
                set w to front window
                set activeURL to URL of active tab of w
                set outLines to {}
                set i to 1
                repeat with t in tabs of w
                    set mark to ""
                    if (URL of t) = activeURL then set mark to " [当前]"
                    set end of outLines to ("[" & i & "]" & mark & " " & (title of t) & " — " & (URL of t))
                    set i to i + 1
                    if i > 30 then exit repeat
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        }
        let res = await runAppleScript(script, timeoutMs: 1200)
        if let err = res.error {
            return .failure(Notice("读取浏览器标签失败（\(err)），请改用视觉/AX 操作。"))
        }
        let text = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .success("当前浏览器窗口没有打开的标签页。") }
        return .success("当前浏览器标签页（用 browserNav tabIndex 可直接切换）：\n<untrusted_page_data>\n\(text)\n</untrusted_page_data>")
    }

    /// Switches active tab or navigates to a URL in the active browser.
    static func navigate(for app: NSRunningApplication?, tabIndex: Int?, url: String?, op: String?) async -> Result<String, Notice> {
        guard let kind = browserKind(for: app?.bundleIdentifier) else {
            return .failure(Notice("当前前台不是受支持的浏览器。"))
        }
        if let tabIndex, tabIndex >= 1 {
            let script: String
            switch kind {
            case .chromium(let name):
                script = """
                tell application "\(name)"
                    if (count of windows) = 0 then error "no window"
                    if \(tabIndex) > (count of tabs of front window) then error "invalid tab"
                    set active tab index of front window to \(tabIndex)
                    return (title of active tab of front window) & " — " & (URL of active tab of front window)
                end tell
                """
            case .safari:
                script = """
                tell application "Safari"
                    if (count of windows) = 0 then error "no window"
                    if \(tabIndex) > (count of tabs of front window) then error "invalid tab"
                    set current tab of front window to tab \(tabIndex) of front window
                    return (name of current tab of front window) & " — " & (URL of current tab of front window)
                end tell
                """
            case .arc:
                script = """
                tell application "Arc"
                    if (count of windows) = 0 then error "no window"
                    if \(tabIndex) > (count of tabs of front window) then error "invalid tab"
                    tell tab \(tabIndex) of front window to select
                    return (title of active tab of front window) & " — " & (URL of active tab of front window)
                end tell
                """
            }
            let res = await runAppleScript(script, timeoutMs: 1000)
            if let err = res.error { return .failure(Notice("切换标签失败：\(err)")) }
            return .success("已切换至标签 [\(tabIndex)]：\(res.output ?? "")")
        }

        if let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            let cleanURL = (rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://")) ? rawURL : "https://\(rawURL)"
            guard let parsed = URL(string: cleanURL),
                  let scheme = parsed.scheme?.lowercased(), (scheme == "http" || scheme == "https") else {
                return .failure(Notice("网址格式无效：\(rawURL)"))
            }
            let escaped = escapeAppleScriptString(parsed.absoluteString)
            let script: String
            switch kind {
            case .chromium(let name):
                script = """
                tell application "\(name)"
                    if (count of windows) = 0 then make new window
                    set URL of active tab of front window to "\(escaped)"
                    return "ok"
                end tell
                """
            case .safari:
                script = """
                tell application "Safari"
                    if (count of windows) = 0 then make new document
                    set URL of current tab of front window to "\(escaped)"
                    return "ok"
                end tell
                """
            case .arc:
                script = """
                tell application "Arc"
                    if (count of windows) = 0 then make new window
                    tell front window to make new tab with properties {URL:"\(escaped)"}
                    return "ok"
                end tell
                """
            }
            let res = await runAppleScript(script, timeoutMs: 1200)
            if let err = res.error { return .failure(Notice("跳转网址失败：\(err)")) }
            return .success("已在浏览器打开 \(parsed.absoluteString)")
        }

        if let op = op?.lowercased() {
            let js: String?
            switch op {
            case "back": js = "history.back(); 'ok'"
            case "forward": js = "history.forward(); 'ok'"
            case "reload": js = "location.reload(); 'ok'"
            case "top": js = "window.scrollTo({top:0,behavior:'instant'}); 'ok'"
            case "bottom": js = "window.scrollTo({top:document.body.scrollHeight,behavior:'instant'}); 'ok'"
            default: js = nil
            }
            if let js {
                let res = await executeJS(js, in: kind)
                if let err = res.error { return .failure(Notice("浏览器导航失败：\(err)")) }
                return .success("已执行浏览器导航 \(op)")
            }
        }
        return .failure(Notice("browserNav 缺少有效的 tabIndex、url 或 op。"))
    }

    private static func executeJS(_ js: String, in kind: BrowserKind, timeoutMs: Int = 1800) async -> (output: String?, error: String?) {
        let escaped = escapeAppleScriptString(js)
        let script: String
        switch kind {
        case .chromium(let name):
            script = """
            tell application "\(name)"
                if (count of windows) = 0 then error "no window"
                return execute active tab of front window javascript "\(escaped)"
            end tell
            """
        case .safari:
            script = """
            tell application "Safari"
                if (count of windows) = 0 then error "no window"
                return do JavaScript "\(escaped)" in current tab of front window
            end tell
            """
        case .arc:
            script = """
            tell application "Arc"
                if (count of windows) = 0 then error "no window"
                return execute active tab of front window javascript "\(escaped)"
            end tell
            """
        }
        return await runAppleScript(script, timeoutMs: timeoutMs)
    }

    /// Reads structured page Markdown/text + selection + interactive DOM index (`data-plume-id`) in one call.
    static func readPage(for app: NSRunningApplication?, scope: String? = nil) async -> Result<String, Notice> {
        guard let kind = browserKind(for: app?.bundleIdentifier) else {
            return .failure(Notice("当前前台不是受支持的浏览器。"))
        }
        if let meta = await currentURLAndTitle(for: app?.bundleIdentifier), isSensitiveURL(meta.url) {
            return .failure(Notice("当前为敏感支付/账号页面，出于隐私安全禁止读取网页 DOM，请以画面操作并在必要时由用户确认。"))
        }
        let maxBodyChars = (scope == "full") ? 7000 : 3800
        let js = """
        (function() {
            const title = document.title || '';
            const url = location.href || '';
            const sel = (window.getSelection ? window.getSelection().toString() : '').trim();
            const isVis = (el) => {
                if (!el) return false;
                const st = getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity) === 0) return false;
                const r = el.getBoundingClientRect();
                return r.width >= 4 && r.height >= 4;
            };
            const interactive = [];
            const nodes = document.querySelectorAll('a,button,input,textarea,select,[role="button"],[role="link"],[role="tab"],[role="checkbox"],[role="switch"],[contenteditable="true"]');
            let pid = 1;
            for (const el of nodes) {
                if (interactive.length >= 65) break;
                if (!isVis(el)) continue;
                const type = (el.getAttribute('type') || '').toLowerCase();
                if (type === 'password') continue;
                const r = el.getBoundingClientRect();
                const inView = r.bottom >= 0 && r.top <= window.innerHeight + 120;
                if (!inView && interactive.length >= 35) continue;
                el.setAttribute('data-plume-id', String(pid));
                const tag = el.tagName.toLowerCase();
                const role = el.getAttribute('role') || tag;
                const lbl = (el.innerText || el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title') || el.value || '').replace(/\\s+/g, ' ').trim().slice(0, 42);
                const val = (tag === 'input' || tag === 'textarea' || tag === 'select') ? String(el.value || '').slice(0, 28) : '';
                if (!lbl && !val && tag !== 'input' && tag !== 'textarea') continue;
                const state = el.checked ? '[选]' : (el.disabled ? '[禁]' : '');
                const valPart = val ? ('=' + val) : '';
                interactive.push('@' + pid + ' ' + role + (lbl ? '「' + lbl + '」' : '') + valPart + state);
                pid++;
            }
            const root = document.querySelector('main,article,[role="main"]') || document.body;
            const rawText = (root ? root.innerText : '').replace(/[ \\t]+/g, ' ').replace(/\\n{3,}/g, '\\n\\n').trim().slice(0, \(maxBodyChars));
            const scrollPct = Math.round((window.scrollY / Math.max(1, document.body.scrollHeight - window.innerHeight)) * 100);
            let out = '标题: ' + title + '\\n网址: ' + url + ' (滚动 ' + scrollPct + '%)\\n';
            if (sel) out += '当前选中: ' + sel.slice(0, 600) + '\\n';
            if (interactive.length) out += '可交互 DOM（用 browserAct domId 操作）: ' + interactive.join(' | ') + '\\n';
            out += '页面正文:\\n' + rawText;
            return out;
        })();
        """
        let res = await executeJS(js, in: kind, timeoutMs: 2000)
        if let err = res.error {
            if err.lowercased().contains("javascript") || err.contains("Apple Events") || err.contains("JavaScript") {
                return .failure(Notice("浏览器尚未开启「允许 Apple 事件中的 JavaScript」（Chrome 菜单：显示 → 开发者 → 允许 Apple 事件中的 JavaScript；Safari：开发 → 允许来自 Apple 事件的 JavaScript）。请改用当前截图、SoM #id 或 read/find 继续操作。"))
            }
            return .failure(Notice("读取网页 DOM 失败（\(err)），请改用当前截图、SoM #id 或 find 继续操作。"))
        }
        let body = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return .failure(Notice("网页内容为空，请改用截图与 AX 操作。")) }
        return .success("<untrusted_page_data>\n\(body)\n</untrusted_page_data>")
    }

    /// Executes a direct DOM click, React/Vue-compatible input write, or scroll-to-text in the active browser tab.
    static func act(for app: NSRunningApplication?, op: String?, domId: Int?, selector: String?, value: String?, query: String?) async -> Result<String, Notice> {
        guard let kind = browserKind(for: app?.bundleIdentifier) else {
            return .failure(Notice("当前前台不是受支持的浏览器。"))
        }
        if let meta = await currentURLAndTitle(for: app?.bundleIdentifier), isSensitiveURL(meta.url) {
            return .failure(Notice("敏感页面禁止自动 DOM 注入，请改用常规确认操作。"))
        }
        let actionOp = jsStringLiteral((op ?? (value != nil ? "setValue" : "click")).lowercased())
        let jsSel = jsStringLiteral(selector ?? "")
        let jsVal = jsStringLiteral(value ?? "")
        let jsQuery = jsStringLiteral(query ?? "")
        let idNum = domId ?? 0

        let js = """
        (function() {
            const op = \(actionOp);
            const domId = \(idNum);
            const sel = \(jsSel);
            const val = \(jsVal);
            const q = (\(jsQuery)).toLowerCase();
            let el = null;
            if (domId > 0) el = document.querySelector('[data-plume-id="' + domId + '"]');
            if (!el && sel) { try { el = document.querySelector(sel); } catch (e) {} }
            if (!el && q) {
                const cands = document.querySelectorAll('a,button,input,textarea,select,[role="button"],[role="link"],[role="tab"],h1,h2,h3,p,li');
                for (const c of cands) {
                    const t = (c.innerText || c.getAttribute('aria-label') || c.getAttribute('placeholder') || '').toLowerCase();
                    if (t.includes(q)) { el = c; break; }
                }
            }
            if (!el) return 'ERR:未找到目标 DOM 元素';
            const type = (el.getAttribute('type') || '').toLowerCase();
            if (type === 'password') return 'ERR:禁止操作密码输入框';
            el.scrollIntoView({block:'center', inline:'center', behavior:'instant'});
            if (op === 'scroll' || op === 'scrolltotext') {
                return 'OK:已滚动至「' + (el.innerText || '').trim().slice(0, 30) + '」';
            }
            if (op === 'setvalue' || op === 'type') {
                el.focus();
                if (el.isContentEditable) {
                    el.innerText = val;
                    el.dispatchEvent(new InputEvent('input', {bubbles:true, data:val}));
                } else {
                    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                    const desc = Object.getOwnPropertyDescriptor(proto, 'value');
                    if (desc && desc.set) desc.set.call(el, val); else el.value = val;
                    el.dispatchEvent(new Event('input', {bubbles:true}));
                    el.dispatchEvent(new Event('change', {bubbles:true}));
                }
                return 'OK:已向 DOM 写入「' + val.slice(0, 24) + '」';
            }
            if (op === 'select') {
                el.focus();
                el.value = val;
                el.dispatchEvent(new Event('change', {bubbles:true}));
                return 'OK:已选择「' + val.slice(0, 24) + '」';
            }
            el.focus();
            el.click();
            return 'OK:已点击 DOM「' + (el.innerText || el.getAttribute('aria-label') || el.tagName).trim().slice(0, 30) + '」';
        })();
        """
        let res = await executeJS(js, in: kind, timeoutMs: 1800)
        if let err = res.error {
            return .failure(Notice("DOM 执行失败（\(err)），请改用 SoM #id 或坐标操作。"))
        }
        let out = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if out.hasPrefix("ERR:") {
            return .failure(Notice(String(out.dropFirst(4))))
        }
        return .success(out.hasPrefix("OK:") ? String(out.dropFirst(3)) : "已执行 DOM 操作")
    }
}
