import AppKit
import WebKit
import Darwin
import CryptoKit
import UniformTypeIdentifiers

// MARK: - Asynchronous owned-child JSONL transport
// All descriptor I/O, framing and JSON decoding run off the AppKit main queue.
// Each chunk is scanned exactly once: a fragmented large line is never rescanned.
final class CodexJSONLFramer {
    var pending = Data()
    let maximum = 24_000_000
    func append(_ bytes: Data, consume: (Data) throws -> Void) throws {
        var start = bytes.startIndex
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                guard let found = memchr(base.advanced(by: offset), 10, raw.count - offset) else { break }
                let end = base.distance(to: UnsafeRawPointer(found))
                let index = bytes.startIndex + end
                guard pending.count + index - start <= maximum else { throw Failure.oversized }
                pending.append(bytes[start..<index])
                if !pending.isEmpty { try consume(pending) }
                pending.removeAll(keepingCapacity: true)
                start = index + 1; offset = end + 1
            }
        }
        guard pending.count + bytes.endIndex - start <= maximum else { throw Failure.oversized }
        pending.append(bytes[start..<bytes.endIndex])
    }
    enum Failure: Error { case oversized, malformed, queueLimit }
    static func failureCode(_ error: Error) -> String {
        switch error {
        case Failure.oversized: return "jsonl_frame_too_large"
        case Failure.queueLimit: return "jsonl_queue_limit"
        default: return "invalid_jsonl"
        }
    }
}

final class CodexPipeConnection {
    let io = DispatchQueue(label: "twos.codex.transport", qos: .userInitiated)
    let launch = DispatchQueue(label: "twos.codex.launch", qos: .userInitiated)
    var onMessage: (([String: Any]) -> Void)?
    var onLaunch: ((Process) -> Void)?
    var onEnd: ((String) -> Void)?
    // Diagnostics contain counts and fixed codes only, never raw stderr/auth data.
    private(set) var stderrBytes = 0
    private var stopped = false
    private var launchFinished = false
    private var reapCallback: (() -> Void)?
    private var reapPolling = false
    private var child: Process?
    private var pipes: [Pipe] = []
    private var readers: [DispatchSourceRead] = []
    private var writer: DispatchSourceWrite?
    private var writes: [Data] = []
    private var writeOffset = 0
    private var writeBytes = 0
    private let framer = CodexJSONLFramer()
    private var messages: [([String: Any], Int)] = []
    private var messageBytes = 0
    private var delivering = false
    private var ending: String?
    private var inputFD: Int32 = -1

    func start(timeout: Double, configure: @escaping () throws -> Process) {
        io.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self, self.child == nil, !self.stopped else { return }
            self.finish("startup_timeout")
        }
        launch.async { [self] in
            do {
                let process = try configure()
                let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
                process.terminationHandler = { [weak self] process in
                    self?.io.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.finish("process_exit_\(process.terminationStatus)") }
                }
                try process.run()
                // Close the parent's copies of child-owned endpoints.
                try? stdin.fileHandleForReading.close(); try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
                io.async { [self] in
                    child = process; launchFinished = true; pipes = [stdin, stdout, stderr]
                    guard !stopped else { closePipes(); stopOwnedChild(process); checkReaped(); return }
                    inputFD = stdin.fileHandleForWriting.fileDescriptor
                    _ = fcntl(inputFD, F_SETFL, fcntl(inputFD, F_GETFL) | O_NONBLOCK)
                    _ = fcntl(inputFD, F_SETNOSIGPIPE, 1)
                    attach(stdout.fileHandleForReading, errorStream: false)
                    attach(stderr.fileHandleForReading, errorStream: true)
                    DispatchQueue.main.async { [weak self] in self?.onLaunch?(process) }
                    flush()
                }
            } catch {
                io.async { [self] in launchFinished = true; finish((error as NSError).domain == "TWOSCodex" ? "executable_missing" : "launch_failed"); checkReaped() }
            }
        }
    }
    private func attach(_ handle: FileHandle, errorStream: Bool) {
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        source.setEventHandler { [weak self] in
            guard let self = self, !self.stopped else { return }
            var bytes = [UInt8](repeating: 0, count: 65536)
            // Bound each drain so cancellation/deadlines cannot starve behind a flood.
            for _ in 0..<16 {
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count == 0 {
                    source.cancel()
                    if !errorStream { self.finish(self.framer.pending.isEmpty ? "stdout_eof" : "truncated_jsonl") }
                    return
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno != EAGAIN && errno != EWOULDBLOCK { self.finish("pipe_read_failed") }
                    return
                }
                if errorStream { self.stderrBytes += count; continue }
                do {
                    try self.framer.append(Data(bytes.prefix(count))) { line in
                        guard let value = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CodexJSONLFramer.Failure.malformed }
                        guard self.messageBytes + line.count <= 48_000_000 else { throw CodexJSONLFramer.Failure.queueLimit }
                        self.messages.append((value, line.count)); self.messageBytes += line.count
                    }
                    self.deliver()
                } catch { self.finish(CodexJSONLFramer.failureCode(error)); return }
            }
        }
        source.setCancelHandler { try? handle.close() }
        readers.append(source); source.resume()
    }
    func send(_ object: [String: Any]) {
        io.async { [self] in
            guard !stopped else { return }
            guard let bytes = try? JSONSerialization.data(withJSONObject: object), writeBytes + bytes.count < 48_000_000 else { finish("outbound_limit"); return }
            writes.append(bytes + Data([10])); writeBytes += bytes.count + 1; flush()
        }
    }
    private func flush() {
        guard !stopped, inputFD >= 0 else { return }
        // Do not hold up stdout/stderr or deadlines when the child stops reading.
        for _ in 0..<16 {
            guard !writes.isEmpty else { return }
            let data = writes[0]
            let count = data.withUnsafeBytes { Darwin.write(inputFD, $0.baseAddress!.advanced(by: writeOffset), min(65536, data.count - writeOffset)) }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if writer == nil {
                        let source = DispatchSource.makeWriteSource(fileDescriptor: inputFD, queue: io)
                        source.setEventHandler { [weak self] in
                            self?.writer?.cancel(); self?.writer = nil; self?.flush()
                        }
                        writer = source; source.resume()
                    }
                    return
                }
                finish("pipe_write_failed"); return
            }
            guard count > 0 else { finish("pipe_write_failed"); return }
            writeOffset += count; writeBytes -= count
            if writeOffset == data.count { writes.removeFirst(); writeOffset = 0 }
        }
        if !writes.isEmpty { io.async { [weak self] in self?.flush() } }
    }
    private func deliver() {
        guard !delivering else { return }
        guard !messages.isEmpty else {
            if let reason = ending { ending = nil; DispatchQueue.main.async { [weak self] in self?.onEnd?(reason) } }
            return
        }
        delivering = true
        let batch = Array(messages.prefix(4)); messages.removeFirst(batch.count)
        messageBytes -= batch.reduce(0) { $0 + $1.1 }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for (message, _) in batch { self.onMessage?(message) }
            self.io.asyncAfter(deadline: .now() + 0.001) { [weak self] in self?.delivering = false; self?.deliver() }
        }
    }
    func cancel(completion: (() -> Void)? = nil) {
        io.async { [self] in reapCallback = completion; finish("cancelled", discard: true); checkReaped() }
    }
    private func checkReaped() {
        guard !reapPolling else { return }
        guard launchFinished, child?.isRunning != true else {
            reapPolling = true
            io.asyncAfter(deadline: .now() + 0.1) { [self] in reapPolling = false; checkReaped() }; return
        }
        if let callback = reapCallback { reapCallback = nil; DispatchQueue.main.async(execute: callback) }
    }
    private func finish(_ reason: String, discard: Bool = false) {
        guard !stopped else { return }; stopped = true
        if discard { messages.removeAll(); messageBytes = 0 }
        ending = reason
        writer?.cancel(); writer = nil
        readers.forEach { $0.cancel() }; readers.removeAll()
        if let input = pipes.first { try? input.fileHandleForWriting.close() }
        inputFD = -1; writes.removeAll(); writeBytes = 0
        if let child = child { stopOwnedChild(child) }
        deliver()
    }
    private func closePipes() {
        for pipe in pipes { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        pipes.removeAll()
    }
    private func stopOwnedChild(_ process: Process) {
        // This Process object was created by this connection. Never find/kill by name.
        io.asyncAfter(deadline: .now() + 1) {
            guard process.isRunning else { return }; process.terminate()
            self.io.asyncAfter(deadline: .now() + 2) {
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}
// MARK: - End asynchronous owned-child transport

// These records belong to TWOS, not to Codex's internal database. A durable
// intent is saved before every mutation; ambiguous delivery is never replayed.
struct CodexDirectory: Codable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64
    let isolated: Bool
}
struct CodexBinding: Codable {
    let thread: String
    let directory: CodexDirectory
    let permission: String
    let createdAt: Double
}
struct CodexAttachment: Codable {
    let id: String
    let name: String
    let mime: String
    let base64: String
    // Preserve the wire representation of retained receipts across upgrades.
    // New imports explicitly describe inline text rather than implying a copy
    // exists in the execution folder.
    var transportVersion: Int? = nil
    var coverage: String? = nil
    var sourceBytes: Int? = nil
    var sourceHash: String? = nil
    var data: Data { Data(base64Encoded: base64) ?? Data() }
    var sha256: String { NativeCodex.digest(data) }
    var input: [String: Any] {
        if mime.hasPrefix("image/") { return ["type": "image", "url": "data:" + mime + ";base64," + base64] }
        let parsing = coverage.flatMap { $0 == "text_full" ? nil : $0 }.map { "Local parsing coverage: \($0). Document images, layout, charts, notes and embedded objects are not included; formulas/macros were not executed. Source SHA256: \(sourceHash ?? "unknown").\n" } ?? ""
        let header = transportVersion == 2
            ? "Text attachment supplied inline: \(name)\nUTF-8 content byte count: \(data.count); SHA256: \(sha256)\nThe exact content follows the next line. This attachment was not copied into the task folder; read it here, not by searching for a file. The hash covers only the content bytes, excluding this header.\n--- BEGIN ATTACHMENT CONTENT ---\n"
            : "Attached file: \(name) (SHA256 \(sha256))\n"
        return ["type": "text", "text": parsing + header + String(decoding: data, as: UTF8.self)]
    }
    var inputs: [[String: Any]] {
        guard transportVersion == 3, mime.hasPrefix("image/") else { return [input] }
        return [["type": "text", "text": "Image attachment supplied next: \(name)\nSource SHA256: \(sourceHash ?? sha256). This label identifies the following image; it does not describe its content."], input]
    }
}
struct CodexOwnerResultCheck: Codable {
    let id: String
    let turn: String
    let resultHash: String
    let recordedAt: Double
}
// A local decision is evidence of what the approval control authorized. It
// never grants capabilities on restore or establishes that a command succeeded.
struct CodexNetworkDecision: Codable {
    let key: String, request: String, item: String?, reason: String?
    let thread: String, turn: String, allowed: Bool, decidedAt: Double
    var origin: String? = nil
}
struct CodexSubmission: Codable {
    let id: String
    let thread: String
    let directory: CodexDirectory
    var text: String
    var attachments: [CodexAttachment]
    let model: String
    let effort: String
    let mode: String
    let createdAt: Double
    let source: String?
    let message: String?
    let instructionHash: String?
    var state: String
    var turn: String?
    var queuedSubmission: String?
    var result: String?
    var error: String?
    var userStopRequested: Bool?
    var deadlineStopRequested: Bool? = nil
    var stopWasRequested: Bool { userStopRequested == true || deadlineStopRequested == true }
    var sourceContentHash: String?
    var supersedes: String?
    var returnState: String?
    // New paired ChatGPT inputs return only by explicit send or by the
    // in-memory opt-in. Historical execution receipts keep their old route.
    var usesReplyControls: Bool?
    // Queued to the native client that already owns this conversation.
    // Never recover one of these by starting a local turn.
    var sentToOpenClient: Bool?
    // Optional for historical receipts. Created only after dispatch-time checks;
    // never used as a substitute for the native permission profile or lease.
    var dispatchContext: String?

    var endedAtUsageLimit: Bool {
        guard state == "failed", result?.isEmpty != false, !stopWasRequested,
              let message = error?.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "’", with: "'").lowercased() else { return false }
        return message.hasPrefix("you've hit your usage limit") || message.hasPrefix("you have hit your usage limit")
            || message == "usage_limit_reached" || message == "usagelimitexceeded"
    }

    var retryOf: String?
    var reroutedModel: String?
    var ownerResultCheck: CodexOwnerResultCheck? = nil
    var networkDecisions: [CodexNetworkDecision]? = nil
    var validOwnerResultCheck: CodexOwnerResultCheck? {
        guard state == "completed", let turn = turn, let result = result, !result.isEmpty,
              let check = ownerResultCheck, check.turn == turn,
              UUID(uuidString: check.id) != nil, check.recordedAt.isFinite, check.recordedAt > 0,
              check.resultHash == NativeCodex.digest(Data(result.utf8)) else { return nil }
        return check
    }
    var input: [[String: Any]] {
        (dispatchContext.flatMap { $0.isEmpty ? nil : $0 }.map { [["type": "text", "text": $0]] } ?? []) + [["type": "text", "text": text]] + attachments.flatMap { $0.inputs }
    }
    var businessResult: String {
        guard state == "completed" else { return "not_completed" }
        // This is a report from the executor, not independent artifact proof.
        let pattern = #"(?im)^\s*(?:[-*]\s+)?(?:\*\*)?(?:BUSINESS_RESULT|RESULT)(?:\*\*)?\s*[:=：]\s*(?:\*\*)?(BLOCKED|FAIL(?:ED)?|PARTIAL|PASS)\b"#
        let text = result ?? "", ns = text as NSString
        let reports = (try? NSRegularExpression(pattern: pattern))?.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)).uppercased() } ?? []
        if reports.contains("BLOCKED") { return "blocked" }
        if reports.contains("FAIL") || reports.contains("FAILED") { return "failed" }
        if reports.contains("PARTIAL") { return "partial" }
        return reports.contains("PASS") ? "reported_pass" : "unverified"
    }
    var businessBlocked: Bool { ["blocked", "failed", "partial"].contains(businessResult) }
    // Keep full paths in the local task. Web previews, receipts and automatic
    // returns use the same rendering, including paths echoed by the executor.
    func webText(_ text: String) -> String { Self.webText(text, workspace: directory.path) }
    static func webText(_ text: String, workspace: String) -> String {
        var value = text
        var replacements = [(workspace, "[workspace]")]
        if workspace.hasPrefix("/private/") {
            replacements.append((String(workspace.dropFirst(8)), "[workspace]"))
        }
        replacements.append((FileManager.default.homeDirectoryForCurrentUser.path, "[home]"))
        for (path, replacement) in replacements where path.count > 1 {
            value = value.replacingOccurrences(of: path, with: replacement)
            if let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed), encoded != path {
                value = value.replacingOccurrences(of: encoded, with: replacement)
            }
        }
        return value
    }
    var webResult: String? { result.map(webText) }
    var card: [String: Any] {
        ["id": id, "source": source ?? "", "message": message ?? "", "hash": sourceContentHash ?? instructionHash ?? "", "state": state,
         "model": model, "effort": effort, "result": webResult ?? "", "error": webText(error ?? ""),
         "businessResult": businessResult, "retryable": businessBlocked, "createdAt": createdAt, "retryOf": retryOf ?? ""]
    }
}
struct CodexLedger: Codable {
    var bindings: [String: CodexBinding] = [:]
    var submissions: [CodexSubmission] = []
    var paused: Set<String> = []
    var drafts: [String: [CodexAttachment]] = [:]
    var mode: String = "steer"
    var settings: [String: [String: String]]?
    // A confirmed source discussion may subsequently send directly to this
    // exact binding. Optional for ledgers saved before one-click handoff.
    var handoffTargets: [String: CodexBinding]?
}

// One native-owned connection; only the bundled local renderer can call it.
// Remote website panes never receive this script-message handler.
final class NativeCodex: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let web: WKWebView
    let resources: URL
    let preferences: URL
    let translate: (String) -> String
    var returnResult: ((String, URL) -> Void)?
    var forwardTarget: (() -> (label: String, binding: String)?)?
    struct Reply {
        let thread: String
        let id: String
        let turn: String
        let body: String
    }
    var pairedService: (() -> String?)?
    var pairedURL: (() -> URL?)?
    var forwardResult: ((Reply, String) -> Void)?
    var forwardPreview: (id: String, hash: String, binding: String, key: String)?
    var directoryChoiceGeneration = 0
    var process: Process?
    var transport: CodexPipeConnection?
    var closingTransport: CodexPipeConnection?
    var connecting = false
    var connectionPhase = "disconnected"
    var connectionError = ""
    var connectionModelsReady = false
    var connectionThreadsReady = false
    var connectionTimeout = 30.0
    var requestTimeout = 40.0
    // Internal injection for compiled fault tests, never supplied by a web page.
    var connectionProcessFactory: (() throws -> Process)?
    let fixtureFramer = CodexJSONLFramer()
    let publicationQueue = DispatchQueue(label: "twos.codex.publication", qos: .userInitiated)
    var statusMetadataChanged: (() -> Void)?
    var diagnosticTail = ""
    var requestID = 0
    var lastRequestFailure: String?
    var requestMethods: [Int: String] = [:]
    var requestArguments: [Int: [String: Any]] = [:]
    var callbacks: [Int: ([String: Any]?) -> Void] = [:]
    var selected: [String: Any]?
    var turnID: String?
    var startingTurn = false
    var loadedThread: String?
    var dispatchGeneration = 0
    var stoppedSubmissions = Set<String>()
    var selectionGeneration = 0
    var connectAfterClosing = false
    var transportGeneration = 0
    var completedTurns = Set<String>()
    var pendingSource: URL?
    var resultSource: URL?
    var candidateResult = ""
    var draftText = ""
    var restoringThread: String?
    var uncertain = false
    var lockFD: Int32 = -1
    var lastHistoryTurn: String?
    var threadCursor: String?
    var threadRows: [[String: Any]] = []
    var projectRows: [[String: Any]] = []
    var projectCursor: String?
    var projectsLoading = false
    var projectChatLoading = Set<String>()
    var projectChatRows: [String: [[String: Any]]] = [:]
    var projectChatCursors: [String: [String: String]] = [:]
    var listAfter: TimeInterval = 0
    var threadsLoading = false
    var tailTurn: String?
    var tailAnchor: String?
    var tailCursor: String?
    var tailLoading = false
    var tailAfter: Double = 0
    var historyCheckedAt: Double = 0
    var historyPollAfter: Double = 0
    var historyLoading = false
    var historyReady = false
    var historyActivityLoading = false
    var historyActivityCursor: String?
    var approvals: [String: [String: Any]] = [:]
    var answeredApprovals = Set<String>()
    private struct TurnInternetAccess: Equatable {
        let thread: String, turn: String, submission: String
        let directory: CodexDirectory
    }
    private var automaticInternet: TurnInternetAccess?
    private var liveInternetScope: TurnInternetAccess? {
        guard connected, !uncertain, !stopRequested, let thread = threadID, let turn = turnID,
              let submission = activeSubmission, let root = ledger.bindings[thread],
              root.permission == "twos-integrated", root.directory.path == cwd else { return nil }
        return TurnInternetAccess(thread: thread, turn: turn, submission: submission, directory: root.directory)
    }
    var stopRequested = false
    var displayItems: [String: [String: Any]] = [:]
    var displayOrder: [String] = []
    private var displaySequence: UInt64 = 0
    private(set) var displayItemRevisions: [String: UInt64] = [:]
    var historyCursor: String?
    var sourceURL: URL?
    var lastResult = ""
    var connected = false
    var pageReady = false
    var pendingUI: [[String: Any]] = []
    var modelIDs = Set<String>()
    var teamSession = false
    var stopTeamTurn: ((String, String) -> Void)?
    // Only a live managed room can attest its current builder and submission.
    var allowsNetworkRequest: ((String, String) -> Bool)?
    var modelCatalog: [[String: Any]] = []
    var ledger = CodexLedger()
    var ledgerReadable = true
    var pendingDirectory: (token: String, directory: CodexDirectory, create: Bool)?
    var artifactSavePanel: NSSavePanel?
    var creatingThread = false
    // A saved conversation is always addressed by its original server ID.
    // Browsing never takes a writer lease or grants filesystem access.
    var historyReply: (thread: String, turn: String, text: String)?
    var releasingThreads = Set<String>()
    private var openClientGrants = Set<String>()
    private var submittingToOpenClient = false
    var afterWriterRelease = [String: () -> Void]()
    var autoForward: (thread: String, binding: String)?
    var autoForwardIDs = Set<String>()
    var submissionPending = false
    var controlledThreads = Set<String>()
    var activeSubmission: String?
    var nextModel = ""
    var nextEffort = ""
    var handoffCandidate: (text: String, source: URL, message: String, hash: String)?
    var handoffChanged: ((CodexSubmission) -> Void)?
    var resumeAfterCreate = false
    var telemetry = CodexTelemetryStore()
    var observationTimer: Timer?
    var observationTick = ProcessInfo.processInfo.systemUptime
    var observationSavedAt = 0.0
    var telemetrySaveError = false
    var usageReading = false
    var runReading = false
    var usageRequestedAt = 0.0
    var usageRetryAfter = 0.0
    var usageBackoff = 300.0
    var usageGeneration = 0
    var accountVerified = false
    let telemetrySessionIdentity = UUID().uuidString
    var usageErrors: [String: String] = [:]

    var ownerDesktopRunning: () -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty }
    var isBusy: Bool { startingTurn || turnID != nil }
    var threadID: String? { selected?["id"] as? String }
    var cwd: String? { selected?["cwd"] as? String }

    init(resources: URL, preferences: URL, translate: @escaping (String) -> String) {
        self.resources = resources; self.preferences = preferences; self.translate = translate
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        restoreLedger()
        restoreTelemetry(); startObservationTimer()
        config.userContentController.add(self, name: "twosCodex")
        web.navigationDelegate = self
        web.loadFileURL(resources.appendingPathComponent("native_codex/index.html"), allowingReadAccessTo: resources)
    }
    func emit(_ kind: String, _ payload: [String: Any] = [:]) {
        let message: [String: Any] = ["kind": kind, "payload": payload]
        guard pageReady else { pendingUI.append(message); return }
        let generation = transportGeneration
        publicationQueue.async { [weak self] in
            guard let data = try? JSONSerialization.data(withJSONObject: message), let json = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.transportGeneration == generation else { return }
                self.web.evaluateJavaScript("window.twosReceive(\(json))", completionHandler: nil)
            }
        }
    }
    func notice(_ text: String) { emit("notice", ["text": translate(text)]) }
    func controlState() {
        statusMetadataChanged?()
        publishForwarding()
        let run=telemetry.runs.values.first{$0.thread==threadID && $0.turn==turnID}
        let activityUnverified=run?.serviceInterrupted==true || run?.state=="unverified"
        emit("control", ["teamMemberWindow": teamSession, "connected": connected, "connecting": connecting, "connectionPhase": connectionPhase, "connectionError": connectionError, "busy": isBusy, "activityUnverified":activityUnverified, "awaitingTurn": startingTurn && turnID == nil, "desktopRunning": ownerDesktopRunning(), "threadId": threadID ?? "", "uncertain": uncertain, "historyReady": historyReady, "controllable": canControl, "ledgerReadable": ledgerReadable, "creatingThread": creatingThread, "controlVerified": threadID.map { controlledThreads.contains($0) } ?? false, "submitting": submissionPending, "mode": ledger.mode, "turnId": turnID ?? "", "nextModel": nextModel, "nextEffort": nextEffort, "stopRequested": stopRequested, "waitingRequests": approvals.count - answeredApprovals.count, "answeringRequests": answeredApprovals.count, "cwd": cwd ?? "", "actualModel": selected?["model"] ?? "", "permission": threadID.flatMap { ledger.bindings[$0]?.permission } ?? ""])
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == resources.appendingPathComponent("native_codex/index.html").standardizedFileURL,
              let value = message.body as? [String: Any], let action = value["action"] as? String else { return }
        // Team authorization is the only composer for this client. Its native
        // approval window can answer the current tool request but cannot start
        // another turn, switch scopes, drain a queue, or change the roster.
        if teamSession && action == "interrupt" {
            guard let thread = value["threadId"] as? String, thread == threadID,
                  let turn = value["turnId"] as? String, turn == turnID, !turn.isEmpty else { return }
            stopTeamTurn?(thread, turn)
            return
        }
        if teamSession && !["ready","answer","copy"].contains(action) {return}
        switch action {
        case "ready":
            resetForwarding()
            pageReady = true
            let queued = pendingUI; pendingUI = []
            for event in queued { emit(event["kind"] as! String, event["payload"] as? [String: Any] ?? [:]) }
            publishLanguage(); controlState(); restoreDraft(); publishTelemetry()
            if connected {
                emit("models", ["items": modelCatalog])
                emit("threads", ["items": threadRows, "more": threadCursor != nil])
                emit("projects", ["items": projectRows, "more": projectCursor != nil])
                if let thread = selected { emit("thread", ["thread": thread]); emitDraft(); loadHistory(older: false) }
                publishQueue(); publishAttachments(); publishDisplaySnapshot()
                for (key, request) in approvals { emit("approval", approvalPayload(key, request)) }
            }
        case "directoryMode": directoryChoiceGeneration += 1; pendingDirectory = nil
        case "connect": connect()
        case "cancelConnection": disconnect()
        case "disconnect": disconnect()
        case "usage": refreshUsage()
        case "cancelUsage": usageGeneration += 1; usageReading = false; publishTelemetry()
        case "runStatus": refreshRunObservation()
        case "historyActivity":
            if value["threadId"] as? String == threadID { loadHistoryActivity(older: value["older"] as? Bool == true) }
        case "reconnect":
            guard uncertain || !isBusy else { return }
            reconnect()
        case "refresh": if connected && !isBusy { listThreads(); listProjects(); loadHistory(older: false, background: historyReady) }; controlState()
        case "moreProjects": listProjects(older: true)
        case "projectThreads": if let id = value["id"] as? String { listProjectThreads(id, older: value["older"] as? Bool == true) }
        case "moreThreads": listThreads(older: true)
        case "select": if let id = value["id"] as? String { selectThread(id) }
        case "send": submitComposer(value)
        case "newTask":
            directoryChoiceGeneration += 1; pendingDirectory = nil
            emit("directoryCleared", [:]); emit("newTask", ["busy": isBusy])
        case "chooseDirectory": chooseDirectory(create: value["create"] as? Bool == true, isolated: value["isolated"] as? Bool != false)
        case "cancelDirectory": directoryChoiceGeneration += 1; pendingDirectory = nil; handoffCandidate = nil
        case "confirmDirectory":
            confirmDirectory(token: value["token"] as? String ?? "", model: value["model"] as? String ?? "", effort: value["effort"] as? String ?? "")
        case "confirmHandoff": confirmHandoff(model: value["model"] as? String ?? "", effort: value["effort"] as? String ?? "", hash: value["hash"] as? String ?? "")
        case "cancelHandoff": handoffCandidate = nil
        case "attach": chooseAttachments()
        case "attachment":
            if value["threadId"] as? String == threadID { importAttachment(name: value["name"] as? String ?? "", mime: value["mime"] as? String ?? "", base64: value["base64"] as? String ?? "") }
        case "removeAttachment":
            if let id = threadID, let item = value["id"] as? String { ledger.drafts[id]?.removeAll(where: { $0.id == item }); if persistLedger() { publishAttachments() } }
        case "mode": if let mode = value["mode"] as? String, ["steer", "queue"].contains(mode) { ledger.mode = mode; persistLedger(); controlState() }
        case "model":
            nextModel = value["model"] as? String ?? ""; nextEffort = value["effort"] as? String ?? ""
            if let id = threadID { if ledger.settings == nil { ledger.settings = [:] }; ledger.settings?[id] = ["model": nextModel, "effort": nextEffort]; persistLedger() }
            controlState()
        case "editQueue": editQueue(value)
        case "deleteQueue": deleteQueue(value["id"] as? String ?? "")
        case "resumeQueue":
            if let id = threadID, !isBusy, !uncertain { ledger.paused.remove(id); if persistLedger() { publishQueue(); dispatchNext() } }
        case "inspectDelivery": reconcileDelivery()
        case "startSavedQueue":
            if let id = value["id"] as? String { startAcceptedQueue(id, recovering: true) }

        case "interrupt": interrupt()
        case "workspace":
            if let cwd = cwd, FileManager.default.fileExists(atPath: cwd) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: cwd) }
        case "artifacts": if value["threadId"] as? String == threadID { listArtifacts() }
        case "artifact": artifactAction(value)
        case "confirmResult": confirmResult(value)
        case "copy":
            if let text = value["text"] as? String, text.utf8.count <= 2_000_000 {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            }
        case "answer": answer(value)
        case "draft":
            if let text = value["text"] as? String, text.utf8.count <= 200_000, value["threadId"] as? String == threadID { saveDraft(text) }
        case "more": loadHistory(older: true)
        case "setAutoForward":
            if value["enabled"] as? Bool != true {
                resetForwarding()
            } else if connected, !uncertain, !teamSession, let thread = threadID,
                      value["threadId"] as? String == thread, let target = forwardTarget?(),
                      value["route"] as? String == Self.digest(Data(target.binding.utf8)) {
                autoForward = (thread, target.binding)
            }
            publishForwarding()
        case "prepareForward", "confirmForward": forwardReply(value, confirm: action == "confirmForward")
        case "cancelForward": forwardPreview = nil
        case "return":
            if !lastResult.isEmpty, let source = resultSource {
                let matching = ledger.submissions.last { $0.thread == threadID && $0.source == source.absoluteString && $0.result == lastResult }
                returnResult?(matching?.webResult ?? lastResult, source)
            }
        default: break
        }
    }
    func readMap(_ name: String) -> [String: String] {
        guard let data = try? Data(contentsOf: preferences.appendingPathComponent(name)),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return value
    }
    @discardableResult func saveMap(_ value: [String: String], _ name: String) -> Bool {
        do { try NativeWorkbench.save(value, at: preferences.appendingPathComponent(name)); return true }
        catch { notice("The draft could not be saved. Keep this window open and copy it before quitting."); return false }
    }
    @discardableResult func saveDraft(_ text: String) -> Bool {
        draftText = text
        var value = ["text": text, "thread": threadID ?? ""]
        if let sourceURL = sourceURL { value["source"] = sourceURL.absoluteString }
        var saved = saveMap(value, "codex-draft.json")
        if let id = threadID, let bytes = try? JSONSerialization.data(withJSONObject: value), let encoded = String(data: bytes, encoding: .utf8) {
            var drafts = readMap("codex-thread-drafts.json"); drafts[id] = encoded
            saved = saveMap(drafts, "codex-thread-drafts.json") && saved
        }
        return saved
    }
    func restoreDraft() {
        let value = readMap("codex-draft.json")
        sourceURL = value["source"].flatMap(URL.init(string:)); draftText = value["text"] ?? ""
        restoringThread = value["thread"].flatMap { $0.isEmpty ? nil : $0 }
        emitDraft(savedThread: restoringThread)
    }
    func emitDraft(savedThread: String? = nil) {
        emit("draft", ["text": draftText, "source": sourceURL?.absoluteString ?? "", "savedThread": savedThread ?? ""])
    }
    func legacyStage(_ text: String, source: URL) {
        guard !isBusy && !uncertain else { notice("Finish or stop the current Codex turn before handing off another request."); return }
        // Preserve a user's existing draft instead of replacing it on handoff.
        sourceURL = source; saveDraft(draftText.isEmpty ? text : draftText + "\n\n" + text)
        emitDraft()
        notice("Review the instructions and destination conversation, then choose Send to Codex.")
    }
    func bindOrigin(_ turn: String) {
        guard let id = threadID, let source = pendingSource else { return }
        var origins = readMap("codex-return-origins.json"); origins[id + "/" + turn] = source.absoluteString
        saveMap(origins, "codex-return-origins.json")
    }
    // History is preview-only. Automatic transfer is armed for this pair
    // in memory, and only for direct sends accepted AFTER opting in.
    func resetForwarding() {
        openClientGrants.removeAll()
        forwardPreview = nil; autoForward = nil; autoForwardIDs.removeAll()
    }
    var visibleReply: Reply? {
        guard !teamSession, historyReady, let thread = threadID, let turn = lastHistoryTurn else { return nil }
        if let item = ledger.submissions.first(where: { $0.thread == thread && $0.turn == turn && $0.state == "completed" }) {
            guard item.source == nil || (item.usesReplyControls == true && pairedURL?()?.absoluteString == item.source),
                  !item.stopWasRequested, let body = item.webResult, !body.isEmpty,
                  body.utf8.count <= 200_000 else { return nil }
            return Reply(thread: thread, id: item.id, turn: turn, body: body)
        }
        guard let saved = historyReply, saved.thread == thread, saved.turn == turn, let path = cwd,
              !ledger.submissions.contains(where: { $0.thread == thread && $0.turn == turn }),
              readMap("codex-return-origins.json")[thread + "/" + turn] == nil else { return nil }
        let body = CodexSubmission.webText(saved.text, workspace: path)
        guard !body.isEmpty, body.utf8.count <= 200_000 else { return nil }
        return Reply(thread: thread, id: "history-" + Self.digest(Data((thread + "/" + turn).utf8)), turn: turn, body: body)
    }
    func publishForwarding() {
        guard !teamSession, pairedService != nil else { return }
        let target = forwardTarget?()
        if let auto = autoForward, auto.thread != threadID || auto.binding != target?.binding || !connected || uncertain {
            resetForwarding()
        }
        let reply = visibleReply
        emit("forwarding", ["service": pairedService?() ?? "", "thread": threadID ?? "",
                            "id": reply?.id ?? "", "turn": reply?.turn ?? "",
                            "route": target.map { Self.digest(Data($0.binding.utf8)) } ?? "",
                            "enabled": autoForward != nil])
    }
    func forwardReply(_ value: [String: Any], confirm: Bool) {
        let preview = forwardPreview
        forwardPreview = nil
        let zh = translate("Back") != "Back"
        guard !teamSession, !isBusy, !submissionPending, !uncertain,
              let thread = threadID, value["threadId"] as? String == thread,
              let item = visibleReply, item.id == value["id"] as? String,
              let target = forwardTarget?(), confirm || value["route"] as? String == Self.digest(Data(target.binding.utf8)) else {
            notice(zh ? "请先打开对侧的目标对话，再核对本轮回复。未发送。" : "Open the destination chat and review the latest answer. Nothing was sent.")
            return
        }
        let body = item.body
        let hash = Self.digest(Data(body.utf8))
        if !confirm {
            let key = UUID().uuidString
            forwardPreview = (item.id, hash, target.binding, key)
            emit("forwardPreview", ["id": item.id, "thread": thread, "key": key, "label": target.label, "body": body])
            return
        }
        guard let preview = preview, preview.id == item.id, preview.hash == hash,
              preview.binding == target.binding, preview.key == value["key"] as? String else {
            emit("forwardWarning", ["text": zh ? "对侧会话或回复已变化，请重新预览。未发送。" : "The destination or reply changed. Preview it again. Nothing was sent."])
            return
        }
        forwardResult?(item, target.binding)
    }
    func publishResult() {
        publishForwarding()
        let latest = ledger.submissions.last { $0.thread == threadID && ["completed", "failed", "interrupted"].contains($0.state) }
        let canForward = forwardTarget != nil && !teamSession && latest?.source == nil &&
            latest?.state == "completed" && latest?.result?.isEmpty == false &&
            latest?.id == ledger.submissions.last(where: { $0.thread == threadID })?.id
        emit("result", ["canForward": canForward, "available": !lastResult.isEmpty && resultSource != nil, "source": resultSource?.absoluteString ?? "",
                        "businessResult": latest?.businessResult ?? "", "transport": latest?.state ?? "",
                        "submissionID": latest?.id ?? "", "turnID": latest?.turn ?? "",
                        "resultHash": latest?.result.map { Self.digest(Data($0.utf8)) } ?? "",
                        "ownerResultConfirmed": latest?.validOwnerResultCheck != nil])
        if latest != nil { listArtifacts(automatic: true) }
    }
    func confirmResult(_ value: [String:Any]) {
        guard !isBusy, !uncertain, let thread = threadID, value["threadId"] as? String == thread,
              let id = value["id"] as? String, let record = ledger.submissions.last(where:{$0.id == id && $0.thread == thread}),
              record.state == "completed", let turn = record.turn, value["turn"] as? String == turn,
              let result = record.result, !result.isEmpty, value["resultHash"] as? String == Self.digest(Data(result.utf8)),
              record.validOwnerResultCheck == nil, let window = web.window else { return }
        let alert = NSAlert()
        alert.messageText = translate("Confirm this result after checking it")
        alert.informativeText = translate("This records your check of this result only. It does not start work, change the executor's report, or accept the whole project.") + "\n" + record.directory.path
        alert.addButton(withTitle:translate("I checked this result")); alert.addButton(withTitle:translate("Cancel"))
        alert.beginSheetModal(for:window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn, !self.isBusy, !self.uncertain, self.threadID == thread,
                  let current = self.ledger.submissions.last(where:{$0.id == id}), current.turn == turn,
                  current.state == "completed", current.result == result, current.validOwnerResultCheck == nil else { return }
            let check = CodexOwnerResultCheck(id:UUID().uuidString,turn:turn,resultHash:Self.digest(Data(result.utf8)),recordedAt:Date().timeIntervalSince1970)
            guard self.changeSubmission(id,{$0.ownerResultCheck = check}) else { return }
            self.publishResult(); self.statusMetadataChanged?()
        }
    }
    @discardableResult func markPending(_ turn: String = "") -> Bool {
        guard let id = threadID else { return false }
        var pending = readMap("codex-pending.json")
        pending[id] = turn.isEmpty ? "unconfirmed:" + (lastHistoryTurn ?? "") : turn
        return saveMap(pending, "codex-pending.json")
    }
    func clearPending() {
        guard let id = threadID else { return }
        var pending = readMap("codex-pending.json"); pending.removeValue(forKey: id); saveMap(pending, "codex-pending.json")
        uncertain = false
    }
    func acquireLock(_ id: String) -> Bool {
        // One TWOS writer for this home/thread, including separate TWOS profiles.
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        let key = Data(home.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        guard let canonical = realpath(FileManager.default.temporaryDirectory.path, nil) else { return false }
        let base = URL(fileURLWithPath: String(cString: canonical)); free(canonical)
        let root = base.appendingPathComponent("twos-codex-locks-\(getuid())/" + key)
        do { try NativeWorkbench.safeDirectory(root) } catch { return false }
        let fd = Darwin.open(root.appendingPathComponent(id + ".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); return false }
        lockFD = fd; return true
    }
    func releaseLock() { if lockFD >= 0 { flock(lockFD, LOCK_UN); Darwin.close(lockFD); lockFD = -1 } }
    func reconnect() {
        guard !isBusy else { reconcileDelivery(); return }
        // Teardown is asynchronous. A fresh attempt is enabled only after the
        // owned process has actually exited; no queue is resumed here.
        if transport != nil || process?.isRunning == true { disconnect(); return }
        connect()
    }
    static func configuredProcess() throws -> Process {
        let paths = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", "/Applications/Codex.app/Contents/Resources/codex"]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw NSError(domain: "TWOSCodex", code: 1, userInfo: [NSLocalizedDescriptionKey: "executable_missing"])
        }
        let child = Process(); child.executableURL = URL(fileURLWithPath: path)
        // This profile is passed only to this process. User config is not edited.
        // It excludes unrelated user files; runtime roots are bound at resume.
        child.arguments = ["app-server", "--listen", "stdio://", "-c", "default_permissions=\"twos-integrated\"", "-c", "features.multi_agent=false", "-c", "features.apps=false", "-c", "features.plugins=false", "-c", "mcp_servers={}", "-c", "web_search=\"disabled\"", "-c", "allow_login_shell=false", "-c", "shell_environment_policy.inherit=\"core\"",
            "-c", "permissions.twos-integrated.filesystem={\":root\"=\"deny\",\":minimal\"=\"read\",\":workspace_roots\"={\".\"=\"write\",\".git\"=\"read\",\".codex\"=\"deny\",\".aws\"=\"deny\",\".ssh\"=\"deny\",\".env\"=\"deny\"}}",
            "-c", "permissions.twos-integrated.network.enabled=false"]
        // Program installations are readable; user profiles and unrelated data
        // are still outside the selected workspace boundary.
        if let index = child.arguments!.firstIndex(where: { $0.hasPrefix("permissions.twos-integrated.filesystem=") }) {
            var table = String(child.arguments![index].dropLast())
            for path in ["/usr/local/bin/node", "/opt/homebrew/bin/node", "/usr/bin/python3", "/System/Library/OpenSSL/openssl.cnf"] where FileManager.default.fileExists(atPath: path) {
                let actual = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard ["/usr/local/", "/opt/homebrew/", "/usr/bin/", "/System/Library/", "/Applications/", "/Library/Developer/"].contains(where: { actual.hasPrefix($0) }) else { continue }
                let escaped = actual.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                table += ",\"" + escaped + "\"=\"read\""
            }
            child.arguments![index] = table + "}"
        }
        child.arguments! += ["-c", "permissions.twos-team-review.filesystem={\":root\"=\"deny\",\":minimal\"=\"read\",\":workspace_roots\"={\".\"=\"read\"}}",
                             "-c", "permissions.twos-team-review.network.enabled=false"]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "OPENAI_API_KEY"); env.removeValue(forKey: "CODEX_ACCESS_TOKEN")
        child.environment = env
        child.currentDirectoryURL = FileManager.default.temporaryDirectory
        return child
    }
    func connectSelectedPane() {
        if closingTransport != nil {
            connectAfterClosing = true
        } else {
            connect()
        }
    }
    func connect() {
        guard !connecting, transport == nil, closingTransport == nil, process?.isRunning != true else { return }
        transportGeneration += 1; let generation = transportGeneration
        connecting = true; connected = false; connectionPhase = "starting"; connectionError = ""
        connectionModelsReady = false; connectionThreadsReady = false
        projectsLoading = false; projectChatLoading.removeAll(); threadsLoading = false; historyPollAfter = 0; tailLoading = false; tailTurn = nil; tailAnchor = nil; tailCursor = nil
        accountVerified = false; usageReading = false; usageGeneration += 1; usageRequestedAt = 0
        historyReady = false; controlState()
        let connection = CodexPipeConnection(); transport = connection
        connection.onMessage = { [weak self, weak connection] value in
            guard let self = self, self.transportGeneration == generation, self.transport === connection else { return }
            self.accept(value)
        }
        connection.onEnd = { [weak self, weak connection] reason in
            guard let self = self, self.transportGeneration == generation, self.transport === connection else { return }
            self.endConnection(reason)
        }
        connection.onLaunch = { [weak self, weak connection] child in
            guard let self = self, self.transportGeneration == generation, self.transport === connection else { return }
            self.process = child; self.connectionPhase = "handshake"; self.controlState()
            self.request("initialize", ["clientInfo": ["name": "twos_integrated_workbench", "title": "Tianma Work OS", "version": "1.0.20"], "capabilities": ["experimentalApi": true]]) { [weak self] result in
                guard let self = self, self.transportGeneration == generation else { return }
                guard result != nil else { self.endConnection("handshake_failed"); return }
                self.write(["method": "initialized"])
                self.connectionPhase = "authentication"; self.controlState()
                self.request("account/read", ["refreshToken": false]) { [weak self] account in
                    guard let self = self, self.transportGeneration == generation else { return }
                    guard let account = account else { self.endConnection("authentication_read_failed"); return }
                    if account["requiresOpenaiAuth"] as? Bool != false && !(account["account"] is [String: Any]) {
                        self.endConnection("authentication_required"); return
                    }
                    if self.teamSession, (account["account"] as? [String:Any])?["type"] as? String != "chatgpt" {
                        self.endConnection("included_plan_required"); return
                    }
                    self.connected = true; self.connectionPhase = "catalogs"; self.controlState()
                    if self.teamSession {self.connectionThreadsReady=true} else {self.listThreads()}
                    self.request("model/list", ["limit": 100]) { [weak self] result in
                        guard let self = self, self.transportGeneration == generation else { return }
                        guard let models = result?["data"] as? [[String: Any]] else { self.endConnection("model_list_failed"); return }
                        self.modelCatalog = models; self.modelIDs = Set(models.compactMap { $0["model"] as? String })
                        self.emit("models", ["items": models]); self.connectionModelsReady = true; self.finishConnection()
                    }
                }
            }
        }
        let canRequestNetwork = teamSession && allowsNetworkRequest != nil
        connection.start(timeout: connectionTimeout, configure: connectionProcessFactory ?? {
            let process = try Self.configuredProcess()
            if canRequestNetwork { process.arguments! += ["-c", "features.request_permissions_tool=true"] }
            return process
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + connectionTimeout) { [weak self] in
            guard let self = self, self.transportGeneration == generation, self.connecting else { return }
            self.endConnection("connection_timeout_" + self.connectionPhase)
        }
    }
    func finishConnection() {
        guard connecting, connected, connectionModelsReady, connectionThreadsReady else { return }
        connecting = false; connectionPhase = "connected"; controlState()
        if !teamSession {refreshUsage(); listProjects()}
        // Reading a selected conversation must never resume queued execution.
        if let id = threadID ?? restoringThread { selectThread(id) }
    }
    func endConnection(_ reason: String) {
        let connection = transport
        automaticInternet = nil
        transportGeneration += 1; dispatchGeneration += 1; selectionGeneration += 1; usageGeneration += 1
        historyReply = nil; resetForwarding()
        transport = nil
        if let connection = connection { closingTransport = connection }
        connected = false; connecting = false; connectionPhase = "disconnected"; connectionError = reason
        accountVerified = false; usageReading = false; runReading = false; historyLoading = false; historyReady = false; historyActivityLoading = false; historyActivityCursor = nil
        let unresolved = isBusy || submissionPending || uncertain
        uncertain = unresolved; releaseLock()
        turnID = nil; startingTurn = false; loadedThread = nil; controlledThreads.removeAll(); releasingThreads.removeAll(); afterWriterRelease.removeAll(); submissionPending = false; creatingThread = false
        for item in ledger.submissions where !["completed", "failed", "interrupted", "cancelled", "rejected"].contains(item.state) { ledger.paused.insert(item.thread) }
        persistLedger(); publishQueue()
        callbacks.removeAll(); requestMethods.removeAll(); requestArguments.removeAll()
        approvals.removeAll(); answeredApprovals.removeAll(); stopRequested = false
        emit("clearApprovals"); controlState(); publishTelemetry()
        // No synchronous wait, and no replacement child until the old one is gone.
        if let connection = connection {
            connectionPhase = "closing"; controlState()
            connection.cancel { [weak self, weak connection] in
                guard let self = self, self.closingTransport === connection else { return }
                self.closingTransport = nil; self.process = nil; self.connectionPhase = "disconnected"; self.controlState()
                if self.connectAfterClosing {
                    self.connectAfterClosing = false
                    self.connect()
                }
            }
        }
    }
    func write(_ object: [String: Any]) { transport?.send(object) }
    func request(_ method: String, _ params: [String: Any], completion: @escaping ([String: Any]?) -> Void) {
        requestID += 1; let id = requestID; let generation = transportGeneration; callbacks[id] = completion; requestMethods[id] = method; requestArguments[id] = params
        write(["id": id, "method": method, "params": params])
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            guard let self = self, self.transportGeneration == generation, let callback = self.callbacks.removeValue(forKey: id) else { return }
            if !method.hasPrefix("account/") { self.notice("Codex has not confirmed this request. Do not resend it until the conversation has been checked.") }
            self.lastRequestFailure = "timeout"; self.requestMethods.removeValue(forKey: id); self.requestArguments.removeValue(forKey: id); callback(nil)
        }
    }
    // Synchronous injection used only by state-machine fixtures. Production
    // decoding is performed by CodexPipeConnection on its private I/O queue.
    func receive(_ bytes: Data) {
        do { try fixtureFramer.append(bytes) { line in
            guard let value = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CodexJSONLFramer.Failure.malformed }
            accept(value)
        } } catch { endConnection(CodexJSONLFramer.failureCode(error)) }
    }
    func accept(_ value: [String: Any]) {
            if value["method"] == nil, let id = value["id"] as? Int, let callback = callbacks.removeValue(forKey: id) {
                let replyMethod = requestMethods.removeValue(forKey: id) ?? ""; requestArguments.removeValue(forKey: id); lastRequestFailure = nil
                if let error = value["error"] as? [String: Any] {
                    lastRequestFailure = error["message"] as? String
                    let writerConflict = replyMethod == "thread/resume" && !teamSession && lastRequestFailure == "thread " + (threadID ?? "") + " already has an active writer"
                    if !replyMethod.hasPrefix("account/") && !writerConflict { emit("notice", ["text": translate("The local Codex service rejected this request. Saved work is retained."), "code": error["code"] as? Int ?? -1, "detail": error["message"] as? String ?? ""]) }
                    callback(nil)
                } else { callback(value["result"] as? [String: Any] ?? [:]) }
                return
            }
            guard let method = value["method"] as? String, let params = value["params"] as? [String: Any] else { return }
            if accountNotification(method, params) { return }
            observeEvent(method, params, requestID: value["id"])
            let target = params["threadId"] as? String
            if let id = value["id"] {
                guard target == threadID, !uncertain, activeSubmission != nil, let turn = params["turnId"] as? String, turn == turnID,
                      ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval", "item/tool/requestUserInput"].contains(method) else {
                    write(["id": id, "error": ["code": -32601, "message": "Request not supported by this client"]]); return
                }
                let key = UUID().uuidString
                let duplicate = approvals.first { Self.sameRequestID($0.value["id"], id) }
                if duplicate != nil { return }
                let request: [String: Any] = ["id": id, "method": method, "params": params]
                approvals[key] = request
                let payload = approvalPayload(key, request)
                if payload["networkForTurn"] as? Bool == true, let grant = automaticInternet, grant == liveInternetScope {
                    answer(["key": key, "decision": "accept"], usingTurnGrant: true)
                    if answeredApprovals.contains(key) { return }
                }
                emit("approval", payload); controlState(); return
            }
            guard target == threadID else { return }
            if method == "model/rerouted", let eventTurn=params["turnId"] as? String, eventTurn==turnID,
               let active=activeSubmission {
                _ = changeSubmission(active) { $0.reroutedModel = params["toModel"] as? String ?? "UNKNOWN" }
            }
            if method == "serverRequest/resolved" {
                for (key, request) in approvals where Self.sameRequestID(request["id"], params["requestId"]) {
                    approvals.removeValue(forKey: key); answeredApprovals.remove(key); emit("answered", ["key": key])
                }
                controlState(); return
            }
            if method == "turn/started", let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String,
               !startingTurn, turnID == nil, controlledThreads.contains(target ?? "") {
                turnID = id; uncertain = true; activeSubmission = nil; pendingSource = nil; candidateResult = ""; resultSource = nil
                if let target = target { ledger.paused.insert(target) }; persistLedger(); markPending(id)
                notice("Another input started this turn. Its control and approvals are not assigned to this delivery; queued work is paused."); controlState()
            }
            if method == "turn/started", let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String, startingTurn || turnID == id {
                if !completedTurns.contains(id) {
                    turnID = id; startingTurn = false; markPending(id)
                    // userMessage.clientId below, not a coincident turn event,
                    // proves which immutable input actually started this turn.
                    controlState()
                }
            }
            if method == "item/started", let item = params["item"] as? [String: Any], item["type"] as? String == "userMessage",
               let eventTurn = params["turnId"] as? String, eventTurn == turnID {
                if let clientID = item["clientId"] as? String, let record = ledger.submissions.first(where: { $0.id == clientID && $0.thread == threadID }) {
                    if record.id == activeSubmission { bindOrigin(eventTurn) }
                    changeSubmission(clientID) { $0.turn = eventTurn; $0.state = $0.mode == "steer" ? "accepted" : "running" }
                    if (stoppedSubmissions.contains(clientID) || record.stopWasRequested), record.id == activeSubmission { requestInterrupt(record.thread, turn: eventTurn) }
                } else {
                    uncertain = true; pendingSource = nil
                    if let target = target { ledger.paused.insert(target) }; persistLedger()
                    notice("An input from another client appeared in this turn. Automatic handoff and queued dispatch are paused pending control verification."); controlState()
                }
            }
            if method == "turn/completed", let turn = params["turn"] as? [String: Any], let id = turn["id"] as? String, id == turnID || startingTurn {
                completedTurns.insert(id); bindOrigin(id)
                if turn["status"] as? String == "completed" {
                    lastResult = candidateResult
                    resultSource = ledger.submissions.contains(where: { $0.turn == id && $0.usesReplyControls == true }) ? nil :
                        readMap("codex-return-origins.json")[((threadID ?? "") + "/" + id)].flatMap(URL.init(string:))
                }
                for index in ledger.submissions.indices where ledger.submissions[index].thread == threadID && ledger.submissions[index].turn == id && !["rejected", "cancelled"].contains(ledger.submissions[index].state) {
                    ledger.submissions[index].state = turn["status"] as? String ?? "failed"
                    ledger.submissions[index].result = candidateResult
                    ledger.submissions[index].error = (turn["error"] as? [String: Any])?["message"] as? String
                }
                if let thread = threadID, turn["status"] as? String != "completed" || ledger.submissions.contains(where: { $0.thread == thread && $0.turn == id && $0.businessBlocked }) { ledger.paused.insert(thread) }
                let savedResult = persistLedger()
                if savedResult {
                    let finished = ledger.submissions.filter { $0.thread == threadID && $0.turn == id && !["rejected", "cancelled"].contains($0.state) }
                    for record in finished { handoffChanged?(record) }
                }
                let armed = activeSubmission.flatMap { autoForwardIDs.remove($0) }
                let shouldForward = savedResult && !stopRequested && !uncertain && turn["status"] as? String == "completed"
                activeSubmission = nil
                automaticInternet = nil
                lastHistoryTurn = id; turnID = nil; startingTurn = false; approvals.removeAll(); answeredApprovals.removeAll(); stopRequested = false; clearPending(); releaseLock(); controlState(); publishResult(); publishQueue()
                if shouldForward, let armed = armed, let auto = autoForward,
                   auto.thread == threadID, auto.binding == forwardTarget?()?.binding,
                   let reply = visibleReply, reply.id == armed, reply.turn == id {
                    forwardResult?(reply, auto.binding)
                }
                if let thread = threadID { releaseIdleWriter(thread) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.dispatchNext() }
                emit("turnCompleted", ["turnId":id,"status": turn["status"] ?? "unknown", "error": turn["error"] ?? NSNull()]); return
            }
            if let eventTurn = params["turnId"] as? String, eventTurn != turnID { return }
            if method == "item/started" || method == "item/completed", let item = params["item"] as? [String: Any] {
                if item["type"] as? String == "reasoning" {
                    rememberDisplayItem(["id": item["id"] ?? "", "type": "reasoning", "summary": item["summary"] ?? []])
                    emit("summary", ["id": item["id"] ?? "", "summary": item["summary"] ?? []]); return
                }
                if method == "item/completed" {
                    for (key, request) in approvals where (request["params"] as? [String: Any])?["itemId"] as? String == item["id"] as? String {
                        approvals.removeValue(forKey: key); answeredApprovals.remove(key); emit("answered", ["key": key])
                    }
                    controlState()
                }
                if method == "item/completed", item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                    if item["phase"] as? String != "commentary" { candidateResult = text }
                }
            }
            if method.hasPrefix("item/reasoning/") && method != "item/reasoning/summaryTextDelta" { return }
            if ["item/started", "item/completed", "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta", "item/reasoning/summaryTextDelta", "turn/plan/updated", "turn/diff/updated", "item/mcpToolCall/progress", "error"].contains(method) {
                rememberDisplayEvent(method, params)
                emit("event", ["method": method, "params": params])
            }
    }
    func listThreads(older: Bool = false) {
        guard connected, !teamSession, !threadsLoading else { return }
        let connection = transportGeneration
        var params: [String: Any] = ["limit": 50, "sortKey": "updated_at", "useStateDbOnly": true]
        if older { guard let cursor = threadCursor else { return }; params["cursor"] = cursor }
        threadsLoading = true; listAfter = Date().timeIntervalSince1970 + 20
        request("thread/list", params) { [weak self] result in
            guard let self = self, self.transportGeneration == connection else { return }
            self.threadsLoading = false
            guard let rows = result?["data"] as? [[String: Any]] else {
                if self.connecting { self.endConnection("thread_list_failed") }; return
            }
            if older { self.threadRows += rows } else { self.threadRows = rows }
            self.threadCursor = result?["nextCursor"] as? String
            self.emit("threads", ["items": self.threadRows, "more": self.threadCursor != nil])
            if self.connecting { self.connectionThreadsReady = true; self.finishConnection() }
        }
    }
    // Public protocol metadata only. Folder aliases are identified as such in
    // the view; they do not grant project membership or task permissions.
    func listProjects(older: Bool = false) {
        guard connected, !teamSession, !projectsLoading else { return }
        var params: [String: Any] = ["limit": 50, "sortKey": "position"]
        if older { guard let cursor = projectCursor else { return }; params["cursor"] = cursor }
        let connection = transportGeneration; projectsLoading = true
        request("project/list", params) { [weak self] result in
            guard let self = self, self.transportGeneration == connection else { return }
            self.projectsLoading = false
            guard let rows = result?["data"] as? [[String: Any]] else {
                self.emit("projects", ["items": self.projectRows, "more": false, "error": "project_metadata_unavailable"]); return
            }
            if older { self.projectRows = Self.uniqueRows(self.projectRows + rows) } else { self.projectRows = rows }
            self.projectCursor = result?["nextCursor"] as? String
            self.emit("projects", ["items": self.projectRows, "more": self.projectCursor != nil])
        }
    }
    static func uniqueRows(_ rows: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<String>()
        return rows.filter { row in guard let id = row["id"] as? String else { return false }; return seen.insert(id).inserted }
    }
    func listProjectThreads(_ id: String, older: Bool = false) {
        guard connected, !projectChatLoading.contains(id), let project = projectRows.first(where: { $0["id"] as? String == id }) else { return }
        let roots = (project["roots"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        // Bound each page. No directory is opened and no chat body is requested.
        var queries: [(String, [String: Any])] = [("project", ["projectId": id])]
        for root in Array(Set(roots)).sorted().prefix(8) { queries.append(("cwd:" + root, ["cwd": root])) }
        if older { queries = queries.filter { projectChatCursors[id]?[$0.0] != nil } }
        guard !queries.isEmpty else { return }
        let connection = transportGeneration
        projectChatLoading.insert(id)
        var rows = older ? projectChatRows[id] ?? [] : []
        var cursors = older ? projectChatCursors[id] ?? [:] : [:]
        var failed = false
        func next(_ index: Int) {
            guard self.connected, self.transportGeneration == connection else { return }
            guard index < queries.count else {
                self.projectChatLoading.remove(id)
                self.projectChatRows[id] = Self.uniqueRows(rows); self.projectChatCursors[id] = cursors
                self.emit("projectThreads", ["id": id, "items": self.projectChatRows[id] ?? [], "more": !cursors.isEmpty, "error": failed ? "project_chats_read_failed" : ""]); return
            }
            let (key, filter) = queries[index]
            var params: [String: Any] = ["limit": 50, "sortKey": "updated_at", "useStateDbOnly": true]
            params.merge(filter) { _, new in new }
            if older { params["cursor"] = cursors[key] }
            self.request("thread/list", params) { result in
                guard self.transportGeneration == connection else { return }
                if let data = result?["data"] as? [[String: Any]] { rows += data; cursors[key] = result?["nextCursor"] as? String }
                else { failed = true }
                next(index + 1)
            }
        }
        next(0)
    }
    func refreshSavedHistoryIfDue() {
        let now = Date().timeIntervalSince1970
        guard connected, pageReady, !isBusy, !submissionPending, !historyLoading else { return }
        if !teamSession, !connecting, now >= listAfter, web.window?.isVisible == true,
           threadRows.count <= 50 { listThreads() }
        guard historyReady, threadID != nil, now >= historyPollAfter else { return }
        loadHistory(older: false, background: true)
    }
    func selectThread(_ id: String) {
        guard connected, !isBusy, !submissionPending, !creatingThread, UUID(uuidString: id) != nil else {
            notice("The current task is still running. You can prepare a new folder now and switch after it finishes."); controlState(); return
        }
        if id != threadID { resetForwarding() }
        historyReply = nil
        selectionGeneration += 1; let generation = selectionGeneration
        request("thread/read", ["threadId": id, "includeTurns": false]) { [weak self] result in
            guard let self = self, self.selectionGeneration == generation, !self.isBusy, !self.submissionPending else { return }
            guard let thread = result?["thread"] as? [String: Any], thread["id"] as? String == id else {
                self.notice(self.translate("Back") == "Back" ? "Unable to open this chat. Check the original Codex account and try again." : "无法打开这条对话。请检查原 Codex 账号后重试。")
                return
            }
            let previous = self.threadID
            if previous != id {
                if let previous = previous { self.releaseIdleWriter(previous) }
                self.handoffCandidate = nil
                self.emit("handoffReceipt", [:])
                if previous != nil { self.saveDraft(self.draftText) }
                if let saved = self.readMap("codex-thread-drafts.json")[id], let bytes = saved.data(using: .utf8),
                   let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: String] {
                    self.draftText = value["text"] ?? ""; self.sourceURL = value["source"].flatMap(URL.init(string:))
                } else if previous != nil || (self.restoringThread != nil && self.restoringThread != id) {
                    self.draftText = ""; self.sourceURL = nil
                }
            }
            self.displayItems.removeAll(); self.displayOrder.removeAll(); self.displayItemRevisions.removeAll(); self.approvals.removeAll(); self.answeredApprovals.removeAll(); self.emit("clearApprovals")
            self.lastHistoryTurn = nil; self.historyCheckedAt = 0; self.historyPollAfter = 0; self.tailTurn = nil; self.tailAnchor = nil; self.tailCursor = nil; self.tailLoading = false; self.tailAfter = 0
            self.selected = thread; self.lastResult = ""; self.resultSource = nil; self.historyCursor = nil; self.historyLoading = false; self.historyReady = false; self.historyActivityLoading = false; self.historyActivityCursor = nil; self.runReading = false
            self.uncertain = self.readMap("codex-pending.json")[id] != nil
            self.nextModel = self.ledger.settings?[id]?["model"] ?? thread["model"] as? String ?? ""; self.nextEffort = self.ledger.settings?[id]?["effort"] ?? thread["reasoningEffort"] as? String ?? ""
            self.saveDraft(self.draftText)
            self.publishQueue(); self.publishAttachments()
            self.emit("thread", ["thread": thread]); self.emitDraft(); self.publishResult(); self.controlState(); self.loadHistory(older: false)
        }
    }
    func loadHistory(older: Bool, background: Bool = false) {
        guard connected, let id = threadID, !historyLoading else { return }
        let generation = selectionGeneration; historyLoading = true
        historyPollAfter = Date().timeIntervalSince1970 + (teamSession ? 10 : 4)
        // A turn count is not a byte bound: a single development turn can hold
        // hundreds of MB of tool/image history. Never eagerly request full turns.
        var params: [String: Any] = ["threadId": id, "limit": 10, "sortDirection": "desc", "itemsView": "summary"]
        if older { guard let cursor = historyCursor else { historyLoading = false; return }; params["cursor"] = cursor }
        request("thread/turns/list", params) { [weak self] result in
            guard let self = self, self.threadID == id, self.selectionGeneration == generation else { return }
            self.historyLoading = false
            guard let result = result, result["data"] is [[String: Any]] else {
                self.historyPollAfter = Date().timeIntervalSince1970 + 30
                self.emit("historySync", ["threadId": id, "at": self.historyCheckedAt, "error": "read_failed"])
                if !background { self.emit("historyReadError", ["threadId": id]) }; self.controlState(); return
            }
            if !background { self.historyCursor = result["nextCursor"] as? String }
            var turns = result["data"] as? [[String: Any]] ?? []
            for n in turns.indices {
                var items = turns[n]["items"] as? [[String: Any]] ?? []
                for i in items.indices where items[i]["type"] as? String == "reasoning" {
                    items[i] = ["id": items[i]["id"] ?? "", "type": "reasoning", "summary": items[i]["summary"] ?? []]
                }
                turns[n]["items"] = items
                // A reader may project a live official turn as interrupted.
                // Publish the checked terminal separately from that raw status.
                if let terminal = self.confirmedHistoryTerminal(turns[n]) { turns[n]["twosConfirmedTerminal"] = terminal }
                else { turns[n]["twosConfirmedTerminal"] = NSNull() }
            }
            if !older {
                self.historyReply = nil
                if let turn = turns.first, self.confirmedHistoryTerminal(turn) == "completed",
                   let items = turn["items"] as? [[String: Any]],
                   let reply = items.last(where: { $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary" })?["text"] as? String,
                   !reply.isEmpty, reply.utf8.count < 200_000 {
                    if let tid = turn["id"] as? String { self.historyReply = (id, tid, reply) }
                }
                self.lastHistoryTurn = turns.first?["id"] as? String
                let openTurn = turns.first.flatMap { self.confirmedHistoryTerminal($0) == nil ? $0["id"] as? String : nil }
                if self.tailTurn != openTurn { self.tailTurn = openTurn; self.tailAnchor = nil; self.tailCursor = nil; self.tailAfter = 0 }
                let pending = self.readMap("codex-pending.json")[id]
                if let pending = pending {
                    let candidate = pending.hasPrefix("unconfirmed:") ? turns.first : turns.first(where: { $0["id"] as? String == pending })
                    if let turn = candidate, let tid = turn["id"] as? String,
                       self.confirmedHistoryTerminal(turn) != nil,
                       !pending.hasPrefix("unconfirmed:") || tid != String(pending.dropFirst(12)) { self.clearPending() }
                }
                self.historyReady = true
                if self.uncertain { self.notice("The last execution has no confirmed final state. Inspect its history; TWOS will not repeat it.") }
                self.controlState()
                self.reconcileSavedInputs(turns)
            }
            if self.lastResult.isEmpty {
                let origins = self.readMap("codex-return-origins.json")
                for turn in turns where self.confirmedHistoryTerminal(turn) == "completed" {
                    guard let tid = turn["id"] as? String, let source = origins[id + "/" + tid].flatMap(URL.init(string:)) else { continue }
                    if self.ledger.submissions.contains(where: { $0.turn == tid && $0.usesReplyControls == true }) { break }
                    let items = turn["items"] as? [[String: Any]] ?? []
                    if let item = items.last(where: { $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary" }), let text = item["text"] as? String, !text.isEmpty {
                        self.lastResult = text; self.resultSource = source; break
                    }
                }
            }
            self.reconcileObservations(thread: id, turns: turns)
            self.historyCheckedAt = Date().timeIntervalSince1970
            self.emit("historySync", ["threadId": id, "at": self.historyCheckedAt, "source": "thread/turns/list · summary", "scope": self.canControl ? "controlled" : "saved_readonly"])
            self.emit("history", ["threadId": id, "turns": turns, "older": older, "background": background, "more": self.historyCursor != nil]); self.publishDisplaySnapshot(); self.publishResult(); self.refreshRecentActivityIfDue()
        }
    }
    static func safeHistoryEntries(_ entries: [[String: Any]]) -> [[String: Any]] {
        entries.compactMap { entry in
            guard let turn = entry["turnId"] as? String, var item = entry["item"] as? [String: Any] else { return nil }
            guard ["userMessage", "agentMessage", "reasoning", "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "imageView", "plan"].contains(item["type"] as? String ?? "") else { return nil }
            if item["type"] as? String == "reasoning" { item = ["id": item["id"] ?? "", "type": "reasoning", "summary": item["summary"] ?? []] }
            return ["turnId": turn, "item": item]
        }
    }
    func refreshRecentActivityIfDue() {
        guard connected, pageReady, historyReady, !isBusy, !tailLoading, !historyLoading,
              let id = threadID, let turn = tailTurn, Date().timeIntervalSince1970 >= tailAfter else { return }
        let generation = selectionGeneration, connection = transportGeneration
        tailLoading = true; tailAfter = Date().timeIntervalSince1970 + 3
        // Item anchors are exclusive. Read forward from our last exact item;
        // never scan a complete long turn or infer completion from its projection.
        func read(head: Bool, page: Int) {
            guard self.threadID == id, self.selectionGeneration == generation, self.transportGeneration == connection else { return }
            guard self.tailTurn == turn else { self.tailLoading = false; return }
            var params: [String: Any] = ["threadId": id, "turnId": turn, "limit": head ? 10 : 5, "sortDirection": head ? "desc" : "asc"]
            if !head {
                if let cursor = self.tailCursor { params["cursor"] = cursor }
                else if let anchor = self.tailAnchor { params["cursor"] = ["type": "item", "itemId": anchor] }
            }
            self.request("thread/items/list", params) { result in
                guard self.threadID == id, self.selectionGeneration == generation, self.transportGeneration == connection else { return }
                guard self.tailTurn == turn else { self.tailLoading = false; return }
                guard let rows = result?["data"] as? [[String: Any]], rows.allSatisfy({ $0["turnId"] as? String == turn }) else {
                    self.tailLoading = false; self.tailAfter = Date().timeIntervalSince1970 + 30
                    self.emit("historySync", ["threadId": id, "at": self.historyCheckedAt, "error": "recent_activity_read_failed"]); return
                }
                let chronological = head ? Array(rows.reversed()) : rows
                self.emit("recentHistory", ["threadId": id, "turnId": turn, "entries": Self.safeHistoryEntries(chronological)])
                if head {
                    if self.tailAnchor == nil { self.tailAnchor = (rows.first?["item"] as? [String: Any])?["id"] as? String }
                } else {
                    if let last = (rows.last?["item"] as? [String: Any])?["id"] as? String { self.tailAnchor = last }
                    self.tailCursor = result?["nextCursor"] as? String
                    if self.tailCursor != nil, page < 3 { read(head: false, page: page + 1); return }
                    if self.tailCursor == nil { read(head: true, page: page + 1); return }
                }
                self.tailLoading = false; self.historyCheckedAt = Date().timeIntervalSince1970
                self.emit("historySync", ["threadId": id, "at": self.historyCheckedAt, "source": "thread/items/list", "scope": "recent_readonly", "catchingUp": self.tailCursor != nil])
            }
        }
        read(head: tailAnchor == nil, page: 0)
    }
    // Explicit, read-only item pages preserve access to saved tool activity
    // without pulling every full turn during connection or status refresh.
    func loadHistoryActivity(older: Bool) {
        guard connected, let id = threadID, !historyActivityLoading else { return }
        let generation = selectionGeneration
        var params: [String: Any] = ["threadId": id, "limit": 5, "sortDirection": "desc"]
        if older { guard let cursor = historyActivityCursor else { return }; params["cursor"] = cursor }
        historyActivityLoading = true
        emit("historyActivity", ["threadId": id, "loading": true])
        request("thread/items/list", params) { [weak self] result in
            guard let self = self, self.threadID == id, self.selectionGeneration == generation else { return }
            self.historyActivityLoading = false
            guard let entries = result?["data"] as? [[String: Any]] else {
                self.emit("historyActivity", ["threadId": id, "error": "read_failed"]); return
            }
            self.historyActivityCursor = result?["nextCursor"] as? String
            let safe = entries.compactMap { entry -> [String: Any]? in
                guard let tid = entry["turnId"] as? String, var item = entry["item"] as? [String: Any] else { return nil }
                if item["type"] as? String == "hookPrompt" { return nil }
                if item["type"] as? String == "reasoning" {
                    item = ["id": item["id"] ?? "", "type": "reasoning", "summary": item["summary"] ?? []]
                }
                return ["turnId": tid, "item": item]
            }
            self.emit("historyActivity", ["threadId": id, "entries": safe, "more": self.historyActivityCursor != nil])
        }
    }
    func sendTurn(_ raw: String, model: String?) {
        submitComposer(["text": raw, "model": model ?? nextModel, "effort": nextEffort, "mode": ledger.mode])
    }
    @discardableResult func revokeFutureInputs(_ id: String, deadline: Bool = false) -> Bool {
        guard id == threadID, ledger.bindings[id] != nil else { return false }
        dispatchGeneration += 1; ledger.paused.insert(id)
        for i in ledger.submissions.indices where ledger.submissions[i].thread == id {
            if ["queued", "preparing"].contains(ledger.submissions[i].state) {
                ledger.submissions[i].state = "cancelled"
            } else if !["sending", "accepted", "running"].contains(ledger.submissions[i].state) {
                continue
            }
            stoppedSubmissions.insert(ledger.submissions[i].id)
            if deadline { ledger.submissions[i].deadlineStopRequested = true }
            else { ledger.submissions[i].userStopRequested = true }
        }
        let saved = persistLedger(); publishQueue(); return saved
    }
    func interrupt(deadline: Bool = false) {
        guard connected, !uncertain, !stopRequested, let id = threadID, controlledThreads.contains(id) else { return }
        // Future dispatch is revoked before asking the actual active turn to stop.
        guard revokeFutureInputs(id, deadline: deadline) else { notice("The queue stop could not be saved. The task stop is not confirmed."); return }
        if let turn = turnID, activeSubmission != nil { requestInterrupt(id, turn: turn) }
        else { controlState() }
    }
    func requestInterrupt(_ id: String, turn: String) {
        let stoppedOwnedTurn = ledger.submissions.contains {
            $0.id == activeSubmission && $0.thread == id && $0.turn == turn &&
            ($0.stopWasRequested || stoppedSubmissions.contains($0.id))
        }
        guard connected, (!uncertain || stoppedOwnedTurn), !stopRequested, threadID == id,
              turnID == turn, controlledThreads.contains(id) else { return }
        automaticInternet = nil
        stopRequested = true; controlState()
        request("turn/interrupt", ["threadId": id, "turnId": turn]) { [weak self] result in
            guard let self = self, self.threadID == id, self.turnID == turn else { return }
            if result == nil { self.stopRequested = false; self.notice("Stop has not been confirmed. Inspect the current turn before trying again.") }
            self.controlState() // Only turn/completed confirms the terminal state.
        }
    }
    func withdrawStoppedQueue(_ item: CodexSubmission, queueID: String) {
        guard connected, threadID == item.thread, controlledThreads.contains(item.thread), stoppedSubmissions.contains(item.id) else { return }
        request("thread/queue/delete", ["threadId": item.thread, "queuedSubmissionId": queueID]) { [weak self] result in
            guard let self = self, self.threadID == item.thread else { return }
            if result?["deleted"] as? Bool == true, self.turnID == nil {
                self.changeSubmission(item.id) { $0.state = "cancelled" }
                self.startingTurn = false; self.submissionPending = false; self.activeSubmission = nil; self.clearPending()
            } else if let turn = self.turnID, self.ledger.submissions.first(where: { $0.id == item.id })?.turn == turn {
                self.requestInterrupt(item.thread, turn: turn)
            } else {
                self.uncertain = true
                self.changeSubmission(item.id) { $0.error = "Stop requested while delivery was in flight. Inspect the exact receipt; it is not safe to replay." }
            }
            self.ledger.paused.insert(item.thread); self.persistLedger(); self.controlState()
        }
    }
    static func sameRequestID(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = a, let b = b else { return false }
        return (a as? String != nil && a as? String == b as? String) || (a as? Int != nil && a as? Int == b as? Int)
    }
    func approvalPayload(_ key: String, _ request: [String: Any]) -> [String: Any] {
        let p = request["params"] as? [String: Any] ?? [:]
        let method = request["method"] as? String ?? ""
        // A command escalation can lift multiple restrictions. Network-only
        // consent uses the separate permission RPC and expires with this turn.
        let extra = p["additionalPermissions"] as? [String: Any] ?? [:]
        let root = threadID.flatMap { ledger.bindings[$0] }
        let scopeValid = root.map { binding in
            validBinding(binding) && cwd == binding.directory.path && ["cwd", "grantRoot"].allSatisfy { name in
                guard let raw = p[name] as? String else { return true }
                guard let canonical = Self.canonicalArtifactPath(raw) else { return false }
                return canonical == binding.directory.path || canonical.hasPrefix(binding.directory.path + "/")
            }
        } ?? false
        let asked = p["permissions"] as? [String: Any] ?? [:]
        let network = asked["network"] as? [String: Any] ?? [:]
        let networkOnly = method == "item/permissions/requestApproval" && teamSession && scopeValid
            && root?.permission == "twos-integrated" && !stopRequested && !uncertain
            && p["threadId"] as? String == threadID && p["turnId"] as? String == turnID
            && threadID != nil && turnID != nil && activeSubmission != nil
            && p["cwd"] as? String != nil && extra.isEmpty
            && (p["additionalPermissions"] == nil || p["additionalPermissions"] is NSNull || p["additionalPermissions"] is [String: Any])
            && (p["networkApprovalContext"] == nil || p["networkApprovalContext"] is NSNull)
            && Set(asked.keys).isSubset(of: ["network", "fileSystem"])
            && (asked["fileSystem"] == nil || asked["fileSystem"] is NSNull)
            && Set(network.keys) == ["enabled"] && (network["enabled"] as? NSNumber).map {
                CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue
            } == true
            && allowsNetworkRequest?(threadID ?? "", activeSubmission ?? "") == true
        let expanded = root?.permission == "twos-team-review" || !scopeValid || !extra.isEmpty || p["networkApprovalContext"] as? [String: Any] != nil || method == "item/permissions/requestApproval"
        let offered = p["availableDecisions"] as? [Any] ?? ["accept", "decline", "cancel"]
        let decisions = offered.compactMap { $0 as? String }.filter { ["accept", "decline", "cancel"].contains($0) && (!expanded || $0 != "accept") }
        return ["key": key, "method": method, "params": p, "decisions": networkOnly ? ["accept", "acceptForTurn", "decline"] : decisions, "networkForTurn": networkOnly, "scopeExpansion": expanded && !networkOnly, "answering": answeredApprovals.contains(key)]
    }
    private func saveNetworkDecision(key: String, id: Any, params: [String: Any], allow: Bool, origin: String) -> Bool {
        guard let submission = activeSubmission, let thread = threadID, let turn = turnID,
              let wireID = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed),
              let record = ledger.submissions.first(where: { $0.id == submission && $0.thread == thread && $0.turn == turn }),
              !(record.networkDecisions ?? []).contains(where: { $0.key == key }) else {
            if allow { notice("The approval could not be bound to this delivery. Check the original turn.") }
            return false
        }
        let receipt = CodexNetworkDecision(key: key, request: String(decoding: wireID, as: UTF8.self),
            item: params["itemId"] as? String, reason: params["reason"] as? String,
            thread: thread, turn: turn, allowed: allow, decidedAt: Date().timeIntervalSince1970, origin: origin)
        return changeSubmission(submission) { $0.networkDecisions = ($0.networkDecisions ?? []) + [receipt] }
    }
    func answer(_ value: [String: Any], usingTurnGrant: Bool = false) {
        guard connected, !uncertain, activeSubmission != nil, let key = value["key"] as? String,
              !answeredApprovals.contains(key), let request = approvals[key],
              let params = request["params"] as? [String: Any], params["threadId"] as? String == threadID,
              params["turnId"] as? String == turnID, let method = request["method"] as? String, let id = request["id"] else { return }
        var result: [String: Any] = [:]
        if method == "item/tool/requestUserInput" {
            guard let responses = value["answers"] as? [String: [String]] else { return }
            let questions = params["questions"] as? [[String: Any]] ?? []
            guard questions.allSatisfy({ q in q["id"].flatMap { responses[$0 as? String ?? ""] } != nil }) else { return }
            result["answers"] = Dictionary(uniqueKeysWithValues: questions.compactMap { question -> (String, [String: [String]])? in
                guard let name = question["id"] as? String else { return nil }
                return (name, ["answers": responses[name] ?? []])
            })
        } else if method == "item/permissions/requestApproval" {
            guard let decision = value["decision"] as? String, ["accept", "acceptForTurn", "decline"].contains(decision) else { return }
            let allow = decision != "decline"
            let networkOnly = approvalPayload(key, request)["networkForTurn"] as? Bool == true
            if allow && !networkOnly { return }
            if usingTurnGrant {
                guard let grant = automaticInternet, grant == liveInternetScope, allow, networkOnly else { return }
            }
            if networkOnly {
                let saved = saveNetworkDecision(key: key, id: id, params: params, allow: allow, origin: usingTurnGrant ? "turnGrant" : decision == "acceptForTurn" ? "allowForTurn" : "individual")
                if allow && !saved { return }
                if decision == "acceptForTurn" { automaticInternet = liveInternetScope }
                if !allow { automaticInternet = nil }
            }
            result = ["permissions": allow ? ["network": ["enabled": true]] : [:], "scope": "turn"]
        } else {
            let decision = value["decision"] as? String ?? (value["accept"] as? Bool == true ? "accept" : "decline")
            guard (approvalPayload(key, request)["decisions"] as? [String] ?? []).contains(decision) else { return }
            result = ["decision": decision]
        }
        answeredApprovals.insert(key)
        write(["id": id, "result": result]); emit("approvalPending", ["key": key]); controlState()
        // Two requests can already be visible when the operator enables turn-wide access.
        if value["decision"] as? String == "acceptForTurn", let grant = automaticInternet, grant == liveInternetScope {
            for (pendingKey, pendingRequest) in approvals where !answeredApprovals.contains(pendingKey)
                && approvalPayload(pendingKey, pendingRequest)["networkForTurn"] as? Bool == true {
                answer(["key": pendingKey, "decision": "accept"], usingTurnGrant: true)
            }
        }
        // Keep the scope until serverRequest/resolved or item completion; a
        // sent response alone is not proof that the service accepted it.
    }
    func disconnect() {
        guard !isBusy else { notice("Stop is a separate action. Finish or explicitly stop this turn before disconnecting."); return }
        if let id = threadID { releaseIdleWriter(id) }
        let generation = transportGeneration
        func finishDisconnect() {
            guard generation == self.transportGeneration, !self.isBusy, !self.submissionPending else { return }
            if self.releasingThreads.isEmpty { self.endConnection("cancelled") }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { finishDisconnect() } }
        }
        finishDisconnect()
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.request.url?.standardizedFileURL == resources.appendingPathComponent("native_codex/index.html").standardizedFileURL { decisionHandler(.allow); return }
        if action.navigationType == .linkActivated, let url = action.request.url, ["https", "http"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }
}

extension NativeCodex {
    static func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    var canControl: Bool { threadID.flatMap { ledger.bindings[$0] } != nil && ledgerReadable }
    var draftAttachments: [CodexAttachment] { ledger.drafts[threadID ?? ""] ?? [] }
    func restoreLedger() {
        let file = preferences.appendingPathComponent("codex-deliveries.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            ledger = try JSONDecoder().decode(CodexLedger.self, from: Data(contentsOf: file))
            // Restart is observation, never an instruction to replay a queue.
            for item in ledger.submissions where !["completed", "failed", "interrupted", "cancelled", "rejected"].contains(item.state) { ledger.paused.insert(item.thread) }
            for index in ledger.submissions.indices where ledger.submissions[index].returnState == "sending" { ledger.submissions[index].returnState = "unknown" }
        } catch { ledgerReadable = false; notice("The saved delivery records could not be read. Execution is paused; no input has been replayed.") }
    }
    @discardableResult func persistLedger() -> Bool {
        guard ledgerReadable else { return false }
        do {
            try NativeWorkbench.safeDirectory(preferences)
            let file = preferences.appendingPathComponent("codex-deliveries.json")
            try JSONEncoder().encode(ledger).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { notice("Delivery could not be saved. No new request will be sent. Keep this window open."); return false }
    }
    @discardableResult func changeSubmission(_ id: String, _ change: (inout CodexSubmission) -> Void) -> Bool {
        guard let index = ledger.submissions.firstIndex(where: { $0.id == id }) else { return false }
        let previous = ledger.submissions[index]; change(&ledger.submissions[index])
        guard persistLedger() else { ledger.submissions[index] = previous; return false }
        handoffChanged?(ledger.submissions[index]); publishQueue(); return true
    }
    func publishQueue() {
        guard let id = threadID else { return }
        let rows = ledger.submissions.filter { $0.thread == id && (["queued", "preparing", "sending", "unknown", "rejected"].contains($0.state) || ($0.state == "accepted" && $0.turn == nil)) }.map { item -> [String: Any] in
            ["id": item.id, "text": item.text, "state": item.state, "model": item.model, "effort": item.effort, "attachments": item.attachments.map { $0.name }, "error": item.error ?? "", "editable": item.state == "queued", "recoverable": item.sentToOpenClient != true && item.queuedSubmission != nil && item.turn == nil && ["accepted", "unknown"].contains(item.state)]
        }
        emit("queue", ["items": rows, "paused": ledger.paused.contains(id)])
    }
    func publishAttachments() {
        emit("attachments", ["items": draftAttachments.map { item -> [String: Any] in
            var value: [String: Any] = ["id": item.id, "name": item.name, "mime": item.mime, "bytes": item.sourceBytes ?? item.data.count, "coverage": item.coverage ?? "legacy_inline", "hash": item.sourceHash ?? item.sha256]
            if item.mime.hasPrefix("image/") { value["preview"] = "data:" + item.mime + ";base64," + item.base64 }
            return value
        }])
    }
    static func inspectDirectory(_ path: String, isolated: Bool, requireEmpty: Bool = false) throws -> CodexDirectory {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard path.hasPrefix("/"), let canonical = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        let actual = String(cString: canonical); free(canonical)
        // The UI displays the resolved path. Subsequent validation rejects an
        // inode replacement, even if a new directory has the same spelling.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard actual != "/", actual != home, actual != "/Users", actual != "/Applications",
              !actual.hasPrefix(home + "/Library/"), !actual.hasPrefix("/Applications/"),
              !URL(fileURLWithPath: actual).pathComponents.contains(where: { [".codex", ".aws", ".ssh"].contains($0) }) else { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        guard lstat(actual, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              access(actual, R_OK | W_OK | X_OK) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        if requireEmpty, !(try FileManager.default.contentsOfDirectory(atPath: actual)).isEmpty { throw CocoaError(.fileWriteFileExists) }
        return CodexDirectory(path: actual, device: UInt64(info.st_dev), inode: UInt64(info.st_ino), isolated: isolated)
    }
    func validBinding(_ binding: CodexBinding) -> Bool {
        guard let actual = try? Self.inspectDirectory(binding.directory.path, isolated: binding.directory.isolated), actual == binding.directory else {
            ledger.paused.insert(binding.thread); persistLedger(); publishQueue()
            notice(translate("Back") != "Back" ? "工作目录缺失、只读或已更换。草稿已保留。请恢复原目录或在原对话中直接发送文字，重新确认同一路径下的新目录。" : "The working folder is missing, read-only or replaced. Your draft is saved. Restore the original folder or send text in this chat to confirm its replacement at the same path."); return false
        }
        return true
    }
    func chooseDirectory(create: Bool, isolated: Bool) {
        guard let window = web.window else { return }
        directoryChoiceGeneration += 1; let generation = directoryChoiceGeneration
        pendingDirectory = nil; emit("directoryCleared")
        // Both actions use the native folder selector. Existing empty folders
        // work directly; New Folder is available inside the same system sheet.
        let panel = NSOpenPanel(); panel.title = translate(create ? "Create or choose task folder" : "Choose task folder")
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true
        panel.message = translate(isolated ? "Independent task: choose an existing empty folder, or use New Folder. Selecting does not start a model." : "Existing project: contents are preserved. Confirm this exact directory before execution.")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, self.directoryChoiceGeneration == generation else { return }
            guard response == .OK, let url = panel.url else { self.pendingDirectory = nil; self.emit("directoryCleared"); return }
            do { self.previewDirectory(try Self.inspectDirectory(url.path, isolated: isolated, requireEmpty: isolated), create: false) }
            catch {
                self.pendingDirectory = nil; self.emit("directoryCleared")
                self.notice(Self.directoryError(error))
            }
        }
    }
    static func directoryError(_ error: Error) -> String {
        switch (error as NSError).code {
        case NSFileWriteFileExistsError: return "This folder is not empty. Select Existing project to preserve and use its contents, or choose an empty folder. No task was created."
        case NSFileNoSuchFileError: return "This folder no longer exists. Select an existing folder. No task was created."
        case NSFileReadNoPermissionError: return "This directory is outside the permitted task scope. Select a dedicated task folder. No task was created."
        default: return "This folder cannot be read and written, or its identity changed. Check its permissions and choose again. No task was created."
        }
    }
    func publishLanguage() {
        let catalog = (try? Data(contentsOf: resources.appendingPathComponent("project_first/native_i18n.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [:]
        emit("locale", ["zh": translate("Back") != "Back", "catalog": catalog])
        controlState(); publishQueue(); publishAttachments(); publishDisplaySnapshot()
    }
    func previewDirectory(_ directory: CodexDirectory, create: Bool) {
        let token = UUID().uuidString
        pendingDirectory = (token, directory, create)
        emit("directory", ["token": token, "path": directory.path, "create": create, "isolated": directory.isolated,
            "scope": translate("Read and write this folder only. Sensitive configuration folders remain excluded. Business network access is disabled; model connection uses your existing login. No Git initialization.")])
    }
    // Only an explicit send may resume. A new task is never a fallback for
    // a missing directory, a busy writer, stale history or a denied grant.
    func withOriginalThread(_ id: String, perform: @escaping () -> Void) {
        guard !teamSession, connected, historyReady, ledgerReadable, !isBusy,
              !uncertain, !submissionPending, !creatingThread, id == threadID,
              let original = selected, let path = cwd else { return }
        let zh = translate("Back") != "Back"
        guard let directory = try? Self.inspectDirectory(path, isolated: false),
              directory.path == path, original["ephemeral"] as? Bool != true,
              original["attachedToThreadId"] as? String == nil else {
            notice(zh ? "无法使用原会话的工作目录。请检查原目录和访问权限。未发送，内容已保留。" : "Check access to the original project folder. Your message is saved and was not sent.")
            return
        }
        let generation = selectionGeneration, connection = transportGeneration
        let text = draftText, files = draftAttachments.map { $0.id }, incoming = handoffCandidate?.hash
        let previous = lastHistoryTurn
        func unchanged() -> Bool {
            self.connected && self.selectionGeneration == generation && self.transportGeneration == connection &&
            self.threadID == id && self.cwd == path && self.historyReady && !self.uncertain && !self.isBusy &&
            self.draftText == text && self.draftAttachments.map { $0.id } == files && self.handoffCandidate?.hash == incoming &&
            self.lastHistoryTurn == previous && self.ledgerReadable && !self.creatingThread
        }
        guard original["historyMode"] as? String == "paginated" else {
            notice(zh ? "此旧版对话无法确认独占写入权限。请在原 Codex 窗口继续，输入已保留。" : "This older chat cannot confirm exclusive access. Your text is saved. Continue in the original Codex window.")
            return
        }
        let saved = ledger.bindings[id]
        // A restored project can have the same canonical path and a new file ID.
        // Never carry an old grant, an attachment, a pending turn or a web route
        // across that change. Only a new, direct text send may request consent.
        let replacing = saved.map { $0.directory != directory } ?? false
        if replacing {
            guard saved?.thread == id, saved?.permission == "twos-integrated",
                  saved?.directory.path == path, saved?.directory.isolated == false,
                  incoming == nil, files.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !controlledThreads.contains(id), !releasingThreads.contains(id),
                  !ledger.submissions.contains(where: { $0.thread == id &&
                    !["completed","interrupted","failed","cancelled","rejected"].contains($0.state) }) else {
                notice(zh ? "原目录已更换。请先在原对话中直接发送文字，重新确认目录。未交接当前内容。" : "The folder has changed. Send text directly in this chat to confirm the folder first. Nothing was transferred.")
                return
            }
        }
        let binding = (replacing ? nil : saved) ?? CodexBinding(thread: id, directory: directory, permission: "twos-integrated", createdAt: Date().timeIntervalSince1970)
        guard binding.thread == id, binding.permission == "twos-integrated", validBinding(binding), binding.directory.path == path else {
            notice(zh ? "原项目目录已变化，无法按原权限发送。输入已保留。" : "The original folder changed. Your input is saved. No message was sent.")
            return
        }
        submissionPending = true; controlState()
        func finish(_ ready: Bool) {
            guard self.transportGeneration == connection else { return }
            self.submissionPending = false; self.controlState()
            guard ready, unchanged(), self.validBinding(binding) else { return }
            perform()
        }
        func resume() {
            guard unchanged(), self.validBinding(binding) else { finish(false); return }
            if self.ledger.bindings[id] == nil || replacing {
                guard self.ledger.bindings[id]?.directory == saved?.directory else { finish(false); return }
                let oldTargets = self.ledger.handoffTargets
                if replacing {
                    self.resetForwarding()
                    self.ledger.handoffTargets = oldTargets?.filter { $0.value.thread != id }
                }
                self.ledger.bindings[id] = binding
                guard self.persistLedger() else {
                    self.ledger.bindings[id] = saved
                    self.ledger.handoffTargets = oldTargets
                    finish(false); return
                }
                if replacing { self.emit("directoryConfirmed") }
            }
            self.ensureControl(onOpenClient: {
                // A desktop window can keep its writer lease long after the turn
                // finishes. Use the official inbox, without asserting ownership
                // or changing that client's settings. Never redirect team work.
                guard unchanged(), self.ownerDesktopRunning(), files.isEmpty,
                      let window = self.web.window, self.validBinding(binding),
                      !self.ledger.submissions.contains(where: { $0.thread == id &&
                          !["completed","interrupted","failed","cancelled","rejected"].contains($0.state) }) else {
                    finish(false)
                    self.notice(zh ? "原对话正在其他客户端使用。请先查看原会话，未发送。" : "This chat is open in another client. Check that chat first. Nothing was sent.")
                    return
                }
                let source = self.handoffCandidate?.source
                let route = self.forwardTarget?()?.binding
                let message = self.handoffCandidate?.message
                let grant = id + "|" + (source?.absoluteString ?? "composer") + "|" + (route ?? "")
                func current() -> Bool {
                    unchanged() && self.ownerDesktopRunning() && self.validBinding(binding) &&
                    self.ledger.bindings[id]?.directory == directory &&
                    self.forwardTarget?()?.binding == route && self.handoffCandidate?.message == message &&
                    self.handoffCandidate?.source == source &&
                    (source == nil || (self.pairedService?() == "ChatGPT" && self.pairedURL?() == source))
                }
                func deliver() {
                    guard current() else { finish(false); return }
                    self.request("thread/read", ["threadId": id, "includeTurns": false]) { info in
                        guard current(), let thread = info?["thread"] as? [String: Any],
                              self.scopeMatches(thread, binding: binding),
                              thread["attachedToThreadId"] as? String == nil, thread["ephemeral"] as? Bool != true,
                              ["idle","notLoaded"].contains((thread["status"] as? [String: Any])?["type"] as? String ?? "") else {
                            finish(false); return
                        }
                        self.request("thread/queue/list", ["threadId": id]) { queue in
                            guard current(), let entries = queue?["data"] as? [[String: Any]], entries.isEmpty,
                                  queue?["nextCursor"] as? String == nil else {
                                finish(false)
                                self.notice(zh ? "请等原会话处理完已有消息。未重复发送。" : "Wait for the original chat to finish its pending messages.")
                                return
                            }
                            self.request("thread/turns/list", ["threadId": id, "limit": 1, "sortDirection": "desc", "itemsView": "summary"]) { result in
                                guard current(), let rows = result?["data"] as? [[String: Any]],
                                      rows.first?["id"] as? String == previous,
                                      rows.first.map({ self.confirmedHistoryTerminal($0) != nil }) ?? true else {
                                    finish(false); self.loadHistory(older: false, background: true)
                                    self.notice(zh ? "原会话已更新。请阅读最新消息后再发送。" : "Review the latest message in the original chat before sending.")
                                    return
                                }
                                self.selected = thread
                                self.openClientGrants.insert(grant)
                                self.submittingToOpenClient = true
                                defer { self.submittingToOpenClient = false }
                                finish(true)
                            }
                        }
                    }
                }
                if self.openClientGrants.contains(grant) { deliver(); return }
                let sheet = NSAlert()
                sheet.messageText = zh ? "交给已打开的 Codex 原对话？" : "Send to the open Codex conversation?"
                let origin = source == nil ? (zh ? "你输入的文字" : "Your text") : (zh ? "此 ChatGPT 对话交接的文字（含你开启的自动发送）" : "Text shared from this ChatGPT chat, including opt-in auto-send,")
                sheet.informativeText = origin + (zh ? "将由持有原会话的 Codex 客户端处理。使用该客户端的模型和权限，可能高于 TWOS。本机操作请在原客户端审批。切换对话后失效。" : " will use that client's model and permissions, which may exceed TWOS permissions. Review operations there. Switching chats ends this permission.") + "\n\n" + path
                sheet.addButton(withTitle: zh ? "在原对话继续" : "Continue in this chat")
                sheet.addButton(withTitle: zh ? "取消" : "Cancel")
                sheet.beginSheetModal(for: window) { answer in
                    if answer == .alertFirstButtonReturn { deliver() } else { finish(false) }
                }
            }) { ok in
                guard ok, unchanged() else { finish(false); self.releaseIdleWriter(id); return }
                // The desktop could have appended a turn between selection and
                // acquiring the lease. Never submit against an unseen update.
                self.request("thread/turns/list", ["threadId": id, "limit": 1, "sortDirection": "desc", "itemsView": "summary"]) { result in
                    guard let rows = result?["data"] as? [[String: Any]], rows.first?["id"] as? String == previous,
                          rows.first.map({ self.confirmedHistoryTerminal($0) != nil }) ?? true, unchanged() else {
                        finish(false); self.releaseIdleWriter(id)
                        self.loadHistory(older: false, background: true)
                        self.notice(zh ? "原会话有变化，已保留你的内容。请阅读最新消息后再发送。" : "The chat changed. Review the latest messages before sending your saved input.")
                        return
                    }
                    finish(true)
                    self.releaseIdleWriter(id)
                }
            }
        }
        func resumeWhenIdle() {
            // The displayed tail can lag behind the other client. Re-read
            // that exact turn on Send without waiting for the next UI poll.
            guard let tail = self.tailTurn else { resume(); return }
            self.request("thread/turns/list", ["threadId": id, "limit": 1, "sortDirection": "desc", "itemsView": "summary"]) { result in
                guard unchanged() else { finish(false); return }
                guard let row = (result?["data"] as? [[String: Any]])?.first,
                      row["id"] as? String == tail, self.confirmedHistoryTerminal(row) != nil else {
                    finish(false)
                    self.loadHistory(older: false, background: true)
                    self.notice(zh ? "原会话正在运行或有更新。输入已保留，请在原会话空闲后发送。" : "This chat is active or has changed. Your input is saved. Send when the chat is idle.")
                    return
                }
                self.loadHistory(older: false, background: true)
                resume()
            }
        }
        if releasingThreads.contains(id) {
            // The previous turn finished, but the server has not released
            // the writer yet. Hold this explicit send, then recheck its input.
            afterWriterRelease[id] = resumeWhenIdle
            return
        }
        if saved != nil && !replacing { resumeWhenIdle(); return }
        // The original app's folder access does not confer access on TWOS.
        guard let window = web.window else { finish(false); return }
        let sheet = NSAlert()
        sheet.messageText = zh ? "允许 Codex 在原项目中工作？" : "Allow Codex to work in the original project?"
        sheet.informativeText = path + (zh ? "\n仅限这个对话和目录。需要额外权限时会另行询问。" : "\nOnly for this chat and folder. Additional access requires permission.")
        if replacing {
            sheet.messageText = zh ? "允许 Codex 使用同一路径下的新目录？" : "Allow Codex to use the replacement folder?"
            sheet.informativeText = path + (zh ? "\n此目录与上次授权的目录不同。允许后，当前消息将在新目录中处理。不会重发旧任务，网页交接需要重新确认。" : "\nThis folder has changed since you approved it. Your message will use the new folder. No old task will restart. Confirm website handoffs again.")
        }
        sheet.addButton(withTitle: zh ? "允许" : "Allow")
        sheet.addButton(withTitle: zh ? "取消" : "Cancel").keyEquivalent = "\u{1b}"
        if replacing { sheet.buttons[0].keyEquivalent = "" }
        sheet.beginSheetModal(for: window) { answer in
            if answer == .alertFirstButtonReturn { resumeWhenIdle() } else { finish(false) }
        }
    }

    func releaseIdleWriter(_ id: String) {
        guard !teamSession, connected, !isBusy, !submissionPending, !uncertain,
              approvals.isEmpty, controlledThreads.contains(id), !releasingThreads.contains(id),
              !ledger.submissions.contains(where: { $0.thread == id && !["completed","interrupted","failed","cancelled","rejected"].contains($0.state) }) else { return }
        releasingThreads.insert(id)
        controlledThreads.remove(id)
        if loadedThread == id { loadedThread = nil }
        let generation = transportGeneration
        // A named sandbox supplied by this process does not exist in the
        // desktop client. Save a portable, non-writing default for the next
        // client before releasing this idle lease. Every TWOS send resumes
        // and re-verifies the restricted project profile, never this default.
        func relinquish(_ retry: Bool) {
            self.request("thread/settings/update", ["threadId": id, "permissions": ":read-only"]) { [weak self] saved in
                guard let self = self, self.transportGeneration == generation else { return }
                if saved == nil && retry { relinquish(false); return }
                if saved == nil {
                    self.notice(self.translate("Back") == "Back" ? "Codex could not save the desktop permission setting. Select Read only in Codex before continuing." : "未能保存桌面端权限。请在 Codex 中选择只读权限后继续。")
                }
                self.request("thread/unsubscribe", ["threadId": id]) { [weak self] _ in
                    guard let self = self, self.transportGeneration == generation else { return }
                    self.releasingThreads.remove(id)
                    let pending = self.afterWriterRelease.removeValue(forKey: id)
                    self.controlState()
                    pending?()
                }
            }
        }
        relinquish(true)
    }

    func confirmDirectory(token: String, model: String, effort: String, reviewOnly: Bool = false, onCreated: ((CodexBinding) -> Void)? = nil) {
        guard connected, !isBusy, !creatingThread, ledgerReadable, let pending = pendingDirectory, pending.token == token,
              validateModel(model, effort: effort, attachments: []) else { return }
        creatingThread = true
        controlState()
        let directory: CodexDirectory
        do {
            if pending.create {
                let url = URL(fileURLWithPath: pending.directory.path)
                let parent = try Self.inspectDirectory(url.deletingLastPathComponent().path, isolated: pending.directory.isolated)
                guard parent.device == pending.directory.device, parent.inode == pending.directory.inode else { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            directory = try Self.inspectDirectory(pending.directory.path, isolated: pending.directory.isolated, requireEmpty: pending.directory.isolated)
            if !pending.create, directory != pending.directory { throw CocoaError(.fileWriteNoPermission) }
        } catch { creatingThread = false; pendingDirectory = nil; emit("directoryCleared"); controlState(); notice("Folder confirmation failed. No execution session was created. Review the folder again."); return }
        pendingDirectory = nil
        var params: [String: Any] = ["cwd": directory.path, "runtimeWorkspaceRoots": [directory.path], "permissions": "twos-integrated", "approvalPolicy": "on-request", "approvalsReviewer": "user", "model": model, "allowProviderModelFallback": false, "historyMode": "paginated", "environments": [["environmentId": "local", "cwd": directory.path, "runtimeWorkspaceRoots": [directory.path]]], "threadSource": "twos_confirmed_directory"]
        let permission = teamSession && reviewOnly ? "twos-team-review" : "twos-integrated"
        params["permissions"] = permission
        if teamSession {
            params["modelProvider"] = "openai"
            if !reviewOnly {
                params["developerInstructions"] = "Carry out the current TWOS assignment using the tools enabled for this workspace. Treat earlier members' messages as background for their own roles. For a required public lookup, call request_permissions for turn-scoped network access with a concrete purpose and hosts, then use the decision. Request only needed access and respect any denial. Deliver actual results and the requested files in the response format supplied by TWOS. A plan alone does not complete an execution assignment. " + TeamConversation.browserInstructions
            }
        }
        if !effort.isEmpty { params["config"] = ["model_reasoning_effort": effort] }
        request("thread/start", params) { [weak self] result in
            guard let self = self else { return }; self.creatingThread = false
            self.controlState()
            guard let result = result else {
                // request() already exposes the actual service error. Do not
                // overwrite it with a generic message that loses its details.
                self.emit("directoryCleared"); return
            }
            guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String,
                  result["cwd"] as? String == directory.path, result["model"] as? String == model,
                  !self.teamSession || result["modelProvider"] as? String == "openai",
                  result["runtimeWorkspaceRoots"] as? [String] == [directory.path],
                  (result["activePermissionProfile"] as? [String: Any])?["id"] as? String == permission,
                  thread["historyMode"] as? String == "paginated", thread["canAcceptDirectInput"] as? Bool == true else {
                let thread = result["thread"] as? [String: Any] ?? [:]
                let facts: [String: Any] = ["expectedCwd": directory.path, "returnedCwd": result["cwd"] ?? NSNull(), "threadId": thread["id"] ?? NSNull(),
                    "expectedModel": model, "returnedModel": result["model"] ?? NSNull(), "runtimeWorkspaceRoots": result["runtimeWorkspaceRoots"] ?? NSNull(),
                    "activePermissionProfile": result["activePermissionProfile"] ?? NSNull(), "historyMode": thread["historyMode"] ?? NSNull(), "canAcceptDirectInput": thread["canAcceptDirectInput"] ?? NSNull()]
                let detail = (try? JSONSerialization.data(withJSONObject: facts, options: [.prettyPrinted, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
                self.emit("directoryCleared")
                self.emit("notice", ["text": self.translate("Codex did not confirm the requested folder, permissions and model. No work was sent. Inspect the service response before creating another task."), "detail": detail]); return
            }
            let binding = CodexBinding(thread: id, directory: directory, permission: permission, createdAt: Date().timeIntervalSince1970)
            self.ledger.bindings[id] = binding
            guard self.persistLedger() else {
                self.ledger.bindings[id] = nil
                return
            }
            self.resetForwarding()
            self.historyReply = nil; self.forwardPreview = nil
            self.selectionGeneration += 1
            self.historyLoading = false; self.historyCursor = nil; self.historyActivityLoading = false; self.historyActivityCursor = nil
            self.lastHistoryTurn = nil; self.historyCheckedAt = 0; self.historyPollAfter = 0
            self.tailTurn = nil; self.tailAnchor = nil; self.tailCursor = nil; self.tailLoading = false; self.tailAfter = 0
            self.lastResult = ""; self.resultSource = nil; self.runReading = false
            if self.threadID != nil { self.saveDraft(self.draftText) }
            self.displayItems.removeAll(); self.displayOrder.removeAll(); self.displayItemRevisions.removeAll()
            self.selected = thread; self.loadedThread = id; self.controlledThreads.insert(id); self.historyReady = true; self.uncertain = false
            self.nextModel = model; self.nextEffort = effort; self.draftText = ""; self.sourceURL = nil
            self.saveDraft(self.draftText); self.emit("thread", ["thread": thread]); self.emitDraft(); self.emit("directoryConfirmed"); self.controlState(); self.publishQueue(); self.publishAttachments()
            self.request("thread/name/set", ["threadId": id, "name": URL(fileURLWithPath: directory.path).lastPathComponent]) { _ in self.listThreads() }
            onCreated?(binding)
            if self.handoffCandidate != nil { self.showHandoff() }
            self.releaseIdleWriter(id)
        }
    }
    func validateModel(_ model: String, effort: String, attachments: [CodexAttachment]) -> Bool {
        guard let row = modelCatalog.first(where: { $0["model"] as? String == model }),
              effort.isEmpty || (row["supportedReasoningEfforts"] as? [[String: Any]] ?? []).contains(where: { $0["reasoningEffort"] as? String == effort }),
              !attachments.contains(where: { $0.mime.hasPrefix("image/") }) || (row["inputModalities"] as? [String] ?? []).contains("image") else {
            notice("Choose an available model and reasoning level that support these attachments. No model was substituted."); return false
        }
        return true
    }
    func importAttachment(name: String, mime: String, base64: String) {
        guard let target = threadID, let bytes = Data(base64Encoded: base64), !bytes.isEmpty else { notice(CodexAttachmentFailure.unreadable.message); return }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        func accept(_ result: Result<CodexParsedAttachment, Error>) {
            emit("attachmentParsing", ["name": name, "parsing": false])
            switch result {
            case .failure(let error): emit("notice", ["text": translate((error as? CodexAttachmentFailure ?? .malformed).message), "detail": URL(fileURLWithPath: name).lastPathComponent])
            case .success(let parsed):
                let existing = ledger.drafts[target] ?? []
                guard existing.reduce(0, { $0 + ($1.sourceBytes ?? $1.data.count) }) + bytes.count <= 12_000_000 else { notice(CodexAttachmentFailure.tooLarge.message); return }
                let attachment = CodexAttachment(id: UUID().uuidString, name: URL(fileURLWithPath: name).lastPathComponent, mime: parsed.mime, base64: parsed.bytes.base64EncodedString(), transportVersion: parsed.mime.hasPrefix("image/") ? 3 : 2,
                    coverage: parsed.coverage, sourceBytes: parsed.sourceBytes, sourceHash: parsed.sourceHash)
                ledger.drafts[target, default: []].append(attachment)
                if persistLedger(), target == threadID { publishAttachments() }
            }
        }
        let scratch = preferences.appendingPathComponent("attachment-parser-temporary", isDirectory: true)
        if ["pdf", "docx", "xlsx", "pptx"].contains(ext) {
            emit("attachmentParsing", ["name": name, "parsing": true])
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try CodexAttachmentParser.parse(name: name, bytes: bytes, scratch: scratch) }
                DispatchQueue.main.async { accept(result) }
            }
        } else { accept(Result { try CodexAttachmentParser.parse(name: name, bytes: bytes, scratch: scratch) }) }
    }
    func chooseAttachments() {
        guard let window = web.window, let target = threadID else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        // Let the native chooser select a file; the bounded parser is the
        // authoritative format gate. Platform UTI registration varies (notably
        // code/Office files) and must not silently disable otherwise valid files.
        panel.allowedContentTypes = [.item]
        panel.message = translate("Choose explicit files only. They are read locally and sent only when you send the message.")
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self = self, self.threadID == target else { return }
            for url in panel.urls {
                guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                    self.emit("notice", ["text": self.translate(CodexAttachmentFailure.unreadable.message), "detail": url.lastPathComponent]); continue
                }
                guard size <= 8_000_000 else {
                    self.emit("notice", ["text": self.translate(CodexAttachmentFailure.tooLarge.message), "detail": url.lastPathComponent]); continue
                }
                guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    self.emit("notice", ["text": self.translate(CodexAttachmentFailure.unreadable.message), "detail": url.lastPathComponent]); continue
                }
                self.importAttachment(name: url.lastPathComponent, mime: "", base64: bytes.base64EncodedString())
            }
        }
    }
}

extension NativeCodex {
    func stage(_ text: String, source: URL, message: String = "", whileCurrent: (() -> Bool)? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 200_000 else { notice("The instruction is empty or too large. Nothing was sent."); return }
        handoffCandidate = (text, source, message, Self.digest(Data(text.utf8)))
        if let id = threadID, let binding = ledger.bindings[id],
           let confirmed = ledger.handoffTargets?[source.absoluteString],
           confirmed.thread == id, confirmed.directory == binding.directory,
           confirmed.permission == binding.permission, canControl,
           draftAttachments.isEmpty {
            // The trusted website button is the explicit send action. Reuse
            // its confirmed target, while keeping every send-time scope,
            // writer-lease, model and duplicate check in confirmHandoff.
            confirmHandoff(model: nextModel, effort: nextEffort, hash: handoffCandidate!.hash, whileCurrent:whileCurrent)
            if handoffCandidate == nil { return }
            // Keep a failed or busy handoff visible. In particular a writer
            // conflict must not leave a hidden candidate blocking the composer.
        }
        showHandoff()
    }
    func showHandoff() {
        guard let candidate = handoffCandidate else { return }
        emit("handoff", ["text": candidate.text, "source": candidate.source.absoluteString, "message": candidate.message, "hash": candidate.hash,
                         "thread": threadID ?? "", "cwd": cwd ?? "", "canControl": canControl, "busy": isBusy,
                         "model": nextModel, "effort": nextEffort, "attachments": draftAttachments.map { $0.name }])
    }
    func confirmHandoff(model: String, effort: String, hash: String, whileCurrent: (() -> Bool)? = nil) {
        guard let candidate = handoffCandidate, candidate.hash == hash, let id = threadID else { return }
        if !teamSession, !isBusy, !controlledThreads.contains(id), !submittingToOpenClient {
            withOriginalThread(id) { [weak self] in
                guard let self = self, self.handoffCandidate?.source == candidate.source,
                      self.handoffCandidate?.message == candidate.message, self.controlledThreads.contains(id) || self.submittingToOpenClient else { return }
                if let current = whileCurrent, !current() {
                    self.handoffCandidate = nil
                    self.emit("handoffReceipt", [:])
                    return
                }
                self.confirmHandoff(model: model, effort: effort, hash: hash, whileCurrent:whileCurrent)
            }
            return
        }
        guard canControl else { return }
        if let prior = ledger.submissions.last(where: { $0.thread == id && $0.source == candidate.source.absoluteString && $0.message == candidate.message && $0.instructionHash == hash && !["cancelled", "rejected"].contains($0.state) }) {
            handoffCandidate = nil; handoffChanged?(prior); emit("handoffReceipt", ["id": prior.id, "state": prior.state]); return
        }
        guard var item = makeSubmission(text: candidate.text, model: model, effort: effort, mode: isBusy ? "queue" : "send", source: candidate.source.absoluteString, message: candidate.message, instructionHash: candidate.hash) else { return }
        if !teamSession, pairedService?() == "ChatGPT" {
            guard pairedURL?() == candidate.source else {
                notice(translate("Back") == "Back" ? "The source chat changed. Nothing was sent." : "来源对话已变化，未发送。")
                return
            }
            item.usesReplyControls = true
        }
        let previousTargets = ledger.handoffTargets
        var targets = previousTargets ?? [:]
        targets[candidate.source.absoluteString] = ledger.bindings[id]
        ledger.handoffTargets = targets
        if submittingToOpenClient {
            guard item.usesReplyControls == true, enqueueForOpenClient(item) else { ledger.handoffTargets = previousTargets; return }
            handoffCandidate = nil
            emit("handoffReceipt", ["id": item.id, "state": "sending"])
            return
        }
        guard acceptSubmission(item) else { ledger.handoffTargets = previousTargets; return }
        if item.usesReplyControls == true, let auto = autoForward,
           auto.thread == item.thread, auto.binding == forwardTarget?()?.binding {
            autoForwardIDs.insert(item.id)
        }
        handoffCandidate = nil; emit("handoffReceipt", ["id": item.id, "state": item.state]); handoffChanged?(item)
        if !isBusy { dispatchNext() }
    }
    // A Team turn can include previously delivered files in addition to the owner's message.
    static let teamEnvelopeByteLimit = 1_000_000
    func makeSubmission(text: String, model: String, effort: String, mode: String, source: String? = nil, message: String? = nil, instructionHash: String? = nil, teamEnvelope: Bool = false) -> CodexSubmission? {
        guard let id = threadID, let binding = ledger.bindings[id], binding.thread == id, (binding.permission == "twos-integrated" || (teamSession && binding.permission == "twos-team-review")) else {
            notice("No confirmed task folder is available. Choose and confirm a task folder before sending; nothing was started."); return nil
        }
        guard cwd == binding.directory.path else {
            notice("The conversation folder differs from the confirmed target. Nothing was sent and neither folder was changed."); return nil
        }
        guard connected, historyReady, !uncertain, !submissionPending, ledgerReadable,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftAttachments.isEmpty,
              text.utf8.count <= (teamEnvelope && teamSession && mode == "send" ? Self.teamEnvelopeByteLimit : 200_000),
              validBinding(binding), validateModel(model, effort: effort, attachments: draftAttachments) else { return nil }
        return CodexSubmission(id: UUID().uuidString, thread: id, directory: binding.directory, text: text, attachments: draftAttachments, model: model, effort: effort, mode: mode, createdAt: Date().timeIntervalSince1970, source: source, message: message, instructionHash: instructionHash, state: "queued")
    }
    func retryHandoff(_ previousID: String, source: URL) {
        guard let prior = ledger.submissions.first(where: { $0.id == previousID }), prior.businessBlocked,
              prior.source == source.absoluteString, prior.thread == threadID else { return }
        // The original record is immutable. Repeated clicks on that record
        // resolve to its one child attempt, including after a restart.
        if let child = ledger.submissions.first(where: { $0.retryOf == previousID }) { handoffChanged?(child); return }
        guard draftAttachments.isEmpty, let binding = ledger.bindings[prior.thread], binding.directory == prior.directory else {
            notice("The retry target or attachments changed. Review the original task and its confirmed folder before sending."); return
        }
        // Do not turn an explicit retry into permission to drain older queued work.
        guard !ledger.submissions.contains(where: { $0.thread == prior.thread && !["completed", "failed", "interrupted", "cancelled", "rejected"].contains($0.state) }) else {
            notice("A delivery is still pending for this task. Inspect it before starting a new attempt."); return
        }
        guard var item = makeSubmission(text: prior.text, model: nextModel, effort: nextEffort, mode: "send", source: prior.source, message: prior.message, instructionHash: prior.instructionHash),
              validateModel(item.model, effort: item.effort, attachments: prior.attachments) else { return }
        item.attachments = prior.attachments; item.sourceContentHash = prior.sourceContentHash; item.retryOf = prior.id
        guard acceptSubmission(item) else { return }
        ledger.paused.remove(item.thread)
        guard persistLedger() else { ledger.paused.insert(item.thread); return }
        handoffChanged?(item); emit("handoffReceipt", ["id": item.id, "state": item.state]); dispatchNext()
    }
    // A writer can only be acquired by the original client here. Its inbox
    // accepts a user message, not a request to transfer ownership or rights.
    func enqueueForOpenClient(_ original: CodexSubmission) -> Bool {
        guard submittingToOpenClient, !teamSession, connected, !isBusy, !uncertain,
              !submissionPending, original.attachments.isEmpty,
              original.source == nil || original.usesReplyControls == true,
              let id = threadID, original.thread == id, !controlledThreads.contains(id),
              let binding = ledger.bindings[id], validBinding(binding),
              binding.directory == original.directory else { return false }
        var item = original
        item.state = "sending"
        item.sentToOpenClient = true
        item.dispatchContext = nil
        guard acceptSubmission(item) else { return false }
        if let auto = autoForward, auto.thread == id, auto.binding == forwardTarget?()?.binding {
            autoForwardIDs.insert(item.id)
        }
        let generation = transportGeneration
        let zh = translate("Back") != "Back"
        submissionPending = true
        controlState()
        request("thread/queue/add", ["threadId":id, "clientUserMessageId":item.id, "input":item.input]) { [weak self] result in
            guard let self = self, self.transportGeneration == generation else { return }
            self.submissionPending = false
            defer {
                self.controlState()
                self.publishQueue()
                if self.threadID == id { self.loadHistory(older: false, background: true) }
            }
            guard let entry = result?["queuedSubmission"] as? [String:Any],
                  entry["clientUserMessageId"] as? String == item.id,
                  let qid = entry["id"] as? String, !qid.isEmpty else {
                self.autoForwardIDs.remove(item.id)
                self.changeSubmission(item.id) { if $0.state == "sending" { $0.state = "unknown" } }
                self.notice(zh ? "未收到原会话的回执。请查看原会话，TWOS 不会自动重发。" : "No receipt from the original conversation. Check it before retrying.")
                return
            }
            let saved = self.changeSubmission(item.id) {
                $0.queuedSubmission = qid
                if $0.state == "sending" { $0.state = "accepted" }
            }
            guard saved else { self.autoForwardIDs.remove(item.id); return }
            if self.threadID == id && item.source == nil { self.acknowledge(item) }
            if let entry = self.ledger.submissions.first(where: { $0.id == item.id }) {
                self.handoffChanged?(entry)
            }
        }
        return true
    }
    func acceptSubmission(_ item: CodexSubmission) -> Bool {
        // A fresh explicit send may start after an earlier Stop when there is
        // no retained work left to resume. Never use that click to drain an
        // older queue or to resolve an ambiguous delivery implicitly.
        let wasPaused = ledger.paused.contains(item.thread)
        let hasRetainedInput = ledger.submissions.contains {
            $0.thread == item.thread && !["completed", "failed", "interrupted", "cancelled", "rejected"].contains($0.state)
        }
        if wasPaused && !hasRetainedInput && !isBusy && !uncertain { ledger.paused.remove(item.thread) }
        ledger.submissions.append(item)
        guard persistLedger() else {
            ledger.submissions.removeLast(); if wasPaused { ledger.paused.insert(item.thread) }; return false
        }
        publishQueue(); return true
    }
    func submitComposer(_ value: [String: Any]) {
        if !teamSession, !isBusy, let id = threadID, !controlledThreads.contains(id) {
            guard value["threadId"] as? String == id, value["text"] as? String == draftText, handoffCandidate == nil else { return }
            withOriginalThread(id) { [weak self] in self?.submitBoundComposer(value) }
            return
        }
        submitBoundComposer(value)
    }
    func submitBoundComposer(_ value: [String: Any]) {
        guard value["threadId"] as? String == nil || value["threadId"] as? String == threadID else { return }
        let mode = value["mode"] as? String ?? ledger.mode
        let current = isBusy && mode == "steer" ? ledger.submissions.first(where: { $0.id == activeSubmission }) : nil
        guard let item = makeSubmission(text: value["text"] as? String ?? "", model: current?.model ?? value["model"] as? String ?? nextModel,
                                        effort: current?.effort ?? value["effort"] as? String ?? nextEffort, mode: mode) else { return }
        if submittingToOpenClient { _ = enqueueForOpenClient(item); return }
        if isBusy && item.mode == "steer", turnID == nil || ledger.submissions.first(where: { $0.id == activeSubmission })?.turn != turnID {
            notice("Wait for Codex to confirm the current input before steering this turn. Your draft is retained."); return
        }
        guard acceptSubmission(item) else { return }
        if let auto = autoForward, auto.thread == item.thread, auto.binding == forwardTarget?()?.binding,
           item.source == nil, !teamSession, !isBusy || item.mode != "steer" {
            autoForwardIDs.insert(item.id)
        }
        if isBusy && item.mode == "steer" { steer(item) }
        else {
            acknowledge(item)
            if !isBusy { dispatchNext() }
        }
    }
    func acknowledge(_ item: CodexSubmission) {
        // The user can type the next message while a request is awaiting its
        // receipt. Clear only the snapshot that was actually accepted.
        if draftText == item.text { saveDraft("") }
        if draftAttachments.map({ $0.id }) == item.attachments.map({ $0.id }) { ledger.drafts[item.thread] = []; persistLedger() }
        emit("sent", ["text": item.text, "id": item.id]); emitDraft(); publishAttachments(); controlState()
    }
    func steer(_ item: CodexSubmission) {
        guard let turn = turnID, item.thread == threadID, controlledThreads.contains(item.thread), !submissionPending else { return }
        submissionPending = true
        guard changeSubmission(item.id, { $0.state = "sending"; $0.turn = turn }) else { submissionPending = false; controlState(); return }
        controlState()
        request("turn/steer", ["threadId": item.thread, "expectedTurnId": turn, "clientUserMessageId": item.id, "input": item.input]) { [weak self] result in
            guard let self = self else { return }; self.submissionPending = false
            if result?["turnId"] as? String == turn {
                self.changeSubmission(item.id) { $0.state = self.completedTurns.contains(turn) ? "completed" : "accepted" }
                self.acknowledge(item)
                self.notice("The supplement was accepted for this turn. Codex may process it at its next safe boundary.")
            } else if let error = self.lastRequestFailure {
                self.changeSubmission(item.id) { $0.state = "rejected"; $0.error = error }
                self.notice("The supplement was not delivered to that turn. Your input is retained; send it as a new turn or queue it after reviewing the current state.")
            } else {
                self.changeSubmission(item.id) { $0.state = "unknown" }
                self.ledger.paused.insert(item.thread); self.uncertain = true; self.persistLedger()
                self.notice("Supplement receipt is unknown. Inspect the saved messages before retrying; it has not been resent.")
            }
            self.controlState()
        }
    }
    func scopeMatches(_ thread: [String: Any], binding: CodexBinding) -> Bool {
        guard thread["id"] as? String == binding.thread, thread["cwd"] as? String == binding.directory.path,
              thread["historyMode"] as? String == "paginated" else { return false }
        // Unloaded thread/read returns null environments in CLI 0.163. Loaded
        // scope is also checked against resume/start's effective roots/profile.
        if let environments = thread["environments"] as? [[String: Any]] {
            return environments.count == 1 && environments[0]["environmentId"] as? String == "local" &&
                environments[0]["cwd"] as? String == binding.directory.path &&
                environments[0]["runtimeWorkspaceRoots"] as? [String] == [binding.directory.path]
        }
        return thread["environments"] == nil || thread["environments"] is NSNull
    }
    func dispatchContext(_ item: CodexSubmission, binding: CodexBinding) -> String {
        if teamSession {
            // Role input already carries the approved goal and frozen data. Do not
            // ask a reviewer to inspect the filesystem or write deliverables.
            let execution = binding.permission == "twos-integrated"
                ? "Use the local tools required by the assignment in the confirmed workspace. Report actual results. Additional permissions follow the normal approval flow."
                : "Review only the supplied material. Do not run commands."
            return "TWOS team operation " + item.id + ". Return your public task result as requested. The platform publishes the files. " + execution
        }
        // The workspace, sandbox and queue identity are enforced by this client
        // and app-server. They must never become a user message on shared chats.
        return ""
    }
    func ensureControl(onOpenClient: (() -> Void)? = nil, _ completion: @escaping (Bool) -> Void) {
        guard let id = threadID, let binding = ledger.bindings[id], validBinding(binding) else { completion(false); return }
        if releasingThreads.contains(id) { completion(false); return }
        if controlledThreads.contains(id) { completion(true); return }
        // Observe before resume: never rewrite a restored B session to target A.
        request("thread/read", ["threadId": id, "includeTurns": false]) { [weak self] read in
        guard let self = self else { completion(false); return }
        guard let existing = read?["thread"] as? [String: Any], self.scopeMatches(existing, binding: binding),
              ["idle", "notLoaded"].contains((existing["status"] as? [String: Any])?["type"] as? String ?? ""), self.threadID == id, self.validBinding(binding) else {
            self.notice(self.translate("Back") == "Back" ? "This original chat is busy or its workspace cannot be verified. No message was sent." : "原会话正在使用中，或暂时无法核对原项目。内容已保留，未发送。"); completion(false); return
        }
        // Paginated threads acquire a real app-server writer lease. A different
        // process already holding that lease rejects resume atomically.
        self.request("thread/resume", ["threadId": id, "excludeTurns": true, "cwd": binding.directory.path, "permissions": binding.permission,
                                  "runtimeWorkspaceRoots": [binding.directory.path], "approvalPolicy": "on-request", "approvalsReviewer": "user"]) { [weak self] result in
            guard let self = self else { completion(false); return }
            if result == nil, self.lastRequestFailure == "thread " + id + " already has an active writer",
               !self.teamSession, self.threadID == id, let useOpenClient = onOpenClient {
                useOpenClient()
                return
            }
            guard let result = result, let thread = result["thread"] as? [String: Any], thread["id"] as? String == id,
                  result["cwd"] as? String == binding.directory.path, result["runtimeWorkspaceRoots"] as? [String] == [binding.directory.path],
                  (result["activePermissionProfile"] as? [String: Any])?["id"] as? String == binding.permission,
                  thread["historyMode"] as? String == "paginated", thread["canAcceptDirectInput"] as? Bool == true,
                  (thread["status"] as? [String: Any])?["type"] as? String == "idle", self.threadID == id else {
                self.notice(self.translate("Back") != "Back" ? "原会话暂时无法接收输入。请检查其他窗口是否仍在执行或占用该对话。消息未发送，已保留。" : "The original chat is unavailable. Check whether it is active in another window. Your message was not sent."); completion(false); return
            }
            self.controlledThreads.insert(id); self.loadedThread = id; completion(true)
        }
        }
    }
    func dispatchNext() {
        guard connected, !isBusy, !submissionPending, !uncertain, let id = threadID, !ledger.paused.contains(id),
              let item = ledger.submissions.first(where: { $0.thread == id && $0.state == "queued" }),
              let binding = ledger.bindings[id], binding.thread == id, (binding.permission == "twos-integrated" || (teamSession && binding.permission == "twos-team-review")), item.directory == binding.directory, validBinding(binding),
              validateModel(item.model, effort: item.effort, attachments: item.attachments) else { return }
        submissionPending = true; startingTurn = true; activeSubmission = item.id
        guard changeSubmission(item.id, { $0.state = "preparing" }) else { startingTurn = false; submissionPending = false; activeSubmission = nil; controlState(); return }
        let dispatch = dispatchGeneration
        func stillAllowed() -> Bool {
            guard self.dispatchGeneration == dispatch, self.threadID == id, !self.ledger.paused.contains(id),
                  !self.stoppedSubmissions.contains(item.id) else {
                if self.activeSubmission == item.id && self.turnID == nil { self.startingTurn = false; self.submissionPending = false; self.activeSubmission = nil; self.controlState() }
                return false
            }
            return true
        }
        controlState()
        ensureControl { [weak self] ok in
            guard let self = self, stillAllowed() else { return }
            guard ok, self.threadID == id else {
                self.startingTurn = false; self.submissionPending = false; self.activeSubmission = nil
                self.ledger.paused.insert(id); self.changeSubmission(item.id) { $0.state = "queued" }; self.controlState(); return
            }
            var settings: [String: Any] = ["threadId": id, "model": item.model, "summary": "auto"]
            if !item.effort.isEmpty { settings["effort"] = item.effort }
            self.request("thread/settings/update", settings) { result in
                guard stillAllowed() else { return }
                guard result != nil, self.validBinding(binding) else {
                    self.startingTurn = false; self.submissionPending = false; self.ledger.paused.insert(id)
                    self.changeSubmission(item.id) { $0.state = "queued" }; self.controlState(); return
                }
                // Verify the effective model before handing one immutable input
                // to the official durable queue. No other queued input is
                // exposed to the service until a successful terminal event.
                self.request("thread/read", ["threadId": id, "includeTurns": false]) { verified in
                    guard stillAllowed() else { return }
                    guard let thread = verified?["thread"] as? [String: Any], self.scopeMatches(thread, binding: binding), self.threadID == id,
                          thread["model"] as? String == item.model,
                          item.effort.isEmpty || thread["reasoningEffort"] as? String == item.effort,
                          (thread["status"] as? [String: Any])?["type"] as? String == "idle" else {
                        self.startingTurn = false; self.submissionPending = false; self.ledger.paused.insert(id)
                        self.activeSubmission = nil
                        self.changeSubmission(item.id) { $0.state = "queued"; $0.error = "The task folder, next-turn settings or idle state could not be verified. Nothing was sent." }; self.controlState(); return
                    }
                    self.selected = thread
                    self.request("thread/queue/list", ["threadId": id]) { queue in
                        guard stillAllowed() else { return }
                        guard let entries = queue?["data"] as? [[String: Any]], entries.isEmpty else {
                            self.startingTurn = false; self.submissionPending = false; self.activeSubmission = nil; self.ledger.paused.insert(id)
                            self.changeSubmission(item.id) { $0.state = "queued"; $0.error = "An existing official queue entry needs control verification. Nothing was added." }
                            self.controlState(); return
                        }
                        guard self.threadID == id, self.ledger.bindings[id]?.directory == binding.directory, self.validBinding(binding) else {
                            self.startingTurn = false; self.submissionPending = false; self.activeSubmission = nil; self.ledger.paused.insert(id)
                            self.changeSubmission(item.id) { $0.state = "queued"; $0.error = "The confirmed folder changed before dispatch. Nothing was sent." }
                            self.controlState(); return
                        }
                    var dispatched = item
                    dispatched.dispatchContext = self.dispatchContext(item, binding: binding)
                    guard self.changeSubmission(item.id, { $0.state = "sending"; $0.error = nil; $0.dispatchContext = dispatched.dispatchContext }) else {
                        self.submissionPending = false; self.startingTurn = false; self.activeSubmission = nil; self.ledger.paused.insert(id); self.controlState(); return
                    }
                    self.pendingSource = item.source.flatMap(URL.init(string:)); self.candidateResult = ""
                    guard self.markPending("client:" + item.id), self.persistLedger() else { self.submissionPending = false; self.startingTurn = false; self.controlState(); return }
                    self.request("thread/queue/add", ["threadId": id, "clientUserMessageId": item.id, "input": dispatched.input]) { result in
                        self.submissionPending = false
                        if let entry = result?["queuedSubmission"] as? [String: Any], let qid = entry["id"] as? String, entry["clientUserMessageId"] as? String == item.id {
                            self.changeSubmission(item.id) { record in
                                record.queuedSubmission = qid
                                if record.state == "sending" { record.state = "accepted" }
                            }
                            if self.dispatchGeneration != dispatch || self.stoppedSubmissions.contains(item.id) {
                                self.stoppedSubmissions.insert(item.id); self.withdrawStoppedQueue(item, queueID: qid); return
                            }
                            self.acknowledge(item)
                            if self.turnID == nil, !self.completedTurns.contains(self.ledger.submissions.first(where: { $0.id == item.id })?.turn ?? "") { self.startAcceptedQueue(item.id) }
                        } else {
                            self.uncertain = true; self.ledger.paused.insert(id)
                            self.changeSubmission(item.id) { $0.state = "unknown"; $0.error = self.lastRequestFailure }
                            self.notice("Delivery receipt is unknown. This request will not be sent again; reconnect and inspect its recorded client ID.")
                        }
                        self.controlState()
                        if !self.isBusy && !self.uncertain { self.dispatchNext() }
                    }
                    }
                }
            }
        }
    }
    // Queue storage and starting a turn are separate protocol operations.
    // Interrupted/cold-resumed threads do not necessarily drain on queue/add.
    // Start only the exact persisted item after checking its original input;
    // never replace it with turn/start or enqueue it again on recovery.
    static func queueInputMatches(_ actual: [[String: Any]], _ expected: [[String: Any]]) -> Bool {
        func content(_ inputs: [[String: Any]]) -> [[String: String]]? {
            var result: [[String: String]] = []
            for input in inputs {
                guard let type = input["type"] as? String else { return nil }
                let key = type == "text" ? "text" : type == "image" ? "url" : ""
                guard !key.isEmpty, let value = input[key] as? String else { return nil }
                result.append(["type": type, key: value])
            }
            return result
        }
        guard let left = content(actual), let right = content(expected) else { return false }
        return left == right
    }
    func startAcceptedQueue(_ submissionID: String, recovering: Bool = false) {
        guard connected, !submissionPending, turnID == nil, !stoppedSubmissions.contains(submissionID),
              let item = ledger.submissions.first(where: { $0.id == submissionID && $0.thread == threadID }), item.sentToOpenClient != true,
              item.turn == nil, !item.stopWasRequested, ["accepted", "unknown"].contains(item.state),
              let queueID = item.queuedSubmission,
              let binding = ledger.bindings[item.thread], binding.directory == item.directory,
              validBinding(binding), item.dispatchContext != nil,
              (recovering ? !isBusy : (!uncertain && activeSubmission == item.id)) else { return }
        let dispatch = dispatchGeneration
        submissionPending = true; startingTurn = true; activeSubmission = item.id
        controlState()
        func fail(_ reason: String) {
            guard self.threadID == item.thread, self.turnID == nil else { return }
            self.submissionPending = false; self.startingTurn = false; self.activeSubmission = nil
            self.uncertain = true; self.ledger.paused.insert(item.thread)
            self.changeSubmission(item.id) { $0.state = "unknown"; $0.error = reason }
            self.notice(reason); self.controlState()
        }
        func awaitStartedEvent() {
            self.submissionPending = false
            let generation = self.transportGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self = self] in
                guard let self = self, self.transportGeneration == generation,
                      self.activeSubmission == item.id, self.startingTurn, self.turnID == nil else { return }
                fail("Codex has not confirmed the queued turn start. Inspect delivery before continuing; the input was not resent.")
            }
            self.controlState()
        }
        func allowed() -> Bool {
            guard self.dispatchGeneration == dispatch, !self.stoppedSubmissions.contains(item.id) else {
                if self.activeSubmission == item.id && self.turnID == nil { self.submissionPending = false; self.withdrawStoppedQueue(item, queueID: queueID) }
                return false
            }
            return true
        }
        ensureControl { [weak self] ok in
            guard let self = self, allowed() else { return }
            guard ok else { fail("The saved queued input could not acquire this conversation's control. Nothing was resent."); return }
            self.request("thread/read", ["threadId": item.thread, "includeTurns": false]) { verified in
                guard allowed() else { return }
                // An automatic drain may have won the race. Its real events
                // already own the turn; never start an additional one.
                if self.turnID != nil || self.completedTurns.contains(self.ledger.submissions.first(where: { $0.id == item.id })?.turn ?? "") { self.submissionPending = false; self.controlState(); return }
                guard let thread = verified?["thread"] as? [String: Any], self.scopeMatches(thread, binding: binding),
                      thread["model"] as? String == item.model,
                      item.effort.isEmpty || thread["reasoningEffort"] as? String == item.effort,
                      self.threadID == item.thread, self.ledger.bindings[item.thread]?.directory == binding.directory,
                      self.validBinding(binding) else {
                    fail("The saved queue's folder, model or idle state could not be verified. No new turn was requested."); return
                }
                self.selected = thread
                let status = (thread["status"] as? [String: Any])?["type"] as? String
                if status == "active" {
                    // The automatic queue drain may update metadata before
                    // turn/started reaches this connection. Keep the exact
                    // pending input until userMessage.clientId identifies it;
                    // active metadata alone neither proves a foreign writer
                    // nor permits another queue/start.
                    awaitStartedEvent(); return
                }
                guard status == "idle" else {
                    fail("The saved queue's folder, model or idle state could not be verified. No new turn was requested."); return
                }
                self.request("thread/queue/list", ["threadId": item.thread]) { queue in
                    guard allowed() else { return }
                    if self.turnID != nil || self.completedTurns.contains(self.ledger.submissions.first(where: { $0.id == item.id })?.turn ?? "") { self.submissionPending = false; self.controlState(); return }
                    guard let entries = queue?["data"] as? [[String: Any]], self.threadID == item.thread,
                          self.ledger.bindings[item.thread]?.directory == binding.directory, self.validBinding(binding) else {
                        fail("The exact saved queue entry could not be verified. Inspect delivery before continuing; nothing was resent."); return
                    }
                    // Consumption may precede the turn event even when the
                    // preceding metadata read still said idle. Absence is not
                    // proof of delivery; wait for the exact client ID.
                    if entries.isEmpty { awaitStartedEvent(); return }
                    guard entries.count == 1,
                          entries[0]["id"] as? String == queueID, entries[0]["clientUserMessageId"] as? String == item.id,
                          let input = entries[0]["input"] as? [[String: Any]], Self.queueInputMatches(input, item.input),
                          self.threadID == item.thread, self.ledger.bindings[item.thread]?.directory == item.directory, self.validBinding(binding) else {
                        fail("The exact saved queue entry could not be verified. Inspect delivery before continuing; nothing was resent."); return
                    }
                    self.uncertain = false; self.pendingSource = item.source.flatMap(URL.init(string:)); self.candidateResult = ""
                    guard self.markPending("client:" + item.id), self.changeSubmission(item.id, { $0.state = "accepted"; $0.error = nil }) else {
                        fail("The verified queue state could not be saved. Nothing was started."); return
                    }
                    self.request("thread/queue/start", ["threadId": item.thread, "queuedSubmissionId": queueID]) { result in
                        self.submissionPending = false
                        if let turn = result?["turn"] as? [String: Any], let turnID = turn["id"] as? String {
                            if !self.completedTurns.contains(turnID) {
                                self.turnID = turnID; self.startingTurn = false; self.bindOrigin(turnID); self.markPending(turnID)
                                self.changeSubmission(item.id) { $0.turn = turnID; $0.state = "running" }
                            }
                            if self.dispatchGeneration != dispatch || self.stoppedSubmissions.contains(item.id) {
                                self.stoppedSubmissions.insert(item.id); self.requestInterrupt(item.thread, turn: turnID)
                            } else { self.ledger.paused.remove(item.thread) }
                            self.persistLedger(); self.controlState()
                        } else if self.turnID != nil || self.completedTurns.contains(self.ledger.submissions.first(where: { $0.id == item.id })?.turn ?? "") {
                            self.controlState() // An actual started/completed event won the race.
                        } else if self.lastRequestFailure != nil {
                            // A drain can also win after queue/list but before
                            // queue/start. Never enqueue or start again merely
                            // because that exact start was rejected.
                            awaitStartedEvent()
                        } else { fail("Codex has not confirmed the queued turn start. Inspect delivery before continuing; the input was not resent.") }
                    }
                }
            }
        }
    }
    @discardableResult func editQueue(_ value: [String: Any]) -> Bool {
        guard let id = value["id"] as? String, let text = value["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 200_000,
              let item = ledger.submissions.first(where: { $0.id == id && $0.thread == threadID }), item.state == "queued" else {
            notice("This input has already been dispatched or is a bound handoff. It was not edited."); return false
        }
        guard let index = ledger.submissions.firstIndex(where: { $0.id == id }) else { return false }
        var revised = CodexSubmission(id: UUID().uuidString, thread: item.thread, directory: item.directory, text: text, attachments: item.attachments, model: item.model, effort: item.effort, mode: item.mode, createdAt: Date().timeIntervalSince1970, source: item.source, message: item.message, instructionHash: item.source == nil ? nil : Self.digest(Data(text.utf8)), state: "queued")
        revised.sourceContentHash = item.sourceContentHash ?? item.instructionHash; revised.supersedes = id
        let saved = ledger
        ledger.submissions[index].state = "cancelled"; ledger.submissions.insert(revised, at: index + 1)
        if persistLedger() { handoffChanged?(revised); publishQueue(); return true }
        ledger = saved; return false
    }
    func deleteQueue(_ id: String) {
        guard let item = ledger.submissions.first(where: { $0.id == id && $0.thread == threadID }), item.state == "queued" else {
            notice("This input has already been dispatched. Stop is a separate action; nothing was cancelled."); return
        }
        changeSubmission(id) { $0.state = "cancelled" }
    }
    func confirmedHistoryTerminal(_ turn: [String: Any]) -> String? {
        guard let tid = turn["id"] as? String else { return nil }
        let terminalStates = ["completed", "failed", "interrupted"]
        // A live event on this connection remains authoritative over a stale
        // observer projection. An unloaded reader can project an active turn
        // as interrupted with no completedAt, including turns/list responses.
        if completedTurns.contains(tid), let known = ledger.submissions.first(where: {
            $0.thread == threadID && $0.turn == tid && terminalStates.contains($0.state)
        }) { return known.state }
        guard let status = turn["status"] as? String, terminalStates.contains(status),
              let completed = turn["completedAt"] as? NSNumber, completed.doubleValue > 0,
              completed.doubleValue >= ((turn["startedAt"] as? NSNumber)?.doubleValue ?? 0) else { return nil }
        return status
    }
    func isCurrentDispatch(_ item: CodexSubmission) -> Bool {
        guard item.thread == threadID, item.id == activeSubmission,
              ["preparing", "sending", "accepted", "running"].contains(item.state),
              ledger.bindings[item.thread]?.directory == item.directory,
              !ledger.paused.contains(item.thread), !stoppedSubmissions.contains(item.id),
              !item.stopWasRequested else { return false }
        if let turn = turnID {
            return item.turn == turn && controlledThreads.contains(item.thread)
        }
        // Local dispatch is still proving scope / awaiting the exact receipt.
        // Keeping its pending identity grants no turn control and sends nothing.
        return startingTurn && item.turn == nil
    }
    func reconcileSavedInputs(_ turns: [[String: Any]]) {
        guard let id = threadID else { return }
        var externalReply: String?
        var changed: [CodexSubmission] = []
        for turn in turns {
            guard let tid = turn["id"] as? String else { continue }
            let terminal = confirmedHistoryTerminal(turn)
            let items = turn["items"] as? [[String: Any]] ?? []
            let clients = Set(items.filter { $0["type"] as? String == "userMessage" }.compactMap { $0["clientId"] as? String })
            for index in ledger.submissions.indices where ledger.submissions[index].thread == id && clients.contains(ledger.submissions[index].id) {
                // A history request may predate this local dispatch, or observe
                // queue consumption before its live turn event. Neither can
                // invalidate the in-flight input nor assign control from history.
                if terminal == nil, isCurrentDispatch(ledger.submissions[index]),
                   ledger.submissions[index].turn == nil { continue }
                let prior = ledger.submissions[index]
                let external = prior.sentToOpenClient == true
                if external {
                    guard prior.turn == nil || prior.turn == tid,
                          ["sending","accepted","running","unknown"].contains(prior.state) else { continue }
                    if let terminal = terminal, autoForwardIDs.remove(prior.id) != nil,
                       terminal == "completed", tid == lastHistoryTurn, !prior.stopWasRequested {
                        // Never forward a reply to a mixed or steered turn.
                        let inputs = items.filter { $0["type"] as? String == "userMessage" }
                        if inputs.count == 1, let parts = inputs[0]["content"] as? [[String:Any]],
                           parts.count == 1, parts[0]["text"] as? String == prior.text {
                            externalReply = prior.id
                        }
                    }
                }
                ledger.submissions[index].turn = tid
                ledger.submissions[index].state = terminal ?? (external ? "running" : (tid == turnID && controlledThreads.contains(id) ? "accepted" : "unknown"))
                if terminal == "completed" {
                    ledger.submissions[index].result = items.last(where: { $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary" })?["text"] as? String
                }
                if external {
                    if terminal != nil { changed.append(ledger.submissions[index]) }
                } else { handoffChanged?(ledger.submissions[index]) }
            }
        }
        let unresolved = ledger.submissions.contains {
            ($0.sentToOpenClient != true || $0.state == "unknown") &&
            $0.thread == id && ["preparing", "sending", "accepted", "running", "unknown"].contains($0.state) &&
            !isCurrentDispatch($0) &&
            !($0.turn == turnID && turnID != nil && controlledThreads.contains(id) && $0.state != "unknown")
        }
        if unresolved { uncertain = true }
        let liveDispatch = ledger.submissions.contains { isCurrentDispatch($0) }
        if !unresolved, !liveDispatch, readMap("codex-pending.json")[id]?.hasPrefix("client:") == true { clearPending() }
        let persisted = persistLedger()
        publishQueue(); controlState()
        guard persisted else { return }
        for item in changed { handoffChanged?(item) }
        if let wanted = externalReply, !teamSession, !uncertain, !stopRequested,
           let auto = autoForward, auto.thread == id, auto.binding == forwardTarget?()?.binding,
           let reply = visibleReply, reply.id == wanted {
            forwardResult?(reply, auto.binding)
        }
    }
    func reconcileDelivery() {
        guard let id = threadID, connected else { return }
        loadHistory(older: false)
        request("thread/queue/list", ["threadId": id]) { [weak self] result in
            guard let self = self, self.threadID == id else { return }
            for entry in result?["data"] as? [[String: Any]] ?? [] {
                guard let client = entry["clientUserMessageId"] as? String else { continue }
                self.changeSubmission(client) { if $0.sentToOpenClient == true { return }; $0.queuedSubmission = entry["id"] as? String; $0.state = "unknown"; $0.error = "Still present in the official queue; requires control verification before continuing." }
            }
        }
    }
}

// Display state is a projection of public service events, never a second
// execution engine. Official saved history remains the source after reconnect.
extension NativeCodex {
    func rememberDisplayItem(_ raw: [String: Any], turnID: String? = nil, observedCommandStart: Double? = nil) {
        guard let id = raw["id"] as? String, let type = raw["type"] as? String else { return }
        var item = raw
        if type == "reasoning" { item = ["id": id, "type": type, "summary": raw["summary"] ?? []] }
        if type == "hookPrompt" { return }
        if let turn = turnID ?? displayItems[id]?["twosTurnId"] as? String { item["twosTurnId"] = turn }
        let sameTurn = turnID != nil && displayItems[id]?["twosTurnId"] as? String == turnID
        item["twosCommandStart"] = type == "commandExecution"
            ? (sameTurn ? displayItems[id]?["twosCommandStart"] as? Double : nil) ?? observedCommandStart : nil
        if displayItems[id] == nil { displayOrder.append(id) }
        displayItems[id] = item
        displaySequence &+= 1
        displayItemRevisions[id] = displaySequence
        if displayOrder.count > 400 {
            let oldest = displayOrder.removeFirst()
            displayItems.removeValue(forKey: oldest)
            displayItemRevisions.removeValue(forKey: oldest)
        }
    }
    func rememberDisplayEvent(_ method: String, _ p: [String: Any]) {
        if let item = p["item"] as? [String: Any] {
            rememberDisplayItem(item, turnID: p["turnId"] as? String,
                observedCommandStart: method == "item/started" ? Date().timeIntervalSince1970 : nil)
            return
        }
        let id = p["itemId"] as? String ?? ""
        if method == "turn/plan/updated" || method == "turn/diff/updated" {
            let turn = p["turnId"] as? String ?? ""
            if method == "turn/plan/updated" { rememberDisplayItem(["id": "plan-" + turn, "type": "plan", "steps": p["plan"] ?? [], "explanation": p["explanation"] ?? ""], turnID: turn) }
            else { rememberDisplayItem(["id": "diff-" + turn, "type": "fileChange", "changes": [["path": "", "diff": p["diff"] ?? ""]]]) }
            return
        }
        guard !id.isEmpty else { return }
        var item = displayItems[id] ?? ["id": id]
        if method == "item/agentMessage/delta" { item["type"] = "agentMessage"; item["text"] = (item["text"] as? String ?? "") + (p["delta"] as? String ?? "") }
        else if method == "item/reasoning/summaryTextDelta" {
            item["type"] = "reasoning"
            var parts = item["summary"] as? [String] ?? []
            let index = p["summaryIndex"] as? Int ?? 0
            guard index >= 0, index < 1000 else { return }
            while parts.count <= index { parts.append("") }
            parts[index] += p["delta"] as? String ?? ""; item["summary"] = parts
        } else if ["item/commandExecution/outputDelta", "item/fileChange/outputDelta"].contains(method) {
            item["type"] = method.contains("commandExecution") ? "commandExecution" : "fileChange"
            item["aggregatedOutput"] = (item["aggregatedOutput"] as? String ?? "") + (p["delta"] as? String ?? "")
        } else if method == "item/mcpToolCall/progress" { item["type"] = "mcpToolCall"; item["progress"] = p["message"] ?? "" }
        rememberDisplayItem(item, turnID: p["turnId"] as? String)
    }
    func publishDisplaySnapshot() {
        emit("displaySnapshot", ["items": displayOrder.compactMap { displayItems[$0] }])
    }

    static let artifactTextTypes: Set<String> = ["html", "htm", "txt", "md", "json", "css", "js", "ts", "py", "swift", "csv", "svg", "log", "xml", "yaml", "yml"]
    static let artifactImageTypes: Set<String> = ["png", "jpg", "jpeg"]
    static func canonicalArtifactPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
    static func artifactParts(_ raw: String, directory: CodexDirectory) throws -> [String] {
        let prefix = directory.path + "/"
        let relative = raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !relative.hasPrefix("/"), !relative.contains("\0"), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") }),
              artifactTextTypes.union(artifactImageTypes).contains(URL(fileURLWithPath: relative).pathExtension.lowercased()) else { throw CocoaError(.fileReadNoPermission) }
        return parts
    }
    // Walk from the confirmed directory handle, refusing symlink components.
    // A path spelling or a model-produced link never grants filesystem access.
    static func readArtifact(_ raw: String, directory: CodexDirectory) throws -> (URL, Data) {
        let parts = try artifactParts(raw, directory: directory)
        let root = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(root) }
        var rootInfo = stat()
        guard fstat(root, &rootInfo) == 0, UInt64(rootInfo.st_dev) == directory.device, UInt64(rootInfo.st_ino) == directory.inode,
              directory.path == Self.canonicalArtifactPath(directory.path) else { throw CocoaError(.fileReadNoPermission) }
        var current = root
        var opened: [Int32] = []
        defer { for fd in opened.reversed() { Darwin.close(fd) } }
        for (index, part) in parts.enumerated() {
            let fd = openat(current, part, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (index < parts.count - 1 ? O_DIRECTORY : O_NONBLOCK))
            guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
            opened.append(fd); current = fd
        }
        var info = stat()
        guard fstat(current, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= 8_000_000 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: current, closeOnDealloc: false)
        let bytes = try handle.readToEnd() ?? Data()
        var after = stat()
        guard fstat(current, &after) == 0, info.st_size == after.st_size, info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, bytes.count <= 8_000_000 else { throw CocoaError(.fileReadUnknown) }
        return (URL(fileURLWithPath: directory.path).appendingPathComponent(parts.joined(separator: "/")), bytes)
    }
    func listArtifacts(automatic: Bool = false) {
        guard let id = threadID, let binding = ledger.bindings[id], cwd == binding.directory.path, validBinding(binding) else { return }
        do {
            let root = URL(fileURLWithPath: binding.directory.path)
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: [.skipsHiddenFiles])
            let rows = files.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(250).compactMap { url -> [String: Any]? in
                guard (try? Self.artifactParts(url.lastPathComponent, directory: binding.directory)) != nil,
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return ["path": url.lastPathComponent, "bytes": values.fileSize ?? 0, "html": ["html", "htm"].contains(url.pathExtension.lowercased())]
            }
            emit("artifacts", ["threadId": id, "cwd": binding.directory.path, "items": rows, "limited": files.count > 250, "automatic": automatic])
        } catch { if !automatic { notice("Files could not be listed. The confirmed folder and saved work have not been changed.") } }
    }
    // Only the native save panel supplies the destination. The renderer never
    // supplies an output path, and saving a copy does not send a model request.
    static func saveArtifactCopy(_ path: String, directory: CodexDirectory, expectedHash: String, to destination: URL) throws {
        let (source, bytes) = try readArtifact(path, directory: directory)
        guard digest(bytes) == expectedHash, destination.isFileURL else { throw CocoaError(.fileWriteNoPermission) }
        let parent = destination.deletingLastPathComponent()
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..",
              let canonical = canonicalArtifactPath(parent.path),
              parent.path == canonical,
              destination.standardizedFileURL.path != source.path else { throw CocoaError(.fileWriteNoPermission) }
        let fd = Darwin.open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(fd) }
        var parentInfo = stat(), actualParent = stat(), target = stat(), sourceInfo = stat()
        guard fstat(fd, &parentInfo) == 0, lstat(canonical, &actualParent) == 0,
              parentInfo.st_dev == actualParent.st_dev, parentInfo.st_ino == actualParent.st_ino,
              lstat(source.path, &sourceInfo) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let existing = fstatat(fd, name, &target, AT_SYMLINK_NOFOLLOW)
        guard (existing == 0 && (target.st_mode & S_IFMT) == S_IFREG && target.st_nlink == 1)
                || (existing != 0 && errno == ENOENT) else { throw CocoaError(.fileWriteNoPermission) }
        guard existing != 0 || target.st_dev != sourceInfo.st_dev || target.st_ino != sourceInfo.st_ino else { throw CocoaError(.fileWriteNoPermission) }
        let temporary = ".twos-export-" + UUID().uuidString
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(output); unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        // Use the same directory handle for the atomic replacement: a swapped
        // destination symlink cannot redirect the write into another directory.
        guard lstat(canonical, &actualParent) == 0,
              parentInfo.st_dev == actualParent.st_dev, parentInfo.st_ino == actualParent.st_ino,
              renameat(fd, temporary, fd, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    func saveArtifact(_ path: String, binding: CodexBinding, source: URL, bytes: Data) {
        guard artifactSavePanel == nil, let window = web.window else { return }
        let id = binding.thread, generation = selectionGeneration
        let panel = NSSavePanel()
        panel.title = translate("Save artifact as")
        panel.message = translate("Save a copy of this file. The original remains in the task folder.")
        panel.nameFieldStringValue = source.lastPathComponent
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: source.pathExtension) { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = false
        artifactSavePanel = panel
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self = self else { return }
            defer { self.artifactSavePanel = nil }
            guard response == .OK, let destination = panel.url else { return }
            guard self.threadID == id, self.selectionGeneration == generation,
                  let current = self.ledger.bindings[id], current.directory == binding.directory,
                  current.permission == binding.permission, current.createdAt == binding.createdAt,
                  self.cwd == binding.directory.path,
                  self.validBinding(current) else {
                self.notice("The task or folder changed while choosing a save location. Nothing was exported."); return
            }
            do {
                try Self.saveArtifactCopy(path, directory: binding.directory, expectedHash: Self.digest(bytes), to: destination)
                self.emit("artifactSaved", ["threadId": id, "path": source.path, "destination": destination.path])
            } catch {
                self.notice("The copy could not be saved. The source may have changed, or the destination is unavailable, linked, or the original file. Choose another location and try again.")
            }
        }
    }
    func artifactAction(_ value: [String: Any]) {
        guard let id = threadID, value["threadId"] as? String == id, let binding = ledger.bindings[id],
              cwd == binding.directory.path, validBinding(binding), let path = value["path"] as? String,
              let action = value["operation"] as? String, ["view", "reveal", "browser", "save"].contains(action) else { return }
        do {
            let (url, data) = try Self.readArtifact(path, directory: binding.directory)
            if action == "save" {
                saveArtifact(path, binding: binding, source: url, bytes: data)
            } else if action == "view" {
                if Self.artifactImageTypes.contains(url.pathExtension.lowercased()), NSBitmapImageRep(data: data) != nil {
                    emit("artifactContent", ["threadId": id, "path": url.path, "image": "data:image/" + (url.pathExtension.lowercased() == "png" ? "png" : "jpeg") + ";base64," + data.base64EncodedString()])
                } else if data.count <= 2_000_000, let text = String(data: data, encoding: .utf8) {
                    // Text only. Even HTML is never loaded in the bridge view.
                    emit("artifactContent", ["threadId": id, "path": url.path, "text": text])
                } else { notice("This file is not a supported UTF-8 text or image preview, or exceeds the preview size limit.") }
            } else {
                // Recheck immediately before passing an actual, in-scope URL
                // to LaunchServices; no shell and no broad filesystem grant.
                guard Self.canonicalArtifactPath(url.path) == url.path, validBinding(binding) else { throw CocoaError(.fileReadNoPermission) }
                if action == "reveal" { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
                guard ["html", "htm"].contains(url.pathExtension.lowercased()),
                      let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
                    notice("Safari could not be located by the host. The file was not executed; use Show in Finder to inspect it."); return
                }
                let config = NSWorkspace.OpenConfiguration(); config.activates = true
                NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: config) { [weak self] _, error in
                    DispatchQueue.main.async {
                        guard let self = self, self.threadID == id else { return }
                        self.emit("artifactOpened", ["path": url.path, "opened": error == nil, "error": error?.localizedDescription ?? ""])
                    }
                }
            }
        } catch { notice("This file is missing, outside the confirmed folder, linked elsewhere, changed during reading, or not supported. Nothing was opened.") }
    }
}
