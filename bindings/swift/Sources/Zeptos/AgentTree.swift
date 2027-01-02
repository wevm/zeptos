import CZeptos
import Foundation

/// The host of `src/tree/wasm.zig`, as `internal/Tree.ts` hosts the same exports. Zig owns
/// mail, node state, and the agent tools. Swift owns each node's engine and its journal.
@ZeptosActor final class AgentTree {
  static let names: Set<String> = [
    "close_agent", "interrupt_agent", "list_agents", "send_agent_message", "spawn_agent",
    "submit_result",
  ]
  /// The harnesses, `Harness` of `src/tree/tree.zig`, in order.
  static let harnesses = ["claude", "codex", "grok", "generic", "gemini", "plain"]
  private static let refusals = [
    "unknown", "unauthorized", "not-running", "too-deep", "over-budget", "capacity", "full",
    "not-started", "closing", "unread-full", "self", "busy", "cycle",
  ]
  // C calls back synchronously on this actor with the address of the tree that made the call.
  fileprivate static var hosts: [UInt: AgentTree] = [:]
  private let handle: UInt
  private let session: Session
  private let maxDrives: Int
  private let defaultHand: String
  private let hands: Set<String>
  /// What an agent takes from the provider it runs on, `Profile` of `src/host/tree.zig`.
  @ZeptosActor struct Profile {
    /// The effort an agent inherits when the session sets none.
    let effort: String
    /// The harness that writes the agent's requests and whose tools its workspace serves.
    let harness: String
    /// Holds the provider's requests after a throttled answer.
    let limiter: Provider.Limiter
    /// The list price of an agent's own model, or nil when it is unknown.
    let priceOf: ((String) -> String?)?
    /// Where the agent's requests go.
    let provider: Provider
    /// The root's `settings` command without its session id, its journal flag, or its `}`.
    let settings: [UInt8]
    /// The context window of an agent's own model, which `settings` leaves out, or 0 when it is
    /// unknown.
    let windowOf: ((String) -> Int)?
  }

  /// Places the child of a `spawn_agent` call with this input, of an agent on provider `own`: what
  /// `placeOf` of `src/tree/wasm.zig` reads, or nil for the parent's provider, and the provider to
  /// ready first when no agent used it yet.
  typealias PlacingChild = @ZeptosActor (_ own: String, _ input: JSON) -> (JSON, Place?)?
  /// Readies a place for the agents on it.
  typealias Readying = @ZeptosActor (Place) async throws -> Void
  /// Prepares provider `id` for an agent on `model`, and returns the harness it runs. Throws
  /// `Session.InvalidOptionError` when the agent cannot run there.
  typealias Placing = @ZeptosActor (_ id: String, _ model: String) async throws -> String
  /// Opens a child's engine from its node id, session id, model, journal length, and profile.
  typealias Opening = @ZeptosActor (UInt32, String, String?, Int, Profile) throws -> Engine

  /// The root's provider, which a node runs on unless its creation names another.
  private let profile: Profile
  /// The profile of a node on another provider than the root's.
  private let profileOf: @ZeptosActor (_ place: Place, _ model: String) -> Profile
  private let place: Placing
  private let placeChild: PlacingChild
  private let readyPlace: Readying
  /// Settles once a call that readies a provider placed its child.
  private var placing: [UInt32: Future<Void>] = [:]
  private let open: Opening
  /// How many holders of the session's lease stopped in a row, for a child's open turn.
  private let crashes: UInt32
  private var savedCount: Int
  private(set) var logs: [UInt32: ChildLog]
  private(set) var admitting = Future<Void>(value: ())
  private var creating: Set<UInt32> = []
  private var idle: Set<UInt32>
  private var cold: Set<UInt32>
  private var virgin: Set<UInt32>
  private var loading: [UInt32: Future<Void>] = [:]
  private var restored: [UInt32: [String]] = [:]
  private var children: [UInt32: (engine: Engine, model: String, provider: String)] = [:]
  private var busy: Set<UInt32> = []
  private var starting: Set<UInt32> = []
  private var stopped: Set<UInt32> = []
  /// Running children told to close, which stop once their canceled turn ends.
  private var closing: Set<UInt32> = []
  private var driving: Set<UInt32> = []
  private var blocked: Set<UInt32> = []
  private var ready: [UInt32] = []
  private var pending: [UInt32] = []
  private var flushing = false
  private var closed = false
  private(set) var changed = Future<Void>()

  /// A provider by its id, on one harness.
  struct Place: Hashable {
    let harness: String
    let provider: String
  }

  struct Saved {
    let count: Int
    let hands: Set<String>
    let rows: [String]
    var journals: [UInt32: [String]]
    var logs: [UInt32: ChildLog] = [:]
    /// The places of the agents on other providers than the root's.
    var places: Set<Place> = []
    var idle: Set<UInt32> = []
    var virgin: Set<UInt32> = []
  }

  /// The session of the node that a row describes. Only a node on another provider than the root's
  /// has `agent`, in place of `session`.
  private static func sessionId(_ row: JSON) -> String? {
    (row["agent"]?["session"] ?? row["session"])?.string
  }

  private static func idleRow(_ record: JSON) -> Bool {
    record["create_id"]?.string != nil && record["idle"]?.bool == true
      && ["completed", "interrupted", "failed"].contains(record["status"]?.string ?? "")
  }

  /// Recovery needs each identity once. The next append still uses the full log length.
  static func read(_ session: Session, journal: [String], hands: Set<String>) async throws -> Saved
  {
    let store = session.store
    let scope = "tree/\(session.id)"
    let snapshot = try await store.treeSnapshot?(scope)
    let rows: [String]
    if let snapshot { rows = snapshot.rows } else { rows = try await Session.readAll(store, scope) }
    var saved = Saved(count: snapshot?.count ?? rows.count, hands: hands, rows: rows,
      journals: [0: journal])
    var pending: [UInt32: [UInt32]] = [:]
    for row in rows {
      guard let record = try? JSON.parse(row), let number = record["node"]?.number,
        let node = UInt32(exactly: number), let id = sessionId(record)
      else { throw BaseError("The saved agent tree is corrupt.") }
      if let agent = record["agent"] {
        guard let harness = agent["harness"]?.string, let provider = agent["provider"]?.string
        else { throw BaseError("The saved agent tree is corrupt.") }
        saved.places.insert(Place(harness: harness, provider: provider))
      }
      let matches = record["hand"]?.string.map { hands.contains($0) } ?? hands.isEmpty
      if node != 0 && !matches {
        throw Session.InvalidOptionError(option: "hand", reason: "must match the saved agent tree")
      }
      // A later row can close the child or acknowledge its last completion.
      var targets: [UInt32] = []
      for report in record["reports"]?.array ?? [] {
        for value in report["targets"]?.array ?? [] {
          guard let id = value.number, let target = UInt32(exactly: id) else {
            throw BaseError("The saved agent tree is corrupt.")
          }
          targets.append(target)
        }
      }
      if record["status"]?.string != "closed", record["status"]?.string != "closing",
        (record["revision"]?.number ?? 0) > (record["waited"]?.number ?? 0),
        let value = record["parent"]?.number, let parent = UInt32(exactly: value)
      {
        targets.append(parent)
      }
      pending[node] = targets.isEmpty ? nil : targets
      if node == 0 { continue }
      if idleRow(record) { saved.idle.insert(node) } else { saved.idle.remove(node) }
      if record["virgin"]?.bool == true {
        saved.virgin.insert(node)
      } else {
        saved.virgin.remove(node)
      }
      let retained = record["create_id"]?.string != nil
      if let log = saved.logs[node] {
        guard log.id == id else { throw BaseError("The saved agent tree is corrupt.") }
        log.retained = retained
      } else {
        saved.logs[node] = ChildLog(id, retained: retained)
      }
    }
    let recipients = Set(pending.values.joined())
    for node in saved.logs.keys.sorted() {
      guard let log = saved.logs[node] else { continue }
      if saved.idle.contains(node) && !recipients.contains(node) { continue }
      let owners = try await store.read("owner/\(log.id)", 0, 2)
      if owners.isEmpty {
        try await store.append("owner/\(log.id)", 0, [JSON.string(session.id).text])
      } else if owners.count != 1 || (try? JSON.parse(owners[0])) != .string(session.id) {
        throw Session.CommandError(code: "invalid-command")
      }
      let entries = try await Session.readAll(store, "journal/\(log.id)")
      saved.journals[node] = entries
      if !saved.idle.contains(node) {
        try await log.restore(store, journaled: !entries.isEmpty)
      }
    }
    return saved
  }

  init(
    _ session: Session, options: Session.CreateOptions, profile: Profile, defaultHand: String?,
    saved: Saved, crashes: UInt32, profileOf: @escaping @ZeptosActor (Place, String) -> Profile,
    place: @escaping Placing, placeChild: @escaping PlacingChild, ready: @escaping Readying,
    open: @escaping Opening
  ) throws {
    self.session = session
    self.open = open
    self.place = place
    self.placeChild = placeChild
    readyPlace = ready
    self.profileOf = profileOf
    self.defaultHand = defaultHand ?? ""
    self.profile = profile
    maxDrives = options.maxDrives ?? 64
    self.crashes = crashes
    savedCount = saved.count
    logs = saved.logs
    hands = saved.hands
    idle = saved.idle
    cold = saved.idle
    virgin = saved.virgin
    guard let depth = UInt32(exactly: options.maxDepth ?? 0),
      let agents = UInt32(exactly: options.maxAgents ?? 255), agents < UInt32.max
    else { throw BaseError("The agent tree could not open.") }
    var policy: [UInt8] = []
    if let rules = options.policy {
      for action in ["delegate", "interrupt", "close", "budget"] {
        guard let up = UInt8(exactly: rules[action]?["maxUp"]?.number ?? 0),
          let down = UInt8(exactly: rules[action]?["maxDown"]?.number ?? 255)
        else { throw Session.InvalidOptionError(option: "policy", reason: "needs byte limits") }
        policy += [up, down]
      }
    }
    guard let index = Self.harnesses.firstIndex(of: profile.harness) else {
      throw BaseError("The agent tree could not open.")
    }
    // Bit 0 asks for the relative forms, and the bits above it hold the harness.
    let flags: UInt32 = (options.relativeAddressing == true ? 1 : 0) | UInt32(index) << 1
    let listed = options.agentLabels ?? []
    let labels = listed.isEmpty ? "" : JSON.array(listed.map { .string($0) }).text
    handle = zt_open(
      depth, agents + 1, policy, UInt32(policy.count), flags, Array(labels.utf8),
      UInt32(labels.utf8.count))
    guard handle != 0 else { throw BaseError("The agent tree could not open.") }
    Self.hosts[handle] = self
    do {
      if !saved.rows.isEmpty { try restore(saved) }
    } catch {
      close()
      throw error
    }
  }

  /// Each frame starts with a little-endian byte count. Journal records also start with a node id.
  private func restore(_ saved: Saved) throws {
    func word(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    var rows: [UInt8] = []
    var journals: [UInt8] = []
    for row in saved.rows {
      guard let length = UInt32(exactly: row.utf8.count) else {
        throw BaseError("The saved agent tree exceeds the restore limit.")
      }
      rows += word(length)
      rows += row.utf8
    }
    for (node, entries) in saved.journals {
      for entry in entries {
        guard let bytes = Data(base64Encoded: entry), let length = UInt32(exactly: bytes.count + 4)
        else { throw BaseError("The saved agent tree is corrupt.") }
        journals += word(length)
        journals += word(node)
        journals += bytes
      }
    }
    guard let rowSize = UInt32(exactly: rows.count), let size = UInt32(exactly: journals.count)
    else { throw BaseError("The saved agent tree exceeds the restore limit.") }
    let status = zt_restore(handle, rows, rowSize, journals, size)
    if status == 1 { throw BaseError("The saved agent tree is corrupt.") }
    if status != 0 { throw BaseError("The agent tree ran out of memory.") }
    for item in snapshot() where item.id != 0 && item.status != "closed" {
      let node = UInt32(item.id)
      // A post during zt_restore already scheduled its recipient. Keep that wake intact.
      if cold.contains(node) { continue }
      restored[node] = saved.journals[node] ?? []
      // Its engine goes on with the turn that the log left open, or logs the end.
      if let log = logs[node], let run = log.unended {
        log.start(ChildLog.caller(run.request) ?? run.request, .running)
      }
      admit(node)
    }
  }

  /// A first row reserves the child before any journal or admission can reach the store.
  fileprivate func save(_ row: String) {
    guard let record = try? JSON.parse(row), let number = record["node"]?.number,
      let node = UInt32(exactly: number), let id = Self.sessionId(record)
    else { return session.storeFailed(BaseError("The saved agent tree is corrupt.")) }
    let first = node != 0 && logs[node] == nil
    let created = record["create_id"]?.string != nil
    if Self.idleRow(record) { idle.insert(node) } else { idle.remove(node) }
    if record["virgin"]?.bool == true { virgin.insert(node) } else { virgin.remove(node) }
    if first && created { creating.insert(node) }
    if first {
      logs[node] = ChildLog(id, retained: created)
    } else if created {
      logs[node]?.retained = true
    }
    let previous = session.saving
    let logged = node == 0 ? nil : session.writing
    session.saving = Future.run {
      await previous.value
      await logged?.value
      guard self.session.storeFailure == nil else { return }
      if first {
        do {
          let root = JSON.string(self.session.id).text
          try await self.session.store.append("owner/\(id)", 0, [root])
        } catch { return self.session.storeFailed(error) }
      }
      // A host creation id must survive a retry. Only model snapshots tolerate a dropped row.
      do {
        try await self.session.store.append(
          "tree/\(self.session.id)", self.savedCount, [row])
        self.savedCount += 1
      } catch {
        if created || error is Store.FenceError { self.session.storeFailed(error) }
      }
    }
  }

  private struct Reply {
    let error: Bool
    let kind: UInt32
    let text: String
    let value: UInt32

    init?(_ result: OpaquePointer?) {
      guard let result else { return nil }
      defer { zt_result_free(result) }
      let length = Int(zt_result_len(result))
      let bytes = UnsafeBufferPointer(start: zt_result_ptr(result), count: length)
      text = String(decoding: bytes, as: UTF8.self)
      error = zt_result_error(result) == 1
      kind = zt_result_kind(result)
      value = zt_result_value(result)
    }

    func commands() throws -> [JSON] {
      try text.split(separator: "\0").map { try JSON.parse(String($0)) }
    }
  }

  /// The session of `node`, or of its ancestor below the root.
  func agent(of node: UInt32) -> String {
    var top = node
    while let parent = snapshot(start: top, limit: 1).first?.parentId, parent != 0 {
      top = UInt32(parent)
    }
    return logs[top]?.id ?? ""
  }

  func snapshot(start: UInt32 = 0, limit: UInt32 = .max, depth: UInt32 = .max) -> [Tree.Node] {
    page(start: start, limit: limit, depth: depth).map { node in
      var node = node
      if node.id == 0 {
        node.sessionId = session.id
        node.model = session.model
      }
      if node.provider.isEmpty { node.provider = session.lead.provider }
      return node
    }
  }

  /// The nodes as the table holds them, with an empty provider for the root's.
  private func page(start: UInt32, limit: UInt32, depth: UInt32 = .max) -> [Tree.Node] {
    guard !closed, let reply = Reply(zt_page(handle, start, limit, depth)),
      let nodes = try? JSONDecoder().decode([Tree.Node].self, from: Data(reply.text.utf8))
    else { return [] }
    return nodes
  }

  var quiet: Bool {
    admitting.isSettled && !flushing && loading.isEmpty && pending.isEmpty && busy.isEmpty
      && starting.isEmpty && ready.isEmpty
      && snapshot().allSatisfy { $0.id == 0 || ($0.status != "pending" && $0.status != "running") }
  }

  /// Session.settle checks for new mail and writes again after each suspended journal pump.
  /// Close without a permanent tree stop so the next post can resume this same identity.
  func evictIdle() -> Future<Void>? {
    for node in Set(children.keys).union(restored.keys) where idle.contains(node) {
      if driving.contains(node) || closing.contains(node) { continue }
      if let pump = children[node]?.engine.pumping { return pump }
      guard let log = logs[node] else { continue }
      children.removeValue(forKey: node)?.engine.close()
      restored[node] = nil
      logs[node] = ChildLog(log.id, retained: log.retained)
      cold.insert(node)
    }
    return nil
  }

  /// Mail and host actions join one read. No engine may start with a partial projection or
  /// retask an idle assignment whose journal disappeared.
  func load(_ node: UInt32) async throws -> ChildLog {
    _ = try session.active()
    guard let log = logs[node] else { throw Session.UnknownChildError(id: Int(node)) }
    if !cold.contains(node) { return log }
    if let pending = loading[node] {
      await pending.value
      _ = try session.active()
      return log
    }
    let done = Future<Void>()
    loading[node] = done
    defer {
      loading[node] = nil
      done.resolve(())
      wake()
    }
    let store = session.store
    do {
      let owners = try await store.read("owner/\(log.id)", 0, 2)
      guard owners.count == 1, try JSON.parse(owners[0]) == .string(session.id) else {
        throw Session.CommandError(code: "invalid-command")
      }
      let entries = try await Session.readAll(store, "journal/\(log.id)")
      guard !entries.isEmpty || virgin.contains(node) else {
        throw BaseError("The child journal is missing.")
      }
      try await log.restore(store, journaled: !entries.isEmpty)
      if !stopped.contains(node) && !entries.isEmpty { restored[node] = entries }
      cold.remove(node)
    } catch {
      session.storeFailed(error)
      throw Session.ClosedError()
    }
    _ = try session.active()
    return log
  }

  func wake() {
    let previous = changed
    changed = Future<Void>()
    previous.resolve(())
  }

  /// A child holds its drive while it runs, except while it waits for another node to stop.
  fileprivate func admit(_ node: UInt32) {
    guard !closed, !stopped.contains(node) else { return }
    if node == 0 || driving.contains(node) { return schedule(node) }
    if !ready.contains(node) { ready.append(node) }
    drain()
  }

  private func drain() {
    while !closed && !ready.isEmpty && driving.count - blocked.count < maxDrives {
      let node = ready.removeFirst()
      driving.insert(node)
      schedule(node)
    }
  }

  private func release(_ node: UInt32) {
    driving.remove(node)
    blocked.remove(node)
    starting.remove(node)
    ready.removeAll { $0 == node }
    drain()
  }

  /// A callback only queues mail. The task runs after the tree returns to its caller.
  private func schedule(_ node: UInt32) {
    if !pending.contains(node) { pending.append(node) }
    if flushing { return }
    flushing = true
    Task { @ZeptosActor in
      while !self.closed && self.session.status == .open && !self.pending.isEmpty {
        let next = self.pending.removeFirst()
        // Do not open an engine until its creation commits.
        if self.creating.remove(next) != nil { await self.session.saving.value }
        if self.cold.contains(next) && !self.stopped.contains(next) {
          do { _ = try await self.load(next) } catch { break }
        }
        if self.closed || self.session.status != .open || self.session.storeFailure != nil { break }
        do { try self.serve(next) } catch { self.fail(next, describe(error)) }
      }
      self.flushing = false
      self.wake()
    }
  }

  private func engine(_ node: UInt32) throws -> Engine {
    if node == 0 { return session.engine }
    if let child = children[node] { return child.engine }
    guard let row = page(start: node, limit: 1).first else {
      throw BaseError("The child has no snapshot.")
    }
    let profile =
      row.provider.isEmpty
      ? self.profile : profileOf(Place(harness: row.harness, provider: row.provider), row.model)
    let shared = profile.settings
    guard let result = Reply(zt_settings(handle, node, shared, UInt32(shared.count)))
    else { throw BaseError("The agent tree ran out of memory.") }
    let commands = try result.commands()
    guard commands.count == 2, let id = commands[0]["session_id"]?.string,
      let log = logs[node], log.id == id
    else {
      throw BaseError("The agent tree returned invalid settings.")
    }
    let entries = restored.removeValue(forKey: node)
    let model = row.model
    let child = try open(node, id, model, entries?.count ?? 0, profile)
    children[node] = (child, model, profile.provider.id)
    let window = profile.windowOf?(model) ?? 0
    let price = profile.priceOf?(model)
    // The settings leave out the root's window and price, since a child may run another model.
    let sized: [JSON] =
      window > 0
      ? [
        .object([
          ("type", "settings"), ("context_window_tokens", .number(Double(window))),
        ])
      ] : []
    let priced: [JSON] = price.map { [.object([("type", "settings"), ("price", .string($0))])] } ?? []
    for command in commands + sized + priced {
      let status = child.command(command)
      if status != "ok" { throw BaseError("the host cannot open the agent's session: \(status)") }
    }
    // A crash before the first journal entry leaves the task for the restored engine.
    if let entries {
      // Until the engine resumes the turn or reports its end, its outcome is lost.
      if let run = log.unended {
        log.finish(ChildLog.caller(run.request) ?? run.request, .failed, Session.lostError)
      }
      if entries.isEmpty {
        if zt_retask(handle, node) != 0 { throw BaseError("The agent tree could not retask.") }
      } else {
        let status = child.command(.object([
          ("type", "resume"), ("entries", .array(entries.map { .string($0) })),
          ("crashes", .number(Double(crashes))), ("seq", .number(Double(log.written))),
        ]))
        if status != "ok" {
          throw BaseError("the host cannot resume the agent's session: \(status)")
        }
        // The log ends a finished turn before the child does anything else (J17). A run that goes
        // on, or that the journal never held, has no end, and the engine refuses.
        if let run = log.unended {
          log.unended = nil
          _ = child.command(.object([
            ("type", "report"), ("request_id", .string(run.request)),
            ("model", .string(run.model)),
          ]))
        }
        if !busy.contains(node) { zt_resumed(handle, node) }
      }
    }
    return child
  }

  private func serve(_ node: UInt32) throws {
    if stopped.contains(node) { return }
    let target = try engine(node)
    guard let mail = Reply(zt_serve(handle, node, busy.contains(node) ? 0 : 1))
    else { throw BaseError("The agent tree ran out of memory.") }
    if mail.kind == 1 { _ = target.command(.object([("type", "cancel")])) }
    let commands = try mail.commands()
    if node != 0 && !commands.isEmpty && !busy.contains(node) { starting.insert(node) }
    for command in commands {
      let status = target.command(command)
      if status != "ok", let name = command["request_id"]?.string,
        let request = ChildLog.caller(name)
      {
        logs[node]?.finish(request, .failed, status)
        if !busy.contains(node) { starting.remove(node) }
      }
    }
    if node != 0 && !busy.contains(node) && !starting.contains(node) { release(node) }
  }

  func emit(_ node: UInt32, _ json: String, type: String) {
    if closed { return }
    // A steer's events acknowledge it and a child message supplies report text. None ends a turn.
    let observeOnly =
      type == "run.steered" || type == "result" || type == "input.blocked"
      || (node != 0 && type == "assistant.message")
    if type == "run.started" {
      busy.insert(node)
    } else if type == "run.completed" || type == "run.failed" {
      busy.remove(node)
    } else if !observeOnly { return }
    zt_run(handle, node, Array(json.utf8), UInt32(json.utf8.count))
    if observeOnly { return }
    starting.remove(node)
    // Mail that waited for the turn to end goes now, and a closing child stops.
    if !busy.contains(node) && closing.remove(node) != nil {
      stop(node)
    } else if !busy.contains(node) {
      schedule(node)
    }
    wake()
  }

  /// Where the child of a `spawn_agent` call goes, empty for the parent's provider. The agent's
  /// later calls wait while one readies a provider, so they keep their order, and the calls of
  /// other agents do not. A call that ended lets them go on, since a provider's rules may never
  /// come.
  private func placed(
    _ node: UInt32, _ call: Engine.Call, signal: AbortSignal
  ) async throws -> String {
    while let gate = placing[node] { await gate.value }
    guard call.name == "spawn_agent", !signal.aborted,
      let (found, new) = placeChild(children[node]?.provider ?? profile.provider.id, call.input)
    else { return "" }
    if let new {
      let gate = Future<Void>()
      placing[node] = gate
      let release: @ZeptosActor () -> Void = { [self] in
        placing[node] = nil
        gate.resolve(())
      }
      let token = signal.onAbort(release)
      defer {
        signal.removeListener(token)
        // An aborted call released its gate, and a later call may hold the node's next one.
        if !signal.aborted { release() }
      }
      try await readyPlace(new)
    }
    return found.text
  }

  func call(
    _ node: UInt32, _ call: Engine.Call, hand: String, signal: AbortSignal
  ) async -> (Bool, String) {
    let place: String
    do { place = try await placed(node, call, signal: signal) } catch { return (true, describe(error)) }
    // The wait can outlast the caller, or the call itself, which then reported another end.
    guard !closed, !stopped.contains(node), !signal.aborted else { return (true, "") }
    let model = children[node]?.model ?? session.model
    // The table inherits a child's own effort.
    let thinking = profile.effort
    let random = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
    let raw = zt_call(
      handle, node, Array(call.name.utf8), UInt32(call.name.utf8.count),
      Array(call.raw.utf8), UInt32(call.raw.utf8.count),
      Array(model.utf8), UInt32(model.utf8.count),
      Array(thinking.utf8), UInt32(thinking.utf8.count), random,
      Array(hand.utf8), UInt32(hand.utf8.count), Array(place.utf8), UInt32(place.utf8.count))
    wake()
    guard let reply = Reply(raw) else { return (true, "The agent tree ran out of memory.") }
    if reply.kind == 0 { return (reply.error, reply.text) }
    if driving.contains(node) {
      blocked.insert(node)
      drain()
    }
    defer { blocked.remove(node) }
    while !closed && !stopped.contains(node) && !stopped.contains(reply.value)
      && zt_interrupting(handle, node, reply.value) == 1
    { await changed.value }
    // The child wakes both this task and the mail pump. If this task wins, deliver the
    // completion here, then commit the steer before the interrupt ends the round.
    guard !closed, !stopped.contains(node) else { return (true, "") }
    if let index = pending.firstIndex(of: node) {
      pending.remove(at: index)
      do { try serve(node) } catch { return (true, describe(error)) }
    }
    let caller = node == 0 ? session.engine : children[node]?.engine
    guard await caller?.committed() == true else { return (true, "") }
    guard !closed, !stopped.contains(node), let answer = Reply(zt_report(handle, node, reply.value))
    else { return (true, "") }
    return (answer.error, answer.text)
  }

  func closeNode(_ node: UInt32) -> Bool {
    let code = zt_close_node(handle, node)
    wake()
    return code == 0 || Self.refusals[Int(code) - 1] == "closing"
  }

  func message(_ node: UInt32, _ prompt: String, steer: Bool) -> String? {
    let code = zt_message(
      handle, node, Array(prompt.utf8), UInt32(prompt.utf8.count), steer ? 1 : 0)
    wake()
    return code == 0 ? nil : Self.refusals[Int(code) - 1]
  }

  /// Serialize admissions and withdrawals across store awaits, including concurrent retries.
  private func acquire() async throws -> Future<Void> {
    while !admitting.isSettled { await admitting.value }
    _ = try session.active()
    admitting = Future<Void>()
    admitting.then { _ in self.wake() }
    return admitting
  }

  private func append(_ log: ChildLog, _ row: JSON) async throws {
    do {
      try await session.store.append("child/\(log.id)", log.count, [row.text])
      log.count += 1
    } catch {
      session.storeFailed(error)
      throw Session.ClosedError()
    }
  }

  /// The shared tree admits and deduplicates each host creation under its parent.
  func create(
    _ parent: UInt32, requestId: String, prompt: String, mode: Session.ChildMode,
    completion: JSON, hand: String?, model: String?, provider: String?
  ) async throws -> Tree.Node {
    if let hand, !hands.contains(hand) {
      throw Session.InvalidOptionError(option: "hand", reason: "names no hand of the client")
    }
    let gate = try await acquire()
    defer { gate.resolve(()) }
    let placement: Place? = try await {
      guard let provider else { return nil }
      let lead = session.lead
      if provider == lead.provider { return Place(harness: lead.harness, provider: "") }
      // Without a model the child has to stay on its parent's provider, which the tree checks.
      guard let model else { return Place(harness: lead.harness, provider: provider) }
      return Place(harness: try await place(provider, model), provider: provider)
    }()
    let input = JSON.object([
      ("request_id", .string(requestId)), ("prompt", .string(prompt)),
      ("mode", .string(mode.rawValue)), ("completion", completion),
      ("model", model.map { .string($0) }), ("hand", hand.map { .string($0) }),
      ("provider", placement.map { .string($0.provider) }),
      ("harness", placement.map { .string($0.harness) }),
    ]).text
    // The tree validates the override and inherits non-root settings even for sleeping parents.
    let rootModel = session.model
    let random = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
    guard let length = UInt32(exactly: input.utf8.count) else {
      throw Session.CommandError(code: "invalid-command")
    }
    let code = zt_create_child(
      handle, parent, Array(input.utf8), length,
      Array(rootModel.utf8), UInt32(rootModel.utf8.count),
      Array(profile.effort.utf8), UInt32(profile.effort.utf8.count), random,
      Array(defaultHand.utf8), UInt32(defaultHand.utf8.count))
    switch code {
    case -1: throw Session.CommandError(code: "conflict")
    case -3: throw Session.UnknownChildError(id: Int(parent))
    case ...(-4):
      let index = -Int(code) - 4
      guard Self.refusals.indices.contains(index) else { throw BaseError("Invalid tree refusal.") }
      throw Session.ChildRefusedError(id: Int(parent), reason: Self.refusals[index])
    case 1...: break
    default: throw Session.CommandError(code: "invalid-command")
    }
    await session.saving.value
    _ = try session.active()
    guard let node = snapshot(start: UInt32(code), limit: 1).first else {
      throw BaseError("The child has no snapshot.")
    }
    return node
  }

  func retain(_ node: UInt32) async throws {
    let gate = try await acquire()
    defer { gate.resolve(()) }
    switch zt_retain(handle, node) {
    case 0: break
    case 1: throw Session.UnknownChildError(id: Int(node))
    case 2: throw Session.ChildRefusedError(id: Int(node), reason: "closing")
    default:
      session.storeFailed(BaseError("The tree could not save the retained child."))
      throw Session.ClosedError()
    }
    await session.saving.value
    _ = try session.active()
  }

  /// Refuses a prompt that no agent takes, and returns the length of the others.
  static func check(_ prompt: String, _ request: String) throws -> UInt32 {
    guard (1...96).contains(request.utf8.count),
      !request.utf8.contains(where: { $0 < 32 || $0 == 127 }),
      !request.utf8.starts(with: "agent-".utf8), !request.utf8.starts(with: "host-message-".utf8),
      !prompt.isEmpty, let length = UInt32(exactly: prompt.utf8.count)
    else { throw Session.CommandError(code: "invalid-command") }
    return length
  }

  func submit(
    _ node: UInt32, _ prompt: String, _ request: String, _ steer: Bool, completion: JSON
  ) async throws -> Session.Request {
    let length = try Self.check(prompt, request)
    let gate = try await acquire()
    defer { gate.resolve(()) }
    let log = try await load(node)
    let key = Array(request.utf8)
    if let previous = log.prompts[key] {
      guard JSON.same(prompt, previous.text), previous.steer == steer,
        previous.completion == completion else {
        throw Session.CommandError(code: "conflict")
      }
      if let reason = log.refused[key] {
        throw Session.ChildRefusedError(id: Int(node), reason: reason)
      }
      guard let prior = log.get(request) else { throw Session.CommandError(code: "conflict") }
      return prior
    }
    await session.saving.value
    _ = try session.active()
    try await append(log, .object([
      ("request_id", .string(request)), ("completion", completion),
      ("prompt", .string(prompt)), ("steer", .bool(steer)),
    ]))
    log.prompts[key] = (prompt, steer, completion)
    _ = try session.active()
    let route = Array(completion.text.utf8)
    let code = zt_submit(handle, node, Array(prompt.utf8), length, steer ? 1 : 0, key,
      UInt32(key.count), route, UInt32(route.count))
    if code != 0 {
      let reason = Self.refusals[Int(code) - 1]
      log.refused[key] = reason
      try await append(log, .object([
        ("request_id", .string(request)), ("refused", .string(reason)),
      ]))
      throw Session.ChildRefusedError(id: Int(node), reason: reason)
    }
    log.start(request, .queued)
    return .init(requestId: request, status: .queued)
  }

  func cancel(_ node: UInt32, _ request: String) async throws -> Session.Request? {
    let gate = try await acquire()
    defer { gate.resolve(()) }
    let log = try await load(node)
    guard let current = log.get(request) else { return nil }
    if current.result != nil { return current }
    let key = Array(request.utf8)
    let submitted = log.prompts[key] != nil
    if submitted && zt_withdraw(handle, node, key, UInt32(key.count)) == 1 {
      try await append(log, .object([("request_id", .string(request)), ("cancelled", .bool(true))]))
      log.finish(request, .cancelled, "cancelled")
      return log.get(request)
    }
    let name = submitted ? ChildLog.prefix + request : request
    if let target = children[node]?.engine {
      let status = target.command(.object([("type", "cancel"), ("request_id", .string(name))]))
      if status != "ok" && status != "not-queued" { throw Session.CommandError(code: status) }
    }
    return current
  }

  func drainEngines() async {
    await admitting.value
    for read in loading.values { await read.value }
    for child in children.values { await child.engine.drain() }
  }

  func fail(_ node: UInt32, _ text: String) {
    guard !closed else { return }
    // A journal or resume failure must not replace a durable thread with a failed assignment.
    if logs[node]?.retained == true {
      if session.storeFailure == nil { session.storeFailed(BaseError(text)) }
      return
    }
    if node == 0 {
      session.emit(.error, ListenerError(error: BaseError(text), event: nil))
      Task { @ZeptosActor in await self.session.dispose() }
      return
    }
    zt_fail(handle, node, Array(text.utf8), UInt32(text.utf8.count))
    stop(node)
  }

  /// A stop the tree asks for. A running child's turn ends on its cancel first, so its journal
  /// records how the turn ended, as the native host's drive stops it at its next operation. The
  /// cancel runs after the call that asked returns, as TypeScript's does.
  fileprivate func requestStop(_ node: UInt32) {
    if closed || !busy.contains(node) { return stop(node) }
    closing.insert(node)
    Task { @ZeptosActor in
      _ = self.children[node]?.engine.command(.object([("type", "cancel")]))
    }
  }

  fileprivate func stop(_ node: UInt32) {
    guard node != 0, stopped.insert(node).inserted else { return }
    busy.remove(node)
    release(node)
    children.removeValue(forKey: node)?.engine.close()
    if let log = logs[node] {
      session.writing.then { _ in
        log.stopped()
        self.wake()
      }
    }
    wake()
  }

  func close() {
    if closed { return }
    closed = true
    for node in children.keys { stop(node) }
    wake()
    zt_close(handle)
    Self.hosts[handle] = nil
  }
}

@_cdecl("zt_host_post")
@ZeptosActor public func treePost(_ handle: UInt, _ node: UInt32) -> UInt32 {
  guard let tree = AgentTree.hosts[handle] else { return 0 }
  tree.admit(node)
  return 1
}

@_cdecl("zt_host_kick")
@ZeptosActor public func treeKick(_ handle: UInt, _ node: UInt32) {
  AgentTree.hosts[handle]?.admit(node)
}

@_cdecl("zt_host_stop")
@ZeptosActor public func treeStop(_ handle: UInt, _ node: UInt32) {
  AgentTree.hosts[handle]?.requestStop(node)
}

@_cdecl("zt_host_save")
@ZeptosActor public func treeSave(
  _ handle: UInt, _ bytes: UnsafePointer<UInt8>, _ length: UInt32
) {
  let row = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(length)), as: UTF8.self)
  AgentTree.hosts[handle]?.save(row)
}
