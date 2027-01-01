import CZeptos
import Foundation

/// The bridge to the engine in the static library, as `internal/Engine.ts` bridges `zeptos.wasm`:
/// one engine per session. The engine asks for operations through the `op` callback and
/// publishes events through `emit`. Both only queue work here and never call back into the
/// engine, as the ABI requires (`src/capi/engine.c`). The layout of `zeptos_op_header` and `zeptos_limits`
/// mirrors `src/abi.golden`.
///
/// Every rule of the TypeScript bridge holds here, and its comments name them: notices merge
/// before each tool answer and at a hold, a `wait` is a timer that a `cancel` clears, a 0 ms wait
/// answers before the operations queued after it, a failed response reports its retry headers,
/// each attempt ends by `deadlines.attemptMs`, a throttled answer holds the provider's limiter, at
/// most `maxRunning` tool calls run at once, a tool call past `deadlines.toolMs` fails, a permit
/// past `deadlines.permitMs` is denied, a tool in `waits` has no deadline, and every `store` queued at one moment goes in one append.
///
/// JavaScript runs a promise's continuation as a microtask before the next event. Here the
/// operations that TypeScript orders through microtasks, a cell and a 0 ms wait, go through one
/// queue per engine that a single task drains in order.
@ZeptosActor final class Engine {
  /// What a host does for an engine, as `Engine.Host` in TypeScript.
  struct Host {
    var call: @ZeptosActor (Call, AbortSignal) async -> (error: Bool, text: String)
    var cells: Cells?
    /// Ends what only this engine used.
    var closed: (@ZeptosActor () -> Void)?
    var deadlines: Deadlines
    var emit: @ZeptosActor (String) -> Void
    var fail: @ZeptosActor (Error) -> Void
    var hook: (@ZeptosActor (String, AbortSignal) async -> String)?
    var idle: (@ZeptosActor (AbortSignal) async -> Bool)?
    var modelCalls: Int?
    var limiter: Provider.Limiter?
    var notices: (@ZeptosActor () -> [String])?
    var permit: @ZeptosActor (Call, AbortSignal) async -> String?
    var provider: Provider
    var reap: (@ZeptosActor () -> Void)?
    var selectHand: @ZeptosActor (String, AbortSignal) async -> String?
    var session: String
    var store: (@ZeptosActor ([[UInt8]]) async throws -> Void)?
    /// The tools whose calls last until their work ends, past `deadlines.toolMs`.
    var waits: Set<String> = []
  }

  /// How long a model request may wait for its head, between two reads, and in all, and how long
  /// a tool call and a permit may take, in milliseconds.
  struct Deadlines {
    var attemptMs: Double
    var firstByteMs: Double
    var permitMs: Double
    var stallMs: Double
    var toolMs: Double
  }

  /// A tool call or permit, as the engine writes it.
  struct Call {
    /// A Code Mode `exec` or `wait` the session's hand runs as a cell (`cell_flag`).
    var cell: Bool
    var id: String
    var input: JSON
    var name: String
    var operationId: String? = nil
    /// The input JSON exactly as the model sent it.
    var raw: String
    var receipt: HandReceipt? = nil
  }

  /// The Code Mode cells of one engine, as `Cell.Cells`.
  protocol Cells: AnyObject {
    /// The cells run elsewhere, so no other operation of the engine waits for one.
    @ZeptosActor var beside: Bool { get }
    @ZeptosActor func cancel(_ op: UInt64)
    @ZeptosActor func close()
    @ZeptosActor func perform(_ op: UInt64, _ payload: String) async -> (
      report: String, status: UInt32
    )
  }

  /// The result of a command: `ok`, or the engine's status in kebab-case.
  static let statuses: [Int32: String] = [
    0: "ok", -1: "out-of-memory", -2: "invalid-command", -3: "busy", -4: "no-run",
    -5: "unknown-operation", -6: "invalid-argument", -7: "queue-full", -8: "not-queued",
    -9: "not-running", -10: "conflict", -11: "corrupt", -12: "limit-exceeded", -13: "unsupported",
  ]

  /// `OpKind` from `src/abi.golden`.
  enum OpKind {
    static let fetch: UInt16 = 1
    static let read: UInt16 = 2
    static let close: UInt16 = 3
    static let tool: UInt16 = 4
    static let permit: UInt16 = 5
    static let cancel: UInt16 = 6
    static let hold: UInt16 = 7
    static let wait: UInt16 = 8
    static let store: UInt16 = 9
    static let cell: UInt16 = 10
    static let hook: UInt16 = 11
    static let selectHand: UInt16 = 12
  }

  /// The most tool calls an engine runs at once, `max_running` in `bindings/zig/host/drive.zig`.
  static let maxRunning = 16
  /// The flags of a `tool` operation the session's hand runs as a cell (`cell_flag`).
  static let cellFlag: UInt16 = 2
  /// The response headers `OpKind.fetch` reports with an error status, in the engine's order.
  static let retryHeaders = ["x-should-retry", "retry-after-ms", "retry-after"]

  fileprivate struct Op {
    var flags: UInt16
    var id: UInt64
    var kind: UInt16
    var limit: UInt32
    var payload: [UInt8]
    /// The order the engine emitted the operation in, which cells and stores keep.
    var seq: UInt64
    var stream: UInt64
  }

  /// What one body read settles with.
  private enum Read {
    case chunk([UInt8]?)
    case failed(Error)
    case stopped
    case timedOut
  }

  /// An open response body, the bytes read past the engine's limit, a read that still waits, and
  /// when the attempt's deadline passes on the monotonic clock.
  private final class Stream {
    let body: Transport.Body
    let deadline: Double
    var rest: [UInt8]?
    var pending: Future<Read>?

    init(body: Transport.Body, deadline: Double) {
      self.body = body
      self.deadline = deadline
    }
  }

  /// What the C callbacks write into: the operations and events of the engine's current call.
  /// They run only inside the engine's own calls, which run on this actor, so nothing else
  /// touches the buffers while they write.
  private final class Context: @unchecked Sendable {
    var queue: [Op] = []
    var events: [String] = []
    var emitted: UInt64 = 0
  }

  private let host: Host
  private var handle: UnsafeMutableRawPointer?
  private let context = Context()
  private var calls: [UInt64: AbortController] = [:]
  private var receipts: [UInt64: HandReceipt] = [:]
  private var running = 0
  private let controller = AbortController()
  private var events: [String] {
    get { context.events }
    set { context.events = newValue }
  }
  private var queue: [Op] {
    get { context.queue }
    set { context.queue = newValue }
  }
  private var streams: [UInt64: Stream] = [:]
  private var closed = false
  /// Stops the client's hook listeners from telling a closed engine of their events.
  var unwatch: (@ZeptosActor () -> Void)?
  private(set) var pumping: Future<Void>?
  private var receiving: Future<Void>?
  private var draining = false
  private var refused: String?
  private let waitsStopped = Future<Void>()
  private var microtasks: [@ZeptosActor () -> Void] = []
  private var flushing = false
  private var deadlines: [UInt64: Double] = [:]
  /// The `seq` of each store in the append that runs.
  private var storing: [UInt64] = []
  /// A later append can fail before a caller wakes up from its successful append.
  private var committedThrough: UInt64?
  /// Settles each time the serial loop ends an operation, for cells that wait on earlier stores.
  private var stepped = Future<Void>()
  /// The cell operations whose answers are still to come, by `seq`, which later operations wait
  /// for.
  private var cellsRunning: [UInt64: Future<Void>] = [:]

  /// Opens an engine that performs its operations with `host`. Throws when it cannot open.
  init(host: Host) throws {
    self.host = host
    var limits = zeptos_limits(
      event_bytes: 65536, read_bytes: 16384, scratch_bytes: 65536, reply_bytes: 1_048_576,
      request_bytes: 33_554_432, tool_calls: 64, result_bytes: 8_388_608, queue: 16,
      model_calls: UInt32(host.modelCalls ?? 500))
    var callbacks = zeptos_host(
      ctx: Unmanaged.passUnretained(context).toOpaque(),
      op: { ctx, header, payload, len in
        guard let ctx, let header else { return }
        let context = Unmanaged<Context>.fromOpaque(ctx).takeUnretainedValue()
        let h = header.pointee
        let bytes = len == 0 || payload == nil ? [] : Array(UnsafeBufferPointer(start: payload, count: len))
        context.queue.append(
          Op(
            flags: h.flags, id: h.id, kind: h.kind, limit: h.limit, payload: bytes,
            seq: context.emitted, stream: h.stream))
        context.emitted += 1
      },
      emit: { ctx, event, len in
        guard let ctx else { return }
        let context = Unmanaged<Context>.fromOpaque(ctx).takeUnretainedValue()
        guard let event, len > 0 else { return }
        let text = String(decoding: UnsafeBufferPointer(start: event, count: len - 1), as: UTF8.self)
        // The engine reads no clock, so the host adds the time as the event's last field.
        let at = Int64(Date().timeIntervalSince1970 * 1000)
        context.events.append("\(text),\"at\":\(at)}")
      })
    guard let opened = zeptos_open(&limits, &callbacks) else {
      throw BaseError("The engine could not open.")
    }
    handle = opened
  }

  /// Sends a JSON command and runs the engine until it waits for the host.
  func command(_ command: JSON) -> String {
    guard let handle else { return "invalid-argument" }
    let bytes = Array(command.text.utf8)
    let status = bytes.withUnsafeBufferPointer { zeptos_command(handle, $0.baseAddress, $0.count) }
    if status != 0 { return Engine.statuses[status] ?? "invalid-command" }
    poll()
    pump()
    return "ok"
  }

  /// Closes the engine, aborting its tool calls and model requests.
  func close() {
    closed = true
    unwatch?()
    unwatch = nil
    receipts = [:]
    controller.abort()
    for calling in calls.values { calling.abort() }
    host.reap?()
    host.cells?.close()
    host.closed?()
    // A cell that waits on an earlier store stops waiting.
    stepped.resolve(())
    for stream in streams.values { stream.body.cancel() }
    streams = [:]
    if let handle { zeptos_close(handle) }
    handle = nil
  }

  /// Performs the journal records the engine asked to store, and the records their answers lead
  /// to, and no other operation. A read that waits stops waiting, unanswered.
  func drain() async {
    draining = true
    waitsStopped.resolve(())
    pump()
    if let receiving { await receiving.value }
    while let pumping { await pumping.value }
  }

  private func poll() {
    guard let handle else { return }
    zeptos_poll(handle)
    // Events reach the host after the engine returns, so a listener may call back into it.
    while !events.isEmpty {
      let json = events.removeFirst()
      // The end of a turn stops its background work.
      if Engine.endsRun(json) { host.reap?() }
      host.emit(json)
    }
  }

  /// Whether `json` is a `run.completed` or `run.failed` event, whose `type` precedes `payload`.
  static func endsRun(_ json: String) -> Bool {
    guard json.hasPrefix("{") else { return false }
    let head = json.dropFirst().prefix { $0 != "{" }
    return head.contains("\"type\":\"run.completed\"") || head.contains("\"type\":\"run.failed\"")
  }

  /// Sends each notice of background work to the engine, and returns how many it took.
  private func pushNotices() -> Int {
    guard let handle else { return 0 }
    var pushed = 0
    for text in host.notices?() ?? [] {
      let bytes = Array(JSON.object([("type", "notice"), ("text", .string(text))]).text.utf8)
      // A full queue, or a harness without notices, loses the notice, as in bindings/zig/host/drive.zig.
      let status = bytes.withUnsafeBufferPointer { zeptos_command(handle, $0.baseAddress, $0.count) }
      if status == 0 { pushed += 1 }
    }
    return pushed
  }

  /// A hold: waits until a notice was pushed or nothing is busy.
  private func hold(_ signal: AbortSignal) async {
    guard let idle = host.idle else { return }
    while !closed {
      if pushNotices() > 0 { return }
      if !(await idle(signal)) { return }
    }
  }

  private func complete(_ id: UInt64, _ status: UInt32, _ bytes: [UInt8]) {
    // A model request or tool call that settles after `close` has no engine to answer.
    guard !closed, let handle else { return }
    let result = bytes.withUnsafeBufferPointer {
      zeptos_complete(handle, id, status, $0.baseAddress, $0.count)
    }
    if result != 0 {
      host.fail(
        BaseError(
          "The engine refused completion \(id).", details: Engine.statuses[result] ?? "\(result)"))
      return
    }
    poll()
    pump()
  }

  private func complete(_ id: UInt64, _ status: UInt32, _ text: String) {
    complete(id, status, Array(text.utf8))
  }

  /// Runs `task` after the work queued before it, as a JavaScript microtask runs.
  private func microtask(_ task: @escaping @ZeptosActor () -> Void) {
    microtasks.append(task)
    if flushing { return }
    flushing = true
    Task { @ZeptosActor in
      while !self.microtasks.isEmpty { self.microtasks.removeFirst()() }
      self.flushing = false
    }
  }

  private func pump() {
    // Tool calls, permits, cells, timers, and closes run concurrently, as the engine admits
    // them. Everything else runs in order, because reads of one stream must not overlap.
    var i = 0
    while i < queue.count {
      let op = queue[i]
      if draining { break }
      // A tool call past the cap waits in the queue for one to end, and the others go on.
      if op.kind == OpKind.tool && running >= Engine.maxRunning {
        i += 1
        continue
      }
      let concurrentKinds = [
        OpKind.close, OpKind.tool, OpKind.permit, OpKind.cancel, OpKind.cell,
        OpKind.wait, OpKind.selectHand,
      ]
      if concurrentKinds.contains(op.kind) {
        // A tool waiting for a slot or a hook behind a write never starts after cancellation.
        // It sits before its cancel, so the loop's index moves back with it.
        if op.kind == OpKind.cancel,
          let waiting = queue.firstIndex(where: {
            ($0.kind == OpKind.tool || $0.kind == OpKind.hook) && $0.id == op.stream
          })
        {
          queue.remove(at: waiting)
          if waiting < i { i -= 1 }
        }
        queue.remove(at: i)
        concurrent(op)
      } else {
        i += 1
      }
    }
    if pumping != nil || queue.isEmpty { return }
    pumping = Future.run { @ZeptosActor in
      // A tool call left in the queue waits for a slot, and the call that ends pumps it.
      while !self.closed, let op = self.take() {
        if op.kind == OpKind.store { self.storing = [op.seq] }
        await self.afterCells(op.seq)
        if op.kind == OpKind.store || op.kind == OpKind.hook {
          if !self.draining || op.kind == OpKind.store { await self.perform(op) }
        } else if !self.draining {
          // A blocked stream or hold must not delay a queued request's admission.
          self.receiving = Future.run { @ZeptosActor in
            await self.perform(op)
            self.receiving = nil
            self.pump()
          }
        }
        self.stepped.resolve(())
        self.stepped = Future()
      }
      self.pumping = nil
    }
  }

  /// The next queued operation the serial loop runs: any but a tool call that waits for a slot.
  private func take() -> Op? {
    let index = draining ? queue.indices.first : queue.firstIndex {
      receiving == nil ? $0.kind != OpKind.tool : $0.kind == OpKind.store
    }
    return index.map { queue.remove(at: $0) }
  }

  private func perform(_ op: Op) async {
    switch op.kind {
    case OpKind.hook:
      // A PostToolUse hook can publish a result. Honor the preceding journal write first.
      if refused == nil { concurrent(op) }
    case OpKind.store: await performStore(op)
    case OpKind.fetch: await performFetch(op)
    case OpKind.read: await performRead(op)
    case OpKind.hold:
      // A cancel of the hold aborts the wait, and the engine drops the late answer.
      let holding = AbortController()
      calls[op.id] = holding
      let held = Future<Void>.run { await self.hold(holding.signal) }
      await Future.race([held, waitsStopped]).value
      calls[op.id] = nil
      if draining { return }
      complete(op.id, 0, [])
    default: break
    }
  }

  private func performStore(_ op: Op) async {
    // Every store queued now goes in one append, in order, and the others keep their order.
    let batch = [op] + queue.filter { $0.kind == OpKind.store }
    queue.removeAll { $0.kind == OpKind.store }
    storing = batch.map(\.seq)
    defer { storing = [] }
    // A refused record stops the engine, and the stores queued during that append must not land
    // after it, or a resume reads a journal with a gap.
    let failure: String? = await {
      if let refused { return refused }
      guard let store = host.store else { return "This host keeps no journal." }
      do {
        try await store(batch.map(\.payload))
        return nil
      } catch {
        return describe(error)
      }
    }()
    if refused == nil { refused = failure }
    if failure == nil { committedThrough = storing.last }
    for entry in batch {
      if let receipt = receipts.removeValue(forKey: entry.stream), failure == nil {
        await receipt.ack?()
      }
      complete(entry.id, failure == nil ? 0 : 1, failure ?? "")
    }
  }

  private func performFetch(_ op: Op) async {
    let deadline = now() + host.deadlines.attemptMs
    // A close before the head ends the request, so the next one does not wait for a silent model.
    let closing = AbortController()
    calls[op.id] = closing
    let sent = Future<Result<Transport.Response, Error>>.run {
      do {
        return .success(
          try await self.fetch(op.payload, deadline: deadline, signal: closing.signal))
      } catch { return .failure(error) }
    }
    let stopped = Future<Result<Transport.Response, Error>?>()
    closing.signal.onAbort { stopped.resolve(nil) }
    let token = waitsStopped.then { stopped.resolve(nil) }
    let response = await Future.race([sent.mapped { Optional($0) }, stopped]).value
    waitsStopped.off(token)
    calls[op.id] = nil
    // A drain or a close leaves the request unanswered, and the close aborts it.
    guard let response else { return }
    if closing.signal.aborted {
      if case let .success(late) = response { late.body?.cancel() }
      return
    }
    switch response {
    case let .failure(error):
      // A transport's timeout, or the head deadline, is a failure a retry may fix. Without a
      // network the request never left the device, and its attempt does not count.
      let status: UInt32 = Engine.isOffline(error) ? 3 : Engine.isTimeout(error) ? 2 : 0
      return complete(op.id, status, describe(error))
    case let .success(response):
      if let body = response.body { streams[op.id] = Stream(body: body, deadline: deadline) }
      let head = response.ok ? "" : Engine.retryHead(response.headers)
      // A throttled answer holds the provider's later requests for its Retry-After.
      if response.status == 429 || response.status == 529, let ms = Engine.retryMs(head) {
        host.limiter?.hold(ms)
      }
      complete(op.id, UInt32(response.status), head)
    }
  }

  private func performRead(_ op: Op) async {
    guard let stream = streams[op.stream] else { return complete(op.id, 0, []) }
    var chunk = stream.rest
    stream.rest = nil
    if chunk == nil {
      let stallMs = host.deadlines.stallMs
      // R10: the read waits at most until the attempt's deadline, which no byte moves.
      let left = max(0, stream.deadline - now())
      let pending =
        stream.pending
        ?? Future<Read>.run {
          do { return .chunk(try await stream.body.read()) } catch { return .failed(error) }
        }
      stream.pending = pending
      let timeout = Future<Read>()
      let timer = Timer(ms: min(stallMs, left)) { timeout.resolve(.timedOut) }
      let stopped = Future<Read>()
      let token = waitsStopped.then { stopped.resolve(.stopped) }
      let next = await Future.race([pending, timeout, stopped]).value
      timer.cancel()
      // Each read leaves the session's stop signal, which outlives every stream.
      waitsStopped.off(token)
      if pending.isSettled { stream.pending = nil }
      // A drain leaves the read unanswered.
      if draining { return }
      switch next {
      case .timedOut, .stopped:
        if left <= stallMs { return complete(op.id, 2, attemptText()) }
        // The engine closes the stream, which cancels the abandoned read. The text words the
        // failure as `bindings/zig/host/net.zig` does.
        return complete(
          op.id, 2,
          "the Messages stream sent no data for \(Int(stallMs / 1000)) s; the stream stalled")
      case let .failed(error):
        // A transport's timeout is a stalled stream, which the engine counts apart.
        return complete(op.id, Engine.isTimeout(error) ? 2 : 1, describe(error))
      case let .chunk(bytes):
        chunk = bytes ?? []
      }
    }
    var bytes = chunk ?? []
    if bytes.count > Int(op.limit) {
      stream.rest = Array(bytes[Int(op.limit)...])
      bytes = Array(bytes[..<Int(op.limit)])
    }
    complete(op.id, 0, bytes)
  }

  private func concurrent(_ op: Op) {
    switch op.kind {
    case OpKind.close:
      // The cancel settles a read that waits on the stream, whose answer the engine drops, so
      // the operations behind it need not wait for a stall.
      let stream = streams.removeValue(forKey: op.stream)
      stream?.body.cancel()
      calls[op.stream]?.abort()
    case OpKind.cancel:
      calls[op.stream]?.abort()
      calls[op.stream] = nil
      host.cells?.cancel(op.stream)
    case OpKind.selectHand:
      let selecting = AbortController()
      calls[op.id] = selecting
      let id = String(decoding: op.payload, as: UTF8.self)
      let task = Task { @ZeptosActor in
        guard !selecting.signal.aborted else { return }
        let answer = await self.host.selectHand(id, selecting.signal)
        self.calls[op.id] = nil
        if self.closed || self.draining || selecting.signal.aborted { return }
        guard let answer else { return self.complete(op.id, 1, []) }
        self.complete(op.id, 0, answer)
      }
      selecting.signal.onAbort { task.cancel() }
    case OpKind.hook:
      // A cancel of the hook aborts its signal, and the engine drops the late answer.
      let hooking = AbortController()
      calls[op.id] = hooking
      let payload = String(decoding: op.payload, as: UTF8.self)
      Task { @ZeptosActor in
        let answer = await self.host.hook?(payload, hooking.signal) ?? "[]"
        self.calls[op.id] = nil
        if self.closed || hooking.signal.aborted { return }
        self.complete(op.id, 0, answer)
      }
    case OpKind.cell:
      // The cell joins `cellsRunning` before it starts, so an operation emitted after it waits
      // for its answer. It starts after the operations queued before it, so its completion does
      // not run inside this loop over the queue.
      let finished = Future<Void>()
      // A message's model request must not wait for a script that computes on a hand.
      if host.cells?.beside != true { cellsRunning[op.seq] = finished }
      microtask {
        Task { @ZeptosActor in
          await self.performCell(op)
          // The cell leaves the set as it completes, so an operation waiting for it runs next.
          self.cellsRunning[op.seq] = nil
          finished.resolve(())
        }
      }
    case OpKind.wait:
      // A cancel of the wait clears the timer, and the engine waits for no answer. A 0 ms wait
      // settles before a cell queued after it runs.
      let waiting = AbortController()
      calls[op.id] = waiting
      let ms = Double(String(decoding: op.payload, as: UTF8.self)) ?? 0
      let fire = { @ZeptosActor in
        self.calls[op.id] = nil
        if !waiting.signal.aborted && !self.closed {
          self.complete(op.id, 0, String(Int(self.now())))
        }
      }
      if ms == 0 {
        microtask(fire)
      } else {
        // Swift tasks can wake out of order. Resolve equal deadlines in admission order.
        deadlines[op.id] = now() + ms
        let timer = Timer(ms: ms) {
          guard let deadline = self.deadlines[op.id] else { return }
          let due = self.deadlines.filter { $0.value <= deadline }.sorted {
            ($0.value, $0.key) < ($1.value, $1.key)
          }
          for (id, _) in due where self.deadlines.removeValue(forKey: id) != nil {
            self.calls[id] = nil
            if !self.closed { self.complete(id, 0, String(Int(self.now()))) }
          }
        }
        waiting.signal.onAbort {
          self.deadlines[op.id] = nil
          timer.cancel()
        }
      }
    default:
      callOrPermit(op)
    }
  }

  /// Swift tasks can resume out of order. Keep each VM pass in emission order, as on the native
  /// host. A pass ends at the next yield, so its tools can still run alongside other calls.
  private func afterCells(_ seq: UInt64) async {
    for (index, finished) in cellsRunning where index < seq { await finished.value }
  }

  /// Runs cell operation `op` once the stores emitted before it land, and answers it.
  private func performCell(_ op: Op) async {
    await afterCells(op.seq)
    guard await afterStores(op.seq) else { return }
    let payload = String(decoding: op.payload, as: UTF8.self)
    let answer =
      await host.cells?.perform(op.id, payload)
      ?? (report: "{\"error\":\"This host runs no cells.\"}", status: 2)
    if closed { return }
    let rest = String(answer.report.dropFirst())
    let report = "{\"now\":\(Int(now()))\(rest == "}" ? "" : ",")\(rest)"
    cellsRunning[op.seq] = nil
    complete(op.id, answer.status, report)
  }

  /// Waits for the journal records emitted so far, including a queued request's admission.
  func committed() async -> Bool {
    guard let target = queue.last(where: { $0.kind == OpKind.store })?.seq ?? storing.last else {
      return !closed && refused == nil
    }
    _ = await afterStores(context.emitted)
    return committedThrough.map { $0 >= target } ?? false
  }

  /// A refused record stops the engine before any later operation answers.
  private func afterStores(_ seq: UInt64) async -> Bool {
    while !closed
      && (storing.contains { $0 < seq }
        || queue.contains { $0.kind == OpKind.store && $0.seq < seq })
    {
      await stepped.value
    }
    return !closed && refused == nil
  }

  private func callOrPermit(_ op: Op) {
    let payload = String(decoding: op.payload, as: UTF8.self)
    // The engine writes the input last, after two escaped strings, so the first `","input":`
    // starts it, as bindings/zig/host/drive.zig reads it.
    let parsed = (try? JSON.parse(payload)) ?? .object([])
    let raw: String = {
      guard let range = payload.range(of: "\",\"input\":") else { return "" }
      return String(payload[range.upperBound...].dropLast())
    }()
    let call = Call(
      cell: op.flags == Engine.cellFlag, id: parsed["id"]?.string ?? "",
      input: parsed["input"] ?? .null, name: parsed["name"]?.string ?? "",
      operationId: parsed["operation_id"]?.string, raw: raw,
      receipt: parsed["operation_id"] == nil ? nil : HandReceipt())
    if op.kind == OpKind.permit {
      // A cancel of the permit aborts its signal, and the engine gets no answer.
      let permitting = AbortController()
      calls[op.id] = permitting
      let permitMs = host.deadlines.permitMs
      Task { @ZeptosActor in
        let answer = await Engine.bounded(permitMs, permitting) {
          await self.host.permit(call, permitting.signal)
        }
        self.calls[op.id] = nil
        if self.closed { return }
        switch answer {
        case .aborted: return
        case .timedOut:
          self.complete(
            op.id, 1,
            "No answer to the permit came within \(Int(permitMs / 1000)) s, so the call was denied."
          )
        case let .value(denied):
          self.complete(op.id, denied == nil ? 0 : 1, denied ?? "")
        }
      }
      return
    }
    // A cancel of the call aborts its signal, and the engine gets no answer.
    let calling = AbortController()
    calls[op.id] = calling
    running += 1
    let toolMs = host.deadlines.toolMs
    let waits = host.waits.contains(call.name)
    Task { @ZeptosActor in
      let answer = await Engine.bounded(waits ? nil : toolMs, calling) {
        await self.host.call(call, calling.signal)
      }
      self.running -= 1
      self.calls[op.id] = nil
      let result: (error: Bool, text: String)
      switch answer {
      case .aborted:
        return self.pump()
      case .timedOut:
        result = (
          true,
          "The tool call passed its deadline of \(Int(toolMs / 1000)) s. Its outcome is unknown."
        )
      case let .value(value):
        result = value
      }
      if self.closed { return self.pump() }
      if let receipt = call.receipt, receipt.ack != nil { self.receipts[op.id] = receipt }
      // A background task that ended during the call is written after the round's results.
      _ = self.pushNotices()
      self.complete(op.id, result.error ? 1 : 0, result.text)
    }
  }

  /// What `bounded` settles with.
  private enum Bounded<Value: Sendable>: Sendable {
    case aborted
    case timedOut
    case value(Value)
  }

  /// Runs `body`, which settles with its value, with `timedOut` once `ms` pass first, which aborts
  /// `controller`, or with `aborted` once something else aborts it. Without `ms` no time passes.
  private static func bounded<Value: Sendable>(
    _ ms: Double?, _ controller: AbortController,
    _ body: @escaping @ZeptosActor () async -> Value
  ) async -> Bounded<Value> {
    let ended = Future<Bounded<Value>>()
    let ran = Future<Bounded<Value>>.run { .value(await body()) }
    let timer = ms.map {
      Timer(ms: $0) {
        ended.resolve(.timedOut)
        controller.abort()
      }
    }
    let token = controller.signal.onAbort { ended.resolve(.aborted) }
    let result = await Future.race([ran, ended]).value
    timer?.cancel()
    controller.signal.removeListener(token)
    return result
  }

  /// The text of a missed attempt deadline, as `bindings/zig/host/net.zig` words it.
  private func attemptText() -> String {
    "the attempt passed its deadline of \(Int(host.deadlines.attemptMs / 1000)) s"
  }

  /// The host's monotonic clock in whole milliseconds since the process started, as
  /// `performance.now()` counts it.
  private func now() -> Double { (monotonicMs() - Engine.origin).rounded() }

  private static let origin = monotonicMs()

  /// Whether `error` is a timeout: the head deadline, or URLSession's.
  static func isTimeout(_ error: Error) -> Bool {
    if error is TimeoutError { return true }
    return (error as NSError).domain == NSURLErrorDomain
      && (error as NSError).code == NSURLErrorTimedOut
  }

  /// Whether `error` reports a device without a network: the built-in client's, or URLSession's.
  static func isOffline(_ error: Error) -> Bool {
    if error is HTTP.OfflineError { return true }
    return (error as NSError).domain == NSURLErrorDomain
      && (error as NSError).code == NSURLErrorNotConnectedToInternet
  }

  /// The retry headers of a failed response as `name: value` lines, in the engine's order. An
  /// HTTP-date `retry-after`, with no `retry-after-ms`, becomes `retry-after-ms` from the wall
  /// clock.
  static func retryHead(_ headers: Headers) -> String {
    let ms = headers.get("retry-after-ms")
    var out = ""
    for name in retryHeaders {
      guard let value = headers.get(name) else { continue }
      let numeric = value.trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber)
      if name == "retry-after", ms == nil, !numeric, let at = httpDate(value) {
        out += "retry-after-ms: \(Int(max(0, at - wallMs())))\n"
        continue
      }
      out += "\(name): \(value)\n"
    }
    return out
  }

  /// The milliseconds a head from `retryHead` asks the provider to hold for, or nil.
  static func retryMs(_ head: String) -> Double? {
    for line in head.split(separator: "\n") {
      if line.hasPrefix("retry-after-ms: "), let ms = Double(line.dropFirst(16)) { return ms }
    }
    for line in head.split(separator: "\n") {
      if line.hasPrefix("retry-after: "), let s = Double(line.dropFirst(13)) { return s * 1000 }
    }
    return nil
  }

  private static func httpDate(_ text: String) -> Double? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text).map { $0.timeIntervalSince1970 * 1000 }
  }

  /// Sends the engine's request: a request line, header lines, a blank line, then the body.
  /// Throws a `TimeoutError` once the head deadline passes, and aborts the request.
  private func fetch(
    _ payload: [UInt8], deadline: Double, signal: AbortSignal
  ) async throws -> Transport.Response {
    var split = payload.count
    for i in 0..<max(0, payload.count - 1) where payload[i] == 10 && payload[i + 1] == 10 {
      split = i
      break
    }
    let head = String(decoding: payload[..<split], as: UTF8.self).split(
      separator: "\n", omittingEmptySubsequences: false)
    let line = head.first.map(String.init) ?? ""
    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
    let method = parts.first ?? "POST"
    let path = parts.count > 1 ? parts[1] : ""
    var headers = Headers()
    for entry in head.dropFirst() {
      guard let colon = entry.range(of: ": ") else { continue }
      headers.set(String(entry[..<colon.lowerBound]), String(entry[colon.upperBound...]))
    }
    // The request's signal also ends it at the head deadline, with the stream it opens.
    let sending = AbortController()
    var request = Transport.Request(
      body: split + 2 <= payload.count ? Array(payload[(split + 2)...]) : [], headers: headers,
      method: method, session: host.session,
      signal: AbortSignal.any([controller.signal, sending.signal, signal]),
      url: host.provider.baseUrl + path)
    for (name, value) in try await host.provider.headers?(request) ?? [] {
      request.headers.set(name, value)
    }
    // A throttled answer to any session on this provider holds this request too.
    await host.limiter?.ready(request.signal)
    let firstByteMs = host.deadlines.firstByteMs
    let left = max(0, deadline - now())
    let transport = host.provider.transport
    let sent = request
    let answered = Future<Result<Transport.Response, Error>?>.run {
      do { return .success(try await transport.request(sent)) } catch { return .failure(error) }
    }
    let timeout = Future<Result<Transport.Response, Error>?>()
    let timer = Timer(ms: min(firstByteMs, left)) { timeout.resolve(nil) }
    let response = await Future.race([answered, timeout]).value
    timer.cancel()
    if let response { return try response.get() }
    let error = TimeoutError(
      shortMessage: left <= firstByteMs
        ? attemptText() : "no response head after \(Int(firstByteMs / 1000)) s")
    sending.abort()
    throw error
  }
}

/// A deadline that passed, as a DOMException named `TimeoutError`.
struct TimeoutError: ZeptosError {
  let name = "TimeoutError"
  let shortMessage: String
}

extension Future {
  /// A future of this one's value through `transform`.
  func mapped<Other: Sendable>(_ transform: @escaping @ZeptosActor (Value) -> Other) -> Future<Other> {
    let out = Future<Other>()
    then { out.resolve(transform($0)) }
    return out
  }
}
