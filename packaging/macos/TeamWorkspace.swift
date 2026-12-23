import AppKit
import UniformTypeIdentifiers
import ApplicationServices
import WebKit

// A dedicated local view owns the team's sessions. The two ordinary panes keep
// their views, drafts and permissions while the owner changes views.
final class TeamWorkspace: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  let managed: Bool
  private weak var contributionHost: TeamWorkspace?
  private var contributorID: String?
  private var workers = [String: TeamWorkspace]()
  var memberClients: [NativeCodex] { [codex] + workers.values.map(\.codex) }
  func recipientSession(member: String?, step: String?) -> TeamWorkspace {
    if let member, let worker = workers[member] { return worker }
    if let step, !step.isEmpty, let worker = workers.values.first(where: {
      $0.run?.pending?.id == step || $0.run?.conversation?.queue.first?.id == step ||
      $0.run?.attempts.last?.id == step
    }) { return worker }
    return self
  }
  var participantProgress: [[String: Any]] {
    guard let current = run, let parts = current.participants else { return [] }
    return current.members.compactMap { m -> [String:Any]? in
      guard let p = parts[m.role] else { return nil }
      return ["member":m.role, "state":p.state, "reason":p.reason,
        "attempt":p.pending?.id ?? p.conversation?.queue.first?.id ?? p.attempts.last?.id ?? "",
        "notice":workers[m.role]?.roomNotice ?? "", "recovery":workers[m.role]?.roomRecovery ?? [:],
        "unapplied":p.unappliedWebReply?.id ?? "", "retryLocal":p.retryableContribution?.id ?? ""]
    }
  }
  var workerApprovals: [[String:Any]] { workers.values.flatMap(\.roomApprovalRequests) }
  var roomChanged: (() -> Void)?
  var showRoom: (() -> Void)?
  var isForegroundRoom: (() -> Bool)?
  var otherRoomHomeDraftHash: ((String, String?) -> String?)?
  private var releasedHomeCopyForStep: String?
  private var savedDraftMarker: String?
  private var releasingSavedDraft = false
  let web: WKWebView
  private let root: URL, directory: URL, page: URL
  private let translate: (String) -> String
  let codex: NativeCodex
  private let preferences: URL
  private let browserProfileDirectory: URL?
  private var channels: [String: NativeWorkbench] = [:]
  private var models: [String: String] = [:], inspecting = Set<String>()
  private var selectedServices = ["Planner": "Codex", "Builder": "Codex", "Reviewer": "Claude"]
  private var viewed: TeamRun?, history: [String: [String: Any]] = [:]
  private var archiveIssues = 0, loadingHistory = false
  private var savedDraft: [String: String] = [:]
  private var draftSave: DispatchWorkItem?
  private let earlierDirectories: [URL]
  private func memberService(_ role: String) -> String {
    run?.members.first(where: { $0.role == role })?.service ?? selectedServices[role] ?? "Codex"
  }
  // Read outstanding pre-upgrade sends and drafts in the store that owns them.
  // New member views share the paired pane's authentication, but have room-local navigation.
  private func legacyChannel(_ role: String, _ service: String) -> Bool {
    guard browserProfileDirectory != nil, let r = run else { return false }
    guard let attempt = r.pending, attempt.role == role, let w = attempt.web,
          w.provider == service, w.sharedBrowserProfile != true,
          let home = TeamMember.homes[service].flatMap(URL.init(string:)) else { return false }
    return FileManager.default.fileExists(atPath: preferences.appendingPathComponent(NativeWorkbench.browserProfileName(home)).path)
  }
  private func channelKey(_ role: String, _ service: String) -> String {
    role + "-" + service + (legacyChannel(role, service) ? "-legacy" : "")
  }
  private func channel(_ role: String, _ service: String) -> NativeWorkbench {
    let key = channelKey(role, service)
    if let w = channels[key] { return w }
    let w = NativeWorkbench(
      preferences: preferences, translate: translate, openProjects: {},
      serviceHome: URL(string: TeamMember.homes[service]!)!,
      locationKey: role == "Reviewer" && service == "Claude" ? "team-review-location.json" : "team-" + role + "-" + service + ".json",
      handoffResources: root, browserProfileDirectory: legacyChannel(role, service) ? nil : browserProfileDirectory)
    channels[key] = w
    return w
  }
  private func prepareChannel(_ role: String, _ service: String, fresh: Bool = false) {
    guard let home = TeamMember.homes[service] else { return }
    let w = channel(role, service)
    if fresh || (w.web.url == nil && !w.web.isLoading) {
      let pending = run?.pending.flatMap { attempt -> URL? in
        guard attempt.role == role, let receipt = attempt.web, receipt.provider == service else { return nil }
        return receiptDestination(receipt, home: w.serviceHome)
      }
      let bound = managed && !fresh ? pending ?? lastRoomConversation(role: role, service: service, home: w.serviceHome) : nil
      w.start(embedded: true, navigateTo: bound ?? URL(string: home))
    }
    inspectModel(role, service)
  }
  private var codexWindow: NSWindow?
  private var timer: Timer?, lock: Int32 = -1
  private(set) var run: TeamRun?
  private var proposed: TeamRun?, selectedFolder: CodexDirectory?
  private var notice = "", checking = false, picker = false
  private var creating: String?, pollCount = 0, storageOK = true, loaded = false
  private var receiptAttempt: String?
  private var commandReceipts: [String: (revision: UInt64, text: String)] = [:]
  private var usageAttempt: String?, usageFirstCheck: Date?, usageGeneration: Int?
  private var evidenceCheck: UUID?
  private var awaitingSelection: (member: String, since: Date)?
  private var lastWebsiteWait: String?
  private var checkedMember: TeamMember?
  private var checkedSelection = ""
  private var recoveryProbe: UUID?, recoveryState = "", recoveryStep = "", recoveryChecked: Double = 0
  private var draftInspectionID: UUID?
  private var draftPreparationID: UUID?
  private var safariVisit: UUID?
  private(set) var safariState = ""
  // Only this running dispatch can continue a proven pre-click failure.
  // No permission to submit persists across launches or a user stop.
  private var repairingDraft: String?
  private var lastDraftRepair: String?
  private var inspectedStoredDraft: String?
  private static let draftPreparationGrace: TimeInterval = 45
  private var observingWeb: String?
  private var reconnectingLocalAttempt: String?
  private var incompleteReply: (attempt: String, text: String, lastChange: Date)?
  private var lastPayload: Data?
  private var observationDeadline: Date?, terminationObserver: NSObjectProtocol?

  init(root: URL, preferences: URL, translate: @escaping (String) -> String, managed: Bool = false, initialRecord:TeamRun?=nil, browserProfileDirectory: URL? = nil) {
    self.managed = managed
    self.browserProfileDirectory = browserProfileDirectory
    self.preferences = preferences
    self.root = root
    self.translate = translate
    directory = managed ? preferences : preferences.appendingPathComponent("team-r1")
    let productProfile = preferences.lastPathComponent == "Tianma Work OS Preferences"
    let support = productProfile ? preferences.deletingLastPathComponent()
      : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    // Newest snapshot first when the same chat was imported through both previews.
    let names = productProfile ? ["TWOS AI Team Acceptance", "TWOS AI Team R1 Preview"]
      : ["TWOS AI Team R1 Preview"]
    let current = preferences.standardizedFileURL.path
    earlierDirectories = names.map { support.appendingPathComponent($0) }
      .filter { $0.standardizedFileURL.path != current }
      .map { $0.appendingPathComponent("team-r1") }
      .filter { FileManager.default.fileExists(atPath: $0.path) }
    page = root.appendingPathComponent("ai_team/legacy.html")
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    web = WKWebView(frame: .zero, configuration: config)
    codex = NativeCodex(
      resources: root, preferences: directory.appendingPathComponent("codex"), translate: translate)
    super.init()
    codex.teamSession = true
    codex.stopTeamTurn = { [weak self] thread, turn in
      guard let self, self.storageOK, let a = self.run?.pending, a.thread == thread,
            let client = a.clientID ?? a.turn, client == self.codex.activeSubmission,
            self.codex.turnID == turn else { return }
      self.stop()
      self.publish()
    }
    if managed {
      codex.allowsNetworkRequest = { [weak self] thread, submission in
        guard let self, self.storageOK, let r = self.run, r.state == "running",
              r.stopRequested != true, let c = r.conversation, !c.stoppedByUser,
              let pending = r.pending, pending.thread == thread, pending.clientID == submission,
              let step = pending.assignment else { return false }
        return c.permitsLocalCommands(step, members: r.members)
      }
    }
    web.navigationDelegate = self
    config.userContentController.add(self, name: "team")
    do {
      try NativeWorkbench.safeDirectory(directory)
      lock = open(
        directory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,
        0o600)
      guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw TeamError.busy }
      let draftURL = directory.appendingPathComponent("setup-draft.json")
      if let data = try? Data(contentsOf: draftURL),
        let d = try? JSONDecoder().decode([String: String].self, from: data)
      {
        savedDraft = d
        for role in TeamMember.roles {
          if let service = d[role + "Service"], TeamMember.services.contains(service) {
            selectedServices[role] = service
          }
        }
      }
      if !managed {loadHistory(from: [directory], importing: false)}
      let head = directory.appendingPathComponent("current")
      if FileManager.default.fileExists(atPath: head.path) {
        let id = try String(contentsOf: head, encoding: .utf8)
        guard UUID(uuidString: id) != nil else { throw TeamError.storage }
        if managed,let initialRecord,initialRecord.id==id {run=initialRecord} else {run = try readRun(id)}
        guard let current = run, current.id == id else { throw TeamError.storage }
        if managed {
          let outputRecovered = run?.conversation?.reconnectOutput(room: current.folder, at: directory) == true
          let observation = run?.restoreWebObservationAfterTimeout() == true
          let routeRecovered = run?.recoverUnsentRouteChange() == true
          let draftRecovered = run?.recoverTimedOutDraft() == true
          let preparedRecovered = run?.recoverPreparedUnsentDraft() == true
          if observation || outputRecovered || routeRecovered || draftRecovered || preparedRecovered { try persist() }
        }
        remember(run ?? current)
        if current.pendingDecision != nil {
          do { try applyDecision() } catch { notice = "decisionConflict" }
        }
        if run?.state == "running" || run?.state == "stopping" {
          run?.state = "paused"
          run?.reason = "restart"
          try persist()
        }
      }
    } catch {
      storageOK = false
      notice = (error as? TeamError)?.rawValue ?? "storage"
    }
    terminationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.shutdown() }
    if !managed { web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent()) }
  }
  func shutdown() {
    for worker in workers.values { worker.shutdown() }
    workers.removeAll()
    safariVisit = nil
    repairingDraft = nil
    reconnectingLocalAttempt = nil
    draftSave?.cancel()
    draftPreparationID = nil
    if !managed && storageOK && lock >= 0 { writeSetupDraft() }
    recoveryProbe = nil
    evidenceCheck = nil
    timer?.invalidate()
    timer = nil
    if let token = terminationObserver {
      NotificationCenter.default.removeObserver(token)
      terminationObserver = nil
    }
    if contributorID == nil || contributionHost?.run?.participants != nil, run?.state == "running" || run?.state == "stopping" {
      run?.state = "paused"
      run?.reason = "restart"
      try? persist()
    }
    web.configuration.userContentController.removeScriptMessageHandler(forName: "team")
    for w in channels.values {
      w.web.stopLoading()
      w.close()
    }
    codex.disconnect()
    if lock >= 0 {
      close(lock)
      lock = -1
    }
    storageOK = false
  }
  var hasActiveCodexTurn: Bool { memberClients.contains { $0.isBusy || $0.submissionPending } }
  private var unreadReview: TeamAttempt? {
    guard let r = run, r.state == "blocked", ["invalidReply", "invalidReview"].contains(r.reason),
      let a = r.attempts.last, a.role == "Reviewer", a.state == "completed",
      a.web?.resolvedURL == a.thread, a.thread != nil, a.resultHash != nil, a.turn != nil,
      let v = r.versions.last, a.version == v.number, v.review == nil
    else { return nil }
    return a
  }
  private func connectTeamChannels() {
    if let r = run {
      for m in r.members where m.service != "Codex" {
        if let w = r.attempts.last(where: { $0.role == m.role && $0.web != nil })?.web {
          restoreReviewer(w, role: m.role)
        } else {
          prepareChannel(m.role, m.service)
        }
      }
    } else {
      for role in TeamMember.roles { prepareChannel(role, memberService(role)) }
    }
    codex.connect()
  }
  private func restoreReviewer(_ receipt: WebHandoffReceipt, role: String) {
    guard TeamMember.homes[receipt.provider] != nil else { return }
    let reviewer = channel(role, receipt.provider)
    guard let target = receiptDestination(receipt, home: reviewer.serviceHome) else { return }
    // A saved browsing location is not a delivery receipt. A cold member window
    // must reopen the journalled target, including a follow-up with no resolvedURL.
    if !reviewer.web.isLoading && (reviewer.web.url == nil || (!managed && reviewer.web.url != target)) {
      reviewer.start(embedded: true, navigateTo: target)
    }
  }

  private func receiptDestination(_ receipt: WebHandoffReceipt, home: URL) -> URL? {
    let raw = receipt.resolvedURL ?? receipt.targetURL
    guard let url = URL(string: raw), NativeWorkbench.restorableURL(url, service: home) == url,
          url.path == home.path || Self.conversation(url, service: receipt.provider) else { return nil }
    return url
  }

  // A user can inspect a different history item to confirm login. Return to the
  // room's actual destination only if leaving the visible editor is safe.
  private func navigateRoomPane(_ pane: NativeWorkbench, to target: URL,
                                current: @escaping () -> Bool, done: @escaping (Bool) -> Void) {
    let before = pane.web.url
    guard current(), NativeWorkbench.restorableURL(target, service: pane.serviceHome) == target
    else { done(false); return }
    if before == nil && !pane.web.isLoading {
      pane.start(embedded: true, navigateTo: target); done(true); return
    }
    guard let before, NativeWorkbench.restorableURL(before, service: pane.serviceHome) != nil,
          !pane.web.isLoading else { done(false); return }
    pane.web.evaluateJavaScript("window.twosProviderDOM?.navigationSafety()", in: nil, in: NativeWorkbench.handoffWorld) { result in
      guard current(), pane.web.url == before, !pane.web.isLoading,
            case .success(let raw) = result, let value = raw as? [String:Any],
            value["state"] as? String == "idle", value["hasDraft"] as? Bool == false else {
        done(false); return
      }
      pane.start(embedded: true, navigateTo: target)
      done(true)
    }
  }
  private func readRun(_ id: String) throws -> TeamRun { try Self.readRecord(id, from: directory) }
  static func readRecord(_ id: String, from directory: URL) throws -> TeamRun {
    guard UUID(uuidString: id) != nil else { throw TeamError.storage }
    let path = directory.appendingPathComponent(id + ".json").path
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw TeamError.storage }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? h.close() }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
      st.st_size <= 134_217_728, let bytes = try h.readToEnd()
    else { throw TeamError.storage }
    let r = try JSONDecoder().decode(TeamRun.self, from: bytes)
    guard r.id == id else { throw TeamError.storage }
    return r
  }
  private func loadHistory(from sources: [URL], importing: Bool) {
    guard !loadingHistory else { return }
    loadingHistory = true
    let destination = directory
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var found: [String: [String: Any]] = [:]
      var errors = 0
      for source in sources {
        do {
          let attrs = try nativePathMetadata(source.path)
          guard attrs.st_uid == getuid(), attrs.st_mode & S_IFMT == S_IFDIR,
            source.resolvingSymlinksInPath().standardizedFileURL.path
              == source.standardizedFileURL.path
          else { throw TeamError.storage }
          let urls = try FileManager.default.contentsOfDirectory(
            at: source, includingPropertiesForKeys: nil)
          for url in urls where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: id) != nil else { continue }
            do {
              let r = try Self.readRecord(id, from: source)
              if importing {
                let file = destination.appendingPathComponent(id + ".json")
                if FileManager.default.fileExists(atPath: file.path) { continue }
                // The profile owns the single-writer lock. Publish only complete,
                // read-only archive snapshots; never import current, leases or cookies.
                let temp = destination.appendingPathComponent(".import-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                try TeamFiles.bytes(r).write(to: temp, options: .withoutOverwriting)
                guard link(temp.path, file.path) == 0 else {
                  if errno == EEXIST { continue }
                  throw TeamError.storage
                }
              }
              found[id] = ["id": id, "title": r.goal, "created": r.created, "state": r.state]
            } catch { errors += 1 }
          }
        } catch { errors += 1 }
      }
      DispatchQueue.main.async { [weak self, found, errors] in
        guard let self = self else { return }
        self.loadingHistory = false
        guard self.storageOK, self.lock >= 0 else { return }
        self.history.merge(found) { current, _ in current }
        self.archiveIssues += errors
        if importing { self.notice = errors > 0 ? "archiveError" : "archiveLoaded" }
        self.publish()
      }
    }
  }
  private func saveSetupDraft() {
    draftSave?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.writeSetupDraft() }
    draftSave = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
  }
  private func writeSetupDraft() {
    guard storageOK, lock >= 0 else { return }
    do {
      try TeamFiles.bytes(savedDraft).write(
        to: directory.appendingPathComponent("setup-draft.json"), options: .atomic)
    } catch {
      notice = "storage"
      publish()
    }
  }
  private func applyDecision() throws {
    guard var r = run, let intent = r.pendingDecision, r.state == "awaitingOwner",
      ["accept", "changes"].contains(intent.action), let path = r.exported,
      intent.digest == r.versions.last?.digest,
      URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL.path
        == r.folder.path
    else { throw TeamError.wrongVersion }
    let leaf = URL(fileURLWithPath: path).lastPathComponent
    let previous = try r.delivery()
    r.owner = intent.action == "accept" ? "accepted" : "changes"
    r.state = r.owner
    r.comment = intent.comment
    let updated = try r.delivery()
    try checkDelivery(previous.filter { $0.key != "delivery.json" }, folder: r.folder, name: leaf)
    try TeamFiles.updateDecision(
      in: r.folder, leaf: leaf, previous: previous["delivery.json"]!,
      next: updated["delivery.json"]!)
    r.pendingDecision = nil
    run = r
    try persist()
    notice = ""
  }
  private func remember(_ r: TeamRun) {
    history[r.id] = ["id": r.id, "title": r.goal, "created": r.created, "state": r.state]
  }
  func present() {
    guard storageOK else {
      publish()
      return
    }
    if timer == nil {
      connectTeamChannels()
      let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
      timer = t
      RunLoop.main.add(t, forMode: .common)
    }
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
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    loaded = true
    lastPayload = nil
    publish()
  }
  private var canLeaveCurrentTask: Bool {
    guard let run else { return true }
    return evidenceCheck == nil && run.pending == nil && run.pendingDecision == nil
      && ["accepted", "changes", "blocked", "stopped"].contains(run.state)
  }
  func publish() {
    if receiptWindow != nil {
      let active = run?.pending.map { $0.state == "unknown" && $0.id == receiptWindowAttempt }
        ?? (awaitingSelection?.member == receiptWindowAttempt)
      if !active || run?.state != "running" || run?.stopRequested == true ||
         isForegroundRoom?() != true || receiptWindow?.isKeyWindow == true {
        finishReceiptPaint()
      }
    }
    if managed {roomChanged?();return}
    guard loaded else { return }
    var data: [String: Any] = [
      "zh": translate("Back") != "Back", "sample": TeamFiles.sample,
      "catalog": codex.modelCatalog.compactMap { $0["model"] as? String },
      "reviewer": models["Reviewer-Claude"] ?? "",
      "services": selectedServices, "webModels": models, "draft": savedDraft,
      "canImport": !earlierDirectories.isEmpty,
      "loadingHistory": loadingHistory,
      "history": history.values.sorted {
        ($0["created"] as? Double ?? 0) > ($1["created"] as? Double ?? 0)
      },
      "archiveIssues": archiveIssues, "current": run?.id ?? "", "archived": viewed != nil,
      "codex": codex.connectionPhase, "folder": selectedFolder?.path ?? "", "notice": notice,
      "writable": storageOK, "canNew": storageOK && canLeaveCurrentTask,
    ]
    if let p = proposed {
      data["proposal"] = [
        "id": p.id, "goal": p.goal, "directory": p.folder.path,
        "members": p.members.map { [$0.role, $0.product, $0.model, $0.displayName ?? ""] },
      ]
    }
    if let r = viewed ?? run {
      data["run"] =
        [
          "id": r.id, "state": r.state, "next": r.next, "reason": r.reason, "goal": r.goal,
          "folder": r.folder.path, "workPath": r.workPath, "created": r.created,
          "ownerComment": r.comment, "pendingDecision": r.pendingDecision != nil,
          "chat": chatRows(r), "messages": (try? TeamFiles.json(r.messages ?? [])) ?? "[]",
          "timeline": (try? TeamFiles.json(r.milestones ?? [])) ?? "[]",
          "memberSelections": r.memberSelections ?? [:],
          "owner": r.owner, "version": r.versions.count, "unreadReview": unreadReview != nil,
          "recoverMemberReply": r.canRecoverMemberReply,
          "members": r.members.map { [$0.role, $0.product, $0.model, $0.displayName ?? ""] },
          "out": r.exported ?? "",
        ] as [String: Any]
    }
    guard let encoded = try? JSONSerialization.data(withJSONObject: data, options: .sortedKeys),
      encoded != lastPayload
    else { return }
    lastPayload = encoded
    web.callAsyncJavaScript(
      "window.renderTeam(state)", arguments: ["state": data], in: nil, in: .page,
      completionHandler: nil)
  }
  private func chatRows(_ r: TeamRun) -> [[String: Any]] {
    r.attempts.map { a -> [String: Any] in
      let member = r.members.first { $0.role == a.role }
      var result: [String: Any] = [
        "id": a.id, "role": a.role, "service": member?.service ?? "",
        "requested": member?.model ?? "", "observedSelection": a.observedWebSelection ?? "",
        "model": a.model ?? "", "state": a.state, "version": a.version, "started": a.started,
        "finished": a.finished ?? 0, "reply": a.replyText ?? a.web?.result ?? "",
        "activity": (try? TeamFiles.json(a.activity ?? [])) ?? "[]", "inputHash": a.inputHash,
        "resultHash": a.resultHash ?? "",
        "thread": a.thread ?? "", "turn": a.turn ?? "", "prompt": a.promptText ?? a.web?.text ?? "",
      ]
      if a.role == "Planner", let p = r.plan { result["plan"] = try? TeamFiles.json(p) }
      if a.role != "Planner", let v = r.versions.first(where: { $0.number == a.version }) {
        result["digest"] = v.digest
        if a.role == "Builder" {
          result["report"] = try? TeamFiles.json(v.report)
        } else if let x = v.review {
          result["review"] = try? TeamFiles.json(x)
          result["verified"] = v.verified
        } else if let raw = v.unstructuredReview {
          result["feedback"] = raw
        }
      }
      if let rec = a.web {
        result["dispatch"] = rec.state
      } else if viewed == nil, let client = a.clientID, let thread = a.thread,
        let rec = codex.ledger.submissions.first(where: { $0.id == client && $0.thread == thread })
      {
        result["dispatch"] = rec.state
      }
      return result
    }
  }
  private func persist() throws {
    guard storageOK else { throw TeamError.storage }
    run?.recordState()
    guard let r = run else { throw TeamError.storage }
    do {
      if let id = contributorID {
        guard let host = contributionHost, host.workers[id] === self,
              host.run?.id == r.id, host.run?.participants?[id] != nil,
              r.participants == nil else { throw TeamError.wrongVersion }
        host.run?.participants?[id] = r
        try host.persist()
        return
      }
      let bytes=try TeamFiles.bytes(r)
      guard bytes.count<=134_217_728 else {throw TeamError.storage}
      try bytes.write(
        to: directory.appendingPathComponent(r.id + ".json"), options: .atomic)
      try Data(r.id.utf8).write(to: directory.appendingPathComponent("current"), options: .atomic)
      remember(r)
    } catch {
      storageOK = false
      notice = "storage"
      throw error
    }
  }
  private func fail(_ reason: String) {
    if run?.state == "running" {
      run?.state = "paused"
      run?.reason = reason
      try? persist()
    }
    notice = reason
    publish()
  }
  func userContentController(
    _ controller: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.webView === web, message.frameInfo.isMainFrame,
      message.frameInfo.request.url?.standardizedFileURL == page.standardizedFileURL,
      let args = message.body as? [String: String], let action = args["action"], storageOK
    else { return }
    do {
      switch action {
      case "import":
        guard !earlierDirectories.isEmpty else { return }
        loadHistory(from: earlierDirectories, importing: true)
        publish()
        return
      case "draft":
        guard viewed == nil, run == nil, proposed == nil else { return }
        if let goal = args["goal"], goal.utf8.count <= 2400 { savedDraft["goal"] = goal }
        if let csv = args["csv"], csv.utf8.count <= 24000 { savedDraft["csv"] = csv }
        for role in TeamMember.roles {
          if let model = args[role], model.utf8.count < 160 { savedDraft[role] = model }
          if let name = args[role + "Name"], name.count <= 32 { savedDraft[role + "Name"] = name }
        }
        saveSetupDraft()
        return
      case "history":
        guard let id = args["id"], history[id] != nil else { throw TeamError.storage }
        viewed = id == run?.id ? nil : try readRun(id)
        publish()
        return
      case "current":
        viewed = nil
        publish()
        return
      default: break
      }
      guard viewed == nil || ["frozen", "reveal", "new"].contains(action) else { return }
      switch action {
      case "message":
        guard var r = run, r.id == args["id"], let key = args["key"], let body = args["text"] else {
          return
        }
        try r.addMessage(id: key, text: body, share: args["share"] == "yes")
        run = r
        try persist()
        notice = ""
      case "service":
        guard run == nil, let role = args["role"], TeamMember.roles.contains(role),
          let service = args["service"], TeamMember.services.contains(service)
        else { return }
        proposed = nil
        selectedServices[role] = service
        savedDraft[role + "Service"] = service
        saveSetupDraft()
        prepareChannel(role, service)
        notice = ""
      case "directory": pickFolder()
      case "csv": pickCSV()
      case "codex":
        guard let a = run?.pending, let thread = a.thread, thread == codex.threadID,
          codex.activeSubmission == (a.clientID ?? a.turn), !codex.approvals.isEmpty
        else {
          notice = "noApproval"
          break
        }
        if codexWindow == nil {
          let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 640),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
          w.isReleasedWhenClosed = false
          w.contentView = codex.web
          codexWindow = w
        }
        codexWindow?.title = "TWOS · AI Team · Codex"
        codexWindow?.makeKeyAndOrderFront(nil)
      case "reviewer":
        let role = args["role"] ?? run?.pending?.role ?? "Reviewer"
        guard TeamMember.roles.contains(role) else { return }
        let service = memberService(role)
        guard TeamMember.homes[service] != nil else { return }
        let w = channel(role, service)
        if w.web.url == nil { prepareChannel(role, service) }
        w.window?.title = "TWOS · " + service + " · " + role
        w.showWindow(nil)
        w.window?.makeKeyAndOrderFront(nil)
      case "refresh":
        if !codex.connected && !codex.connecting { codex.connectSelectedPane() }
        for role in TeamMember.roles { inspectModel(role, memberService(role)) }
      case "propose":
        guard run == nil, let f = selectedFolder, let goal = args["goal"], let csv = args["csv"]
        else { throw TeamError.unavailable }
        let members = try TeamMember.roles.map { role -> TeamMember in
          let service = memberService(role)
          guard let provider = TeamMember.providers[service], let model = args[role.lowercased()],
            args[role + "Service"] == service, !model.isEmpty,
            service == "Codex"
              ? codex.connected && !codex.connecting && codex.modelIDs.contains(model)
              : TeamMember.selectionLabels(model, service: service).contains((models[channelKey(role, service)] ?? "").lowercased())
          else { throw TeamError.unavailable }
          let name = args[role + "Name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
          return TeamMember(
            role: role, product: service, provider: provider, model: model, displayName: name)
        }
        proposed = try TeamRun.create(goal: goal, csv: csv, folder: f, members: members)
        notice = ""
      case "edit": proposed = nil
      case "approve":
        guard run == nil, let p = proposed, p.id == args["id"], args["quota"] == "confirmed",
          try NativeCodex.inspectDirectory(p.folder.path, isolated: true)
            == p.folder,
          p.members.allSatisfy({ m in
            m.service == memberService(m.role)
              && (m.service == "Codex"
                ? codex.connected && !codex.connecting && codex.modelIDs.contains(m.model)
                : m.acceptsSelection(models[channelKey(m.role, m.service)]))
          })
        else { throw TeamError.unavailable }
        run = p
        try persist()
        savedDraft.removeAll()
        writeSetupDraft()
        proposed = nil
        notice = ""
        advance()
      case "stop": if run?.id == args["id"] { stop() }
      case "evidence":
        guard let r = run, r.id == args["id"], r.state == "blocked", r.reason == "identity",
          evidenceCheck == nil
        else { break }
        let check = UUID()
        evidenceCheck = check
        notice = "reconciling"
        // A disconnected transport or a page with an incomplete load cannot leave
        // the button permanently busy. Late callbacks belong to the prior check.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
          guard let self = self, self.evidenceCheck == check else { return }
          self.evidenceCheck = nil
          self.notice = "identity"
          self.publish()
        }
        recheckEvidence(r.id, index: 0, check: check)
      case "recoverMemberReply":
        guard var r = run, r.id == args["id"] else { throw TeamError.wrongVersion }
        try r.recoverMemberReply()
        run = r
        try persist()
        notice = ""
      case "recheckReview":
        guard let a = unreadReview, let w = a.web, run?.id == args["id"], !checking else {
          throw TeamError.unavailable
        }
        let reviewer = channel(a.role, w.provider)
        if reviewer.web.url?.absoluteString != a.thread {
          restoreReviewer(w, role: a.role)
          notice = "reviewerLoading"
          break
        }
        var request = w.request(inspectOnly: true)
        request["teamReview"] = true
        checking = true
        reviewer.webTransfer(request) { [weak self] response in
          guard let self = self else { return }
          self.checking = false
          guard var r = self.run, self.unreadReview?.id == a.id,
            response["state"] as? String == "reply",
            response["conversationURL"] as? String == a.thread,
            response["replyMessage"] as? String == a.turn, let text = response["reply"] as? String,
            NativeCodex.digest(Data(text.utf8)) == a.resultHash,
            let thread = a.thread, let turn = a.turn
          else {
            self.notice = "unconfirmed"
            self.publish()
            return
          }
          // Re-interpret only the exact previously received bytes. New dispatch
          // requires a separate explicit continuation within the original limits.
          r.attempts[r.attempts.count - 1].state = "sent"
          r.state = "paused"
          r.reason = ""
          self.run = r
          self.finish(a, text: text, actual: a.model, source: a.source, thread: thread, turn: turn)
        }
      case "resume":
        guard let r = run, r.id == args["id"], r.state == "paused" else {
          throw TeamError.unavailable
        }
        if r.expired && r.pending == nil {
          stop(reason: "timeout")
          return
        }
        if let a = r.pending {
          // Restart/check uses only the recorded operation, never a new send.
          if let w = a.web {
            restoreReviewer(w, role: a.role)
            observingWeb = a.id
            observationDeadline = Date().addingTimeInterval(15)
            notice = "reconciling"
            publish()
            return
          } else if let t = a.thread, codex.threadID != t {
            codex.selectThread(t)
          }
          if let t = a.thread, t == codex.threadID, codex.uncertain { codex.reconcileDelivery() }
          observationDeadline = Date().addingTimeInterval(15)
          notice = "reconciling"
        }
        run?.state = (r.stopRequested == true || r.expired) ? "stopping" : "running"
        run?.reason = ""
        try persist()
        advance()
      case "export", "accept", "changes":
        guard var r = run, r.id == args["id"], r.state == "awaitingOwner",
          action != "changes"
            || !(args["comment"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw TeamError.invalidReview }
        if action != "export" {
          guard r.exported != nil, let version = r.versions.last else {
            throw TeamError.invalidReview
          }
          if let pending = r.pendingDecision {
            guard pending.action == action else { throw TeamError.wrongVersion }
          } else {
            // Check the full previous receipt before recording the Owner's decision.
            try checkDelivery(
              try r.delivery(), folder: r.folder,
              name: URL(fileURLWithPath: r.exported!).lastPathComponent)
            r.pendingDecision = TeamRun.OwnerDecision(
              action: action, comment: String((args["comment"] ?? "").prefix(1000)),
              digest: version.digest)
            run = r
            try persist()
          }
          try applyDecision()
        } else {
          try export(&r)
          run = r
          try persist()
        }
      case "retryDecision":
        guard run?.id == args["id"] else { return }
        try applyDecision()
      case "frozen":
        guard let r = viewed ?? run, r.id == args["id"],
          let v = r.versions.first(where: {
            $0.number == (args["version"].flatMap(Int.init) ?? r.versions.count)
          })
        else {
          throw TeamError.wrongVersion
        }
        let filename = args["file"] ?? "dashboard.html"
        guard v.files[filename] != nil else { throw TeamError.wrongVersion }
        let path: URL
        if viewed != nil {
          let parent = try NativeCodex.inspectDirectory(r.workPath, isolated: true)
          try checkDelivery(v.files, folder: parent, name: r.frozenName(v.number))
          path = URL(fileURLWithPath: parent.path).appendingPathComponent(r.frozenName(v.number))
        } else {
          path = try freeze(v, run: r)
        }
        NSWorkspace.shared.activateFileViewerSelecting([path.appendingPathComponent(filename)])
      case "reveal":
        if let r = viewed ?? run, r.id == args["id"], let path = r.exported {
          try checkDelivery(
            try r.delivery(), folder: r.folder, name: URL(fileURLWithPath: path).lastPathComponent)
          let url = URL(fileURLWithPath: path)
          guard url.deletingLastPathComponent().standardizedFileURL.path == r.folder.path else {
            throw TeamError.changedDirectory
          }
          if let file = args["file"] {
            guard ["dashboard.html", "summary.md", "review.md", "delivery.json"].contains(file)
            else { throw TeamError.wrongVersion }
            NSWorkspace.shared.activateFileViewerSelecting([url.appendingPathComponent(file)])
          } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
          }
        }
      case "new":
        guard canLeaveCurrentTask, let r = run, r.id == args["id"] else { throw TeamError.busy }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("current"))
        viewed = nil
        run = nil
        proposed = nil
        selectedFolder = nil
        notice = ""
        for w in channels.values {
          w.close()
          w.web.stopLoading()
        }
        channels.removeAll()
        models.removeAll()
        selectedServices = ["Planner": "Codex", "Builder": "Codex", "Reviewer": "Claude"]
        prepareChannel("Reviewer", "Claude", fresh: true)
      default: return
      }
    } catch { notice = (error as? TeamError)?.rawValue ?? "invalidInput" }
    publish()
  }
  private func pickFolder() {
    guard !picker, run == nil, let win = web.window else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.message =
      translate("Back") == "Back"
      ? "Select an existing folder. This task will create its own delivery subfolder." : "选择已有目录。本任务会在其中创建专属交付子目录。"
    picker = true
    panel.beginSheetModal(for: win) { [weak self] response in
      guard let self = self else { return }
      self.picker = false
      guard response == .OK, let url = panel.url else { return }
      do {
        self.selectedFolder = try NativeCodex.inspectDirectory(
          url.path, isolated: true)
        self.proposed = nil
        self.notice = ""
      } catch {
        self.selectedFolder = nil
        self.proposed = nil
        self.notice = "deliveryFolderUnavailable"
      }
      self.publish()
    }
  }
  private func pickCSV() {
    guard !picker, run == nil, let win = web.window else { return }
    let p = NSOpenPanel()
    p.canChooseFiles = true
    p.canChooseDirectories = false
    p.allowsMultipleSelection = false
    p.allowedContentTypes = [.commaSeparatedText]
    picker = true
    p.beginSheetModal(for: win) { [weak self] response in
      guard let self = self else { return }
      self.picker = false
      guard response == .OK, let u = p.url else { return }
      do {
        let bytes = try WebTransferFile.read(u)
        guard let csv = String(data: bytes, encoding: .utf8) else { throw TeamError.invalidInput }
        _ = try TeamFiles.totals(csv)
        self.proposed = nil
        self.notice = ""
        self.web.callAsyncJavaScript(
          "window.teamCSV(csv)", arguments: ["csv": csv], in: nil, in: .page, completionHandler: nil
        )
      } catch { self.notice = "invalidInput" }
      self.publish()
    }
  }
  private func inspectModel(_ role: String, _ service: String, _ done: ((String) -> Void)? = nil) {
    let key = channelKey(role, service)
    guard let pane = channels[key], pane.web.url?.host == pane.serviceHome.host,
      !inspecting.contains(key)
    else {
      done?("")
      return
    }
    inspecting.insert(key)
    pane.web.callAsyncJavaScript(
      "return window.twosProviderDOM?.teamModel?.(allowMode) || ''",
      arguments: ["allowMode":managed], in: nil, in: NativeWorkbench.handoffWorld
    ) { [weak self, weak pane] result in
      guard let self = self else { return }
      self.inspecting.remove(key)
      guard let pane = pane, self.channels[key] === pane else {
        done?("")
        return
      }
      var value = ""
      if case .success(let s) = result, pane.web.url?.host == pane.serviceHome.host {
        value = s as? String ?? ""
      }
      self.models[key] = value
      if var r = self.run, ["running", "paused"].contains(r.state),
        let member = r.members.first(where: { $0.role == role && $0.service == service }),
        member.acceptsSelection(value), (r.memberSelections?[role] ?? member.model) != value {
        var selections = r.memberSelections ?? [:]
        selections[role] = value
        r.memberSelections = selections
        self.run = r
        try? self.persist()
      }
      done?(value)
      self.publish()
    }
  }
  private func tick() {
    pollCount += 1
    if let id = reconnectingLocalAttempt {
      if run?.pending?.id != id {
        reconnectingLocalAttempt = nil
        if notice == "reconnectingLocal" { notice = "" }
      } else {
        if codex.connecting || codex.connectAfterClosing { return }
        reconnectingLocalAttempt = nil
        guard codex.connected else {
          if !["running", "stopping"].contains(run?.state ?? "") { timer?.invalidate(); timer = nil }
          notice = "codexUnavailable"; publish(); return
        }
        do { try resumeRoom() }
        catch { notice = (error as? TeamError)?.rawValue ?? "storage"; publish() }
        return
      }
    }
    if managed {
      refreshSupplements()
      if run?.pending==nil, !["running","stopping"].contains(run?.state ?? ""), !codex.connecting,
         inspecting.isEmpty,observingWeb==nil {
        timer?.invalidate();timer=nil;publish();return
      }
    }
    if !managed, pollCount.isMultiple(of: 3), run == nil || run.map({ ["running", "paused"].contains($0.state) }) == true {
      for role in TeamMember.roles { inspectModel(role, memberService(role)) }
    }
    if let id = observingWeb, run?.state == "paused", let a = run?.pending, a.id == id {
      if let limit = observationDeadline, Date() < limit {
        pollReviewer(a)
      } else {
        observingWeb = nil
        observationDeadline = nil
        notice = a.state == "sent" ? "webReplyPending" : "unconfirmed"
      }
    }
    if let r = run, ["running", "stopping"].contains(r.state) {
      let overdue = r.pending.map { pending in
        var a = pending
        let now = Date().timeIntervalSince1970
        let waiting = managed && codex.connected && !codex.uncertain && a.clientID != nil &&
          a.clientID == codex.activeSubmission && a.thread == codex.threadID &&
          codex.approvals.values.contains { request in
            guard let p = request["params"] as? [String: Any], let turn = p["turnId"] as? String,
                  turn == codex.turnID, let thread = p["threadId"] as? String else { return false }
            return thread == a.thread
          }
        if waiting != (a.approvalSince != nil), let i = run?.attempts.indices.last {
          if waiting { a.approvalSince = now }
          else if let since = a.approvalSince {
            a.approvalWait = (a.approvalWait ?? 0) + max(0, now - since)
            a.approvalSince = nil; a.approvalEnded = now
          }
          run?.attempts[i] = a
          try? persist()
        }
        if waiting { return false }

        let submission = codex.ledger.submissions.first {
          $0.id == a.clientID && $0.thread == a.thread && $0.sourceContentHash == a.inputHash
        }
        // Consume terminal events before a coincident timer tick can turn
        // completion or a service failure into a platform stop.
        if let record = submission,
           ["failed", "rejected", "interrupted", "cancelled"].contains(record.state) ||
           (record.state == "completed" && record.turn != nil && record.result != nil) { return false }
        let live = liveLocalObservation(a, submission)
        return a.observationExpired(at: now,
          lastBuildActivity: live?.serviceInterrupted == true ? nil : live?.lastActivity,
          observedActiveSeconds: live?.activeSeconds)
      } ?? false
      if r.expired || overdue {
        if managed, r.state == "running", let a = r.pending, a.web?.state == "sent",
           a.state == "sent", a.web?.mayHaveSent == true, r.stopRequested != true {
          // Preserve the ordered queue and the original operation. Resume only
          // via the existing read-only matching echo path, never by resending.
          fail("webReplyPending")
          return
        }
        if r.state == "running" { stop(reason: "timeout") }
      }
      if r.state == "stopping", let limit = observationDeadline, Date() >= limit {
        run?.state = "paused"
        run?.reason = "stopUnconfirmed"
        observationDeadline = nil
        try? persist()
      } else {
        advance()
      }
    }
    publish()
  }
  // One existing managed state machine per recipient keeps independent web
  // probes, timeouts and Codex ledgers. Only this room writes the shared record.
  private func advanceSharedWork() throws {
    guard managed, contributorID == nil, var r = run, let batch = r.conversation?.queue.first,
          batch.kind == "parallel", r.pending == nil else { throw TeamError.wrongVersion }
    let stopping = r.state == "stopping" || r.stopRequested == true
    if r.participants == nil {
      guard !stopping else { return }
      try r.prepareSharedWork()
      observationDeadline = nil
      run = r; try persist()
    }
    guard let parts = r.participants, parts.count == r.members.count else { throw TeamError.wrongVersion }
    if stopping || parts.values.allSatisfy({ $0.state == "completed" }) {
      if stopping && workers.values.contains(where: { $0.run?.state == "stopping" || $0.hasActiveCodexTurn }) { return }
      try r.collectSharedWork(stopping: stopping)
      run = r
      try persist()
      for worker in workers.values { worker.shutdown() }
      workers.removeAll()
      publish()
      return
    }
    var launch = [TeamWorkspace]()
    for m in r.members where workers[m.role] == nil {
      guard TeamConversation.slots.contains(m.role), var part = parts[m.role],
            part.id == r.id, part.participants == nil, part.folder == r.folder,
            part.conversation?.output == nil, part.conversation?.allowLocalChecks != true,
            part.conversation?.permittedBuildRound == nil, part.conversation?.plans.isEmpty == true,
            let original = r.conversation?.inputs.first(where: { $0.id == batch.message }),
            r.matchesSharedRoster(original), part.conversation?.inputs.first?.id == original.id
      else { throw TeamError.wrongVersion }
      if part.state == "completed" { continue }
      guard let step = part.pending?.assignment ?? part.conversation?.queue.first ?? part.attempts.last?.assignment,
            step.kind == "contribute", step.member == m.role, step.message == batch.message,
            part.conversation?.queue.allSatisfy({ $0 == step }) == true
      else { throw TeamError.wrongVersion }
      let dir = directory.appendingPathComponent("member-" + m.role, isDirectory: true)
      let worker = TeamWorkspace(root: root, preferences: dir, translate: translate, managed: true,
                                 browserProfileDirectory: browserProfileDirectory)
      guard worker.storageOK, worker.run == nil else { worker.shutdown(); throw TeamError.storage }
      worker.contributionHost = self; worker.contributorID = m.role
      worker.isForegroundRoom = isForegroundRoom; worker.showRoom = showRoom
      worker.otherRoomHomeDraftHash = otherRoomHomeDraftHash
      worker.roomChanged = { [weak self] in self?.publish() }
      // A relaunched intent is read-only until its exact receipt is recovered.
      // A worker which has not created an intent can still start normally.
      if part.pending != nil, part.state == "running" { part.state = "paused"; part.reason = "restart" }
      worker.run = part; workers[m.role] = worker; run?.participants?[m.role] = part
      launch.append(worker)
    }
    if !launch.isEmpty {
      try persist()
      for worker in launch where worker.run?.state == "running" { worker.startRoomTimer() }
    }
    if workers.values.contains(where: { !$0.storageOK }) { throw TeamError.storage }
  }

  private func advance() {
    guard storageOK, var r = run, ["running", "stopping"].contains(r.state) else { return }
    if managed, r.pending == nil, r.participants != nil || r.conversation?.queue.first?.kind == "parallel" {
      do { try advanceSharedWork() }
      catch { fail((error as? TeamError)?.rawValue ?? "storage") }
      return
    }
    if let a = r.pending {
      if a.web != nil { pollReviewer(a) } else { pollCodex(a) }
      return
    }
    guard r.state == "running" else { return }
    if r.expired {
      stop(reason: "timeout")
      return
    }
    do {
      let role = r.next
      guard let member = r.members.first(where: { $0.role == role }) else {
        throw TeamError.unavailable
      }
      if managed {
        guard prepareRoomStep(&r,member:member),let latest=run else{return}
        r=latest
      }
      if !managed, role == "Reviewer" {
        guard let version = r.versions.last else { throw TeamError.wrongVersion }
        _ = try freeze(version, run: r)
      }
      if member.service != "Codex" {
        guard !inspecting.contains(channelKey(role, member.service)) else { return }
        let expectedStep = r.conversation?.queue.first?.id
        inspectModel(role, member.service) { [weak self] m in
          guard let self = self, self.run?.id == r.id, self.run?.state == "running",
            self.run?.next == role, self.run?.pending == nil,
            self.run?.conversation?.queue.first?.id == expectedStep,
            self.run?.members.first(where: { $0.role == role }) == member
          else { return }
          if m.isEmpty {
            let key = r.id + "/" + role + "/" + member.service
            if self.awaitingSelection?.member != key { self.awaitingSelection = (key, Date()) }
            if let wait = self.awaitingSelection, Date().timeIntervalSince(wait.since) < 12 {
              self.notice = "readingMemberSelection"
              return
            }
          }
          self.awaitingSelection = nil
          if self.notice == "readingMemberSelection" { self.notice = "" }
          guard member.acceptsSelection(m) else {
            self.fail("reviewerChanged")
            return
          }
          self.dispatchWeb(member: member, selection: m)
        }
        return
      }
      if codex.connecting { return }
      guard codex.connected, codex.modelIDs.contains(member.model) else {
        fail("codexUnavailable")
        return
      }
      let prompt = try r.prompt()
      let a = try r.begin(prompt)
      run = r
      try persist()
      startCodex(a, model: member.model, prompt: prompt)
    } catch { fail((error as? TeamError)?.rawValue ?? "storage") }
  }
  private func startCodex(_ a: TeamAttempt, model: String, prompt: String) {
    guard let r = run else { return }
    do {
      let scope = try TeamFiles.taskDirectory(
        parent: managed ? try executionScratch() : try TeamFiles.workFolder(for:r), role:a.role, operation:a.id)
      guard
        try NativeCodex.inspectDirectory(scope.path, isolated: true, requireEmpty: true) == scope
      else { throw TeamError.changedDirectory }
      codex.previewDirectory(scope, create: false)
      guard let token = codex.pendingDirectory?.token else { throw TeamError.unavailable }
      creating = a.id
      let localExecution = a.assignment.map { r.conversation?.permitsLocalCommands($0, members: r.members) == true } ?? false
      codex.confirmDirectory(
        token: token, model: model, effort: a.memberSnapshot?.effort ?? "", reviewOnly: managed ? !localExecution : a.role == "Reviewer"
      ) { [weak self] binding in
        guard let self = self, self.run?.pending?.id == a.id, self.run?.state == "running",
          self.storageOK
        else { return }
        self.creating = nil
        guard binding.directory == scope,
          var item = self.codex.makeSubmission(
            text: prompt, model: model, effort: a.memberSnapshot?.effort ?? "", mode: "send", teamEnvelope: self.managed),
          item.thread == binding.thread
        else {
          self.fail("scope")
          return
        }
        if self.managed {
          do {
            if localExecution {
              guard let c = self.run?.conversation, let step = a.assignment,
                    c.permitsLocalCommands(step, members: self.run?.members ?? []) else { throw TeamError.wrongVersion }
              try self.prepareLocalCopy(c, for: step, in: scope)
            }
            item.attachments = try self.codexImages(a)
            guard self.codex.validateModel(model,effort:item.effort,attachments:item.attachments) else {throw TeamError.attachmentUnsupported}
          } catch {self.fail((error as? TeamError)?.rawValue ?? "attachmentUnsupported");return}
        }
        let i = self.run!.attempts.count - 1
        self.run!.attempts[i].thread = binding.thread
        self.run!.attempts[i].clientID = item.id
        if a.assignment?.kind == "verify" {
          self.run!.attempts[i].localCheckDispatched = localExecution
        }
        do { try self.persist() } catch { return }
        // The run record and the native delivery record share this client ID.
        item.sourceContentHash = a.inputHash
        guard self.codex.acceptSubmission(item) else {
          self.fail("storage")
          return
        }
        self.codex.dispatchNext()
      }
    } catch {
      creating = nil
      fail((error as? TeamError)?.rawValue ?? "scope")
    }
  }
  private func prepareLocalCopy(_ c: TeamConversation, for step: TeamAssignment, in scope: CodexDirectory) throws {
    let inputs = c.mergeInputs(for: step)
    for item in inputs {
      let body: String
      if let ref = item.attachment {
        let bytes = try checkedBlob(ref.id, hash: ref.hash)
        guard let utf8 = String(data: bytes, encoding: .utf8), Data(utf8.utf8) == bytes else {
          throw TeamError.attachmentUnsupported
        }
        body = utf8
      } else if let answer = item.answer { body = answer.text }
      else { throw TeamError.invalidInput }
      let staged = try TeamArtifacts.stage(body, path: item.path, in: scope, previous: nil)
      try TeamArtifacts.commit(staged, in: scope)
    }
    let delivery = step.kind == "verify" ? c.filesForVerification(step) : c.publishedFiles
    let manifest = delivery?.deliveryManifest
    if let v = delivery, let manifest, let output = c.output, manifest.folder == output {
      try checkVisibleRevision(v)
    } else if step.kind == "verify" {
      throw TeamError.wrongVersion
    } else if delivery != nil {
      // Legacy revisions with inline results have no file manifest to stage.
      return
    }
    var edits: [String: String] = [:]
    if let priorID = step.resumeFromAttempt, let r = run {
      guard step.kind == "build", let prior = r.attempts.dropLast().last,
            prior.id == priorID, prior.assignment?.id == step.id,
            prior.assignment?.round == step.round, prior.memberSnapshot == r.pending?.memberSnapshot,
            let thread = prior.thread, let record = codex.ledger.submissions.first(where: { $0.id == prior.clientID && $0.thread == thread }),
            record.sourceContentHash == prior.inputHash, prior.state == record.state,
            record.state == "interrupted" || record.endedAtUsageLimit, let turn = record.turn,
            let scratch = boundBuildFolder(prior, thread: thread, turn: turn) else { throw TeamError.wrongVersion }
      if FileManager.default.fileExists(atPath: scratch.path) {
        if let manifest {
          edits = try TeamArtifacts.unfinishedEdits(to: manifest, in: scratch)
        } else {
          edits = try TeamArtifacts.firstDraftSources(in: scratch)
          for item in inputs { edits.removeValue(forKey: item.path) }
        }
      }
    }
    if let manifest, let output = c.output {
      for (name, entry) in manifest.files {
        guard let owner = c.ownedFiles[name], owner.hash == entry.sha256 else { throw TeamError.fileConflict }
        let bytes = try TeamArtifacts.verifiedContents(name, owner: owner, in: output)
        guard let text = TeamArtifacts.storedContents(bytes, path: name) else { throw TeamError.invalidInput }
        if edits[name] == nil { edits[name] = text }
      }
    }
    for (name, text) in edits {
      let staged = try TeamArtifacts.stage(text, path: name, in: scope, previous: nil)
      try TeamArtifacts.commit(staged, in: scope)
    }
  }

  private func recordActivity(_ rows: [TeamActivity], for a: TeamAttempt) {
    guard run?.pending?.id == a.id, !rows.isEmpty, rows != run?.pending?.activity else { return }
    let i = run!.attempts.count - 1
    run!.attempts[i].activity = rows
    try? persist()
  }
  private func recordCodexActivity(_ a: TeamAttempt, record: CodexSubmission) {
    guard let turn = record.turn, codex.threadID == record.thread else { return }
    if receiptAttempt != a.id {
      receiptAttempt = a.id
      commandReceipts.removeAll()
    } else if commandReceipts.count > 100 {
      let visible = Set(codex.displayOrder.suffix(100))
      commandReceipts = commandReceipts.filter { visible.contains($0.key) }
    }
    let rows: [TeamActivity] = codex.displayOrder.suffix(100).compactMap { id in
      guard let item = codex.displayItems[id], item["twosTurnId"] as? String == turn,
        let kind = item["type"] as? String
      else { return nil }
      let status = item["status"] as? String ?? ""
      var body = ""
      switch kind {
      case "agentMessage":
        guard item["phase"] as? String == "commentary" else { return nil }
        body = item["text"] as? String ?? ""
      case "plan":
        body = (item["steps"] as? [[String: Any]] ?? []).compactMap { $0["step"] as? String }
          .joined(separator: "\n")
      case "commandExecution":
        if let step = a.assignment, let r = run, r.conversation?.permitsLocalCommands(step, members: r.members) == true,
           let command = item["command"] as? String,
           let scope = codex.ledger.bindings[record.thread]?.directory {
          let revision = codex.displayItemRevisions[id]
          if let revision, let cached = commandReceipts[id], cached.revision == revision {
            body = cached.text
          } else {
            body = TeamActivity.commandReceipt(command: command, exitCode: item["exitCode"] as? Int,
              output: item["aggregatedOutput"] as? String ?? "", directory: scope.path)
            if let revision { commandReceipts[id] = (revision, body) }
          }
        } else if let code = item["exitCode"] as? Int { body = "exit " + String(code) }
      case "fileChange", "mcpToolCall", "webSearch": break
      default: return nil
      }
      return TeamActivity(key: id, kind: kind, status: status, text: kind == "commandExecution" ? body : String(body.prefix(1400)),
                          exitCode: kind == "commandExecution" ? item["exitCode"] as? Int : nil,
                          commandStartObservedAt: kind == "commandExecution" ? item["twosCommandStart"] as? Double : nil)
    }
    let decisions = (record.networkDecisions ?? []).compactMap { decision -> TeamActivity? in
      guard decision.thread == record.thread, decision.turn == turn else { return nil }
      let fields: [String: Any] = [
        "source": "TWOS native approval control", "method": "item/permissions/requestApproval",
        "tool": "request_permissions", "requested": ["network": ["enabled": true]], "scope": "turn",
        "localDecision": decision.allowed ? "approved" : "declined", "decisionOrigin": decision.origin ?? "individual", "decidedAtUnixSeconds": decision.decidedAt,
        "reason": decision.reason as Any? ?? NSNull(), "rpcID": decision.request, "item": decision.item as Any? ?? NSNull(),
        "submission": record.id, "thread": decision.thread, "turn": turn
      ]
      guard let bytes = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
      return TeamActivity(key: decision.key, kind: "networkPermissionDecision", status: decision.allowed ? "approved" : "declined",
                          text: String(decoding: bytes, as: UTF8.self))
    }
    // After a reconnect the official history may omit earlier live events.
    // Keep receipts already observed for this same attempt.
    var merged = (a.activity ?? []).filter { $0.kind == "commandExecution" || $0.kind == "networkPermissionDecision" }
    for var row in decisions + rows {
      if let index = merged.firstIndex(where: { $0.key == row.key && $0.kind == row.kind }) {
        if row.commandStartObservedAt == nil { row.commandStartObservedAt = merged[index].commandStartObservedAt }
        merged[index] = row
      } else { merged.append(row) }
    }
    recordActivity(merged, for: a)
  }
  private func pollCodex(_ a: TeamAttempt) {
    if let g = usageGeneration, g != codex.transportGeneration {
      checking = false
      usageGeneration = nil
    }
    if !codex.connected {
      if !codex.connecting { fail("codexUnavailable") }
      return
    }
    if creating == a.id && codex.creatingThread { return }
    if a.thread == nil {
      // No client submission was authorized before this durable binding.
      closeAttempt("cancelled")
      return
    }
    guard
      let record = codex.ledger.submissions.first(where: {
        $0.id == (a.clientID ?? a.turn) && $0.thread == a.thread
      })
    else {
      fail("unconfirmed")
      return
    }
    if managed, run?.pending?.id == a.id, a.transportState != record.state, let index = run?.attempts.indices.last {
      run?.attempts[index].transportState = record.state
      do { try persist() } catch { fail("storage"); return }
    }
    recordCodexActivity(a, record: record)
    if ["failed", "rejected", "interrupted", "cancelled"].contains(record.state) {
      closeAttempt(record.state)
      return
    }
    if record.state == "unknown" || codex.uncertain {
      if let deadline = observationDeadline, Date() < deadline {
        if codex.threadID == a.thread, !codex.historyLoading, pollCount.isMultiple(of: 3) {
          codex.reconcileDelivery()
        }
        return
      }
      fail("unconfirmed")
      return
    }
    if record.state == "queued", codex.ledger.paused.contains(record.thread) {
      fail("codexUnavailable")
      return
    }
    if !codex.approvals.isEmpty { notice = "approvalRequired" }
    else if notice == "approvalRequired" { notice = "" }
    guard record.state == "completed", let t = record.turn, let text = record.result else { return }
    guard !checking else { return }
    if usageAttempt != a.id {
      usageAttempt = a.id
      usageFirstCheck = Date()
      // Metadata may be unavailable even after the provider has returned the
      // complete result. Deliver those exact bytes at the lookup deadline.
      DispatchQueue.main.asyncAfter(deadline: .now()+15) { [weak self] in
        guard let self, self.storageOK, self.usageAttempt == a.id,
          self.run?.pending?.id == a.id else { return }
        self.checking = false
        self.usageGeneration = nil
        self.finish(a, text: text, actual: nil, source: nil, thread: record.thread, turn: t)
      }
    }
    checking = true
    usageGeneration = codex.transportGeneration
    readCodexModel(record, turn: t) { [weak self] actual in
      guard let self, self.run?.pending?.id == a.id else { return }
      self.checking = false
      if actual == nil, Date().timeIntervalSince(self.usageFirstCheck ?? .distantPast) < 15 {
        return
      }
      self.finish(
        a, text: text, actual: actual, source: actual == nil ? nil : "codex_single_turn_usage",
        thread: record.thread, turn: t)
    }
  }
  private func readCodexModel(
    _ record: CodexSubmission, turn: String, completion: @escaping (String?) -> Void
  ) {
    guard codex.connected, record.turn == turn, record.state == "completed" else {
      completion(nil)
      return
    }
    codex.request("account/usage/read", ["threadId": record.thread]) { [weak self] usage in
      guard let self = self, let model = TeamRun.usageModel(usage, thread: record.thread),
        record.reroutedModel == nil || record.reroutedModel == model
      else {
        completion(nil)
        return
      }
      self.codex.request(
        "thread/turns/list",
        ["threadId": record.thread, "limit": 2, "sortDirection": "desc", "itemsView": "notLoaded"]
      ) { turns in
        let data = turns?["data"] as? [[String: Any]]
        let exact =
          data?.count == 1 && data?.first?["id"] as? String == turn
          && data?.first?["status"] as? String == "completed"
          && turns?["nextCursor"] as? String == nil
        completion(exact ? model : nil)
      }
    }
  }
  private func recheckEvidence(_ id: String, index: Int, check: UUID) {
    guard evidenceCheck == check, storageOK, var r = run, r.id == id,
      r.state == "blocked", r.reason == "identity"
    else { return }
    guard index < r.attempts.count else {
      evidenceCheck = nil
      r.checkModelEvidence()
      run = r
      do {
        try persist()
        if r.state == "awaitingOwner" {
          try export(&r)
          run = r
          try persist()
        }
        notice = r.reason
      } catch { notice = r.state == "awaitingOwner" ? "exportRetry" : "storage" }
      publish()
      return
    }
    let a = r.attempts[index]
    let finish: (String?, String) -> Void = { [weak self] model, source in
      guard let self = self, self.evidenceCheck == check, self.run?.id == id,
        self.run?.attempts[index].id == a.id
      else { return }
      if let model = model, !model.isEmpty {
        self.run?.attempts[index].model = model
        self.run?.attempts[index].source = source
        do { try self.persist() } catch {
          self.evidenceCheck = nil
          self.publish()
          return
        }
      }
      self.recheckEvidence(id, index: index + 1, check: check)
    }
    guard a.model == nil, let turn = a.turn, let thread = a.thread, a.state == "completed" else {
      finish(nil, "")
      return
    }
    if let w = a.web, TeamMember.homes[w.provider] != nil,
      channel(a.role, w.provider).web.url?.absoluteString == thread, w.resolvedURL == thread
    {
      let reviewer = channel(a.role, w.provider)
      var req = w.request(inspectOnly: true)
      req["teamReview"] = true
    if managed {req["allowTeamMode"]=true}
      reviewer.webTransfer(req) { reply in
        guard reply["state"] as? String == "reply", reply["conversationURL"] as? String == thread,
          reply["replyMessage"] as? String == turn, let body = reply["reply"] as? String,
          NativeCodex.digest(Data(body.utf8)) == a.resultHash
        else {
          finish(nil, "")
          return
        }
        finish(reply["reportedModel"] as? String, w.provider.lowercased() + "_message_metadata")
      }
    } else if a.web == nil,
      let record = codex.ledger.submissions.first(where: {
        $0.id == a.clientID && $0.thread == thread
      })
    {
      readCodexModel(record, turn: turn) { finish($0, "codex_single_turn_usage") }
    } else {
      finish(nil, "")
    }
  }
  private func lastRoomConversation(role: String, service: String, home: URL) -> URL? {
    let history = (contributionHost?.run?.attempts ?? []) + (run?.attempts ?? [])
    guard let last = history.last(where: {
      $0.role == role && $0.web?.provider == service && $0.web?.resolvedURL != nil
    }), let raw = last.web?.resolvedURL, let url = URL(string: raw),
      NativeWorkbench.restorableURL(url, service: home) == url, Self.conversation(url, service: service)
    else { return nil }
    return url
  }

  private func isRoomWebTarget(_ url: URL?, member: TeamMember, home: URL) -> Bool {
    guard let target = NativeWorkbench.restorableURL(url, service: home) else { return false }
    if !managed {
      return target.path == home.path || (target.path.isEmpty && home.path == "/") ||
        run?.attempts.contains(where: {
          $0.role == member.role && $0.web?.provider == member.service && $0.web?.resolvedURL == target.absoluteString
        }) == true
    }
    if let bound = lastRoomConversation(role: member.role, service: member.service, home: home) {
      return target == bound
    }
    return target.path == home.path || (target.path.isEmpty && home.path == "/")
  }
  // A team instruction is not a user attachment. Keep ordinary follow-ups
  // in the same text composer even when the website hides its file chooser.
  // Keep the original representation for any operation that could have sent.
  private func inlineTeamText(_ w: WebHandoffReceipt) -> Bool {
    managed && w.provider == "ChatGPT" && (w.files ?? []).isEmpty && w.text.utf8.count <= 24 * 1024
  }
  // Both JS returns with this reason are strictly before file dispatch.
  // A missing preview *after* dispatch still requires a live upload receipt.
  private func changedBeforeFirstUpload(_ w: WebHandoffReceipt) -> Bool {
    managed && w.provider == "Claude" && w.state == "draft" && w.mayHaveSent == false &&
      w.dispatchReason == "UPLOAD_CONTROL_CHANGED_NO_MESSAGE_SENT" &&
      w.resumeDraft != true && w.instructionFile != nil && (w.files ?? []).isEmpty &&
      w.resolvedURL == nil && w.result == nil
  }
  private func missingGeneratedFile(_ w: WebHandoffReceipt) -> Bool {
    inlineTeamText(w) && w.teamWireVersion == 2 && w.instructionFile != nil &&
      w.needsAttachmentControl && w.resolvedURL == nil && w.result == nil
  }
  private func dispatchWeb(member: TeamMember, selection: String) {
    let reviewer = channel(member.role, member.service)
    guard var r = run, r.state == "running", r.pending == nil,
      let target = NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome),
      isRoomWebTarget(target, member: member, home: reviewer.serviceHome)
    else {
      fail("reviewerChat")
      return
    }
    do {
      let prompt = try r.prompt()
      let a = try r.begin(prompt)
      let scope = r.conversation?.inputs.first(where: { $0.id == a.assignment?.message })?.reviewAudience
      if let scope {
        guard managed, scope.conversations[member.role] == target.absoluteString else { throw TeamError.wrongVersion }
      }
      var w = WebHandoffReceipt(
        source: "team:" + r.id, message: a.id, text: prompt, hash: a.inputHash,
        provider: member.service,
        targetPane: 0, targetURL: target.absoluteString, binding: r.id)
      r.attempts[r.attempts.count - 1].observedWebSelection = selection
      if managed { w.files = scope == nil ? try webImages(a) : []; w.sharedBrowserProfile = browserProfileDirectory != nil }
      w.teamWireVersion = 1
      if managed && scope == nil && w.prefersInstructionFile && !inlineTeamText(w) {
        w.teamWireVersion = (w.files ?? []).isEmpty ? 2 : 3
      }
      // On ChatGPT the rich editor and its send control can mount separately.
      // Journal a draft-only phase before WebKit can write anything.
      if managed, w.provider == "ChatGPT", (w.files ?? []).isEmpty {
        w.state = "draft"
        w.mayHaveSent = false
        w.dispatchReason = "PREPARING_DRAFT_NO_MESSAGE_SENT"
      }
      r.attempts[r.attempts.count - 1].web = w
      run = r
      try persist()
      observationDeadline = Date().addingTimeInterval(15)
      invokeWeb(a.id, w, inspect: false)
    } catch { fail((error as? TeamError)?.rawValue ?? "storage") }
  }
  static func conversation(_ url: URL, service: String) -> Bool {
    let prefixes = ["Claude": "/chat/", "ChatGPT": "/c/", "DeepSeek": "/a/chat/s/"]
    guard let prefix = prefixes[service], url.path.hasPrefix(prefix) else { return false }
    let id = String(url.path.dropFirst(prefix.count))
    return id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
  }
  private static let webConversationGrace: TimeInterval = 90

  // Claude may leave a submitted turn unmounted when the send callback
  // hides an existing chat. Paint that exact chat once for the normal
  // read-only poller. A missing echo never authorizes another click.
  private weak var receiptWindow: NSWindow?
  private var receiptWindowAttempt: String?
  private func finishReceiptPaint() {
    guard let window = receiptWindow else { return }
    receiptWindow = nil
    if !window.isKeyWindow && !window.isMiniaturized { window.orderOut(nil) }
  }
  private func paintPendingClaudeReceipt(_ a: TeamAttempt, _ w: WebHandoffReceipt) {
    guard managed, a.state == "unknown", w.state == "unknown", w.mayHaveSent == true,
      w.provider == "Claude", w.dispatchReason == "AWAITING_CLICK_RECEIPT",
      w.teamWireVersion == 1, w.instructionFile == nil, (w.files ?? []).isEmpty,
      w.resolvedURL == nil, receiptWindowAttempt != a.id,
      run?.id == w.binding, run?.pending?.id == a.id, run?.state == "running",
      run?.stopRequested != true, !NSApp.isHidden, isForegroundRoom?() == true,
      let deadline = observationDeadline, Date() < deadline else { return }
    let page = channel(a.role, w.provider)
    guard let url = NativeWorkbench.restorableURL(page.web.url, service: page.serviceHome),
      url.absoluteString == w.targetURL, Self.conversation(url, service: w.provider),
      let window = page.window, !window.isVisible, !window.isMiniaturized else { return }
    paintClaudePage(window, for: a.id)
  }
  // A hidden page can report webComposer for the entire loading grace
  // period. Allow one visible layout before the intent exists. Keep the
  // same URL, draft, login, member selection and normal readiness checks.
  private func paintWaitingClaudeEditor(_ member: TeamMember, key: String) {
    guard managed, member.service == "Claude", receiptWindowAttempt != key,
      let waiting = awaitingSelection, waiting.member == key,
      Date().timeIntervalSince(waiting.since) >= 3,
      run?.pending == nil, run?.state == "running", run?.stopRequested != true,
      !NSApp.isHidden, isForegroundRoom?() == true else { return }
    let pane = channel(member.role, member.service)
    guard isRoomWebTarget(pane.web.url, member: member, home: pane.serviceHome),
          let window = pane.window, !window.isVisible, !window.isMiniaturized else { return }
    paintClaudePage(window, for: key)
  }
  private func paintClaudePage(_ window: NSWindow, for id: String) {
    finishReceiptPaint()
    receiptWindowAttempt = id
    receiptWindow = window
    window.orderFront(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
      if self?.receiptWindowAttempt == id { self?.finishReceiptPaint() }
    }
  }

  private func pollReviewer(_ a: TeamAttempt) {
    guard let w = a.web else {
      fail("unconfirmed")
      return
    }
    if !checking {
      paintPendingClaudeReceipt(a, w)
      invokeWeb(a.id, w, inspect: true)
    }
  }
  private func invokeWeb(_ id: String, _ w: WebHandoffReceipt, inspect: Bool, checkDraft: Bool = false, restoreDraft: Bool = false, continueOriginalUpload: Bool = false, continueOnReturn: Bool = false) {
    guard !checking else { return }
    guard let attempt = run?.pending, attempt.id == id, TeamMember.homes[w.provider] != nil else { return }
    let role = attempt.role
    let reviewer = channel(role, w.provider)
    if inspect, let bound = w.resolvedURL,
      NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome)?.absoluteString
        != bound
    {
      if checkDraft {
        recoveryState = "retainedCheck"; publish()
      } else if attempt.state == "sent", run?.state == "running",
                Date() >= (observationDeadline ?? .distantPast) {
        fail("webReplyPending")
      }
      return
    }
    checking = true
    var req = w.request(inspectOnly: inspect)
    if managed, inspect, let destination = receiptDestination(w, home: reviewer.serviceHome),
       Self.conversation(destination, service: w.provider) {
      req["inspectionURL"] = destination.absoluteString
    }
    req["teamReview"] = true
    if managed {req["allowTeamMode"]=true}
    guard let member = attempt.memberSnapshot ?? run?.members.first(where: { $0.role == role }), member.service == w.provider else { checking = false; return }
    if managed && !inspect {
      do {
        req["files"] = try ((w.files ?? []) + [w.instructionFile].compactMap { $0 }).map { file -> [String:Any] in
          let bytes: Data
          if file.id == w.instructionFile?.id {
            bytes = Data(w.text.utf8)
            guard NativeCodex.digest(bytes) == file.hash else { throw TeamError.wrongVersion }
          } else { bytes = try self.checkedBlob(file.id,hash:file.hash) }
          return ["id":file.id,"name":file.name,"mime":file.mime,"size":file.size,"hash":file.hash,"base64":bytes.base64EncodedString()]
        }
      } catch {checking=false;fail("attachmentUnsupported");return}
    }
    if checkDraft {
      req["inspectRetainedDraft"] = true
      req["waitForSentHistory"] = managed && inspect && (w.state == "sent" || w.mayHaveSent == false)
      req["waitForSavedEditor"] = managed && inspect && w.hasRetainedDraft && w.mayHaveSent == false
      // A document composer can enable Send only after attachment. The final
      // dispatch still requires an exact uploaded file and an enabled button.
      req["checkSendControl"] = w.mayHaveSent == false && w.state == "draft" && w.instructionFile == nil
      req["waitForClaudeSendControl"] = managed && inspect && w.provider == "Claude" &&
        w.binding == run?.id && w.teamWireVersion == 1 && w.sendDocumentHidden == true &&
        w.sendControlStatus == "hidden" && (w.files ?? []).isEmpty && w.resolvedURL == nil
    }
    if managed, ["ACCOUNT_SWITCH_REJECTED","RESUBMIT_REJECTED_DRAFT"].contains(w.dispatchReason ?? "") {
      req["repairRejectedDraft"] = true
    }
    let preparing = !inspect && !restoreDraft && w.dispatchReason == "PREPARING_DRAFT_NO_MESSAGE_SENT"
    if preparing, w.instructionFile != nil {
      req["prepareInstructionMarker"] = true
      if w.inspection == "LOCAL_ASSET_REVIEW_REPLACES_MARKER",
         let old = run?.attempts.dropLast().last, old.state == "unsent",
         old.assignment == attempt.assignment, old.memberSnapshot == attempt.memberSnapshot,
         let previous = old.web, previous.needsAttachmentControl,
         previous.binding == w.binding, previous.targetURL == w.targetURL, previous.provider == w.provider {
        req["previousInstructionID"] = previous.id
        req["previousInstructionHash"] = previous.hash
      }
    }
    if preparing && inlineTeamText(w) && w.teamWireVersion == 1 &&
        ["INLINE_AFTER_MISSING_CONTROL","INLINE_AFTER_EMPTY_CONFIRMED"].contains(w.inspection ?? "") {
      req["replaceGeneratedMarker"] = true
      req["confirmedEmpty"] = w.inspection == "INLINE_AFTER_EMPTY_CONFIRMED"
    }
    if !inspect, w.dispatchReason == "REATTACH_VERIFIED_INSTRUCTION", w.instructionFile != nil {
      req["replaceInstructionAttachment"] = true
      if continueOriginalUpload { req["resumeUploadedInstructionOnly"] = true }
    }
    if preparing || restoreDraft { req["draftOnly"] = true; req["resumeDraft"] = false }
    // Freeze the verified choice for this send, independently of future rounds.
    let expected = managed && member.followsWebsite ? "" : member.model
    if managed && expected.isEmpty {
      req["teamWebsiteDefault"] = true
      if member.followsWebsite { req["followWebsiteSelection"] = true }
    }
    req["expectedReviewModel"] = expected
    req["allowedTeamSelections"] = TeamMember.selectionLabels(expected, service: member.service)
    // A background renderer may delay or lose a draft-only callback. This phase
    // has no authority to click Send. Keep the operation/draft available for
    // inspection, and ignore a late completion after its deadline.
    let preparationID = (preparing || restoreDraft) ? UUID() : nil
    if let preparationID {
      draftPreparationID = preparationID
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.draftPreparationGrace) { [weak self] in
        guard let self, self.draftPreparationID == preparationID else { return }
        self.draftPreparationID = nil
        self.checking = false
        guard self.storageOK, self.run?.pending?.id == id, self.run?.stopRequested != true else { return }
        let i = self.run!.attempts.count - 1
        self.run!.attempts[i].web?.dispatchReason = "DRAFT_CHECK_TIMED_OUT_NO_MESSAGE_SENT"
        self.run!.state = "paused"
        self.run!.reason = "reviewerDraft"
        self.recoveryState = "draftPreparationDelayed"
        self.recoveryStep = id
        self.repairingDraft = nil
        do { try self.persist() } catch { self.fail("storage"); return }
        self.publish()
        if preparing { self.inspectUnsentDraftOnce(id) }
      }
    }
    // A background WebKit renderer may suspend a read even before the user
    // opens the recovery panel. Release that read and discard its late reply.
    let inspectionID = inspect ? UUID() : nil
    if let inspectionID {
      draftInspectionID = inspectionID
      DispatchQueue.main.asyncAfter(deadline: .now()+15) { [weak self] in
        guard let self, self.draftInspectionID == inspectionID else { return }
        self.draftInspectionID = nil
        self.repairingDraft = nil
        self.checking = false
        if checkDraft, self.inspectableAttempt?.id == id {
          self.recoveryChecked = Date().timeIntervalSince1970
          self.recoveryState = "retainedCheck"; self.publish()
        } else if self.run?.pending?.id == id, self.run?.state == "running",
                  let deadline = self.observationDeadline, Date() >= deadline {
          self.fail(w.state == "sent" ? "webReplyPending" : "unconfirmed")
        }
      }
    }
    // Scheduling JavaScript does not make a hidden document render controls.
    // Let the original page paint the attachment tray before the one permitted
    // upload, or when observing that upload again without restaging the file.
    var renderWindow: NSWindow?
    // Give WebKit a drawable window before filling a rich editor, not only
    // after it has already failed to find a mounted Send button.
    let hiddenSend = w.provider == "ChatGPT" && (preparing || restoreDraft || w.resumeDraft == true || checkDraft) &&
      w.resolvedURL == nil && run?.id == w.binding && run?.stopRequested != true &&
      NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome)?.absoluteString == w.targetURL
    // Claude also mounts the Send button lazily for plain text. Give this
    // room's original editor a drawing surface before checking the button.
    let claudeText = w.provider == "Claude" && w.instructionFile == nil && w.teamWireVersion == 1 &&
      (!inspect || checkDraft) && w.resolvedURL == nil &&
      run?.id == w.binding && run?.stopRequested != true && (run?.state == "running" || repairingDraft == id) &&
      NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome)?.absoluteString == w.targetURL
    let originalDocument = w.provider == "Claude" && w.instructionFile != nil &&
      (w.resumeDraft != true || continueOriginalUpload || w.dispatchReason == "REATTACH_VERIFIED_INSTRUCTION" ||
        w.inspection == "LOCAL_ASSET_REVIEW_REPLACES_MARKER") && w.resolvedURL == nil &&
      run?.id == w.binding && (run?.state == "running" || continueOriginalUpload) && run?.stopRequested != true &&
      NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome)?.absoluteString == w.targetURL
    if managed, (!inspect || repairingDraft == id || continueOriginalUpload), hiddenSend || originalDocument || claudeText,
       (w.files ?? []).isEmpty, !NSApp.isHidden,
       let window = reviewer.window, !window.isVisible, !window.isMiniaturized {
      renderWindow = window
      // An occluded page can finish the upload but defer the tray until
      // presented. On the one follow-up, let the original member page paint
      // without activating TWOS, stealing keyboard focus or switching rooms.
      // A fully occluded Claude page can keep a hidden submitter for the
      // entire lifetime of a fresh draft. Present only for the selected
      // foreground room, without taking keyboard focus.
      let revealText = claudeText && (!inspect || w.sendDocumentHidden == true && w.sendControlStatus == "hidden")
      if (originalDocument && continueOriginalUpload || revealText), isForegroundRoom?() == true {
        window.orderFront(nil)
      } else {
        window.orderBack(nil)
      }
    }
    reviewer.webTransfer(req) { [weak self] response in
      if let window = renderWindow, !window.isKeyWindow { window.orderOut(nil) }
      guard let self = self else { return }
      if let preparationID {
        guard self.draftPreparationID == preparationID else { return }
        self.draftPreparationID = nil
      }
      if let inspectionID {
        guard self.draftInspectionID == inspectionID else { return }
        self.draftInspectionID = nil
      }
      self.checking = false
      let automatic = (checkDraft || restoreDraft) && self.repairingDraft == id
      if automatic { self.repairingDraft = nil }
      guard let a = self.run?.pending, a.id == id, self.storageOK else { return }
      let i = self.run!.attempts.count - 1
      let state = response["state"] as? String ?? "unknown"
      if let status = response["sendControlStatus"] as? String,
         ["ambiguous","disabled","hidden","missing","ready"].contains(status) {
        self.run!.attempts[i].web?.sendControlStatus = status
        self.run!.attempts[i].web?.sendDocumentHidden = response["documentHidden"] as? Bool
      }
      if self.managed && (state == "provider_rejected" || state == "provider_pending") {
        guard self.run?.stopRequested != true, w.resolvedURL == nil else { return }
        let rejected = state == "provider_rejected"
        self.run!.attempts[i].state = "unknown"
        self.run!.attempts[i].web?.state = "unknown"
        self.run!.attempts[i].web?.mayHaveSent = true
        if rejected {
          self.run!.attempts[i].web?.dispatchReason = "ACCOUNT_SWITCH_REJECTED"
          self.run!.state = "paused"; self.run!.reason = "webAccountChanged"
          self.recoveryStep = id; self.recoveryState = "webAccountChanged"
          self.observingWeb = nil; self.observationDeadline = nil
        } else if w.dispatchReason != "ACCOUNT_SWITCH_REJECTED" {
          // Store only the check that was inconclusive, never website text or account data.
          if let check = response["provisionalCheck"] as? String,
             ["LATER_USER_TURN","AMBIGUOUS_RETRY","NO_BOUND_RETRY","NOTICE_NOT_CONFIRMED","ASSISTANT_CONTENT","PROVIDER_BUSY"].contains(check) {
            self.run!.attempts[i].web?.inspection = check
          }
          self.run!.attempts[i].web?.dispatchReason = "PROVISIONAL_USER_ECHO"
          if !inspect {
            self.observationDeadline = Date().addingTimeInterval(Self.webConversationGrace)
          } else if self.run?.state == "running", Date() >= (self.observationDeadline ?? .distantPast) {
            self.run!.state = "paused"; self.run!.reason = "unconfirmed"
          } else if checkDraft {
            self.recoveryStep = id; self.recoveryState = "provisionalEcho"
          }
        } else if checkDraft {
          self.recoveryStep = id; self.recoveryState = "webAccountChanged"
        }
        if rejected || a.state != "unknown" || a.web?.dispatchReason != self.run!.attempts[i].web?.dispatchReason || self.run?.state != "running" {
          do { try self.persist() } catch { self.fail("storage"); return }
        }
        self.publish(); return
      }
      if preparing, !["sent", "reply", "generation_stopped"].contains(state) {
        if self.run?.stopRequested == true {
          self.closeAttempt("cancelled"); return
        }
        if state == "draft", response["reason"] as? String == "EXACT_DRAFT_CONFIRMED_NO_MESSAGE_SENT" {
          guard self.run?.state == "running", let prepared = self.run?.attempts[i].web else { return }
          do { try self.submitVerifiedDraft(id, prepared) } catch { self.fail("storage") }
          return
        }
        if ["unknown", "unsupported", "target_changed", "draft"].contains(state) {
          self.run!.attempts[i].web?.dispatchReason = (response["errorCode"] as? Int)
            .map { "DRAFT_WEBKIT_" + String($0) + "_NO_MESSAGE_SENT" } ?? "DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT"
          self.fail("reviewerDraft")
          if state == "draft", response["reason"] as? String == "EXACT_DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT" {
            self.inspectUnsentDraftOnce(id)
          }
          return
        }
      }
      if restoreDraft, self.retainedAttempt?.id != id { return }
      if checkDraft, self.inspectableAttempt?.id != id { return }
      if (checkDraft || restoreDraft), !["sent", "reply", "generation_stopped"].contains(state) {
        self.recoveryStep = id
        self.recoveryChecked = Date().timeIntervalSince1970
        switch state {
        case "login", "webLogin": self.recoveryState = "webLogin"
        case "account_notice", "webAccountNotice": self.recoveryState = "webAccountNotice"
        case "verification", "webVerification": self.recoveryState = "webVerification"
        case "busy": self.recoveryState = "webBusy"
        case let restored where ["retained_exact","retained_reescaped"].contains(restored) && w.dispatchReason == "ACCOUNT_SWITCH_REJECTED" && w.resolvedURL == nil && (w.files ?? []).isEmpty && w.instructionFile == nil:
          self.recoveryState = "rejectedDraftReady"
        case "retained_reescaped": self.recoveryState = w.mayHaveSent == true ? "retainedOriginalUnconfirmed" : "retainedChanged"
        case "retained_exact": self.recoveryState = "retainedExact"
        case "retained_send_unavailable": self.recoveryState = "sendControlUnavailable"
        case "retained_attachment": self.recoveryState = "retainedAttachment"
        case "retained_partial": self.recoveryState = "retainedPartial"
        case "draft" where restoreDraft && response["reason"] as? String == "EXACT_DRAFT_CONFIRMED_NO_MESSAGE_SENT":
          self.recoveryState = "retainedExact"
        case "retained_empty" where (w.files ?? []).isEmpty: self.recoveryState = "retainedEmpty"
        case "retained_changed", "draft_conflict": self.recoveryState = "retainedChanged"
        default: self.recoveryState = "retainedCheck"
        }
        // Only the explicit member-window "Check and continue" action carries
        // authority to finish a saved send. A room selection is observational.
        if continueOnReturn, checkDraft, state == "retained_exact",
           self.recoveryState == "retainedExact", self.canFinishOnReturn(a, w, reviewer) {
          do {
            if let file = w.instructionFile {
              guard file.id == w.id, file.hash == a.inputHash else { throw TeamError.wrongVersion }
              try self.submitVerifiedDraft(id, w, repairFile: true)
            } else {
              try self.submitVerifiedDraft(id, w)
            }
          } catch { self.fail((error as? TeamError)?.rawValue ?? "storage") }
          return
        }
        if automatic {
          if let current = self.autoRepairable(id), current.id == w.id {
            if state == "retained_exact" || (restoreDraft && state == "draft" &&
                response["reason"] as? String == "EXACT_DRAFT_CONFIRMED_NO_MESSAGE_SENT") {
              do { try self.submitVerifiedDraft(id, current) } catch { self.fail("storage") }
              return
            }
            // A cancelled or timed-out send never proves an empty editor
            // safe to refill. Only a completed draft-only evaluation can.
            if state == "retained_empty", checkDraft, current.resumeDraft != true,
               current.dispatchReason == "DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT" {
              self.repairingDraft = id
              self.invokeWeb(id, current, inspect: false, restoreDraft: true)
              return
            }
          }
        }
        if continueOriginalUpload, state == "retained_exact",
           let original = self.retainedAttempt?.web, original.id == w.id,
           original.instructionFile != nil, original.mayHaveSent == false,
           let destination = self.receiptDestination(original, home: reviewer.serviceHome),
           NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome) == destination,
           self.run?.reason == "reviewerDraft", self.canFinishOnReturn(a, original, reviewer),
           reviewer.window?.isKeyWindow != true {
          // This probe saw the original unsent marker. The send path still
          // requires the upload receipt, exact file, target and enabled control.
          do { try self.submitVerifiedDraft(id, original, repairFile: true,
                                            existingUploadOnly: !original.needsAttachmentControl && !self.changedBeforeFirstUpload(original)) }
          catch { self.fail("storage") }
          return
        }
        self.publish(); return
      }
      if !inspect {
        if let selection = response["selectedAtSend"] as? String, !selection.isEmpty, selection.utf8.count <= 160, member.followsWebsite || member.acceptsSelection(selection) {
          self.run!.attempts[i].observedWebSelection = selection
        }
        self.run!.attempts[i].web?.state = state
        self.run!.attempts[i].web?.dispatchReason = (response["reason"] as? String)?
          .components(separatedBy: " · ").first.map { String($0.prefix(100)) }
        if let stage = response["uploadStage"] as? String,
           ["composer","trigger","menu","item","dialog","tab","panel","drop"].contains(stage) {
          self.run!.attempts[i].web?.inspection = "uploadStage=" + stage
        }
        if response["reason"] as? String == "UPLOAD_NOT_CONFIRMED_NO_MESSAGE_SENT",
           let d = response["diagnostics"] as? [String: Any],
           let scopes = d["scopeCount"] as? Int, let chips = d["chipCount"] as? Int {
          let removals = d["exactRemovals"] as? Int ?? -1
          let hidden = d["hidden"] as? Bool == true
          self.run!.attempts[i].web?.inspection = "draftScopes=\(scopes) attachmentControls=\(chips) exactRemovals=\(removals) hidden=\(hidden)"
        }
        if let code = response["errorCode"] as? Int {
          self.run!.attempts[i].web?.dispatchReason = "WEBKIT_ERROR_" + String(code)
        }
        self.run!.attempts[i].web?.mayHaveSent = ["sent", "reply", "unknown"].contains(state)
        try? self.persist()
      }
      if ["sent", "reply", "generation_stopped"].contains(state),
        let raw = response["conversationURL"] as? String,
        let url = NativeWorkbench.restorableURL(
          URL(string: raw), service: reviewer.serviceHome), url.host == reviewer.serviceHome.host,
        Self.conversation(url, service: w.provider),
        w.resolvedURL == nil || w.resolvedURL == url.absoluteString
      {
        self.run!.attempts[i].web?.resolvedURL = url.absoluteString
      }
      if ["reply", "sent", "generation_stopped"].contains(state),
        let bound = w.resolvedURL, response["conversationURL"] as? String != bound
      {
        self.fail("unconfirmed")
        return
      }
      if (checkDraft || restoreDraft), ["sent","reply"].contains(state),
        self.run?.stopRequested != true {
        self.run!.state = "running"; self.run!.reason = ""; self.notice = ""
        self.run!.attempts[i].web?.state = "sent"
        self.run!.attempts[i].web?.mayHaveSent = true
        self.run!.attempts[i].web?.updatedAt = Date().timeIntervalSince1970
        self.startRoomTimer()
      }
      if response["teamGenerating"] as? Bool == true {
        if self.incompleteReply?.attempt == id { self.incompleteReply = nil }
        self.recordActivity(
          [TeamActivity(key: id, kind: "generation", status: "running", text: "")], for: a)
      }
      // A click can finish before a web app mounts the corresponding user
      // message. Poll that single intent read-only while the room is running.
      if self.managed, !inspect, state == "unknown",
         response["reason"] as? String == "AWAITING_CLICK_RECEIPT",
         self.run?.state == "running", self.run?.stopRequested != true {
        self.run!.attempts[i].state = "unknown"
        self.observationDeadline = Date().addingTimeInterval(Self.webConversationGrace)
        do { try self.persist() } catch { self.fail("storage") }
        return
      }
      if state == "reply", let text = response["reply"] as? String,
        let t = response["replyMessage"] as? String,
        let url = self.run!.attempts[i].web?.resolvedURL
      {
        // Some pages mount the assistant node before its complete JSON response.
        // Keep observing the bound operation briefly. This path never clicks Send.
        if self.managed, self.run?.state == "running", self.run?.stopRequested != true,
           text.utf8.count <= 180000, (try? TeamFiles.decodeWebContent([String: TeamJSON].self, text, reviewProse: a.assignment?.kind == "review")) == nil {
          if self.incompleteReply?.attempt != a.id || self.incompleteReply?.text != text {
            self.incompleteReply = (a.id, text, Date())
          }
          if let observed = self.incompleteReply, Date().timeIntervalSince(observed.lastChange) < 10 {
            self.run!.attempts[i].state = "sent"
            self.notice = "readingOriginalReply"
            return
          }
        }
        self.incompleteReply = nil
        self.finish(
          a, text: text, actual: response["reportedModel"] as? String,
          source: response["reportedModel"] == nil
            ? nil : w.provider.lowercased() + "_message_metadata", thread: url,
          turn: t)
      } else if state == "generation_stopped" {
        self.closeAttempt("interrupted")
      } else if state == "sent" || state == "reply" {
        // The exact user echo can be visible on the homepage before the provider
        // mounts its conversation. An unbound reply cannot complete this step.
        let bound = self.run!.attempts[i].web?.resolvedURL
        if bound != nil, self.run?.state == "running" {
          self.observationDeadline = Date().addingTimeInterval(Self.webConversationGrace)
        }
        if a.state != "sent" || a.web?.resolvedURL != bound {
          self.run!.attempts[i].state = "sent"
          self.run!.attempts[i].web?.state = "sent"
          self.run!.attempts[i].web?.mayHaveSent = true
          if a.state != "sent" {
            self.run!.attempts[i].web?.updatedAt = Date().timeIntervalSince1970
          }
          do { try self.persist() } catch { self.fail("storage"); return }
        } else if !self.managed && bound == nil && Date().timeIntervalSince1970 - w.updatedAt >= Self.webConversationGrace {
          self.fail("webReplyPending")
        }
      } else if inspect, a.state == "sent", self.run?.state == "running" {
        // During a route change parent and child DOM nodes can disappear in
        // separate renders. Observe the same operation without clicking again.
        let limit = w.resolvedURL == nil
          ? Date(timeIntervalSince1970: w.updatedAt + Self.webConversationGrace)
          : self.observationDeadline ?? .distantPast
        // A confirmed first send can retain the home URL while the model
        // works. Keep reading the same attempt under its normal finite turn
        // deadline. Neither a delayed route nor a temporarily absent echo
        // authorizes another send.
        let awaitingFirstRoute = self.managed && w.resolvedURL == nil &&
          self.receiptDestination(w, home: reviewer.serviceHome)?.path == reviewer.serviceHome.path
        if ["verification", "login", "provider_limited", "target_changed"].contains(state)
            || (!awaitingFirstRoute && Date() >= limit) {
          self.fail("webReplyPending")
        }
      } else if !inspect
        && ["verification", "login", "account_notice", "not_loaded", "busy", "draft_conflict", "provider_limited", "target_changed"]
          .contains(state)
      {
        self.run!.attempts[i].state = "unsent"
        if state == "account_notice", self.managed, w.resumeDraft == true, self.run?.stopRequested != true {
          self.run!.attempts[i].state = "intent"
          self.run!.attempts[i].web?.state = "draft"
          self.run!.reason = "reviewerDraft"; self.run!.state = "paused"
          self.recoveryStep = id; self.recoveryState = "webAccountNotice"
          try? self.persist(); self.publish(); return
        }
        if ["target_changed", "draft_conflict"].contains(state), self.managed, self.run?.stopRequested != true {
          self.run!.state = "paused"
          if self.run!.recoverPreparedUnsentDraft() {
          try? self.persist(); self.publish(); return
          }
        }
        if self.run?.stopRequested == true {
          self.run?.state = "stopped"
          self.run?.reason = "stopped"
        } else {
          self.run?.state = "paused"
          self.run?.reason = self.managed ? (["verification":"webVerification","login":"webLogin","account_notice":"webAccountNotice","not_loaded":"webComposer","busy":"webBusy","draft_conflict":"webDraft","provider_limited":"webLimit","target_changed":"reviewerChat"][state] ?? "webUnavailable") : "reviewerUnavailable"
        }
        try? self.persist()
        self.publish()
      } else if inspect, let limit = self.observationDeadline, Date() < limit {
        return
      } else if !inspect, self.managed, state == "unsupported", w.provider == "Claude",
                w.instructionFile != nil, (w.files ?? []).isEmpty, w.resumeDraft != true,
                self.run?.stopRequested != true, self.run?.state == "running",
                self.run?.attempts[i].web?.needsAttachmentControl == true {
        // No file was dropped or message sent. Give this page one bounded
        // second chance after layout, on the exact original draft only.
        self.fail("reviewerDraft")
        guard let original = self.retainedAttempt?.web, original.id == w.id,
              !self.sourceReviewAvailable(a, original) else { return }
        self.invokeWeb(id, original, inspect: true, checkDraft: true, continueOriginalUpload: true)
      } else if !inspect && state == "draft" {
        self.fail("reviewerDraft")
        // The chooser changed before it ever received a file. Probe only the
        // original unsent marker. submitVerifiedDraft journals resumeDraft,
        // preventing another automatic attempt if this one also stops.
        if !continueOriginalUpload, w.resumeDraft != true, self.run?.stopRequested != true,
           self.retainedAttempt?.id == id, let original = self.retainedAttempt?.web,
           original.id == w.id, self.changedBeforeFirstUpload(original),
           self.canFinishOnReturn(a, original, reviewer), reviewer.window?.isKeyWindow != true {
          self.invokeWeb(id, original, inspect: true, checkDraft: true, continueOriginalUpload: true)
          return
        }
        // WebKit appends a control description. Compare the normalized reason
        // already saved on this receipt, never a prefix of an arbitrary error.
        if self.run?.attempts[i].web?.dispatchReason == "EXACT_SEND_CONTROL_NOT_READY_NO_MESSAGE_SENT",
           w.instructionFile == nil, ["disabled", "hidden", "missing"].contains(response["sendControlStatus"] as? String ?? "") {
          self.inspectUnsentDraftOnce(id)
        }
        // On a cold Claude page the file preview can appear after the first
        // upload check. Inspect just this initial dispatch once. Manual retries,
        // restored receipts and uncertain sends never initiate this recovery.
        if self.managed, w.provider == "Claude", w.instructionFile != nil, (w.files ?? []).isEmpty,
           !continueOriginalUpload, w.resumeDraft != true,
           response["reason"] as? String == "UPLOAD_NOT_CONFIRMED_NO_MESSAGE_SENT",
           self.retainedAttempt?.id == id, let original = self.retainedAttempt?.web,
           original.mayHaveSent == false, let target = self.receiptDestination(original, home: reviewer.serviceHome),
           NativeWorkbench.restorableURL(reviewer.web.url, service: reviewer.serviceHome) == target {
          self.invokeWeb(id, original, inspect: true, checkDraft: true, continueOriginalUpload: true)
        }
      } else if !inspect || self.run?.state == "running" {
        self.fail(state == "unknown" ? "unconfirmed" : "reviewerUnavailable")
      }
    }
  }
  private func boundBuildFolder(_ attempt: TeamAttempt, thread: String, turn: String) -> CodexDirectory? {
    guard managed, attempt.assignment?.kind == "build", attempt.memberSnapshot?.service == "Codex",
          attempt.thread == thread, let client = attempt.clientID, codex.ledgerReadable,
          codex.ledger.submissions.contains(where: {
            $0.id == client && $0.thread == thread && $0.turn == turn && $0.sourceContentHash == attempt.inputHash
          }), let binding = codex.ledger.bindings[thread], binding.permission == "twos-integrated",
          binding.directory.isolated, let root = try? executionScratch(),
          binding.directory.path == root.path + "/" + attempt.role + "-" + attempt.id else { return nil }
    return binding.directory
  }
  private func finish(
    _ a: TeamAttempt, text: String, actual: String?, source: String?, thread: String, turn: String
  ) {
    guard var r = run, r.pending?.id == a.id else { return }
    do {
      if let step = a.assignment, step.kind == "verify", r.stopRequested != true, r.state != "stopping",
         let index = r.attempts.indices.last {
        guard let delivery = r.conversation?.filesForVerification(step), let manifest = delivery.deliveryManifest,
              let scope = codex.ledger.bindings[thread]?.directory,
              codex.ledger.bindings[thread]?.permission == "twos-integrated" else { throw TeamError.wrongVersion }
        try checkVisibleRevision(delivery)
        // A command may write logs or caches. Verification of the delivery
        // applies only when every staged deliverable still has its frozen bytes.
        if (try? TeamArtifacts.matches(manifest, in: scope)) != true {
          r.attempts[index].state = "failed"
          r.attempts[index].resultHash = NativeCodex.digest(Data(text.utf8))
          r.attempts[index].thread = thread
          r.attempts[index].turn = turn
          r.conversation?.issue = "verificationCopyChanged"
          r.selectNextChatStep()
          run = r; try persist(); notice = "verificationCopyChanged"; publish(); return
        }
      }
      let previouslyPaused = r.state == "paused"
      if a.web != nil { r.attempts[r.attempts.count - 1].web?.result = text }
      if r.stopRequested == true || r.state == "stopping" {
        r.attempts[r.attempts.count - 1].state = "completed"
        r.attempts[r.attempts.count - 1].resultHash = NativeCodex.digest(Data(text.utf8))
        r.attempts[r.attempts.count - 1].thread = thread
        r.attempts[r.attempts.count - 1].turn = turn
        r.attempts[r.attempts.count - 1].model = actual
        r.attempts[r.attempts.count - 1].source = source
        r.state = "stopped"
        if r.reason != "timeout" { r.reason = "stopped" }
      } else {
        try r.receive(
          id: a.id, text: text, actual: actual, source: source, thread: thread, turn: turn,
          buildFolder: boundBuildFolder(a, thread: thread, turn: turn))
      }
      if previouslyPaused && r.state == "running" { r.state = "paused" }
      observingWeb = nil
      observationDeadline = nil
      notice = ""
      run = r
      try persist()
      if managed {
        do {
          try publishRoomFiles()
          if a.assignment?.kind=="review",let revision=run?.conversation?.revisions.last {try checkVisibleRevision(revision)}
        } catch {
          let reason=(error as? TeamError)?.rawValue ?? "storage"
          run?.state="paused";run?.reason=reason;notice=reason
          if a.assignment?.kind=="review",reason=="fileConflict",var c=run?.conversation,let i=c.revisions.indices.last {
            c.mismatchedRevision=c.revisions[i].id;c.issue="fileConflict";run?.conversation=c
          }
          try? persist()
        }
        return publish()
      }
      if r.state == "awaitingOwner" {
        do {
          try export(&r)
          run = r
          try persist()
        } catch { notice = "exportRetry" }
      }
    } catch {
      r.state = "blocked"
      r.reason = (error as? TeamError)?.rawValue ?? "invalidReply"
      run = r
      try? persist()
    }
    publish()
  }
  private func closeAttempt(_ outcome: String) {
    guard var r = run, r.pending != nil else { return }
    r.attempts[r.attempts.count - 1].state = outcome
    r.state = r.stopRequested == true || r.state == "stopping" ? "stopped" : "blocked"
    if r.reason != "timeout" { r.reason = outcome }
    if r.hasQueuedInputAfterInterruption, let attempt = r.attempts.last,
       codex.ledgerReadable, let client = attempt.clientID, let thread = attempt.thread,
       codex.ledger.submissions.contains(where: {
         $0.id == client && $0.thread == thread && $0.turn != nil &&
         $0.sourceContentHash == attempt.inputHash && $0.state == "interrupted"
       }) {
      r.selectNextChatStep()
    }
    run = r
    do { try persist() } catch { fail("storage"); return }
    publish()
  }
  private func stop(reason: String = "stopped") {
    guard var r = run, ["running", "paused"].contains(r.state) else { return }
    observingWeb = nil
    if managed {
      r.conversation?.queue.removeAll()
      r.conversation?.held.removeAll()
      r.conversation?.stoppedByUser = reason != "timeout"
    }
    r.stopRequested = true
    observationDeadline = Date().addingTimeInterval(15)
    r.state = r.pending == nil ? "stopped" : "stopping"
    r.reason = reason
    run = r
    do { try persist() } catch { return }
    guard let a = r.pending else { return }
    if let receipt = a.web {
      let reviewer = channel(a.role, receipt.provider)
      reviewer.web.evaluateJavaScript(
        "window.twosTransferLease=String(Math.random())", in: nil, in: NativeWorkbench.handoffWorld,
        completionHandler: nil)
      // The web stop button is scoped to the exact submitted turn.
      if let w = a.web, let s = w.resolvedURL, let url = URL(string: s) {
        reviewer.web.callAsyncJavaScript(
          "return window.twosProviderDOM?.activityIdentity() || ''", arguments: [:], in: nil,
          in: NativeWorkbench.handoffWorld
        ) { [weak self] result in
          guard let self = self, case .success(let v) = result, let token = v as? String,
            !token.isEmpty,
            self.run?.pending?.id == a.id, self.run?.state == "stopping"
          else { return }
          var request = w.request(inspectOnly: true)
          request["teamReview"] = true
          reviewer.webTransfer(request) { reply in
            guard reply["state"] as? String == "sent", reply["teamActivity"] as? String == token
            else { return }
            reviewer.stopFromCompanion(
              url: url, activity: token,
              stillBound: { self.run?.pending?.id == a.id && self.run?.state == "stopping" }
            ) { _ in }
          }
        }
      }
    } else if let thread = a.thread, thread == codex.threadID, let client = a.clientID ?? a.turn,
      client == codex.activeSubmission
    {
      codex.interrupt(deadline: reason == "timeout")
    } else if a.thread == nil {
      creating = nil
      closeAttempt("cancelled")
    }
  }
  private func checkDelivery(_ files: [String: String], folder: CodexDirectory, name: String) throws
  {
    for (filename, body) in files {
      guard
        try NativeCodex.readArtifact(name + "/" + filename, directory: folder).1 == Data(body.utf8)
      else { throw TeamError.wrongVersion }
    }
  }
  private func freeze(_ version: TeamVersion, run: TeamRun) throws -> URL {
    let name = run.frozenName(version.number)
    let work = try TeamFiles.workFolder(for: run)
    do { try TeamFiles.export(version.files, to: work, name: name) } catch TeamError
      .alreadyExported
    { try checkDelivery(version.files, folder: work, name: name) }
    return URL(fileURLWithPath: work.path).appendingPathComponent(name)
  }
  private func export(_ r: inout TeamRun) throws {
    let name = r.deliveryName
    let files = try r.delivery()
    do { try TeamFiles.export(files, to: r.folder, name: name) } catch TeamError.alreadyExported {
      try checkDelivery(files, folder: r.folder, name: name)
    }
    r.exported = URL(fileURLWithPath: r.folder.path).appendingPathComponent(name).path
  }
}

extension TeamWorkspace {
  // A pre-dispatch check may inspect only the exact queued assignment. An
  // uncertain send is handled exclusively by the existing receipt reconciler.
  private var recoveryTarget: (step: TeamAssignment, member: TeamMember)? {
    guard let r = run, r.state == "paused", r.pending == nil, r.stopRequested != true,
      let c = r.conversation, !c.stoppedByUser,
      ["reviewerUnavailable", "reviewerChanged", "codexUnavailable", "webLogin", "webLoading",
       "webUnavailable", "webAccountNotice", "webVerification", "webComposer", "webSelection", "webMismatch",
       "webBusy", "webLimit", "webDraft", "otherRoomDraft", "webDefaultOnly", "reviewerChat"].contains(r.reason) else { return nil }
    let step = r.retryableUnsentAssignment ?? c.queue.first
    guard let step, let member = r.members.first(where: { $0.role == step.member }) else { return nil }
    return (step, member)
  }
  private var inspectableAttempt: TeamAttempt? {
    guard let r = run, r.state == "paused", r.stopRequested != true,
      let a = r.pending, let w = a.web,
      w.hasRetainedDraft || w.mayHaveSent == true,
      w.message == a.id, w.binding == r.id, w.source == "team:" + r.id,
      let m = a.memberSnapshot, m.service == w.provider,
      r.members.contains(where: { $0.role == m.role && $0.service == m.service }),
      w.hash == a.inputHash, NativeCodex.digest(Data(w.text.utf8)) == a.inputHash else { return nil }
    return a
  }
  private var retainedAttempt: TeamAttempt? {
    guard let a = inspectableAttempt, a.web?.hasRetainedDraft == true else { return nil }
    return a
  }

  func recoverCompletedBuild(_ id: String) throws {
    guard codex.ledgerReadable, let a = run?.timedOutBuild, a.id == id,
      let record = codex.ledger.submissions.first(where: { $0.id == a.clientID && $0.thread == a.thread }),
      record.state == "completed", record.sourceContentHash == a.inputHash,
      let text = record.result, let turn = record.turn else { throw TeamError.wrongVersion }
    let folder = boundBuildFolder(a, thread: record.thread, turn: turn)
    try changeRoom { try $0.recoverCompletedBuild(id, text: text, thread: record.thread, turn: turn, buildFolder: folder) }
    do { try publishRoomFiles() } catch {
      fail((error as? TeamError)?.rawValue ?? "storage"); return
    }
    startRoomTimer()
  }

  // Older rooms persisted only "failed"; the native provider receipt identifies a quota failure.
  var quotaLimitedBuildID: String? {
    guard let r = run, r.state == "blocked", r.reason == "failed", codex.ledgerReadable,
      let a = r.attempts.last, a.state == "failed", let client = a.clientID, let thread = a.thread,
      codex.ledger.submissions.contains(where: {
        $0.id == client && $0.thread == thread && $0.turn != nil &&
        $0.sourceContentHash == a.inputHash && $0.endedAtUsageLimit
      }) else { return nil }
    return r.retryableLocalBuild(quotaFailureID: a.id)?.id
  }

  func retryInterruptedBuild(_ id: String) throws {
    let quotaID = quotaLimitedBuildID
    guard codex.ledgerReadable, let r = run, let a = r.retryableLocalBuild(quotaFailureID: quotaID), a.id == id,
      let record = codex.ledger.submissions.first(where: { $0.id == a.clientID && $0.thread == a.thread }),
      record.state == "interrupted" || (id == quotaID && record.endedAtUsageLimit), record.turn != nil, record.sourceContentHash == a.inputHash,
      record.result?.isEmpty != false else { throw TeamError.wrongVersion }
    try changeRoom { try $0.retryTimedOutBuild(id, quotaFailureID: quotaID) }
    startRoomTimer()
  }

  private func autoRepairable(_ id: String) -> WebHandoffReceipt? {
    guard managed, storageOK, !checking, recoveryProbe == nil, run?.reason == "reviewerDraft",
          run?.conversation?.stoppedByUser == false, let attempt = retainedAttempt, attempt.id == id,
          let w = attempt.web, w.mayHaveSent == false, w.resolvedURL == nil,
          w.provider == "ChatGPT" || (w.provider == "Claude" && w.binding == run?.id &&
            w.teamWireVersion == 1 && w.state == "draft" && w.sendDocumentHidden == true &&
            w.sendControlStatus == "hidden" && w.dispatchReason == "EXACT_SEND_CONTROL_NOT_READY_NO_MESSAGE_SENT" &&
            attempt.memberSnapshot?.service == w.provider && run?.stopRequested != true && !NSApp.isHidden),
          w.result == nil, attempt.resultHash == nil, (w.files ?? []).isEmpty, w.instructionFile == nil,
          let pane = channels[channelKey(attempt.role, w.provider)], !pane.web.isLoading,
          pane.window?.isKeyWindow == false,
          NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome)?.absoluteString == w.targetURL
    else { return nil }
    return w
  }
  private func inspectUnsentDraftOnce(_ id: String) {
    guard lastDraftRepair != id, let w = autoRepairable(id) else { return }
    lastDraftRepair = id
    repairingDraft = id
    recoveryStep = id
    recoveryState = "checkingConnection"
    publish()
    invokeWeb(id, w, inspect: true, checkDraft: true)
  }

  private func resumeGeneratedText(_ a: TeamAttempt, _ w: WebHandoffReceipt, replaceMarker: Bool) throws {
    guard storageOK, !checking, recoveryProbe == nil, missingGeneratedFile(w), retainedAttempt?.id == a.id,
          recoveryStep == a.id, recoveryState == (replaceMarker ? "retainedExact" : "retainedEmpty"),
          let m = a.memberSnapshot, run?.members.contains(m) == true, run?.conversation?.stoppedByUser == false,
          let pane = channels[channelKey(a.role,w.provider)], !pane.web.isLoading,
          NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome)?.absoluteString == w.targetURL,
          isRoomWebTarget(pane.web.url, member: m, home: pane.serviceHome)
    else { throw TeamError.wrongVersion }
    var text = w
    text.teamWireVersion = 1
    text.resumeDraft = false
    text.state = "draft"
    text.inspection = replaceMarker ? "INLINE_AFTER_MISSING_CONTROL" : "INLINE_AFTER_EMPTY_CONFIRMED"
    text.dispatchReason = "PREPARING_DRAFT_NO_MESSAGE_SENT"
    run!.attempts[run!.attempts.count - 1].web = text
    run!.state = "running"; run!.reason = ""
    recoveryState = ""; recoveryStep = ""; notice = ""
    try persist()
    invokeWeb(a.id, text, inspect: false)
    startRoomTimer(); publish()
  }

  // An older application could try to put a complete base64 demo library
  // in a review attachment. Offer a smaller attachment only before upload,
  // never for a possible send. Keep the original receipt as a separate record.
  private func sourceReviewAvailable(_ a: TeamAttempt, _ w: WebHandoffReceipt) -> Bool {
    guard managed, w.provider == "Claude", w.needsAttachmentControl,
          w.instructionFile != nil, (w.files ?? []).isEmpty, w.resolvedURL == nil, w.result == nil,
          a.state == "intent", a.assignment?.kind == "review", let c = run?.conversation,
          !c.stoppedByUser, c.held.isEmpty, c.queue.isEmpty, c.writeIntent == nil,
          let revision = c.publishedFiles, revision.id == c.revisions.last?.id,
          revision.digest == a.assignment?.frozen, revision.round == a.assignment?.round,
          c.mismatchedRevision == nil, revision.deliveryManifest != nil,
          let step = a.assignment, !c.isReviewSupplement(step.message),
          revision.files.keys.contains(where: { $0.lowercased().hasSuffix(".b64") })
    else { return false }
    return w.text.utf8.count > revision.files.values.reduce(0) { $0 + $1.utf8.count }
  }

  private func continueSourceReview(_ a: TeamAttempt, _ old: WebHandoffReceipt, replacing: Bool) throws {
    guard storageOK, !checking, recoveryProbe == nil, retainedAttempt?.id == a.id,
          recoveryStep == a.id, recoveryState == (replacing ? "retainedExact" : "retainedEmpty"),
          sourceReviewAvailable(a, old), var r = run, var chat = r.conversation,
          let step = a.assignment, let v = chat.publishedFiles, let member = a.memberSnapshot,
          r.members.contains(member), let pane = channels[channelKey(a.role, old.provider)], !pane.web.isLoading,
          NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome)?.absoluteString == old.targetURL,
          isRoomWebTarget(pane.web.url, member: member, home: pane.serviceHome),
          try chat.prompt(for: step, members: r.members, keepAssetsLocal: false) == old.text
    else { throw TeamError.wrongVersion }
    try checkVisibleRevision(v)
    let source = try chat.prompt(for: step, members: r.members)
    guard source.utf8.count < old.text.utf8.count else { throw TeamError.wrongVersion }
    r.attempts[r.attempts.count - 1].state = "unsent"
    chat.queue.insert(step, at: 0)
    r.conversation = chat; r.state = "running"; r.reason = ""; r.next = step.member
    let current = try r.begin(source)
    var w = WebHandoffReceipt(source: old.source, message: current.id, text: source, hash: current.inputHash,
      provider: old.provider, targetPane: old.targetPane, targetURL: old.targetURL, binding: old.binding)
    w.teamWireVersion = 2; w.sharedBrowserProfile = old.sharedBrowserProfile
    guard w.instructionFile != nil else { throw TeamError.wrongVersion }
    w.state = "draft"; w.mayHaveSent = false; w.dispatchReason = "PREPARING_DRAFT_NO_MESSAGE_SENT"
    if replacing { w.inspection = "LOCAL_ASSET_REVIEW_REPLACES_MARKER" }
    r.attempts[r.attempts.count - 1].web = w
    r.attempts[r.attempts.count - 1].observedWebSelection = a.observedWebSelection
    run = r; recoveryState = ""; recoveryStep = ""; notice = ""
    try persist()
    invokeWeb(current.id, w, inspect: false)
    startRoomTimer(); publish()
  }

  func restoreEmptyDraft(_ id: String) throws {
    guard let a = retainedAttempt, a.id == id, var w = a.web, !checking,
      recoveryStep == id, recoveryState == "retainedEmpty", (w.files ?? []).isEmpty
    else { throw TeamError.wrongVersion }
    if missingGeneratedFile(w) {
      try resumeGeneratedText(a, w, replaceMarker: false); return
    }
    if sourceReviewAvailable(a, w) {
      try continueSourceReview(a, w, replacing: false); return
    }
    if managed, run?.conversation?.isReviewSupplement(a.assignment?.message ?? "") != true, w.teamWireVersion == 1, w.prefersInstructionFile, !inlineTeamText(w) {
      w.teamWireVersion = 2
      run!.attempts[run!.attempts.count - 1].web = w
      try persist()
    }
    recoveryState = "checkingConnection"; publish()
    invokeWeb(id, w, inspect: false, restoreDraft: true)
  }

  // The owner may leave an inconclusive planning request in history and use
  // a separately queued instruction. Keeping the receipt prevents replay.
  private var nextInstructionAfterUnknown: TeamAssignment? {
    guard let a = inspectableAttempt, let w = a.web, w.mayHaveSent == true,
          a.state != "sent", w.state != "sent", a.resultHash == nil,
          a.assignment?.kind == "coordinate", recoveryStep == a.id,
          ["retainedEmpty", "retainedPartial"].contains(recoveryState), !checking, recoveryProbe == nil,
          let next = run?.conversation?.queue.first, next.kind == "coordinate",
          next.message != a.assignment?.message, next.instruction != a.assignment?.instruction,
          let pane = channels[channelKey(a.role, w.provider)],
          let actual = NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome),
          Self.conversation(actual, service: w.provider),
          actual == receiptDestination(w, home: pane.serviceHome) else { return nil }
    return next
  }

  func leaveUnconfirmedPlanning(step: String, nextID: String) throws {
    guard let next = nextInstructionAfterUnknown, next.id == nextID,
          let attempt = inspectableAttempt, attempt.id == step else { throw TeamError.wrongVersion }
    try changeRoom { r in
      guard r.pending?.id == step else { throw TeamError.wrongVersion }
      let index = r.attempts.count - 1
      r.attempts[index].state = "leftUnconfirmed"
      r.state = "paused"; r.reason = "reviewerUnavailable"
    }
    observingWeb = nil; observationDeadline = nil
    try checkRoomConnection(step: next.id)
  }

  func retryRetainedDraft(_ id: String) throws {
    guard let a = inspectableAttempt, a.id == id, let w = a.web, !checking, recoveryStep == id else { throw TeamError.wrongVersion }
    let rejectedDraft = recoveryState == "rejectedDraftReady" && w.dispatchReason == "ACCOUNT_SWITCH_REJECTED" &&
      w.resolvedURL == nil && (w.files ?? []).isEmpty && w.instructionFile == nil
    guard rejectedDraft || (retainedAttempt?.id == id && recoveryState == "retainedExact") else { throw TeamError.wrongVersion }
    if missingGeneratedFile(w) {
      try resumeGeneratedText(a, w, replaceMarker: true); return
    }
    if sourceReviewAvailable(a, w) {
      try continueSourceReview(a, w, replacing: true); return
    }
    if w.instructionFile != nil || !(w.files ?? []).isEmpty {
      guard let member = a.memberSnapshot, member.service == w.provider else { throw TeamError.wrongVersion }
      guard let pane = channels[channelKey(a.role, w.provider)],
            let destination = receiptDestination(w, home: pane.serviceHome),
            NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome) == destination
      else {
        try checkRoomConnection(step: id)
        return
      }
      showMemberWindow(pane, member: member)
    }
    let repairFile = !rejectedDraft && w.instructionFile != nil && w.mayHaveSent == false
    try submitVerifiedDraft(id, w, repairFile: repairFile)
  }

  func continueDraftInMemberWindow(_ id: String) throws {
    guard let a = retainedAttempt, a.id == id, let w = a.web, !checking, recoveryProbe == nil,
          run?.conversation?.stoppedByUser == false,
          roomRecovery["state"] as? String == "sendControlUnavailable" else { throw TeamError.wrongVersion }
    let pane = channel(a.role, w.provider)
    guard let destination = receiptDestination(w, home: pane.serviceHome),
          NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome) == destination else {
      try checkRoomConnection(step: id)
      return
    }
    openMember(a.role)
    // The same receipt still owns the exact text and any attachments. Resume
    // rechecks them after presentation, then waits for one enabled site control.
    try submitVerifiedDraft(id, w)
  }

  private func submitVerifiedDraft(_ id: String, _ receipt: WebHandoffReceipt, repairFile: Bool = false, existingUploadOnly: Bool = false) throws {
    guard run?.pending?.id == id, run?.stopRequested != true, !checking else { throw TeamError.wrongVersion }
    var w = receipt
    w.dispatchReason = receipt.dispatchReason == "ACCOUNT_SWITCH_REJECTED" ? "RESUBMIT_REJECTED_DRAFT" : nil
    if repairFile { w.dispatchReason = "REATTACH_VERIFIED_INSTRUCTION" }
    // Persist uncertainty before the website can receive a click, including across a crash.
    w.resumeDraft = true
    w.mayHaveSent = true
    w.updatedAt = Date().timeIntervalSince1970
    w.state = "sending"
    observingWeb = nil
    recoveryState = ""; recoveryStep = ""; notice = ""
    run!.attempts[run!.attempts.count - 1].web = w
    run!.state = "running"; run!.reason = ""
    try persist()
    observationDeadline = Date().addingTimeInterval(15)
    invokeWeb(id, w, inspect: false, continueOriginalUpload: existingUploadOnly)
    startRoomTimer(); publish()
  }
  var roomRecovery: [String: Any] {
    if let a = inspectableAttempt, let w = a.web {
      let uncertain = w.mayHaveSent == true
      let sent = a.state == "sent" && w.resolvedURL != nil
      let state: String
      if recoveryStep == a.id, !recoveryState.isEmpty { state = recoveryState }
      else if sent { state = "webReplyPending" }
      else if w.dispatchReason == "ACCOUNT_SWITCH_REJECTED" { state = "webAccountChanged" }
      else if w.dispatchReason == "PROVISIONAL_USER_ECHO" { state = "provisionalEcho" }
      else if uncertain { state = "unconfirmed" }
      else if w.needsAttachmentControl { state = "attachmentControlUnavailable" }
      else if w.hasRetainedDraft, w.instructionFile != nil,
              ["UPLOAD_NOT_CONFIRMED_NO_MESSAGE_SENT", "UPLOADED_FILE_NOT_VISIBLE_NO_MESSAGE_SENT"].contains(w.dispatchReason ?? "") {
        state = "attachmentPreviewPending"
      }
      else if w.dispatchReason == "UPLOAD_CONTROL_CHANGED_NO_MESSAGE_SENT" && !uncertain { state = "uploadControlChanged" }
      else if w.dispatchReason == "EXACT_SEND_CONTROL_NOT_READY_NO_MESSAGE_SENT" { state = "sendControlUnavailable" }
      else { state = w.dispatchReason == "DRAFT_CHECK_TIMED_OUT_NO_MESSAGE_SENT" ? "draftPreparationDelayed" : "retainedDraft" }
      return ["confirmedSent":sent, "step":a.id, "member":a.role, "provider":w.provider, "retained":!uncertain,
              "sendControl":w.sendControlStatus ?? "",
              "checked":recoveryStep == a.id ? recoveryChecked : 0,
              "canUseText":missingGeneratedFile(w), "reviewSourceOnly":sourceReviewAvailable(a,w),
              "requiresUpload":w.instructionFile != nil || !(w.files ?? []).isEmpty || w.needsAttachmentControl, "uncertain":uncertain, "nextInstruction":nextInstructionAfterUnknown?.id ?? "", "state":state]
    }
    guard let t = recoveryTarget else { return [:] }
    let current = recoveryStep == t.step.id && checkedMember == t.member
    let state = current && !recoveryState.isEmpty ? recoveryState : run!.reason
    return ["step": t.step.id, "member": t.member.role, "provider": t.member.service,
            "checkQueuedHome": !current && canResumeUnsent(t.step),
            "state": state == "otherRoomDraft" && savedDraftMarker == nil ? "webDraft" : state,
            "checked": current ? recoveryChecked : 0,
            "expected": t.member.model, "observed": current ? checkedSelection : "",
            "hasBoundChat": run?.attempts.contains(where: { $0.role == t.member.role && $0.web?.provider == t.member.service && $0.web?.resolvedURL != nil }) == true,
            "duplicates": run?.conversation?.queuedCopies(of: t.step).count ?? 0]
  }

  // WebKit can finish navigating before the website mounts these controls.
  // Login, model mismatches, limits and user drafts still surface immediately.
  private static let memberLoadGrace: TimeInterval = 90
  private func waitingForWebsiteControls(_ status: String, since: Date) -> Bool {
    let elapsed = Date().timeIntervalSince(since)
    // Public pages may briefly show a security interstitial while loading.
    // Observe only. Never interact with the verification control or send
    // while it is present. Keep a real challenge visible and actionable.
    if status == "webVerification" { return elapsed < 12 }
    // After a cold reopen the signed-in composer can appear several seconds
    // before its pinned model selector mounts. A default is never permission
    // to send to a different model. Reobserve before offering a change.
    if status == "webDefaultOnly" { return elapsed < 12 }
    return ["webLoading", "webComposer", "webSelection"].contains(status) && elapsed < Self.memberLoadGrace
  }

  private func inspectRoomWebsite(_ member: TeamMember, done: @escaping (String, String) -> Void) {
    let key = channelKey(member.role, member.service)
    let pane = channel(member.role, member.service)
    savedDraftMarker = nil
    if pane.web.url == nil && !pane.web.isLoading {
      prepareChannel(member.role, member.service)
    }
    guard let url = pane.web.url else { done("webLoading", ""); return }
    let home = pane.serviceHome
    let authHosts = ["ChatGPT":["auth.openai.com","auth0.openai.com"], "Claude":["platform.claude.com"]]
    let authPath = url.path.split(separator:"/").contains { ["auth","login","signin","sign_in","signup"].contains($0.lowercased()) }
    if url.scheme == "https", let host = url.host,
       (host == home.host && authPath || (authHosts[member.service] ?? []).contains(host) && (authPath || member.service == "ChatGPT")) {
      done("webLogin", ""); return
    }
    guard url.scheme == home.scheme, url.host == home.host, url.port == home.port,
          url.user == nil, url.password == nil else { done("webUnavailable", ""); return }
    pane.web.callAsyncJavaScript("return window.twosProviderDOM?.teamConnection?.(true) || {}",
      arguments: [:], in: nil, in: NativeWorkbench.handoffWorld) { [weak self, weak pane] reply in
      guard let self, let pane, self.channels[key] === pane, pane.web.url == url,
            case .success(let raw) = reply, let observation = raw as? [String: Any],
            let status = observation["state"] as? String else { done("webLoading", ""); return }
      if pane.web.isLoading && ["webComposer","webSelection","webUnavailable"].contains(status) {
        done("webLoading", ""); return
      }
      if ["webReady","webDefault"].contains(status), !self.isRoomWebTarget(url, member: member, home: home) {
        done("reviewerChat", ""); return
      }
      if status == "webDraft", ["ChatGPT","Claude"].contains(member.service), url == home,
         self.isRoomWebTarget(url, member: member, home: home), !self.legacyChannel(member.role, member.service),
         let marker = observation["handoff"] as? String, UUID(uuidString: marker) != nil,
         let hash = self.otherRoomHomeDraftHash?(marker, nil) {
        pane.web.callAsyncJavaScript("return await window.twosProviderDOM?.savedHomeDraftMatches(id,hash)",
          arguments:["id":marker,"hash":hash], in:nil, in:NativeWorkbench.handoffWorld) { [weak self] result in
          guard let self, self.channels[key] === pane, pane.web.url == url,
            case .success(let raw) = result, raw as? Bool == true else { done("webDraft",""); return }
          // Shared sign-in may also restore the homepage composer from a
          // completed turn. Retire only an unchanged, fully receipted TWOS
          // copy, never an outstanding draft or an uncertain delivery.
          guard self.managed, self.storageOK, let live = self.run, live.state == "running",
                live.pending == nil, live.stopRequested != true,
                let c = live.conversation, !c.stoppedByUser, let step = c.queue.first,
                step.member == member.role, live.members.contains(member), self.recoveryProbe != nil,
                self.releasedHomeCopyForStep != step.id, !self.releasingSavedDraft,
                self.otherRoomHomeDraftHash?(marker, member.service) == hash,
                pane.window?.isKeyWindow == false, !pane.web.isLoading,
                self.isRoomWebTarget(url, member: member, home: home) else {
            self.savedDraftMarker = marker; done("otherRoomDraft",""); return
          }
          self.releasedHomeCopyForStep = step.id
          self.releasingSavedDraft = true
          let render = member.service == "Claude" && pane.window?.isVisible == false &&
            pane.window?.isMiniaturized == false && !NSApp.isHidden
          if render { pane.window?.orderBack(nil) }
          pane.web.callAsyncJavaScript("return await window.twosProviderDOM?.savedHomeDraftMatches(id,hash,true)",
            arguments:["id":marker,"hash":hash], in:nil, in:NativeWorkbench.handoffWorld) { [weak self] response in
            if render && pane.window?.isKeyWindow == false { pane.window?.orderOut(nil) }
            guard let self else { return }
            self.releasingSavedDraft = false
            guard self.channels[key] === pane, pane.web.url == url,
                  self.run?.conversation?.queue.first?.id == step.id,
                  self.run?.state == "running", self.run?.stopRequested != true,
                  case .success(let value) = response, value as? Bool == true else {
              self.savedDraftMarker = marker; done("otherRoomDraft",""); return
            }
            // The next ordinary tick must observe a ready empty editor, the
            // approved model and the right destination before any dispatch.
            self.savedDraftMarker = nil
            done("webLoading","")
          }
        }
        return
      }
      let model = observation["model"] as? String ?? ""
      if status == "webReady" {
        guard !model.isEmpty, model.utf8.count <= 160 else { done("webSelection", ""); return }
        done(member.followsWebsite || member.acceptsSelection(model) ? "webReady" : "webMismatch", model)
      } else if status == "webDefault" {
        done(member.followsWebsite ? "webReady" : "webDefaultOnly", "")
      } else {
        done(["webLogin","webAccountNotice","webVerification","webComposer","webSelection","webBusy","webLimit","webDraft"].contains(status) ? status : "webUnavailable", "")
      }
    }
  }

  // A local member with no chosen model acquires the provider default when
  // its first turn starts. Only accept this exact, already-recorded transition.
  // A real edit, even to another member, still needs an explicit continuation.
  private func sameDispatchRoster(_ step: TeamAssignment, member: TeamMember, run r: TeamRun) -> Bool {
    guard let c = r.conversation, let input = c.inputs.first(where: { $0.id == step.message }),
          input.members.count == r.members.count, input.members.contains(member) else { return false }
    if input.members == r.members { return true }
    guard c.rosterChanges?.contains(where: { $0.time >= input.time }) != true else { return false }
    for (original, active) in zip(input.members,r.members) where original != active {
      guard original.service == "Codex", original.model.isEmpty, !active.model.isEmpty,
            active.role != member.role else { return false }
      var selected = original
      selected.model = active.model
      guard selected == active, r.attempts.contains(where: {
        $0.memberSnapshot == active && $0.assignment?.message == step.message &&
        $0.web == nil && $0.state == "completed" && $0.thread != nil
      }) else { return false }
    }
    return true
  }

  private func canFinishOnReturn(_ a: TeamAttempt, _ w: WebHandoffReceipt, _ pane: NativeWorkbench) -> Bool {
    guard managed, storageOK, let r = run, r.pendingDecision == nil, r.stopRequested != true,
          let chat = r.conversation, !chat.stoppedByUser, chat.held.isEmpty, chat.writeIntent == nil,
          let member = a.memberSnapshot, r.members.contains(member),
          let step = a.assignment, step.member == member.role,
          !chat.answers.contains(where: { $0.assignment.id == step.id }),
          retainedAttempt?.id == a.id, retainedAttempt?.web?.id == w.id, a.state == "intent",
          w.mayHaveSent == false, w.resolvedURL == nil, w.result == nil, a.resultHash == nil,
          w.dispatchReason != "ACCOUNT_SWITCH_REJECTED", (w.files ?? []).isEmpty,
          !sourceReviewAvailable(a, w), !missingGeneratedFile(w), !pane.web.isLoading,
          let target = receiptDestination(w, home: pane.serviceHome),
          NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome) == target
    else { return false }
    if let frozen = step.frozen {
      guard let revision = chat.revisions.last, revision.digest == frozen, revision.round == step.round,
            (try? checkVisibleRevision(revision)) != nil else { return false }
    }
    return true
  }

  func inspectStoredDraftOnSelection() {
    guard managed, storageOK, !checking, recoveryProbe == nil, let a = retainedAttempt,
          let w = a.web, w.resolvedURL == nil, w.result == nil,
          run?.conversation?.stoppedByUser == false, inspectedStoredDraft != a.id,
          recoveryStep != a.id, let member = a.memberSnapshot, run?.members.contains(member) == true,
          channels[channelKey(a.role,w.provider)]?.window?.isKeyWindow != true else { return }
    inspectedStoredDraft = a.id
    try? checkRoomConnection(step: a.id)
  }

  func checkRoomConnection(step: String, openSentConversation: Bool = false, resumeQueued: Bool = false) throws {
    if let a = inspectableAttempt, a.id == step, let w = a.web {
      guard !checking, recoveryProbe == nil else { return }
      let pane = channel(a.role, w.provider)
      guard let target = receiptDestination(w, home: pane.serviceHome) else { throw TeamError.wrongVersion }
      let token = UUID()
      recoveryProbe = token; recoveryState = "checkingConnection"; recoveryStep = step; recoveryChecked = 0; notice = ""; publish()
      let current = { self.recoveryProbe == token && self.inspectableAttempt?.id == step }
      func finish(_ status: String) {
        guard current() else { return }
        self.recoveryProbe = nil; self.recoveryState = status; self.recoveryChecked = Date().timeIntervalSince1970; self.publish()
      }
      var navigated = false
      func checkPage() {
        guard current() else { return }
        let actual = NativeWorkbench.restorableURL(pane.web.url, service: pane.serviceHome)
        // A new conversation may have acquired its provider URL after the send.
        // In that case inspect only, and require the exact handoff echo to bind it.
        let emerging = w.resolvedURL == nil && target.path == pane.serviceHome.path &&
          actual.map { Self.conversation($0, service: w.provider) } == true
        if pane.web.isLoading {
          DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { checkPage() }
        } else if actual == target || emerging || (w.resolvedURL == nil && target == pane.serviceHome &&
          w.provider == "ChatGPT" && NativeWorkbench.provisionalChatGPTPage(pane.web.url, service: pane.serviceHome)) {
          self.recoveryProbe = nil
          // Restored provider pages can defer mounting old messages until their
          // window is presented. Only present the original URL on an explicit click.
          if openSentConversation, a.state == "sent", let bound = w.resolvedURL, bound == actual?.absoluteString,
             let member = a.memberSnapshot {
            self.showMemberWindow(pane, member: member)
          }
          self.invokeWeb(step, w, inspect: true, checkDraft: true, continueOnReturn: resumeQueued)
        } else if !navigated {
          navigated = true
          self.navigateRoomPane(pane, to: target, current: current) { ok in
            if ok { DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { checkPage() } }
            else { finish("preserveMemberWindow") }
          }
        } else { finish("retainedCheck") }
      }
      DispatchQueue.main.asyncAfter(deadline: .now()+18) { finish("retainedCheck") }
      checkPage()
      return
    }
    guard let target = recoveryTarget, target.step.id == step else { throw TeamError.wrongVersion }
    if recoveryProbe != nil, recoveryStep == step, checkedMember == target.member { return }
    let token = UUID(), member = target.member
    checkedMember = member
    recoveryProbe = token; recoveryStep = step; recoveryState = "checkingConnection"; recoveryChecked = 0
    notice = ""; publish()
    func finish(_ state: String, observed: String = "") {
      guard self.recoveryProbe == token else { return }
      self.recoveryProbe = nil
      guard let live = self.recoveryTarget, live.step.id == step, live.member == member else {
        self.recoveryState = ""; self.publish(); return
      }
      self.checkedSelection = observed
      self.recoveryState = state; self.recoveryChecked = Date().timeIntervalSince1970
      // Returning from a member window can continue an untouched, queued
      // assignment. Never infer permission for a possibly sent operation.
      if resumeQueued, state == "webReady", let r = self.run, let c = r.conversation,
         c.queue.first?.id == step, !c.stoppedByUser, c.queuedCopies(of: live.step).isEmpty,
         !r.attempts.contains(where: { $0.assignment?.id == step }),
         self.sameDispatchRoster(live.step, member: member, run: r) {
        do { try self.continueRoomConnection(step: step, skipCopies: false); return }
        catch { self.notice = (error as? TeamError)?.rawValue ?? "storage" }
      }
      self.publish()
    }
    let started = Date()
    let deadline = started.addingTimeInterval(Self.memberLoadGrace)
    if member.service != "Codex" { channel(member.role, member.service).scheduleTeamPage(for: Self.memberLoadGrace) }
    var navigationRequested = false
    func probe() {
      guard self.recoveryProbe == token, let current = self.recoveryTarget,
            current.step.id == step, current.member == member else { finish("webUnavailable"); return }
      if member.service == "Codex" {
        if self.codex.connected && !self.codex.connecting {
          let model = member.model.isEmpty
            ? (self.codex.modelCatalog.first(where: { $0["isDefault"] as? Bool == true }) ?? self.codex.modelCatalog.first)?["model"] as? String
            : member.model
          let ready = model.map { self.codex.modelIDs.contains($0) } == true
          finish(ready ? "webReady" : "codexUnavailable"); return
        }
        if !self.codex.connecting { finish("codexUnavailable"); return }
      } else {
        self.inspectRoomWebsite(member) { status, observed in
          guard self.recoveryProbe == token else { return }
          if status == "reviewerChat", !navigationRequested {
            navigationRequested = true
            let pane = self.channel(member.role, member.service)
            let target = self.lastRoomConversation(role: member.role, service: member.service, home: pane.serviceHome) ?? pane.serviceHome
            self.navigateRoomPane(pane, to: target, current: {
              self.recoveryProbe == token && self.recoveryTarget?.step.id == step && self.recoveryTarget?.member == member
            }) { ok in
              if ok { DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { probe() } }
              else { finish("preserveMemberWindow") }
            }
          } else if Date() < deadline && (status == "webLoading" || self.waitingForWebsiteControls(status, since: started)) {
            DispatchQueue.main.asyncAfter(deadline: .now()+0.4) { probe() }
          } else { finish(status, observed: observed) }
        }
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now()+0.4) { probe() }
    }
    if member.service == "Codex", !codex.connected, !codex.connecting { codex.connectSelectedPane() }
    DispatchQueue.main.asyncAfter(deadline: .now() + (member.service == "Codex" ? 18 : Self.memberLoadGrace)) { [weak self] in
      if self?.recoveryProbe == token { finish(member.service == "Codex" ? "codexUnavailable" : "webUnavailable") }
    }
    probe()
  }

  private func canResumeUnsent(_ step: TeamAssignment) -> Bool {
    guard let r = run, ["otherRoomDraft","webUnavailable","webLoading","webComposer"].contains(r.reason),
          r.pending == nil, r.retryableUnsentAssignment == nil, r.stopRequested != true,
          let c = r.conversation, c.queue.first?.id == step.id, !c.stoppedByUser,
          c.queuedCopies(of: step).isEmpty, recoveryProbe == nil else { return false }
    return !r.attempts.contains { $0.assignment?.id == step.id }
  }
  func resumeUnsentHomeStep(_ id: String) throws {
    guard let target = recoveryTarget, target.step.id == id, canResumeUnsent(target.step)
    else { throw TeamError.wrongVersion }
    try resumeRoom()
  }

  func continuePastSavedDraft(step: String) throws {
    guard !releasingSavedDraft, let t = recoveryTarget, t.step.id == step,
      roomRecovery["state"] as? String == "otherRoomDraft", let marker = savedDraftMarker,
      ["ChatGPT","Claude"].contains(t.member.service), !legacyChannel(t.member.role,t.member.service),
      let hash = otherRoomHomeDraftHash?(marker, nil) else { throw TeamError.wrongVersion }
    let pane = channel(t.member.role,t.member.service)
    guard pane.web.url == pane.serviceHome,
      isRoomWebTarget(pane.web.url, member:t.member, home:pane.serviceHome) else { throw TeamError.wrongVersion }
    releasingSavedDraft = true
    if t.member.service == "Claude" { showMemberWindow(pane, member: t.member) }
    pane.web.callAsyncJavaScript("return await window.twosProviderDOM?.savedHomeDraftMatches(id,hash,true)",
      arguments:["id":marker,"hash":hash], in:nil, in:NativeWorkbench.handoffWorld) { [weak self] result in
      guard let self else { return }
      self.releasingSavedDraft = false
      guard let current = self.recoveryTarget, current.step.id == step, current.member == t.member,
        self.channels[self.channelKey(t.member.role,t.member.service)] === pane else { return }
      guard case .success(let raw) = result, raw as? Bool == true else {
        self.savedDraftMarker = nil; self.recoveryStep = step; self.checkedMember = t.member
        self.recoveryState = "webDraft"
        if case .success(let value) = result, let detail = value as? String,
           ["previewUnavailable","previewCloseUnavailable","previewMismatch","draftChanged"].contains(detail) {
          self.notice = detail
        }
        self.showRoom?(); self.publish(); return
      }
      // Ordinary dispatch rechecks the current room, recipient and composer. The original
      // room and its uncertain receipt are never modified or resubmitted by this action.
      self.savedDraftMarker = nil
      self.showRoom?()
      do {
        if self.run?.conversation?.queuedCopies(of: current.step).isEmpty == false {
          try self.checkRoomConnection(step: step)
        } else {
          try self.resumeRoom()
        }
      } catch { self.fail((error as? TeamError)?.rawValue ?? "webUnavailable") }
    }
  }

  func openAssignedConversation(step: String) throws {
    guard let t = recoveryTarget, t.step.id == step, recoveryStep == step,
      checkedMember == t.member, recoveryState == "reviewerChat" else { throw TeamError.wrongVersion }
    let pane = channel(t.member.role, t.member.service), original = pane.web.url
    guard let bound = lastRoomConversation(role: t.member.role, service: t.member.service, home: pane.serviceHome)
      else { throw TeamError.wrongVersion }
    pane.web.evaluateJavaScript("window.twosProviderDOM?.navigationSafety()", in: nil, in: NativeWorkbench.handoffWorld) { [weak self] result in
      guard let self, self.recoveryTarget?.step.id == step, self.recoveryTarget?.member == t.member,
        self.recoveryState == "reviewerChat", pane.web.url == original else { return }
      guard case .success(let raw) = result, let state = raw as? [String:Any],
        state["state"] as? String == "idle", state["hasDraft"] as? Bool == false else {
        self.recoveryState = "preserveMemberWindow"; self.publish(); return
      }
      pane.start(embedded: true, navigateTo: bound)
      self.openMember(t.member.role)
    }
  }

  func useCheckedSelection(step: String, observed: String) throws {
    guard let t = recoveryTarget, t.step.id == step, recoveryStep == step,
          t.member == checkedMember, recoveryProbe == nil, observed == checkedSelection,
          (recoveryState == "webMismatch" && !observed.isEmpty ||
           recoveryState == "webDefaultOnly" && observed.isEmpty) else { throw TeamError.wrongVersion }
    // Recheck the exact member/step before allowing Continue. Never send from this action.
    try changeRoom { r in
      var roster = r.members
      guard let index = roster.firstIndex(of: t.member) else { throw TeamError.wrongVersion }
      roster[index].model = observed
      roster[index].effort = nil
      try r.updateChatRoster(roster)
    }
    try checkRoomConnection(step: step)
  }

  func continueRoomConnection(step: String, skipCopies: Bool) throws {
    guard let t = recoveryTarget, t.step.id == step, recoveryStep == step,
          checkedMember == t.member, recoveryState == "webReady", recoveryProbe == nil else { throw TeamError.wrongVersion }
    if skipCopies {
      try changeRoom { r in r.conversation?.skipQueuedCopies(of: t.step) }
    }
    try resumeRoom()
  }

  private func liveLocalObservation(_ a: TeamAttempt, _ submission: CodexSubmission?) -> CodexRunObservation? {
    guard managed, codex.connected, !codex.uncertain, let record = submission,
      record.state == "running", record.id == a.clientID, record.id == codex.activeSubmission,
      record.sourceContentHash == a.inputHash, let thread = a.thread, record.thread == thread,
      thread == codex.threadID, let turn = record.turn, turn == codex.turnID,
      let observation = codex.telemetry.runs[thread + "/" + turn],
      observation.thread == thread, observation.turn == turn, observation.state == "running",
      !observation.terminal else { return nil }
    return observation
  }

  var roomNotice: String {
    guard notice.isEmpty, run?.state == "running", let a = run?.pending, let id = a.clientID,
          let live = liveLocalObservation(a, codex.ledger.submissions.first { $0.id == id }) else { return notice }
    if live.serviceInterrupted == true { return "localServiceInterrupted" }
    if Date().timeIntervalSince1970 - live.lastActivity >= 600 { return "localUpdateDelayed" }
    return notice
  }
  var availableModels:[[String:Any]] {codex.modelCatalog}
  func setupRoom(_ r:TeamRun) throws {
    guard managed,storageOK,run==nil,r.conversation != nil else {throw TeamError.storage}
    run=r;try persist()
  }
  func changeRoom(_ body:(inout TeamRun)throws->Void)throws {
    guard managed,storageOK,var r=run else{throw TeamError.storage}
    try body(&r);run=r;try persist();publish()
  }
  func adoptWebSelection(_ id: String) {
    guard let current = run, let member = current.members.first(where: { $0.role == id }),
      member.service != "Codex" else { return }
    inspectModel(id, member.service) { [weak self] value in
      guard let self, self.run?.id == current.id, self.run?.members.first(where: { $0.role == id }) == member else { return }
      guard !value.isEmpty, value.utf8.count <= 160 else { self.notice = "reviewerUnavailable"; self.publish(); return }
      do {
        try self.changeRoom { r in
          var roster = r.members
          guard let i = roster.firstIndex(of: member) else { throw TeamError.wrongVersion }
          roster[i].model = value
          roster[i].effort = nil
          try r.updateChatRoster(roster)
        }
        self.notice = ""
      } catch { self.notice = (error as? TeamError)?.rawValue ?? "storage" }
      self.publish()
    }
  }
  private func attachRoomReturn(to window: NSWindow?, member: String) {
    guard let window else { return }
    let english = translate("Back") == "Back"
    let local = run?.members.first(where: { $0.role == member })?.service == "Codex"
    let label = local ? (english ? "Back to team chat" : "返回团队群聊")
                      : (english ? "Back to chat · Check and continue" : "返回群聊，检查并继续")
    let button: NSButton
    if let existing = window.titlebarAccessoryViewControllers.compactMap({ $0.view as? NSButton })
      .first(where: { $0.action == #selector(returnFromMember(_:)) }) {
      button = existing
    } else {
      button = NSButton(title: label, target: self, action: #selector(returnFromMember(_:)))
      let accessory = NSTitlebarAccessoryViewController()
      accessory.layoutAttribute = .right
      accessory.view = button
      window.addTitlebarAccessoryViewController(accessory)
    }
    button.title = label
    button.identifier = NSUserInterfaceItemIdentifier(member)
    button.sizeToFit()
  }
  @objc private func returnFromMember(_ sender: NSButton) {
    showRoom?()
    if let a = inspectableAttempt, a.role == sender.identifier?.rawValue {
      try? checkRoomConnection(step: a.id, resumeQueued: true)
    } else if let t = recoveryTarget, t.member.role == sender.identifier?.rawValue {
      try? checkRoomConnection(step: t.step.id, resumeQueued: true)
    }
  }
  // Build the room's decision from the live request, never from historical telemetry.
  var roomApprovalRequests: [[String: Any]] {
    guard managed, let r = run, let a = r.pending, a.memberSnapshot?.service == "Codex",
          r.state == "running", !codex.uncertain, codex.connected,
          let client = a.clientID, codex.activeSubmission == client,
          let thread = a.thread, thread == codex.threadID, let turn = codex.turnID else { return [] }
    return codex.approvals.keys.sorted().compactMap { key in
      guard let request = codex.approvals[key], let params = request["params"] as? [String: Any],
            params["threadId"] as? String == thread, params["turnId"] as? String == turn else { return nil }
      var payload = codex.approvalPayload(key, request)
      payload["attempt"] = a.id
      return payload
    }
  }

  func decideRoomRequest(_ args: [String: Any]) throws {
    guard let step = args["step"] as? String, let key = args["key"] as? String,
          let decision = args["decision"] as? String,
          let item = roomApprovalRequests.first(where: { $0["attempt"] as? String == step && $0["key"] as? String == key }),
          item["answering"] as? Bool == false, item["method"] as? String != "item/tool/requestUserInput",
          (item["decisions"] as? [String])?.contains(decision) == true else { throw TeamError.wrongVersion }
    codex.answer(["key": key, "decision": decision])
    publish()
  }

  func openMember(_ id:String) {
    guard let m=run?.members.first(where:{$0.role==id}) else{return}
    if m.service=="Codex" {
      if !codex.connected && !codex.connecting {codex.connectSelectedPane()}
      startRoomTimer()
      if codexWindow==nil {
        let w=NSWindow(contentRect:NSRect(x:0,y:0,width:800,height:620),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        w.isReleasedWhenClosed=false;w.contentView=codex.web;codexWindow=w
      }
      if !roomApprovalRequests.isEmpty {
        for item in roomApprovalRequests { codex.emit("approval", item) }
        codex.emit("focusApproval")
      }
      attachRoomReturn(to: codexWindow, member: id)
      codexWindow?.title="AI Team · Codex";codexWindow?.makeKeyAndOrderFront(nil)
    } else {
      prepareChannel(id,m.service)
      showMemberWindow(channel(id,m.service), member: m)
    }
  }
  private func showMemberWindow(_ pane: NativeWorkbench, member: TeamMember) {
    pane.window?.title = "TWOS · " + (member.displayName ?? member.role) + " · " + member.service
    attachRoomReturn(to: pane.window, member: member.role)
    pane.showWindow(nil)
    pane.window?.makeKeyAndOrderFront(nil)
  }
  func startRoomTimer() {
    guard managed,timer==nil,storageOK else{return}
    let t=Timer(timeInterval:1,repeats:true){[weak self] _ in self?.tick()}
    timer=t;RunLoop.main.add(t,forMode:.common)
  }
  func stopRoom() {
    if run?.participants != nil {
      run?.state = "stopping"; run?.stopRequested = true; run?.reason = "stopped"
      run?.conversation?.stoppedByUser = true
      do { try persist() } catch { publish(); return }
      for worker in workers.values where worker.run?.state != "completed" { worker.stopRoom() }
      startRoomTimer(); publish(); return
    }
    safariVisit = nil
    safariState = ""
    repairingDraft = nil
    guard var r=run else{return}
    reconnectingLocalAttempt = nil
    recoveryProbe = nil; recoveryState = ""; recoveryStep = ""; awaitingSelection = nil; notice = ""
    if r.pending != nil || ["running","paused"].contains(r.state) {stop();publish();return}
    r.conversation?.queue=[];r.conversation?.stoppedByUser=true;r.state="stopped";r.stopRequested=true;r.reason="stopped"
    run=r;try? persist();publish()
  }
  func rereadRoomReply(_ id: String) throws {
    guard let a = run?.unappliedWebReply, a.id == id, let receipt = a.web,
          let original = a.replyText, let dest = a.thread, let turn = a.turn, let home = TeamMember.homes[receipt.provider].flatMap(URL.init(string:)),
          let target = receiptDestination(receipt, home: home), target.absoluteString == dest,
          evidenceCheck == nil else { throw TeamError.wrongVersion }
    let token = UUID(), deadline = Date().addingTimeInterval(15)
    evidenceCheck = token
    notice = "readingOriginalReply"
    publish()
    func current() -> Bool { self.storageOK && self.run?.unappliedWebReply?.id == id && self.evidenceCheck == token }
    func done(_ reason: String) {
      guard self.evidenceCheck == token else { return }
      self.evidenceCheck = nil; self.notice = reason; self.publish()
    }
    // The recorded reply is already bound to this exact request, provider thread and turn.
    // A newer decoder can recover it even while the website is signed out or still loading.
    func apply(_ body: String, turn updatedTurn: String) throws {
      try self.changeRoom { r in
        guard r.unappliedWebReply?.id == id else { throw TeamError.wrongVersion }
        let i = r.attempts.count - 1
        r.attempts[i].originalIncompleteReply = original
        r.attempts[i].originalIncompleteTurn = turn
        r.attempts[i].state = "sent"; r.attempts[i].web?.result = body
        try r.receive(id: id, text: body, actual: a.model, source: a.source, thread: dest, turn: updatedTurn)
      }
      try self.publishRoomFiles()
      done(""); self.startRoomTimer()
    }
    do {
      try apply(original, turn: turn)
      return
    } catch {
      // A successful decode followed by a storage failure must never be applied twice.
      guard current() else { done(""); self.fail((error as? TeamError)?.rawValue ?? "storage"); return }
    }
    let pane = channel(a.role, receipt.provider)
    DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self] in
      guard let self, self.evidenceCheck == token else { return }
      done("originalReplyUnavailable")
    }
    func inspect() {
      guard current() else { done(""); return }
      guard Date() < deadline else { done("originalReplyUnavailable"); return }
      if pane.web.isLoading || pane.web.url == nil {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: inspect); return
      }
      guard NativeWorkbench.restorableURL(pane.web.url, service: home) == target else {
        done("originalReplyUnavailable"); return
      }
      var request = receipt.request(inspectOnly: true)
      request["teamReview"] = true; request["allowTeamMode"] = true; request["inspectionURL"] = dest
      if turn.hasPrefix("rendered-turn-v2:") { request["previousRenderedBody"] = a.replyText }
      pane.webTransfer(request) { response in
        guard current() else { done(""); return }
        if let state = response["state"] as? String, ["sent", "busy", "unknown"].contains(state),
           NativeWorkbench.restorableURL(pane.web.url, service: home) == target {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: inspect)
          return
        }
        guard response["state"] as? String == "reply",
              response["conversationURL"] as? String == dest,
              let updatedTurn = response["replyMessage"] as? String,
              updatedTurn == turn || (updatedTurn.hasPrefix("rendered-turn-v2:") && response["previousRenderedIdentity"] as? String == turn),
              let body = response["reply"] as? String,
              body.hasPrefix(original) else {
          done("originalReplyUnavailable"); return
        }
        do { try apply(body, turn: updatedTurn) }
        catch {
          if current() { done("replyStillIncomplete") }
          else { done(""); self.fail((error as? TeamError)?.rawValue ?? "storage") }
        }
      }
    }
    if NativeWorkbench.restorableURL(pane.web.url, service: home) == target {
      inspect()
    } else {
      navigateRoomPane(pane, to: target, current: current) { ok in
        if ok { inspect() } else { done("originalReplyUnavailable") }
      }
    }
  }

  func retryInvalidReply(_ id: String) throws {
    try changeRoom { r in
      guard let a = r.unappliedWebReply ?? r.retryableContribution, a.id == id, let old = a.assignment,
            var c = r.conversation, old.round == c.round,
            !c.queue.contains(where: { $0.id == old.id }),
            c.inputs.contains(where: { $0.id == old.message }),
            old.frozen == nil || old.frozen == c.revisions.last?.digest else { throw TeamError.wrongVersion }
      var next = old
      next.id = UUID().uuidString
      c.queue.insert(next, at: 0); r.conversation = c; r.selectNextChatStep()
    }
    evidenceCheck = nil; notice = ""; startRoomTimer()
  }

  func resumeRoom()throws {
    if let r = run, r.participants != nil {
      guard r.stopRequested != true, r.conversation?.stoppedByUser == false else { throw TeamError.wrongVersion }
      run?.state = "running"; run?.reason = ""
      try persist(); try advanceSharedWork()
      startRoomTimer(); publish(); return
    }
    if managed, let current = run, current.reason == "changedDirectory",
       run?.conversation?.reconnectOutput(room: current.folder, at: directory) == true {
      try persist()
    }
    guard var r=run,let c=r.conversation else{throw TeamError.storage}
    recoveryState = ""; recoveryStep = ""; recoveryProbe = nil; recoveryChecked = 0
    notice = ""; awaitingSelection = nil
    if let a=r.pending {
      if let w=a.web {restoreReviewer(w,role:a.role);observingWeb=a.id;r.state="paused"}
      else {
        if !codex.connected || codex.connecting {
          reconnectingLocalAttempt = a.id
          notice = "reconnectingLocal"
          codex.connectSelectedPane()
          startRoomTimer(); publish(); return
        }
        reconnectingLocalAttempt = nil
        if let thread=a.thread {if thread != codex.threadID {codex.selectThread(thread)} else if codex.uncertain {codex.reconcileDelivery()}}
        r.state=r.stopRequested==true ? "stopping":"running"
        if r.state == "running" { r.reason = "" }
      }
      observationDeadline=Date().addingTimeInterval(15);notice="reconciling"
    } else {
      guard !c.stoppedByUser else{throw TeamError.wrongVersion}
      if let a = r.unappliedLocalDelivery, let text = a.replyText,
         let thread = a.thread, let turn = a.turn {
        guard let folder = boundBuildFolder(a, thread: thread, turn: turn) else { throw TeamError.changedDirectory }
        try r.receiveChat(a, text, buildFolder: folder)
        run = r
        try persist()
      } else if let assignment = r.retryableUnsentAssignment {
        r.conversation?.queue.insert(assignment,at:0);run=r;try persist()
      } else if r.state=="blocked" && c.queue.isEmpty {
        throw TeamError.invalidReply
      }
      if r.reason=="codexUnavailable",!codex.connected,!codex.connecting {codex.connectSelectedPane()}
      try publishRoomFiles()
      r=run ?? r
      if let c=r.conversation,let v=c.revisions.last,c.mismatchedRevision==v.id {
        try checkVisibleRevision(v);r.conversation?.mismatchedRevision=nil
        if ["fileConflict","changedDirectory"].contains(c.issue ?? "") {r.conversation?.issue=nil}
      }
      r.selectNextChatStep()
    }
    run=r;try persist();startRoomTimer();publish()
  }
  private func prepareRoomStep(_ r:inout TeamRun,member:TeamMember)->Bool {
    guard let c=r.conversation, let step=c.queue.first else{fail("wrongVersion");return false}
    if step.kind == "verify", !c.permitsLocalCommands(step, members: r.members) {
      r.conversation?.queue.removeFirst()
      r.conversation?.issue = "localChecksUnavailable"
      r.selectNextChatStep()
      run = r; try? persist(); publish()
      return false
    }
    do {
      if ["review", "verify"].contains(step.kind) {
        try publishRoomFiles()
        guard let v=run?.conversation?.revisions.last, v.digest==step.frozen else{throw TeamError.wrongVersion}
        try checkVisibleRevision(v)
        r=run ?? r
      }
    } catch {fail((error as? TeamError)?.rawValue ?? "storage");return false}
    if member.service=="Codex" {
      // Account authentication precedes model/list. Until finishConnection,
      // the catalog is either empty or from the preceding transport. Leave
      // this assignment queued for the room timer and the connection timeout.
      if codex.connecting || codex.connectAfterClosing { return false }
      if !codex.connected {
        if codex.connectionError.isEmpty {codex.connectSelectedPane()} else {fail("codexUnavailable")}
        return false
      }
      if member.model.isEmpty {
        guard let row=codex.modelCatalog.first(where:{$0["isDefault"] as? Bool==true}) ?? codex.modelCatalog.first,
          let m=row["model"] as? String, !m.isEmpty,let i=r.members.firstIndex(where:{$0.role==member.role}) else{
          fail("codexUnavailable");return false
        }
        r.members[i].model=m
        if let grant = step.checkGrant, grant.member == member {
          r.conversation?.queue[0].checkGrant = TeamCheckGrant(member: r.members[i], revision: grant.revision, review: grant.review)
        }
        run=r;try? persist();return false
      }
      do {
        let attachments=try imageAttachments(message:step.message)
        guard codex.validateModel(member.model,effort:member.effort ?? "",attachments:attachments) else{
          fail(attachments.isEmpty ? "codexUnavailable":"attachmentUnsupported");return false
        }
      } catch {fail("attachmentUnsupported");return false}
    } else {
      // All managed web work checks the current member window before creating
      // an intent. Reading the visible picker is independent of having a login.
      let key = r.id + "/" + step.id
      if awaitingSelection?.member != key {
        channel(member.role, member.service).scheduleTeamPage(for: Self.memberLoadGrace)
        lastWebsiteWait = nil
        awaitingSelection = (key, Date()); notice = "checkingConnection"; publish()
      }
      if let wait = awaitingSelection, Date().timeIntervalSince(wait.since) >= Self.memberLoadGrace {
        recoveryProbe = nil; awaitingSelection = nil; fail(lastWebsiteWait ?? "webUnavailable"); return false
      }
      if lastWebsiteWait == "webComposer" || lastWebsiteWait == "webLoading" || lastWebsiteWait == "webSelection" {
        paintWaitingClaudeEditor(member, key: key)
      }
      if recoveryProbe != nil { return false }
      let token = UUID()
      recoveryProbe = token
      inspectRoomWebsite(member) { [weak self] status, selection in
        guard let self, self.recoveryProbe == token else { return }
        self.recoveryProbe = nil
        guard let live = self.run, live.state == "running", live.pending == nil,
              live.conversation?.queue.first?.id == step.id,
              live.members.first(where: { $0.role == member.role }) == member else { return }
        self.lastWebsiteWait = status == "webReady" ? nil : status
        if status == "webLoading" { return }
        if let wait = self.awaitingSelection, wait.member == key,
           self.waitingForWebsiteControls(status, since: wait.since) { return }
        self.awaitingSelection = nil
        if self.receiptWindowAttempt == key { self.finishReceiptPaint() }
        guard status == "webReady" else {
          self.checkedMember = member; self.recoveryStep = step.id
          self.checkedSelection = selection; self.recoveryState = status
          self.recoveryChecked = Date().timeIntervalSince1970
          self.fail(status); return
        }
        self.notice = ""
        self.dispatchWeb(member: member, selection: selection)
      }
      return false
    }
    return true
  }
  func validateForAcceptance(_ v: TeamFileRevision) throws {
    do { try checkVisibleRevision(v) }
    catch let problem as TeamError where problem == .fileConflict || problem == .changedDirectory {
      try changeRoom { r in
        r.conversation?.mismatchedRevision = v.id
        r.conversation?.issue = problem.rawValue
        r.state = "paused"
        r.reason = problem.rawValue
      }
      throw problem
    }
  }
  private func measuredDelivery(_ c: TeamConversation, revision v: TeamFileRevision,
                                extending prior: TeamFileRevision?,
                                preserving frozen: TeamDeliveryManifest? = nil) throws -> TeamDeliveryManifest {
    guard let folder = c.output else { throw TeamError.outputNeeded }
    var origins = [String:(String,String)]()
    for (path, content) in v.files {
      origins[path] = (NativeCodex.digest(try TeamArtifacts.payload(content, path: path)), v.digest)
    }
    if let frozen {
      for (path, entry) in frozen.files where origins[path] == nil {
        origins[path] = (entry.sha256, entry.contentRevision)
      }
    } else if let prior {
      // Only inherit this room's previously frozen artifacts still owned in this output.
      let previous = prior.deliveryManifest
      if let previous, previous.folder == folder {
        for (path, entry) in previous.files where origins[path] == nil && c.ownedFiles[path] != nil {
          origins[path] = (entry.sha256, entry.contentRevision)
        }
      } else if previous == nil {
        for (path, content) in prior.files where origins[path] == nil && c.ownedFiles[path] != nil {
          origins[path] = (NativeCodex.digest(try TeamArtifacts.payload(content, path: path)), prior.digest)
        }
      }
    }
    var files = [String: TeamDeliveryEntry]()
    for (path, origin) in origins {
      guard let owned = c.ownedFiles[path], owned.hash == origin.0 else { throw TeamError.fileConflict }
      let bytes = try TeamArtifacts.verifiedContents(path, owner: owned, in: folder)
      files[path] = TeamDeliveryEntry(sha256: owned.hash, bytes: bytes.count, contentRevision: origin.1)
    }
    if let frozen, files != frozen.files { throw TeamError.wrongVersion }
    return TeamDeliveryManifest(folder: folder, files: files)
  }

  func recheckDeliveredFiles(_ review: String) throws {
    try changeRoom { r in
      guard let a = r.reviewNeedingFileEvidence, a.id == review, let previousStep = a.assignment,
            var c = r.conversation, let last = c.revisions.indices.last else { throw TeamError.wrongVersion }
      let v = c.revisions[last]
      let prior = v.files.isEmpty ? c.publishedFiles : c.revisions.dropLast().last
      let manifest = try measuredDelivery(c, revision: v, extending: prior)
      c.revisions[last].deliveryManifest = manifest
      let step = TeamAssignment(message: previousStep.message, member: previousStep.member, kind: "review",
        instruction: "Recheck the outstanding findings using the TWOS verifiedDeliveryFiles manifest. Inspect the frozen submission, prior assessment and delivered file hashes.", round: previousStep.round, frozen: v.digest)
      _ = try c.prompt(for: step, members: r.members)
      c.queue.append(step)
      c.issue = nil
      r.conversation = c
      r.selectNextChatStep()
    }
    startRoomTimer()
  }

  func cancelBrowserEvidence() {
    guard safariVisit != nil else { return }
    safariVisit = nil; safariState = ""; publish()
  }

  private func returnObservation(_ note: String, audience: TeamReviewAudience, review: String, zh: Bool) throws {
    guard let delivery = run?.conversation?.publishedFiles, delivery.safariObservation == nil,
          delivery.reviewAttempt == review, run?.reviewAudience == audience else { throw TeamError.wrongVersion }
    try checkVisibleRevision(delivery)
    try changeRoom { live in
      guard var chat = live.conversation, let i = chat.revisions.indices.last,
            chat.revisions[i].id == audience.revision, live.reviewAudience == audience else { throw TeamError.wrongVersion }
      let input = TeamDraft(text: note)
      let originalLanguage = chat.language
      try chat.submit(input, members: live.members, language: zh ? "zh-CN" : "en",
                      reviewAudience: audience, fromSafari: true)
      chat.language = originalLanguage
      chat.revisions[i].safariObservation = input.key
      chat.issue = nil
      live.conversation = chat
      live.selectNextChatStep()
    }
    startRoomTimer()
  }

  // The operator chooses a tab and port; no URL from a model is ever visited.
  // No server commands, network probes, keystrokes, screenshots or page text.
  func requestSiteEvidence(revision: String, review: String, window: NSWindow, zh: Bool) throws {
    guard managed, storageOK, safariVisit == nil, let r = run, let audience = r.reviewAudience,
          audience.revision == revision, r.needsRunningSite,
          let v = r.conversation?.publishedFiles, v.reviewAttempt == review,
          v.safariObservation == nil, let folder = v.deliveryManifest?.folder,
          folder == r.conversation?.output else { throw TeamError.wrongVersion }
    try checkVisibleRevision(v)
    guard AXIsProcessTrusted() else { safariState = "safariPermission"; publish(); return }
    let alert = NSAlert()
    alert.messageText = zh ? "仅观察 Safari 的本机网站" : "Observe one local site in Safari"
    alert.informativeText = zh
      ? "请在 Safari 打开这份成果，输入 http://127.0.0.1: 后的端口号。允许后，在该窗口按审核要求操作，完成后返回本群。TWOS 将自动把时间、页面结构变化和控件统计发给原协调人和审核者。不收集正文、地址、键盘输入或截图。限 10 分钟。"
      : "Open this delivery in Safari and enter the port after http://127.0.0.1:. After allowing, complete the requested steps there. Returning to this chat submits the time, interface changes and control counts to the original coordinator and reviewer. No page text, addresses, keystrokes or screenshots. Ten-minute limit."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 26))
    field.placeholderString = zh ? "本机端口号" : "Local port number"
    alert.accessoryView = field
    alert.addButton(withTitle: zh ? "允许观察并在返回时提交" : "Observe and submit on return")
    alert.addButton(withTitle: zh ? "取消" : "Cancel")
    let token = UUID()
    safariVisit = token
    alert.beginSheetModal(for: window) { [weak self, weak window] response in
      guard let self, self.safariVisit == token else { return }
      guard response == .alertFirstButtonReturn else { self.cancelBrowserEvidence(); return }
      let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let port = UInt16(value), String(port) == value, port >= 1024,
            let browser = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari")
              .first(where: { TeamSafariTarget.isSystemBrowser($0.bundleURL) }),
            self.run?.reviewAudience == audience, self.run?.members == r.members,
            self.run?.conversation?.publishedFiles?.reviewAttempt == review,
            browser.activate(options: [.activateIgnoringOtherApps]) else {
        self.safariState = "safariUnreadable"; self.safariVisit = nil; self.publish(); return
      }
      self.safariState = "safariObserving"; self.publish()
      let pid = browser.processIdentifier
      DispatchQueue.global(qos: .userInitiated).async { [weak self, weak window] in
        let result = TeamSiteReader.observe(pid: pid, port: port, zh: zh) {
          DispatchQueue.main.sync {
            guard let self, let window, self.safariVisit == token, self.storageOK,
                  let live = self.run, live.reviewAudience == audience, live.id == r.id, live.members == r.members,
                  live.conversation?.output == folder, live.conversation?.publishedFiles?.reviewAttempt == review,
                  live.conversation?.publishedFiles?.safariObservation == nil,
                  !browser.isTerminated else { return .cancel }
            return window.isKeyWindow && NSApp.isActive ? .returned : .observe
          }
        }
        DispatchQueue.main.async { [weak self, weak window] in
          guard let self, self.safariVisit == token else { return }
          self.safariVisit = nil; self.safariState = ""
          defer { self.publish() }
          guard let result, window?.isKeyWindow == true, self.run?.id == r.id, self.run?.members == r.members,
                self.run?.conversation?.output == folder else { self.safariState = "safariUnreadable"; return }
          do { try self.returnObservation(result, audience: audience, review: review, zh: zh) }
          catch { self.safariState = (error as? TeamError)?.rawValue ?? "storage" }
        }
      }
    }
  }

  // A Safari visit is a scoped, read-only workbench task, never a shell
  // command from a review. No page contents, paths or window titles go out.
  func collectSafariEvidence(revision: String, review: String, path: String, zh: Bool) throws {
    guard managed, storageOK, safariVisit == nil, let r = run, let audience = r.reviewAudience,
          audience.revision == revision, r.safariEvidencePage == path,
          let c = r.conversation, let v = c.publishedFiles, v.reviewAttempt == review,
          let folder = c.output, let owner = c.ownedFiles[path], let bytes = v.deliveryManifest?.files[path],
          owner.hash == bytes.sha256, !path.isEmpty else { throw TeamError.wrongVersion }
    try checkVisibleRevision(v)
    let file = try TeamArtifacts.visible(path, owner: owner, in: folder)
    guard AXIsProcessTrusted() else { safariState = "safariPermission"; publish(); return }
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari"),
          TeamSafariTarget.isSystemBrowser(app) else {
      safariState = "safariUnavailable"; publish(); return
    }
    let token = UUID()
    safariVisit = token
    safariState = "safariObserving"
    publish()
    let options = NSWorkspace.OpenConfiguration()
    options.activates = true
    options.addsToRecentItems = false
    NSWorkspace.shared.open([file], withApplicationAt: app, configuration: options) { [weak self] browser, error in
      guard let self, self.safariVisit == token else { return }
      guard error == nil, let browser, browser.bundleIdentifier == "com.apple.Safari",
            TeamSafariTarget.isSystemBrowser(browser.bundleURL) else {
        self.safariVisit = nil; self.safariState = "safariUnavailable"; self.publish(); return
      }
      let pid = browser.processIdentifier
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let result = TeamSafariReader.observe(pid: pid, file: file) {
          DispatchQueue.main.sync {
            guard let self, self.safariVisit == token, self.storageOK,
                  let live = self.run, live.id == r.id, live.members == r.members,
                  live.reviewAudience == audience, live.safariEvidencePage == path,
                  live.conversation?.publishedFiles?.reviewAttempt == review,
                  live.conversation?.output == folder,
                  live.conversation?.ownedFiles[path] == owner,
                  let actual = try? TeamArtifacts.verifiedContents(path, owner: owner, in: folder)
            else { return false }
            return NativeCodex.digest(actual) == owner.hash
          }
        }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.safariVisit == token else { return }
          self.safariVisit = nil
          self.safariState = ""
          defer { self.publish() }
          guard self.storageOK, let current = self.run, current.id == r.id, current.members == r.members,
                current.reviewAudience == audience, current.safariEvidencePage == path,
                let delivery = current.conversation?.publishedFiles, delivery.reviewAttempt == review,
                delivery.deliveryManifest?.folder == folder, current.conversation?.ownedFiles[path] == owner
          else { return }
          guard let result else { self.safariState = "safariUnreadable"; return }
          do {
            try self.returnObservation(result.summary(hash: owner.hash, zh: zh),
                                       audience: audience, review: review, zh: zh)
          } catch { self.safariState = (error as? TeamError)?.rawValue ?? "storage" }
        }
      }
    }
  }

  func checkVisibleRevision(_ v:TeamFileRevision)throws {
    guard let c=run?.conversation else{throw TeamError.storage}
    if v.files.isEmpty {
      // The review of a text-only follow-up may include an earlier delivery.
      // Recheck those same files before accepting its conclusions.
      if let published = c.publishedFiles { try checkVisibleRevision(published) }
      return
    }
    guard let f=c.output else{throw TeamError.outputNeeded}
    if let manifest = v.deliveryManifest {
      guard manifest.folder == f else { throw TeamError.changedDirectory }
      for (path, content) in v.files {
        guard let entry = manifest.files[path], entry.contentRevision == v.digest,
              entry.sha256 == NativeCodex.digest(try TeamArtifacts.payload(content, path:path)) else { throw TeamError.fileConflict }
      }
      for (path, entry) in manifest.files {
        guard let owned = c.ownedFiles[path], owned.hash == entry.sha256 else { throw TeamError.fileConflict }
        let bytes = try TeamArtifacts.verifiedContents(path, owner: owned, in: f)
        guard bytes.count == entry.bytes else { throw TeamError.fileConflict }
      }
      return
    }
    for (name,text) in v.files {
      guard let file=c.ownedFiles[name],file.hash==NativeCodex.digest(try TeamArtifacts.payload(text,path:name)) else {throw TeamError.fileConflict}
      _=try TeamArtifacts.visible(name,owner:file,in:f)
    }
  }
  func publishRoomFiles()throws {
    guard var r=run,var c=r.conversation,let index=c.revisions.lastIndex(where:{ !$0.files.isEmpty }) else{return}
    let v=c.revisions[index]
    guard let output=c.output else{throw TeamError.outputNeeded}
    if c.publishedRevision==v.id {return}
    // The folder selection has already been published. Refresh the room with
    // the file ownership that actually reached disk, including partial writes.
    defer { publish() }
    let relocated = v.deliveryManifest.flatMap { $0.folder != output ? $0 : nil }
    var bodies = v.files
    if let relocated {
      for (path, entry) in relocated.files {
        let source = c.revisions.last { $0.digest == entry.contentRevision }
        guard let body = source?.files[path],
              let encoded = try? TeamArtifacts.payload(body,path:path), encoded.count == entry.bytes,
              NativeCodex.digest(encoded) == entry.sha256,
              bodies[path] == nil || (v.digest == entry.contentRevision && bodies[path] == body)
        else { throw TeamError.wrongVersion }
        bodies[path] = body
      }
      guard bodies.count == relocated.files.count else { throw TeamError.wrongVersion }
    }
    func record()throws {r.conversation=c;run=r;try persist()}
    if let intent=c.writeIntent {
      try TeamArtifacts.commit(intent,in:output);c.ownedFiles[intent.path]=intent.file;c.writeIntent=nil;try record()
    }
    for (n,body) in bodies.sorted(by:{$0.key<$1.key}) {
      if let old=c.ownedFiles[n],old.hash==NativeCodex.digest(try TeamArtifacts.payload(body,path:n)) {
        _=try TeamArtifacts.visible(n,owner:old,in:output);continue
      }
      let intent=try TeamArtifacts.stage(body,path:n,in:output,previous:c.ownedFiles[n])
      c.writeIntent=intent;try record()
      try TeamArtifacts.commit(intent,in:output)
      c.ownedFiles[n]=intent.file;c.writeIntent=nil;try record()
    }
    let previous = c.revisions[..<index].last { $0.id == c.publishedRevision }
    let base = previous.flatMap { prior in
      c.publishedRevision == prior.id && (v.round == prior.round || !Set(v.files.keys).isDisjoint(with: prior.files.keys)) ? prior : nil
    }
    let manifest = try measuredDelivery(c, revision: v, extending: base, preserving: relocated)
    c.revisions[index].deliveryManifest = manifest
    c.publishedRevision=v.id;try record()
  }
  private func executionScratch()throws->CodexDirectory {
    guard let uuid=run?.id,UUID(uuidString:uuid) != nil else{throw TeamError.storage}
    // Foundation can retain Darwin's /var alias. Resolve the existing system
    // temporary root before applying the same strict no-symlink ancestry check.
    guard let real=realpath(FileManager.default.temporaryDirectory.path,nil) else{throw TeamError.changedDirectory}
    let temp=URL(fileURLWithPath:String(cString:real),isDirectory:true);free(real)
    let p=temp.appendingPathComponent("twos-team-turns-"+uuid,isDirectory:true)
    try NativeWorkbench.safeDirectory(p)
    let info=try nativePathMetadata(p.path)
    guard info.st_uid==getuid(),info.st_mode & 0o077==0 else{throw TeamError.changedDirectory}
    return try NativeCodex.inspectDirectory(p.path,isolated:true)
  }
  private func checkedBlob(_ id:String,hash:String)throws->Data {
    guard UUID(uuidString:id) != nil else{throw TeamError.attachmentUnsupported}
    let data=try WebTransferFile.read((contributionHost?.directory ?? directory).appendingPathComponent("attachments/"+id))
    guard NativeCodex.digest(data)==hash else{throw TeamError.wrongVersion}
    return data
  }
  private func images(_ a:TeamAttempt)->[TeamAttachmentRef] {
    guard let step=a.assignment,let c=run?.conversation else{return []}
    return c.inputs.first(where:{$0.id==step.message})?.attachments.filter{$0.mime.hasPrefix("image/")} ?? []
  }
  private func codexImages(_ a:TeamAttempt)throws->[CodexAttachment] {
    guard let step=a.assignment else{return []}
    return try imageAttachments(message:step.message)
  }
  private func imageAttachments(message:String)throws->[CodexAttachment] {
    let files=run?.conversation?.inputs.first(where:{$0.id==message})?.attachments.filter{$0.mime.hasPrefix("image/")} ?? []
    return try files.map {f in let d=try checkedBlob(f.id,hash:f.hash)
      return CodexAttachment(id:f.id,name:f.name,mime:f.mime,base64:d.base64EncodedString(),transportVersion:3,coverage:"image_full",sourceBytes:f.size,sourceHash:f.hash)}
  }
  private func webImages(_ a:TeamAttempt)throws->[WebTransferFile] {
    try images(a).map {f in _=try checkedBlob(f.id,hash:f.hash)
      return WebTransferFile(id:f.id,name:f.name,mime:f.mime,size:f.size,hash:f.hash,source:"team:"+a.id)}
  }
}

extension TeamWorkspace {
  func steerIfBound(_ key:String)throws {
    guard managed,var r=run,var c=r.conversation,r.state=="running",!c.stoppedByUser,
      let active=r.pending,active.memberSnapshot?.service=="Codex",
      ["coordinate","direct","consult","build"].contains(active.assignment?.kind ?? ""),
      let input=c.inputs.first(where:{$0.id==key}),input.attachments.isEmpty,
      // A pending all-member turn must never be consumed as one Codex steer.
      let q=c.queue.firstIndex(where:{$0.message==key && $0.member==active.role && $0.kind != "parallel"}),
      let thread=active.thread,thread==codex.threadID,let turn=codex.turnID,
      codex.controlledThreads.contains(thread),!codex.uncertain,!codex.stopRequested,
      let source=codex.ledger.submissions.first(where:{$0.id==active.clientID && $0.id==codex.activeSubmission && $0.thread==thread && $0.turn==turn}),
      codex.draftAttachments.isEmpty,c.supplements?.contains(where:{$0.member==active.role && $0.message==key}) != true,
      let item=codex.makeSubmission(text:input.text,model:source.model,effort:source.effort,mode:"steer")
    else{return}
    let entry=TeamSupplement(message:key,member:active.role,attempt:active.id,thread:thread,turn:turn,client:item.id,state:"intent")
    c.queue.remove(at:q);c.supplements=(c.supplements ?? [])+[entry];r.conversation=c;run=r;try persist()
    guard codex.acceptSubmission(item) else {
      fail("unconfirmed");return
    }
    codex.steer(item);refreshSupplements()
  }
  private func refreshSupplements() {
    guard var r=run,var c=r.conversation,var list=c.supplements else{return}
    var changed=false
    for i in list.indices where ["intent","queued","sending","accepted","unknown"].contains(list[i].state) {
      let s=list[i]
      guard let native=codex.ledger.submissions.first(where:{$0.id==s.client && $0.thread==s.thread && ($0.turn==s.turn || $0.turn==nil)})
      else{continue}
      if list[i].state != native.state {list[i].state=native.state;changed=true}
    }
    if changed {c.supplements=list;r.conversation=c;run=r;try? persist();publish()}
  }
}


private enum TeamSafariTarget {
  // Launch Services can return the application symlink while the live process
  // points into a mounted system Cryptex. Require the same system bundle.
  static func isSystemBrowser(_ location: URL?) -> Bool {
    guard let location, location.isFileURL else { return false }
    let system = URL(fileURLWithPath: "/Applications/Safari.app", isDirectory: true)
    return location.resolvingSymlinksInPath().standardizedFileURL.path ==
      system.resolvingSymlinksInPath().standardizedFileURL.path
  }

  // Safari may expose the URL only on its web area. An absent AXDocument
  // is not positive evidence. A conflicting document or an AX failure vetoes
  // the observation. Both readers still require the single bound web area.
  static func permitsDocument(_ window: AXUIElement, matches: (CFTypeRef?) -> Bool) -> Bool {
    var document: CFTypeRef?
    switch AXUIElementCopyAttributeValue(window, "AXDocument" as CFString, &document) {
    case .noValue, .attributeUnsupported: return true
    case .success: return matches(document)
    default: return false
    }
  }
  static func belongsToWindow(_ area: AXUIElement, _ window: AXUIElement) -> Bool {
    var owner: CFTypeRef?
    guard AXUIElementCopyAttributeValue(area, "AXWindow" as CFString, &owner) == .success,
          let owner, CFGetTypeID(owner) == AXUIElementGetTypeID() else { return false }
    return CFEqual(owner, window)
  }
}

// Measure only the focused tab of the deliberately selected loopback site.
// Count structure, never the names of files, media, labels or user input.
private enum TeamSiteReader {
  enum Status { case observe, returned, cancel }
  private struct View: Equatable {
    var headings = 0, buttons = 0, media = 0, forms = 0, dialogs = 0, sliders = 0
  }
  static func observe(pid: pid_t, port: UInt16, zh: Bool, status: () -> Status) -> String? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    func value(_ n: AXUIElement,_ key: String) -> CFTypeRef? {
      var item: CFTypeRef?
      return AXUIElementCopyAttributeValue(n, key as CFString, &item) == .success ? item : nil
    }
    func allowed(_ data: CFTypeRef?) -> Bool {
      guard let url = (data as? URL) ?? (data as? String).flatMap(URL.init(string:)) else { return false }
      return url.scheme == "http" && url.host == "127.0.0.1" && url.port == Int(port) &&
        url.user == nil && url.password == nil && url.query == nil && (url.path.isEmpty || url.path == "/")
    }
    var boundWindow: AXUIElement?, boundTab: AXUIElement?
    func focusedWindow() -> AXUIElement? {
      guard value(app, "AXFrontmost") as? Bool == true, let raw = value(app, "AXFocusedWindow"),
            CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
      let window = raw as! AXUIElement
      guard TeamSafariTarget.permitsDocument(window, matches: allowed),
            boundWindow.map({ CFEqual($0,window) }) ?? true else { return nil }
      return window
    }
    let began = ProcessInfo.processInfo.systemUptime
    func sample() -> View? {
      guard let window = focusedWindow() else { return nil }
      var stack = [(window,false)], area: AXUIElement?, items = 0, view = View()
      let deadline = ProcessInfo.processInfo.systemUptime + 2
      while let (node,inside) = stack.popLast() {
        items += 1
        guard items <= 6000, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        if items.isMultiple(of: 64), focusedWindow().map({CFEqual(window,$0)}) != true { return nil }
        guard let role = value(node,"AXRole") as? String else { continue }
        if role == "AXWebArea" {
          if inside { continue }
          guard area == nil, allowed(value(node,"AXURL")), TeamSafariTarget.belongsToWindow(node,window),
                value(node,"AXBusy") as? Bool != true,
                boundTab.map({CFEqual(node,$0)}) ?? true else { return nil }
          area = node
        } else if inside {
          switch role {
          case "AXHeading": view.headings += 1
          case "AXButton","AXCheckBox","AXRadioButton": view.buttons += 1
          case "AXImage","AXVideo": view.media += 1
          case "AXTextField","AXDateTimeArea","AXTextArea": view.forms += 1
          case "AXSlider": view.sliders += 1
          case "AXGroup":
            if value(node,"AXSubrole") as? String == "AXApplicationDialog" { view.dialogs += 1 }
          default: break
          }
        } else if ["AXToolbar","AXTabGroup","AXSheet","AXMenu","AXDrawer"].contains(role) { continue }
        if let children = value(node,"AXChildren") as? [AXUIElement] {
          guard children.count + stack.count <= 6000 else { return nil }
          stack.append(contentsOf: children.map { ($0,inside || role == "AXWebArea") })
        }
      }
      guard let area, allowed(value(area,"AXURL")), focusedWindow().map({CFEqual($0,window)}) == true,
            view != View() else { return nil }
      boundWindow = window; boundTab = area
      return view
    }
    var prior: View?, observations = 0, changes = 0, dialogs = 0, media = 0, sliders = 0, forms = 0
    var last = began
    while ProcessInfo.processInfo.systemUptime - began < 600 {
      Thread.sleep(forTimeInterval: 0.55)
      let now = ProcessInfo.processInfo.systemUptime
      switch status() {
      case .cancel: return nil
      case .returned:
        if observations == 0 && now - began < 3 { continue }
        guard observations >= 2, changes > 0, now - last <= 12 else { return nil }
        let date = ISO8601DateFormatter().string(from: Date())
        if zh {
          return "TWOS 于 \(date) 观察了操作者指定的 Safari 本机回环站点。在同一窗口和页面采样 \(observations) 次，观察到 \(changes) 次控件数量变化。单次最多见到 \(media) 个图像或视频元素、\(dialogs) 个弹窗、\(forms) 个编辑字段和 \(sliders) 个滑块。仅记录可见结构，未核实服务端对应版本、媒体内容、播放、保存或具体操作是否成功。请逐项复核。"
        }
        return "At \(date) TWOS observed the operator-selected loopback site in the same Safari window and tab. \(observations) samples showed \(changes) changes in control counts. Peak counts were \(media) image or video elements, \(dialogs) dialogs, \(forms) editable fields and \(sliders) sliders. Structure only. Server revision, media contents, playback, persistence and successful actions were not established. Review each requirement separately."
      case .observe:
        if let current = autoreleasepool(invoking: sample) {
          observations += 1
          if let prior, prior != current { changes += 1 }
          dialogs = max(dialogs,current.dialogs); media = max(media,current.media)
          sliders = max(sliders,current.sliders); forms = max(forms,current.forms)
          prior = current; last = now
        } else if now - last > (observations == 0 ? 15 : 60) { return nil }
      }
    }
    return nil
  }
}

private struct TeamSafariReader: Equatable {
  var text = 0, headings = 0, tables = 0, links = 0, images = 0, buttons = 0
  var internalTargets = 0, activated = 0, fragmentObserved = 0
  func summary(hash: String, zh: Bool) -> String {
    let counts = zh
      ? "文本节点 \(text)，标题 \(headings)，表格 \(tables)，链接 \(links)，图像 \(images)，按钮 \(buttons)"
      : "\(text) text nodes, \(headings) headings, \(tables) tables, \(links) links, \(images) images, \(buttons) buttons"
    let when = ISO8601DateFormatter().string(from: Date())
    if zh {
      let navigation = "找到 \(internalTargets) 个不同的页内目标，实际点击 \(activated) 个，观察到 \(fragmentObserved) 次对应的地址片段变化。"
      return "TWOS 于 \(when) 在 Apple Safari 前台窗口两次读到同一份本地 HTML 的页面结构（SHA-256 \(hash)）。\(counts)。\(navigation)未核实所有链接、视觉排版、表格滚动、媒体导入、播放或后端。请对照原要求复核。"
    }
    let navigation = "Of \(internalTargets) distinct same-page targets, TWOS activated \(activated) links and observed \(fragmentObserved) corresponding URL fragment changes."
    return "At \(when), TWOS observed the local HTML (SHA-256 \(hash)) twice in the foreground Apple Safari window. Its accessibility tree contained \(counts). \(navigation) This does not establish all links, visual layout, table scrolling, media import, playback or backend behavior. Review against the original criteria."
  }

  static func observe(pid: pid_t, file: URL, canVisit: () -> Bool) -> Self? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.4)
    func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
      var item: CFTypeRef?
      return AXUIElementCopyAttributeValue(node, key as CFString, &item) == .success ? item : nil
    }
    func pageURL(_ item: CFTypeRef?) -> URL? {
      let address = (item as? URL) ?? (item as? String).flatMap(URL.init(string:))
      guard let url = address, url.isFileURL, url.host?.isEmpty != false, url.query == nil,
            url.standardizedFileURL.path == file.standardizedFileURL.path else { return nil }
      return url
    }
    func sameDocument(_ window: AXUIElement) -> Bool {
      TeamSafariTarget.permitsDocument(window) { pageURL($0) != nil }
    }
    typealias Link = (window: AXUIElement, area: AXUIElement, node: AXUIElement, target: URL)
    var navigation: [Link] = []
    var targets = Set<URL>()
    func focused() -> AXUIElement? {
      guard value(app,"AXFrontmost") as? Bool == true, let win = value(app,"AXFocusedWindow"),
            CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
      let element = win as! AXUIElement
      guard sameDocument(element) else { return nil }
      return element
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 16
    var boundWindow: AXUIElement?, boundArea: AXUIElement?
    func snapshot() -> Self? {
      guard let win = focused() else { return nil }
      navigation.removeAll()
      targets.removeAll()
      var area: AXUIElement?
      var stack = [(win,false)], seen = 0, areas = 0
      var result = Self()
      while let (node, inside) = stack.popLast() {
        seen += 1
        guard seen <= 8000, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        if seen.isMultiple(of: 64), focused().map({ CFEqual($0,win) }) != true { return nil }
        guard let role = value(node,"AXRole") as? String else { continue }
        if role == "AXWebArea" {
          if inside { continue }
          guard area == nil, pageURL(value(node,"AXURL")) != nil,
                TeamSafariTarget.belongsToWindow(node,win),
                value(node,"AXBusy") as? Bool != true else { return nil }
          area = node
          areas += 1
        }
        if inside {
          switch role {
          case "AXStaticText": result.text += 1
          case "AXHeading": result.headings += 1
          case "AXTable": result.tables += 1
          case "AXLink":
            result.links += 1
            if let area, let target = pageURL(value(node,"AXURL")),
               let fragment = target.fragment,
               fragment.range(of: #"^[a-zA-Z0-9_.:-]{1,128}$"#, options: .regularExpression) != nil {
              if targets.insert(target).inserted {
                result.internalTargets += 1
                if navigation.count < 32 { navigation.append((win, area, node, target)) }
              }
            }
          case "AXImage": result.images += 1
          case "AXButton": result.buttons += 1
          default: break
          }
        } else if ["AXToolbar","AXTabGroup","AXMenu","AXDrawer"].contains(role) { continue }
        if let children = value(node,"AXChildren") as? [AXUIElement] {
          guard children.count + stack.count < 8000 else { return nil }
          // Traverse in reading order so chapter links precede footnotes
          // when there are more than 32 distinct internal targets.
          stack.append(contentsOf: children.reversed().map { ($0,inside || role == "AXWebArea") })
        }
      }
      guard areas == 1, let area, result.text > 0, let current = focused(), CFEqual(win,current),
            pageURL(value(area,"AXURL")) != nil, TeamSafariTarget.belongsToWindow(area,win),
            boundWindow.map({CFEqual($0,win)}) ?? true,
            boundArea.map({CFEqual($0,area)}) ?? true else { return nil }
      boundWindow = win; boundArea = area
      return result
    }
    var previous: Self?
    while ProcessInfo.processInfo.systemUptime < deadline {
      Thread.sleep(forTimeInterval: 0.45)
      let sample = autoreleasepool { snapshot() }
      if var sample, sample == previous {
        // Fixed, bounded list from this document. No external links,
        // attachment links, downloads, forms or subsequent pages.
        let navigationDeadline = ProcessInfo.processInfo.systemUptime + 48
        for item in navigation {
          if ProcessInfo.processInfo.systemUptime >= navigationDeadline { break }
          guard canVisit(),
                let front = value(app,"AXFocusedWindow"), CFEqual(front, item.window),
                value(app,"AXFrontmost") as? Bool == true,
                sameDocument(item.window), TeamSafariTarget.belongsToWindow(item.area,item.window),
                let before = pageURL(value(item.area,"AXURL")),
                pageURL(value(item.node,"AXURL")) == item.target,
                value(item.node,"AXRole") as? String == "AXLink"
          else { return nil }
          if before.fragment == item.target.fragment { continue }
          guard AXUIElementPerformAction(item.node,kAXPressAction as CFString) == .success else { break }
          sample.activated += 1
          for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.125)
            guard value(app,"AXFrontmost") as? Bool == true,
                  let front = value(app,"AXFocusedWindow"), CFEqual(front,item.window),
                  sameDocument(item.window), TeamSafariTarget.belongsToWindow(item.area,item.window),
                  let observed = pageURL(value(item.area,"AXURL")) else { return nil }
            if observed.fragment == item.target.fragment { sample.fragmentObserved += 1; break }
          }
          if sample.activated != sample.fragmentObserved { break }
        }
        guard canVisit(), let window = focused(), let boundWindow, CFEqual(window,boundWindow),
              let boundArea, TeamSafariTarget.belongsToWindow(boundArea,window),
              pageURL(value(boundArea,"AXURL")) != nil else { return nil }
        return sample
      }
      previous = sample
    }
    return nil
  }
}
