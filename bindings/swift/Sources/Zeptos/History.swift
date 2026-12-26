/// A history cursor counts committed rows. The first row has wire sequence zero.
extension Session {
  /// A page of durable events, with a cursor for the next read.
  public struct History: Sendable, Equatable {
    public let events: [Event]
    public let hasMore: Bool
    public let next: Int
    /// A legacy child journal predates the event log.
    public let partial: Bool
  }

  /// A log append committed this many rows in total. Node zero identifies the root.
  public struct HistoryNotice: Sendable, Equatable {
    public let id: Int
    public let sessionId: String
    public let through: Int
  }

  /// Reads the root log after an exclusive cursor, at most 500 events per page.
  public static func history(_ session: Session, after: Int = 0, limit: Int = 100) async throws
    -> History
  {
    try await session.active().page(session.id, after, limit, child: nil)
  }

  public func history(after: Int = 0, limit: Int = 100) async throws -> History {
    try await Session.history(self, after: after, limit: limit)
  }

  func page(_ id: String, _ after: Int, _ limit: Int, child: ChildLog?) async throws -> History {
    // A shared session may be an agent's, whose prompts keep the ids that `sendChild` gave.
    try await store.page(id, after, limit, child: child != nil || shared != nil,
      partial: child?.partial ?? false)
  }

  /// A single ordered chain drains all nodes before the root releases its lease.
  func record(_ json: String, node: UInt32, id: String, state: OpenState) {
    guard !state.journalRefused, !state.logFailed else { return }
    state.unwritten.append(json)
    guard state.unwritten.count == 1 else { return }
    let previous = writing
    // The row that creates a child lands before its first event. A later tree row waits for the
    // log, so the log ends a turn before the tree does.
    let saving = saving
    writing = Future.run {
      await previous.value
      let rows = state.unwritten
      state.unwritten = []
      if node != 0 { await saving.value }
      guard self.storeFailure == nil else {
        state.logFailed = true
        return
      }
      do {
        try await self.store.append("log/\(id)", state.written, rows)
        state.written += rows.count
        self.emit(.history, HistoryNotice(id: Int(node), sessionId: id, through: state.written))
      } catch {
        state.logFailed = true
        self.storeFailed(error)
      }
    }
  }

  func storeFailed(_ error: Error) {
    storeFailure = error
    emit(.error, ListenerError(error: error, event: nil))
    Task { @ZeptosActor in await self.dispose() }
  }
}

extension EventKey where Map == Session.EventMap, Value == Session.HistoryNotice {
  /// Signals a committed append. Read the log from the last cursor to catch up.
  public static var history: Self { .init("history") }
}

/// The durable admission index and the request projection of one child log.
@ZeptosActor final class ChildLog {
  static let prefix = "host-message-id-"
  let id: String
  var retained: Bool
  var count = 0
  var written = 0
  var partial = false
  /// The run that the log starts and does not end, once restored, by its name in the engine.
  var unended: (model: String, request: String)?
  var prompts: [[UInt8]: (text: String, steer: Bool, completion: JSON)] = [:]
  var refused: [[UInt8]: String] = [:]
  private var requests: [[UInt8]: Session.Request] = [:]
  private var messages: [[UInt8]: String] = [:]

  init(_ id: String, retained: Bool) {
    self.id = id
    self.retained = retained
  }

  static func caller(_ name: String) -> String? {
    guard name.utf8.starts(with: prefix.utf8) else { return nil }
    return String(decoding: name.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
  }

  /// Only the envelope and input identity fields name requests. Tool data stays opaque.
  static func event(_ wire: JSON) -> Event {
    guard var fields = wire.entries else { return Event.fromWire(wire) }
    for i in fields.indices {
      let (key, field) = fields[i]
      if key == "request_id", let name = field.string, let id = caller(name) {
        fields[i].1 = .string(id)
      } else if key == "payload", var payload = field.entries {
        for j in payload.indices where ["request_id", "message_id"].contains(payload[j].0) {
          if let name = payload[j].1.string, let id = caller(name) { payload[j].1 = .string(id) }
        }
        fields[i].1 = .object(payload)
      }
    }
    return Event.fromWire(.object(fields))
  }

  func get(_ request: String) -> Session.Request? { requests[Array(request.utf8)] }

  func start(_ request: String, _ status: Session.RequestStatus) {
    let key = Array(request.utf8)
    requests[key] = .init(requestId: request, status: status)
  }

  func finish(_ request: String, _ status: Session.RequestStatus, _ reason: String) {
    let key = Array(request.utf8)
    requests[key] = .init(requestId: request, result: .init(status: status, error: reason),
      status: status)
  }

  /// Only a journal resume's `running` can reopen an interrupted request.
  func stopped() {
    for request in requests.values where request.result == nil {
      finish(request.requestId, .failed, Session.lostError)
    }
  }

  func observe(_ event: Event, committing: Future<Void>? = nil, state: Session.OpenState? = nil) {
    let key = Array(event.requestId.utf8)
    switch event.payload {
    case .running, .runStarted: start(event.requestId, .running)
    case .queued: start(event.requestId, .queued)
    case let .assistantMessage(text): messages[key] = text.text
    default: break
    }
    guard Session.endsRequest(event) else { return }
    let request = Session.ended(event, messages.removeValue(forKey: key))
    guard let committing else {
      requests[key] = request
      return
    }
    // The outcome counts once the log holds it. After a restart the request still reads as lost.
    start(event.requestId, .running)
    committing.then { _ in
      if state?.logFailed != true { self.requests[key] = request }
    }
  }

  func restore(_ store: Store, journaled: Bool) async throws {
    let admissions = try await Session.readAll(store, "child/\(id)")
    count = admissions.count
    for row in admissions {
      let record = try JSON.parse(row)
      guard let request = record["request_id"]?.string else {
        throw BaseError("The child admission is corrupt.")
      }
      let key = Array(request.utf8)
      if let text = record["prompt"]?.string, let steer = record["steer"]?.bool {
        let completion = record["completion"] ?? .string("host")
        guard Session.ChildCompletion.valid(completion, hostOnly: steer) else {
          throw Session.CommandError(code: "corrupt")
        }
        prompts[key] = (text, steer, completion)
        start(request, .queued)
      } else if record["cancelled"]?.bool == true {
        finish(request, .cancelled, "cancelled")
      } else if let reason = record["refused"]?.string {
        refused[key] = reason
        requests[key] = nil
      } else { throw BaseError("The child admission is corrupt.") }
    }
    let rows = try await Session.readAll(store, "log/\(id)")
    written = rows.count
    for row in rows {
      let wire = try JSON.parse(row)
      let event = Self.event(wire)
      observe(event)
      switch event.payload {
      case let .runStarted(model): unended = wire["request_id"]?.string.map { (model, $0) }
      case .runCompleted, .runFailed: unended = nil
      default: break
      }
    }
    stopped()
    let markers = try await store.read("partial/\(id)", 0, 1)
    partial = !markers.isEmpty
    if journaled && rows.isEmpty && !partial {
      try await store.append("partial/\(id)", 0, ["true"])
      partial = true
    }
  }
}
