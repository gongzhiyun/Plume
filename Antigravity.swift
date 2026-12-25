import Foundation
import Darwin

struct Notice: LocalizedError {
    let message: String
    let retryableParse: Bool
    let resetsSession: Bool
    init(_ message: String, retryableParse: Bool = false, resetsSession: Bool = false) {
        self.message = message
        self.retryableParse = retryableParse
        self.resetsSession = resetsSession
    }
    var errorDescription: String? { message }
}

struct Step: Decodable, Sendable {
    enum Action: String, Decodable, Sendable {
        case answer, point, circle, note, clear, screen, inspect, look, clarify
        case click, doubleClick, rightClick, drag, scroll, type, key, open, wait, ax
        case plan, memo, find, read, menu
        case browserTabs, browserRead, browserAct, browserNav
        case native
        case batch
    }
    let action: Action
    let text: String?
    var label: String { text ?? "" }
    let x, y, w, h, x2, y2, dy: Double?
    let id: Int?
    let op: String?
    let value, key, bundle, site, targetText: String?
    let confirm, openOnly, actionOnly: Bool?
    let steps: [Step]?

    // Extended v2 cognitive, perception, and hybrid bridge fields (all optional for full backward compatibility).
    let query: String?
    let role: String?
    let scope: String?
    let selector: String?
    let domId: Int?
    let tabIndex: Int?
    let url: String?
    let service: String?
    let path: String?
    let title: String?
    let body: String?
    let date: String?
    let expect: String?
    let memoKey: String?
    let memoValue: String?
    let planSteps: [String]?
    let criteria: [String]?
    let options: [String]?
    let doneSubgoal: Int?

    init(
        action: Action,
        text: String? = nil,
        x: Double? = nil, y: Double? = nil, w: Double? = nil, h: Double? = nil,
        x2: Double? = nil, y2: Double? = nil, dy: Double? = nil,
        id: Int? = nil, op: String? = nil,
        value: String? = nil, key: String? = nil, bundle: String? = nil, site: String? = nil, targetText: String? = nil,
        confirm: Bool? = nil, openOnly: Bool? = nil, actionOnly: Bool? = nil,
        steps: [Step]? = nil,
        query: String? = nil, role: String? = nil, scope: String? = nil,
        selector: String? = nil, domId: Int? = nil, tabIndex: Int? = nil, url: String? = nil,
        service: String? = nil, path: String? = nil, title: String? = nil, body: String? = nil, date: String? = nil,
        expect: String? = nil, memoKey: String? = nil, memoValue: String? = nil,
        planSteps: [String]? = nil, criteria: [String]? = nil, options: [String]? = nil, doneSubgoal: Int? = nil
    ) {
        self.action = action
        self.text = text
        self.x = x; self.y = y; self.w = w; self.h = h
        self.x2 = x2; self.y2 = y2; self.dy = dy
        self.id = id; self.op = op
        self.value = value; self.key = key; self.bundle = bundle; self.site = site; self.targetText = targetText
        self.confirm = confirm; self.openOnly = openOnly; self.actionOnly = actionOnly
        self.steps = steps
        self.query = query; self.role = role; self.scope = scope
        self.selector = selector; self.domId = domId; self.tabIndex = tabIndex; self.url = url
        self.service = service; self.path = path; self.title = title; self.body = body; self.date = date
        self.expect = expect; self.memoKey = memoKey; self.memoValue = memoValue
        self.planSteps = planSteps; self.criteria = criteria; self.options = options; self.doneSubgoal = doneSubgoal
    }

    static let batchAllowed: Set<Action> = [
        .ax, .click, .doubleClick, .rightClick, .drag, .scroll, .type, .key, .wait,
        .plan, .memo, .menu, .browserAct, .browserNav
    ]

    static let terminalActions: Set<Action> = [
        .answer, .point, .circle, .note, .clear, .screen, .inspect, .look, .clarify,
        .find, .read, .browserTabs, .browserRead, .native
    ]

    static let inlineMetaActions: Set<Action> = [.plan, .memo]

    func merging(confirm: Bool? = nil, actionOnly: Bool? = nil) -> Step {
        Step(action: action, text: text, x: x, y: y, w: w, h: h, x2: x2, y2: y2, dy: dy,
             id: id, op: op,
             value: value, key: key, bundle: bundle, site: site, targetText: targetText,
             confirm: confirm ?? self.confirm, openOnly: openOnly,
             actionOnly: actionOnly ?? self.actionOnly, steps: steps,
             query: query, role: role, scope: scope,
             selector: selector, domId: domId, tabIndex: tabIndex, url: url,
             service: service, path: path, title: title, body: body, date: date,
             expect: expect, memoKey: memoKey, memoValue: memoValue,
             planSteps: planSteps, criteria: criteria, options: options, doneSubgoal: doneSubgoal)
    }

    static func validateBatch(_ step: Step) throws -> [Step] {
        let invalid = Notice("没能识别 Helium 的操作，已停止。请换个说法。", retryableParse: true, resetsSession: true)
        guard let substeps = step.steps, let first = substeps.first, substeps.count <= 6,
              substeps.allSatisfy({ !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw invalid
        }
        if first.action == .open {
            // A window switch invalidates every coordinate from the previous frame.
            let keys = substeps.dropFirst()
            guard first.bundle != nil, first.site == nil, first.openOnly != true,
                  keys.first?.action == .key, let shortcut = keys.first?.key?.lowercased(),
                  ["cmd+f", "cmd+l", "cmd+n", "cmd+t"].contains(shortcut),
                  keys.allSatisfy({ $0.action == .key || $0.action == .type }) else { throw invalid }
        } else if !substeps.allSatisfy({ batchAllowed.contains($0.action) }) {
            throw invalid
        }
        var result = substeps
        if step.confirm == true || (step.needsConfirmation && !result.contains(where: \.needsConfirmation)) {
            result[0] = result[0].merging(confirm: true)
        }
        if step.finishesOnInput, let lastIndex = result.indices.last {
            result[lastIndex] = result[lastIndex].merging(actionOnly: true)
        }
        return result
    }

    static func parse(_ response: String) throws -> [Step] {
        let clean = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = clean.components(separatedBy: .newlines)
        let fenced = ["```", "```json"].contains(lines.first?.lowercased()) && lines.last == "```"
        let json = fenced ? lines.dropFirst().dropLast().joined(separator: "\n") : clean
        let invalid = Notice("没能识别 Helium 的操作，已停止。请换个说法。", retryableParse: true, resetsSession: true)
        guard let start = json.firstIndex(of: "{"), let end = json.lastIndex(of: "}"), start < end,
              let step = try? JSONDecoder().decode(Step.self, from: Data(json[start...end].utf8)) else {
            throw invalid
        }
        // Prose may quote an example command. Only accept embedded objects for display-only replies.
        if ![.answer, .point, .note, .circle, .clear].contains(step.action),
           json.trimmingCharacters(in: .whitespacesAndNewlines) != json[start...end] { throw invalid }
        if ![.clear, .plan, .memo, .browserTabs, .browserRead].contains(step.action)
            && step.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw invalid
        }
        if step.action == .batch {
            return try validateBatch(step)
        }
        return [step]
    }

    // Only raw input requests can finish on dispatch. Outcomes still require a new observation.
    var finishesOnInput: Bool {
        guard actionOnly == true, !needsConfirmation else { return false }
        if action == .batch, let steps {
            return !steps.contains { $0.action == .wait || $0.needsConfirmation }
        }
        return Self.batchAllowed.contains(action) && action != .wait
    }

    var needsConfirmation: Bool {
        if confirm == true { return true }
        let inspected = targetText.map { "\(label) \($0)" } ?? label
        if ["付款", "支付", "购买", "下单", "转账", "永久删除", "彻底删除", "清空废纸篓", "移到废纸篓",
            "删除文件", "覆盖文件", "格式化", "抹掉", "卸载", "注销账号"].contains(where: inspected.contains) { return true }
        return inspected.contains(#/(?i)\b(pay|payment|purchase|buy|checkout|transfer|erase|format|wipe|uninstall|empty trash|permanently delete)\b/#)
    }

    func repeats(_ other: Step) -> Bool {
        guard action == other.action else { return false }
        switch action {
        case .batch:
            guard let a = steps, let b = other.steps, a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.repeats($1) }
        case .open: return bundle == other.bundle && site == other.site
        case .ax: return id == other.id && op == other.op && value == other.value
        case .type: return value == other.value
        case .key: return key?.lowercased() == other.key?.lowercased()
        case .menu, .find: return query?.lowercased() == other.query?.lowercased() && role == other.role
        case .browserAct: return domId == other.domId && selector == other.selector && op == other.op && value == other.value
        case .browserNav: return tabIndex == other.tabIndex && url == other.url && op == other.op
        case .native: return service == other.service && op == other.op && query == other.query && path == other.path
        default:
            func near(_ a: Double?, _ b: Double?) -> Bool {
                guard let a, let b else { return a == b }
                return abs(a - b) <= 4
            }
            let normTargetA = targetText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normTargetB = other.targetText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normTargetA == normTargetB
                && near(x, other.x) && near(y, other.y) && near(x2, other.x2) && near(y2, other.y2)
                && dy?.sign == other.dy?.sign
        }
    }

    /// Incrementally extracts the decoded `text` string while an `"action":"answer"` JSON object is streaming.
    static func partialAnswer(from raw: String) -> String? {
        guard let actionPos = raw.range(of: "\"action\"") else { return nil }
        let afterAction = raw[actionPos.upperBound...]
        guard let colon = afterAction.firstIndex(of: ":") else { return nil }
        let valStart = afterAction[afterAction.index(after: colon)...].drop(while: { $0.isWhitespace })
        guard valStart.hasPrefix("\"answer\"") else { return nil }

        guard let textKey = raw.range(of: "\"text\"") else { return nil }
        let afterKey = raw[textKey.upperBound...]
        guard let textColon = afterKey.firstIndex(of: ":") else { return nil }
        let afterColon = afterKey[afterKey.index(after: textColon)...].drop(while: { $0.isWhitespace })
        guard afterColon.first == "\"" else { return nil }

        var idx = afterColon.index(after: afterColon.startIndex)
        let end = afterColon.endIndex
        var out = ""
        out.reserveCapacity(afterColon.count)

        while idx < end {
            let ch = afterColon[idx]
            if ch == "\"" { break }
            if ch == "\\" {
                let next = afterColon.index(after: idx)
                guard next < end else { break }
                switch afterColon[next] {
                case "\"": out.append("\""); idx = afterColon.index(after: next)
                case "\\": out.append("\\"); idx = afterColon.index(after: next)
                case "/": out.append("/"); idx = afterColon.index(after: next)
                case "n": out.append("\n"); idx = afterColon.index(after: next)
                case "r": out.append("\r"); idx = afterColon.index(after: next)
                case "t": out.append("\t"); idx = afterColon.index(after: next)
                case "b": out.append("\u{08}"); idx = afterColon.index(after: next)
                case "f": out.append("\u{0C}"); idx = afterColon.index(after: next)
                case "u":
                    let hexStart = afterColon.index(after: next)
                    guard let hexEnd = afterColon.index(hexStart, offsetBy: 4, limitedBy: end),
                          let code = UInt16(afterColon[hexStart..<hexEnd], radix: 16) else {
                        return out.isEmpty ? nil : out
                    }
                    if (0xD800...0xDBFF).contains(code) {
                        guard let pairEnd = afterColon.index(hexEnd, offsetBy: 6, limitedBy: end),
                              afterColon[hexEnd] == "\\",
                              afterColon[afterColon.index(after: hexEnd)] == "u" else {
                            return out.isEmpty ? nil : out
                        }
                        let lowStart = afterColon.index(hexEnd, offsetBy: 2)
                        if let low = UInt16(afterColon[lowStart..<pairEnd], radix: 16),
                           (0xDC00...0xDFFF).contains(low) {
                            let scalarVal = 0x10000 + (UInt32(code - 0xD800) << 10) + UInt32(low - 0xDC00)
                            if let scalar = UnicodeScalar(scalarVal) { out.append(Character(scalar)) }
                        }
                        idx = pairEnd
                    } else {
                        if let scalar = UnicodeScalar(code) { out.append(Character(scalar)) }
                        idx = hexEnd
                    }
                default:
                    out.append(afterColon[next])
                    idx = afterColon.index(after: next)
                }
            } else {
                out.append(ch)
                idx = afterColon.index(after: idx)
            }
        }
        return out.isEmpty ? nil : out
    }
}

/// Incrementally extracts validated NDJSON action objects as chunks stream in.
/// Stops emitting immediately if prose precedes JSON so untrusted quoted commands are never auto-dispatched.
private struct StreamStepParser {
    private var buffer = ""
    private var cursorOffset = 0
    private var poisoned = false
    private var openedApp = false
    private var finishedSequence = false
    private(set) var emittedCount = 0

    mutating func append(_ chunk: String) -> [Step] {
        buffer += chunk
        guard !poisoned, !finishedSequence, emittedCount < 6 else { return [] }

        var emitted: [Step] = []
        let bytes = Array(buffer.utf8)

        while cursorOffset < bytes.count, !poisoned, !finishedSequence, emittedCount < 6 {
            // Skip ASCII whitespace between JSON objects.
            while cursorOffset < bytes.count, [9, 10, 13, 32].contains(bytes[cursorOffset]) {
                cursorOffset += 1
            }
            guard cursorOffset < bytes.count else { break }

            // Allow an optional leading ``` / ```json fence or trailing ``` fence.
            if bytes[cursorOffset] == 96 { // '`'
                guard let nl = bytes[cursorOffset...].firstIndex(of: 10) else { break }
                let line = String(decoding: bytes[cursorOffset..<nl], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if line == "```" || line == "```json" {
                    cursorOffset = nl + 1
                    continue
                }
                poisoned = true
                break
            }

            guard bytes[cursorOffset] == 123 else { // '{'
                poisoned = true
                break
            }

            // Scan for a balanced top-level JSON object respecting strings and escapes.
            var depth = 0
            var inString = false
            var escaped = false
            var endOffset: Int?
            var i = cursorOffset
            while i < bytes.count {
                let b = bytes[i]
                if inString {
                    if escaped {
                        escaped = false
                    } else if b == 92 { // '\'
                        escaped = true
                    } else if b == 34 { // '"'
                        inString = false
                    }
                } else {
                    if b == 34 { // '"'
                        inString = true
                    } else if b == 123 { // '{'
                        depth += 1
                    } else if b == 125 { // '}'
                        depth -= 1
                        if depth == 0 {
                            endOffset = i
                            break
                        }
                    }
                }
                i += 1
            }

            guard let end = endOffset else { break } // Incomplete JSON object; wait for more chunks.
            let slice = Data(bytes[cursorOffset...end])
            cursorOffset = end + 1

            guard let step = try? JSONDecoder().decode(Step.self, from: slice) else {
                poisoned = true
                break
            }
            if ![.clear, .plan, .memo, .browserTabs, .browserRead].contains(step.action)
                && step.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                poisoned = true
                break
            }

            if step.action == .batch {
                guard emittedCount == 0, let batchSteps = try? Step.validateBatch(step) else {
                    finishedSequence = true
                    break
                }
                emitted.append(contentsOf: batchSteps)
                emittedCount += batchSteps.count
                finishedSequence = true
                break
            }

            // Allow inline cognitive metadata (`plan` / `memo`) before any main action in the same turn.
            if Step.inlineMetaActions.contains(step.action) {
                emitted.append(step)
                continue
            }

            if emittedCount == 0 {
                emitted.append(step)
                emittedCount = 1
                if step.action == .open {
                    if step.bundle != nil && step.site == nil && step.openOnly != true {
                        openedApp = true
                    } else {
                        finishedSequence = true
                    }
                } else if Step.terminalActions.contains(step.action) || step.action == .wait {
                    finishedSequence = true
                }
            } else {
                if openedApp {
                    if emittedCount == 1 {
                        guard step.action == .key,
                              let shortcut = step.key?.lowercased(),
                              ["cmd+f", "cmd+l", "cmd+n", "cmd+t"].contains(shortcut) else {
                            finishedSequence = true
                            break
                        }
                    } else {
                        guard step.action == .key || step.action == .type else {
                            finishedSequence = true
                            break
                        }
                    }
                } else {
                    guard Step.batchAllowed.contains(step.action) else {
                        finishedSequence = true
                        break
                    }
                }
                emitted.append(step)
                emittedCount += 1
            }
        }
        return emitted
    }
}

private struct RPCResult: Sendable {
    let sessionID: String?
    let availableModelIDs: [String]
    let stopReason: String?
}

private enum InboundEvent: Sendable {
    case unauthorizedRequest
    case messageChunk(sessionID: String?, text: String)
    case modelConfig(sessionID: String?, value: String)
    case toolCall(sessionID: String?)
    case response(id: Int, result: Result<RPCResult, Notice>)
}

// Persistent ACP process with lightweight session resets (~25ms vs ~2.8s cold start)
// and unified-context System 1 / System 2 brain tier switching.
// Only the local UI can accept or perform a desktop step.
@MainActor
final class Antigravity {
    enum BrainTier: String, Sendable {
        case fast      // System 1: rapid reflex & routine UI execution
        case balanced  // System 1.5: medium reasoning & mild recovery
        case deep      // System 2: planning, cross-app synthesis, reflection & goal critic
    }

    static var dualBrainMode: Bool {
        get {
            let pref = UserDefaults.standard
            return pref.object(forKey: "dualBrainMode") == nil ? true : pref.bool(forKey: "dualBrainMode")
        }
        set { UserDefaults.standard.set(newValue, forKey: "dualBrainMode") }
    }

    private let writer = DispatchQueue(label: "Qingyu.ACP.write", qos: .userInitiated)
    private let readerQueue = DispatchQueue(label: "Qingyu.ACP.read", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var processTask: Task<Void, Error>?
    private var sessionTask: Task<String, Error>?
    private var sessionGeneration = 0
    private var pending: [Int: (continuation: CheckedContinuation<RPCResult, Error>, timeout: Task<Void, Never>)] = [:]
    private var requestID = 0
    private var activeSessionID: String?
    private var standbySessionID: String?
    private var standbyModelID: String?
    private var standbyTask: Task<Void, Never>?
    private var activePromptID: Int?
    private var sessionConfigured = false
    private var sessionDirty = false
    private var currentTier: BrainTier = .fast
    private var currentModelID: String = "gemini-helium-low"
    private var availableModels: Set<String> = []
    private var orderedAvailableModels: [String] = []
    private var reply = ""
    private var lastStreamed = ""
    private var previewTask: Task<Void, Never>?
    private var streamParser: StreamStepParser?
    private var onStreamSteps: (([Step]) -> Void)?
    private var promptStartedAt: ContinuousClock.Instant?
    private var firstChunkAt: ContinuousClock.Instant?
    private var firstStepAt: ContinuousClock.Instant?
    private var onPartialAnswer: ((String) -> Void)? {
        didSet {
            previewTask?.cancel()
            previewTask = nil
            lastStreamed = ""
        }
    }

    var activeModelDisplayName: String {
        if Self.dualBrainMode {
            let fast = resolveModelID(for: .fast)
            let deep = resolveModelID(for: .deep)
            if fast != deep {
                return "双脑 · \(shortModelName(fast)) / \(shortModelName(deep))"
            }
        }
        return shortModelName(currentModelID)
    }

    private func shortModelName(_ id: String) -> String {
        id.replacingOccurrences(of: "gemini-", with: "")
            .split(separator: "-")
            .map { $0.capitalized }
            .joined(separator: " ")
    }

    func resolveModelID(for tier: BrainTier) -> String {
        let effectiveTier: BrainTier = (!Self.dualBrainMode && tier == .deep) ? .balanced : tier
        let candidates: [String]
        switch effectiveTier {
        case .fast:
            candidates = ["gemini-helium-low", "gemini-helium-medium", "gemini-flash", "gemini-hydrogen-low"]
        case .balanced:
            candidates = ["gemini-helium-medium", "gemini-helium-high", "gemini-neon-low", "gemini-helium-low"]
        case .deep:
            candidates = [
                "gemini-helium-high", "gemini-neon-medium", "gemini-neon-high",
                "gemini-helium-xhigh", "gemini-carbon-medium", "gemini-helium-medium", "gemini-helium-low"
            ]
        }
        for id in candidates where availableModels.contains(id) {
            return id
        }
        if availableModels.contains(currentModelID) { return currentModelID }
        return orderedAvailableModels.first ?? "gemini-helium-low"
    }

    private var directory: URL { Bundle.main.resourceURL! }

    /// Fast session reset (~25ms): cancels/closes the current session while keeping the warm `agy acp` process alive.
    func reset(rewarm: Bool = true) {
        if let promptID = activePromptID {
            activePromptID = nil
            failPending(promptID, with: CancellationError())
            if let sid = activeSessionID {
                sendNotification("session/cancel", ["sessionId": sid])
            }
        }
        onPartialAnswer = nil
        onStreamSteps = nil
        streamParser = nil
        reply = ""

        // If the current or in-flight session has never been prompted, keep it warm instead of discarding it.
        if !sessionDirty {
            if rewarm, sessionTask == nil { _ = prepare() }
            return
        }

        if let sid = activeSessionID {
            sendFireAndForget("session/close", ["sessionId": sid])
        }
        sessionTask?.cancel()
        sessionTask = nil
        activeSessionID = nil
        sessionConfigured = false
        sessionDirty = false

        if rewarm {
            if let spare = standbySessionID {
                let spareModel = standbyModelID ?? resolveModelID(for: .fast)
                standbySessionID = nil
                standbyModelID = nil
                activeSessionID = spare
                currentTier = .fast
                currentModelID = spareModel
                sessionConfigured = true
                sessionDirty = false
                sessionTask = Task { spare }
                prewarmStandby()
            } else {
                _ = prepare()
            }
        }
    }

    /// 0ms session rotation to a pre-warmed clean standby session to shed stale screenshot KV cache
    /// while preserving full TaskState via rolling context injection.
    @discardableResult
    func rotateToStandby() -> Bool {
        guard activePromptID == nil, let spare = standbySessionID else { return false }
        if let old = activeSessionID {
            sendFireAndForget("session/close", ["sessionId": old])
        }
        let spareModel = standbyModelID ?? resolveModelID(for: .fast)
        standbySessionID = nil
        standbyModelID = nil
        activeSessionID = spare
        currentTier = .fast
        currentModelID = spareModel
        sessionConfigured = true
        sessionDirty = false
        sessionTask = Task { spare }
        prewarmStandby()
        Perf.log.info("acp_rotate_standby ok=true")
        return true
    }

    private func prewarmStandby() {
        guard standbySessionID == nil, standbyTask == nil,
              let process, process.isRunning, sessionConfigured else { return }
        let gen = sessionGeneration
        let targetModel = resolveModelID(for: .fast)
        standbyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.standbyTask = nil }
            do {
                let result = try await self.request("session/new", ["cwd": self.directory.path, "mcpServers": []], timeoutSeconds: 20)
                guard !Task.isCancelled, self.sessionGeneration == gen, let sid = result.sessionID else {
                    if let sid = result.sessionID {
                        self.sendFireAndForget("session/close", ["sessionId": sid])
                    }
                    return
                }
                _ = try await self.request("session/set_model", ["sessionId": sid, "modelId": targetModel], timeoutSeconds: 20)
                guard !Task.isCancelled, self.sessionGeneration == gen else {
                    self.sendFireAndForget("session/close", ["sessionId": sid])
                    return
                }
                self.standbySessionID = sid
                self.standbyModelID = targetModel
            } catch {
                // Standby pre-warm is strictly best-effort; main flow falls back seamlessly.
            }
        }
    }

    /// Terminates the underlying `agy acp` process (used on app quit, fatal protocol error, or disconnect).
    func terminate(_ error: Error = CancellationError()) {
        sessionGeneration += 1
        standbyTask?.cancel()
        standbyTask = nil
        standbySessionID = nil
        standbyModelID = nil
        sessionTask?.cancel()
        sessionTask = nil
        processTask?.cancel()
        processTask = nil
        if let input { writer.async { try? input.close() } }
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        activeSessionID = nil
        activePromptID = nil
        sessionConfigured = false
        sessionDirty = false
        onPartialAnswer = nil
        onStreamSteps = nil
        streamParser = nil
        reply = ""
        failAllPending(with: error)
    }

    private func failPending(_ id: Int, with error: Error) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeout.cancel()
        entry.continuation.resume(throwing: error)
    }

    private func failAllPending(with error: Error) {
        let all = pending
        pending.removeAll()
        for (_, entry) in all {
            entry.timeout.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func launch() throws {
        let task = Process()
        let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy")
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw Notice("找不到 Antigravity CLI，请先安装 Google 官方 agy。")
        }
        task.executableURL = cli
        task.currentDirectoryURL = directory
        task.arguments = ["acp", "--agent", "qingyu-bar", "--sandbox", "--disable-telemetry",
                          "--include-default-customizations=false"]
        var environment = ProcessInfo.processInfo.environment
        for name in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
                     "GOOGLE_GENAI_USE_VERTEXAI", "GOOGLE_GENAI_USE_GCA"] {
            environment[name] = nil
        }
        task.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        try task.run()
        process = task
        input = stdin.fileHandleForWriting
        let output = stdout.fileHandleForReading
        readerQueue.async { [weak self] in
            var buffer = Data()
            buffer.reserveCapacity(16384)
            // Read one available pipe chunk. FileHandle.read(upToCount:) can wait for a full buffer here.
            var bytes = [UInt8](repeating: 0, count: 16384)
            while true {
                let count = bytes.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: bytes.prefix(count))
                var scanStart = buffer.startIndex
                var batch: [InboundEvent] = []
                while let nl = buffer[scanStart...].firstIndex(of: 10) {
                    let lineData = buffer[scanStart..<nl]
                    scanStart = buffer.index(after: nl)
                    if !lineData.isEmpty,
                       let event = Self.parseLine(Data(lineData)) {
                        batch.append(event)
                    }
                }
                if scanStart > buffer.startIndex {
                    buffer.removeSubrange(buffer.startIndex..<scanStart)
                }
                if !batch.isEmpty {
                    let events = batch
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            for event in events {
                                self.handle(event, from: task)
                            }
                        }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.disconnected(task)
                }
            }
        }
    }

    nonisolated private static func parseLine(_ data: Data) -> InboundEvent? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let method = message["method"] as? String {
            if message["id"] != nil { return .unauthorizedRequest }
            guard method == "session/update",
                  let params = message["params"] as? [String: Any],
                  let update = params["update"] as? [String: Any] else { return nil }
            let sid = params["sessionId"] as? String
            switch update["sessionUpdate"] as? String {
            case "agent_message_chunk":
                if let content = update["content"] as? [String: Any],
                   let text = content["text"] as? String, !text.isEmpty {
                    return .messageChunk(sessionID: sid, text: text)
                }
            case "config_option_update":
                if let options = update["configOptions"] as? [[String: Any]],
                   let selected = options.first(where: { $0["id"] as? String == "model" }),
                   let value = selected["currentValue"] as? String {
                    return .modelConfig(sessionID: sid, value: value)
                }
            case "tool_call":
                return .toolCall(sessionID: sid)
            default: break
            }
            return nil
        }

        guard let id = message["id"] as? Int else { return nil }
        if let result = message["result"] as? [String: Any] {
            let sid = result["sessionId"] as? String
            let stopReason = result["stopReason"] as? String
            let models = (result["models"] as? [String: Any])?["availableModels"] as? [[String: Any]]
            let ids = models?.compactMap { $0["modelId"] as? String } ?? []
            return .response(id: id, result: .success(RPCResult(sessionID: sid, availableModelIDs: ids, stopReason: stopReason)))
        } else {
            let reason = (message["error"] as? [String: Any])?["message"] as? String ?? ""
            let lower = reason.lowercased()
            let text: String
            if lower.contains("quota") || lower.contains("exhaust") || lower.contains("429") {
                text = "Helium 额度暂时用尽，请在 Antigravity 查看恢复时间。"
            } else if lower.contains("auth") || lower.contains("login") || lower.contains("sign in") {
                text = "请在 Antigravity 中登录订阅账号，然后再试。"
            } else {
                text = "Antigravity 请求失败。" + String(reason.prefix(140))
            }
            return .response(id: id, result: .failure(Notice(text, resetsSession: true)))
        }
    }

    private func disconnected(_ task: Process) {
        if process === task { terminate(Notice("Antigravity 已断开，请重试或检查登录状态。")) }
    }

    private func enqueuePacket(_ packet: Data, for task: Process, handle: FileHandle) {
        writer.async { [weak self] in
            do { try handle.write(contentsOf: packet) }
            catch { Task { @MainActor in self?.disconnected(task) } }
        }
    }

    private func sendNotification(_ method: String, _ params: [String: Any]) {
        guard let input, let process, process.isRunning else { return }
        guard var packet = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": method, "params": params
        ]) else { return }
        packet.append(10)
        enqueuePacket(packet, for: process, handle: input)
    }

    private func sendFireAndForget(_ method: String, _ params: [String: Any]) {
        guard let input, let process, process.isRunning else { return }
        requestID += 1
        let id = requestID
        guard var packet = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": method, "params": params
        ]) else { return }
        packet.append(10)
        enqueuePacket(packet, for: process, handle: input)
    }

    private func nextRequestID() -> Int {
        requestID += 1
        return requestID
    }

    private func sendRequest(id: Int, packet: Data, timeoutSeconds: Int = 55) async throws -> RPCResult {
        try Task.checkCancellation()
        guard let input, let process, process.isRunning else {
            throw Notice("Antigravity 未连接，请重试。", resetsSession: true)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard !Task.isCancelled, let self, self.pending[id] != nil else { return }
                self.terminate(Notice("Helium 等待超时，请检查网络后重试。"))
            }
            pending[id] = (continuation, timer)
            enqueuePacket(packet, for: process, handle: input)
        }
    }

    private func request(_ method: String, _ params: [String: Any], timeoutSeconds: Int = 55) async throws -> RPCResult {
        let id = nextRequestID()
        var packet = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": method, "params": params
        ])
        packet.append(10)
        return try await sendRequest(id: id, packet: packet, timeoutSeconds: timeoutSeconds)
    }

    private func publishPreview() {
        guard let onPartialAnswer, let partial = Step.partialAnswer(from: reply), partial != lastStreamed else { return }
        lastStreamed = partial
        onPartialAnswer(partial)
    }

    private func handle(_ event: InboundEvent, from source: Process) {
        guard source === process else { return }
        switch event {
        case .unauthorizedRequest:
            terminate(Notice("已拒绝额外的工具或权限请求。"))
        case .toolCall(let sid):
            if sid == nil || sid == activeSessionID || sid == standbySessionID {
                terminate(Notice("已阻止额外的工具调用。"))
            }
        case .modelConfig(let sid, let value):
            if sessionConfigured, sid != standbySessionID, (sid == nil || sid == activeSessionID) {
                if !availableModels.isEmpty && !availableModels.contains(value) && value != currentModelID && !value.hasPrefix("gemini-") {
                    terminate(Notice("模型已切换至未知模型，已停止。"))
                } else {
                    currentModelID = value
                }
            }
        case .messageChunk(let sid, let text):
            guard let activePromptID, pending[activePromptID] != nil,
                  sid == nil || sid == activeSessionID else { return }
            if firstChunkAt == nil { firstChunkAt = .now }
            reply += text
            if var parser = streamParser {
                let ready = parser.append(text)
                streamParser = parser
                if !ready.isEmpty {
                    if firstStepAt == nil { firstStepAt = .now }
                    onStreamSteps?(ready)
                }
            }
            // Show the first words immediately, then parse and lay out bursts together.
            guard onPartialAnswer != nil, previewTask == nil else { return }
            if lastStreamed.isEmpty {
                publishPreview()
            } else {
                previewTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(32))
                    guard !Task.isCancelled, let self else { return }
                    self.previewTask = nil
                    self.publishPreview()
                }
            }
        case .response(let id, let result):
            guard let entry = pending.removeValue(forKey: id) else { return }
            entry.timeout.cancel()
            switch result {
            case .success(let value):
                entry.continuation.resume(returning: value)
            case .failure(let notice):
                if notice.message.contains("登录") {
                    terminate(notice)
                }
                entry.continuation.resume(throwing: notice)
            }
        }
    }

    private func ensureProcess() -> Task<Void, Error> {
        if let processTask, process == nil || process?.isRunning == true { return processTask }
        let task = Task {
            try Task.checkCancellation()
            do {
                try launch()
                _ = try await request("initialize", [
                    "protocolVersion": 1, "clientCapabilities": [String: Any](),
                    "clientInfo": ["name": "轻羽", "version": "1.0"]
                ])
            } catch {
                if !Task.isCancelled { terminate(error) }
                throw error
            }
        }
        processTask = task
        return task
    }

    // Warming up and sending a prompt share one ACP handshake. No user data is sent here.
    @discardableResult
    func prepare() -> Task<String, Error> {
        if let sessionTask { return sessionTask }
        sessionGeneration += 1
        let gen = sessionGeneration
        let task = Task {
            try Task.checkCancellation()
            do {
                try await ensureProcess().value
                try Task.checkCancellation()
                return try await createSession()
            } catch {
                if self.sessionGeneration == gen {
                    self.sessionTask = nil
                }
                throw error
            }
        }
        sessionTask = task
        return task
    }

    private func createSession() async throws -> String {
        sessionConfigured = false
        let result = try await request("session/new", ["cwd": directory.path, "mcpServers": []])
        let models = Set(result.availableModelIDs)
        guard let id = result.sessionID, !models.isEmpty else {
            terminate(Notice("当前 Antigravity 账号没有可用的模型，已停止。"))
            throw Notice("当前 Antigravity 账号没有可用的模型，已停止。")
        }
        availableModels = models
        orderedAvailableModels = result.availableModelIDs
        activeSessionID = id
        let initialModel = resolveModelID(for: .fast)
        _ = try await request("session/set_model", ["sessionId": id, "modelId": initialModel])
        try Task.checkCancellation()
        currentTier = .fast
        currentModelID = initialModel
        sessionConfigured = true
        sessionDirty = false
        Perf.log.info("acp_session_ready models=\(result.availableModelIDs.count) fast=\(initialModel, privacy: .public) deep=\(self.resolveModelID(for: .deep), privacy: .public)")
        return id
    }

    private func ensureTier(_ desired: BrainTier, sessionID: String) async throws {
        let targetModel = resolveModelID(for: desired)
        guard targetModel != currentModelID else {
            currentTier = desired
            return
        }
        _ = try await request("session/set_model", ["sessionId": sessionID, "modelId": targetModel])
        try Task.checkCancellation()
        currentModelID = targetModel
        currentTier = desired
    }

    struct StepStream {
        let steps: AsyncThrowingStream<Step, Error>
        let finishOrAbort: @MainActor () -> Void
    }

    func askStream(_ text: String, audio: Data?, screen: Data?, extraImage: Data? = nil,
                   tier: BrainTier = .fast,
                   onPartialAnswer: ((String) -> Void)? = nil) -> StepStream {
        var continuationBox: AsyncThrowingStream<Step, Error>.Continuation?
        let stream = AsyncThrowingStream<Step, Error> { continuation in
            continuationBox = continuation
        }
        guard let continuation = continuationBox else {
            return StepStream(steps: stream, finishOrAbort: {})
        }

        var completedNormally = false
        let driver = Task { @MainActor [weak self] in
            guard let self else {
                continuation.finish(throwing: CancellationError())
                return
            }
            let startedAt = ContinuousClock.now
            var yieldedCount = 0
            do {
                try Task.checkCancellation()
                let id = try await self.prepare().value
                try Task.checkCancellation()
                try await self.ensureTier(tier, sessionID: id)
                try Task.checkCancellation()
                let reqID = self.nextRequestID()

                // Base64 and JSON serialization run off the main actor to avoid UI hitches.
                let packet = try await Task.detached(priority: .userInitiated) {
                    var prompt: [[String: Any]] = [["type": "text", "text": text]]
                    if let audio {
                        prompt.append(["type": "audio", "mimeType": "audio/wav", "data": audio.base64EncodedString()])
                    }
                    if let screen {
                        prompt.append(["type": "image", "mimeType": "image/jpeg", "data": screen.base64EncodedString()])
                    }
                    if let extraImage {
                        prompt.append(["type": "image", "mimeType": "image/jpeg", "data": extraImage.base64EncodedString()])
                    }
                    var data = try JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": reqID, "method": "session/prompt",
                        "params": ["sessionId": id, "prompt": prompt]
                    ])
                    data.append(10)
                    return data
                }.value

                try Task.checkCancellation()
                guard id == self.activeSessionID, self.sessionConfigured else { throw CancellationError() }
                self.sessionDirty = true
                self.prewarmStandby()
                self.activePromptID = reqID
                self.reply = ""
                self.promptStartedAt = startedAt
                self.firstChunkAt = nil
                self.firstStepAt = nil
                self.streamParser = StreamStepParser()
                self.onPartialAnswer = onPartialAnswer
                self.onStreamSteps = { steps in
                    for step in steps {
                        yieldedCount += 1
                        continuation.yield(step)
                    }
                }
                defer {
                    if self.activePromptID == reqID {
                        self.activePromptID = nil
                        self.onPartialAnswer = nil
                        self.onStreamSteps = nil
                        self.streamParser = nil
                    }
                }

                let result = try await self.sendRequest(id: reqID, packet: packet)
                try Task.checkCancellation()
                guard result.stopReason == "end_turn" else {
                    Perf.log.info("model_abort stop_reason=\(result.stopReason ?? "nil", privacy: .public) yielded=\(yieldedCount) chars=\(self.reply.count)")
                    throw Notice("这一步没有完成，已停止。", retryableParse: yieldedCount == 0, resetsSession: true)
                }
                if yieldedCount == 0 {
                    let parsed: [Step]
                    do {
                        parsed = try Step.parse(self.reply)
                    } catch {
                        Perf.log.info("model_parse_fail chars=\(self.reply.count)")
                        throw error
                    }
                    for step in parsed {
                        yieldedCount += 1
                        continuation.yield(step)
                    }
                }
                let ttft = self.firstChunkAt.map { Int(startedAt.duration(to: $0).components.seconds * 1000 + startedAt.duration(to: $0).components.attoseconds / 1_000_000_000_000_000) } ?? -1
                let firstStep = self.firstStepAt.map { Int(startedAt.duration(to: $0).components.seconds * 1000 + startedAt.duration(to: $0).components.attoseconds / 1_000_000_000_000_000) } ?? -1
                let total = Perf.ms(since: startedAt)
                Perf.log.info("model tier=\(tier.rawValue, privacy: .public) id=\(self.currentModelID, privacy: .public) ttft_ms=\(ttft) first_step_ms=\(firstStep) total_ms=\(total) steps=\(yieldedCount) chars=\(self.reply.count) has_img=\(screen != nil)")
                completedNormally = true
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }

        let finishOrAbort: @MainActor () -> Void = { [weak self] in
            if !completedNormally {
                driver.cancel()
                self?.reset(rewarm: true)
            }
        }
        return StepStream(steps: stream, finishOrAbort: finishOrAbort)
    }

    /// Runs a lightweight, non-streaming System 2 verification/reflection prompt on the shared context
    /// (Goal Critic / Trajectory Reflector) and returns raw JSON text.
    func askUtilityJSON(_ promptText: String, screen: Data?, tier: BrainTier = .deep) async -> String? {
        guard activePromptID == nil else { return nil }
        do {
            let id = try await prepare().value
            try Task.checkCancellation()
            try await ensureTier(tier, sessionID: id)
            try Task.checkCancellation()
            let reqID = nextRequestID()
            let packet = try await Task.detached(priority: .userInitiated) {
                var prompt: [[String: Any]] = [["type": "text", "text": promptText]]
                if let screen {
                    prompt.append(["type": "image", "mimeType": "image/jpeg", "data": screen.base64EncodedString()])
                }
                var data = try JSONSerialization.data(withJSONObject: [
                    "jsonrpc": "2.0", "id": reqID, "method": "session/prompt",
                    "params": ["sessionId": id, "prompt": prompt]
                ])
                data.append(10)
                return data
            }.value
            guard id == activeSessionID, sessionConfigured else { return nil }
            sessionDirty = true
            activePromptID = reqID
            reply = ""
            streamParser = nil
            onPartialAnswer = nil
            onStreamSteps = nil
            defer {
                if activePromptID == reqID { activePromptID = nil }
            }
            let result = try await sendRequest(id: reqID, packet: packet, timeoutSeconds: 30)
            guard result.stopReason == "end_turn" else { return nil }
            return reply.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }
}
