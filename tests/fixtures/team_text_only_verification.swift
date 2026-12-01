import Foundation

extension TeamWorkspace {
    fileprivate func checkColdReconcile(_ record: TeamRun, outcome: String) throws {
        var interrupted = record
        interrupted.state = "paused"
        interrupted.reason = "restart"
        let thread = UUID().uuidString
        interrupted.attempts[0].thread = thread
        run = interrupted
        let original = interrupted.pending!.id
        // A connecting client must keep this one reconcile action until the handshake finishes.
        codex.connecting = true
        try resumeRoom()
        try resumeRoom()
        tick()
        precondition(reconnectingLocalAttempt == original && notice == "reconnectingLocal")
        if outcome == "stop" { stopRoom() }
        codex.connecting = false
        codex.connected = outcome != "unavailable"
        tick()
        precondition(reconnectingLocalAttempt == nil && run?.attempts.count == 1)
        switch outcome {
        case "connected":
            let reads = codex.requestMethods.filter { $0.value == "thread/read" }
            precondition(run?.state == "running" && run?.reason == "" && reads.count == 1)
            precondition(codex.requestArguments[reads.first!.key]?["threadId"] as? String == thread)
        case "unavailable":
            precondition(run?.state == "paused" && notice == "codexUnavailable" && timer == nil)
        default:
            precondition(run?.stopRequested == true && run?.state != "running")
        }
    }

    fileprivate func finishFixture(_ record: TeamRun, scope: CodexDirectory) {
        run = record
        let attempt = record.pending!
        let thread = "isolated-verification"
        codex.ledger.bindings[thread] = CodexBinding(thread: thread, directory: scope, permission: "twos-integrated", createdAt: 0)
        finish(attempt, text: #"{"text":"Checked the earlier file."}"#, actual: nil, source: "offline fixture",
               thread: thread, turn: "isolated-turn")
    }
}

func checkTextOnlyVerification(root: URL, resources: URL) throws {
    let members = [
        TeamMember(role: "Builder", product: "Codex", provider: "OpenAI", model: ""),
        TeamMember(role: "Reviewer", product: "Claude", provider: "Anthropic", model: "")
    ]
    for edit in ["none", "staged", "delivered"] {
        let work = root.appendingPathComponent("inherited-" + edit)
        let output = work.appendingPathComponent("delivery"), copy = work.appendingPathComponent("copy")
        for path in [work, output, copy] { try NativeWorkbench.safeDirectory(path) }
        let folder = try NativeCodex.inspectDirectory(output.path, isolated: true)
        let scope = try NativeCodex.inspectDirectory(copy.path, isolated: true)
        let body = "basil=41\n", path = "receipt.txt"
        let entry = try TeamArtifacts.stage(body, path: path, in: folder, previous: nil)
        try TeamArtifacts.commit(entry, in: folder)
        try Data((edit == "staged" ? "changed" : body).utf8).write(to: copy.appendingPathComponent(path))
        if edit == "delivered" { try Data("changed".utf8).write(to: output.appendingPathComponent(path)) }

        var c = TeamConversation()
        var files = TeamFileRevision(id: "delivery", round: "previous", producer: "Builder", attempt: "build",
                                     time: 1, files: [path: body], digest: "file-revision")
        files.deliveryManifest = TeamDeliveryManifest(folder: folder, files: [
            path: TeamDeliveryEntry(sha256: entry.file.hash, bytes: body.utf8.count, contentRevision: files.digest)
        ])
        var note = TeamFileRevision(id: "text", round: c.round, producer: "Builder", attempt: "note",
                                    time: 2, files: [:], digest: "text-revision")
        note.verdict = "needs_evidence"
        note.reviewAttempt = "previous-review"
        c.revisions = [files, note]
        c.publishedRevision = files.id
        c.output = folder
        c.ownedFiles = [path: entry.file]
        c.plans = [TeamChatPlan(round: c.round, requirements: ["Check the file."], builder: "Builder", reviewer: "Reviewer")]
        let step = TeamAssignment(message: "input", member: "Builder", kind: "verify", instruction: "Check the file.",
                                  round: c.round, frozen: note.digest)
        var stale = step
        stale.frozen = files.digest
        precondition(c.filesForVerification(stale) == nil)
        c.queue = [step]
        var r = TeamRun(id: UUID().uuidString, created: 0, goal: "Offline check", csv: "", folder: folder, members: members)
        r.conversation = c
        r.selectNextChatStep()
        let attempt = try r.begin("Check the file.")
        r.attempts[0].activity = [TeamActivity(key: "fixture-1", kind: "commandExecution", status: "completed", text: "basil=41", exitCode: 0)]
        let session = TeamWorkspace(root: resources, preferences: work.appendingPathComponent("room"), translate: { $0 }, managed: true)
        defer { session.shutdown() }
        if edit == "none" {
            for outcome in ["connected", "unavailable", "stop"] {
                let cold = TeamWorkspace(root: resources, preferences: work.appendingPathComponent(outcome), translate: { $0 }, managed: true)
                defer { cold.shutdown() }
                try cold.checkColdReconcile(r, outcome: outcome)
            }
        }
        session.finishFixture(r, scope: scope)
        let current = session.run!, conversation = current.conversation!
        precondition(current.attempts.count == 1 && current.attempts[0].id == attempt.id)
        if edit == "none" {
            precondition(current.attempts[0].state == "completed" && current.next == "Reviewer")
            precondition(conversation.queue.count == 1 && conversation.queue[0].kind == "review")
            precondition(conversation.queue[0].frozen == note.digest && conversation.queue[0].instruction.contains("fixture-1"))
        } else {
            precondition(conversation.queue.isEmpty)
            if edit == "staged" { precondition(conversation.issue == "verificationCopyChanged") }
            else { precondition(current.reason == "fileConflict") }
        }
    }
}
