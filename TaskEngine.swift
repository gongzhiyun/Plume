import AppKit
import Foundation
import os

// MARK: - Structured Task State & Rolling Working Memory (MiniSkydive + Agent S3)

struct Subgoal: Codable, Sendable, Identifiable, Equatable {
    enum Status: String, Codable, Sendable {
        case pending, active, done, blocked
    }
    let id: Int
    var title: String
    var status: Status
}

struct FailedAttempt: Codable, Sendable {
    let round: Int
    let actionSummary: String
    let reason: String
}

/// Persistent structured task memory that survives ACP session rotations and mid-flight live steering.
struct TaskState: Sendable {
    let taskID: String
    let originalGoal: String
    let startedAt: Date
    var acceptanceCriteria: [String] = []
    var plan: [Subgoal] = []
    var workingMemory: [String: String] = [:]
    var steeringNotes: [String] = []
    var attemptLedger: [FailedAttempt] = []
    var completedReceipts: [String] = []
    var stateHashes: [UInt64] = []
    var recentActionSignatures: [String] = []
    var bridgeCalls = 0
    var reflectorCount = 0
    var criticRejections = 0
    var consecutiveNoProgress = 0

    init(goal: String) {
        self.taskID = String(UUID().uuidString.prefix(8))
        self.originalGoal = goal
        self.startedAt = Date()
    }

    mutating func setPlan(_ steps: [String], criteria: [String]? = nil) {
        let cleaned = steps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleaned.isEmpty {
            plan = cleaned.enumerated().map { idx, title in
                Subgoal(id: idx + 1, title: String(title.prefix(48)), status: idx == 0 ? .active : .pending)
            }
        }
        if let criteria {
            let valid = criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !valid.isEmpty { acceptanceCriteria = valid.map { String($0.prefix(64)) } }
        }
    }

    mutating func markSubgoalDone(index oneBased: Int? = nil) {
        guard !plan.isEmpty else { return }
        if let oneBased, oneBased >= 1, oneBased <= plan.count {
            plan[oneBased - 1].status = .done
        } else if let idx = plan.firstIndex(where: { $0.status == .active }) {
            plan[idx].status = .done
        }
        if !plan.contains(where: { $0.status == .active }),
           let next = plan.firstIndex(where: { $0.status == .pending }) {
            plan[next].status = .active
        }
    }

    mutating func putMemo(key: String, value: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !v.isEmpty else { return }
        workingMemory[String(k.prefix(48))] = String(v.prefix(1200))
        // Keep working memory bounded to the 24 most relevant facts.
        if workingMemory.count > 24, let drop = workingMemory.keys.sorted().first {
            workingMemory.removeValue(forKey: drop)
        }
    }

    mutating func appendSteering(_ note: String) {
        let cleaned = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        steeringNotes.append(cleaned)
    }

    mutating func recordFailure(round: Int, actionSummary: String, reason: String) {
        attemptLedger.append(FailedAttempt(
            round: round,
            actionSummary: String(actionSummary.prefix(80)),
            reason: String(reason.prefix(120))
        ))
        if attemptLedger.count > 10 {
            attemptLedger.removeFirst(attemptLedger.count - 10)
        }
    }

    mutating func recordStateHash(_ hash: UInt64, actionSig: String) {
        stateHashes.append(hash)
        if stateHashes.count > 16 { stateHashes.removeFirst(stateHashes.count - 16) }
        recentActionSignatures.append(actionSig)
        if recentActionSignatures.count > 16 { recentActionSignatures.removeFirst(recentActionSignatures.count - 16) }
    }

    var hasPendingSubgoals: Bool {
        plan.contains { $0.status == .pending || $0.status == .active }
    }

    /// Compact single-line badge for the floating Liquid Glass progress pill.
    var progressBadge: String? {
        guard !plan.isEmpty else { return nil }
        let done = plan.filter { $0.status == .done }.count
        let current = plan.first(where: { $0.status == .active })?.title
            ?? plan.first(where: { $0.status == .pending })?.title
        if let current {
            return "\(min(done + 1, plan.count))/\(plan.count) \(current)"
        }
        return "\(done)/\(plan.count) 核验中"
    }

    /// Builds a lossless, compact rolling context block injected after session rotation or live steering.
    func rollingContextPacket(includeRecentReceipts: Bool = true) -> String {
        var lines: [String] = ["【任务状态】原始目标：\(originalGoal)"]
        if !steeringNotes.isEmpty {
            lines.append("【用户中途补充/纠偏（最高优先级）】：\(steeringNotes.joined(separator: "；"))")
        }
        if !acceptanceCriteria.isEmpty {
            lines.append("【验收标准】：\(acceptanceCriteria.joined(separator: "；"))")
        }
        if !plan.isEmpty {
            let summary = plan.map { sg -> String in
                let mark: String
                switch sg.status {
                case .done: mark = "✓"
                case .active: mark = "▶"
                case .pending: mark = "○"
                case .blocked: mark = "!"
                }
                return "\(mark)\(sg.id).\(sg.title)"
            }.joined(separator: " | ")
            lines.append("【计划进度】：\(summary)")
        }
        if !workingMemory.isEmpty {
            let facts = workingMemory.keys.sorted().map { k in
                "\(k)=\(workingMemory[k] ?? "")"
            }.joined(separator: "\n")
            lines.append("【已收集事实便签（WorkingMemory）】：\n\(facts)")
        }
        if !attemptLedger.isEmpty {
            let pits = attemptLedger.suffix(5).map { "R\($0.round) \($0.actionSummary) → 失败：\($0.reason)" }.joined(separator: "；")
            lines.append("【已证实无效路径（勿重复尝试）】：\(pits)")
        }
        if includeRecentReceipts && !completedReceipts.isEmpty {
            lines.append("【近期已完成操作】：\(completedReceipts.suffix(8).joined(separator: " → "))")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Complexity Classifier (System 1 vs System 2 Brain Routing)

enum TaskComplexity {
    static func needsSystem2Planning(request: String) -> Bool {
        let t = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count >= 28 { return true }
        return t.contains(#/(?i)对比|比较|整理|总结|汇总|分析|提取|筛选|写一|撰写|起草|润色|翻译|规划|安排|并且|然后|接着|依次|分别|所有|全部|表格|清单|报告|邮件|备忘录|日历|提醒|pdf|csv|docx|compare|summarize|analyze|extract|draft|table|report|schedule/#)
    }

    static func isComplexMultiStep(request: String) -> Bool {
        let t = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count >= 22 { return true }
        return t.contains(#/(?i)然后|并且|接着|之后|并(?:播放|打开|点击|下载|保存|发|写|整理|切换|设置)|对比|整理|汇总|提取|找.*并|搜.*并|发给|写入|添加到/#)
    }

    static func requiresVisualContext(request: String) -> Bool {
        request.contains(#/(?i)看|图|颜色|长什么样|画面|截图|照片|视频|图表|界面|分析|读|翻译|解释|什么意思|找|在哪|指出|圈出|标出|上面写|是什么|总结|概括|对比|价格|内容|表格|what|show|where|point|explain|summarize|read|compare/#)
    }
}

// MARK: - Deterministic Post-Action Verification (State-Diff)

struct StateFingerprint: Sendable {
    let bundleID: String
    let windowTitle: String
    let focus: String
    let focusedValue: String
    let browserURL: String
    let alerts: [String]
    let controlSummaryHash: UInt64
    let preview: [UInt8]?
    let capturedAt: ContinuousClock.Instant

    var compositeHash: UInt64 {
        var h: UInt64 = 14695981039346656037
        func mix(_ s: String) {
            for b in s.utf8 {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
            h ^= 0xff
            h &*= 1099511628211
        }
        mix(bundleID)
        mix(windowTitle)
        mix(focus)
        mix(browserURL)
        mix(alerts.joined(separator: "|"))
        h ^= controlSummaryHash
        h &*= 1099511628211
        return h
    }

    static func hashControls(_ controls: [String]) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for c in controls.prefix(32) {
            for b in c.utf8 {
                h ^= UInt64(b)
                h &*= 1099511628211
            }
        }
        return h
    }
}

struct StateDiff: Sendable {
    let stateChanged: Bool
    let pixelChanged: Bool
    let appChanged: Bool
    let windowChanged: Bool
    let urlChanged: Bool
    let focusChanged: Bool
    let valueConfirmed: Bool?
    let newAlerts: [String]
    let summary: String

    var hadUnexpectedModal: Bool { !newAlerts.isEmpty }
}

enum ActionVerifier {
    static func diff(before: StateFingerprint, after: StateFingerprint, step: Step,
                     near normPoint: (Int, Int)? = nil) -> StateDiff {
        let appChanged = before.bundleID != after.bundleID
        let windowChanged = before.windowTitle != after.windowTitle
        let urlChanged = !after.browserURL.isEmpty && before.browserURL != after.browserURL
        let focusChanged = before.focus != after.focus
        let axStructureChanged = before.controlSummaryHash != after.controlSummaryHash
        let pixelChanged: Bool
        if let pBefore = before.preview, let pAfter = after.preview {
            pixelChanged = ScreenFrame.previewChanged(pAfter, since: pBefore, near: normPoint)
        } else {
            pixelChanged = false
        }

        let beforeAlertSet = Set(before.alerts)
        let newAlerts = after.alerts.filter { !beforeAlertSet.contains($0) }

        var valueConfirmed: Bool? = nil
        if step.action == .type || (step.action == .ax && (step.op?.lowercased() == "setvalue" || step.value != nil)),
           let expected = step.value?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            let needle = String(expected.prefix(16)).lowercased()
            let actual = after.focusedValue.lowercased()
            if !actual.isEmpty {
                valueConfirmed = actual.contains(needle) || after.focusedValue != before.focusedValue
            } else if before.focusedValue != after.focusedValue {
                valueConfirmed = true
            } else if pixelChanged {
                // Web/Electron canvases may not expose AXValue back cleanly; pixel delta near caret is soft confirmation.
                valueConfirmed = nil
            } else {
                valueConfirmed = false
            }
        }

        let stateChanged = appChanged || windowChanged || urlChanged || focusChanged
            || axStructureChanged || pixelChanged || !newAlerts.isEmpty || (valueConfirmed == true)

        var notes: [String] = []
        if !newAlerts.isEmpty {
            notes.append("弹出提示/对话框：「\(newAlerts.prefix(2).joined(separator: " / "))」")
        }
        if appChanged && !after.bundleID.isEmpty {
            notes.append("前台切至 \(after.bundleID)")
        }
        if urlChanged {
            notes.append("网址变更为 \(String(after.browserURL.prefix(72)))")
        } else if windowChanged && !after.windowTitle.isEmpty {
            notes.append("窗口变更为「\(String(after.windowTitle.prefix(36)))」")
        }
        if let vc = valueConfirmed {
            notes.append(vc ? "文本已写入核实" : "警告：输入框内容未变化（可能未聚焦或只读）")
        } else if focusChanged && !after.focus.isEmpty {
            notes.append("焦点移至 \(after.focus)")
        }
        if !stateChanged {
            notes.append("界面与 AX 状态均未检测到变化")
        }

        return StateDiff(
            stateChanged: stateChanged,
            pixelChanged: pixelChanged,
            appChanged: appChanged,
            windowChanged: windowChanged,
            urlChanged: urlChanged,
            focusChanged: focusChanged,
            valueConfirmed: valueConfirmed,
            newAlerts: newAlerts,
            summary: notes.joined(separator: "；")
        )
    }
}

// MARK: - Generalized Cycle & No-Progress Detector

enum CycleDetector {
    enum Verdict: Sendable {
        case ok
        case softLoop(reason: String)
        case hardLoop(reason: String)
    }

    static func analyze(state: TaskState) -> Verdict {
        let hashes = state.stateHashes
        let actions = state.recentActionSignatures
        let n = hashes.count
        guard n >= 2 else { return .ok }

        // 1. Exact state + action stagnation (A -> A -> A)
        if n >= 3 && hashes[n - 1] == hashes[n - 2] && hashes[n - 2] == hashes[n - 3]
            && actions.count >= 3 && actions[actions.count - 1] == actions[actions.count - 2] {
            return .hardLoop(reason: "连续 3 轮执行相似操作且界面状态完全未变")
        }

        // 2. Two-cycle oscillation (A -> B -> A -> B)
        if n >= 4 && hashes[n - 1] == hashes[n - 3] && hashes[n - 2] == hashes[n - 4] && hashes[n - 1] != hashes[n - 2] {
            if n >= 6 && hashes[n - 3] == hashes[n - 5] && hashes[n - 4] == hashes[n - 6] {
                return .hardLoop(reason: "界面在两个状态之间持续往返震荡（A↔B）")
            }
            return .softLoop(reason: "检测到状态往返震荡（A→B→A→B），需切换策略")
        }

        // 3. Sliding window no-progress stall
        if state.consecutiveNoProgress >= 4 {
            return .hardLoop(reason: "连续 4 轮未能产生有效状态推进")
        }
        if state.consecutiveNoProgress >= 2 {
            return .softLoop(reason: "连续 2 轮未检测到界面变化，建议反思换路径")
        }

        return .ok
    }
}

// MARK: - Narrative App Playbooks (Agent S3 Narrative Memory)

@MainActor
enum AppPlaybooks {
    private static let builtIn: [String: String] = [
        "com.google.chrome": """
        [Chrome 秘籍] 优先用 browserTabs 查看所有标签、browserRead 提取网页正文与 DOM 编号、browserAct 直接点击/填表（比滚屏截屏快 10 倍且不漏内容）；切地址栏 cmd+l、页内查找 cmd+f、新标签 cmd+t、关标签 cmd+w。
        """,
        "com.apple.safari": """
        [Safari 秘籍] 优先用 browserTabs/browserRead/browserAct 操作网页；聚焦地址栏 cmd+l、页内查找 cmd+f、切换标签 ctrl+tab。
        """,
        "company.thebrowser.browser": """
        [Arc 秘籍] 优先用 browserTabs/browserRead；新标签/导航 cmd+t、地址栏 cmd+l、复制当前网址 cmd+shift+c。
        """,
        "com.apple.systempreferences": """
        [系统设置秘籍] 进入后直接 cmd+f 搜索设置项关键词；滑块开关只需 ax press 或单点中心，切勿 drag，且若已显示 [开]/[关] 符合目标则不要重复点击。
        """,
        "com.apple.finder": """
        [Finder 秘籍] 获取当前选中文件或搜索文件优先用 native(finder/spotlight) 与 readFile；搜索框 cmd+f、新建文件夹 cmd+shift+n、重命名选中项按 return。
        """,
        "com.apple.notes": """
        [备忘录秘籍] 读/写备忘录优先用 native(notes)；若在界面中操作，新建备忘录 cmd+n、搜索 cmd+f，写长文本直接 type（本地原子粘贴无乱码）。
        """,
        "com.apple.mail": """
        [邮件秘籍] 创建草稿优先用 native(mail, op=createDraft)；发送邮件前必须确认收件人、主题与正文准确。
        """,
        "com.tencent.xinwechat": """
        [微信秘籍] 搜索联系人/群聊优先 cmd+f → 输入名称 → 等待列表 → 回车进入会话；发消息前确认当前聊天标题与目标联系人一致；换行用 shift+return，发送用 return。
        """,
        "com.electron.lark": """
        [飞书秘籍] 全局快速跳转/搜索用 cmd+k；Electron 界面若 AX 控件不全，结合 SoM 视觉编号与 find/menu 使用。
        """,
        "com.tinyspeck.slackmacgap": """
        [Slack 秘籍] 快速切换频道/私信用 cmd+k；搜索消息用 cmd+g；发送前核对顶部频道名称。
        """,
        "notion.id": """
        [Notion 秘籍] 快速搜页面用 cmd+p；页面内查找 cmd+f；若页面内容很长优先滚动配合 read 或在浏览器中用 browserRead。
        """,
        "com.microsoft.vscode": """
        [VS Code 秘籍] 命令面板 cmd+shift+p（可触达几乎所有功能），快速打开文件 cmd+p，菜单栏命令亦可通过 menu 原语直接触发。
        """
    ]

    static func hint(for bundleID: String?, request: String) -> String? {
        guard let raw = bundleID?.lowercased(), !raw.isEmpty else { return nil }
        var parts: [String] = []
        if let base = builtIn[raw] {
            parts.append(base.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if raw.contains("chrome") || raw.contains("brave") || raw.contains("edgemac") || raw.contains("vivaldi") {
            if let chrome = builtIn["com.google.chrome"] {
                parts.append(chrome.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        // Append any learned episodic pitfall lessons from SkillStore for this app.
        let pitfalls = SkillStore.shared.pitfallHints(for: raw, request: request, limit: 2)
        if !pitfalls.isEmpty {
            parts.append("[历史避坑经验] " + pitfalls.joined(separator: "；"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

// MARK: - Structured JSONL Trajectory Telemetry (DeskDive + PlumeBench)

enum FailureTaxonomy: String, Codable, Sendable {
    case none = "NONE"
    case groundingMiss = "GROUNDING_MISS"
    case focusLost = "FOCUS_LOST"
    case prematureStop = "PREMATURE_STOP"
    case stateLoop = "STATE_LOOP"
    case memoryLoss = "MEMORY_LOSS"
    case bridgeError = "BRIDGE_ERROR"
    case qualityDefect = "QUALITY_DEFECT"
    case userInterrupted = "USER_INTERRUPTED"
}

struct TraceEvent: Codable, Sendable {
    let timestamp: String
    let taskID: String
    let round: Int
    let kind: String
    let tier: String
    let bundleID: String
    let action: String
    let label: String
    let latencyMs: Int
    let verified: Bool?
    let failureTag: String
    let detail: String
}

final class TrajectoryLogger: @unchecked Sendable {
    static let shared = TrajectoryLogger()
    private let queue = DispatchQueue(label: "Qingyu.TrajectoryLogger", qos: .utility)
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        return e
    }()

    static var enabled: Bool {
        get {
            let pref = UserDefaults.standard
            return pref.object(forKey: "trajectoryLogging") == nil ? true : pref.bool(forKey: "trajectoryLogging")
        }
        set { UserDefaults.standard.set(newValue, forKey: "trajectoryLogging") }
    }

    private static func traceFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Plume/traces", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return dir.appendingPathComponent("\(df.string(from: Date())).jsonl")
    }

    func log(taskID: String, round: Int, kind: String, tier: String = "", bundleID: String = "",
             action: String = "", label: String = "", latencyMs: Int = 0,
             verified: Bool? = nil, failureTag: FailureTaxonomy = .none, detail: String = "") {
        guard Self.enabled else { return }
        let iso = ISO8601DateFormatter().string(from: Date())
        let ev = TraceEvent(
            timestamp: iso, taskID: taskID, round: round, kind: kind, tier: tier,
            bundleID: bundleID, action: action, label: String(label.prefix(64)),
            latencyMs: latencyMs, verified: verified, failureTag: failureTag.rawValue,
            detail: String(detail.prefix(240))
        )
        queue.async { [encoder] in
            guard var data = try? encoder.encode(ev) else { return }
            data.append(10)
            let url = Self.traceFileURL()
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) {
                    defer { try? fh.close() }
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                }
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
