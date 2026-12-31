import Foundation

/// Sessions on a client with `remote`, which several devices share (`specs/009-follow`): what a
/// session shows, and the brain that runs beside it while the device may and no other process does.
extension Session {
  /// An input this device keeps until the session's log shows it, on a client with `remote`.
  public struct Pending: Sendable, Equatable {
    /// The app's data on it.
    public let meta: JSON?
    /// The prompt's text.
    public let prompt: String
    /// Its request id.
    public let requestId: String
    /// Whether it steers the running request.
    public let steer: Bool
  }

  /// Whether the remote store answers.
  public enum Connection: String, Sendable { case offline, online }

  /// The device's side of a shared session.
  @ZeptosActor final class Shared {
    var follow: Follow?
    /// Ends the subscription to live deltas.
    var unsubscribe: (@ZeptosActor () -> Void)?
    /// The inputs that wait, by their id in the pending list.
    var waiting: [Int: Pending] = [:]
    /// The last text of each open request.
    var messages: [String: String] = [:]
    /// The model calls whose message the log holds, for each open request.
    var written: [String: Int] = [:]

    func close() async {
      unsubscribe?()
      await follow?.close()
    }
  }

  /// The shared session's brain, while it runs on this device.
  var brain: Session? { shared?.follow?.brain }

  /// The session whose engine runs: a shared session's brain on this device, or this one. Throws
  /// `CommandError` with `unsupported` while another process runs the shared session.
  func leading() throws -> Session {
    let session = try active()
    if session.shared == nil { return session }
    guard let brain else { throw CommandError(code: "unsupported") }
    return try brain.active()
  }

  /// The inputs this device keeps until the session's log shows them, oldest first. An app renders
  /// them below the log. Empty on a client without `remote`.
  public static func pending(_ session: Session) -> [Pending] {
    guard let waiting = session.shared?.waiting else { return [] }
    return waiting.sorted { $0.key < $1.key }.map(\.value).filter { !session.shows($0.requestId) }
  }

  public func pending() -> [Pending] { Session.pending(self) }

  /// Whether the log names a request.
  private func shows(_ requestId: String) -> Bool {
    starts[requestId] != nil || known?.steered.contains(requestId) == true
  }

  /// Opens a session on a client with `remote`. Its log is this device's copy, and it runs no
  /// engine.
  static func share(
    _ client: Client, _ options: CreateOptions, id: String
  ) async throws -> Session {
    guard let base = client.options.remote else { throw CommandError(code: "unsupported") }
    let remote = base.session?(id) ?? base
    // Without the fence, a process that lost its lease could still write (`specs/009-follow` F7).
    for (option, store) in [("remote", remote), ("store", client.store)]
    where store.appendFenced == nil {
      throw InvalidOptionError(option: option, reason: "needs `appendFenced` to share a session")
    }
    let session = Session(
      id: id, client: client, model: options.model ?? "claude-opus-5-5",
      resourceId: options.resourceId, store: client.store)
    session.known = ([], [])
    let shared = Shared()
    session.shared = shared
    session.ofAgent = options.inbox == false
    for plugin in client.plugins + client.defaults where session.namespaces[plugin.id] == nil {
      if let actions = plugin.actions {
        session.namespaces[plugin.id] = actions(Plugin.Context(session: session))
      }
    }
    let live = Relay(channel: client.options.channel, topic: Live.topic(id))
    var lead: (@ZeptosActor (Store) async throws -> Follow.Brain?)?
    if options.inbox != false && !client.providers.isEmpty {
      lead = { [weak session] store in
        guard let session else { return nil }
        return try await session.lead(store, options, live)
      }
    }
    let host = Follow.Host(
      connection: { [weak session] standing in
        session?.emit(.connection, standing ? .online : .offline)
      },
      fail: { [weak session] error in
        session?.emit(.error, ListenerError(error: error, event: nil))
      }, lead: lead)
    let view = Follow.View(
      log: { [weak session] rows, at in session?.read(rows, at) },
      pending: { [weak session] row, id in session?.read(row, id) },
      shows: { [weak session] requestId in session?.shows(requestId) ?? false })
    let follow = try await Follow.create(
      Follow.Options(
        host: host, id: id, limit: 64, local: client.store, remote: remote,
        view: view))
    // Another create of the same id may have finished while this one awaited.
    if let raced = client.sessions[id] {
      await follow.close()
      session.emit(.status, .closed)
      return raced
    }
    shared.follow = follow
    shared.unsubscribe = live.subscribe(session, shared)
    if let deadline = options.deadline { arm(session, deadline.timeIntervalSince1970 * 1000) }
    client.opened(session)
    return session
  }

  /// The channel's topic of a session's deltas, as this process uses it.
  @ZeptosActor private struct Relay {
    let channel: Channel?
    let topic: String
    let from = randomUUID()

    func subscribe(_ session: Session, _ shared: Shared) -> (@ZeptosActor () -> Void)? {
      guard let channel else { return nil }
      return Live.subscribe(
        channel, from: from, topic: topic,
        over: { [weak session] requestId, call in
          guard let session else { return true }
          return session.requests[requestId]?.result != nil || call < shared.written[requestId] ?? 0
        }, heard: { [weak session] in session?.emit(.live, $0) })
    }

    /// Reports what the brain on this device publishes besides its log, here and on the channel.
    func pipe(_ brain: Session, to session: Session) {
      brain.on(.live) { [weak session] in session?.emit(.live, $0) }
      if let channel { Live.pipe(brain, to: channel, from: from) }
      brain.on(.child) { [weak session] in session?.emit(.child, $0) }
      brain.on(.error) { [weak session] in session?.emit(.error, $0) }
    }
  }

  /// Opens the brain, unless another process holds the session's lease.
  private func lead(_ store: Store, _ options: CreateOptions, _ live: Relay) async throws
    -> Follow.Brain?
  {
    var options = options
    options.deadline = nil
    options.id = id
    options.inbox = true
    let brain: Session
    do { brain = try await Session.create(client.fork(store), options) } catch is LeaseHeldError {
      return nil
    }
    let closed = Future<Void>()
    brain.on(.status) { if $0 == .closed { closed.resolve(()) } }
    if brain.status == .closed { closed.resolve(()) }
    live.pipe(brain, to: self)
    return Follow.Brain(
      session: brain,
      admit: { command, after in
        let attachments = try await brain.files.fill(command)
        // Nothing runs between this check and the engine's command, so no claim comes between.
        if (brain.inbox?.claimed() ?? 0) > UInt64(after) { return false }
        _ = try await brain.send(
          SendOptions(
            attachments: attachments, hand: command["hand"]?.string, meta: command["meta"],
            prompt: command["text"]?.string ?? "", requestId: command["request_id"]?.string,
            steer: command["steer"]?.bool))
        return true
      }, closed: closed)
  }

  /// Reads rows of the log's copy, whose first stands at `at`.
  private func read(_ rows: [String], _ at: Int) {
    let events = rows.map {
      let wire = (try? JSON.parse($0)) ?? .object([])
      return ofAgent ? ChildLog.event(wire) : Event.fromWire(wire)
    }
    let before = pending().count
    let finished = events.compactMap(track)
    emit(.events, events)
    emit(.history, HistoryNotice(id: 0, sessionId: id, through: at + rows.count))
    if pending().count != before { emit(.pending, pending()) }
    for request in finished { emit(.request, request) }
  }

  /// Follows one event, and returns the request it ends.
  private func track(_ event: Event) -> Request? {
    guard let shared else { return nil }
    let requestId = event.requestId
    if starts[requestId] == nil { starts[requestId] = event.seq }
    switch event.payload {
    case .inputAccepted(let input) where input.kind == "steer":
      if let steered = input.requestId { known?.steered.insert(steered) }
    case .assistantMessage(let text):
      shared.messages[requestId] = text.text
      shared.written[requestId] = text.modelCallIndex + 1
    case .runStarted(let model): self.model = model
    default: break
    }
    if Session.endsRequest(event) {
      let request = Session.ended(event, shared.messages.removeValue(forKey: requestId))
      shared.written[requestId] = nil
      if running == requestId { running = nil }
      requests[requestId] = request
      return request
    }
    if requests[requestId]?.result != nil { return nil }
    var status = RequestStatus.running
    if case .queued = event.payload { status = .queued }
    if status == .running { running = requestId }
    requests[requestId] = Request(requestId: requestId, status: status)
    return nil
  }

  /// Reads a row of the pending list, whose id is its position plus one.
  private func read(_ row: JSON, _ id: Int) {
    guard let shared else { return }
    if let add = row["add"] {
      let requestId = add["request_id"]?.string ?? ""
      shared.waiting[id] = Pending(
        meta: add["meta"], prompt: add["text"]?.string ?? "", requestId: requestId,
        steer: add["steer"]?.bool ?? false)
      if requests[requestId] == nil {
        requests[requestId] = Request(requestId: requestId, status: .pending)
      }
      return emit(.pending, pending())
    }
    guard let gone = row["drop"]?.int ?? row["refuse"]?.int,
      let input = shared.waiting.removeValue(forKey: gone)
    else { return }
    emit(.pending, pending())
    if row["refuse"] == nil { return }
    let code = row["code"]?.string ?? ""
    let withdrawn = code == "withdrawn"
    let status = withdrawn ? RequestStatus.cancelled : .failed
    let request = Request(
      requestId: input.requestId,
      result: Result(status: status, error: withdrawn ? "cancelled" : code), status: status)
    requests[input.requestId] = request
    emit(.request, request)
  }

  /// Keeps an input of a shared session on this device, which sends it on.
  func keep(_ options: SendOptions) async throws -> Request {
    let requestId = options.requestId ?? randomUUID()
    if let sent = requests[requestId] {
      if options.steer == true && sent.status == .queued {
        _ = try await steer(requestId: requestId)
      }
      return requests[requestId] ?? sent
    }
    // The prefix marks the prompts of agents, whose names a device reads without it.
    if ofAgent && ChildLog.caller(requestId) != nil { throw CommandError(code: "invalid-command") }
    // The command names each file by its digest, and the bytes go up ahead of it.
    let files = try await files.keep(options.attachments)
    let command = JSON.object([
      ("type", "send"), ("request_id", .string(requestId)), ("text", .string(options.prompt)),
      ("steer", .bool(options.steer ?? false)), ("hand", options.hand.map { .string($0) }),
      ("meta", options.meta), ("attachments", files.isEmpty ? nil : .array(files)),
    ])
    guard let follow = shared?.follow else { throw ClosedError() }
    try await follow.keep(command)
    return requests[requestId] ?? Request(requestId: requestId, status: .pending)
  }

  /// Sends a command to the process that runs a shared session, and returns its answer.
  func ask(_ type: String, _ requestId: String?, _ fields: [(String, JSON?)] = []) async throws
    -> String
  {
    guard let follow = try active().shared?.follow else { throw ClosedError() }
    let command = JSON.object(
      [("type", .string(type)), ("request_id", requestId.map { .string($0) })] + fields)
    guard let answer = try await follow.command(command) else {
      throw Store.RemoteError(code: "unavailable")
    }
    if answer == "invalid-command" { throw CommandError(code: answer) }
    return answer
  }

  /// Sends a prompt to an agent through the process that runs a shared session.
  func askChild(
    _ id: Int, _ prompt: String, _ requestId: String, _ steer: Bool, _ completion: JSON
  ) async throws -> Request {
    if completion != .string("host") { throw CommandError(code: "unsupported") }
    _ = try AgentTree.check(prompt, requestId)
    let answer = try await ask(
      "agent", requestId,
      [("agent", .number(Double(id))), ("steer", .bool(steer)), ("text", .string(prompt))])
    switch answer {
    case "sent": return Request(requestId: requestId, status: .queued)
    case "conflict": throw CommandError(code: answer)
    case "unknown-agent": throw UnknownChildError(id: id)
    case "closing", "refused", "unread-full": throw ChildRefusedError(id: id, reason: answer)
    default: throw Store.RemoteError(code: "unavailable")
    }
  }

  /// Cancels an open request of a shared session. A pending one that this device never tried to
  /// send ends at once. A cancel names a request the brain holds, so one that may be on its way gets
  /// there first.
  func cancelShared(_ request: Request, note: Bool = true) async throws {
    let requestId = request.requestId
    if requests[requestId]?.status == .pending {
      if try await withdraw(requestId) { return }
      try await reached(requestId)
    }
    guard let now = requests[requestId], Session.open(now) else { return }
    if let brain { _ = try await brain.cancel(requestId: requestId, note: note) }
    else { _ = try await ask("cancel", requestId, [("note", .bool(note))]) }
  }

  /// Takes back a pending request. Returns false once an attempt to send it began.
  func withdraw(_ requestId: String) async throws -> Bool {
    guard let follow = shared?.follow else { throw ClosedError() }
    return try await follow.withdraw(requestId)
  }

  /// Returns once a request is no longer pending.
  private func reached(_ requestId: String) async throws {
    let done = Future<Void>()
    let check: @ZeptosActor () -> Void = { [weak self] in
      guard let self, self.status == .open, self.requests[requestId]?.status == .pending else {
        return done.resolve(())
      }
    }
    let events = on(.events) { _ in check() }
    let request = on(.request) { _ in check() }
    let status = on(.status) { _ in check() }
    check()
    await done.value
    off(.events, events)
    off(.request, request)
    off(.status, status)
    _ = try active()
  }
}

extension EventKey where Map == Session.EventMap, Value == Session.Connection {
  /// Whether the remote store answers, on a client with `remote`.
  public static var connection: Self { .init("connection") }
}

extension EventKey where Map == Session.EventMap, Value == [Session.Pending] {
  /// The inputs that wait for the log changed, on a client with `remote`.
  public static var pending: Self { .init("pending") }
}

extension Client {
  /// A session of the remote store.
  public struct Entry: Sendable, Equatable {
    /// When the session first had a row.
    public let createdAt: Date
    /// The session's id.
    public let id: String
  }

  /// Lists the sessions of the client's `remote` store, the oldest first. Offline, lists those this
  /// device knew. Throws `Session.InvalidOptionError` without `remote`.
  public static func list(_ client: Client) async throws -> [Entry] {
    var entries: [Entry] = []
    var known = Set<String>()
    try await Rows.copy(
      scope: "sessions", live: false, local: client.store, remote: client.remote(),
      signal: AbortController().signal
    ) { rows in
      for row in rows {
        let read = try JSON.parse(row)
        guard let id = read["session"]?.string, known.insert(id).inserted else { continue }
        let createdAt = Date(timeIntervalSince1970: (read["at"]?.number ?? 0) / 1000)
        entries.append(Entry(createdAt: createdAt, id: id))
      }
    }
    return entries
  }

  /// Yields the rows of a scope of the client's `remote` store, such as `app/threads`: first the
  /// ones this device copied, also offline, then each new one, until the loop ends. The app appends
  /// rows with `remote.append`, and zeptos never reads them. Throws `Session.InvalidOptionError`
  /// without `remote`.
  public static func follow(_ client: Client, scope: String) throws
    -> AsyncThrowingStream<[String], Error>
  {
    let remote = try client.remote()
    let local = client.store
    let ended = AbortController()
    return AsyncThrowingStream { continuation in
      Task { @ZeptosActor in
        do {
          try await Rows.copy(
            scope: scope, live: true, local: local, remote: remote, signal: ended.signal
          ) { continuation.yield($0) }
          continuation.finish()
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in Task { @ZeptosActor in ended.abort() } }
    }
  }

  /// Yields an app's scope. Same as `Client.follow`.
  public func follow(scope: String) throws -> AsyncThrowingStream<[String], Error> {
    try Client.follow(self, scope: scope)
  }

  private func remote() throws -> Store {
    if let remote = options.remote { return remote }
    throw Session.InvalidOptionError(
      option: "remote", reason: "is required to read what devices share")
  }
}
