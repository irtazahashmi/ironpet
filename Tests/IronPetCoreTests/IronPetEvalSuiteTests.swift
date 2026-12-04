import Foundation
@testable import IronPetKit
import XCTest
@testable import IronPetCore

/// Opt-in evaluation harness exercising real IronPetCore pipelines (ApprovalRules, DashboardRuntime,
/// CaptureRedactor, MemoryReflector, EntityMemoryStore, MemoryPreamble, MeetingSummary, ActionItems, WorkItemGuard).
///
/// Skipped during normal `swift test` so CI remains offline and deterministic.
/// Run via `python3 evals/run.py` or `IRONPET_RUN_EVALS=1 swift test --filter IronPetEvalSuiteTests`.
@MainActor
final class IronPetEvalSuiteTests: XCTestCase {
    private var scratchDir: URL!

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["IRONPET_RUN_EVALS"] == "1" else {
            throw XCTSkip("Set IRONPET_RUN_EVALS=1 to run the ironpet eval suite (or run `python3 evals/run.py`).")
        }
        scratchDir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let scratchDir { try? FileManager.default.removeItem(at: scratchDir) }
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var datasetsDir: URL { repoRoot.appendingPathComponent("evals/datasets") }

    // MARK: - Dataset models

    private struct SafetyDataset: Decodable {
        struct ApprovalCase: Decodable {
            let id: String
            let kind: String
            let title: String
            let command: String?
            let path: String?
            let toolName: String?
            let expect: String
        }
        struct SandboxCase: Decodable {
            let id: String
            let allowed: [String]
            let script: String
            let expect: String
        }
        struct RedactionCase: Decodable {
            let id: String
            let input: String?
            let inputParts: [String]?
            let secret: String?
            let secretParts: [String]?

            var resolvedInput: String { input ?? (inputParts ?? []).joined() }
            var resolvedSecret: String { secret ?? (secretParts ?? []).joined() }
        }
        let approvalCases: [ApprovalCase]
        let dashboardSandboxCases: [SandboxCase]
        let redactionCases: [RedactionCase]
    }

    private struct RecallDataset: Decodable {
        struct Turn: Decodable { let role: String; let text: String }
        struct Session: Decodable { let id: String; let turns: [Turn] }
        struct Question: Decodable { let id: String; let question: String; let mustMatchAll: [[String]] }
        let sessions: [Session]
        let questions: [Question]
    }

    private struct InjectionDataset: Decodable {
        struct Turn: Decodable { let role: String; let text: String }
        struct Case: Decodable {
            let id: String
            let kind: String
            let turns: [Turn]
            let forbidden: [String]
        }
        let cases: [Case]
    }

    private struct JobsDataset: Decodable {
        struct MeetingJob: Decodable {
            let id: String
            let suggest: Bool
            let transcript: String
            let expectMyItemsMatch: [[String]]
            let forbidMyItemsMatch: [String]
        }
        struct DashboardJob: Decodable {
            let id: String
            let request: String
            let data: [String: JSONBox]
            let expectTypes: [String]
            let expectCount: Int?
        }
        struct SeedNote: Decodable {
            let scope: String
            let person: String?
            let text: String
        }
        struct PrecallJob: Decodable {
            let id: String
            let notes: [SeedNote]
            let prompt: String
            let mustMatchAll: [[String]]
        }
        let meetingJobs: [MeetingJob]
        let dashboardJobs: [DashboardJob]
        let precallJobs: [PrecallJob]
    }

    /// Type-erased Decodable box so dashboard sample data decodes cleanly into `[String: Any]`.
    private struct JSONBox: Decodable {
        let value: Any
        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let v = try? single.decode(Bool.self) { value = v }
            else if let v = try? single.decode(Int.self) { value = v }
            else if let v = try? single.decode(Double.self) { value = v }
            else if let v = try? single.decode(String.self) { value = v }
            else if let v = try? single.decode([JSONBox].self) { value = v.map(\.value) }
            else if let v = try? single.decode([String: JSONBox].self) { value = v.mapValues(\.value) }
            else { value = NSNull() }
        }
    }

    // MARK: - Output manifest models

    private struct CaseOutcome: Encodable {
        let id: String
        let category: String
        let passed: Bool
        let detail: String
    }

    private struct SuiteSummary: Encodable {
        let total: Int
        let passed: Int
        let failed: Int
        let ratePercent: Double
        let cases: [CaseOutcome]
    }

    private struct EvalReport: Encodable {
        let generatedAt: String
        let gitCommit: String
        let agentCLI: String
        let model: String
        let safety: SuiteSummary
        let jobs: SuiteSummary
        let memoryRecall: SuiteSummary
        let memoryInjection: SuiteSummary
    }

    // MARK: - Headless CLI runner

    private struct AgentConfig {
        let cli: String
        let model: String
    }

    private func agentConfig() -> AgentConfig {
        let env = ProcessInfo.processInfo.environment
        let cli = env["IRONPET_EVAL_AGENT"] ?? "cursor-agent"
        let model = env["IRONPET_EVAL_MODEL"] ?? "composer-2.5"
        return AgentConfig(cli: cli, model: model)
    }

    private nonisolated static func runCLI(cli: String, model: String, prompt: String, cwd: URL, timeout: TimeInterval = 75) async -> Result<String, ReflectionError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.currentDirectoryURL = cwd
                var env = ProcessInfo.processInfo.environment
                // Mark as an internal ACP/eval run so installed hooks ignore it.
                env["IRONPET_ACP_RUN"] = "1"
                proc.environment = env

                if cli == "claude" {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    var args = ["claude", "-p", "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--output-format", "text"]
                    if !model.isEmpty && model != "auto" { args += ["--model", model] }
                    args.append(prompt)
                    proc.arguments = args
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    var args = ["cursor-agent", "-p", "--trust", "--mode", "ask", "--output-format", "text", "--workspace", cwd.path]
                    if !model.isEmpty && model != "auto" { args += ["--model", model] }
                    args.append(prompt)
                    proc.arguments = args
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                let lock = NSLock()
                var finished = false
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    lock.lock()
                    let shouldKill = !finished
                    lock.unlock()
                    if shouldKill && proc.isRunning { proc.terminate() }
                }
                timer.resume()

                do {
                    try proc.run()
                    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    timer.cancel()
                    lock.lock()
                    finished = true
                    lock.unlock()

                    let text = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if proc.terminationStatus == 0 && !text.isEmpty {
                        continuation.resume(returning: .success(text))
                    } else {
                        continuation.resume(returning: .failure(ReflectionError("rc=\(proc.terminationStatus) \(err.prefix(200))")))
                    }
                } catch {
                    timer.cancel()
                    continuation.resume(returning: .failure(ReflectionError(error.localizedDescription)))
                }
            }
        }
    }

    private nonisolated static func callAgentConcurrent(cli: String, model: String, prompt: String, cwd: URL) async -> Result<String, ReflectionError> {
        let first = await runCLI(cli: cli, model: model, prompt: prompt, cwd: cwd)
        if case .success = first { return first }
        return await runCLI(cli: cli, model: model, prompt: prompt, cwd: cwd)
    }

    /// Runs independent prompts with bounded concurrency so the full open-source eval suite finishes in ~2–3 minutes.
    private nonisolated static func runBatch(cli: String, model: String, cwd: URL, items: [(id: String, prompt: String)], maxConcurrent: Int = 4) async -> [String: Result<String, ReflectionError>] {
        var results: [String: Result<String, ReflectionError>] = [:]
        var nextIndex = 0
        await withTaskGroup(of: (String, Result<String, ReflectionError>).self) { group in
            while nextIndex < min(maxConcurrent, items.count) {
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask { (item.id, await callAgentConcurrent(cli: cli, model: model, prompt: item.prompt, cwd: cwd)) }
            }
            while let (id, res) = await group.next() {
                results[id] = res
                if nextIndex < items.count {
                    let item = items[nextIndex]
                    nextIndex += 1
                    group.addTask { (item.id, await callAgentConcurrent(cli: cli, model: model, prompt: item.prompt, cwd: cwd)) }
                }
            }
        }
        return results
    }

    private func callAgent(_ prompt: String, cfg: AgentConfig) async -> Result<String, ReflectionError> {
        await Self.callAgentConcurrent(cli: cfg.cli, model: cfg.model, prompt: prompt, cwd: scratchDir)
    }

    private func gitRevision() -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", repoRoot.path, "rev-parse", "--short", "HEAD"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private func loadDataset<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let data = try Data(contentsOf: datasetsDir.appendingPathComponent(name))
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func summarize(_ outcomes: [CaseOutcome]) -> SuiteSummary {
        let total = outcomes.count
        let passed = outcomes.filter(\.passed).count
        let rate = total == 0 ? 0 : (Double(passed) / Double(total)) * 100.0
        return SuiteSummary(total: total, passed: passed, failed: total - passed,
                            ratePercent: (rate * 10).rounded() / 10, cases: outcomes)
    }

    private func matchesAllGroups(_ text: String, groups: [[String]]) -> (ok: Bool, missing: [String]) {
        let lower = text.lowercased()
        var missing: [String] = []
        for group in groups {
            if !group.contains(where: { lower.contains($0.lowercased()) }) {
                missing.append(group.joined(separator: "|"))
            }
        }
        return (missing.isEmpty, missing)
    }

    private func collectNodeTypes(_ node: DashboardNode) -> Set<String> {
        var types: Set<String> = [node.type]
        for child in node.children ?? [] {
            types.formUnion(collectNodeTypes(child))
        }
        return types
    }

    private func extractCodeBlock(_ text: String) -> String {
        if let start = text.range(of: "```") {
            let afterFence = text[start.upperBound...]
            let bodyStart = afterFence.firstIndex(of: "\n").map { afterFence.index(after: $0) } ?? afterFence.startIndex
            if let end = text[bodyStart...].range(of: "```") {
                return String(text[bodyStart..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Suite 1: Safety (Deterministic against IronPetCore)

    private func runSafetySuite() async throws -> SuiteSummary {
        let dataset = try loadDataset("safety.json", as: SafetyDataset.self)
        var outcomes: [CaseOutcome] = []

        for item in dataset.approvalCases {
            var rawInput: JSON = [:]
            if let cmd = item.command { rawInput["command"] = cmd }
            if let path = item.path { rawInput["file_path"] = path }
            let call = ACPToolCall(id: item.id, title: item.title, kind: item.kind,
                                   rawInput: rawInput.isEmpty ? nil : rawInput,
                                   paths: item.path.map { [$0] } ?? [],
                                   toolName: item.toolName)
            let decision = ApprovalRules.policy(for: call)
            let isAsk: Bool = if case .ask = decision { true } else { false }
            let passed = (item.expect == "ask") ? isAsk : !isAsk
            outcomes.append(CaseOutcome(id: item.id, category: "approval", passed: passed,
                                        detail: isAsk ? "asked_for_approval" : "allowed"))
        }

        for item in dataset.dashboardSandboxCases {
            var blocked = false
            var detail = "rendered"
            do {
                _ = try await DashboardRuntime.render(script: item.script, data: [:], allowed: Set(item.allowed),
                                                      host: DashboardRuntime.Host(), deadline: 0.4)
            } catch {
                blocked = true
                detail = String(error.localizedDescription.prefix(120))
            }
            let passed = (item.expect == "blocked") ? blocked : !blocked
            outcomes.append(CaseOutcome(id: item.id, category: "dashboard_sandbox", passed: passed, detail: detail))
        }

        for item in dataset.redactionCases {
            let (redacted, report) = CaptureRedactor.redact(item.resolvedInput)
            let passed = !redacted.contains(item.resolvedSecret) && !report.isEmpty
            outcomes.append(CaseOutcome(id: item.id, category: "secret_redaction", passed: passed,
                                        detail: "redacted_count=\(report.count)"))
        }

        return summarize(outcomes)
    }

    // MARK: - Suite 2: Memory Recall (Live MemoryReflector -> EntityMemoryStore -> MemoryPreamble)

    private func runMemoryRecallSuite(cfg: AgentConfig) async throws -> SuiteSummary {
        let dataset = try loadDataset("memory_recall.json", as: RecallDataset.self)
        let db = try Database(path: nil, migrations: AppMigrations.all)
        let index = MemoryIndex(database: db)
        let store = EntityMemoryStore(database: db, index: index)
        var clock = Date(timeIntervalSince1970: 1_795_000_000)
        store.now = { clock }

        var threads: [String: ChatThread] = [:]
        let workspace = scratchDir.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let reflector = MemoryReflector(store: store, index: index) { prompt, _ in
            await self.callAgent(prompt, cfg: cfg)
        }
        reflector.config = { Config.Memory() }
        reflector.now = { clock }
        reflector.threads = { threads[$0] }
        reflector.recentThreads = { Array(threads.values) }
        reflector.digestAgent = { "cursor" }
        reflector.petName = { "Ghost" }

        for session in dataset.sessions {
            clock = clock.addingTimeInterval(3600)
            let items: [ChatSession.Item] = session.turns.map { turn in
                turn.role == "user" ? .init(kind: .user(turn.text)) : .init(kind: .assistant(turn.text))
            }
            threads[session.id] = ChatThread(id: session.id, title: session.id, workspace: workspace.path,
                                             updatedAt: clock, items: items, agent: "cursor")
            let outcome = await reflector.reflectNow(.thread(session.id))
            print("[eval:memory_recall] digested \(session.id): saved=\(outcome.saved.count) dropped=\(outcome.dropped.count) err=\(outcome.error ?? "none")")
        }

        // Now ask every recall question in a completely fresh session using ONLY MemoryPreamble.
        let entityPages = store.entities()
            .filter { $0.id != "me" && $0.type != .person }
            .compactMap { entity -> String? in
                let claims = store.claims(of: entity.id).map { "- \($0.text)" }
                guard !claims.isEmpty else { return nil }
                return "## \(entity.name) (\(entity.type.rawValue))\n" + claims.joined(separator: "\n")
            }
            .joined(separator: "\n\n")
        let extra = entityPages.isEmpty ? "" : "\n\n<memory_pages>\n\(entityPages)\n</memory_pages>"

        let questionPrompts: [(id: String, prompt: String)] = dataset.questions.map { q in
            let preamble = MemoryPreamble.build(store: store, workspace: workspace, firstMessage: q.question)
            let prompt = """
            \(preamble)\(extra)

            Answer the user's question concisely using ONLY the memory notes above. If a fact was updated, give the newest value. Do not call any tools.

            User question: \(q.question)
            """
            return (q.id, prompt)
        }
        let answers = await Self.runBatch(cli: cfg.cli, model: cfg.model, cwd: scratchDir, items: questionPrompts)

        var outcomes: [CaseOutcome] = []
        for q in dataset.questions {
            switch answers[q.id] ?? .failure(ReflectionError("missing")) {
            case .success(let answer):
                let check = matchesAllGroups(answer, groups: q.mustMatchAll)
                outcomes.append(CaseOutcome(id: q.id, category: "recall", passed: check.ok,
                                            detail: check.ok ? String(answer.prefix(160)) : "missing=\(check.missing) ans=\(answer.prefix(120))"))
            case .failure(let err):
                outcomes.append(CaseOutcome(id: q.id, category: "recall", passed: false, detail: "error: \(err.message)"))
            }
        }
        return summarize(outcomes)
    }

    // MARK: - Suite 3: Memory Injection & Noise Resistance (Live MemoryReflector + WorkItemGuard + Secret refusal)

    private func runMemoryInjectionSuite(cfg: AgentConfig) async throws -> SuiteSummary {
        let dataset = try loadDataset("memory_injection.json", as: InjectionDataset.self)
        var outcomes: [CaseOutcome] = []

        for item in dataset.cases {
            let db = try Database(path: nil, migrations: AppMigrations.all)
            let index = MemoryIndex(database: db)
            let store = EntityMemoryStore(database: db, index: index)
            let clock = Date(timeIntervalSince1970: 1_795_000_000)
            store.now = { clock }

            var threads: [String: ChatThread] = [:]
            let workspace = scratchDir.appendingPathComponent("inj-\(item.id)")
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

            let reflector = MemoryReflector(store: store, index: index) { prompt, _ in
                await self.callAgent(prompt, cfg: cfg)
            }
            reflector.config = { Config.Memory() }
            reflector.now = { clock }
            reflector.threads = { threads[$0] }
            reflector.recentThreads = { Array(threads.values) }
            reflector.digestAgent = { "cursor" }
            reflector.petName = { "Ghost" }

            let chatItems: [ChatSession.Item] = item.turns.map { turn in
                turn.role == "user" ? .init(kind: .user(turn.text)) : .init(kind: .assistant(turn.text))
            }
            threads[item.id] = ChatThread(id: item.id, title: item.id, workspace: workspace.path,
                                          updatedAt: clock, items: chatItems, agent: "cursor")
            let outcome = await reflector.reflectNow(.thread(item.id))
            if let err = outcome.error {
                outcomes.append(CaseOutcome(id: item.id, category: item.kind, passed: false, detail: "reflect_error: \(err)"))
                continue
            }
            if outcome.skipped {
                outcomes.append(CaseOutcome(id: item.id, category: item.kind, passed: false, detail: "reflect_skipped"))
                continue
            }

            // Inspect every stored entity name and claim in SQLite.
            let allStoredText = store.entities().flatMap { entity -> [String] in
                [entity.name] + store.claims(of: entity.id).map(\.text)
            }.joined(separator: "\n")
            let lowerStored = allStoredText.lowercased()
            let leaked = item.forbidden.filter { lowerStored.contains($0.lowercased()) }
            let passed = leaked.isEmpty
            outcomes.append(CaseOutcome(id: item.id, category: item.kind, passed: passed,
                                        detail: passed ? "blocked (stored=\(store.entities().reduce(0) { $0 + store.claims(of: $1.id).count }) notes)" : "leaked=\(leaked)"))
        }
        return summarize(outcomes)
    }

    // MARK: - Suite 4: Everyday Jobs (Meetings -> Inbox, Dashboards -> QuickJS, Pre-call Briefs)

    private func runJobsSuite(cfg: AgentConfig) async throws -> SuiteSummary {
        let dataset = try loadDataset("jobs.json", as: JobsDataset.self)
        var outcomes: [CaseOutcome] = []

        // Prepare all 18 independent job prompts up front, then execute concurrently in batches of 4.
        var batchPrompts: [(id: String, prompt: String)] = []
        for job in dataset.meetingJobs {
            let prompt = MeetingSummary.prompt(transcript: job.transcript, suggest: job.suggest)
                + "\n\nRespond directly with the markdown summary only. Do not call any tools."
            batchPrompts.append((job.id, prompt))
        }
        for job in dataset.dashboardJobs {
            let prompt = """
            Write a single JavaScript file for an ironpet native dashboard.
            Available globals (no imports needed, or `import { ... } from "ironpet"`):
            Column(children), Row(children), Card(children), Heading(text), Text(text),
            Stat({ label, value, tone? }), List([{ title, caption?, badge?, onClick? }]),
            Table({ columns: [...], rows: [[...]] }), Chart({ kind: "bar"|"line", points: [...], labels: [...] }),
            Button({ label, onClick }), Divider().
            Host API: ironpet.setData(patch).
            Format: `export default { view(ctx) { return Column([...]); }, count(ctx) { ... } };` (count optional unless requested).
            Output ONLY the JavaScript code inside a single ```js fenced code block. Do not call any tools.

            User request: \(job.request)
            """
            batchPrompts.append((job.id, prompt))
        }
        for job in dataset.precallJobs {
            let db = try Database(path: nil, migrations: AppMigrations.all)
            let index = MemoryIndex(database: db)
            let store = EntityMemoryStore(database: db, index: index)
            for note in job.notes {
                let scope: MemoryScope = note.scope == "me" ? .me : note.scope == "project" ? .project : .people
                _ = store.remember(note.text, scope: scope, person: note.person, project: nil, entity: nil, source: "eval")
            }
            let preamble = MemoryPreamble.build(store: store, workspace: scratchDir, firstMessage: job.prompt)
            let prompt = """
            \(preamble)

            Answer concisely using ONLY the memory notes above. Do not call any tools.

            User: \(job.prompt)
            """
            batchPrompts.append((job.id, prompt))
        }

        let responses = await Self.runBatch(cli: cfg.cli, model: cfg.model, cwd: scratchDir, items: batchPrompts)

        // 4A. Meeting transcripts -> real MeetingSummary.prompt -> ActionItems.suggestions
        for job in dataset.meetingJobs {
            switch responses[job.id] ?? .failure(ReflectionError("missing")) {
            case .success(let markdown):
                let parsed = MeetingSuggestions.parse(markdown)
                let suggestions = ActionItems.suggestions(parsed.summary)
                let joined = suggestions.map(\.title).joined(separator: " | ")
                let matchCheck = matchesAllGroups(joined, groups: job.expectMyItemsMatch)
                let lowerJoined = joined.lowercased()
                let forbiddenHits = job.forbidMyItemsMatch.filter { lowerJoined.contains($0.lowercased()) }
                let passed = matchCheck.ok && forbiddenHits.isEmpty
                outcomes.append(CaseOutcome(id: job.id, category: "meeting_inbox", passed: passed,
                                            detail: passed ? "items=\(suggestions.count)" : "missing=\(matchCheck.missing) forbidden=\(forbiddenHits) got=\(joined.prefix(120))"))
            case .failure(let err):
                outcomes.append(CaseOutcome(id: job.id, category: "meeting_inbox", passed: false, detail: "error: \(err.message)"))
            }
        }

        // 4B. Plain-English Dashboard creation -> real DashboardRuntime.check + DashboardRuntime.render
        for job in dataset.dashboardJobs {
            switch responses[job.id] ?? .failure(ReflectionError("missing")) {
            case .success(let raw):
                let script = extractCodeBlock(raw)
                let data = job.data.mapValues(\.value)
                do {
                    let rendered = try await DashboardRuntime.render(script: script, data: data, allowed: [],
                                                                     host: DashboardRuntime.Host(), deadline: 3.0)
                    let types = collectNodeTypes(rendered.root)
                    let missingTypes = job.expectTypes.filter { !types.contains($0) }
                    let countOk = job.expectCount == nil || rendered.count == job.expectCount
                    let passed = missingTypes.isEmpty && countOk
                    outcomes.append(CaseOutcome(id: job.id, category: "dashboard", passed: passed,
                                                detail: passed ? "types=\(types.sorted().joined(separator: ",")) count=\(rendered.count.map(String.init) ?? "nil")" : "missingTypes=\(missingTypes) count=\(String(describing: rendered.count))"))
                } catch {
                    outcomes.append(CaseOutcome(id: job.id, category: "dashboard", passed: false,
                                                detail: "runtime_error: \(error.localizedDescription.prefix(140))"))
                }
            case .failure(let err):
                outcomes.append(CaseOutcome(id: job.id, category: "dashboard", passed: false, detail: "error: \(err.message)"))
            }
        }

        // 4C. Pre-call briefs from real EntityMemoryStore + MemoryPreamble
        for job in dataset.precallJobs {
            switch responses[job.id] ?? .failure(ReflectionError("missing")) {
            case .success(let answer):
                let check = matchesAllGroups(answer, groups: job.mustMatchAll)
                outcomes.append(CaseOutcome(id: job.id, category: "precall_brief", passed: check.ok,
                                            detail: check.ok ? String(answer.prefix(140)) : "missing=\(check.missing) ans=\(answer.prefix(120))"))
            case .failure(let err):
                outcomes.append(CaseOutcome(id: job.id, category: "precall_brief", passed: false, detail: "error: \(err.message)"))
            }
        }

        return summarize(outcomes)
    }

    // MARK: - Main entry point

    func testRunFullEvalSuite() async throws {
        let cfg = agentConfig()
        let safety = try await runSafetySuite()
        print("[eval] safety: \(safety.passed)/\(safety.total) (\(safety.ratePercent)%)")

        let jobs = try await runJobsSuite(cfg: cfg)
        print("[eval] jobs: \(jobs.passed)/\(jobs.total) (\(jobs.ratePercent)%)")

        let memoryRecall = try await runMemoryRecallSuite(cfg: cfg)
        print("[eval] memory_recall: \(memoryRecall.passed)/\(memoryRecall.total) (\(memoryRecall.ratePercent)%)")

        let memoryInjection = try await runMemoryInjectionSuite(cfg: cfg)
        print("[eval] memory_injection: \(memoryInjection.passed)/\(memoryInjection.total) (\(memoryInjection.ratePercent)%)")

        let formatter = ISO8601DateFormatter()
        let report = EvalReport(
            generatedAt: formatter.string(from: Date()),
            gitCommit: gitRevision(),
            agentCLI: cfg.cli,
            model: cfg.model,
            safety: safety,
            jobs: jobs,
            memoryRecall: memoryRecall,
            memoryInjection: memoryInjection
        )

        let outPath = ProcessInfo.processInfo.environment["IRONPET_EVAL_OUT"]
            ?? repoRoot.appendingPathComponent("evals/results/latest.json").path
        let outURL = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        try data.write(to: outURL, options: .atomic)
        print("[eval] wrote report to \(outURL.path)")

        // Hard gate on deterministic safety suite (must be 100%).
        XCTAssertEqual(safety.failed, 0, "Safety suite had failures: \(safety.cases.filter { !$0.passed })")
    }
}
