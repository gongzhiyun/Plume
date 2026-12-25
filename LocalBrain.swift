import AppKit
import Foundation
import FoundationModels
import os

/// L2 On-device Apple FoundationModels brain (zero third-party dependencies).
/// Pre-warms weights & prompt KV cache in the background at launch so hot single-step AX `#id`
/// decisions run in ~150–450ms with zero screenshots and zero cloud round-trips.
@Generable
struct LocalAXDecision: Sendable {
    @Guide(description: "动作类型：axPress、axSetValue、key 或 escalate")
    var action: String
    @Guide(description: "目标控件编号整数；非 ax 操作填 0")
    var controlID: Int
    @Guide(description: "输入的文本或白名单快捷键；其他情况填空字符串")
    var value: String
    @Guide(description: "简短中文状态说明，最多10字")
    var label: String
    @Guide(description: "确定性打分 1 到 10；拿不准或需看图或多步复杂任务一律填 1")
    var confidence: Int
}

@MainActor
final class LocalBrain {
    static let shared = LocalBrain()

    nonisolated private static let instructions = """
    你是 macOS 桌面极速路由助手。只根据给定的前台窗口和可见 AX 控件编号列表，判断能否用**单步**操作直接完成用户要求。
    规则：
    1. 匹配某个按钮/开关/标签/链接用 action="axPress" 与对应 controlID。
    2. 向明确输入框写入文本用 action="axSetValue"、controlID 与 value。
    3. 明确单步快捷键用 action="key" 与 value（如 cmd+f、cmd+l、return）。
    4. 只要需要多步操作、切换应用、视觉看图、读页面内容、问答或不确定，必须输出 action="escalate" 且 confidence=1。
    """

    private final class SessionBox: @unchecked Sendable {
        let session: LanguageModelSession
        init(_ session: LanguageModelSession) { self.session = session }
    }

    private var readySession: SessionBox?
    private var warming = false
    private var warmTask: Task<Void, Never>?

    private init() {}

    /// Background warm-up at app launch and after each dispatch: keeps a clean prewarmed session ready.
    func prewarm() {
        guard readySession == nil, !warming else { return }
        guard case .available = SystemLanguageModel.default.availability else {
            Perf.log.info("local_brain status=unavailable")
            return
        }
        warming = true
        warmTask = Task { @MainActor [weak self] in
            let start = ContinuousClock.now
            let box = await Task.detached(priority: .utility) {
                let session = LanguageModelSession(instructions: Self.instructions)
                session.prewarm(promptPrefix: Prompt("应用："))
                return SessionBox(session)
            }.value
            guard let self else { return }
            self.warming = false
            self.readySession = box
            Perf.log.info("local_brain status=warmed ms=\(Perf.ms(since: start))")
        }
    }

    /// Zero-AI deterministic AX control matcher (~0.2ms). Works on ALL Macs even when Apple Intelligence
    /// (`FoundationModels`) is unavailable, resolving unambiguous button clicks, toggle flips, and field writes directly.
    nonisolated static func matchDeterministicAX(request: String, ui: Desktop.UISnapshot) -> Step? {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 48, !ui.items.isEmpty else { return nil }
        if trimmed.contains(#/(?i)然后|并且|接着|之后|付款|支付|购买|下单|转账|永久删除|彻底删除|清空废纸篓|抹掉|格式化|卸载|注销|密码|pay|delete|wipe|erase/#) {
            return nil
        }

        func norm(_ s: String) -> String {
            s.replacingOccurrences(of: "…", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }

        func uniqueMatch(label needle: String, in pool: [Desktop.UISnapshot.ControlMeta]) -> Desktop.UISnapshot.ControlMeta? {
            let n = norm(needle)
            guard !n.isEmpty else { return nil }
            let exact = pool.filter { norm($0.label) == n }
            if exact.count == 1 { return exact[0] }
            if exact.isEmpty && n.count >= 2 {
                let tight = pool.filter {
                    let l = norm($0.label)
                    return !l.isEmpty && (l == n || (l.contains(n) && l.count <= n.count + 3))
                }
                if tight.count == 1 { return tight[0] }
            }
            return nil
        }

        // 1. Direct click/press on a visible control by label: "点发送" / "点击「确定」" / "点一下取消"
        if let m = trimmed.wholeMatch(of: #/^(?:请)?(?:帮我)?(?:点击|点一下|按一下|点)\s*(?:按钮|开关|标签|链接)?\s*[「“"']?([^「」“”"'\s][^「」“”"']{0,20}?)[」”"']?(?:按钮|标签)?[。！!]?$/#) {
            let target = String(m.1)
            if let hit = uniqueMatch(label: target, in: ui.items) {
                return Step(
                    action: .ax, text: "点击「\(String(hit.label.prefix(10)))」",
                    x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                    id: hit.id, op: "press", value: nil, key: nil, bundle: nil, site: nil, targetText: nil,
                    confirm: nil, openOnly: nil, actionOnly: true, steps: nil
                )
            }
        }

        // 2. Direct toggle on/off for visible AXSwitch / AXCheckBox controls (respecting current [开]/[关] state).
        if let m = trimmed.wholeMatch(of: #/^(?:请)?(?:帮我)?(?:把)?(打开|开启|关闭|关掉|切换)\s*[「“"']?([^「」“”"']{1,20}?)[」”"']?(?:开关|选项)?[。！!]?$/#) {
            let verb = String(m.1)
            let target = String(m.2)
            let toggles = ui.items.filter { $0.kind == "开关" || $0.kind == "选项" }
            if let hit = uniqueMatch(label: target, in: toggles) {
                let wantOn = (verb == "打开" || verb == "开启")
                let wantOff = (verb == "关闭" || verb == "关掉")
                if wantOn && hit.state == "[开]" {
                    return Step(
                        action: .answer, text: "「\(hit.label)」已经是开启状态。",
                        x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                        id: nil, op: nil, value: nil, key: nil, bundle: nil, site: nil, targetText: nil,
                        confirm: nil, openOnly: nil, actionOnly: nil, steps: nil
                    )
                }
                if wantOff && hit.state == "[关]" {
                    return Step(
                        action: .answer, text: "「\(hit.label)」已经是关闭状态。",
                        x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                        id: nil, op: nil, value: nil, key: nil, bundle: nil, site: nil, targetText: nil,
                        confirm: nil, openOnly: nil, actionOnly: nil, steps: nil
                    )
                }
                return Step(
                    action: .ax, text: "\(verb)「\(String(hit.label.prefix(9)))」",
                    x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                    id: hit.id, op: "press", value: nil, key: nil, bundle: nil, site: nil, targetText: nil,
                    confirm: nil, openOnly: nil, actionOnly: true, steps: nil
                )
            }
        }

        // 3. Direct field write: "在搜索框输入夏日海岸" / "在「标题」输入框写周报"
        if let m = trimmed.wholeMatch(of: #/^(?:请)?(?:帮我)?在?\s*[「“"']?([^「」“”"']{1,16}?)[」”"']?\s*(?:里|中)?(?:输入|填入|填写)\s*[「“"']?([^「」“”"']{1,60})[」”"']?[。！!]?$/#) {
            let fieldHint = String(m.1)
            let val = String(m.2).trimmingCharacters(in: .whitespacesAndNewlines)
            let inputs = ui.items.filter { $0.kind == "搜索框" || $0.kind == "输入框" }
            let hit: Desktop.UISnapshot.ControlMeta?
            if fieldHint == "搜索框" {
                let searchFields = inputs.filter { $0.kind == "搜索框" || norm($0.label).contains("搜") || norm($0.label).contains("search") }
                hit = searchFields.count == 1 ? searchFields[0] : nil
            } else if fieldHint == "输入框" {
                hit = inputs.count == 1 ? inputs[0] : nil
            } else {
                hit = uniqueMatch(label: fieldHint.replacing(#/(?:输入框|搜索框)$/#, with: ""), in: inputs)
            }
            if let hit, !val.isEmpty {
                return Step(
                    action: .ax, text: "输入「\(String(val.prefix(8)))」",
                    x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                    id: hit.id, op: "setValue", value: val, key: nil, bundle: nil, site: nil, targetText: nil,
                    confirm: nil, openOnly: nil, actionOnly: true, steps: nil
                )
            }
        }
        return nil
    }

    /// Attempts a fast on-device AX `#id` decision (< 1ms deterministic pre-pass, then < 850ms FoundationModels).
    /// Returns `nil` immediately if not ready, uncertain, multi-step, or visual, so L3 cloud execution is never delayed.
    func tryDecide(request: String, app: NSRunningApplication?, ui: Desktop.UISnapshot) async -> Step? {
        if let direct = Self.matchDeterministicAX(request: request, ui: ui) {
            Perf.log.info("local_brain hit kind=deterministic_ax action=\(direct.action.rawValue, privacy: .public)")
            return direct
        }
        guard let box = readySession else { return nil }
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 42, ui.controls.count >= 2 else { return nil }
        // Guard against visual Q&A, multi-step chains, app launches, or destructive intents.
        if trimmed.contains(#/(?i)然后|并且|接着|之后|再|打开|启动|切到|看|图|颜色|画面|截图|分析|翻译|解释|总结|概括|什么|为什么|在哪|付款|支付|购买|转账|删除|清空|废纸篓|抹掉|卸载|注销|密码/#) {
            return nil
        }

        // Consume the prewarmed session and immediately prewarm a fresh standby session for the next request.
        readySession = nil
        defer { prewarm() }

        let start = ContinuousClock.now
        let appName = app?.localizedName ?? ""
        let winTitle = ui.windowTitle ?? ""
        let focus = ui.focus ?? "无"
        let controlsText = ui.controls.prefix(28).joined(separator: "｜")
        let promptText = "应用：\(appName)\n窗口：\(winTitle)\n焦点：\(focus)\n控件：\(controlsText)\n用户：\(trimmed)"

        let decision: LocalAXDecision? = await withCheckedContinuation { continuation in
            let done = OSAllocatedUnfairLock(initialState: false)
            func finish(_ val: LocalAXDecision?) {
                let first = done.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if first { continuation.resume(returning: val) }
            }

            let timeout = Task.detached(priority: .userInitiated) {
                try? await Task.sleep(for: .milliseconds(850))
                finish(nil)
            }
            Task.detached(priority: .userInitiated) {
                do {
                    let opts = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 48)
                    let resp = try await box.session.respond(
                        to: promptText,
                        generating: LocalAXDecision.self,
                        includeSchemaInPrompt: false,
                        options: opts
                    )
                    timeout.cancel()
                    finish(resp.content)
                } catch {
                    timeout.cancel()
                    finish(nil)
                }
            }
        }

        let ms = Perf.ms(since: start)
        guard let decision, decision.confidence >= 8 else {
            Perf.log.info("local_brain miss ms=\(ms) conf=\(decision?.confidence ?? 0)")
            return nil
        }

        let cleanLabel = decision.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = cleanLabel.isEmpty ? "已执行" : String(cleanLabel.prefix(14))

        switch decision.action.lowercased() {
        case "axpress":
            guard ui.items.contains(where: { $0.id == decision.controlID }) else { return nil }
            Perf.log.info("local_brain hit action=axPress id=\(decision.controlID) ms=\(ms) conf=\(decision.confidence)")
            return Step(
                action: .ax, text: label, x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                id: decision.controlID, op: "press",
                value: nil, key: nil, bundle: nil, site: nil, targetText: nil,
                confirm: nil, openOnly: nil, actionOnly: true, steps: nil
            )
        case "axsetvalue":
            let val = decision.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty, ui.items.contains(where: { $0.id == decision.controlID }) else { return nil }
            Perf.log.info("local_brain hit action=axSetValue id=\(decision.controlID) ms=\(ms) conf=\(decision.confidence)")
            return Step(
                action: .ax, text: label, x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                id: decision.controlID, op: "setValue",
                value: val, key: nil, bundle: nil, site: nil, targetText: nil,
                confirm: nil, openOnly: nil, actionOnly: true, steps: nil
            )
        case "key":
            let k = decision.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Desktop.shortcuts[k] != nil else { return nil }
            Perf.log.info("local_brain hit action=key key=\(k, privacy: .public) ms=\(ms) conf=\(decision.confidence)")
            return Step(
                action: .key, text: label, x: nil, y: nil, w: nil, h: nil, x2: nil, y2: nil, dy: nil,
                id: nil, op: nil,
                value: nil, key: k, bundle: nil, site: nil, targetText: nil,
                confirm: nil, openOnly: nil, actionOnly: true, steps: nil
            )
        default:
            return nil
        }
    }
}
