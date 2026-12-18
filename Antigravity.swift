import Foundation
import Darwin

struct Notice: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Step: Decodable {
    enum Action: String, Decodable {
        case answer, point, circle, note, clear, screen
        case click, doubleClick, rightClick, drag, scroll, type, key, open, wait
        case batch
    }
    let action: Action
    private let text: String?
    var label: String { text ?? "" }
    let x, y, w, h, x2, y2, dy: Double?
    let value, key, bundle, site, targetText: String?
    let confirm, openOnly, actionOnly: Bool?
    let steps: [Step]?

    static let batchAllowed: Set<Action> = [
        .click, .doubleClick, .rightClick, .drag, .scroll, .type, .key, .wait
    ]

    static func parse(_ response: String) throws -> Step {
        let clean = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = clean.components(separatedBy: .newlines)
        let fenced = ["```", "```json"].contains(lines.first?.lowercased()) && lines.last == "```"
        let json = fenced ? lines.dropFirst().dropLast().joined(separator: "\n") : clean
        let invalid = Notice("没能识别 Hydrogen 的操作，已停止。请换个说法。")
        guard let start = json.firstIndex(of: "{"), let end = json.lastIndex(of: "}"), start < end,
              let step = try? JSONDecoder().decode(Step.self, from: Data(json[start...end].utf8)) else {
            throw invalid
        }
        // Prose may quote an example command. Only accept embedded objects for display-only replies.
        if ![.answer, .point, .note, .circle, .clear].contains(step.action),
           json.trimmingCharacters(in: .whitespacesAndNewlines) != json[start...end] { throw invalid }
        if step.action != .clear && step.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw invalid
        }
        if step.action == .batch {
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
        }
        return step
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
        if ["付款", "支付", "购买", "下单", "转账", "永久删除", "彻底删除", "清空废纸篓", "移到废纸篓",
            "删除文件", "覆盖文件", "格式化", "抹掉", "卸载", "注销账号"].contains(where: label.contains) { return true }
        return label.contains(#/(?i)\b(pay|payment|purchase|buy|checkout|transfer|erase|format|wipe|uninstall|empty trash|permanently delete)\b/#)
    }

    func repeats(_ other: Step) -> Bool {
        guard action == other.action else { return false }
        switch action {
        case .batch:
            guard let a = steps, let b = other.steps, a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.repeats($1) }
        case .open: return bundle == other.bundle && site == other.site
        case .type: return value == other.value
        case .key: return key?.lowercased() == other.key?.lowercased()
        default:
            func near(_ a: Double?, _ b: Double?) -> Bool {
                guard let a, let b else { return a == b }
                return abs(a - b) <= 10
            }
            return near(x, other.x) && near(y, other.y) && near(x2, other.x2) && near(y2, other.y2)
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

private struct RPCResult: Sendable {
    let sessionID: String?
    let hasTargetModel: Bool
    let stopReason: String?
}

private enum InboundEvent: Sendable {
    case unauthorizedRequest
    case messageChunk(sessionID: String?, text: String)
    case modelConfig(sessionID: String?, value: String)
    case toolCall(sessionID: String?)
    case response(id: Int, result: Result<RPCResult, Notice>)
}

// Persistent ACP process with lightweight session resets (~25ms vs ~2.8s cold start).
// Only the local UI can accept or perform a desktop step.
@MainActor
final class Antigravity {
    private static let targetModel = "gemini-4-hydrogen-low"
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
    private var activePromptID: Int?
    private var sessionConfigured = false
    private var sessionDirty = false
    private var reply = ""
    private var lastStreamed = ""
    private var previewTask: Task<Void, Never>?
    private var onPartialAnswer: ((String) -> Void)? {
        didSet {
            previewTask?.cancel()
            previewTask = nil
            lastStreamed = ""
        }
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

        if rewarm { _ = prepare() }
    }

    /// Terminates the underlying `agy acp` process (used on app quit, fatal protocol error, or disconnect).
    func terminate(_ error: Error = CancellationError()) {
        sessionGeneration += 1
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
        let targetModel = Self.targetModel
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
                       let event = Self.parseLine(Data(lineData), targetModel: targetModel) {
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

    nonisolated private static func parseLine(_ data: Data, targetModel: String) -> InboundEvent? {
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
            let hasTarget = models?.contains(where: { $0["modelId"] as? String == targetModel }) ?? false
            return .response(id: id, result: .success(RPCResult(sessionID: sid, hasTargetModel: hasTarget, stopReason: stopReason)))
        } else {
            let reason = (message["error"] as? [String: Any])?["message"] as? String ?? ""
            let lower = reason.lowercased()
            let text: String
            if lower.contains("quota") || lower.contains("exhaust") || lower.contains("429") {
                text = "Hydrogen 额度暂时用尽，请在 Antigravity 查看恢复时间。"
            } else if lower.contains("auth") || lower.contains("login") || lower.contains("sign in") {
                text = "请在 Antigravity 中登录订阅账号，然后再试。"
            } else {
                text = "Antigravity 请求失败。" + String(reason.prefix(140))
            }
            return .response(id: id, result: .failure(Notice(text)))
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
            throw Notice("Antigravity 未连接，请重试。")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard !Task.isCancelled, let self, self.pending[id] != nil else { return }
                self.terminate(Notice("Hydrogen 等待超时，请检查网络后重试。"))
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
            if sid == nil || sid == activeSessionID {
                terminate(Notice("已阻止额外的工具调用。"))
            }
        case .modelConfig(let sid, let value):
            if sessionConfigured, (sid == nil || sid == activeSessionID), value != Self.targetModel, value != "gemini-4-hydrogen" {
                terminate(Notice("模型已切换，已停止。此处只使用 Hydrogen。"))
            }
        case .messageChunk(let sid, let text):
            guard let activePromptID, pending[activePromptID] != nil,
                  sid == nil || sid == activeSessionID else { return }
            reply += text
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
        guard let id = result.sessionID, result.hasTargetModel else {
            terminate(Notice("当前 Antigravity 账号没有可用的 Hydrogen Low，已停止。"))
            throw Notice("当前 Antigravity 账号没有可用的 Hydrogen Low，已停止。")
        }
        activeSessionID = id
        _ = try await request("session/set_model", ["sessionId": id, "modelId": Self.targetModel])
        try Task.checkCancellation()
        sessionConfigured = true
        sessionDirty = false
        return id
    }

    func ask(_ text: String, audio: Data?, screen: Data?, onPartialAnswer: ((String) -> Void)? = nil) async throws -> Step {
        try Task.checkCancellation()
        let id = try await prepare().value
        try Task.checkCancellation()
        let reqID = nextRequestID()

        // Base64 and JSON serialization run off the main actor to avoid UI hitches.
        let packet = try await Task.detached(priority: .userInitiated) {
            var prompt: [[String: Any]] = [["type": "text", "text": text]]
            if let audio {
                prompt.append(["type": "audio", "mimeType": "audio/wav", "data": audio.base64EncodedString()])
            }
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

        try Task.checkCancellation()
        guard id == activeSessionID, sessionConfigured else { throw CancellationError() }
        sessionDirty = true
        activePromptID = reqID
        reply = ""
        self.onPartialAnswer = onPartialAnswer
        defer {
            if activePromptID == reqID {
                activePromptID = nil
                self.onPartialAnswer = nil
            }
        }

        let result = try await sendRequest(id: reqID, packet: packet)
        try Task.checkCancellation()
        guard result.stopReason == "end_turn" else {
            throw Notice("这一步没有完成，已停止。")
        }
        return try Step.parse(reply)
    }
}
