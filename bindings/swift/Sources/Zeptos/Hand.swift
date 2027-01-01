import Foundation

/// Options and attachment errors of the `hand` plugin.
public enum Hand {
  enum Endpoint: Sendable {
    case command(String)
    case connect(@ZeptosActor @Sendable (_ sessionId: String) async throws -> any Hand.Socket)
    case socket(Address)
  }

  /// Where a hand listens, and what its WebSocket upgrade carries.
  struct Address: Sendable {
    let caFile: String?
    let headers: [String: String]
    let token: String
    let url: String

    /// The header lines of an upgrade. An address that signs callers in by `authorization` takes
    /// that header, so the token travels in its own. Nil for a header that the upgrade sets
    /// itself, or one with a character that no header holds.
    var lines: String? {
      let own: Set = ["connection", "host", "upgrade", HandWire.tokenHeader]
      let symbols = Set("!#$%&'*+-.^_`|~".utf8)
      let plain = { (value: String) in value.utf8.allSatisfy { $0 == 9 || $0 >= 32 && $0 != 127 } }
      for (name, value) in headers {
        let lowered = name.lowercased()
        guard !name.isEmpty, plain(value), !own.contains(lowered),
          !lowered.hasPrefix("sec-websocket-"),
          name.utf8.allSatisfy({
            symbols.contains($0) || 48...57 ~= $0 || 65...90 ~= $0 || 97...122 ~= $0
          })
        else { return nil }
      }
      guard plain(token) else { return nil }
      let taken = headers.keys.contains { $0.lowercased() == "authorization" }
      let hand = taken ? "\(HandWire.tokenHeader): \(token)" : "Authorization: Bearer \(token)"
      return ([hand] + headers.map { "\($0.key): \($0.value)" }).map { "\($0)\r\n" }.joined()
    }
  }

  /// A connection to a hand that the host opened: one JSON frame per text message, as the
  /// `WebSocket` that `connect` returns in `plugins/hand.ts`.
  @ZeptosActor public protocol Socket: AnyObject, Sendable {
    /// Ends the connection, which fails a `receive` that waits.
    func close()
    /// Returns the next text message. Throws once the connection ended.
    func receive() async throws -> String
    /// Sends one text message.
    func send(_ text: String) async throws
  }

  /// How to reach one hand. The static library supplies the codec in place of a wasm module.
  public struct Options: Sendable {
    let endpoint: Endpoint
    /// Exact, case-sensitive workspace tool names. Nil permits all and an empty list denies all.
    /// It covers no agent tool and no script, only the workspace calls that a script makes.
    public var allowedTools: [String]?
    /// Where Code Mode cells run. With `.brain`, they run in this process and only their tool
    /// calls go to the hand. With `.hand`, each script also runs in the hand's sandbox, and none
    /// falls back to this process: this process keeps the session's loop, journal, and snapshots,
    /// so a script still thaws after this process restarts. A message or a cancel does not wait
    /// for a script. A hand that restarts ends the scripts it ran, and one older than 0.6.6 fails
    /// each script with a text that says so. A client's hands all name the same place, and
    /// `.hand` takes no `sandbox()` with `files` or an `image`.
    public var cells = Cells.brain
    /// With `id`, what the hand is good for, such as `16 cores and Docker, for full test runs`.
    /// Sessions on another hand then offer the model `run_on_hand`, which runs a command here with
    /// the files of the session's workspace and brings back what the command changed. Both
    /// workspaces are clones of one git repository. `allowedTools`, if set, needs `sh.command`.
    public var description: String?
    /// The selector for session creation and individual turns. One hand of a client may have none
    /// if each other one has a `description`. Every turn then runs on it, and the others only take
    /// `run_on_hand` calls.
    public var id: String?
    /// With `workspace`, closes the connection or ends the command's process this many milliseconds
    /// after a turn that used the hand. Nil keeps the hand until the session closes.
    public var idleMs: Double?
    /// The local directory whose facts the harness reports. Defaults to the current directory.
    public var root: String?
    /// Whether agents inherit the session's hand, or `.isolate` gives each a hand of its own.
    /// `.isolate` needs `workspace`, and `command` or `connect`. `ZEPTOS_AGENT_SESSION` in the
    /// environment of `command`, or the id that `connect` takes, names the agent's session, or for
    /// an agent that another one started, the session of the agent below the root. The variable is
    /// unset for the root. Every hand works in `workspace`, on a machine of its own or on one they
    /// share. An agent's hand ends when its session closes.
    public var scope = Scope.inherit
    /// The directory the hand works in, as the hand reports it. With it the model is called without
    /// the hand, and the first tool call connects to it or starts its command. A hand that reports
    /// another directory runs nothing. Nil attaches the hand before the model call.
    public var workspace: String?

    /// Whose sandbox runs the Code Mode cells.
    public enum Cells: String, Sendable { case brain, hand }

    /// Whether agents run their calls on the session's hand or on hands of their own.
    public enum Scope: String, Sendable { case inherit, isolate }

    /// Starts `command` under `sh -c` on macOS and exchanges one JSON frame per line.
    public init(
      allowedTools: [String]? = nil, cells: Cells = .brain, command: String, description: String? = nil,
      id: String? = nil, idleMs: Double? = nil, root: String? = nil,
      scope: Scope = .inherit, workspace: String? = nil
    ) {
      endpoint = .command(command)
      self.allowedTools = allowedTools
      self.cells = cells
      self.description = description
      self.id = id
      self.idleMs = idleMs
      self.root = root
      self.scope = scope
      self.workspace = workspace
    }

    /// Attaches over the connection `connect` returns for a session's id. It runs again after the
    /// connection drops. The hand sends its tools as soon as it is connected, so `receive` returns
    /// also the messages that arrived before the first call.
    public init(
      allowedTools: [String]? = nil, cells: Cells = .brain,
      connect: @escaping @ZeptosActor @Sendable (_ sessionId: String) async throws -> any Socket,
      description: String? = nil, id: String? = nil, idleMs: Double? = nil,
      root: String? = nil, scope: Scope = .inherit, workspace: String? = nil
    ) {
      endpoint = .connect(connect)
      self.allowedTools = allowedTools
      self.cells = cells
      self.description = description
      self.id = id
      self.idleMs = idleMs
      self.root = root
      self.scope = scope
      self.workspace = workspace
    }

    /// Attaches to `ws://HOST:PORT` or `wss://HOST` with `token` as the bearer in the WebSocket
    /// upgrade. A link that drops is dialed again, and the hand's kept replies resume its calls
    /// while the hand's process lives. After a restart of the hand, a call it held has an unknown
    /// outcome.
    ///
    /// - Parameters:
    ///   - caFile: A PEM file of the certificates `wss://` trusts in place of the system's.
    ///   - headers: Sent with each upgrade, such as the `authorization` a private address asks for.
    ///     With `authorization`, `token` travels in `x-zeptos-hand-token` instead.
    public init(
      allowedTools: [String]? = nil, caFile: String? = nil, cells: Cells = .brain,
      description: String? = nil, headers: [String: String] = [:], id: String? = nil, idleMs: Double? = nil,
      root: String? = nil, token: String, url: String, workspace: String? = nil
    ) {
      endpoint = .socket(Address(caFile: caFile, headers: headers, token: token, url: url))
      self.allowedTools = allowedTools
      self.cells = cells
      self.description = description
      self.id = id
      self.idleMs = idleMs
      self.root = root
      self.workspace = workspace
    }
  }

  /// Why a session could not attach to its hand.
  public struct AttachError: ZeptosError {
    public let name = "Hand.AttachError"
    public let shortMessage = "The hand could not be attached."
    public let reason: String
    public var details: String { reason }
  }
}

/// Replaces the workspace with `zeptos hand`, as `plugins/hand.ts` does. An unnamed hand attaches
/// when the session opens. Named hands attach on first selection and stay until session close.
/// Throws for an invalid id or local root. An attachment has one 40 s deadline.
public func hand(_ options: Hand.Options) throws -> Plugin {
  if let id = options.id,
    id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || id.utf8.contains(0)
  {
    throw BaseError("A hand id must be a nonempty string without NUL.")
  }
  if let description = options.description, description.isEmpty || options.id == nil {
    throw BaseError("A hand description needs an `id` and must not be empty.")
  }
  if options.workspace == "" { throw BaseError("A hand workspace must not be empty.") }
  if let idleMs = options.idleMs, options.workspace == nil || !(idleMs >= 0) {
    throw BaseError("A hand needs `workspace` and at least 0 ms for `idleMs`.")
  }
  if options.scope == .isolate {
    var socket = false
    if case .socket = options.endpoint { socket = true }
    if options.workspace == nil || options.id != nil || socket {
      throw BaseError("The scope `isolate` needs `workspace`, and excludes `id` and `url`.")
    }
  }
  if case let .socket(address) = options.endpoint, address.lines == nil {
    throw BaseError("A hand header is not valid, or is one the hand sets itself.")
  }
  let path = options.root ?? "."
  guard let resolved = realpath(path, nil) else {
    throw Workspace.RootError(shortMessage: "\(errnoName(errno)): \(path)")
  }
  let root = String(cString: resolved)
  free(resolved)
  var plugin = Plugin.from(
    id: options.id.map { "hand:\($0)" } ?? "hand",
    config: { context in
      let connection = HandConnection(options, session: context.session.id)
      let agents = HandAgents()
      let unnamed = options.id == nil
      var catalog: Plugin.Workspace.Hand?
      if unnamed && options.workspace == nil { catalog = try await connection.select(root: true) }
      context.session.on(.events) { events in
        for event in events {
          switch event.payload {
          case .runCompleted, .runFailed:
            connection.endTurn(unnamed: unnamed)
            for agent in agents.open.values { agent.turn = connection.turn }
          default: break
          }
        }
      }
      context.session.on(.status) { [weak session = context.session] status in
        guard status == .closed else { return }
        for agent in [connection] + agents.open.values { session?.closings.append(agent.close()) }
      }
      var environment = Workspace.environment(root)
      environment.workdir = options.workspace ?? catalog?.workspace ?? root
      var workspace = Plugin.Workspace(
        environment: environment, hand: catalog,
        run: { call in try await connection.run(call) })
      workspace.cells = connection.cells
      workspace.description = options.description
      workspace.hold = { connection.hold() }
      workspace.selectHand = { root in try await connection.select(root: root) }
      if options.scope == .isolate {
        workspace.forAgent = { [weak session = context.session] agent in
          let own = HandConnection(options, session: context.session.id, agent: agent)
          own.turn = connection.turn
          agents.open[ObjectIdentifier(own)] = own
          return (
            cells: own.cells,
            close: {
              agents.open[ObjectIdentifier(own)] = nil
              session?.closings.append(own.close())
            },
            endTurn: { own.endAgentTurn() },
            run: { call in try await own.run(call) }
          )
        }
      }
      return .init(workspace: workspace)
    })
  plugin.handId = .some(options.id)
  plugin.handDescribed = options.description != nil
  return plugin
}

/// The hands of a session's agents, with the scope `isolate`.
@ZeptosActor private final class HandAgents {
  var open: [ObjectIdentifier: HandConnection] = [:]
}

/// A nested call keeps its transport acknowledgment until the journal accepts its result.
@ZeptosActor final class HandReceipt {
  var ack: (() async -> Void)?
}

/// A single session's hand requests, as `open` in `internal/Hand.ts`: calls go out side by side,
/// and a cell or the end of a turn waits for the requests before it. Only a root selection owes a
/// root CancelTurn. Child calls carry their own session ids, even when both nodes select this
/// connection.
@ZeptosActor private final class HandConnection {
  private typealias Answer = (Bool, String)
  private let allowedTools: [String]?
  private let endpoint: Hand.Endpoint
  private let session: String
  /// The session that the hand's owner reads, for `connect`.
  private let owner: String
  private let host = randomUUID()
  // A hand that declares its workspace is reached with the first call, and rests after a turn.
  private let declared: String?
  private let id: String?
  private let idleMs: Double?
  // The turn of the session, or of the agent, used the hand and has not ended.
  private var inTurn = false
  // The calls that run, and the calls ever made, which show whether the hand rested.
  private var running = 0
  private var calls = 0
  // The sessions whose cells the hand holds, which would end with it.
  private var held: Set<String> = []
  private let cellsHere: Bool
  // Names this connection's cells on the hand, which drops the ones an earlier brain left.
  private let cellRun = UInt64.random(in: 1...(1 << 52))
  // The last drop sent. A step after it must not reach the hand first.
  private var dropping = Future<Void>(value: Void())
  private var resting: Timer?
  private var reaching: Future<Void>?
  private var wire: HandWire?
  private var catalog: HandCodec.Catalog?
  // The runtime of the hand first reached. Another one forgot what the session read.
  private var firstRuntime: String?
  private var attaching: Future<Result<HandCodec.Catalog, Error>>?
  private var closing = false
  private var selected = false
  fileprivate(set) var turn: UInt32 = 1
  // A surviving hand keeps unacked replies by id. Never start a new brain's ids at one.
  private var nextId = UInt64.random(in: 1...(1 << 52))
  // The requests the hand holds, which resume together after a drop.
  private var sent: [UInt64: HandRequest] = [:]
  private var reconnecting: Future<Void>?
  // The last request that runs alone, and the ones since that run side by side.
  private var alone = Future<Void>(value: Void())
  private var beside: [Future<Void>] = []
  private let closed = Future<Void>()

  /// `agent` is the session of the agent, or of its ancestor below the root. Nil is the root.
  init(_ options: Hand.Options, session: String, agent: String? = nil) {
    allowedTools = options.allowedTools
    cellsHere = options.cells == .brain
    declared = options.workspace
    if options.scope == .isolate, case let .command(command) = options.endpoint {
      // The shell sets the name that the command reads, as `attachFor` in `bindings/zig/sdk/session.zig`.
      let name = "ZEPTOS_AGENT_SESSION"
      let line = agent.map { "export \(name)=\($0)" } ?? "unset \(name)"
      endpoint = .command("\(line)\n\(command)")
    } else {
      endpoint = options.endpoint
    }
    owner = agent ?? session
    id = options.id
    idleMs = options.idleMs
    self.session = session
  }

  func select(root: Bool) async throws -> Plugin.Workspace.Hand {
    try Task.checkCancellation()
    guard !closing else { throw Hand.AttachError(reason: "dropped") }
    if let declared {
      if root { selected = true }
      return .init(cells: false, name: id ?? "hand", tools: 0, workspace: declared)
    }
    try await attach()
    try Task.checkCancellation()
    guard !closing, let catalog else { throw Hand.AttachError(reason: "dropped") }
    if root { selected = true }
    // Remote cells dispatch nested calls without consulting the brain.
    var hand = catalog.hand
    if allowedTools != nil { hand.cells = false }
    return hand
  }

  /// Opens the connection and reads the catalog, once for every caller that waits.
  private func attach() async throws {
    if let attaching {
      _ = try await attaching.value.get()
    } else if catalog == nil {
      let current = try HandWire(endpoint, session: owner)
      wire = current
      let pending = Future<Result<HandCodec.Catalog, Error>>()
      attaching = pending
      defer { attaching = nil }
      do {
        let greeting = try await withTaskCancellationHandler {
          try await current.greet(timeout: 40_000)
        } onCancel: {
          Task { @ZeptosActor in current.close(abort: true) }
        }
        try Task.checkCancellation()
        guard !closing else { throw Hand.AttachError(reason: "dropped") }
        catalog = greeting
        firstRuntime = firstRuntime ?? greeting.runtime
        listen(current)
        pending.resolve(.success(greeting))
      } catch {
        current.close(abort: true)
        wire = nil
        pending.resolve(.failure(error))
        throw error
      }
    }
  }

  /// Reaches a hand that declares its workspace, or returns why a call on it cannot run.
  private func reach(_ signal: AbortSignal) async -> String? {
    // A command's process that ended is started again, and a socket dials itself.
    if case .command = endpoint, wire == nil, reaching == nil { catalog = nil }
    if catalog == nil {
      let pending = reaching ?? Future<Void>()
      if reaching == nil {
        reaching = pending
        Task { @ZeptosActor in
          await dial()
          reaching = nil
          pending.resolve(())
        }
      }
      let settled = Future<Void>()
      let token = signal.onAbort { settled.resolve(()) }
      Task { @ZeptosActor in
        await pending.value
        settled.resolve(())
      }
      await settled.value
      signal.removeListener(token)
    }
    guard !signal.aborted, !closing, let catalog else { return Self.notDispatched }
    if catalog.hand.workspace == declared { return nil }
    let reported = catalog.hand.workspace ?? ""
    // Another call may have dropped it already.
    if running == 1 { letGo() }
    return "The hand works in \(reported), not in \(declared ?? ""), so this call did not run."
  }

  /// Attaches, again and again for 30 s unless a command starts the hand.
  private func dial() async {
    let deadline = monotonicMs() + 30_000
    while !closing {
      do { return try await attach() } catch {
        let reason = (error as? Hand.AttachError)?.reason
        if case .command = endpoint { return }
        if reason == nil || reason == "refused" || reason == "invalid-url" { return }
        if monotonicMs() >= deadline { return }
        await sleep(ms: 500)
      }
    }
  }

  private func letGo() {
    let last = wire
    wire = nil
    catalog = nil
    last?.close(abort: false)
  }

  /// Lets the hand go once no call came for `idleMs`, unless another turn took it.
  private func rest() {
    resting?.cancel()
    guard let idleMs, !closing else { return }
    let seen = calls
    resting = Timer(ms: idleMs) {
      if self.inTurn || self.closing { return }
      // The agents a turn leaves running call on.
      if self.calls != seen || self.running > 0 || !self.held.isEmpty || self.reaching != nil {
        return self.rest()
      }
      self.letGo()
    }
  }

  func run(_ call: Plugin.Workspace.Call) async throws -> (Bool, String) {
    if let allowedTools, call.cell || !allowedTools.contains(where: { JSON.same($0, call.name) }) {
      return (true, "Tool not allowed by this hand.")
    }
    began(call.sessionId)
    defer { running -= 1 }
    if declared != nil, let refusal = await reach(call.signal) { return (true, refusal) }
    guard catalog != nil, !closing else { throw BaseError("The hand is not attached.") }
    return await enqueue(.call(call)).value
  }

  /// Keeps the hand between the steps of a `run_on_hand` call, until the returned function runs.
  func hold() -> @ZeptosActor () -> Void {
    running += 1
    return {
      self.running -= 1
      // No end of a turn follows the call of an agent that outlives the session's.
      if !self.inTurn { self.rest() }
    }
  }

  /// Counts a call or a script of `sessionId` that uses the hand.
  private func began(_ sessionId: String) {
    if owner != session || sessionId == session { inTurn = true }
    calls += 1
    running += 1
  }

  /// The hand's sandbox for the session's scripts, or nil if this process runs them. `allowedTools`
  /// still covers each call that a script makes.
  var cells: Plugin.Workspace.Cells? {
    if cellsHere { return nil }
    return .init(
      drop: { sessionId, op in self.drop(sessionId, op) },
      step: { step in await self.step(step) })
  }

  /// A hand that is out of reach does not hear a drop.
  private func drop(_ sessionId: String, _ op: UInt64?) {
    if op == nil { held.remove(sessionId) }
    guard let wire, let frame = try? HandCodec.drop(sessionId, op: op, id: nextId, run: cellRun)
    else { return }
    // Its reply names no request, so the reader skips it.
    nextId += 1
    let before = dropping
    dropping = Future<Void>.run {
      await before.value
      try? await wire.send(frame)
    }
  }

  /// Runs one cell operation in the hand's sandbox, as `step` in `internal/Hand.ts`: its payload
  /// goes out in pieces, and its report comes back in pieces. A failure ends the cell, since the
  /// sandbox held its state.
  private func step(_ step: CellModule.Step) async -> CellModule.Outcome {
    // `piece_bytes` and `max_transfer_bytes` in `bindings/zig/host/cell_steps.zig`.
    let pieceBytes = 512 << 10
    let maxReportBytes = 64 << 20
    let failed = CellModule.failed
    held.insert(step.sessionId)
    began(step.sessionId)
    defer { running -= 1 }
    if declared != nil, let refusal = await reach(step.signal) { return failed(refusal) }
    guard catalog != nil, !closing else { return failed("The hand is not attached.") }
    await dropping.value
    let payload = Array(step.payload.utf8)
    var report: [UInt8] = []
    var size = 0
    var sent = 0
    var resent = 0
    while true {
      let end = min(payload.count, sent + pieceBytes)
      let sending = sent < payload.count
      let answer = await request(
        .piece(
          .init(
            at: sending ? sent : report.count, data: sending ? payload[sent..<end] : nil,
            more: end < payload.count, run: cellRun, step: step)), turn: turn)
      if step.signal.aborted { return failed("The script was interrupted.") }
      if answer.0 && answer.1 == Self.notDispatched {
        // The link dropped before the hand read the request, and stands again, so nothing ran.
        resent += 1
        if wire != nil && !closing && resent <= 8 { continue }
        return failed("The hand was out of reach, so the script stopped here.")
      }
      if answer.0 { return failed(answer.1) }
      // An older hand answers `null` to an operation it does not know.
      guard let value = try? JSON.parse(answer.1), let encoded = value["data"]?.string,
        let data = Data(base64Encoded: encoded),
        let whole = value["size"]?.number.flatMap({ Int(exactly: $0) }),
        let status = value["status"]?.number.flatMap({ UInt32(exactly: $0) })
      else {
        return failed(
          "The hand runs an older zeptos that cannot run this session's scripts. "
            + "Update zeptos on the hand.")
      }
      sent = end
      if sent < payload.count { continue }
      if sending { size = whole }
      // The hand names the size, so a faulty one must not exhaust this process.
      guard size <= maxReportBytes, !data.isEmpty, data.count <= size - report.count else {
        return failed(Self.lostStep)
      }
      report.append(contentsOf: data)
      if report.count < size { continue }
      guard report.first == UInt8(ascii: "{") else { return failed(Self.lostStep) }
      return (String(decoding: report, as: UTF8.self), min(status, 2))
    }
  }

  private static let lostStep =
    "The hand's connection failed while it ran this script, so the script ended."

  /// Counts `idleMs` from here. An agent ends no turn on a hand, its own or a shared one.
  func endAgentTurn() {
    inTurn = false
    if !closing && catalog != nil { rest() }
  }

  func endTurn(unnamed: Bool) {
    let used = inTurn
    inTurn = false
    if !closing && (unnamed || selected || used) && catalog != nil {
      let ended = enqueue(.endTurn)
      Task { @ZeptosActor in
        _ = await ended.value
        if !self.inTurn { self.rest() }
      }
    }
    selected = false
    turn &+= 1
  }

  /// Ends the connection after the requests queued before it, and settles once it ended.
  func close() -> Future<Void> {
    guard !closing else { return closed }
    closing = true
    resting?.cancel()
    if attaching != nil { wire?.close(abort: true) }
    let timer = Timer(ms: 5000) {
      self.wire?.close(abort: true)
      self.closed.resolve(())
    }
    let before = [alone, dropping] + beside
    Task { @ZeptosActor in
      for request in before { await request.value }
      timer.cancel()
      let last = self.wire
      self.wire = nil
      last?.close(abort: false)
      self.closed.resolve(())
    }
    return closed
  }

  /// Capture the turn before queuing. The root can finish before the hand reads this request.
  private func enqueue(_ ask: HandCodec.Ask) -> Future<Answer> {
    let number = turn
    let after = Future<Void>()
    let ordered: Bool
    if case .call(let call) = ask { ordered = call.cell } else { ordered = true }
    let before = ordered ? [alone] + beside : [alone]
    if ordered {
      alone = after
      beside = []
    } else {
      beside.removeAll { $0.isSettled }
      beside.append(after)
    }
    return Future<Answer>.run {
      for request in before { await request.value }
      defer { after.resolve(Void()) }
      return await self.request(ask, turn: number)
    }
  }

  /// Reads frames until the connection drops, and gives each reply to its request.
  private func listen(_ next: HandWire) {
    Task { @ZeptosActor in
      while let text = try? await next.next() {
        for request in Array(self.sent.values) where request.heard(text, from: next) { break }
      }
      guard self.wire === next else { return }
      self.wire = nil
      next.close(abort: true)
      if !self.sent.isEmpty { _ = await self.connected() }
    }
  }

  /// The connection, dialed again if it dropped, or nil for a hand out of reach.
  private func connected() async -> HandWire? {
    if let wire { return wire }
    if let reconnecting {
      await reconnecting.value
      return wire
    }
    let done = Future<Void>()
    reconnecting = done
    repeat {
      let same = await redial()
      let held = Array(sent.values)
      if same, !held.isEmpty {
        // Never send an operation twice, even when its first send reported an error.
        let ids = held.map { String($0.id) }.joined(separator: ",")
        try? await wire?.send(#"{"type":"resume","pending":[\#(ids)]}"#)
      }
      if !same { for request in held { settle(request, with: nil) } }
      // The new connection may have dropped before the resume went out.
    } while wire == nil && !sent.isEmpty
    reconnecting = nil
    done.resolve(())
    return wire
  }

  /// Reconnect only resumable sockets. A changed runtime can take new calls, but it cannot
  /// report on the old hand's work, even when it replies that it never received the id.
  private func redial() async -> Bool {
    if case .command = endpoint { return false }
    guard let previous = catalog, previous.resumable else { return false }
    let deadline = monotonicMs() + 30_000
    while !closing && monotonicMs() < deadline {
      do {
        let current = try HandWire(endpoint, session: owner)
        let greeting = try await current.greet(timeout: max(0, deadline - monotonicMs()))
        if closing || greeting.hand.workspace != previous.hand.workspace
          || greeting.hand.tools != previous.hand.tools || greeting.hand.cells != previous.hand.cells
        {
          current.close(abort: true)
          return false
        }
        catalog = greeting
        wire = current
        listen(current)
        return JSON.same(greeting.runtime, previous.runtime)
      } catch {
        if !closing { await sleep(ms: 500) }
      }
    }
    return false
  }

  private func settle(_ request: HandRequest, with answer: (Bool, String)?) {
    sent[request.id] = nil
    request.answer.resolve(answer)
  }

  private static let notDispatched =
    "The hand's connection dropped before the hand received this call, so it did not run."

  private func request(_ ask: HandCodec.Ask, turn: UInt32) async -> Answer {
    var call: Plugin.Workspace.Call?
    var step: CellModule.Step?
    switch ask {
    case .call(let asked): call = asked
    case .endTurn: break
    case .piece(let piece): step = piece.step
    }
    let signal = call?.signal ?? step?.signal
    let dispatch = call?.dispatch ?? step?.dispatch
    let notDispatched = Self.notDispatched
    let notReceived = "the hand never received this operation before its connection dropped; "
      + "it was not dispatched"
    let notStarted = "The hand call did not start."
    let request = HandRequest(id: nextId, ask: ask)
    nextId += 1
    let lost = {
      step == nil ? request.callbacks.lost(cell: call?.cell == true) : Self.lostStep
    }
    while true {
      if let signal, closing || signal.aborted { return (true, notStarted) }
      guard let current = await connected(), let catalog else { return (true, notDispatched) }
      let same = firstRuntime.map { JSON.same($0, catalog.runtime) } ?? false
      guard let frame = try? HandCodec.request(
        ask, id: request.id, resumable: catalog.resumable,
        fresh: call.map { $0.name == "Write" && !$0.resumed && same } ?? false,
        session: session, turn: turn, host: host)
      else { return (true, lost()) }
      if let signal {
        guard (try? await dispatch?()) == true, !closing, !signal.aborted else {
          return (true, notStarted)
        }
      }
      // A connection that dropped meanwhile needs another, and the lease another look.
      guard wire === current else { continue }
      request.settle = { [weak self] in self?.settle(request, with: $0) }
      sent[request.id] = request
      // A send that fails shows as the connection's end, which resumes the request.
      try? await current.send(frame)
      break
    }
    // An interrupted script leaves at once. The request stays in `sent`, so its late reply still
    // gets its ack.
    let token = step?.signal.onAbort { request.answer.resolve(nil) }
    defer { if let token { step?.signal.removeListener(token) } }
    guard let answer = await request.answer.value else { return (true, lost()) }
    await request.ack?()
    return answer.0 && answer.1 == notReceived ? (true, notDispatched) : answer
  }
}

/// A request the hand holds, as `Sent` in `internal/Hand.ts`.
@ZeptosActor private final class HandRequest {
  let id: UInt64
  let answer = Future<(Bool, String)?>()
  let callbacks = HandCallbacks()
  /// Acks a reply that waits for no receipt.
  private(set) var ack: (() async -> Void)?
  var settle: (@ZeptosActor ((Bool, String)?) -> Void)?
  private let ask: HandCodec.Ask
  private var call: Plugin.Workspace.Call? {
    if case .call(let call) = ask { return call }
    return nil
  }

  init(id: UInt64, ask: HandCodec.Ask) {
    self.id = id
    self.ask = ask
  }

  /// Reads a frame, and returns whether it was the reply. Its ack waits for the receipt, if any.
  func heard(_ text: String, from wire: HandWire) -> Bool {
    let reply: (Bool, String)?
    // Bytes that are not a frame end the call, as `zeptos` ends it.
    do { reply = try HandCodec.reply(text, id: id, ask: ask) } catch {
      settle?(nil)
      return false
    }
    guard let reply else {
      if let call, call.cell { callbacks.receive(text, tools: call.tools, wire: wire) }
      return false
    }
    let frame = #"{"type":"ack","ids":[\#(id)]}"#
    if let receipt = call?.receipt {
      receipt.ack = { try? await wire.send(frame) }
    } else if case .piece = ask {
      Task { @ZeptosActor in try? await wire.send(frame) }
    } else {
      ack = { try? await wire.send(frame) }
    }
    settle?(reply)
    return true
  }
}

/// Callback tools can overlap. Report their results in arrival order if the hand loses the cell.
@ZeptosActor private final class HandCallbacks {
  private var called: [(name: String, result: (Bool, String)?)] = []

  func receive(_ text: String, tools: Plugin.Workspace.NestedTools?, wire: HandWire) {
    guard let frame = try? JSON.parse(text), frame["type"]?.string == "callback",
      let name = frame["name"]?.string, let number = frame["id"]?.number,
      let id = UInt64(exactly: number), id < (1 << 53)
    else { return }
    let callId = frame["context"]?["call_id"]?.string ?? ""
    let input = frame["input"] ?? .null
    let index = called.count
    called.append((name, nil))
    Task { @ZeptosActor in
      let answer: (Bool, String)
      if let tools, tools.names.contains(where: { JSON.same($0, name) }) {
        answer = await tools.run(callId, input == .null ? "{}" : input.text, name)
      } else {
        answer = (true, "the brain has no host tool named `\(name)`")
      }
      called[index].result = answer
      try? await wire.send(HandCodec.callbackResult(id, answer))
    }
  }

  func lost(cell: Bool) -> String {
    let action = cell ? "ran this cell" : "held this call"
    var text = "The hand's connection failed while it \(action), so its outcome is unknown "
      + "and it was not retried."
    guard !called.isEmpty else { return text }
    text += " Before the connection failed, the cell called these host tools:"
    for entry in called {
      text += "\n- \(entry.name) "
      guard let (failed, result) = entry.result else {
        text += "was still running when the connection failed."
        continue
      }
      text += failed ? "failed:\n" : "returned:\n"
      // Match lost_result_bytes in bindings/zig/host/hand.zig without splitting a UTF-8 sequence.
      let bytes = result.utf8
      var prefix = bytes.prefix(2000)
      while !prefix.isEmpty && String(bytes: prefix, encoding: .utf8) == nil {
        prefix = prefix.dropLast()
      }
      text += String(decoding: prefix, as: UTF8.self)
      let more = bytes.count - prefix.count
      if more > 0 { text += "\n[\(more) more bytes]" }
    }
    return text
  }
}
