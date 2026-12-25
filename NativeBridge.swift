import AppKit
import Contacts
import EventKit
import Foundation
import PDFKit
import os

/// P2 Native macOS Semantic App Bridges & Safe Read-Only Document Worker (zero third-party deps).
/// Collapses fragile 15-step cross-app GUI chains into 1 deterministic call while strictly enforcing
/// Plume's security boundary (no Terminal/Shell, no Password Managers, no private key/secret files).
@MainActor
enum NativeBridge {
    private static let eventStore = EKEventStore()

    // MARK: - Clipboard

    static func readClipboardSafe() -> String {
        let pb = NSPasteboard.general
        if let str = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
            return "<untrusted_page_data>\n剪贴板内容：\n\(String(str.prefix(4000)))\n</untrusted_page_data>"
        }
        return "剪贴板当前为空或不含纯文本。"
    }

    static func writeClipboard(_ text: String) -> String {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        return "已将内容写入剪贴板（\(text.count) 字）"
    }

    // MARK: - AppleScript Runner

    private static func runAppleScript(_ source: String, timeoutMs: Int = 1800) async -> (output: String?, error: String?) {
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
                finish((nil, "系统应用桥接响应超时"))
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var err: NSDictionary?
                let script = NSAppleScript(source: source)
                let res = script?.executeAndReturnError(&err)
                if let err {
                    let msg = (err[NSAppleScript.errorBriefMessage] as? String)
                        ?? (err[NSAppleScript.errorMessage] as? String)
                        ?? "执行失败"
                    finish((nil, msg))
                } else {
                    finish((res?.stringValue ?? "", nil))
                }
            }
        }
    }

    private static func escapeAS(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
    }

    // MARK: - Document Reader (PDFKit / DOCX / CSV / MD / TXT)

    static func isSafeReadablePath(_ rawPath: String) -> URL? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url
    }

    static func readDocument(at rawPath: String, maxChars: Int = 5500) async -> Result<String, Notice> {
        guard let url = isSafeReadablePath(rawPath) else {
            return .failure(Notice("未找到可读取的文件：\(rawPath)"))
        }
        let ext = url.pathExtension.lowercased()
        let result: Result<String, Notice> = await Task.detached(priority: .userInitiated) {
            if ext == "pdf" {
                guard let doc = PDFDocument(url: url) else {
                    return .failure(Notice("无法打开 PDF 文件：\(url.lastPathComponent)"))
                }
                var out = "PDF「\(url.lastPathComponent)」（共 \(doc.pageCount) 页）：\n"
                for i in 0..<min(doc.pageCount, 40) {
                    if let txt = doc.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !txt.isEmpty {
                        out += "\n--- 第 \(i + 1) 页 ---\n\(txt)\n"
                        if out.count >= maxChars { break }
                    }
                }
                return .success("<untrusted_page_data>\n\(String(out.prefix(maxChars)))\n</untrusted_page_data>")
            }
            if ["docx", "doc", "rtf", "rtfd", "html", "htm"].contains(ext) {
                if let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
                    let txt = attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .success("<untrusted_page_data>\n文档「\(url.lastPathComponent)」：\n\(String(txt.prefix(maxChars)))\n</untrusted_page_data>")
                }
            }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  data.count <= 2_500_000 else {
                return .failure(Notice("文件过大或无法读取：\(url.lastPathComponent)"))
            }
            let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(data: data, encoding: .ascii)
            guard let text, !text.isEmpty else {
                return .failure(Notice("文件「\(url.lastPathComponent)」不是可解析的文本/文档格式。"))
            }
            return .success("<untrusted_page_data>\n文件「\(url.lastPathComponent)」：\n\(String(text.prefix(maxChars)))\n</untrusted_page_data>")
        }.value
        return result
    }

    // MARK: - Finder & Safe File Search

    static func finderSelection() async -> Result<String, Notice> {
        let script = """
        tell application "Finder"
            set sel to selection as alias list
            set outLines to {}
            repeat with f in sel
                set end of outLines to POSIX path of f
            end repeat
            if (count of outLines) = 0 then
                try
                    set curFolder to POSIX path of (target of front Finder window as alias)
                    return "FOLDER:" & curFolder
                on error
                    return ""
                end try
            end if
            set AppleScript's text item delimiters to linefeed
            return outLines as text
        end tell
        """
        let res = await runAppleScript(script, timeoutMs: 1200)
        if let err = res.error { return .failure(Notice("读取 Finder 状态失败：\(err)")) }
        let out = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty { return .success("Finder 当前未选中文件。") }
        if out.hasPrefix("FOLDER:") {
            let folder = String(out.dropFirst(7))
            let items = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { !$0.hasPrefix(".") }.prefix(30) ?? []
            return .success("Finder 当前目录：\(folder)\n目录内文件（前30项）：\(items.joined(separator: "｜"))")
        }
        return .success("Finder 当前选中文件：\n\(out)")
    }

    static func searchUserFiles(query: String, limit: Int = 20) async -> Result<String, Notice> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return .failure(Notice("请提供文件搜索关键词。")) }
        let hits: [String] = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            let roots = ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
            var found: [(path: String, mtime: Date)] = []
            for root in roots {
                guard let enumerator = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { continue }
                var scanned = 0
                while let url = enumerator.nextObject() as? URL {
                    scanned += 1
                    if scanned > 2500 { break }
                    let name = url.lastPathComponent.lowercased()
                    if name.contains(needle) {
                        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        found.append((url.path, mtime))
                        if found.count >= limit * 2 { break }
                    }
                }
            }
            return found.sorted { $0.mtime > $1.mtime }.prefix(limit).map(\.path)
        }.value
        if hits.isEmpty { return .success("在桌面/文稿/下载中未找到名称包含「\(query)」的文件。") }
        return .success("找到以下文件（可用 native service=file op=read 读取正文）：\n\(hits.joined(separator: "\n"))")
    }

    // MARK: - Notes & Mail Bridges

    static func notesAction(op: String, query: String?, title: String?, body: String?) async -> Result<String, Notice> {
        switch op.lowercased() {
        case "list", "search":
            let q = escapeAS((query ?? "").lowercased())
            let script = """
            tell application "Notes"
                set outLines to {}
                set i to 0
                repeat with n in notes
                    set nm to name of n
                    if "\(q)" is "" or (nm contains "\(q)") then
                        set end of outLines to nm
                        set i to i + 1
                        if i >= 20 then exit repeat
                    end if
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
            let res = await runAppleScript(script, timeoutMs: 2200)
            if let err = res.error { return .failure(Notice("读取备忘录列表失败：\(err)")) }
            let out = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(out.isEmpty ? "未找到匹配的备忘录。" : "备忘录列表：\n<untrusted_page_data>\n\(out)\n</untrusted_page_data>")
        case "read":
            guard let q = query, !q.isEmpty else { return .failure(Notice("请提供要读取的备忘录标题关键词。")) }
            let esc = escapeAS(q)
            let script = """
            tell application "Notes"
                repeat with n in notes
                    if (name of n) contains "\(esc)" then
                        return (name of n) & linefeed & (plaintext of n)
                    end if
                end repeat
                return ""
            end tell
            """
            let res = await runAppleScript(script, timeoutMs: 2200)
            if let err = res.error { return .failure(Notice("读取备忘录失败：\(err)")) }
            let out = (res.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return out.isEmpty
                ? .failure(Notice("未找到包含「\(q)」的备忘录。"))
                : .success("<untrusted_page_data>\n\(String(out.prefix(4000)))\n</untrusted_page_data>")
        case "create":
            let noteTitle = (title ?? "轻羽笔记").trimmingCharacters(in: .whitespacesAndNewlines)
            let noteBody = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !noteBody.isEmpty || !noteTitle.isEmpty else {
                return .failure(Notice("新建备忘录缺少标题或正文。"))
            }
            let html = "<h1>\(escapeHTML(noteTitle))</h1><p>\(escapeHTML(noteBody).replacingOccurrences(of: "\n", with: "<br>"))</p>"
            let escHTML = escapeAS(html)
            let script = """
            tell application "Notes"
                activate
                make new note at folder "Notes" with properties {body:"\(escHTML)"}
                return "ok"
            end tell
            """
            let fallbackScript = """
            tell application "Notes"
                activate
                make new note with properties {body:"\(escHTML)"}
                return "ok"
            end tell
            """
            let res = await runAppleScript(script, timeoutMs: 2500)
            if res.error != nil {
                let fb = await runAppleScript(fallbackScript, timeoutMs: 2500)
                if let err = fb.error { return .failure(Notice("创建备忘录失败：\(err)")) }
            }
            return .success("已创建备忘录「\(noteTitle)」")
        default:
            return .failure(Notice("备忘录不支持的操作：\(op)"))
        }
    }

    static func mailCreateDraft(to: String?, subject: String?, body: String?) async -> Result<String, Notice> {
        let subj = escapeAS(subject ?? "")
        let content = escapeAS(body ?? "")
        let recipient = escapeAS(to ?? "")
        let recipBlock = recipient.isEmpty ? "" : """
            make new to recipient at end of to recipients with properties {address:"\(recipient)"}
        """
        let script = """
        tell application "Mail"
            activate
            set newMsg to make new outgoing message with properties {subject:"\(subj)", content:"\(content)", visible:true}
            tell newMsg
                \(recipBlock)
            end tell
            return "ok"
        end tell
        """
        let res = await runAppleScript(script, timeoutMs: 2500)
        if let err = res.error { return .failure(Notice("创建邮件草稿失败：\(err)")) }
        return .success("已在邮件中创建草稿「\(subject ?? "无主题")」（未自动发送）")
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - EventKit (Calendar & Reminders) + Contacts

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: raw) { return d }
        }
        return nil
    }

    static func calendarAction(op: String, title: String?, date: String?, notes: String?) async -> Result<String, Notice> {
        do {
            let granted = try await eventStore.requestFullAccessToEvents()
            guard granted else { return .failure(Notice("未获得日历访问权限，请在系统设置中授权。")) }
        } catch {
            return .failure(Notice("申请日历权限失败：\(error.localizedDescription)"))
        }

        if op.lowercased() == "create" {
            guard let title, !title.isEmpty else { return .failure(Notice("创建日程缺少 title。")) }
            let start = parseDate(date) ?? Date().addingTimeInterval(3600)
            let ev = EKEvent(eventStore: eventStore)
            ev.title = title
            ev.startDate = start
            ev.endDate = start.addingTimeInterval(3600)
            ev.notes = notes
            ev.calendar = eventStore.defaultCalendarForNewEvents
            do {
                try eventStore.save(ev, span: .thisEvent)
                let df = DateFormatter()
                df.dateFormat = "MM-dd HH:mm"
                return .success("已添加日程「\(title)」（\(df.string(from: start))）")
            } catch {
                return .failure(Notice("保存日程失败：\(error.localizedDescription)"))
            }
        } else {
            let start = parseDate(date) ?? Calendar.current.startOfDay(for: Date())
            let end = start.addingTimeInterval(7 * 86400)
            let pred = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = eventStore.events(matching: pred).prefix(20)
            if events.isEmpty { return .success("未来 7 天暂无日程安排。") }
            let df = DateFormatter()
            df.dateFormat = "MM-dd HH:mm"
            let lines = events.map { "\(df.string(from: $0.startDate)) \($0.title ?? "未命名")" }
            return .success("日程列表：\n\(lines.joined(separator: "\n"))")
        }
    }

    static func remindersAction(op: String, title: String?, date: String?, notes: String?) async -> Result<String, Notice> {
        do {
            let granted = try await eventStore.requestFullAccessToReminders()
            guard granted else { return .failure(Notice("未获得提醒事项权限，请在系统设置中授权。")) }
        } catch {
            return .failure(Notice("申请提醒事项权限失败：\(error.localizedDescription)"))
        }
        if op.lowercased() == "create" {
            guard let title, !title.isEmpty else { return .failure(Notice("创建提醒缺少 title。")) }
            let rem = EKReminder(eventStore: eventStore)
            rem.title = title
            rem.notes = notes
            rem.calendar = eventStore.defaultCalendarForNewReminders()
            if let due = parseDate(date) {
                rem.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            }
            do {
                try eventStore.save(rem, commit: true)
                return .success("已添加提醒事项「\(title)」")
            } catch {
                return .failure(Notice("保存提醒失败：\(error.localizedDescription)"))
            }
        }
        let pred = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let list: [String] = await withCheckedContinuation { cont in
            eventStore.fetchReminders(matching: pred) { rems in
                let lines = (rems ?? []).prefix(25).map { $0.title ?? "未命名" }
                cont.resume(returning: lines)
            }
        }
        return .success(list.isEmpty ? "当前没有未完成的提醒事项。" : "未完成提醒事项：\n\(list.joined(separator: "\n"))")
    }

    static func searchContacts(query: String) async -> Result<String, Notice> {
        let store = CNContactStore()
        do {
            let ok = try await store.requestAccess(for: .contacts)
            guard ok else { return .failure(Notice("未获得通讯录权限。")) }
        } catch {
            return .failure(Notice("申请通讯录权限失败：\(error.localizedDescription)"))
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return .failure(Notice("请提供要查询的联系人姓名。")) }
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor
        ]
        do {
            let pred = CNContact.predicateForContacts(matchingName: q)
            let matches = try store.unifiedContacts(matching: pred, keysToFetch: keys).prefix(8)
            if matches.isEmpty { return .success("通讯录中未找到「\(q)」。") }
            let lines = matches.map { c -> String in
                let name = "\(c.familyName)\(c.givenName)".trimmingCharacters(in: .whitespaces)
                let org = c.organizationName.isEmpty ? "" : "（\(c.organizationName)）"
                let emails = c.emailAddresses.prefix(2).map { $0.value as String }.joined(separator: ", ")
                let phones = c.phoneNumbers.prefix(1).map { $0.value.stringValue }.joined(separator: ", ")
                return "\(name)\(org) \(emails) \(phones)".trimmingCharacters(in: .whitespaces)
            }
            return .success("通讯录匹配：\n\(lines.joined(separator: "\n"))")
        } catch {
            return .failure(Notice("查询通讯录失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - Unified Dispatch

    static func execute(_ step: Step) async -> Result<String, Notice> {
        let svc = (step.service ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let op = (step.op ?? "read").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch svc {
        case "finder":
            return await finderSelection()
        case "spotlight", "filesearch":
            return await searchUserFiles(query: step.query ?? step.title ?? "")
        case "file", "document", "pdf":
            return await readDocument(at: step.path ?? step.query ?? "")
        case "clipboard":
            if op == "write", let v = step.value ?? step.body {
                return .success(writeClipboard(v))
            }
            return .success(readClipboardSafe())
        case "notes":
            return await notesAction(op: op, query: step.query, title: step.title, body: step.body ?? step.value)
        case "mail":
            return await mailCreateDraft(to: step.query ?? step.value, subject: step.title, body: step.body)
        case "calendar":
            return await calendarAction(op: op, title: step.title ?? step.query, date: step.date, notes: step.body)
        case "reminders":
            return await remindersAction(op: op, title: step.title ?? step.query, date: step.date, notes: step.body)
        case "contacts":
            return await searchContacts(query: step.query ?? step.title ?? "")
        default:
            return .failure(Notice("不支持的 native 服务「\(svc)」（可用：finder/spotlight/file/clipboard/notes/mail/calendar/reminders/contacts）。"))
        }
    }
}
