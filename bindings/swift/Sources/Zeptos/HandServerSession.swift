import CZeptos
import Foundation

/// The hand server's decisions, from the static library's `zs_*` exports
/// (`src/hand/server_wasm.zig`), as `internal/HandServer.ts` calls `zeptos-hand-server.wasm`.
/// Each call copies its strings in and its result out.
@ZeptosActor final class HandServerCore {
  /// What to do with a frame from the brain or a cell operation's answer.
  struct Action {
    let after: String?
    let cell: [JSON]
    let send: [String]
    let start: JSON?
    let stop: [String]

    init(_ text: String) throws {
      let value = try JSON.parse(text)
      after = value["after"]?.string
      cell = value["cell"]?.array ?? []
      send = (value["send"]?.array ?? []).compactMap(\.string)
      start = value["start"].flatMap { $0 == .null ? nil : $0 }
      stop = (value["stop"]?.array ?? []).compactMap(\.string)
    }
  }

  private let handle: OpaquePointer

  private init(_ handle: OpaquePointer) { self.handle = handle }

  /// Opens a server for `root`. Throws `InvalidOptionError` with the rules' problem when
  /// `pricing` does not read.
  static func open(
    cells: Bool, facts: Plugin.Workspace.Environment, name: String, pricing: String?,
    root: String
  ) throws -> HandServerCore {
    if let pricing {
      let checked = try take(strings([pricing]) { zs_server_pricing_error($0[0].0, $0[0].1) })
      if checked.kind == 0 {
        throw HandServer.InvalidOptionError(reason: .pricing, details: checked.text)
      }
    }
    let runtime = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }
    let wire = JSON.object([
      ("cells", .bool(cells)), ("is_git", .bool(facts.isGit)), ("name", .string(name)),
      ("os_version", .string(facts.osVersion)), ("platform", .string(facts.platform)),
      ("pricing", pricing.map { .string($0) } ?? .null),
      ("runtime_id", .string(runtime.joined())), ("shell", .string(facts.shell)),
      ("workspace", .string(root)),
    ]).text
    guard let handle = strings([wire], { zs_server_open($0[0].0, $0[0].1) }) else {
      throw outOfMemory()
    }
    return HandServerCore(handle)
  }

  func catalog() throws -> String { try Self.take(zs_server_catalog(handle)).text }

  func receive(_ text: String) throws -> Action {
    try Action(Self.take(Self.strings([text]) { zs_server_receive(handle, $0[0].0, $0[0].1) }).text)
  }

  func stamp(_ text: String) throws -> String {
    try Self.take(Self.strings([text]) { zs_server_stamp(handle, $0[0].0, $0[0].1) }).text
  }

  func finish(_ call: JSON, _ ran: JSON) throws -> String {
    try Self.take(
      Self.strings([call.text, ran.text]) {
        zs_server_finish(handle, $0[0].0, $0[0].1, $0[1].0, $0[1].1)
      }
    ).text
  }

  func cellAnswer(_ op: String, status: UInt32, text: String) throws -> Action {
    try Action(
      Self.take(
        Self.strings([op, text]) {
          zs_server_cell_answer(handle, $0[0].0, $0[0].1, status, $0[1].0, $0[1].1)
        }
      ).text)
  }

  func disconnected() throws -> Action {
    try Action(Self.take(zs_server_disconnected(handle)).text)
  }

  func close() { zs_server_close(handle) }

  /// Calls `body` with a pointer and length for each of `values`, one or two, valid for the
  /// call.
  private static func strings<T>(
    _ values: [String], _ body: ([(UnsafePointer<UInt8>?, UInt32)]) -> T
  ) -> T {
    precondition(values.count == 1 || values.count == 2)
    let first = Array(values[0].utf8)
    let second = Array(values.count == 2 ? values[1].utf8 : "".utf8)
    return first.withUnsafeBufferPointer { a in
      second.withUnsafeBufferPointer { b in
        let pairs = [(a.baseAddress, UInt32(a.count)), (b.baseAddress, UInt32(b.count))]
        return body(Array(pairs.prefix(values.count)))
      }
    }
  }

  /// Reads and frees `result`.
  private static func take(_ result: OpaquePointer?) throws -> (kind: UInt32, text: String) {
    guard let result else { throw outOfMemory() }
    defer { zs_result_free(result) }
    let buffer = UnsafeBufferPointer(
      start: zs_result_ptr(result), count: Int(zs_result_len(result)))
    return (zs_result_kind(result), String(decoding: buffer, as: UTF8.self))
  }

  private static func outOfMemory() -> BaseError {
    BaseError("The hand server module is out of memory.")
  }
}

/// Serves one brain until its connection ends, as `session` and `loop` in `zeptos hand`.
@ZeptosActor final class HandSession {
  /// What every brain's session shares: the cells, the decisions, and the workspace.
  struct Context: @unchecked Sendable {
    let cells: Engine.Cells?
    let core: HandServerCore
    let name: String
    let workspace: WorkspaceHost
  }

  /// One call that runs.
  @ZeptosActor final class Running {
    var cancelled = false
    let controller = AbortController()
    var done = false
    var finished = Future<Void>()
  }

  /// The most calls that run at once, as `max_calls` in `zeptos hand`. With all taken, the oldest
  /// ends first.
  static let maxCalls = 16
  /// The u64 maximum, which the workspace reads as no budget.
  static let noBudget = UInt64.max

  private let context: Context
  private let wire: ServerWire
  private var running: [(id: String, entry: Running)] = []
  private let serial = Lock()
  /// The cells' nested calls and timers that run, by operation.
  private var cellTasks: [String: AbortController] = [:]
  /// The carries in turn. A sandbox cell answers asynchronously, and `zeptos hand` carries each batch
  /// to its end before the next, so one waits for the one before it.
  private var carrying = Future<Void>(value: ())

  private init(_ wire: ServerWire, _ context: Context) {
    self.wire = wire
    self.context = context
  }

  static func serve(_ wire: ServerWire, _ context: Context) async -> HandServer.Outcome {
    await HandSession(wire, context).loop()
  }

  /// Sends a frame with its charge. A frame to a brain that left is kept for a `resume`.
  private func write(_ text: String) {
    if let stamped = try? context.core.stamp(text) { wire.send(stamped) }
  }

  private func loop() async -> HandServer.Outcome {
    let outcome = await frames()
    // A call still running when the connection ends runs to its end, and its reply stays
    // retained for a brain that reconnects and resumes it. Every cell ends, with what it runs.
    for entry in running { await entry.entry.finished.value }
    await enqueue { (try? self.context.core.disconnected().cell) ?? [] }.value
    for controller in cellTasks.values { controller.abort() }
    cellTasks.removeAll()
    return outcome
  }

  private func frames() async -> HandServer.Outcome {
    if let catalog = try? context.core.catalog() { write(catalog) }
    while true {
      let next: String??
      do { next = try await wire.next() } catch { next = nil }
      guard let read = next else { return wire.unresponsive() ? .unresponsive : .dropped }
      guard let text = read else { return wire.unresponsive() ? .unresponsive : .closed }
      // A frame never lands in the middle of a carry, as in `zeptos hand`.
      await carrying.value
      guard let action = try? context.core.receive(text) else { continue }
      for frame in action.send { write(frame) }
      if let start = action.start { await spawn(start) }
      // Each stopped call sends its `CALL_CANCELLED` reply before the cancel's own.
      for id in action.stop { await stop(id) }
      if let after = action.after { write(after) }
      await enqueue { action.cell }.value
    }
  }

  private func spawn(_ call: JSON) async {
    if running.count >= Self.maxCalls, let oldest = running.first {
      await oldest.entry.finished.value
      running.removeAll { $0.entry === oldest.entry }
    }
    let entry = Running()
    let id = call["id"]?.string ?? ""
    running.append((id, entry))
    Task { @ZeptosActor in
      let how = await ran(call, entry)
      // Done before the reply goes out, so a brain that answers it with a new request finds
      // the session idle.
      entry.done = true
      running.removeAll { $0.entry === entry }
      if let reply = try? context.core.finish(call, how) { write(reply) }
      entry.finished.resolve(())
    }
  }

  /// Stops call `id`, which ends with the `CALL_CANCELLED` reply unless it ended first.
  private func stop(_ id: String) async {
    guard let entry = running.first(where: { $0.id == id })?.entry else { return }
    entry.cancelled = !entry.done
    entry.controller.abort()
    await entry.finished.value
  }

  private static let cancelled = JSON.object([("cancelled", .bool(true))])

  /// How a call ended, in the shape `zs_server_finish` reads.
  private func ran(_ call: JSON, _ entry: Running) async -> JSON {
    let signal = entry.controller.signal
    let name = context.name
    let workspace = context.workspace
    if let ms = call["notices_ms"]?.number {
      // A `Notices` request: the notices not reported yet, and when there are none while a
      // task runs, those that arrive within its wait.
      if signal.aborted { return Self.cancelled }
      var notices = workspace.notices(name)
      var busy = workspace.busy(name)
      if notices.isEmpty && busy {
        let wait = AbortController()
        let timer = Timer(ms: ms) { wait.abort() }
        let token = signal.onAbort { wait.abort() }
        _ = await workspace.idle(name, wait.signal)
        timer.cancel()
        signal.removeListener(token)
        notices = workspace.notices(name)
        busy = workspace.busy(name)
      }
      return .object([("busy", .bool(busy)), ("notices", .array(notices.map { .string($0) }))])
    }
    // A call that gave up its turn for the lock, or threw, ends cancelled.
    guard let result = try? await run(call, signal) else { return Self.cancelled }
    // Background tasks that ended join the call's output.
    let notices = workspace.notices(name)
    if entry.cancelled { return Self.cancelled }
    return .object([
      ("is_error", .bool(result.error)), ("notices", .array(notices.map { .string($0) })),
      ("output", .string(result.text)),
    ])
  }

  /// Runs `call` on the workspace. The codex tools run as the codex harness runs them, and the
  /// rest as the claude harness does, one call at a time, since they share read state and a
  /// task table. Throws when the call gave up its turn for the lock.
  private func run(_ call: JSON, _ signal: AbortSignal) async throws -> (error: Bool, text: String)
  {
    let name = call["name"]?.string ?? ""
    let codex = name == "exec_command" || name == "apply_patch"
    if !codex {
      let locked = await serial.lock(signal)
      if !locked { throw AbortError() }
    }
    defer { if !codex { serial.unlock() } }
    // A cancel read in the same batch as its call can land before the call starts. Codex tools
    // skip the lock's check, and `apply_patch` changes files before it returns.
    if signal.aborted { throw AbortError() }
    let budget = call["budget"]?.string.flatMap { UInt64($0) } ?? Self.noBudget
    // The workspace runs the grok harness's Bash with no background command.
    let direct = call["background"]?.bool == false ? "grok" : "claude"
    let workspaceCall = Plugin.Workspace.Call(
      callId: call["call_id"]?.string ?? "", cell: false, harness: codex ? "codex" : direct,
      input: call["input"]?.string ?? "", model: call["model"]?.string ?? "", name: name,
      // Without the flag the session may have read files that this hand knows nothing of.
      resumed: call["fresh"]?.bool != true, sessionId: context.name, signal: signal, tools: nil)
    return try await context.workspace.run(workspaceCall, budget: budget)
  }

  /// Answers cell operation `op`, sends the replies it settles, and returns what follows.
  private func answer(_ op: String, status: UInt32, text: String) -> [JSON] {
    guard let action = try? context.core.cellAnswer(op, status: status, text: text) else {
      return []
    }
    for frame in action.send { write(frame) }
    return action.cell
  }

  /// Carries out the cell operations `ops` returns after every earlier carry ends.
  @discardableResult
  private func enqueue(_ ops: @escaping @ZeptosActor () -> [JSON]) -> Future<Void> {
    let before = carrying
    let next = Future<Void>.run {
      await before.value
      await self.carry(ops())
    }
    carrying = next
    return next
  }

  /// Carries out cell operations and every operation their answers lead to, as `perform` in
  /// `zeptos hand`.
  private func carry(_ ops: [JSON]) async {
    var todo = ops
    while !todo.isEmpty {
      let op = todo.removeFirst()
      let id = op["id"]?.string ?? ""
      let payload = op["payload"]?.string ?? ""
      switch op["kind"]?.string ?? "" {
      case "cell":
        let ran =
          await context.cells?.perform(UInt64(id) ?? 0, payload)
          ?? (report: #"{"error":"This hand runs no cells."}"#, status: 2)
        let rest = ran.report.dropFirst()
        todo += answer(
          id, status: ran.status, text: "{\"now\":\(Self.now())\(rest == "}" ? "" : ",")\(rest)")
      case "wait":
        let ms = Double(payload) ?? 0
        // A 0 ms wait stamps an `exec` or `wait` with the clock at once.
        if ms == 0 {
          todo += answer(id, status: 0, text: String(Self.now()))
          continue
        }
        // Past `maxCellTasks` a timer ends at once, as `zeptos hand`'s does.
        if cellTasks.count >= Self.maxCellTasks {
          todo += answer(id, status: 0, text: String(Self.now()))
          continue
        }
        let controller = AbortController()
        cellTasks[id] = controller
        let timer = Timer(ms: ms) { [weak self] in
          guard let self else { return }
          cellTasks[id] = nil
          enqueue { self.answer(id, status: 0, text: String(Self.now())) }
        }
        _ = controller.signal.onAbort { timer.cancel() }
      case "tool":
        if cellTasks.count >= Self.maxCellTasks {
          todo += answer(id, status: 1, text: Self.tooManyCellTasks)
          continue
        }
        let controller = AbortController()
        cellTasks[id] = controller
        let call = op["call"] ?? .object([])
        Task { @ZeptosActor in
          let ran = await nested(call, controller.signal)
          if controller.signal.aborted { return }
          cellTasks[id] = nil
          enqueue { self.answer(id, status: ran.error ? 1 : 0, text: ran.text) }
        }
      default:
        let stream = op["stream"]?.string ?? ""
        cellTasks[stream]?.abort()
        cellTasks[stream] = nil
        context.cells?.cancel(UInt64(stream) ?? 0)
      }
    }
  }

  /// Runs a cell's nested call as a call runs. Background notices stay for the brain's next
  /// call.
  private func nested(_ call: JSON, _ signal: AbortSignal) async -> (error: Bool, text: String) {
    do {
      return try await run(call, signal)
    } catch is AbortError {
      return (true, "")
    } catch {
      return (true, describe(error))
    }
  }

  /// The most nested calls and timers of cells that run at once, `zeptos hand`'s `max_cell_tasks`.
  static let maxCellTasks = 64
  /// A nested call's answer past `maxCellTasks`, as `zeptos hand` words it.
  static let tooManyCellTasks = "the hand runs 64 cell calls and timers already; this call did not run"

  /// The host's monotonic clock in whole milliseconds, as the engine's host reads it.
  private static func now() -> Int { Int(monotonicMs().rounded()) }
}

/// A lock held by one call at a time, which a call waiting for it may give up on abort.
@ZeptosActor final class Lock {
  private var held = false
  private var waiting: [(id: Int, resume: CheckedContinuation<Bool, Never>)] = []
  private var next = 0

  /// Takes the lock, or returns false once `signal` aborts first.
  func lock(_ signal: AbortSignal) async -> Bool {
    if signal.aborted { return false }
    if !held {
      held = true
      return true
    }
    next += 1
    let id = next
    var token: UInt64 = 0
    let got = await withCheckedContinuation { (resume: CheckedContinuation<Bool, Never>) in
      waiting.append((id, resume))
      token = signal.onAbort { [weak self] in
        guard let self, let at = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: at).resume.resume(returning: false)
      }
    }
    signal.removeListener(token)
    // An abort between the handoff and this resume finds no waiter, so the lock passes on, as
    // `mutex` in `hand/HandServer.ts` gives up a grant whose signal aborted.
    if got && signal.aborted {
      unlock()
      return false
    }
    return got
  }

  /// Passes the lock to the next waiter, or frees it.
  func unlock() {
    if waiting.isEmpty {
      held = false
      return
    }
    waiting.removeFirst().resume.resume(returning: true)
  }
}
