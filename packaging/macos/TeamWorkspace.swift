import AppKit
import UniformTypeIdentifiers
import WebKit

// A dedicated local view owns the team's sessions. The two ordinary panes keep
// their views, drafts and permissions while the owner changes views.
final class TeamWorkspace: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  let managed: Bool
  var roomChanged: (() -> Void)?
  var showRoom: (() -> Void)?
  var otherPausedRoomDraft: ((String) -> String?)?
  private var savedDraftMarker: String?
  private var releasingSavedDraft = false
  let web: WKWebView
  private let root: URL, directory: URL, page: URL
  private let translate: (String) -> String
  private let codex: NativeCodex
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
  private var usageAttempt: String?, usageFirstCheck: Date?, usageGeneration: Int?
  private var evidenceCheck: UUID?
  private var awaitingSelection: (member: String, since: Date)?
  private var checkedMember: TeamMember?
  private var checkedSelection = ""
  private var recoveryProbe: UUID?, recoveryState = "", recoveryStep = "", recoveryChecked: Double = 0
  private var draftInspectionID: UUID?
  private var draftPreparationID: UUID?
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
          let routeRecovered = run?.recoverUnsentRouteChange() == true
          let draftRecovered = run?.recoverTimedOutDraft() == true
          if routeRecovered || draftRecovered { try persist() }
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
    if run?.state == "running" || run?.state == "stopping" {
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
  var hasActiveCodexTurn: Bool { codex.isBusy || codex.submissionPending }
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
              ? codex.modelIDs.contains(model)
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
                ? codex.connected && codex.modelIDs.contains(m.model)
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
        if submission?.state == "completed", submission?.turn != nil, submission?.result != nil { return false }
        var activity: Double?
        if codex.connected, submission?.state == "running", let thread = a.thread, let turn = submission?.turn,
           let observation = codex.telemetry.runs[thread + "/" + turn],
           observation.thread == thread, observation.turn == turn, observation.state == "running",
           !observation.terminal, !observation.offlineUnknown, observation.serviceInterrupted != true {
          activity = observation.lastActivity
        }
        return a.observationExpired(at: Date().timeIntervalSince1970, lastBuildActivity: activity)
      } ?? false
      if r.expired || overdue {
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
  private func advance() {
    guard storageOK, var r = run, ["running", "stopping"].contains(r.state) else { return }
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
            text: prompt, model: model, effort: a.memberSnapshot?.effort ?? "", mode: "send"),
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
    let delivery = step.kind == "verify" ? c.filesForVerification(step) : c.publishedFiles
    guard let v = delivery, let manifest = v.deliveryManifest,
          let output = c.output, manifest.folder == output else {
      if step.kind == "verify" { throw TeamError.wrongVersion }
      return
    }
    try checkVisibleRevision(v)
    for (name, entry) in manifest.files {
      guard let owner = c.ownedFiles[name], owner.hash == entry.sha256 else { throw TeamError.fileConflict }
      let bytes = try TeamArtifacts.verifiedContents(name, owner: owner, in: output)
      guard let text = String(data: bytes, encoding: .utf8) else { throw TeamError.invalidInput }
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
          body = TeamActivity.commandReceipt(command: command, exitCode: item["exitCode"] as? Int,
            output: item["aggregatedOutput"] as? String ?? "", directory: scope.path)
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
        "localDecision": decision.allowed ? "approved" : "declined", "decidedAtUnixSeconds": decision.decidedAt,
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
    guard let last = run?.attempts.last(where: {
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
      var w = WebHandoffReceipt(
        source: "team:" + r.id, message: a.id, text: prompt, hash: a.inputHash,
        provider: member.service,
        targetPane: 0, targetURL: target.absoluteString, binding: r.id)
      r.attempts[r.attempts.count - 1].observedWebSelection = selection
      if managed { w.files=try webImages(a); w.sharedBrowserProfile = browserProfileDirectory != nil }
      w.teamWireVersion = managed && w.prefersInstructionFile ? 2 : 1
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
  private static func conversation(_ url: URL, service: String) -> Bool {
    let prefixes = ["Claude": "/chat/", "ChatGPT": "/c/", "DeepSeek": "/a/chat/s/"]
    guard let prefix = prefixes[service], url.path.hasPrefix(prefix) else { return false }
    let id = String(url.path.dropFirst(prefix.count))
    return id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
  }
  private static let webConversationGrace: TimeInterval = 90

  private func pollReviewer(_ a: TeamAttempt) {
    guard let w = a.web else {
      fail("unconfirmed")
      return
    }
    if !checking { invokeWeb(a.id, w, inspect: true) }
  }
  private func invokeWeb(_ id: String, _ w: WebHandoffReceipt, inspect: Bool, checkDraft: Bool = false, restoreDraft: Bool = false) {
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
      // A document composer can enable Send only after attachment. The final
      // dispatch still requires an exact uploaded file and an enabled button.
      req["checkSendControl"] = w.mayHaveSent == false && w.state == "draft" && w.instructionFile == nil
    }
    if managed, ["ACCOUNT_SWITCH_REJECTED","RESUBMIT_REJECTED_DRAFT"].contains(w.dispatchReason ?? "") {
      req["repairRejectedDraft"] = true
    }
    let preparing = !inspect && !restoreDraft && w.dispatchReason == "PREPARING_DRAFT_NO_MESSAGE_SENT"
    if preparing, w.instructionFile != nil { req["prepareInstructionMarker"] = true }
    if preparing || restoreDraft { req["draftOnly"] = true; req["resumeDraft"] = false }
    // Freeze the verified choice for this send, independently of future rounds.
    let expected = managed && member.followsWebsite ? (attempt.observedWebSelection ?? "") : member.model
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
        try? self.persist()
        self.publish()
      }
    }
    let inspectionID = checkDraft ? UUID() : nil
    if let inspectionID {
      draftInspectionID = inspectionID
      DispatchQueue.main.asyncAfter(deadline: .now()+15) { [weak self] in
        guard let self, self.draftInspectionID == inspectionID else { return }
        self.draftInspectionID = nil
        self.checking = false
        if self.inspectableAttempt?.id == id {
          self.recoveryState = "retainedCheck"; self.publish()
        }
      }
    }
    reviewer.webTransfer(req) { [weak self] response in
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
          guard self.run?.state == "running" else { return }
          do { try self.submitVerifiedDraft(id, w) } catch { self.fail("storage") }
          return
        }
        if ["unknown", "unsupported", "target_changed", "draft"].contains(state) {
          self.run!.attempts[i].web?.dispatchReason = (response["errorCode"] as? Int)
            .map { "DRAFT_WEBKIT_" + String($0) + "_NO_MESSAGE_SENT" } ?? "DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT"
          self.fail("reviewerDraft"); return
        }
      }
      if restoreDraft, self.retainedAttempt?.id != id { return }
      if checkDraft, self.inspectableAttempt?.id != id { return }
      if (checkDraft || restoreDraft), !["sent", "reply", "generation_stopped"].contains(state) {
        self.recoveryStep = id
        self.recoveryChecked = Date().timeIntervalSince1970
        switch state {
        case "login", "webLogin": self.recoveryState = "webLogin"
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
        self.publish(); return
      }
      if !inspect {
        if let selection = response["selectedAtSend"] as? String, !selection.isEmpty, selection.utf8.count <= 160, member.followsWebsite || member.acceptsSelection(selection) {
          self.run!.attempts[i].observedWebSelection = selection
        }
        self.run!.attempts[i].web?.state = state
        self.run!.attempts[i].web?.dispatchReason = (response["reason"] as? String)?
          .components(separatedBy: " · ").first.map { String($0.prefix(100)) }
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
        && ["verification", "login", "not_loaded", "busy", "draft_conflict", "provider_limited", "target_changed"]
          .contains(state)
      {
        self.run!.attempts[i].state = "unsent"
        if self.run?.stopRequested == true {
          self.run?.state = "stopped"
          self.run?.reason = "stopped"
        } else {
          self.run?.state = "paused"
          self.run?.reason = self.managed ? (["verification":"webVerification","login":"webLogin","not_loaded":"webComposer","busy":"webBusy","draft_conflict":"webDraft","provider_limited":"webLimit","target_changed":"reviewerChat"][state] ?? "webUnavailable") : "reviewerUnavailable"
        }
        try? self.persist()
        self.publish()
      } else if inspect, let limit = self.observationDeadline, Date() < limit {
        return
      } else if !inspect && state == "draft" {
        self.fail("reviewerDraft")
      } else if !inspect || self.run?.state == "running" {
        self.fail(state == "unknown" ? "unconfirmed" : "reviewerUnavailable")
      }
    }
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
          id: a.id, text: text, actual: actual, source: source, thread: thread, turn: turn)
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
    run = r
    try? persist()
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
      codex.interrupt()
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
       "webUnavailable", "webVerification", "webComposer", "webSelection", "webMismatch",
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
    try changeRoom { try $0.recoverCompletedBuild(id, text: text, thread: record.thread, turn: turn) }
    do { try publishRoomFiles() } catch {
      fail((error as? TeamError)?.rawValue ?? "storage"); return
    }
    startRoomTimer()
  }

  func retryInterruptedBuild(_ id: String) throws {
    guard codex.ledgerReadable, let r = run, let a = r.retryableTimedOutBuild, a.id == id,
      let record = codex.ledger.submissions.first(where: { $0.id == a.clientID && $0.thread == a.thread }),
      record.state == "interrupted", record.turn != nil, record.sourceContentHash == a.inputHash,
      record.result?.isEmpty != false else { throw TeamError.wrongVersion }
    try changeRoom { try $0.retryTimedOutBuild(id) }
    startRoomTimer()
  }

  func restoreEmptyDraft(_ id: String) throws {
    guard let a = retainedAttempt, a.id == id, var w = a.web, !checking,
      recoveryStep == id, recoveryState == "retainedEmpty", (w.files ?? []).isEmpty
    else { throw TeamError.wrongVersion }
    if managed, w.teamWireVersion == 1, w.prefersInstructionFile {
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
    try submitVerifiedDraft(id, w)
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

  private func submitVerifiedDraft(_ id: String, _ receipt: WebHandoffReceipt) throws {
    guard run?.pending?.id == id, run?.stopRequested != true, !checking else { throw TeamError.wrongVersion }
    var w = receipt
    w.dispatchReason = receipt.dispatchReason == "ACCOUNT_SWITCH_REJECTED" ? "RESUBMIT_REJECTED_DRAFT" : nil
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
    invokeWeb(id, w, inspect: false)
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
      else if w.dispatchReason == "EXACT_SEND_CONTROL_NOT_READY_NO_MESSAGE_SENT" { state = "sendControlUnavailable" }
      else { state = w.dispatchReason == "DRAFT_CHECK_TIMED_OUT_NO_MESSAGE_SENT" ? "draftPreparationDelayed" : "retainedDraft" }
      return ["confirmedSent":sent, "step":a.id, "member":a.role, "provider":w.provider, "retained":!uncertain,
              "sendControl":w.sendControlStatus ?? "",
              "checked":recoveryStep == a.id ? recoveryChecked : 0,
              "requiresUpload":w.needsAttachmentControl, "uncertain":uncertain, "nextInstruction":nextInstructionAfterUnknown?.id ?? "", "state":state]
    }
    guard let t = recoveryTarget else { return [:] }
    let current = recoveryStep == t.step.id && checkedMember == t.member
    let state = current && !recoveryState.isEmpty ? recoveryState : run!.reason
    return ["step": t.step.id, "member": t.member.role, "provider": t.member.service,
            "state": state == "otherRoomDraft" && savedDraftMarker == nil ? "webDraft" : state,
            "checked": current ? recoveryChecked : 0,
            "expected": t.member.model, "observed": current ? checkedSelection : "",
            "hasBoundChat": run?.attempts.contains(where: { $0.role == t.member.role && $0.web?.provider == t.member.service && $0.web?.resolvedURL != nil }) == true,
            "duplicates": run?.conversation?.queuedCopies(of: t.step).count ?? 0]
  }

  // WebKit can finish navigating before the website mounts these controls.
  // Login, model mismatches, limits and user drafts still surface immediately.
  private func waitingForWebsiteControls(_ status: String, since: Date) -> Bool {
    ["webComposer", "webSelection"].contains(status) && Date().timeIntervalSince(since) < 12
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
            let status = observation["state"] as? String else { done(pane?.web.isLoading == true ? "webLoading" : "webUnavailable", ""); return }
      if pane.web.isLoading && ["webComposer","webSelection","webUnavailable"].contains(status) {
        done("webLoading", ""); return
      }
      if ["webReady","webDefault"].contains(status), !self.isRoomWebTarget(url, member: member, home: home) {
        done("reviewerChat", ""); return
      }
      if status == "webDraft", member.service == "ChatGPT", url == home,
         self.isRoomWebTarget(url, member: member, home: home), !self.legacyChannel(member.role, member.service),
         let marker = observation["handoff"] as? String, UUID(uuidString: marker) != nil,
         let hash = self.otherPausedRoomDraft?(marker) {
        pane.web.callAsyncJavaScript("return await window.twosProviderDOM?.savedHomeDraftMatches(id,hash)",
          arguments:["id":marker,"hash":hash], in:nil, in:NativeWorkbench.handoffWorld) { result in
          guard self.channels[key] === pane, pane.web.url == url,
            case .success(let raw) = result, raw as? Bool == true else { done("webDraft",""); return }
          self.savedDraftMarker = marker; done("otherRoomDraft","")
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
        done(["webLogin","webVerification","webComposer","webSelection","webBusy","webLimit","webDraft"].contains(status) ? status : "webUnavailable", "")
      }
    }
  }

  func checkRoomConnection(step: String) throws {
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
          self.invokeWeb(step, w, inspect: true, checkDraft: true)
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
      self.publish()
    }
    let started = Date()
    let deadline = started.addingTimeInterval(18)
    var navigationRequested = false
    func probe() {
      guard self.recoveryProbe == token, let current = self.recoveryTarget,
            current.step.id == step, current.member == member else { finish("webUnavailable"); return }
      if member.service == "Codex" {
        if self.codex.connected {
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
    DispatchQueue.main.asyncAfter(deadline: .now()+18) { [weak self] in
      if self?.recoveryProbe == token { finish(member.service == "Codex" ? "codexUnavailable" : "webUnavailable") }
    }
    probe()
  }

  func continuePastSavedDraft(step: String) throws {
    guard !releasingSavedDraft, let t = recoveryTarget, t.step.id == step,
      roomRecovery["state"] as? String == "otherRoomDraft", let marker = savedDraftMarker,
      t.member.service == "ChatGPT", !legacyChannel(t.member.role,t.member.service),
      let hash = otherPausedRoomDraft?(marker) else { throw TeamError.wrongVersion }
    let pane = channel(t.member.role,t.member.service)
    guard pane.web.url == pane.serviceHome,
      isRoomWebTarget(pane.web.url, member:t.member, home:pane.serviceHome) else { throw TeamError.wrongVersion }
    releasingSavedDraft = true
    pane.web.callAsyncJavaScript("return await window.twosProviderDOM?.savedHomeDraftMatches(id,hash,true)",
      arguments:["id":marker,"hash":hash], in:nil, in:NativeWorkbench.handoffWorld) { [weak self] result in
      guard let self else { return }
      self.releasingSavedDraft = false
      guard let current = self.recoveryTarget, current.step.id == step, current.member == t.member,
        self.channels[self.channelKey(t.member.role,t.member.service)] === pane else { return }
      guard case .success(let raw) = result, raw as? Bool == true else {
        self.savedDraftMarker = nil; self.recoveryStep = step; self.checkedMember = t.member
        self.recoveryState = "webDraft"; self.publish(); return
      }
      // Ordinary dispatch rechecks the current room, recipient and composer. The original
      // room and its uncertain receipt are never modified or resubmitted by this action.
      self.savedDraftMarker = nil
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

  var roomNotice:String {notice}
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
    let label = translate("Back") == "Back" ? "Back to chat · Check connection" : "返回群聊并检查连接"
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
      try? checkRoomConnection(step: a.id)
    } else if let t = recoveryTarget, t.member.role == sender.identifier?.rawValue {
      try? checkRoomConnection(step: t.step.id)
    }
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
      guard let a = r.unappliedWebReply, a.id == id, let old = a.assignment,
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
      if let assignment = r.retryableUnsentAssignment {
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
      if !codex.connected {
        if !codex.connecting {
          if codex.connectionError.isEmpty {codex.connectSelectedPane()} else {fail("codexUnavailable")}
        }
        return false
      }
      if member.model.isEmpty {
        guard let row=codex.modelCatalog.first(where:{$0["isDefault"] as? Bool==true}) ?? codex.modelCatalog.first,
          let m=row["model"] as? String, !m.isEmpty,let i=r.members.firstIndex(where:{$0.role==member.role}) else{
          fail("codexUnavailable");return false
        }
        r.members[i].model=m;run=r;try? persist();return false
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
        awaitingSelection = (key, Date()); notice = "checkingConnection"; publish()
      }
      if let wait = awaitingSelection, Date().timeIntervalSince(wait.since) >= 18 {
        recoveryProbe = nil; awaitingSelection = nil; fail("webUnavailable"); return false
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
        if status == "webLoading" { return }
        if let wait = self.awaitingSelection, wait.member == key,
           self.waitingForWebsiteControls(status, since: wait.since) { return }
        self.awaitingSelection = nil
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
    var origins = v.files.mapValues { (NativeCodex.digest(Data($0.utf8)), v.digest) }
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
          origins[path] = (NativeCodex.digest(Data(content.utf8)), prior.digest)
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
              entry.sha256 == NativeCodex.digest(Data(content.utf8)) else { throw TeamError.fileConflict }
      }
      for (path, entry) in manifest.files {
        guard let owned = c.ownedFiles[path], owned.hash == entry.sha256 else { throw TeamError.fileConflict }
        let bytes = try TeamArtifacts.verifiedContents(path, owner: owned, in: f)
        guard bytes.count == entry.bytes else { throw TeamError.fileConflict }
      }
      return
    }
    for (name,text) in v.files {
      guard let file=c.ownedFiles[name],file.hash==NativeCodex.digest(Data(text.utf8)) else {throw TeamError.fileConflict}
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
              body.utf8.count == entry.bytes,
              NativeCodex.digest(Data(body.utf8)) == entry.sha256,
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
      if let old=c.ownedFiles[n],old.hash==NativeCodex.digest(Data(body.utf8)) {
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
    let data=try WebTransferFile.read(directory.appendingPathComponent("attachments/"+id))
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
      let q=c.queue.firstIndex(where:{$0.message==key && $0.member==active.role}),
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
