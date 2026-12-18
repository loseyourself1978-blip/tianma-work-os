import AppKit
import UniformTypeIdentifiers
import WebKit

/// Owns the selected view. Each active room has its own journal, Codex client,
/// website views, cancellation state and timer inside TeamWorkspace.
final class TeamChatWorkspace: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  let web: WKWebView
  let resources: URL, preferences: URL, directory: URL
  private let page: URL, translate: (String) -> String
  var showTeam: (() -> Void)?
  var leftSelection: (@escaping (String, String, String) -> Void) -> Void = { done in
    done("Codex", "", "")
  }
  private var sessions: [String: TeamWorkspace] = [:]
  private var importedPreviews: Bool {
    FileManager.default.fileExists(
      atPath: directory.appendingPathComponent("include-previews").path)
  }
  private var records: [String: TeamRun] = [:], legacy: [String: TeamRun] = [:]
  private var selected = "", error = "", ready = false, shown = false, storageLock: Int32 = -1
  private var indexed = false, awaitingPresentation = false, importing = false
  private var processing = Set<String>(), opening = false
  private var lastPayload: Data?, refresh: DispatchWorkItem?, observer: NSObjectProtocol?
  private var previewWindow: NSWindow?
  // One explicit browser grant, held in memory for this chat and this send.
  // Reopening TWOS, a stop, a new task or a change of destination revokes it.
  private struct BrowserGrant {
    let room: String, message: String, folder: CodexDirectory
    let members: [TeamMember]
    var submitted: Bool
  }
  private var browserGrant: BrowserGrant?
  private var browserFocusObserver: NSObjectProtocol?
  private func resumeForegroundObservation() {
    guard let grant = browserGrant, grant.submitted, selected == grant.room,
          let session = sessions[selected], session.isForegroundRoom?() == true else { return }
    fulfillGrant(session)
  }
  private func fulfillGrant(_ s: TeamWorkspace) {
    guard let grant = browserGrant, let r = s.run, r.id == grant.room, let c = r.conversation else { return }
    let submitted = c.inputs.last?.id == grant.message
    let sameRoster = r.members.count == grant.members.count && zip(grant.members,r.members).allSatisfy { prior, current in
      var resolved = prior
      if prior.model.isEmpty && prior.service == "Codex" { resolved.model = current.model }
      return resolved == current
    }
    guard c.output == grant.folder, r.stopRequested != true, !c.stoppedByUser, sameRoster,
          submitted || (!grant.submitted && c.draft.key == grant.message)
    else { browserGrant = nil; return }
    guard submitted else { return }
    browserGrant?.submitted = true
    if r.pending == nil && ["stopped","completed","awaitingOwner","blocked"].contains(r.state) ||
       r.roomDisplayState == "reviewIdentityPending" { browserGrant = nil; return }
    guard r.state == "paused", r.reason == "decision", let v = c.revisions.last,
          v.verdict == "needs_evidence", v.needsBrowserEvidence, let review = v.reviewAttempt else { return }
    guard selected == r.id, let path = r.safariEvidencePage, v.deliveryManifest?.files.count == 1,
          c.inputs.last?.recipients.isEmpty == true,
          c.answers.contains(where: { $0.attemptID == review && $0.assignment.message == grant.message })
    else { browserGrant = nil; return }
    // Keep the one-shot grant if the review arrived while another app was
    // active. Consume it only in the selected room, after checking the same
    // message, review and page again. Duplicate focus notifications are inert.
    guard s.isForegroundRoom?() == true else { return }
    DispatchQueue.main.async { [weak self, weak s] in
      guard let self, let s, self.storageLock >= 0, self.sessions[grant.room] === s,
            s.isForegroundRoom?() == true, self.browserGrant?.room == grant.room,
            self.browserGrant?.message == grant.message, self.browserGrant?.submitted == true,
            let latest = s.run, latest.members == r.members,
            latest.conversation?.inputs.last?.id == grant.message, latest.conversation?.output == grant.folder,
            latest.conversation?.revisions.last?.reviewAttempt == review,
            latest.safariEvidencePage == path else { return }
      self.browserGrant = nil
      do {
        try s.collectSafariEvidence(revision: v.id, review: review, path: path,
                                    zh: c.language == "zh-CN" || (c.language == "auto" && self.translate("Back") != "Back"))
      } catch { self.error = (error as? TeamError)?.rawValue ?? "storage"; self.publish() }
    }
  }
  private let previewNavigation = TeamPreviewNavigation()
  init(root: URL, preferences: URL, translate: @escaping (String) -> String) {
    self.resources = root
    self.preferences = preferences
    self.translate = translate
    directory = preferences.appendingPathComponent("team-r2")
    page = root.appendingPathComponent("ai_team/index.html")
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    web = WKWebView(frame: .zero, configuration: config)
    super.init()
    do {
      try NativeWorkbench.safeDirectory(directory)
      let fd = open(
        directory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        0o600)
      guard fd >= 0 else { throw TeamError.storage }
      guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        throw TeamError.busy
      }
      storageLock = fd
      loadLibrary()

    } catch { self.error = (error as? TeamError)?.rawValue ?? "storage" }
    config.userContentController.add(self, name: "teamChat")
    web.navigationDelegate = self
    web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    browserFocusObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
    ) { [weak self] event in
      guard let self, let window = event.object as? NSWindow, self.web.window === window else { return }
      DispatchQueue.main.async { [weak self] in self?.resumeForegroundObservation() }
    }
    observer = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.shutdown() }
  }
  private var previewDirectories: [URL] {
    let support =
      preferences.lastPathComponent == "Tianma Work OS Preferences"
      ? preferences.deletingLastPathComponent()
      : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Application Support")
    return ["TWOS AI Team Acceptance", "TWOS AI Team R1 Preview"].map {
      support.appendingPathComponent($0 + "/team-r1")
    }
  }
  private static func index(_ directory: URL, rooms: Bool) -> ([String: TeamRun], Bool) {
    guard FileManager.default.fileExists(atPath: directory.path) else { return ([:], false) }
    guard let attrs = try? nativePathMetadata(directory.path), attrs.st_uid == getuid(),
      attrs.st_mode & S_IFMT == S_IFDIR,
      directory.resolvingSymlinksInPath().standardizedFileURL.path
        == directory.standardizedFileURL.path,
      let urls = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return ([:], true) }
    var runs: [String: TeamRun] = [:]
    var failed = false
    for url in urls {
      let id = rooms ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
      guard UUID(uuidString: id) != nil, rooms || url.pathExtension == "json" else { continue }
      if rooms {
        guard let info = try? nativePathMetadata(url.path), info.st_mode & S_IFMT == S_IFDIR,
          info.st_uid == getuid()
        else {
          failed = true
          continue
        }
      }
      do { runs[id] = try TeamWorkspace.readRecord(id, from: rooms ? url : directory) } catch {
        failed = true
      }
    }
    return (runs, failed)
  }
  private func loadLibrary() {
    let current = directory
    let old =
      [preferences.appendingPathComponent("team-r1")] + (importedPreviews ? previewDirectories : [])
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let (records, err) = Self.index(current, rooms: true)
      var legacy: [String: TeamRun] = [:]
      var failed = err
      for dir in old {
        let (found, err) = Self.index(dir, rooms: false)
        legacy.merge(found) { first, _ in first }
        failed = failed || err
      }
      let id = try? String(contentsOf: current.appendingPathComponent("selected"), encoding: .utf8)
      DispatchQueue.main.async {
        guard let self, self.storageLock >= 0 else { return }
        self.records = records
        self.legacy = legacy
        self.indexed = true
        if failed { self.error = "archiveError" }
        if let id, records[id] != nil || legacy[id] != nil { self.selected = id }
        if self.awaitingPresentation { self.present() } else { self.publish() }
      }
    }
  }
  private func importPreviews() {
    guard !importing else { return }
    importing = true
    let dirs = previewDirectories
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var runs: [String: TeamRun] = [:]
      var failed = false
      for dir in dirs {
        let (values, err) = Self.index(dir, rooms: false)
        runs.merge(values) { first, _ in first }
        failed = failed || err
      }
      DispatchQueue.main.async {
        guard let self, self.storageLock >= 0 else { return }
        self.importing = false
        self.legacy.merge(runs) { original, _ in original }
        if failed { self.error = "archiveError" }
        self.publish()
      }
    }
  }
  var codexClients: [NativeCodex] { sessions.values.flatMap { $0.memberClients } }
  var hasActiveCodexTurn: Bool { sessions.values.contains(where: { $0.hasActiveCodexTurn }) }
  func shutdown() {
    browserGrant = nil
    if let token = browserFocusObserver {
      NotificationCenter.default.removeObserver(token)
      browserFocusObserver = nil
    }
    refresh?.cancel()
    refresh = nil
    if let o = observer {
      NotificationCenter.default.removeObserver(o)
      observer = nil
    }
    for session in sessions.values {
      session.roomChanged = nil
      session.shutdown()
    }
    sessions = [:]
    web.configuration.userContentController.removeScriptMessageHandler(forName: "teamChat")
    if storageLock >= 0 {
      close(storageLock)
      storageLock = -1
    }
  }
  func present() {
    awaitingPresentation = true
    guard indexed else {
      publish()
      return
    }
    if !shown, storageLock >= 0 {
      shown = true
      if selected.isEmpty {
        newRoom()
      } else {
        do { try select(selected) } catch { self.error = "storage" }
      }
      // Restore dispatch ownership by room, without replaying queued/unknown turns.
      for id in records.keys.sorted()
      where ["running", "stopping"].contains(records[id]?.state ?? "") {
        do { _ = try session(id) } catch { self.error = "storage" }
      }
    }
    publish()
    DispatchQueue.main.async { [weak self] in self?.resumeForegroundObservation() }
  }
  private func session(_ id: String) throws -> TeamWorkspace {
    guard storageLock >= 0, UUID(uuidString: id) != nil else { throw TeamError.storage }
    if let s = sessions[id] { return s }
    let s = TeamWorkspace(
      root: resources, preferences: directory.appendingPathComponent(id), translate: translate,
      managed: true, initialRecord: records[id], browserProfileDirectory: preferences)
    s.isForegroundRoom = { [weak self, weak s] in
      guard let self, let s, self.sessions[id] === s, self.selected == id,
            NSApp.isActive, self.web.window?.isKeyWindow == true,
            self.web.window?.attachedSheet == nil, !self.web.isHiddenOrHasHiddenAncestor else { return false }
      return true
    }
    s.showRoom = { [weak self, weak s] in
      guard let self, let s, self.sessions[id] === s else { return }
      self.showTeam?()
      do { try self.select(id, inspectDraft: false) } catch { self.error = "storage"; self.publish() }
      self.web.window?.makeKeyAndOrderFront(nil)
    }
    s.otherRoomHomeDraftHash = { [weak self] marker, completedProvider in
      guard let self else { return nil }
      let matches = self.records.values.filter { room in
        room.id != id && room.attempts.contains { $0.web?.id == marker }
      }
      guard matches.count == 1, let source = matches.first,
        let stored = try? TeamWorkspace.readRecord(source.id, from: self.directory.appendingPathComponent(source.id))
      else { return nil }
      let attempts = stored.attempts.filter { $0.web?.id == marker }
      guard attempts.count == 1, let attempt = attempts.first, let web = attempt.web else { return nil }
      if let provider = completedProvider {
        guard web.provider == provider, web.resolvedURL != nil,
              web.state == "sent", attempt.state == "completed", stored.pending == nil,
              stored.conversation?.queue.isEmpty == true, stored.conversation?.held.isEmpty == true,
              !["running","stopping"].contains(stored.state),
              self.sessions[source.id]?.run?.pending == nil else { return nil }
      }
      if web.resolvedURL == nil {
        guard stored.state == "paused", stored.pending?.id == attempt.id else { return nil }
      } else {
        guard let raw = web.resolvedURL, let url = URL(string: raw),
          let home = URL(string: web.targetURL), NativeWorkbench.restorableURL(url, service: home) == url,
          TeamWorkspace.conversation(url, service: web.provider), attempt.finished != nil,
          attempt.turn?.isEmpty == false, let reply = attempt.replyText, !reply.isEmpty,
          web.result == reply, NativeCodex.digest(Data(reply.utf8)) == attempt.resultHash,
          stored.conversation?.answers.contains(where: { $0.attemptID == attempt.id }) == true
        else { return nil }
      }
      guard let wire = attempt.savedHomeDraft(in: stored.id) else { return nil }
      return NativeCodex.digest(Data(wire.utf8))
    }
    s.roomChanged = { [weak self, weak s] in
      guard let self, let s, let r = s.run, self.sessions[id] === s else { return }
      self.records[id] = r
      self.fulfillGrant(s)
      self.schedulePublish()
    }
    sessions[id] = s
    if let r = s.run { records[id] = r }
    return s
  }
  private func schedulePublish() {
    guard refresh == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      self?.refresh = nil
      self?.publish()
    }
    refresh = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
  }
  private func select(_ id: String, inspectDraft: Bool = true) throws {
    guard storageLock >= 0, records[id] != nil || legacy[id] != nil else { throw TeamError.storage }
    try Data(id.utf8).write(to: directory.appendingPathComponent("selected"), options: .atomic)
    if selected != id { sessions[selected]?.cancelBrowserEvidence() }
    if browserGrant?.room != id { browserGrant = nil }
    selected = id
    error = ""
    if records[id] != nil {
      let active = try session(id)
      if inspectDraft { active.inspectStoredDraftOnSelection() }
    } else if let old = legacy[id] {
      try makeRoom(id: id, service: "Codex", model: "", effort: "", old: old)
      return
    }
    publish()
  }
  private func makeRoom(
    id: String, service: String, model: String, effort: String, old: TeamRun? = nil
  ) throws {
    let s = try session(id)
    let dir = directory.appendingPathComponent(id)
    guard s.run == nil else { throw TeamError.busy }
    var info = stat()
    guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw TeamError.storage
    }
    let f = CodexDirectory(
      path: dir.path, device: UInt64(info.st_dev), inode: UInt64(info.st_ino), isolated: true)
    let requested = TeamMember.services.contains(service) ? service : "Codex"
    var members = [
      TeamMember(
        role: "Planner", product: requested, provider: TeamMember.providers[requested]!,
        model: model, displayName: "Ada", duties: ["Planner"],
        effort: requested == "Codex" ? effort : nil),
      TeamMember(
        role: "Builder", product: "Codex", provider: "OpenAI", model: "", displayName: "Kai",
        duties: ["Builder"]),
      TeamMember(
        role: "Reviewer", product: "Claude", provider: "Anthropic", model: "", displayName: "Ren",
        duties: ["Reviewer"]),
    ]
    var c = TeamConversation()
    if let old {
      members = old.members
      for i in members.indices {
        members[i].displayName =
          members[i].displayName ?? TeamConversation.displayName(members[i].role)
        members[i].duties = [members[i].role]
      }
      c.legacyID = old.id
      c.stoppedByUser = old.stopRequested == true || old.state == "stopped"
      // The original journal stays intact, including unconfirmed actions and Owner decisions.
      c.legacyContext = try TeamFiles.json([
        "goal": old.goal, "state": old.state, "ownerDecision": old.owner,
        "sharedMessages": try TeamFiles.json((old.messages ?? []).filter(\.share).map(\.text)),
        "lastPublicReply": old.attempts.last(where: { $0.state == "completed" })?.replyText ?? "",
        "lastFiles": try TeamFiles.json(old.versions.last?.files ?? [:]),
        "lastReview": old.versions.last?.review?.findings.en ?? "",
      ])
      if old.pending != nil {
        c.issue = "legacyUnconfirmed"
        c.stoppedByUser = true
      }
    }
    var r = TeamRun(
      id: id, created: old?.created ?? Date().timeIntervalSince1970, goal: old?.goal ?? "", csv: "",
      folder: f, members: members)
    r.conversation = c
    r.state = "draft"
    r.next = ""
    try s.setupRoom(r)
    records[id] = r
    try select(id)
  }
  private func newRoom() {
    guard !opening, storageLock >= 0 else { return }
    opening = true
    leftSelection { [weak self] service, model, effort in
      guard let self else { return }
      self.opening = false
      do {
        try self.makeRoom(id: UUID().uuidString, service: service, model: model, effort: effort)
      } catch { self.error = "storage" }
      self.publish()
    }
  }
  private func editable(_ id: String) throws -> TeamWorkspace {
    guard id == selected else { throw TeamError.wrongVersion }
    if records[id] == nil, let old = legacy[id] {
      try makeRoom(id: id, service: "Codex", model: "", effort: "", old: old)
    }
    return try session(id)
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    ready = true
    lastPayload = nil
    publish()
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    decisionHandler(
      action.targetFrame?.isMainFrame == true
        && action.request.url?.standardizedFileURL == page.standardizedFileURL ? .allow : .cancel)
  }
  private func archiveEntries(_ old: TeamRun?) -> [[String: Any]] {
    guard let old else { return [] }
    var rows: [[String: Any]] = [
      ["member": "Owner", "state": "goal", "text": old.goal, "time": old.created]
    ]
    rows += (old.messages ?? []).map {
      [
        "member": "Owner", "state": $0.share ? "sent" : "privateNote", "text": $0.text,
        "time": $0.time,
      ]
    }
    rows += old.attempts.map { a in
      [
        "member": old.members.first(where: { $0.role == a.role })?.displayName ?? a.role,
        "state": a.state, "text": a.replyText ?? "", "time": a.started,
      ]
    }
    return rows
  }
  func publish() {
    guard ready else { return }
    let all = legacy.merging(records) { _, new in new }
    let rooms = all.values.sorted { $0.created > $1.created }.map {
      ["id": $0.id, "title": $0.goal, "state": $0.roomDisplayState]
    }
    var data: [String: Any] = [
      "zh": translate("Back") != "Back", "id": selected, "rooms": rooms, "error": error,
      "writable": storageLock >= 0 && indexed,
    ]
    if let r = all[selected] {
      let c = r.conversation
      let workers = r.members.compactMap { r.participants?[$0.role] }
      let contributions = workers.flatMap { part in
        (part.conversation?.answers ?? []).filter { answer in part.attempts.contains { $0.id == answer.attemptID } }
      }
      let quotaID = sessions[selected]?.quotaLimitedBuildID
      let retryable = r.retryableLocalBuild(quotaFailureID: quotaID)
      let checkInvite = r.state == "paused" && r.reason == "decision" && r.pending == nil &&
        r.stopRequested != true && r.pendingDecision == nil
        ? c?.localVerificationJob(members: r.members, attempts: r.attempts, proposingGrant: true)?.checkGrant : nil
      let fileRevision = c?.publishedFiles ?? c?.revisions.last(where: { !$0.files.isEmpty })
      data["room"] =
        [
          "id": r.id, "goal": r.goal, "state": r.state, "reason": r.reason, "old": c == nil,
          "displayState": r.roomDisplayState, "reviewAttempt": c?.revisions.last?.reviewAttempt ?? "",
          "members": jsonObject(r.members), "draft": jsonObject(c?.draft ?? TeamDraft()),
          "language": c?.language ?? "auto", "inputs": jsonObject(c?.inputs ?? []),
          "answers": jsonObject((c?.answers ?? []) + contributions),
          "sharedRestart": r.unstartedSharedMessage ?? "",
          "participants": sessions[selected]?.participantProgress ?? [],
          "sharedExecution": TeamConversation.sharedExecution(r.members),
          "undelivered": jsonObject(c?.undelivered ?? []),
          "rosterChanges": jsonObject(c?.rosterChanges ?? []), "plans": jsonObject(c?.plans ?? []),
          "pending": r.pending?.id ?? "", "timedOutBuild": (r.timedOutBuild ?? retryable)?.id ?? "",
          "interruptedLocalBuild": r.state == "blocked" && retryable != nil, "quotaLimitedBuild": quotaID != nil,
          "completedBuild": r.timedOutBuild?.state == "completed",
          "interruptedVerification": retryable?.assignment?.kind == "verify",
          "queuedAfterInterruption": r.hasQueuedInputAfterInterruption,
          "unappliedReply": r.unappliedWebReply?.id ?? "",
          "unappliedLocalDelivery": r.unappliedLocalDelivery?.id ?? "",
          "planAwaitingContinuation": r.planAwaitingContinuation?.id ?? "",
          "supplementRevision": r.reviewAudience?.revision ?? "",
          "checkInvite": checkInvite.map { jsonObject($0) } ?? NSNull(),
          "safariPage": r.safariEvidencePage ?? "",
          "runningSite": r.needsRunningSite,
          "safariState": sessions[selected]?.safariState ?? "",
          "autoHTML": browserGrant?.room == r.id,
          "canArmHTML": c?.output != nil && r.pending == nil && c?.queue.isEmpty == true &&
            c?.held.isEmpty == true && c?.stoppedByUser == false && r.stopRequested != true &&
            !["running","stopping","paused","blocked"].contains(r.state),
          "needsBrowser": c?.revisions.last?.needsBrowserEvidence ?? false,
          "browserObserved": c?.revisions.last?.safariObservation != nil,
          "reviewNeedingFileEvidence": r.reviewNeedingFileEvidence?.id ?? "",
          "remainingLocalCheck": r.pending == nil && r.stopRequested != true && r.reason == "decision" && r.state == "paused" &&
            c?.localVerificationJob(members: r.members, attempts: r.attempts, includeIdentityPending: true) != nil ? c?.revisions.last?.reviewAttempt ?? "" : "",
          "attempts": (r.attempts + workers.flatMap(\.attempts)).map { a in
            [
              "id": a.id, "member": a.role, "snapshot": jsonObject(a.memberSnapshot),
              "state": a.state == "intent" && a.web?.state == "draft" && a.web?.mayHaveSent == false ? "retainedDraft" : a.state, "transport": a.transportState ?? "",
              "requested": a.memberSnapshot?.model ?? "", "actual": a.model ?? "",
              "text": a.replyText ?? "", "time": a.started, "message": a.assignment?.message ?? "",
              "kind": a.assignment?.kind ?? a.role, "deliveryIncomplete": a.deliveryIncomplete == true,
              "savedWebInstruction": a.hasSavedHomeInstruction(in: r.id),
              "activity": jsonObject(a.activity ?? []),
            ] as [String: Any]
          },
          "supplements": jsonObject(c?.supplements ?? []), "queue": jsonObject(c?.queue ?? []),
          "recovery": sessions[selected]?.roomRecovery ?? [:], "skippedCopies": c?.skippedCopies ?? [:],
          "allowLocalChecks": c?.allowLocalChecks == true,
          "issue": c?.issue ?? "", "stop": c?.stoppedByUser ?? false,
          "path": c?.output?.path ?? "", "files": c?.ownedFiles.keys.sorted() ?? [],
          "mismatch": c?.mismatchedRevision ?? "",
          "currentFiles": fileRevision?.deliveryManifest?.files.keys.sorted() ?? fileRevision?.files.keys.sorted() ?? [],
          "fileRevision": fileRevision?.id ?? "", "fileVerdict": fileRevision?.verdict ?? "",
          "originalPaths": fileRevision?.originalPaths ?? [:],
          "updated": fileRevision?.time ?? 0, "revision": c?.revisions.last?.id ?? "",
          "verdict": c?.revisions.last?.verdict ?? "",
          "accepted": c?.revisions.last?.acceptedAt != nil, "legacy": c?.legacyID ?? "",
          "historyRows": archiveEntries(c == nil ? r : c?.legacyID.flatMap { legacy[$0] }),
          "processing": processing.contains(selected),
          "catalog": sessions[selected]?.availableModels ?? [],
          "channelNotice": sessions[selected]?.roomNotice ?? "",
          "localDecisions": (sessions[selected]?.roomApprovalRequests ?? []) + (sessions[selected]?.workerApprovals ?? []),
        ] as [String: Any]
    }
    guard let bytes = try? JSONSerialization.data(withJSONObject: data, options: .sortedKeys),
      bytes != lastPayload
    else { return }
    lastPayload = bytes
    web.callAsyncJavaScript(
      "window.renderTeam(state)", arguments: ["state": data], in: nil, in: .page,
      completionHandler: nil)
  }
  private func jsonObject<T: Encodable>(_ object: T) -> Any {
    guard let d = try? TeamFiles.bytes(object),
      let value = try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed)
    else { return NSNull() }
    return value
  }
  func userContentController(
    _ controller: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard storageLock >= 0, indexed, message.webView === web, message.frameInfo.isMainFrame,
      message.frameInfo.request.url?.standardizedFileURL == page.standardizedFileURL,
      let args = message.body as? [String: Any], let action = args["action"] as? String
    else { return }
    do {
      if action == "new" {
        newRoom()
        return
      }
      if action == "import" {
        try Data().write(to: directory.appendingPathComponent("include-previews"), options: .atomic)
        importPreviews()
        publish()
        return
      }
      guard let id = args["id"] as? String, UUID(uuidString: id) != nil else {
        throw TeamError.wrongVersion
      }
      if action == "select" {
        try select(id)
        return
      }
      let host = try editable(id)
      let delegated: Set<String> = ["channel","adoptSelection","checkConnection","decideLocal","openAssignedConversation",
        "restoreDraft","sendRetained","continueInMemberWindow","useCheckedSelection","continueConnection",
        "rereadRoomReply","retryInvalidReply","continuePastSavedDraft","resumeUnsentHomeStep","resumeContribution"]
      let s = delegated.contains(action)
        ? host.recipientSession(member: args["member"] as? String, step: args["step"] as? String) : host
      error = ""
      switch action {
      case "htmlPermission":
        guard let r = s.run, selected == id, r.id == id, let c = r.conversation,
              let enabled = args["enabled"] as? Bool else { throw TeamError.invalidInput }
        if enabled {
          guard browserGrant == nil, let folder = c.output, c.queue.isEmpty, c.held.isEmpty,
                !c.stoppedByUser, r.stopRequested != true, r.pending == nil,
                !["running","stopping","paused","blocked"].contains(r.state),
                args["key"] as? String == c.draft.key, folder.path == args["path"] as? String
          else { throw TeamError.wrongVersion }
          browserGrant = BrowserGrant(room: r.id, message: c.draft.key, folder: folder, members: r.members, submitted: false)
        } else { browserGrant = nil }
      case "draft", "send", "sendReviewEvidence":
        let submit = action != "draft"
        guard let key = args["key"] as? String, UUID(uuidString: key) != nil,
          let body = args["text"] as? String,
          body.utf8.count <= 32000, let recipients = args["recipients"] as? [String]
        else { throw TeamError.invalidInput }
        try s.changeRoom { r in
          guard var c = r.conversation else { throw TeamError.storage }
          if let prior = c.inputs.first(where: { $0.id == key }) {
            if submit,
              (prior.reviewAudience != nil) != (action == "sendReviewEvidence") || prior.text != body.trimmingCharacters(in: .whitespacesAndNewlines)
                || prior.recipients != recipients
            {
              throw TeamError.wrongVersion
            }
            return
          }
          guard c.draft.key == key else { throw TeamError.wrongVersion }
          c.draft.text = body
          c.draft.recipients = recipients
          if submit {
            guard !processing.contains(id) else { throw TeamError.busy }
            let waitingForConnection = !s.roomRecovery.isEmpty
            if waitingForConnection, let queued = c.queue.last,
               let original = c.inputs.first(where: { $0.id == queued.message }),
               original.text == body.trimmingCharacters(in: .whitespacesAndNewlines),
               original.recipients == recipients, original.attachments == c.draft.attachments,
               original.language == c.language, original.members == r.members {
              c.draft = TeamDraft(); r.conversation = c
              error = "alreadyQueued"; return
            }
            let scoped = action == "sendReviewEvidence"
            let audience = scoped ? r.reviewAudience : nil
            if scoped {
              guard let audience, audience.revision == args["revision"] as? String,
                    !waitingForConnection else { throw TeamError.wrongVersion }
            }
            try c.submit(c.draft, members: r.members, language: c.language, reviewAudience: audience)
            if r.goal.isEmpty {
              r.goal = String(
                (body.isEmpty ? c.inputs.last?.attachments.first?.name ?? "" : body).prefix(100))
            }
            r.conversation = c
            if r.pending == nil && r.state != "stopping" && !waitingForConnection {
              r.stopRequested = false
              r.selectNextChatStep()
            }
          } else {
            r.conversation = c
          }
        }
        if submit {
          s.startRoomTimer()
          if action == "send" { try s.steerIfBound(key) }
        }
      case "language":
        guard let x = args["language"] as? String, ["auto", "zh-CN", "en"].contains(x) else {
          throw TeamError.invalidInput
        }
        try s.changeRoom { $0.conversation?.language = x }
      case "roster":
        let members = try JSONDecoder().decode(
          [TeamMember].self,
          from: JSONSerialization.data(withJSONObject: args["members"] ?? NSNull()))
        try s.changeRoom { try $0.updateChatRoster(members) }
        if s.run?.state == "running" { s.startRoomTimer() }
      case "adoptSelection": if let m = args["member"] as? String { s.adoptWebSelection(m) }
      case "decideLocal": try s.decideRoomRequest(args)
      case "channel": if let m = args["member"] as? String { s.openMember(m) }
      case "directory": selectFolder(for: s)
      case "attach": chooseFiles(for: s)
      case "upload":
        guard args["key"] as? String == s.run?.conversation?.draft.key else {
          throw TeamError.wrongVersion
        }
        guard let parts = args["files"] as? [[String: String]], parts.count <= 8 else {
          throw TeamError.invalidInput
        }
        let rows = try parts.map { item -> (String, Data) in
          guard let name = item["name"], let b = item["bytes"], b.count <= 11_000_000,
            let bytes = Data(base64Encoded: b)
          else { throw TeamError.attachmentUnsupported }
          return (name, bytes)
        }
        try importAttachments(rows, session: s)
      case "detach":
        guard args["key"] as? String == s.run?.conversation?.draft.key else {
          throw TeamError.wrongVersion
        }
        guard let attachment = args["attachment"] as? String else { throw TeamError.invalidInput }
        guard
          let ref = s.run?.conversation?.draft.attachments.first(where: { $0.id == attachment }),
          UUID(uuidString: attachment) != nil
        else { throw TeamError.wrongVersion }
        try s.changeRoom {
          $0.conversation?.draft.attachments.removeAll(where: { $0.id == attachment })
        }
        if s.run?.conversation?.inputs.contains(where: { $0.attachments.contains(ref) }) == false {
          let url = directory.appendingPathComponent(id + "/attachments/" + attachment)
          if let bytes = try? WebTransferFile.read(url), NativeCodex.digest(bytes) == ref.hash {
            try FileManager.default.removeItem(at: url)
          }
        }
      case "rereadRoomReply": try s.rereadRoomReply(args["step"] as? String ?? "")
      case "retryInvalidReply": try s.retryInvalidReply(args["step"] as? String ?? "")
      case "confirmStoppedPlan":
        try s.changeRoom { try $0.confirmStoppedPlan(args["step"] as? String ?? "") }
        s.startRoomTimer()
      case "allowBuildAssignment":
        try s.changeRoom { r in
          guard var c = r.conversation, let step = c.queue.first, step.id == args["step"] as? String,
                r.state == "paused", r.reason == "decision", c.issue == "localBuildPermission",
                r.pending == nil, r.stopRequested != true, !c.stoppedByUser,
                c.needsBuildPermission(step, members: r.members) else { throw TeamError.wrongVersion }
          c.permittedBuildRound = step.round; r.conversation = c; r.selectNextChatStep()
        }
        s.startRoomTimer()
      case "localChecks":
        guard let enabled = args["enabled"] as? Bool else { throw TeamError.invalidInput }
        try s.changeRoom { r in
          guard var c = r.conversation, c.allowLocalChecks != enabled else { return }
          c.allowLocalChecks = enabled
          if !enabled { c.permittedBuildRound = nil }
          if !enabled, c.queue.contains(where: { $0.kind == "verify" }) {
            c.queue.removeAll(where: { $0.kind == "verify" })
            c.issue = "localChecksUnavailable"
            r.conversation = c
            r.selectNextChatStep()
            return
          }
          if c.queue.first?.kind == "build", r.pending == nil, !c.stoppedByUser,
             r.stopRequested != true, r.state == "running" || c.issue == "localBuildPermission" {
            r.conversation = c
            r.selectNextChatStep()
            return
          }
          if enabled, r.state == "paused", r.reason == "decision", r.stopRequested != true, r.pending == nil,
             let step = c.localVerificationJob(members: r.members, attempts: r.attempts) {
            c.issue = nil; c.queue.append(step); r.conversation = c; r.selectNextChatStep()
          } else { r.conversation = c }
        }
        if s.run?.state == "running" { s.startRoomTimer() }
      case "grantEvidenceCheck":
        guard let raw = args["grant"] as? [String: Any] else { throw TeamError.wrongVersion }
        let grant = try JSONDecoder().decode(TeamCheckGrant.self, from: JSONSerialization.data(withJSONObject: raw))
        try s.changeRoom { r in
          guard r.state == "paused", r.reason == "decision", r.pending == nil, r.pendingDecision == nil,
                r.stopRequested != true, var c = r.conversation,
                let job = c.localVerificationJob(members: r.members, attempts: r.attempts, proposingGrant: true),
                job.checkGrant == grant, c.permitsLocalCommands(job, members: r.members)
          else { throw TeamError.wrongVersion }
          c.queue.append(job); c.issue = nil; r.conversation = c; r.selectNextChatStep()
        }
        s.startRoomTimer()
      case "cancelBrowserEvidence":
        s.cancelBrowserEvidence()
      case "observeSite":
        guard selected == id, let window = web.window, window.isKeyWindow,
              let revision = args["revision"] as? String, let review = args["step"] as? String
        else { throw TeamError.wrongVersion }
        try s.requestSiteEvidence(revision: revision, review: review, window: window,
                                  zh: translate("Back") != "Back")
      case "collectSafariEvidence":
        if browserGrant?.room == id { browserGrant = nil }
        try s.collectSafariEvidence(revision: args["revision"] as? String ?? "",
                                    review: args["step"] as? String ?? "",
                                    path: args["path"] as? String ?? "", zh: translate("Back") != "Back")
      case "verifyRemainingEvidence":
        try s.changeRoom { r in
          guard r.pending == nil, r.stopRequested != true, r.state == "paused", r.reason == "decision",
                var c = r.conversation, let receipt = args["step"] as? String,
                c.revisions.last?.reviewAttempt == receipt,
                let step = c.localVerificationJob(members: r.members, attempts: r.attempts, includeIdentityPending: true) else { throw TeamError.wrongVersion }
          c.queue.append(step); c.issue = nil; r.conversation = c; r.selectNextChatStep()
        }
        s.startRoomTimer()
      case "recheckDeliveredFiles": try s.recheckDeliveredFiles(args["step"] as? String ?? "")
      case "recoverCompletedBuild": try s.recoverCompletedBuild(args["step"] as? String ?? "")
      case "retryTimedOutBuild": try s.retryInterruptedBuild(args["step"] as? String ?? "")
      case "startSharedInstead":
        guard let old = args["step"] as? String, host.run?.unstartedSharedMessage == old else { throw TeamError.wrongVersion }
        try host.changeRoom { try $0.startSharedInstead(of:old) }
        host.startRoomTimer()
      case "resumeContribution":
        guard s !== host, host.run?.state == "running", let child = s.run, child.state == "paused",
              child.stopRequested != true, let step = args["step"] as? String,
              step == (child.pending?.id ?? child.conversation?.queue.first?.id) else { throw TeamError.wrongVersion }
        try s.resumeRoom()
      case "stop": s.stopRoom()
      case "resumeUnsentHomeStep": try s.resumeUnsentHomeStep(args["step"] as? String ?? "")
      case "continuePastSavedDraft": try s.continuePastSavedDraft(step: args["step"] as? String ?? "")
      case "previewSavedInstruction":
        guard let r = s.run, let attempt = r.attempts.first(where: { $0.id == args["step"] as? String }),
          let text = attempt.savedHomeDraft(in:r.id) else { throw TeamError.wrongVersion }
        showPreview(name: translate("Back") == "Back" ? "Original website instruction" : "原网页指令", text:text, image:nil)
      case "checkConnection": try s.checkRoomConnection(step: args["step"] as? String ?? "", openSentConversation: true)
      case "leaveUnconfirmedPlanning": try s.leaveUnconfirmedPlanning(step: args["step"] as? String ?? "", nextID: args["next"] as? String ?? "")
      case "restoreDraft": try s.restoreEmptyDraft(args["step"] as? String ?? "")
      case "sendRetained": try s.retryRetainedDraft(args["step"] as? String ?? "")
      case "continueInMemberWindow": try s.continueDraftInMemberWindow(args["step"] as? String ?? "")
      case "openAssignedConversation": try s.openAssignedConversation(step: args["step"] as? String ?? "")
      case "useCheckedSelection":
        try s.useCheckedSelection(step: args["step"] as? String ?? "", observed: args["observed"] as? String ?? "")
      case "continueConnection":
        try s.continueRoomConnection(step: args["step"] as? String ?? "", skipCopies: args["skipCopies"] as? Bool == true)
      case "reconcile":
        if let step = s.roomRecovery["step"] as? String { try s.checkRoomConnection(step: step) }
        else { try s.resumeRoom() }
      case "file", "openFolder", "attachment": try fileAction(args, session: s)
      case "accept":
        guard let r = s.run, r.pending == nil, r.state == "awaitingOwner",
          let v = r.conversation?.revisions.last,
          v.id == args["version"] as? String, v.verdict == "approve"
        else { throw TeamError.wrongVersion }
        try s.validateForAcceptance(v)
        try s.changeRoom { run in
          guard var c = run.conversation, let last = c.revisions.indices.last else {
            throw TeamError.wrongVersion
          }
          c.revisions[last].acceptedAt = Date().timeIntervalSince1970
          run.conversation = c
          run.state = "accepted"
        }
      default: return
      }
    } catch { self.error = (error as? TeamError)?.rawValue ?? "storage" }
    publish()
  }
}

extension TeamChatWorkspace {
  private final class CurrentFolderAction: NSObject {
    weak var panel: NSOpenPanel?
    var chosen: URL?
    @objc func chooseCurrent() {
      guard let panel, let directory = panel.directoryURL, directory.isFileURL else { return }
      chosen = directory
      panel.cancel(nil)
    }
  }

  private func selectFolder(for session: TeamWorkspace) {
    guard let window = web.window, let id = session.run?.id else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    let en = translate("Back") == "Back"
    panel.allowsMultipleSelection = false
    if let output = session.run?.conversation?.output,
       (try? NativeCodex.inspectDirectory(output.path, isolated: output.isolated)) == output {
      panel.directoryURL = URL(fileURLWithPath: output.path, isDirectory: true)
    } else {
      panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }
    panel.prompt = en ? "Use selected folder" : "使用所选目录"
    panel.message = en ? "Select a folder, or open it and choose Use current folder. Existing files are preserved."
                       : "可以选中目录，也可以进入目录后点「使用当前目录」。已有文件会保留。"
    let current = CurrentFolderAction()
    current.panel = panel
    let useCurrent = NSButton(title: en ? "Use current folder" : "使用当前目录",
                              target: current, action: #selector(CurrentFolderAction.chooseCurrent))
    useCurrent.sizeToFit()
    panel.accessoryView = useCurrent
    panel.isAccessoryViewDisclosed = true
    panel.beginSheetModal(for: window) { [weak self, weak session, current] response in
      guard let url = current.chosen ?? (response == .OK ? panel.url : nil), let self, let session,
            self.selected == id, self.sessions[id] === session, let c = session.run?.conversation
      else { return }
      do {
        let folder = try NativeCodex.inspectDirectory(url.path, isolated: false)
        if folder != c.output, let revision = c.revisions.last(where: { !$0.files.isEmpty }) {
          let previous = c.earlierOutputs?.last { $0.folder == folder }
          let paths = Set(revision.files.keys).union(revision.deliveryManifest?.files.keys.map { $0 } ?? [])
          let conflicts = try paths.sorted().filter {
            try TeamArtifacts.conflicts($0, in: folder, previous: previous?.files[$0])
          }
          if !conflicts.isEmpty {
            let alert = NSAlert()
            alert.messageText = en ? "Existing files would conflict" : "所选目录有同名文件"
            alert.informativeText = ([folder.path] + conflicts.prefix(8) +
              [en ? "The current delivery folder is still selected. Choose another folder or create a subfolder."
                  : "仍使用原交付目录。请选择其他目录，也可在此目录内新建子目录。"]).joined(separator: "\n")
            alert.addButton(withTitle: en ? "Choose another folder" : "重新选择目录")
            alert.addButton(withTitle: en ? "Cancel" : "取消")
            alert.beginSheetModal(for: window) { result in
              if result == .alertFirstButtonReturn, self.selected == id { self.selectFolder(for: session) }
            }
            return
          }
        }
        try session.changeRoom { r in
          guard var c = r.conversation else { throw TeamError.storage }
          c.selectOutput(folder)
          r.conversation = c
        }
        try session.publishRoomFiles()
        if ["outputNeeded", "fileConflict", "changedDirectory"].contains(session.run?.reason ?? ""),
          session.run?.stopRequested != true
        {
          try session.resumeRoom()
        }
      } catch { self.error = (error as? TeamError)?.rawValue ?? "changedDirectory" }
      self.publish()
    }
  }

  private func chooseFiles(for session: TeamWorkspace) {
    guard let window = web.window, let key = session.run?.conversation?.draft.key else { return }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.allowedContentTypes = CodexAttachmentParser.extensions.compactMap {
      UTType(filenameExtension: $0)
    }
    panel.beginSheetModal(for: window) { [weak self, weak session] response in
      guard response == .OK, let self, let session else { return }
      let urls = panel.urls
      self.enqueueAttachments(session: session, key: key) {
        guard urls.count <= 8 else { throw CodexAttachmentFailure.tooLarge }
        var total = 0
        return try urls.map { url in
          let bytes = try WebTransferFile.read(url)
          total += bytes.count
          guard total <= 12_000_000 else { throw CodexAttachmentFailure.tooLarge }
          return (url.lastPathComponent, bytes)
        }
      }
    }
  }
  private func importAttachments(_ rows: [(String, Data)], session: TeamWorkspace) throws {
    guard let key = session.run?.conversation?.draft.key else { throw TeamError.storage }
    enqueueAttachments(session: session, key: key) { rows }
  }

  private func enqueueAttachments(
    session: TeamWorkspace, key: String, load: @escaping () throws -> [(String, Data)]
  ) {
    guard let room = session.run?.id else { return }
    guard !processing.contains(room) else {
      error = "busy"
      publish()
      return
    }
    let root = directory.appendingPathComponent(room).appendingPathComponent("attachments")
    let work = DispatchQueue.global(qos: .userInitiated)
    processing.insert(room)
    publish()
    work.async {
      var created: [URL] = []
      do {
        try NativeWorkbench.safeDirectory(root)
        var bytesRead = 0
        var refs: [TeamAttachmentRef] = []
        for (name, bytes) in try load() {
          guard !name.isEmpty, name.count <= 255, !(name as NSString).isAbsolutePath,
            (name as NSString).lastPathComponent == name, !name.contains("\\"),
            name.rangeOfCharacter(from: .controlCharacters) == nil
          else { throw CodexAttachmentFailure.malformed }
          bytesRead += bytes.count
          guard bytesRead <= 12_000_000 else { throw CodexAttachmentFailure.tooLarge }
          let a = try CodexAttachmentParser.parse(name: name, bytes: bytes, scratch: root)
          let id = UUID().uuidString
          let file = root.appendingPathComponent(id)
          try bytes.write(to: file, options: .withoutOverwriting)
          created.append(file)
          refs.append(
            TeamAttachmentRef(
              id: id, name: name, mime: a.mime, hash: a.sourceHash, size: bytes.count,
              text: a.mime.hasPrefix("image/") ? nil : String(decoding: a.bytes, as: UTF8.self)))
        }
        DispatchQueue.main.async {
          defer {
            self.processing.remove(room)
            self.publish()
          }
          do {
            try session.changeRoom { r in
              guard var c = r.conversation, c.draft.key == key else { throw TeamError.wrongVersion }
              let items = c.draft.attachments + refs
              guard items.count <= 8, items.reduce(0, { $0 + $1.size }) <= 12_000_000 else {
                throw CodexAttachmentFailure.tooLarge
              }
              c.draft.attachments = items
              r.conversation = c
            }
          } catch {
            // A persist failure can leave the renamed journal visible. Keep blobs it might reference.
            if (error as? TeamError) != .storage {
              for f in created { try? FileManager.default.removeItem(at: f) }
            }
            self.error =
              (error as? CodexAttachmentFailure)?.rawValue ?? (error as? TeamError)?.rawValue
              ?? "storage"
          }
        }
      } catch {
        for f in created { try? FileManager.default.removeItem(at: f) }
        DispatchQueue.main.async {
          self.processing.remove(room)
          self.error = (error as? CodexAttachmentFailure)?.rawValue ?? "attachmentUnsupported"
          self.publish()
        }
      }
    }
  }
  private func fileAction(_ args: [String: Any], session: TeamWorkspace) throws {
    guard let r = session.run, let c = r.conversation else { throw TeamError.storage }
    if args["action"] as? String == "attachment" {
      guard let id = args["attachment"] as? String, UUID(uuidString: id) != nil,
        let f = (c.draft.attachments + c.inputs.flatMap(\.attachments)).first(where: { $0.id == id }
        )
      else { throw TeamError.wrongVersion }
      let data = try WebTransferFile.read(
        directory.appendingPathComponent(r.id + "/attachments/" + id))
      guard NativeCodex.digest(data) == f.hash else { throw TeamError.wrongVersion }
      showPreview(
        name: f.name, text: f.text, image: f.mime.hasPrefix("image/") ? NSImage(data: data) : nil)
      return
    }
    guard let folder = c.output,
      try NativeCodex.inspectDirectory(folder.path, isolated: folder.isolated) == folder
    else { throw TeamError.changedDirectory }
    if args["action"] as? String == "openFolder" {
      guard NSWorkspace.shared.open(URL(fileURLWithPath: folder.path)) else {
        throw TeamError.changedDirectory
      }
      return
    }
    guard let name = args["path"] as? String, let owner = c.ownedFiles[name] else {
      throw TeamError.wrongVersion
    }
    let u = try TeamArtifacts.visible(name, owner: owner, in: folder)
    switch args["mode"] as? String {
    case "reveal": NSWorkspace.shared.activateFileViewerSelecting([u])
    case "open":
      // A model-generated executable or application must never be launched by the artifact button.
      if ["html", "htm", "md", "txt", "csv", "tsv", "json", "pdf", "png", "jpg", "jpeg", "xlsx"].contains(
        u.pathExtension.lowercased())
      {
        guard NSWorkspace.shared.open(u) else { throw TeamError.unavailable }
      } else {
        NSWorkspace.shared.open(
          [u], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
          configuration: NSWorkspace.OpenConfiguration()
        ) { [weak self] _, err in
          if err != nil {
            DispatchQueue.main.async {
              self?.error = "unavailable"
              self?.publish()
            }
          }
        }
      }
    case "preview":
      let bytes = try TeamArtifacts.verifiedContents(name, owner: owner, in: folder)
      if TeamArtifacts.workbook(name) {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file)
        let tip = translate("Back") == "Back" ? "Excel workbook · Use Open to view the tables." : "Excel 工作簿 · 请点击「打开」查看表格内容。"
        showPreview(name:name, text:tip + "\n" + size + "\nSHA-256 " + owner.hash, image:nil)
        return
      }
      let body = String(decoding: bytes, as: UTF8.self)
      if ["html", "htm"].contains(u.pathExtension.lowercased()) {
        showHTMLPreview(name: name, body: body)
      } else {
        showPreview(name: name, text: body, image: nil)
      }
    default: throw TeamError.invalidInput
    }
  }
  private func showHTMLPreview(name: String, body: String) {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = false
    let view = WKWebView(frame: .zero, configuration: config)
    // Render only the verified bytes. No connector, task bridge, network or script access.
    let policy =
      "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'; frame-src 'none'\">"
    view.navigationDelegate = previewNavigation
    view.loadHTMLString(policy + body, baseURL: nil)
    showPreview(name: name, text: "", image: nil)
    previewWindow?.contentView = view
  }
  private func showPreview(name: String, text: String?, image: NSImage?) {
    let window =
      previewWindow
      ?? NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = name
    if let image {
      let view = NSImageView()
      view.image = image
      view.imageScaling = .scaleProportionallyUpOrDown
      window.contentView = view
    } else {
      let scroll = NSScrollView()
      scroll.hasVerticalScroller = true
      let body = NSTextView()
      body.isEditable = false
      body.isRichText = false
      body.string = text ?? ""
      body.textContainerInset = NSSize(width: 16, height: 14)
      body.autoresizingMask = [.width]
      scroll.documentView = body
      window.contentView = scroll
    }
    if previewWindow == nil { window.center() }
    previewWindow = window
    window.makeKeyAndOrderFront(nil)
  }
}

private final class TeamPreviewNavigation: NSObject, WKNavigationDelegate {
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    decisionHandler(
      action.targetFrame?.isMainFrame == true && action.navigationType == .other
        && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
  }
}
