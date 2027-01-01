import CryptoKit
import Foundation
import Zembed

/// Code Mode cells in a Zembed sandbox, as `internal/Cell.ts` runs them on `zembed`. Each
/// operation (`OpKind.cell` in `src/engine`) starts a cell or settles a call, runs the cell
/// until it waits or ends, and returns its status and report. The engine times the cell with the
/// host's clock (`specs/007-cells`). A start or resolve with `"snapshot":true` adds a waiting
/// cell's snapshot after its report and a newline, as base64, and `{"id":...,"thaw":"<base64>"}`
/// opens a cell from one. `bindings/zig/sdk/sandbox.zig` and `Cell.ts` write the same reports, byte for
/// byte.
enum CellModule {
  /// The sandbox's files, image, and the limits of each cell, from the `sandbox()` plugin.
  struct Limits {
    var files: [String: [UInt8]] = [:]
    var image: [UInt8]?
    var interruptChecks: Int
    var memoryBytes: Int
  }

  /// One engine operation on a cell in the sandbox of a hand.
  struct Step {
    /// Checks the owner's lease before each request goes to the hand.
    var dispatch: @ZeptosActor @Sendable () async throws -> Bool
    /// The limits of the sandbox that the hand opens.
    var limits: Limits
    var op: UInt64
    var payload: String
    var sessionId: String
    var signal: AbortSignal
  }

  /// A cell operation's report and its status: waiting, finished, or failed.
  typealias Outcome = (report: String, status: UInt32)

  /// The report of an operation that failed with `error`, which ends the cell.
  static func failed(_ error: String) -> Outcome {
    (JSON.object([("error", .string(error))]).text, 2)
  }

  /// One engine's cells in the sandbox of a hand, as `remote` in `internal/Cell.ts`. `drop` ends
  /// the cell that an operation last drove, or with nil every cell of the session. `close` may
  /// come after each turn: it interrupts the operations that run and drops what the hand holds,
  /// and later operations open new cells.
  @ZeptosActor final class Remote: Engine.Cells {
    private let drop: @ZeptosActor (UInt64?) -> Void
    private let step: @ZeptosActor (UInt64, String, AbortSignal) async -> Outcome
    // The operation that last drove each live cell, by the cell's slot.
    private var live: [String: UInt64] = [:]
    private var running: [UInt64: AbortController] = [:]
    // An operation reached the hand since the last `close`.
    private var used = false

    init(
      drop: @escaping @ZeptosActor (UInt64?) -> Void,
      step: @escaping @ZeptosActor (UInt64, String, AbortSignal) async -> Outcome
    ) {
      self.drop = drop
      self.step = step
    }

    var beside: Bool { true }

    func cancel(_ op: UInt64) {
      // The engine cancels calls and streams here too.
      guard let slot = live.first(where: { $0.value == op })?.key else { return }
      live[slot] = nil
      running[op]?.abort()
      drop(op)
    }

    func close() {
      guard used else { return }
      used = false
      live = [:]
      for controller in Array(running.values) { controller.abort() }
      drop(nil)
    }

    func perform(_ op: UInt64, _ payload: String) async -> Outcome {
      let slot = (try? JSON.parse(payload))?["slot"]?.string ?? ""
      let controller = AbortController()
      used = true
      live[slot] = op
      running[op] = controller
      let answer = await step(op, payload, controller.signal)
      running[op] = nil
      if answer.status != 0 && live[slot] == op { live[slot] = nil }
      return answer
    }
  }

  /// Whether this build runs cells.
  static let available = true

  /// `empty_context` in zembed's `src/cell/cell.zig`, for a start that carries no context.
  static let emptyContext = #"{"stored":[],"room":1048576}"#

  /// The Zig host's text for a replay that diverged (`reason` in `bindings/zig/sdk/sandbox.zig`).
  static let diverged = "the cell did not replay: it made other calls than the journal holds"

  /// The cells of one engine, in a sandbox with JavaScript whose cells erase no types, files, the
  /// shell, and Python, as `Cell.create` builds it. Zembed counts a check as 10,000 fuel on top of a first 10,000 and
  /// takes at most 10^10, one check short of the default budget's. Throws Zembed's `HostError`
  /// for limits past its own.
  @ZeptosActor static func open(_ limits: Limits) throws -> Engine.Cells {
    let checks = UInt64(clamping: limits.interruptChecks)
    let fuel = checks == 0 ? Bounds.maxFuel
      : min(checks + 1, Bounds.maxFuel / Bounds.fuelPerCheck) * Bounds.fuelPerCheck
    guard let memory = UInt32(exactly: limits.memoryBytes) else { throw HostError.limit }
    return Cells(Task {
      try await Runtime.createLite(
        Create(
          tools: [
            javascript(JavaScriptOptions(typescript: false, image: limits.image)),
            fs(mounts: [mount: SeededBackend(limits.files)]), sh(), python(),
          ],
          cwd: mount, fuel: fuel, memoryBytes: memory))
    })
  }

  /// The read-only mount whose edits a delegated command starts from (`bindings/zig/sdk/sandbox.zig`).
  static let mount = "/workspace"

  /// The seeded files by path below `mount`, and each directory's entries, or the first path
  /// that is not a file under `mount`: outside it, with an empty, `.` or `..` part, or a
  /// directory of another seeded file. Paths go in byte order, so the first bad one is stable.
  static func tree(_ files: [String: [UInt8]]) -> (
    bytes: [String: [UInt8]], children: [String: [String: BackendEntry.Kind]], bad: String?
  ) {
    var bytes: [String: [UInt8]] = [:]
    var children: [String: [String: BackendEntry.Kind]] = ["/": [:]]
    for path in ordered(files.keys) {
      let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst(2)
        .map(String.init)
      if !path.hasPrefix(mount + "/") || parts.contains(where: { ["", ".", ".."].contains($0) }) {
        return ([:], [:], path)
      }
      bytes["/" + parts.joined(separator: "/")] = files[path]
      for i in parts.indices {
        let parent = "/" + parts[..<i].joined(separator: "/")
        let kind: BackendEntry.Kind = i == parts.count - 1 ? .file : .directory
        let other: BackendEntry.Kind = kind == .file ? .directory : .file
        if children[parent, default: [:]][parts[i]] == other { return ([:], [:], path) }
        children[parent, default: [:]][parts[i]] = kind
      }
    }
    return (bytes, children, nil)
  }

  /// Paths in the byte order of their UTF-8, as the Zig host and `Cell.ts` sort them.
  static func ordered(_ paths: some Collection<String>) -> [String] {
    paths.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
  }

  /// The first seeded path the sandbox cannot hold, which `Session.create` refuses.
  static func refused(_ files: [String: [UInt8]]) -> String? { tree(files).bad }

  /// A read-only backend under `mount` that serves the seeded files, so every edit lives in the
  /// overlay, which a checkpoint keeps, and a delegated command receives only the edits. Its
  /// revision is "0" without files, else the SHA-256 of each path, its length, and its bytes in
  /// path order, as `bindings/zig/sdk/sandbox.zig` computes it. Each mtime is 0 so a replay lists the same.
  struct SeededBackend: Backend {
    let bytes: [String: [UInt8]]
    let children: [String: [String: BackendEntry.Kind]]
    let version: String?

    init(_ files: [String: [UInt8]]) {
      let seeded = CellModule.tree(files)
      precondition(seeded.bad == nil, "Session.create refuses a seeded path outside /workspace")
      bytes = seeded.bytes
      children = seeded.children
      var digest = SHA256()
      for path in CellModule.ordered(files.keys) {
        let data = files[path]!
        digest.update(data: Array(path.utf8) + [0] + Array(String(data.count).utf8) + [0])
        digest.update(data: data)
      }
      version = files.isEmpty
        ? "0" : digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func read(_ path: String) throws -> [UInt8] {
      guard let data = bytes[path] else { throw BackendError.notFound }
      return data
    }
    func list(_ path: String) throws -> [BackendEntry] {
      guard let entries = children[path] else { throw BackendError.notFound }
      return entries.map { BackendEntry(name: $0.key, kind: $0.value) }
    }
    func stat(_ path: String) throws -> BackendStat {
      let epoch = Date(timeIntervalSince1970: 0)
      if let data = bytes[path] {
        return BackendStat(kind: .file, size: UInt64(data.count), modified: epoch)
      }
      if children[path] != nil { return BackendStat(kind: .directory, modified: epoch) }
      throw BackendError.notFound
    }
    var isReadOnly: Bool { true }
  }

  /// A deterministic cell's seed and start time in Unix milliseconds, as the engine journals them.
  private struct Started {
    var seed: Double
    var startedAt: Double
    var runId: String?
  }

  /// A running cell, the op that last drove it, and how many outputs its reports carried. The
  /// cell's result holds every output, so its end reports only those no pass did.
  @ZeptosActor private final class Running {
    let cell: Zembed.Cell
    /// The cell records its answers, which each snapshot pass reports.
    let deterministic: Bool
    var op: UInt64
    var reported = 0
    /// A fresh deterministic cell's seed and start time, which its first report carries once.
    var started: Started?

    init(cell: Zembed.Cell, deterministic: Bool, op: UInt64, started: Started?) {
      self.cell = cell
      self.deterministic = deterministic
      self.op = op
      self.started = started
    }
  }

  /// The engine's report of one stop of a cell, in `JSON.stringify` order.
  private struct Report {
    var calls: [String] = []
    var cleared: [String] = []
    var output: [String] = []
    var stores: [String] = []
    var error: String?
    var yielded = false

    var text: String {
      var out = "{\"calls\":[\(calls.joined(separator: ","))]"
      out += ",\"cleared\":[\(cleared.joined(separator: ","))]"
      out += ",\"output\":[\(output.joined(separator: ","))]"
      out += ",\"stores\":[\(stores.joined(separator: ","))]"
      if let error { out += ",\"error\":\(quote(error))" }
      if yielded { out += ",\"yield\":true" }
      return out + "}"
    }
  }

  /// The TypeScript declaration of the sandbox `cells` runs in: `tools.js`, `tools.py`,
  /// `tools.sh`, and `tools.fs`, from Zembed's shared renderer, as `Cell.ts` and
  /// `bindings/zig/sdk/sandbox.zig` send it as `sandbox_tools`.
  @ZeptosActor static func declarations(_ cells: Engine.Cells) async throws -> String {
    guard let cells = cells as? Cells else { preconditionFailure("cells come from open") }
    return try await cells.opening.value.declarations()
  }

  @ZeptosActor private final class Cells: Engine.Cells {
    var beside: Bool { false }

    fileprivate let opening: Task<Runtime, Error>
    private var running: [[UInt8]: Running] = [:]

    init(_ opening: Task<Runtime, Error>) { self.opening = opening }

    func cancel(_ op: UInt64) {
      if let entry = running.first(where: { $0.value.op == op }) { running[entry.key] = nil }
    }

    func close() {
      opening.cancel()
      running.removeAll()
    }

    private func failed(_ message: String) -> (report: String, status: UInt32) {
      ("{\"error\":\(quote(message))}", 2)
    }

    func perform(_ op: UInt64, _ payload: String) async -> (report: String, status: UInt32) {
      guard let request = try? JSON.parse(payload), let name = request["slot"]?.string else {
        return failed("the cell request is invalid")
      }
      let id = Array(name.utf8)
      do {
        if request["thaw"] != nil || request["source"] != nil {
          return try await start(id, op, request)
        }
        guard let cell = running[id] else { return failed("the cell is not running") }
        cell.op = op
        // The engine writes the value last, before `,"failed":`, so it is the bytes between.
        guard let from = payload.range(of: ",\"value\":"),
          let end = payload.range(of: ",\"failed\":", options: .backwards),
          from.upperBound <= end.lowerBound,
          let value = Zembed.Json(parsing: String(payload[from.upperBound..<end.lowerBound])),
          let call = UInt32(exactly: request["call"]?.number ?? 0)
        else { return failed("the cell request is invalid") }
        // A deterministic cell's clock moves to the wall clock first, which its answer records.
        let now = cell.deterministic ? wallClock() : nil
        if request["failed"]?.bool == true {
          try cell.cell.reject(call, value.string ?? value.text, now: now)
        } else if cell.cell.state.pending.contains(where: { delegated($0) && $0.id == call }) {
          // A delegated command's changes land before the cell reads its result.
          switch try await land(value) {
          case .resolve(let result): try cell.cell.resolve(call, result, now: now)
          case .reject(let message): try cell.cell.reject(call, message, now: now)
          }
        } else {
          try cell.cell.resolve(call, value, now: now)
        }
        return try await pass(id, cell, snapshot: request["snapshot"]?.bool == true, thawed: false)
      } catch {
        if running[id]?.op == op { running[id] = nil }
        if case HostError.diverged = error { return failed(CellModule.diverged) }
        return failed(describe(error))
      }
    }

    /// The mount's edits as the wire writes them, byte for byte as `writeBase` in
    /// `bindings/zig/sdk/sandbox.zig` does.
    private func writeBase() async throws -> String {
      let changes = try await opening.value.fs.changes(CellModule.mount)
      let files = changes.files.keys.sorted().map { path in
        "{\"path\":\(quote(path)),\"data\":\"\(Data(changes.files[path] ?? []).base64EncodedString())\""
          + ",\"mode\":\(changes.modes[path] ?? 0o644)}"
      }
      let list = { (items: [String]) in "[" + items.joined(separator: ",") + "]" }
      let links = changes.links.keys.sorted().map {
        "{\"path\":\(quote($0)),\"target\":\(quote(changes.links[$0] ?? ""))}"
      }
      let modes = changes.modes.keys.sorted().filter { changes.files[$0] == nil }.map {
        "{\"path\":\(quote($0)),\"mode\":\(changes.modes[$0] ?? 0)}"
      }
      let moved = changes.moved.keys.sorted().map {
        "{\"from\":\(quote(changes.moved[$0] ?? "")),\"to\":\(quote($0))}"
      }
      var out = "{\"files\":\(list(files)),\"directories\":\(list(changes.directories.map(quote)))"
      out += ",\"deleted\":\(list(changes.deleted.map(quote))),\"links\":\(list(links))"
      out += ",\"modes\":\(list(modes)),\"moved\":\(list(moved))"
      if let version = changes.version { out += ",\"version\":\(quote(version))" }
      return out + "}"
    }

    /// Applies a delegated command's changes against the base it started from, all or none, and
    /// returns the cell's answer, as `land` in `bindings/zig/sdk/sandbox.zig` does. A path the command
    /// left as the base keeps a newer edit of the cell (Zembed D4).
    private func land(_ value: Zembed.Json) async throws -> Landed {
      // The engine passes a text that is not JSON as a string.
      let reply = try? JSON.parse(value.string ?? value.text)
      guard let reply, reply.entries != nil else {
        return .reject("the delegated command's reply holds no changes")
      }
      let applied: Applied
      do {
        applied = try await opening.value.fs.apply(
          CellModule.mount, try readWire(reply["changes"]), base: try readWire(reply["base"]))
      } catch {
        return .reject("the delegated command's changes did not apply: \(error)")
      }
      if case .conflict(let paths, _) = applied {
        let named = paths.isEmpty ? "the mount's revision" : paths.joined(separator: ", ")
        return .reject("the sandbox changed \(named) after the command started, so none of its changes applied")
      }
      return .resolve([
        "status": .number(reply["status"]?.number ?? 0),
        "stdout": .string(reply["stdout"]?.string ?? ""),
        "stderr": .string(reply["stderr"]?.string ?? ""),
      ])
    }

    /// Opens a cell from a snapshot or its source, and runs it to its first stop.
    private func start(_ id: [UInt8], _ op: UInt64, _ request: JSON) async throws -> (
      report: String, status: UInt32
    ) {
      running[id] = nil
      let sandbox = try await opening.value
      try Task.checkCancellation()
      let snapshot = request["snapshot"]?.bool == true
      let journaled = request["deterministic"]
      // A snapshot from another build or Zembed does not restore, and its source replays.
      let restored: (cell: Zembed.Cell, reported: Int)? = try {
        guard let text = request["thaw"]?.string else { return nil }
        do {
          guard let bytes = Data(base64Encoded: text) else { throw HostError.restore }
          if bytes.count >= 8 && bytes.starts(with: "ZC01".utf8) {
            let count = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            let cell = try sandbox.js.restore(checkpoint: Array(bytes.dropFirst(8)))
            return (cell, Int(UInt32(littleEndian: count)))
          }
          return (try sandbox.js.restore([UInt8](bytes)), 0)
        } catch let error as HostError {
          guard request["source"] != nil else { throw error }
          switch error {
          case .incompatible, .restore, .staleSnapshot: return nil
          default: throw error
          }
        }
      }()
      // Even a cut before the first answer must not draw a new operation ID.
      if restored == nil && request["answers"] != nil && journaled?["run_id"]?.string == nil {
        throw HostError.diverged
      }
      // A replay repeats the run its first report started, and a fresh cell draws its own.
      let started: Started? = {
        if restored != nil || !snapshot { return nil }
        if let journaled {
          return Started(
            seed: journaled["seed"]?.number ?? 1, startedAt: journaled["started_at"]?.number ?? 0,
            runId: journaled["run_id"]?.string)
        }
        // A seed below 2^53 is a whole JavaScript number, as the Zig host draws it.
        let high = Double(UInt32.random(in: .min ... .max) >> 11)
        let seed = high * 4_294_967_296 + Double(UInt32.random(in: .min ... .max))
        return Started(seed: seed == 0 ? 1 : seed, startedAt: wallClock(),
                       runId: UUID().uuidString.lowercased())
      }()
      let cell = try restored?.cell ?? spawn(sandbox, request, started)
      let entry = Running(
        cell: cell, deterministic: snapshot, op: op, started: journaled == nil ? started : nil)
      entry.reported = restored?.reported ?? 0
      running[id] = entry
      // A replay clears the events of the run it repeats, as a restore has none, so both report
      // every pending call.
      let thawed = request["thaw"] != nil || journaled != nil
      return try await pass(id, entry, snapshot: snapshot, thawed: thawed)
    }

    /// Spawns a cell from the request's source and context, replaying the journal's answers.
    private func spawn(_ sandbox: Runtime, _ request: JSON, _ started: Started?) throws -> Zembed.Cell {
      let context = try JSON.parse(request["context"]?.string ?? CellModule.emptyContext)
      // The stored values keep the journal's order, which a finished cell's report repeats.
      var stored: [(String, Zembed.Json)] = []
      for entry in context["stored"]?.array ?? [] {
        guard let key = entry["key"]?.string, let text = entry["value"]?.string else { continue }
        guard let value = Zembed.Json(parsing: text) else { throw HostError.invalidJson }
        stored.append((key, value))
      }
      let answers = try (request["answers"]?.array ?? []).map(answered)
      let cell = try sandbox.js.spawn(
        request["source"]?.string ?? "",
        SpawnOptions(
          allTools: context["all_tools"].flatMap { Zembed.Json(parsing: $0.text) },
          deterministic: started.map {
            Deterministic(seed: UInt64($0.seed), startedAt: $0.startedAt)
          },
          stored: JsonObject(stored),
          storageBytes: context["room"]?.number.flatMap { UInt32(exactly: $0) }, timers: .manual,
          answers: answers, id: started?.runId))
      // The journal holds the replayed answers, so the next report carries only new ones.
      if request["deterministic"] != nil { _ = try cell.takeAnswers() }
      return cell
    }

    /// The report of one pass, or of the cell's end, with its snapshot when asked.
    private func pass(_ id: [UInt8], _ entry: Running, snapshot: Bool, thawed: Bool) async throws
      -> (report: String, status: UInt32)
    {
      var report = Report()
      guard let state = try await entry.cell.next() else {
        running[id] = nil
        return ended(entry, &report)
      }
      let pending = Set(state.pending.map(\.id))
      // Every delegated call of one pass starts from the files as they stand now.
      let base = state.pending.contains(where: delegated) ? try await writeBase() : nil
      let callText = { (call: Call) in CellModule.callText(call, base: base) }
      for event in state.events {
        switch event {
        // Audio counts toward the result's outputs, though Codex's cell report has no audio.
        case .output(.audio): entry.reported += 1
        case .output(let item):
          report.output.append(output(item))
          entry.reported += 1
        case .store(let key, let value): report.stores.append(store(key, value.text))
        case .timerCleared(let call): report.cleared.append(String(call))
        case .yield: report.yielded = true
        // A supplied call settled inside the loop, so only the engine's calls are still pending.
        case .call(let call) where pending.contains(call.id) && !thawed:
          report.calls.append(callText(call))
        default: break
        }
      }
      // After a thaw the engine needs every pending call, as the bundled cell's `waiting` sends.
      if thawed { report.calls += state.pending.map(callText) }
      var text = report.text
      if snapshot && entry.deterministic { text = try String(text.dropLast()) + answers(entry) + "}" }
      if !snapshot { return (text, 0) }
      // Zembed writes no snapshot past its 8 MiB cap (`Cell.max_snapshot_bytes`), and the waiting
      // cell runs on without one, as the Zig SDK's does.
      let bytes: [UInt8]? = try {
        do { return try entry.cell.checkpoint() } catch HostError.restore, HostError.limit {
          return nil
        }
      }()
      guard let bytes, bytes.count + 8 <= 8 << 20 else { return (text, 0) }
      var saved = Data("ZC01".utf8)
      withUnsafeBytes(of: UInt32(entry.reported).littleEndian) { saved.append(contentsOf: $0) }
      saved.append(contentsOf: bytes)
      return (text + "\n" + saved.base64EncodedString(), 0)
    }

    /// The report of a cell that ended: the outputs no pass reported, the values it stored, and
    /// the bundled cell's texts for a stop (`src/cell/cell.zig` in zembed).
    private func ended(_ entry: Running, _ report: inout Report) -> (
      report: String, status: UInt32
    ) {
      let (outputs, stored, error): ([Output], JsonObject, String?) = {
        switch entry.cell.result() {
        case .success(let run): return (run.output, run.stored, nil)
        case .failure(.failed(let failure, let output, _, let stored)):
          return (output, stored, failure.stack ?? failure.message)
        case .failure(.denied(let tool, let output, _, let stored)):
          return (output, stored, "\(tool.isEmpty ? "a tool" : tool) is not granted")
        case .failure(.limited(let limit, let output, _, let stored)):
          let text = limit == .memoryBytes ? "out of memory" : "the cell ran past its step budget"
          return (output, stored, text)
        case .failure(.cancelled): return ([], [:], "cancelled")
        case .failure(.host(let failure)): return ([], [:], describe(failure))
        case nil: return ([], [:], "closed")
        }
      }()
      for item in outputs.dropFirst(entry.reported) {
        if case .audio = item { continue }
        report.output.append(output(item))
      }
      // The stores repeat the last value of each key, which the engine takes as is.
      for (key, value) in stored { report.stores.append(store(key, value.text)) }
      report.error = error
      return (report.text, error == nil ? 1 : 2)
    }
  }

  /// The answers a cell settled since its last snapshot pass, and its seed and start time on its
  /// first, as `bindings/zig/sdk/sandbox.zig` writes them, byte for byte.
  @ZeptosActor private static func answers(_ entry: Running) throws -> String {
    let started = entry.started
    entry.started = nil
    let taken = try entry.cell.takeAnswers()
    let items = taken.map { answer -> String in
      if case .clock = answer.call {
        let readings = (answer.value?.array ?? []).map { pair -> String in
          let items = pair.array ?? []
          let ms = items.first?.number ?? 0
          let count = items.count > 1 ? items[1].number ?? 0 : 0
          return "[\(whole(ms)),\(whole(count))]"
        }
        return "{\"clock\":[\(readings.joined(separator: ","))]}"
      }
      let call: String = {
        switch answer.call {
        case .timer(_, let delay): return ",\"timer\":\(delay)"
        case .tool(_, let name, let input, let omitted, _):
          return ",\"tool\":\(quote(name)),\"input\":\(input.text)\(omitted ? ",\"omitted\":true" : "")"
        case .clock: return ""
        }
      }()
      let settled =
        answer.message.map { ",\"message\":\(quote($0))" }
        ?? ",\"value\":\((answer.value ?? .null).text)"
      let now = answer.now.map { ",\"now\":\(whole($0))" } ?? ""
      return "{\"id\":\(answer.call.id)\(call)\(settled)\(now)}"
    }
    let head =
      started.map {
        ",\"deterministic\":{\"seed\":\(whole($0.seed)),\"started_at\":\(whole($0.startedAt)),"
          + "\"run_id\":\(quote($0.runId!))}"
      } ?? ""
    return "\(head),\"answers\":[\(items.joined(separator: ","))]"
  }

  /// Zembed's answer for one a report carried, in Zembed's stored form.
  private static func answered(_ item: JSON) throws -> Answer {
    if let clock = item["clock"] {
      let json = JSON.object([("call", .object([("type", "clock")])), ("value", clock)])
      guard let parsed = Zembed.Json(parsing: json.text) else { throw HostError.invalidJson }
      return try Answer(json: parsed)
    }
    let call: JSON = {
      if let delay = item["timer"] {
        return .object([("type", "timer"), ("id", item["id"] ?? 0), ("delayMs", delay)])
      }
      var fields: [(String, JSON)] = [
        ("type", "tool"), ("id", item["id"] ?? 0), ("name", item["tool"] ?? ""),
        ("input", item["input"] ?? .null),
      ]
      if item["omitted"]?.bool == true { fields.append(("omitted", true)) }
      return .object(fields)
    }()
    var fields: [(String, JSON)] = [("call", call)]
    if let message = item["message"] {
      fields.append(("message", message))
    } else {
      fields.append(("value", item["value"] ?? .null))
    }
    if let now = item["now"] { fields.append(("now", now)) }
    guard let json = Zembed.Json(parsing: JSON.object(fields).text) else {
      throw HostError.invalidJson
    }
    return try Answer(json: json)
  }
}

extension CellModule {
  /// A cell call as the engine's report names it, and a delegated call with the mount's `base`
  /// and path in its input.
  static func callText(_ call: Call, base: String?) -> String {
    switch call {
    case .timer(let id, let delay):
      return "{\"id\":\(id),\"input\":\(quote(String(delay))),\"timer\":true,\"tool\":\"setTimeout\"}"
    case .tool(let id, let name, let input, let omitted, let operationId):
      let flag = omitted ? ",\"omitted\":true" : ""
      var text = input.text
      if let base, delegated(call) {
        text = String(text.dropLast()) + ",\"base\":\(base),\"mount\":\"\(mount)\"}"
      }
      return "{\"id\":\(id),\"input\":\(quote(text))\(flag),"
        + "\"operation_id\":\(quote(operationId)),\"tool\":\(quote(name))}"
    case .clock: return "{}"
    }
  }
}

/// Whether the sandbox delegates the call to a workspace (`src/workspace/delegate`). Zembed
/// yields `py.command` only for a script `py.spawn` starts, so a cell sends only `sh.command`.
private func delegated(_ call: Call) -> Bool {
  if case .tool(_, "sh.command", _, _, _) = call { return true }
  return false
}

/// The cell's answer to a delegated call: the command's result, or why its changes did not land.
private enum Landed {
  case resolve(Zembed.Json)
  case reject(String)
}

/// Zembed's changes from their wire form (`WireChanges` in `bindings/zig/sdk/sandbox.zig`).
private func readWire(_ wire: JSON?) throws -> Changes {
  let items = { (key: String) in wire?[key]?.array ?? [] }
  var files: [String: [UInt8]] = [:]
  var modes: [String: UInt32] = [:]
  for file in items("files") {
    guard let path = file["path"]?.string, let data = Data(base64Encoded: file["data"]?.string ?? "")
    else { throw HostError.invalidJson }
    files[path] = Array(data)
    let mode = file["mode"]?.number.flatMap { UInt32(exactly: $0) } ?? 0o644
    if mode != 0o644 { modes[path] = mode }
  }
  for entry in items("modes") {
    if let path = entry["path"]?.string, let mode = entry["mode"]?.number.flatMap({ UInt32(exactly: $0) }) {
      modes[path] = mode
    }
  }
  let pairs = { (key: String, left: String, right: String) -> [String: String] in
    var out: [String: String] = [:]
    for item in items(key) {
      if let a = item[left]?.string, let b = item[right]?.string { out[a] = b }
    }
    return out
  }
  return Changes(
    deleted: items("deleted").compactMap(\.string),
    directories: items("directories").compactMap(\.string), files: files,
    links: pairs("links", "path", "target"), modes: modes, moved: pairs("moved", "to", "from"),
    version: wire?["version"]?.string)
}

/// A cell output item as the engine's report names it.
private func output(_ item: Output) -> String {
  switch item {
  case .image(let url, let detail):
    return "{\"detail\":\(quote(detail)),\"image_url\":\(quote(url))}"
  case .text(let text): return "{\"text\":\(quote(text))}"
  case .audio: return "{}"
  }
}

/// A stored value as the engine's report carries it: the value's JSON text, as a string.
private func store(_ key: String, _ value: String) -> String {
  "{\"key\":\(quote(key)),\"value\":\(quote(value))}"
}

/// `text` as a JSON string, escaped as `JSON.stringify` escapes it.
private func quote(_ text: String) -> String { JSON.string(text).text }

/// `value` truncated to a whole number, as `Math.trunc` writes it.
private func whole(_ value: Double) -> String { JSON.number(value.rounded(.towardZero)).text }

/// The wall clock in whole Unix milliseconds, as `Date.now()` reads it.
private func wallClock() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }
