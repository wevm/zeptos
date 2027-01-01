/// A session shared through a remote store, on one device (`specs/009-follow`), as
/// `internal/Follow.ts`. Two parts run it:
///
/// - The view runs in each process of the device. It reads the copy of the log, `log/<id>`, and the
///   pending list, `pending/<id>`, from the device's own store, and reports what they hold.
/// - The sync runs in the one process that holds the device's own lease, `inbox/pending/<id>`. It
///   copies the remote log, sends the pending inputs, and runs the session's brain when the device
///   may and nobody else does. `src/remote/device.blood` decides each step.
@ZeptosActor final class Follow {
  /// The brain on this device: a session on the remote store.
  struct Brain {
    let session: Session
    /// Admits an engine `send` command into its journal. Returns false when the brain claimed a
    /// message past the first rows of the inbox, whose count this device had read, since that
    /// message may carry the same input (F7).
    let admit: @ZeptosActor (JSON, Int) async throws -> Bool
    /// Settles once the brain stopped, for any reason.
    let closed: Future<Void>
  }

  /// What the sync tells the session.
  struct Host {
    /// Whether the connection to the remote store stands.
    let connection: @ZeptosActor (Bool) -> Void
    /// Reports an error that does not end the session.
    let fail: @ZeptosActor (Error) -> Void
    /// Opens the brain on a store, or returns nil when another process holds the lease. Nil on a
    /// device that only follows.
    let lead: (@ZeptosActor (Store) async throws -> Brain?)?
  }

  /// What the view does with rows of the device's store.
  struct View {
    /// Rows of the log's copy, from a position.
    let log: @ZeptosActor ([String], Int) -> Void
    /// A row of the pending list, whose id is its position plus one.
    let pending: @ZeptosActor (JSON, Int) -> Void
    /// Whether the log's copy names a request.
    let shows: @ZeptosActor (String) -> Bool
  }

  struct Options {
    let host: Host
    let id: String
    /// `limits.pending`.
    let limit: Int
    let local: Store
    let remote: Store
    let view: View
  }

  /// The device's lease lasts this long past a process that stopped without a release.
  private static let deviceLeaseMs = 10_000
  /// How often the sync looks at the clock, since a lease ends without a row.
  static let tickMs: Double = 1000

  let options: Options
  let ended = AbortController()
  private let list: RemoteDevice
  private var length = 0
  private var sync: FollowSync?
  private var running: [Future<Void>] = []

  var logScope: String { "log/\(options.id)" }
  var pendingScope: String { "pending/\(options.id)" }
  var inboxScope: String { "inbox/\(options.id)" }

  /// The brain's session, while it runs on this device.
  var brain: Session? { sync?.brain?.session }

  private init(_ options: Options) throws {
    self.options = options
    list = try RemoteDevice(pending: options.limit)
  }

  /// Reads what the device holds, reports it, and starts to sync.
  static func create(_ options: Options) async throws -> Follow {
    let follow = try Follow(options)
    do { try await follow.open() } catch {
      follow.list.close()
      throw error
    }
    return follow
  }

  private func open() async throws {
    let local = options.local
    let isBase = RemoteDevice.isPendingBase
    if let base = try await InboxCore.seek(local, pendingScope, isBase: isBase) {
      list.beginPending(base)
    }
    try await Rows.readAll(local, scope: logScope, from: 0) { self.heardLog($0, self.length) }
    try await readPending()
    let signal = ended.signal
    let tails = [
      Rows.Tail(
        scope: logScope, from: { self.length }, heard: { self.heardLog($0, $1) }),
      Rows.Tail(
        scope: pendingScope, from: { self.list.pendingLength },
        heard: { try self.heardPending($0, $1) }),
    ]
    let fail = options.host.fail
    running = tails.map { tail in
      Future.run { do { try await Rows.tail(local, tail, signal: signal) } catch { fail(error) } }
    }
    running.append(Future.run { await self.syncing() })
  }

  /// Syncs whenever this process holds the device's lease.
  private func syncing() async {
    let signal = ended.signal
    while !signal.aborted {
      do {
        if let owner = try await InboxCore.acquire(
          leaseMs: Self.deviceLeaseMs, sessionId: pendingScope, store: options.local)
        {
          let sync = try FollowSync(self, owner: owner)
          self.sync = sync
          try await sync.run()
        }
      } catch is InboxCore.LeaseLostError {
      } catch { options.host.fail(error) }
      sync = nil
      await Rows.pause(Self.tickMs, signal)
    }
  }

  func close() async {
    ended.abort()
    for part in running { await part.value }
    list.close()
  }

  func heardLog(_ rows: [String], _ from: Int) {
    if from > length { return }
    let fresh = Array(rows.dropFirst(length - from))
    if fresh.isEmpty { return }
    let start = length
    length += fresh.count
    options.view.log(fresh, start)
  }

  func heardPending(_ rows: [String], _ from: Int) throws {
    // A tail and an append in this process may both report a row.
    for (i, row) in rows.enumerated() where from + i == list.pendingLength {
      try list.ingestPending(row)
      options.view.pending((try? JSON.parse(row)) ?? .null, from + i + 1)
    }
  }

  private func readPending() async throws {
    try await Rows.readAll(options.local, scope: pendingScope, from: list.pendingLength) {
      try self.heardPending($0, self.list.pendingLength)
    }
  }

  /// Keeps an input. Throws `CommandError` when the pending list does not take it.
  func keep(_ command: JSON) async throws {
    // Without a row, another process of the device kept the request first.
    while let row = try list.add(command.text, ready: sync?.ready ?? false) {
      if try await write(row) { return }
    }
  }

  /// Takes back an input. Returns false once an attempt to send it began, since it may run.
  func withdraw(_ requestId: String) async throws -> Bool {
    while true {
      let plan = try list.withdraw(requestId)
      if plan.kind == .none { return false }
      // The row of another process or of the sync came first, such as the mark of an attempt.
      if try await write(plan.text) { return true }
    }
  }

  /// Appends a row to the pending list, or reads the rows that came first and returns false.
  private func write(_ row: String) async throws -> Bool {
    let at = list.pendingLength
    do { try await options.local.append(pendingScope, at, [row]) } catch is Store.ConflictError {
      try await readPending()
      return false
    }
    try heardPending([row], at)
    try sync?.added(row, at)
    return true
  }

  /// How long a device waits for the brain's answer to a command.
  private static let answerMs: Double = 30_000

  /// Sends a command that names a request the brain holds, such as a cancel, and returns the
  /// brain's answer, or nil when none arrives in time. Nothing keeps it for later.
  func command(_ command: JSON) async throws -> String? {
    let stop = AbortController()
    let timer = Timer(ms: Self.answerMs) { stop.abort() }
    let token = ended.signal.onAbort { stop.abort() }
    defer {
      timer.cancel()
      ended.signal.removeListener(token)
    }
    let remote = options.remote
    guard let send = remote.send else {
      return try await InboxCore.send(
        command: command.text, sessionId: options.id, signal: stop.signal, store: remote)
    }
    guard let seq = try await send(options.id, command.text, nil) else { return "inbox-full" }
    var answer: String?
    var at = seq
    let tail = Rows.Tail(
      scope: inboxScope, from: { at },
      heard: { rows, _ in
        at += rows.count
        for row in rows {
          guard let read = try? JSON.parse(row), read["answer"]?.int == seq else { continue }
          answer = read["text"]?.string
          return stop.abort()
        }
      })
    try await Rows.tail(remote, tail, signal: stop.signal)
    return answer
  }
}

/// Syncs the session while this process holds the device's lease.
@ZeptosActor final class FollowSync {
  /// How often a device asks the server for a brain.
  private static let wakeMs: Double = 5000

  private unowned let follow: Follow
  private let options: Follow.Options
  private let owner: InboxCore.Owner
  /// The device's store, which takes a row only under the device's lease. So a process that
  /// stalled past it cannot end an input that its successor sent again.
  private let local: Store
  private let device: RemoteDevice
  private let ended = AbortController()
  private(set) var brain: Follow.Brain?
  private var brainAt: Double = 0
  private var changed = Future<Void>()
  private var copied = 0
  private var copying = Future<Void>(value: ())
  private var failure: Error?
  /// The brain failed for a reason that would repeat, so the device only follows.
  private var follows = false
  private var online = false
  private var read = false
  /// The file on its way to the server, with the rows that arrived.
  private var sending: (at: Int, id: UInt64, scope: String)?
  private var wokeAt = -Double.infinity

  /// Whether an input kept now goes to the server at once.
  var ready: Bool { online && read }

  init(_ follow: Follow, owner: InboxCore.Owner) throws {
    self.follow = follow
    self.owner = owner
    options = follow.options
    local = follow.options.local.scoped(owner.fence)
    device = try RemoteDevice(pending: follow.options.limit)
  }

  private func change() { changed.resolve(()) }

  /// Another part of this process appended a pending row.
  func added(_ row: String, _ at: Int) throws {
    if at != device.pendingLength { return }
    try device.ingestPending(row)
    change()
  }

  private func heardInbox(_ rows: [String], _ from: Int) throws {
    for (i, row) in rows.enumerated() where from + i == device.inboxLength {
      try device.ingestInbox(row)
    }
    change()
  }

  /// Appends a row that marks or ends an input to the device's list.
  private func settle(_ first: RemoteDevice.Plan) async throws {
    var plan = first
    while [.drop, .refuse, .mark].contains(plan.kind) {
      let at = device.pendingLength
      do { try await local.append(follow.pendingScope, at, [plan.text]) }
      catch is Store.ConflictError {
        // Another process of the device kept or took back an input meanwhile.
        try await Rows.readAll(local, scope: follow.pendingScope, from: at) {
          for row in $0 { try self.added(row, self.device.pendingLength) }
        }
        plan = try device.again(plan.text)
        continue
      }
      try follow.heardPending([plan.text], at)
      return try added(plan.text, at)
    }
  }

  /// Joins rows of the remote log to the copy (F6), one batch at a time.
  private func join(_ rows: [String], _ from: Int) async throws {
    let previous = copying
    let mine = Future<Void>()
    copying = mine
    await previous.value
    defer { mine.resolve(()) }
    let plan = try device.rows(from: from, count: rows.count)
    // The tail and the brain both start at the end of the copy, so a gap is a broken store.
    if plan.kind == .read { throw BaseError("The remote store skipped rows of the log.") }
    guard plan.kind == .copy else { return }
    let fresh = Array(rows.dropFirst(plan.value))
    try await local.append(follow.logScope, copied, fresh)
    copied += fresh.count
    device.copied(copied)
    follow.heardLog(fresh, copied - fresh.count)
    for row in fresh { try await settle(device.show(row)) }
    change()
  }

  /// The remote store as the brain on this device writes it: a row that landed is copied.
  private func observed() -> Store {
    let remote = options.remote
    let id = options.id
    let inbox = follow.inboxScope
    let log = follow.logScope
    let landed: @ZeptosActor @Sendable (String, [String], Int) -> Void = { scope, rows, at in
      if scope == inbox { try? self.heardInbox(rows, at) }
      // The tail reads the rows again if this copy fails.
      if scope == log { Task { @ZeptosActor in try? await self.join(rows, at) } }
    }
    var fenced: Store.AppendFenced?
    if let append = remote.appendFenced {
      fenced = { scope, expected, rows, fence in
        try await append(scope, expected, rows, fence)
        landed(scope, rows, expected)
      }
    }
    return Store.from(
      append: { scope, expected, rows in
        if scope == inbox && expected == 0 && remote.send == nil {
          try await Rows.index(remote, sessionId: id)
        }
        try await remote.append(scope, expected, rows)
        landed(scope, rows, expected)
      },
      appendFenced: fenced, follow: remote.follow, maxRowBytes: remote.maxRowBytes,
      read: remote.read, treeSnapshot: remote.treeSnapshot)
  }

  private func lead() async {
    let now = wallMs()
    guard let open = options.host.lead, !follows, brain == nil, read, !device.live(now),
      now >= brainAt
    else { return }
    var opened: Follow.Brain?
    do { opened = try await open(observed()) } catch {
      // The connection reports an outage. Anything else fails each time, so the device follows.
      if !(error is Store.RemoteError) {
        follows = true
        options.host.fail(error)
      }
    }
    brainAt = wallMs() + Rows.jitter(Follow.tickMs)
    guard let opened else { return }
    if ended.signal.aborted { return await opened.session.dispose() }
    brain = opened
    device.hold(true)
    opened.closed.then { [weak self] _ in
      guard let self, self.brain?.session === opened.session else { return }
      self.brain = nil
      self.brainAt = wallMs() + Rows.jitter(Follow.tickMs)
      self.device.hold(false)
      self.change()
    }
  }

  /// Sends an input's message. Without a server to queue it, the append lands only when this
  /// device read every row before it. A successor may have reported the input as refused already, so
  /// the device's lease comes first (F7). One that takes the lease after that sends its message past
  /// `at`, so the append here conflicts, or the server or this device's brain finds that message.
  /// Returns false when a retry should wait.
  private func send(_ plan: RemoteDevice.Plan) async throws -> Bool {
    let remote = options.remote
    let inbox = follow.inboxScope
    let at = device.inboxLength
    try await owner.confirm()
    do {
      guard let queue = remote.send else {
        if at == 0 { try await Rows.index(remote, sessionId: options.id) }
        try await remote.append(inbox, at, [plan.text])
        try heardInbox([plan.text], at)
        return true
      }
      let command = try JSON.parse(plan.text)["msg"] ?? .null
      guard let seq = try await queue(options.id, command.text, at) else { return false }
      // The row usually follows the last one this device read. Otherwise the rows up to it come
      // first, or the next step would send the input again.
      if device.inboxLength == seq - 1 { try heardInbox([plan.text], seq - 1) }
      while device.inboxLength < seq && !ended.signal.aborted {
        let from = device.inboxLength
        try heardInbox(try await remote.read(inbox, from, Rows.page), from)
      }
      return true
    } catch is Store.ConflictError {
      guard let rows = try? await remote.read(inbox, at, Rows.page) else { return false }
      try heardInbox(rows, at)
      return true
    } catch let error as Store.RemoteError {
      if !error.final || error.code == "unauthorized" { return false }
      return try await deny(plan.id, error.code)
    }
  }

  /// Copies one row of a file to the server, after those it holds (F10). Returns false when a retry
  /// should wait. The user may take back the input between two rows.
  private func upload(_ plan: RemoteDevice.Plan) async throws -> Bool {
    let remote = options.remote
    let scope = "file/\(options.id)/\(plan.text)"
    do {
      if sending?.id != plan.id || sending?.scope != scope {
        sending = (try await Files.held(remote, scope: scope, rows: plan.value), plan.id, scope)
      }
      let at = sending!.at
      if at < plan.value {
        let rows = try await local.read(scope, at, 1)
        // The device lost the file, which nothing brings back.
        if rows.isEmpty { return try await deny(plan.id, "file-missing") }
        try await remote.append(scope, at, rows)
        sending!.at = at + 1
        try await owner.held()
      }
    } catch is Store.ConflictError {
      // Another process of the device sent the row.
      sending = nil
      return true
    } catch let error as Store.RemoteError {
      if error.code == "unauthorized" { return false }
      if error.final { return try await deny(plan.id, error.code) }
      sending = nil
      return false
    }
    if sending!.at < plan.value { return true }
    sending = nil
    device.uploaded(plan.id)
    return true
  }

  /// Reports an input as refused, unless an earlier message may have run it.
  private func deny(_ id: UInt64, _ code: String) async throws -> Bool {
    let refusal = try device.deny(id, code: code)
    try await settle(refusal)
    return refusal.kind != .none
  }

  /// Admits an input into the brain on this device. Returns false when a retry should wait.
  private func admit(_ plan: RemoteDevice.Plan) async throws -> Bool {
    let after = device.inboxLength
    try await owner.confirm()
    guard let brain else { return true }
    do {
      if !(try await brain.admit(try JSON.parse(plan.text), after)) { return false }
    } catch {
      let code = (error as? Session.CommandError)?.code
        ?? (error is Session.InvalidOptionError ? "invalid-command" : nil)
      guard let code else { return false }
      return try await deny(plan.id, code)
    }
    try await settle(device.direct(plan.id))
    return true
  }

  /// Carries out the device's next steps. Returns false when a retry should wait.
  private func step() async throws -> Bool {
    while true {
      // A step before the inbox was read would count as a message on its way.
      if ended.signal.aborted || !read { return true }
      let plan = try device.next(wallMs(), current: online)
      switch plan.kind {
      case .none: return true
      case .wake:
        if monotonicMs() - wokeAt < Self.wakeMs { return true }
        wokeAt = monotonicMs()
        try? await options.remote.wake?(options.id)
        return true
      case .send: if !(try await send(plan)) { return false }
      case .upload: if !(try await upload(plan)) { return false }
      case .admit: if !(try await admit(plan)) { return false }
      default: try await settle(plan)
      }
    }
  }

  /// Reads what the device's store holds.
  private func open() async throws {
    let isBase = RemoteDevice.isPendingBase
    if let base = try await InboxCore.seek(local, follow.pendingScope, isBase: isBase) {
      device.beginPending(base)
    }
    var names: [String] = []
    try await Rows.readAll(local, scope: follow.pendingScope, from: device.pendingLength) {
      for row in $0 {
        try self.added(row, self.device.pendingLength)
        if let name = (try? JSON.parse(row))?["add"]?["request_id"]?.string { names.append(name) }
      }
    }
    device.start()
    try await Rows.readAll(local, scope: follow.logScope, from: 0) {
      self.follow.heardLog($0, self.copied)
      self.copied += $0.count
    }
    device.copied(copied)
    for name in names where options.view.shows(name) {
      _ = try device.show(JSON.object([("request_id", .string(name))]).text)
    }
  }

  /// Reads the inbox to its end, and follows it.
  private func readInbox() async throws {
    let signal = ended.signal
    let remote = options.remote
    let scope = follow.inboxScope
    var attempt = 0
    while !signal.aborted && !read {
      do {
        if let start = try await InboxCore.seek(remote, scope, isBase: InboxCore.isBase) {
          device.beginInbox(start)
        }
        try await Rows.readAll(remote, scope: scope, from: device.inboxLength) {
          try self.heardInbox($0, self.device.inboxLength)
        }
        read = true
        change()
      } catch {
        await Rows.pause(Rows.backoff(attempt), signal)
        attempt += 1
      }
    }
    let tail = Rows.Tail(
      scope: scope, from: { self.device.inboxLength }, heard: { try self.heardInbox($0, $1) })
    try await Rows.tail(remote, tail, signal: signal)
  }

  private func tails() -> [Future<Void>] {
    let signal = ended.signal
    let log = Rows.Tail(
      scope: follow.logScope, from: { self.copied }, heard: { try await self.join($0, $1) },
      state: { standing, error in
        if self.online != standing || error != nil { self.options.host.connection(standing) }
        self.online = standing
        self.change()
      })
    let pending = Rows.Tail(
      scope: follow.pendingScope, from: { self.device.pendingLength },
      heard: { rows, from in
        for (i, row) in rows.enumerated() { try self.added(row, from + i) }
      })
    /// A tail that fails, such as on a lost device lease, ends the sync.
    func start(_ body: @escaping @ZeptosActor () async throws -> Void) -> Future<Void> {
      Future.run {
        do { try await body() } catch {
          self.failure = self.failure ?? error
          self.change()
        }
      }
    }
    return [
      start { try await Rows.tail(self.options.remote, log, signal: signal) },
      start { try await Rows.tail(self.options.local, pending, signal: signal) },
      start { try await self.readInbox() },
    ]
  }

  /// Runs until the session closes, or throws once the device's lease passed on.
  func run() async throws {
    let token = follow.ended.signal.onAbort {
      self.ended.abort()
      self.change()
    }
    var running: [Future<Void>] = []
    let result: Swift.Result<Void, Error>
    do {
      try await open()
      running = tails()
      try await steps()
      result = .success(())
    } catch { result = .failure(error) }
    follow.ended.signal.removeListener(token)
    ended.abort()
    await brain?.session.dispose()
    for part in running { await part.value }
    await copying.value
    await owner.release(false)
    device.close()
    try result.get()
  }

  private func steps() async throws {
    let signal = ended.signal
    var attempt = 0
    while !signal.aborted {
      changed = Future()
      let wake = changed
      try await owner.held()
      await lead()
      let settled = try await step()
      if let failure { throw failure }
      attempt = settled ? 0 : attempt + 1
      if !settled { await Rows.pause(Rows.backoff(attempt), signal) }
      let timer = Timer(ms: Follow.tickMs) { wake.resolve(()) }
      await wake.value
      timer.cancel()
    }
  }
}
