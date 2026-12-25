import AppKit
import Carbon.HIToolbox
import Foundation
import NaturalLanguage
import SQLite3
import os

/// L1 + P3 Zero-dependency self-evolving skill compiler, assertion-verified replay cache,
/// episodic pitfall memory, and Watch-Me-Once demonstration recorder.
/// Backed by macOS built-in `libsqlite3` (WAL) + in-memory index + `NaturalLanguage.NLEmbedding`.
struct SkillStep: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case open, key, type, axPress, axSetValue, axFocus
        case menu, browserAct, browserNav
    }
    let kind: Kind
    let bundle: String?
    let site: String?
    let key: String?
    let value: String?
    let axRole: String?
    let axSubrole: String?
    let axLabel: String?
    let axIdentifier: String?
    let fallbackNormX: Int?
    let fallbackNormY: Int?
    let postExpect: String?
    let label: String

    init(
        kind: Kind, bundle: String? = nil, site: String? = nil, key: String? = nil, value: String? = nil,
        axRole: String? = nil, axSubrole: String? = nil, axLabel: String? = nil, axIdentifier: String? = nil,
        fallbackNormX: Int? = nil, fallbackNormY: Int? = nil, postExpect: String? = nil, label: String
    ) {
        self.kind = kind
        self.bundle = bundle
        self.site = site
        self.key = key
        self.value = value
        self.axRole = axRole
        self.axSubrole = axSubrole
        self.axLabel = axLabel
        self.axIdentifier = axIdentifier
        self.fallbackNormX = fallbackNormX
        self.fallbackNormY = fallbackNormY
        self.postExpect = postExpect
        self.label = label
    }
}

struct CompiledSkill: Sendable {
    let id: Int64
    let signature: String
    let exampleRequest: String
    let startBundle: String
    let steps: [SkillStep]
    let slotCount: Int
    let vector: [Double]
    var hits: Int
    var failures: Int
}

struct SkillMatch: Sendable {
    let skill: CompiledSkill
    let slots: [String: String]
    let score: Double
}

struct PitfallLesson: Sendable {
    let bundleID: String
    let failedPattern: String
    let winningAdvice: String
    let hits: Int
}

@MainActor
final class SkillStore {
    static let shared = SkillStore()

    private struct MemoryState {
        var loaded = false
        var skills: [CompiledSkill] = []
        var pitfalls: [PitfallLesson] = []
    }

    nonisolated private static let state = OSAllocatedUnfairLock(initialState: MemoryState())
    nonisolated private static let dbQueue = DispatchQueue(label: "Qingyu.SkillStore.db", qos: .utility)
    nonisolated private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {}

    var count: Int {
        Self.state.withLock { $0.skills.count }
    }

    var pitfallCount: Int {
        Self.state.withLock { $0.pitfalls.count }
    }

    nonisolated private static func dbURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Plume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("skills.db")
    }

    nonisolated private static func openDB() -> OpaquePointer? {
        var db: OpaquePointer?
        let path = dbURL().path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS skills (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            signature TEXT UNIQUE NOT NULL,
            example_request TEXT NOT NULL,
            start_bundle TEXT NOT NULL,
            steps_json TEXT NOT NULL,
            slot_count INTEGER NOT NULL DEFAULT 0,
            vec_blob BLOB,
            hits INTEGER NOT NULL DEFAULT 1,
            failures INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pitfalls (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            bundle_id TEXT NOT NULL,
            failed_pattern TEXT NOT NULL,
            winning_advice TEXT NOT NULL,
            hits INTEGER NOT NULL DEFAULT 1,
            updated_at REAL NOT NULL,
            UNIQUE(bundle_id, failed_pattern)
        );
        """
        sqlite3_exec(db, schema, nil, nil, nil)
        return db
    }

    nonisolated static func normalizeQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacing(#/^(?:请|麻烦|帮我|帮忙)+\s*/#, with: "")
            .replacing(#/[。！!？?]+$/#, with: "")
            .replacing(#/\s+/#, with: " ")
            .lowercased()
    }

    nonisolated private static func embed(_ text: String) -> [Double] {
        let lang: NLLanguage = text.contains(#/\p{Han}/#) ? .simplifiedChinese : .english
        guard let model = NLEmbedding.sentenceEmbedding(for: lang)
            ?? NLEmbedding.sentenceEmbedding(for: .english),
              let vec = model.vector(for: text), !vec.isEmpty else { return [] }
        let norm = sqrt(vec.reduce(0.0) { $0 + $1 * $1 })
        guard norm > 1e-6 else { return [] }
        return vec.map { $0 / norm }
    }

    nonisolated private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot = 0.0
        for i in 0..<a.count { dot += a[i] * b[i] }
        return dot
    }

    nonisolated private static func packVector(_ vec: [Double]) -> Data {
        guard !vec.isEmpty else { return Data() }
        var floats = vec.map { Float($0) }
        return Data(bytes: &floats, count: floats.count * MemoryLayout<Float>.size)
    }

    nonisolated private static func unpackVector(_ ptr: UnsafeRawPointer?, count bytes: Int) -> [Double] {
        guard let ptr, bytes > 0, bytes % MemoryLayout<Float>.size == 0 else { return [] }
        let count = bytes / MemoryLayout<Float>.size
        let buf = ptr.bindMemory(to: Float.self, capacity: count)
        var out: [Double] = []
        out.reserveCapacity(count)
        for i in 0..<count { out.append(Double(buf[i])) }
        return out
    }

    /// Loads compiled skills and episodic pitfalls into RAM once at startup (< 3ms).
    func warm() {
        let shouldLoad = Self.state.withLock { s -> Bool in
            if s.loaded { return false }
            s.loaded = true
            return true
        }
        guard shouldLoad else { return }
        Self.dbQueue.async {
            guard let db = Self.openDB() else { return }
            defer { sqlite3_close(db) }

            let decoder = JSONDecoder()
            var loaded: [CompiledSkill] = []
            let sql = "SELECT id, signature, example_request, start_bundle, steps_json, slot_count, vec_blob, hits, failures FROM skills WHERE failures < 3 ORDER BY hits DESC, updated_at DESC LIMIT 400;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = sqlite3_column_int64(stmt, 0)
                    guard let sigPtr = sqlite3_column_text(stmt, 1),
                          let exPtr = sqlite3_column_text(stmt, 2),
                          let bundlePtr = sqlite3_column_text(stmt, 3),
                          let stepsPtr = sqlite3_column_text(stmt, 4) else { continue }
                    let sig = String(cString: sigPtr)
                    let ex = String(cString: exPtr)
                    let bundle = String(cString: bundlePtr)
                    let stepsStr = String(cString: stepsPtr)
                    guard let steps = try? decoder.decode([SkillStep].self, from: Data(stepsStr.utf8)),
                          !steps.isEmpty else { continue }
                    let slotCount = Int(sqlite3_column_int(stmt, 5))
                    let vec = Self.unpackVector(sqlite3_column_blob(stmt, 6), count: Int(sqlite3_column_bytes(stmt, 6)))
                    let hits = Int(sqlite3_column_int(stmt, 7))
                    let failures = Int(sqlite3_column_int(stmt, 8))
                    loaded.append(CompiledSkill(
                        id: id, signature: sig, exampleRequest: ex, startBundle: bundle,
                        steps: steps, slotCount: slotCount, vector: vec, hits: hits, failures: failures
                    ))
                }
            }

            var loadedPitfalls: [PitfallLesson] = []
            let pitSQL = "SELECT bundle_id, failed_pattern, winning_advice, hits FROM pitfalls ORDER BY hits DESC, updated_at DESC LIMIT 200;"
            var pitStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, pitSQL, -1, &pitStmt, nil) == SQLITE_OK, let pitStmt {
                defer { sqlite3_finalize(pitStmt) }
                while sqlite3_step(pitStmt) == SQLITE_ROW {
                    guard let bPtr = sqlite3_column_text(pitStmt, 0),
                          let fPtr = sqlite3_column_text(pitStmt, 1),
                          let wPtr = sqlite3_column_text(pitStmt, 2) else { continue }
                    loadedPitfalls.append(PitfallLesson(
                        bundleID: String(cString: bPtr),
                        failedPattern: String(cString: fPtr),
                        winningAdvice: String(cString: wPtr),
                        hits: Int(sqlite3_column_int(pitStmt, 3))
                    ))
                }
            }

            let finalLoaded = loaded
            let finalPitfalls = loadedPitfalls
            Self.state.withLock {
                $0.skills = finalLoaded
                $0.pitfalls = finalPitfalls
            }
            Perf.log.info("skill_store_loaded skills=\(finalLoaded.count) pitfalls=\(finalPitfalls.count)")
        }
    }

    func clearAll() {
        Self.state.withLock {
            $0.skills.removeAll()
            $0.pitfalls.removeAll()
        }
        Self.dbQueue.async {
            guard let db = Self.openDB() else { return }
            defer { sqlite3_close(db) }
            sqlite3_exec(db, "DELETE FROM skills; DELETE FROM pitfalls;", nil, nil, nil)
        }
    }

    // MARK: - Episodic Pitfall Memory (Agent S3 Negative-to-Positive Lessons)

    nonisolated func pitfallHints(for bundleID: String, request: String, limit: Int = 2) -> [String] {
        let b = bundleID.lowercased()
        let q = Self.normalizeQuery(request)
        let list = Self.state.withLock { $0.pitfalls.filter { $0.bundleID == b } }
        guard !list.isEmpty else { return [] }
        // Rank lessons sharing tokens with the user request first, then highest hit count.
        let scored = list.map { lesson -> (PitfallLesson, Int) in
            let overlap = lesson.failedPattern.lowercased().split(separator: " ").filter { $0.count >= 2 && q.contains($0) }.count
            return (lesson, overlap * 10 + lesson.hits)
        }.sorted { $0.1 > $1.1 }
        return scored.prefix(limit).map { "避免「\($0.0.failedPattern)」→ 改用：\($0.0.winningAdvice)" }
    }

    func recordPitfall(bundleID: String, failedPattern: String, winningAdvice: String) {
        let b = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let f = String(failedPattern.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let w = String(winningAdvice.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))
        guard !b.isEmpty, !f.isEmpty, !w.isEmpty else { return }

        Self.state.withLock { s in
            if let idx = s.pitfalls.firstIndex(where: { $0.bundleID == b && $0.failedPattern == f }) {
                let prev = s.pitfalls[idx]
                s.pitfalls[idx] = PitfallLesson(bundleID: b, failedPattern: f, winningAdvice: w, hits: prev.hits + 1)
            } else {
                s.pitfalls.insert(PitfallLesson(bundleID: b, failedPattern: f, winningAdvice: w, hits: 1), at: 0)
            }
        }
        Self.dbQueue.async {
            guard let db = Self.openDB() else { return }
            defer { sqlite3_close(db) }
            let sql = """
            INSERT INTO pitfalls (bundle_id, failed_pattern, winning_advice, hits, updated_at)
            VALUES (?1, ?2, ?3, 1, ?4)
            ON CONFLICT(bundle_id, failed_pattern) DO UPDATE SET
                winning_advice=excluded.winning_advice,
                hits=pitfalls.hits + 1,
                updated_at=excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, b, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt, 2, f, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt, 3, w, -1, Self.transientDestructor)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSinceReferenceDate)
            _ = sqlite3_step(stmt)
        }
    }

    // MARK: - Skill Matching & Compilation

    nonisolated static func matchTemplate(_ template: String, against input: String, slotCount: Int) -> [String: String]? {
        guard slotCount > 0, slotCount <= 2 else { return nil }
        let parts = template.components(separatedBy: "{{slot0}}")
        guard parts.count == 2 else { return nil }
        let prefix = parts[0]
        let restTemplate = parts[1]
        guard input.hasPrefix(prefix) else { return nil }
        let afterPrefix = String(input.dropFirst(prefix.count))
        if slotCount == 1 {
            guard afterPrefix.hasSuffix(restTemplate) else { return nil }
            let val = String(afterPrefix.dropLast(restTemplate.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty, val.count <= 120 else { return nil }
            return ["{{slot0}}": val]
        } else {
            let sub = restTemplate.components(separatedBy: "{{slot1}}")
            guard sub.count == 2 else { return nil }
            let mid = sub[0]
            let suffix = sub[1]
            guard !mid.isEmpty, afterPrefix.hasSuffix(suffix) else { return nil }
            let body = String(afterPrefix.dropLast(suffix.count))
            guard let midRange = body.range(of: mid) else { return nil }
            let v0 = String(body[..<midRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let v1 = String(body[midRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v0.isEmpty, !v1.isEmpty, v0.count <= 80, v1.count <= 120 else { return nil }
            return ["{{slot0}}": v0, "{{slot1}}": v1]
        }
    }

    func match(request: String, frontBundle: String?) -> SkillMatch? {
        let start = ContinuousClock.now
        let norm = Self.normalizeQuery(request)
        guard norm.count >= 2 else { return nil }
        let currentBundle = (frontBundle ?? "").lowercased()
        let skills = Self.state.withLock { $0.skills }
        guard !skills.isEmpty else { return nil }

        let candidates = skills.filter { s in
            s.failures < 3 && (s.startBundle == "*" || s.startBundle == currentBundle)
        }
        guard !candidates.isEmpty else { return nil }

        if let exact = candidates.first(where: { $0.slotCount == 0 && $0.signature == norm }) {
            Perf.log.info("skill_match kind=exact ms=\(Perf.ms(since: start)) steps=\(exact.steps.count)")
            return SkillMatch(skill: exact, slots: [:], score: 1.0)
        }

        for skill in candidates where skill.slotCount > 0 {
            if let slots = Self.matchTemplate(skill.signature, against: norm, slotCount: skill.slotCount) {
                Perf.log.info("skill_match kind=template ms=\(Perf.ms(since: start)) steps=\(skill.steps.count) slots=\(slots.count)")
                return SkillMatch(skill: skill, slots: slots, score: 0.98)
            }
        }

        let zeroSlot = candidates.filter { $0.slotCount == 0 && !$0.vector.isEmpty }
        guard !zeroSlot.isEmpty else { return nil }
        let qVec = Self.embed(norm)
        guard !qVec.isEmpty else { return nil }
        var best: (CompiledSkill, Double)?
        for skill in zeroSlot {
            let sim = Self.cosine(qVec, skill.vector)
            if sim >= 0.90, best == nil || sim > best!.1 {
                best = (skill, sim)
            }
        }
        if let best {
            Perf.log.info("skill_match kind=semantic score=\(String(format: "%.3f", best.1), privacy: .public) ms=\(Perf.ms(since: start))")
            return SkillMatch(skill: best.0, slots: [:], score: best.1)
        }
        return nil
    }

    /// Compiles a verified action sequence (up to 24 steps) into a reusable parameterized recipe.
    func recordCompleted(request: String, startBundle: String?, steps: [SkillStep]) {
        guard !steps.isEmpty, steps.count <= 24 else { return }
        let normReq = Self.normalizeQuery(request)
        guard normReq.count >= 2, normReq.count <= 120 else { return }
        if normReq.contains(#/(?i)付款|支付|购买|下单|转账|删除|清空|废纸篓|抹掉|格式化|卸载|注销|密码|验证码|pay|delete|wipe|erase|password/#) {
            return
        }
        var signature = normReq
        var parameterizedSteps = steps
        var slotIdx = 0
        for i in parameterizedSteps.indices {
            guard slotIdx < 2,
                  (parameterizedSteps[i].kind == .type || parameterizedSteps[i].kind == .axSetValue || parameterizedSteps[i].kind == .browserAct),
                  let rawVal = parameterizedSteps[i].value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  rawVal.count >= 2, rawVal.count <= 60 else { continue }
            let lowerVal = rawVal.lowercased()
            if let range = signature.range(of: lowerVal) {
                let placeholder = "{{slot\(slotIdx)}}"
                signature.replaceSubrange(range, with: placeholder)
                let s = parameterizedSteps[i]
                parameterizedSteps[i] = SkillStep(
                    kind: s.kind, bundle: s.bundle, site: s.site, key: s.key, value: placeholder,
                    axRole: s.axRole, axSubrole: s.axSubrole, axLabel: s.axLabel, axIdentifier: s.axIdentifier,
                    fallbackNormX: s.fallbackNormX, fallbackNormY: s.fallbackNormY,
                    postExpect: s.postExpect, label: s.label
                )
                slotIdx += 1
            }
        }

        let effectiveBundle = parameterizedSteps.first?.kind == .open ? "*" : (startBundle ?? "").lowercased()
        let finalSig = signature
        let finalSteps = parameterizedSteps
        let finalSlots = slotIdx

        Self.dbQueue.async {
            guard let stepsData = try? JSONEncoder().encode(finalSteps),
                  let stepsJSON = String(data: stepsData, encoding: .utf8),
                  let db = Self.openDB() else { return }
            defer { sqlite3_close(db) }

            let vec = finalSlots == 0 ? Self.embed(finalSig) : []
            let vecData = Self.packVector(vec)
            let now = Date().timeIntervalSinceReferenceDate
            let sql = """
            INSERT INTO skills (signature, example_request, start_bundle, steps_json, slot_count, vec_blob, hits, failures, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, 0, ?7)
            ON CONFLICT(signature) DO UPDATE SET
                example_request=excluded.example_request,
                start_bundle=excluded.start_bundle,
                steps_json=excluded.steps_json,
                slot_count=excluded.slot_count,
                vec_blob=excluded.vec_blob,
                hits=skills.hits + 1,
                failures=0,
                updated_at=excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, finalSig, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt, 2, request, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt, 3, effectiveBundle, -1, Self.transientDestructor)
            sqlite3_bind_text(stmt, 4, stepsJSON, -1, Self.transientDestructor)
            sqlite3_bind_int(stmt, 5, Int32(finalSlots))
            if !vecData.isEmpty {
                _ = vecData.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(vecData.count), Self.transientDestructor)
                }
            } else {
                sqlite3_bind_null(stmt, 6)
            }
            sqlite3_bind_double(stmt, 7, now)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return }
            let rowID = sqlite3_last_insert_rowid(db)
            let compiled = CompiledSkill(
                id: rowID, signature: finalSig, exampleRequest: request, startBundle: effectiveBundle,
                steps: finalSteps, slotCount: finalSlots, vector: vec, hits: 1, failures: 0
            )
            Self.state.withLock { s in
                if let idx = s.skills.firstIndex(where: { $0.signature == finalSig }) {
                    var updated = compiled
                    updated.hits = s.skills[idx].hits + 1
                    s.skills[idx] = updated
                } else {
                    s.skills.insert(compiled, at: 0)
                }
            }
            Perf.log.info("skill_compiled sig_len=\(finalSig.count) steps=\(finalSteps.count) slots=\(finalSlots)")
        }
    }

    func recordOutcome(signature: String, succeeded: Bool) {
        Self.state.withLock { s in
            guard let idx = s.skills.firstIndex(where: { $0.signature == signature }) else { return }
            if succeeded {
                s.skills[idx].hits += 1
                s.skills[idx].failures = 0
            } else {
                s.skills[idx].failures += 1
            }
        }
        Self.dbQueue.async {
            guard let db = Self.openDB() else { return }
            defer { sqlite3_close(db) }
            let sql = succeeded
                ? "UPDATE skills SET hits = hits + 1, failures = 0, updated_at = ?1 WHERE signature = ?2;"
                : "UPDATE skills SET failures = failures + 1, updated_at = ?1 WHERE signature = ?2;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSinceReferenceDate)
            sqlite3_bind_text(stmt, 2, signature, -1, Self.transientDestructor)
            _ = sqlite3_step(stmt)
        }
    }

    nonisolated static func substitute(_ text: String?, slots: [String: String]) -> String? {
        guard var out = text else { return nil }
        for (k, v) in slots {
            out = out.replacingOccurrences(of: k, with: v)
        }
        return out
    }

    /// Finds the best matching live AX control ID in a fresh UISnapshot for semantic replay.
    nonisolated static func resolveControlID(for step: SkillStep, in ui: Desktop.UISnapshot) -> Int? {
        if let ident = step.axIdentifier, !ident.isEmpty,
           let exact = ui.items.first(where: { $0.identifier == ident }) {
            return exact.id
        }
        let targetLabel = (step.axLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetRole = step.axRole ?? ""
        if !targetLabel.isEmpty {
            let exactMatches = ui.items.filter {
                $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetLabel
                    && (targetRole.isEmpty || $0.role == targetRole)
            }
            if exactMatches.count == 1 { return exactMatches[0].id }
            if exactMatches.count > 1, let fx = step.fallbackNormX, let fy = step.fallbackNormY {
                return exactMatches.min(by: {
                    hypot(Double($0.normX - fx), Double($0.normY - fy)) < hypot(Double($1.normX - fx), Double($1.normY - fy))
                })?.id
            }
        }
        return nil
    }
}

// MARK: - Watch-Me-Once Demonstration Recorder (Ghost OS inspired)

@MainActor
final class DemoRecorder {
    private(set) var isRecording = false
    private(set) var startBundle: String?
    private(set) var recordedSteps: [SkillStep] = []
    private var lastBundle: String?
    private var typedBuffer = ""
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    var onStepRecorded: ((Int, String) -> Void)?

    func start() -> Bool {
        guard !isRecording, Desktop.canControl else { return false }
        recordedSteps.removeAll()
        typedBuffer = ""
        startBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        lastBundle = startBundle
        isRecording = true

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureClick() }
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.captureKey(event) }
        }
        return true
    }

    func stopAndCompile(triggerPhrase: String) -> Int {
        flushTyped()
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        if let k = keyMonitor { NSEvent.removeMonitor(k); keyMonitor = nil }
        isRecording = false
        let steps = recordedSteps
        let bundle = startBundle
        recordedSteps.removeAll()
        let phrase = triggerPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if !phrase.isEmpty && !steps.isEmpty {
            SkillStore.shared.recordCompleted(request: phrase, startBundle: bundle, steps: steps)
        }
        return steps.count
    }

    func cancel() {
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        if let k = keyMonitor { NSEvent.removeMonitor(k); keyMonitor = nil }
        isRecording = false
        recordedSteps.removeAll()
        typedBuffer = ""
    }

    private func recordAppSwitchIfNeeded() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(),
              !Desktop.isAuthOrPrivate(app),
              let bundle = app.bundleIdentifier, bundle != lastBundle else { return }
        lastBundle = bundle
        let name = app.localizedName ?? bundle
        recordedSteps.append(SkillStep(kind: .open, bundle: bundle, label: "切到\(name)"))
        onStepRecorded?(recordedSteps.count, "切到\(name)")
    }

    private func flushTyped() {
        let text = typedBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        typedBuffer = ""
        guard !text.isEmpty, recordedSteps.count < 24 else { return }
        let step = SkillStep(kind: .type, value: text, label: "输入「\(String(text.prefix(10)))」")
        recordedSteps.append(step)
        onStepRecorded?(recordedSteps.count, step.label)
    }

    private func captureClick() {
        guard isRecording, recordedSteps.count < 24, !IsSecureEventInputEnabled() else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid(),
              !Desktop.isAuthOrPrivate(front) else { return }
        flushTyped()
        recordAppSwitchIfNeeded()
        let pt = NSEvent.mouseLocation
        guard let display = NSScreen.screens.first(where: { $0.frame.contains(pt) }) ?? NSScreen.main,
              let meta = Desktop.axControlMeta(at: pt, on: display),
              !meta.label.isEmpty || meta.identifier != nil else { return }
        let lbl = meta.label.isEmpty ? "点击控件" : "点「\(String(meta.label.prefix(10)))」"
        let step = SkillStep(
            kind: .axPress,
            axRole: meta.role, axSubrole: meta.subrole, axLabel: meta.label, axIdentifier: meta.identifier,
            fallbackNormX: meta.normX, fallbackNormY: meta.normY, label: lbl
        )
        recordedSteps.append(step)
        onStepRecorded?(recordedSteps.count, lbl)
    }

    private func captureKey(_ event: NSEvent) {
        guard isRecording, recordedSteps.count < 24, !IsSecureEventInputEnabled() else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid(),
              !Desktop.isAuthOrPrivate(front) else { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) || mods.contains(.control) {
            flushTyped()
            recordAppSwitchIfNeeded()
            let ch = (event.charactersIgnoringModifiers ?? "").lowercased()
            let prefix = mods.contains(.command) ? (mods.contains(.shift) ? "cmd+shift+" : "cmd+") : "ctrl+"
            let shortcut = prefix + (event.keyCode == 48 ? "tab" : ch)
            if Desktop.shortcuts[shortcut] != nil {
                let step = SkillStep(kind: .key, key: shortcut, label: "按 \(shortcut)")
                recordedSteps.append(step)
                onStepRecorded?(recordedSteps.count, step.label)
            }
            return
        }
        if event.keyCode == 36 { // Return
            flushTyped()
            let step = SkillStep(kind: .key, key: "return", label: "回车")
            recordedSteps.append(step)
            onStepRecorded?(recordedSteps.count, step.label)
            return
        }
        if let chars = event.characters, !chars.isEmpty,
           chars.rangeOfCharacter(from: .controlCharacters) == nil {
            typedBuffer += chars
        }
    }
}
