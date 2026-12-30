import CryptoKit
import Foundation
import SQLite3
import Testing

@testable import Zeptos

/// Runs the differential corpus of `tests/differential/cases.json` through the Swift binding's
/// public API and compares each case with `tests/differential/golden.json`, which the TypeScript
/// package records as the reference (`bindings/ts/test/Differential.ts`), as incur's ports
/// compare with its `run.ts`. Each operation records what it returned in the reference's shape,
/// or the name and message of what it threw. Objects compare with sorted keys.
enum Differential {
  /// The cases.
  static let cases: [JSON] = {
    let url = Scenario.root.appendingPathComponent("tests/differential/cases.json")
    return (try? JSON.parse([UInt8]((try? Data(contentsOf: url)) ?? Data())))?.array ?? []
  }()

  /// The reference results by case name.
  static let golden: JSON = {
    let url = Scenario.root.appendingPathComponent("tests/differential/golden.json")
    return (try? JSON.parse([UInt8]((try? Data(contentsOf: url)) ?? Data()))) ?? .object([])
  }()

  /// `value` with every object's keys sorted.
  static func sorted(_ value: JSON) -> JSON {
    switch value {
    case let .array(items): return .array(items.map(sorted))
    case let .object(entries):
      // UTF-16 order, as the reference's string comparison sorts.
      return .object(
        entries.sorted { $0.0.utf16.lexicographicallyPrecedes($1.0.utf16) }
          .map { ($0.0, sorted($0.1)) })
    default: return value
    }
  }

  /// A request as the corpus records it.
  static func summary(_ request: Session.Request?) -> JSON {
    guard let request else { return .null }
    return .object([
      ("error", request.result?.error.map { .string($0) }),
      ("message", request.result?.ok.map { .string($0.message) }),
      ("requestId", .string(request.requestId)),
      ("status", .string(request.status.rawValue)),
      ("steered", request.result?.steered == true ? .bool(true) : nil),
    ])
  }

  /// An event in the shape `Event.fromWire` returns in TypeScript.
  static func event(_ event: Event) -> JSON {
    let int = { (value: Int) in JSON.number(Double(value)) }
    let text = { (t: Event.Text) -> JSON in
      .object([
        ("itemId", t.itemId.map { .string($0) } ?? .null), ("modelCallIndex", int(t.modelCallIndex)),
        ("phase", t.phase.map { .string($0) } ?? .null), ("text", .string(t.text)),
      ])
    }
    let payload: JSON = {
      switch event.payload {
      case let .assistantDelta(t), let .assistantMessage(t): return text(t)
      case let .inputAccepted(input):
        return .object([
          ("input", .string(input.input)), ("kind", .string(input.kind)),
          ("requestId", input.requestId.map { .string($0) }), ("sessionId", .string(input.sessionId)),
        ])
      case let .inputBlocked(reason, requestId):
        return .object([("reason", .string(reason)), ("requestId", .string(requestId))])
      case let .modelAttemptRetrying(r):
        return .object([
          ("attempt", int(r.attempt)), ("delayNs", .number(r.delayNs)), ("error", .string(r.error)),
          ("errorClass", .string(r.errorClass)), ("maxAttempts", int(r.maxAttempts)),
          ("modelCallIndex", int(r.modelCallIndex)), ("nextAttempt", int(r.nextAttempt)),
          ("serverRequestedDelay", .bool(r.serverRequestedDelay)), ("throttled", .bool(r.throttled)),
        ])
      case let .modelCompactionCompleted(after, usage):
        return .object([
          ("afterModelCallIndex", int(after)),
          (
            "usage",
            .object([
              ("cacheCreationInputTokens", int(usage.cacheCreationInputTokens)),
              ("cacheReadInputTokens", int(usage.cacheReadInputTokens)),
              ("inputTokens", int(usage.inputTokens)), ("outputTokens", int(usage.outputTokens)),
            ])
          ),
        ])
      case let .modelCompactionFailed(after, error):
        return .object([("afterModelCallIndex", int(after)), ("error", .string(error))])
      case let .modelCompactionStarted(active, after, limit):
        return .object([
          ("activeContextTokens", int(active)), ("afterModelCallIndex", int(after)),
          ("autoCompactTokenLimit", int(limit)),
        ])
      case .queued, .running: return .object([])
      case let .result(steered):
        return .object([
          ("cancelled", .bool(true)), ("status", "cancelled"),
          ("steered", steered ? .bool(true) : nil),
        ])
      case let .runCompleted(model, output, usage):
        return .object([
          ("model", .string(model)), ("output", output), ("status", "completed"),
          (
            "usage",
            .object([
              ("costUsd", usage.costUsd.map { .number($0) }),
              ("inputTokens", int(usage.inputTokens)), ("outputTokens", int(usage.outputTokens)),
            ])
          ),
        ])
      case let .runFailed(error, model, status):
        return .object([
          (
            "error",
            .object([("code", error.code.map { .string($0) }), ("message", .string(error.message))])
          ),
          ("model", .string(model)), ("status", .string(status)),
        ])
      case let .runStarted(model): return .object([("model", .string(model))])
      case let .runSteered(bytes, messageId, index):
        return .object([
          ("instructionBytes", int(bytes)), ("messageId", .string(messageId)),
          ("steerIndex", int(index)),
        ])
      case let .runYielded(index): return .object([("modelCallIndex", int(index))])
      case let .toolCall(arguments, callId, index, tool):
        return .object([
          ("arguments", arguments), ("callId", .string(callId)), ("modelCallIndex", int(index)),
          ("tool", .string(tool)),
        ])
      case let .toolInputDelta(callId, index, t, tool):
        return .object([
          ("callId", .string(callId)), ("modelCallIndex", int(index)), ("text", .string(t)),
          ("tool", .string(tool)),
        ])
      case let .toolResult(callId, result, status, tool):
        return .object([
          ("callId", .string(callId)), ("result", .string(result)), ("status", .string(status)),
          ("tool", .string(tool)),
        ])
      }
    }()
    return .object([
      ("at", event.at.map { .number(($0.timeIntervalSince1970 * 1000).rounded()) }),
      ("payload", payload), ("requestId", .string(event.requestId)), ("seq", int(event.seq)),
      ("type", .string(event.type)),
    ])
  }

  @ZeptosActor final class Slots {
    var clients: [String: Client] = [:]
    var sessions: [String: Session] = [:]
    /// What the listeners of `on` heard, the signals of hanging workspace calls and permits,
    /// the requests `onSend` listeners sent, and the listener ids that threw once already.
    var log: [String] = []
    var signals: [AbortSignal] = [] { didSet { signalled?.resolve(()) } }
    /// Wakes an `untilSignals` operation when a hanging call or permit records its signal.
    var signalled: Future<Void>?
    var sent: [Future<Result2<Session.Request>>] = []
    var thrown: Set<String> = []
    /// The calls a hanging tool received. Each waits for its signal, so only a cancel ends it.
    var started = 0
    var target = Int.max
    var reached: Future<Void>?
    /// The login the login operations act on, saved in `home`.
    var login: Login?
    /// Each session's voice, and every event the voices emitted, in order.
    var voices: [String: Voice] = [:]
    var heard: [JSON] = []
    var onHeard: @ZeptosActor () -> Void = {}
    /// The request id of each routed event, which `heard` writes as `<id>`.
    var routedIds: [String] = []
    /// Whether the parked store holds back its next inbox read ("armed"), holds one ("parked"),
    /// or reads through ("off"), and what an inbox append resolves to release it.
    var park = "off"
    var renewed: Future<Void>?

    /// A store over `shared` that answers a task later, as a database does. While `park` is
    /// armed it holds its first inbox read until one of its own inbox appends lands.
    func parked(_ shared: Store) -> Store {
      Store.from(
        append: { scope, expected, rows in
          await Task.yield()
          try await shared.append(scope, expected, rows)
          if scope == "inbox/s1" && self.park == "parked" { self.renewed?.resolve(()) }
        },
        read: { scope, from, limit in
          await Task.yield()
          let rows = try await shared.read(scope, from, limit)
          if scope != "inbox/s1" || self.park != "armed" || rows.isEmpty { return rows }
          self.park = "parked"
          let renewed = Future<Void>()
          self.renewed = renewed
          // A renewal that never lands releases the read after 5 s, so the case fails, not hangs.
          await Future.race([renewed, Future.run { await sleep(ms: 5000) }]).value
          self.park = "off"
          return rows
        })
    }

    /// The scope of each row the slow store landed, or an inbox row itself, and how many journal
    /// appends began.
    var landed: [String] = []
    var journalSent = 0

    /// A store over `shared` whose journal appends take 50 ms, as on a remote database.
    func slow(_ shared: Store) -> Store {
      Store.from(
        append: { scope, expected, rows in
          if scope.hasPrefix("journal/") {
            self.journalSent += 1
            await sleep(ms: 50)
          }
          try await shared.append(scope, expected, rows)
          self.landed.append(scope.hasPrefix("inbox/") ? rows.first ?? "" : scope)
        },
        read: { scope, from, limit in try await shared.read(scope, from, limit) })
    }

    /// Records one voice event and wakes a waiter.
    func hear(_ event: String, _ value: JSON) {
      heard.append(.object([("event", .string(event)), ("value", value)]))
      onHeard()
    }

    /// The number of `event`s heard.
    func count(_ event: String) -> Int {
      heard.filter { $0["event"]?.string == event }.count
    }
    /// The workspace directories `root: "temp"` made, removed after the case.
    var temporaries: [String] = []
    let home: String = {
      let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("zeptos-differential-login-\(UUID().uuidString)").path
      try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
      return path
    }()

    /// The tool of a `never` plugin: a call that never settles and ignores its signal, as a host
    /// that crashed mid-call.
    func never() async -> Plugin.ToolResult {
      started += 1
      if started >= target { reached?.resolve(()) }
      await Future<Void>().value
      return "stopped"
    }

    /// The tool of a `hang` plugin.
    func hang(_ call: Plugin.ToolCall) async -> Plugin.ToolResult {
      started += 1
      if started >= target { reached?.resolve(()) }
      await call.signal.wait()
      return "stopped"
    }
  }

  /// The directory the mock records requests in.
  static let record = "/tmp/zeptos-differential-swift"

  /// Runs `entry` and returns what each operation did.
  @ZeptosActor static func run(_ entry: JSON) async throws -> JSON {
    let issuer = entry["issuer"]?.bool == true
    if entry["record"]?.bool == true {
      // A recording case reads its own requests, not an earlier case's.
      try? FileManager.default.removeItem(atPath: record)
      try FileManager.default.createDirectory(atPath: record, withIntermediateDirectories: true)
    }
    let mode = entry["mode"]?.string ?? (issuer ? "script" : "replay")
    let mock = try entry["fixture"]?.string.map {
      try Scenario.Mock(fixture: $0, mode: mode, record: record, issuer: issuer)
    }
    let baseUrl = mock?.url ?? "http://127.0.0.1:1"
    let shared = Store.memory()
    // The store the store operations write: memory, or SQLite in memory.
    let memory = try entry["store"]?.string == "sqlite" ? Store.sqlite(memoryDatabase()) : Store.memory()
    let slots = Slots()
    var outcomes: [JSON] = []
    for op in entry["ops"]?.array ?? [] {
      let at = op["client"]?.string ?? "a"
      do {
        outcomes.append(
          .object([("ok", try await perform(op, at, slots, baseUrl, shared, memory))]))
      } catch {
        let fields = error as? ZeptosError
        outcomes.append(
          .object([
            (
              "error",
              .object([
                ("message", .string(fields?.message ?? "\(error)")),
                ("name", .string(fields?.name ?? "Error")),
              ])
            )
          ]))
      }
    }
    for session in slots.sessions.values { await session.dispose() }
    mock?.close()
    try? FileManager.default.removeItem(atPath: slots.home)
    for dir in slots.temporaries { try? FileManager.default.removeItem(atPath: dir) }
    if let refuses = entry["refuses"]?.string {
      if !(mock?.refused ?? []).contains(where: { $0.contains(refuses) }) {
        throw BaseError("zeptos-mock did not refuse: \(refuses)")
      }
    }
    return .array(outcomes)
  }

  @ZeptosActor static func perform(
    _ op: JSON, _ at: String, _ slots: Slots, _ baseUrl: String, _ shared: Store, _ memory: Store
  ) async throws -> JSON {
    let key = op["session"]?.string ?? at
    func session() throws -> Session {
      guard let opened = slots.sessions[key] else { throw BaseError("no session \(key)") }
      return opened
    }
    switch op["op"]?.string ?? "" {
    case "client":
      let specs = op["plugins"]?.array ?? []
      let providers =
        op["provider"].map { made($0, baseUrl, slots) }
        ?? op["providers"]?.array.map { _ in [Provider]() }
        ?? [anthropic(.init(apiKey: "test-key", baseUrl: baseUrl))]
        + (op["openai"]?.bool == true
          ? [openai(.init(apiKey: "sk-test", baseUrl: "\(baseUrl)/v1"))] : [])
      let servers = (op["mcp"]?["servers"]?.array ?? []).map { server in
        Mcp.Server(
          command: server["command"]?.string, name: server["name"]?.string ?? "",
          url: server["url"]?.string)
      }
      var plugins: [Plugin] = specs.map { plugin($0, slots) }
      if op["root"]?.string == "temp" {
        let dir = FileManager.default.temporaryDirectory
          .appendingPathComponent("zeptos-differential-ws-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        slots.temporaries.append(dir)
        plugins.append(try Zeptos.workspace(.init(root: HandServers.resolved(dir))))
      }
      if op["mcp"] != nil { plugins.append(mcp(.init(servers: servers))) }
      if let spec = op["voice"] {
        plugins.append(
          voice(
            .init(
              instructions: spec["instructions"]?.string,
              provider: voiceProvider(spec["provider"], baseUrl))))
      }
      if let spec = op["stream"] { plugins.append(stream(.init(toolInput: spec["toolInput"]?.bool))) }
      if let spec = op["weather"] { plugins.append(weather(spec, slots)) }
      let deadlines = op["deadlines"].map { d in
        Client.Deadlines(
          attemptMs: d["attemptMs"]?.number, firstByteMs: d["firstByteMs"]?.number,
          permitMs: d["permitMs"]?.number, stallMs: d["stallMs"]?.number,
          toolMs: d["toolMs"]?.number)
      }
      var permit: (@ZeptosActor @Sendable (Plugin.ToolCall) async throws -> String?)? = nil
      if op["permit"]?.string == "record" {
        permit = { @ZeptosActor @Sendable call in
          slots.log.append("permit \(call.name)")
          return nil
        }
      }
      if op["permit"]?.string == "hang" {
        permit = { @ZeptosActor @Sendable call in
          slots.signals.append(call.signal)
          await call.signal.wait()
          return nil
        }
      }
      let options = Client.CreateOptions(
        compaction: op["compaction"].map { .init(windowTokens: $0["windowTokens"]?.int) },
        deadlines: deadlines, defaults: op["defaults"]?.string == "none" ? [] : nil,
        parallelTools: op["parallelTools"]?.bool, permissionMode: op["permissionMode"]?.string,
        permit: permit, plugins: plugins, providers: providers,
        store: op["store"]?.string == "shared"
          ? shared : op["store"]?.string == "parked" ? slots.parked(shared)
          : op["store"]?.string == "slow" ? slots.slow(shared) : nil)
      let client =
        op["defaults"] == nil ? try Client.Lite.create(options) : try Client.create(options)
      slots.clients[op["as"]?.string ?? "a"] = client
      return "ok"
    case "session":
      let o = op["options"] ?? .object([])
      let options = Session.CreateOptions(
        compaction: o["compaction"].map { .init(windowTokens: $0["windowTokens"]?.int) },
        deadline: o["deadlineMs"]?.number.map { Date().addingTimeInterval($0 / 1000) },
        harness: o["harness"]?.string, id: o["id"]?.string, leaseMs: o["leaseMs"]?.int,
        maxDepth: o["maxDepth"]?.int, maxDrives: o["maxDrives"]?.int, model: o["model"]?.string,
        orchestration: o["orchestration"]?.string, policy: o["policy"], provider: o["provider"]?.string,
        relativeAddressing: o["relativeAddressing"]?.bool)
      slots.sessions[op["as"]?.string ?? at] = try await slots.clients[at]!.session.create(options)
      return "ok"
    case "on", "log", "onSend", "sent", "untilTool", "closed", "request", "requests", "signals",
      "status", "same", "waitClosing", "eventsClosing", "held", "onMessages", "settle", "tree",
      "relation", "relatives", "childList", "childClose", "childSend", "untilSignals":
      return try await sessionOp(op, try? session(), slots)
    case "send":
      return summary(
        try await session().send(
          .init(
            prompt: op["prompt"]?.string ?? "", requestId: op["requestId"]?.string,
            steer: op["steer"]?.bool)))
    case "wait":
      return summary(try await session().wait(requestId: op["requestId"]?.string ?? ""))
    case "get":
      return summary(try session().get(requestId: op["requestId"]?.string ?? ""))
    case "events":
      var seen: [JSON] = []
      for try await event in try session().events(
        .init(after: op["after"]?.int, requestId: op["requestId"]?.string ?? ""))
      {
        seen.append(.string("\(event.seq):\(event.type)"))
      }
      return .array(seen)
    case "cancel":
      if let requestId = op["requestId"]?.string {
        return summary(try await session().cancel(requestId: requestId))
      }
      return .array(try await session().cancel().map(summary))
    case "replace":
      return .string(
        try await session().replace(
          .init(
            editId: op["editId"]?.string ?? "", prompt: op["prompt"]?.string ?? "",
            requestId: op["requestId"]?.string ?? "")))
    case "move":
      return .string(
        try await session().move(
          .init(before: op["before"]?.string, requestId: op["requestId"]?.string ?? "")))
    case "steer":
      return .string(try await session().steer(requestId: op["requestId"]?.string ?? ""))
    case "compact":
      return .string(try await session().compact())
    case "settings":
      try await session().settings(.init(model: op["model"]?.string))
      return .null
    case "yield":
      try await session().yield()
      return .null
    case "dispose":
      let opened = try session()
      await opened.dispose()
      return .null
    case "disposeLanded":
      // Disposes once a journal append is in flight, and reports whether the lease's release
      // landed last, after every journal row.
      let opened = try session()
      let until = monotonicMs() + 2000
      while slots.journalSent == 0 && monotonicMs() < until { await sleep(ms: 5) }
      await opened.dispose()
      let ended = Int(Date().timeIntervalSince1970 * 1000)
      let release =
        slots.landed.firstIndex {
          (try? JSON.parse($0))?["until"]?.int.map { $0 <= ended } ?? false
        } ?? -1
      let journal = slots.landed.lastIndex(of: "journal/\(opened.id)") ?? -1
      return .object([
        ("journalBeforeRelease", .bool(journal < release)),
        ("releaseLast", .bool(release == slots.landed.count - 1)),
      ])
    case "sessions":
      return .array(slots.clients[at]!.sessions.keys.sorted().map { .string($0) })
    case "recorded":
      return try recorded(op, try session().id)
    case "listenerCount":
      return .number(Double(try listeners(try session())[op["event"]?.string ?? ""] ?? 0))
    case "eventsBreak":
      // Breaks out of the loop at the first event of type `at`.
      let opened = try session()
      let counts = { () throws -> JSON in
        let all = try listeners(opened)
        return .array(["events", "request", "status"].map { .number(Double(all[$0] ?? 0)) })
      }
      let before = try counts()
      for try await event in try opened.events(.init(requestId: op["requestId"]?.string ?? "")) {
        if event.type == op["at"]?.string { break }
      }
      // The stream lets its listeners go a hop after the loop ends, where TypeScript's generator
      // lets them go before it, so the counts get 1 s to return.
      let until = Date().addingTimeInterval(1)
      while try counts() != before && Date() < until {
        try await Task.sleep(nanoseconds: 1_000_000)
      }
      return .object([("after", try counts()), ("before", before)])
    case "takeover":
      // Another process writes its lease row at the end of the shared store's scope.
      let scope = op["scope"]?.string ?? ""
      let until = Int(Date().timeIntervalSince1970 * 1000) + 60_000
      let row = #"{"lease":"other","open":[],"until":\#(until)}"#
      while true {
        let length = try await shared.read(scope, 0, 1000).count
        do {
          try await shared.append(scope, length, [row])
          return .null
        } catch is Store.ConflictError {}
      }
    case "onChild":
      // Each event of child `child` whose type `types` names, with an assistant message's text.
      let id = op["id"]?.string ?? ""
      let child = op["child"]?.int
      let types = op["types"]?.array?.compactMap(\.string) ?? []
      try session().on(.child) { batch in
        guard batch.id == child else { return }
        for event in batch.events where types.contains(event.type) {
          if case let .assistantMessage(text) = event.payload {
            slots.log.append("\(id) C\(batch.id) \(event.type) \(text.text)")
          } else {
            slots.log.append("\(id) C\(batch.id) \(event.type)")
          }
        }
      }
      return "ok"
    case "waitRouted":
      // The routed request's id is random, so it reads as `<id>`.
      let routed = slots.routedIds[op["index"]?.int ?? 0]
      let waited = summary(try await session().wait(requestId: routed))
      guard case let .object(fields) = waited else { return waited }
      return .object(fields.map { $0.0 == "requestId" ? ($0.0, .string("<id>")) : $0 })
    case "bodyWith":
      // For the last recorded body that holds `includes`, whether it holds each of `contains`.
      let names = ((try? FileManager.default.contentsOfDirectory(atPath: record)) ?? [])
        .filter { $0.range(of: #"^req-\d+\.json$"#, options: .regularExpression) != nil }
        .sorted { Int($0.dropFirst(4).dropLast(5))! < Int($1.dropFirst(4).dropLast(5))! }
      let bodies = try names.map { name in
        let data = FileManager.default.contents(atPath: "\(record)/\(name)") ?? Data()
        return try JSON.parse([UInt8](data))["body"]?.string ?? ""
      }
      guard let body = bodies.last(where: { $0.contains(op["includes"]?.string ?? "") }) else {
        return .null
      }
      return .array((op["contains"]?.array ?? []).map { .bool(body.contains($0.string ?? "")) })
    case "storeAppend":
      try await memory.append(
        op["scope"]?.string ?? "", op["expected"]?.int ?? 0,
        op["rows"]?.array?.compactMap(\.string) ?? [])
      return .null
    case "storeRead":
      return .array(
        try await memory.read(op["scope"]?.string ?? "", op["from"]?.int ?? 0, op["limit"]?.int ?? 0)
          .map { .string($0) })
    case "sharedRows":
      // Waits, within 5 s, for the shared store's scope to hold `min` rows.
      let until = Date().addingTimeInterval(5)
      while try await shared.read(op["scope"]?.string ?? "", 0, 1000).count < op["min"]?.int ?? 0 {
        if Date() > until { return .bool(false) }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      return .bool(true)
    case "parkedPoll":
      // Sends from `sender` while the session's next inbox read is held, then runs the session's
      // own turns until a journal append renews the lease and releases the read.
      slots.park = "armed"
      let sender = slots.clients[op["sender"]?.string ?? "b"]!
      let answer = Future<String>.run {
        (try? await sender.inbox.send(
          .init(prompt: "ping", requestId: op["requestId"]?.string, sessionId: "s1"))) ?? "threw"
      }
      let until = Date().addingTimeInterval(5)
      while slots.park != "parked" {
        if Date() > until { return "never parked" }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      var turn = 0
      while slots.park == "parked" && turn < 1000 {
        _ = try await session().send(.init(prompt: "ping", requestId: "own\(turn)"))
        _ = try await session().wait(requestId: "own\(turn)")
        turn += 1
      }
      let stillParked = slots.park == "parked"
      // Releases a read the turns did not, so the answer and the session's dispose end.
      slots.renewed?.resolve(())
      return .object([
        ("answer", .string(await answer.value)), ("parked", .bool(stillParked)),
      ])
    case "inbox":
      return .string(
        try await slots.clients[at]!.inbox.send(
          .init(
            agent: op["agent"]?.int,
            prompt: op["prompt"]?.string ?? "", requestId: op["requestId"]?.string,
            sessionId: op["sessionId"]?.string ?? "")))
    case "provider":
      return try await describe(provider(op))
    case "planBody":
      let sent = Sent()
      let planned = openai(
        .init(
          plan: { OpenAI.Credentials(accessToken: "t", accountId: "a") },
          transport: Transport.from { request in
            sent.body = request.body
            return Transport.Response(status: 204)
          }))
      _ = try await planned.transport.request(
        Transport.Request(
          body: Array((op["body"]?.string ?? "").utf8), headers: Headers(), method: "POST",
          session: "s", signal: AbortController().signal, url: planned.baseUrl))
      return .string(sent.body.map { String(format: "%02x", $0) }.joined())
    case "toolsStarted":
      // Resolves once the hanging tool received the count, which the test's time limit bounds.
      let reached = Future<Void>()
      slots.target = op["count"]?.int ?? 0
      slots.reached = reached
      if slots.started >= slots.target { reached.resolve(()) }
      await reached.value
      return .number(Double(slots.started))
    case "toolCount":
      return .number(Double(slots.started))
    case "fromWire":
      return event(Event.fromWire(op["wire"] ?? .object([])))
    case "loginCreate", "loginWrite", "loginFile", "loginRead", "loginPlan", "loginSignOut",
      "loginSignIn", "loginPing", "loginPlanMany", "loginTokens":
      return try await loginOp(op, slots, baseUrl)
    case let name where name.hasPrefix("voice"):
      return try await voiceOp(op, at, slots, baseUrl)
    default:
      throw BaseError("unknown op")
    }
  }

  /// The plugin a `client` operation's spec describes.
  static func plugin(_ spec: JSON, _ slots: Slots) -> Plugin {
    let tools: [Plugin.Tool]? = spec["tools"]?.array?.compactMap(\.string).map {
      Plugin.Tool(description: $0, inputSchema: .object([("type", "object")]), name: $0)
    }
    var config: (@ZeptosActor @Sendable (Plugin.Context) async throws -> Plugin.Configuration)?
    let slot = spec["slot"]?.string
    let kind = spec["workspace"]?.string
    let files = spec["files"]?.entries.map { entries in
      Dictionary(uniqueKeysWithValues: entries.map { ($0.0, Array(($0.1.string ?? "").utf8)) })
    }
    if tools != nil || slot != nil || kind != nil || files != nil {
      config = { context in
        Plugin.Configuration(
          codeMode: slot == "codeMode",
          sandbox: slot == "sandbox" || files != nil ? Plugin.Sandbox(files: files) : nil,
          stream: slot == "stream" ? Plugin.Stream() : nil, tools: tools,
          workspace: kind == "sandbox" ? try await sandbox(context, slots) : kind.map { _ in hanging(slots) })
      }
    }
    var actions: (@ZeptosActor @Sendable (Plugin.ClientContext) -> any Sendable)?
    if spec["clientActions"]?.bool == true { actions = { _ in 0 } }
    let ops: Plugin.Ops = {
      if spec["noOp"]?.bool == true { return Plugin.Ops() }
      if spec["hang"]?.bool == true { return Plugin.Ops(tool: { _, call in await slots.hang(call) }) }
      if spec["never"]?.bool == true {
        return Plugin.Ops(tool: { _, _ in await slots.never() })
      }
      if let route = spec["route"]?.array?.compactMap(\.string) {
        return Plugin.Ops(tool: { _, _ in await routing(route, slots) })
      }
      return Plugin.Ops(tool: { _, _ in "ok" })
    }()
    return Plugin.from(
      id: spec["id"]?.string ?? "", config: config, ops: ops, clientActions: actions)
  }

  /// The real workspace in the system's temporary directory, which logs `sandbox ran NAME` for
  /// each call it forwards, so a case reads which workspace ran it.
  @ZeptosActor static func sandbox(_ context: Plugin.Context, _ slots: Slots) async throws
    -> Plugin.Workspace?
  {
    let root = HandServers.resolved(FileManager.default.temporaryDirectory.path)
    guard var real = try await Zeptos.workspace(.init(root: root)).config?(context).workspace
    else { return nil }
    let run = real.run
    real.run = { call in
      slots.log.append("sandbox ran \(call.name)")
      return try await run(call)
    }
    return real
  }

  /// A workspace whose calls never end, until their signal aborts.
  static func hanging(_ slots: Slots) -> Plugin.Workspace {
    Plugin.Workspace(
      environment: .init(
        isGit: false, osVersion: "", platform: "linux", shell: "bash", workdir: "/"),
      run: { call in
        slots.signals.append(call.signal)
        // The engine stops waiting at the deadline, and the call ends once it aborts.
        await call.signal.wait()
        return (true, "")
      })
  }

  /// The `weather` host tool, which answers `value`, throws, or records the call it received.
  static func weather(_ spec: JSON, _ slots: Slots) -> Plugin {
    let definition = Plugin.Tool(
      description: "Returns the weather in a city.", effect: "none",
      inputSchema: .object([
        ("properties", .object([("city", .object([("type", "string")]))])), ("type", "object"),
      ]), name: "weather")
    return tools(
      .init(
        call: { call in
          if let ms = spec["delayMs"]?.number { await sleep(ms: ms) }
          if spec["record"]?.bool == true {
            slots.log.append(
              "call \(call.callId) \(call.requestId) \(call.sessionId) \(call.signal.aborted) "
                + call.input.text)
          }
          if let prompt = spec["steer"]?.string, let session = slots.sessions["a"] {
            // The prompt is steered into the request while the call runs.
            let steered = try await session.send(
              .init(prompt: prompt, requestId: "r2", steer: true))
            let answer = try await session.steer(requestId: "r2")
            slots.log.append("steer r2 \(steered.status.rawValue) \(answer)")
          }
          if let message = spec["throws"]?.string { throw BaseError(message) }
          // A string value is the result's text, as TypeScript returns a string as it is.
          if let text = spec["value"]?.string { return .text(text) }
          if let value = spec["value"] { return .json(value) }
          return "Sunny, 21 °C"
        }, definitions: [definition]))
  }

  /// An event as an `on` listener logs it: its type and the fields a case compares.
  static func heard(_ event: Event, live: Bool) -> String {
    let prefix = live ? "live " : ""
    switch event.payload {
    case let .modelAttemptRetrying(r): return "\(prefix)\(event.type) \(r.errorClass): \(r.error)"
    case let .runYielded(index): return "\(prefix)\(event.type) \(index)"
    case let .modelCompactionStarted(tokens, after, limit):
      return "\(prefix)\(event.type) \(tokens) \(after) \(limit)"
    case let .assistantDelta(t), let .assistantMessage(t): return "\(prefix)\(event.type) \(t.text)"
    case let .toolInputDelta(_, _, text, _): return "\(prefix)\(event.type) \(text)"
    default: return "\(prefix)\(event.type) \(event.requestId)"
    }
  }

  /// The value at `path` in `value`, where a negative index counts from the end of an array.
  static func pick(_ value: JSON, _ path: [JSON]) -> JSON {
    var at = value
    for step in path {
      if let index = step.int, let items = at.array {
        let i = index < 0 ? items.count + index : index
        guard items.indices.contains(i) else { return .null }
        at = items[i]
      } else if let key = step.string, let next = at[key] {
        at = next
      } else {
        return .null
      }
    }
    return at
  }

  /// The operations on listeners, recorded requests, and sessions that end while waited on.
  /// A tree node as the TypeScript runner writes it, without `parentId` at the root.
  static func node(_ node: Tree.Node) -> JSON {
    .object([
      ("depth", .number(Double(node.depth))), ("harness", .string(node.harness)),
      ("id", .number(Double(node.id))), ("mode", .string(node.mode.rawValue)),
      ("model", .string(node.model)),
      ("parentId", node.parentId.map { .number(Double($0)) }),
      ("prompt", .string(node.prompt)), ("provider", .string(node.provider)),
      ("status", .string(node.status)),
    ])
  }

  @ZeptosActor static func sessionOp(_ op: JSON, _ opened: Session?, _ slots: Slots) async throws
    -> JSON
  {
    func session() throws -> Session {
      guard let opened else { throw BaseError("no session") }
      return opened
    }
    func failure(_ error: Error) -> JSON {
      let fields = error as? ZeptosError
      return .object([
        ("message", .string(fields?.message ?? "\(error)")),
        ("name", .string(fields?.name ?? "Error")),
      ])
    }
    switch op["op"]?.string ?? "" {
    case "on": return try listen(op, try session(), slots)
    case "log":
      // `last` reads only the newest entry, as a test that reads `messages.at(-1)` does.
      let entries = op["last"]?.bool == true ? Array(slots.log.suffix(1)) : slots.log
      return .array(entries.map { .string($0) })
    case "onMessages":
      // Each request that ended with a message, as the tree tests read the root's answers.
      let id = op["id"]?.string ?? ""
      try session().on(.request) { request in
        if let message = request.result?.ok?.message { slots.log.append("\(id) \(message)") }
      }
      return "ok"
    case "settle":
      try await session().settle()
      return .null
    case "tree":
      return .array(try session().tree().nodes.map(node))
    case "relation":
      let relation = try session().tree().relation(
        from: op["from"]?.int ?? 0, to: op["to"]?.int ?? 0)
      return relation.map {
        .object([("down", .number(Double($0.down))), ("up", .number(Double($0.up)))])
      } ?? .null
    case "relatives":
      let ids = try session().tree().relatives(
        down: op["down"]?.int ?? 0, of: op["of"]?.int ?? 0, up: op["up"]?.int ?? 0)
      return .array(ids.map { .number(Double($0)) })
    case "childList":
      return .array(try session().child.list(depth: op["depth"]?.int).map(node))
    case "childClose":
      try session().child.close(id: op["id"]?.int ?? 0)
      return .null
    case "childSend":
      _ = try await session().child.send(id: op["id"]?.int ?? 0, prompt: op["prompt"]?.string ?? "")
      return .null
    case "onSend":
      // Sends from an `events` listener once the request it names ended.
      let opened = try session()
      let after = op["after"]?.string
      let prompt = op["prompt"]?.string ?? ""
      let requestId = op["requestId"]?.string
      opened.on(.events) { [weak opened] events in
        for event in events {
          guard case .runCompleted = event.payload, event.requestId == after, let opened
          else { continue }
          let sending = Future<Result2<Session.Request>>()
          slots.sent.append(sending)
          Task { @ZeptosActor in
            do {
              let request = try await opened.send(.init(prompt: prompt, requestId: requestId))
              sending.resolve(.success(request))
            } catch { sending.resolve(.failure(error)) }
          }
        }
      }
      return "ok"
    case "sent":
      let request = try await slots.sent[0].value.get()
      return summary(try await session().wait(requestId: request.requestId))
    case "untilTool":
      for try await event in try session().events(.init(requestId: op["requestId"]?.string ?? "")) {
        if case let .toolCall(_, _, _, tool) = event.payload { return .string(tool) }
      }
      return .null
    case "closed":
      let opened = try session()
      if opened.status != .closed {
        let closed = Future<Void>()
        opened.on(.status) { status in if status == .closed { closed.resolve(()) } }
        await closed.value
      }
      return .string(opened.status.rawValue)
    case "request":
      let path = "\(record)/req-\(op["index"]?.int ?? 0).json"
      guard let data = FileManager.default.contents(atPath: path) else {
        throw BaseError("no request at \(path)")
      }
      let body = try JSON.parse(try JSON.parse([UInt8](data))["body"]?.string ?? "null")
      let picked = pick(body, op["pick"]?.array ?? [])
      if let each = op["each"]?.array, let items = picked.array {
        return .array(items.map { pick($0, each) })
      }
      if let find = op["find"]?.string, let items = picked.array {
        return items.first { $0["type"]?.string == find }?["content"] ?? .null
      }
      if let contains = op["contains"]?.string {
        return .bool((picked.string ?? picked.text).contains(contains))
      }
      return picked
    case "requests":
      let names = (try? FileManager.default.contentsOfDirectory(atPath: record)) ?? []
      let pattern = #"^req-\d+\.json$"#
      let recorded = names.filter { $0.range(of: pattern, options: .regularExpression) != nil }
      return .number(Double(recorded.count))
    case "signals": return .array(slots.signals.map { .bool($0.aborted) })
    case "untilSignals":
      // Until that many hanging calls arrived, such as a cell's nested call.
      while slots.signals.count < op["count"]?.int ?? 0 {
        let next = Future<Void>()
        slots.signalled = next
        await next.value
      }
      return .number(Double(slots.signals.count))
    case "status": return .string(try session().status.rawValue)
    case "same": return .bool(try session() === slots.sessions[op["other"]?.string ?? ""])
    case "waitClosing":
      let opened = try session()
      let requestId = op["requestId"]?.string ?? ""
      let waiting = Task { @ZeptosActor () -> JSON in
        do {
          return summary(try await opened.wait(requestId: requestId))
        } catch { return .object([("error", failure(error))]) }
      }
      await Task.yield()
      await opened.dispose()
      return await waiting.value
    case "eventsClosing":
      // Disposes the session once the loop reads its first event.
      let opened = try session()
      var seen = 0
      do {
        for try await _ in try opened.events(.init(requestId: op["requestId"]?.string ?? "")) {
          seen += 1
          if seen == 1 { await opened.dispose() }
        }
        return .object([("seen", .bool(seen > 0))])
      } catch {
        return .object([("error", failure(error)), ("seen", .bool(seen > 0))])
      }
    case "held":
      // The second session's call waits for the hold the first one's 429 set.
      let first = try session()
      let second = slots.sessions[op["other"]?.string ?? ""]!
      let prompt = op["prompt"]?.string ?? ""
      let throttled = Future<Double>()
      first.on(.events) { events in
        for event in events {
          if case .modelAttemptRetrying = event.payload { throttled.resolve(monotonicMs()) }
        }
      }
      let request = try await first.send(.init(prompt: prompt))
      let at = await throttled.value
      let next = try await second.send(.init(prompt: prompt))
      let other = try await second.wait(requestId: next.requestId)
      let held = monotonicMs() - at >= (op["ms"]?.number ?? 0)
      let finished = try await first.wait(requestId: request.requestId)
      return .object([
        ("first", .string(finished.status.rawValue)), ("held", .bool(held)),
        ("second", .string(other.status.rawValue)),
      ])
    default: throw BaseError("unknown op")
    }
  }

  /// Adds the listener an `on` operation describes, which logs what it hears.
  @ZeptosActor static func listen(_ op: JSON, _ session: Session, _ slots: Slots) throws -> JSON {
    let id = op["id"]?.string ?? ""
    let types = op["types"]?.array?.compactMap(\.string)
    let once = op["once"]?.bool == true
    let throwing = op["throws"]?.string
    let events = { (events: [Event], live: Bool) throws in
      let matching = events.filter { types?.contains($0.type) ?? true }
      for event in matching { slots.log.append("\(id) \(heard(event, live: live))") }
      // Throws on the first batch it hears, then listens quietly.
      if let throwing, !matching.isEmpty, !slots.thrown.contains(id) {
        slots.thrown.insert(id)
        throw BaseError(throwing)
      }
    }
    func add<Value>(
      _ key: EventKey<Session.EventMap, Value>,
      _ body: @escaping @ZeptosActor (Value) throws -> Void
    ) {
      if once { session.once(key, body) } else { session.on(key, body) }
    }
    switch op["event"]?.string ?? "" {
    case "events": add(.events) { try events($0, false) }
    case "live": add(.live) { try events($0, true) }
    case "request":
      add(.request) { slots.log.append("\(id) \($0.requestId) \($0.status.rawValue)") }
    case "status": add(.status) { slots.log.append("\(id) status \($0.rawValue)") }
    case "error":
      add(.error) { value in
        let message = (value.error as? ZeptosError)?.message ?? "\(value.error)"
        slots.log.append("\(id) error \(value.event ?? "undefined"): \(message)")
      }
    default: throw BaseError("unknown event")
    }
    return "ok"
  }

  /// The listener counts of `session`'s `events`, `request`, and `status` events.
  @ZeptosActor static func listeners(_ session: Session) throws -> [String: Int] {
    [
      "events": session.listenerCount(.events), "request": session.listenerCount(.request),
      "status": session.listenerCount(.status),
    ]
  }

  /// A SQLite database in memory.
  static func memoryDatabase() throws -> OpaquePointer {
    var database: OpaquePointer?
    guard sqlite3_open(":memory:", &database) == SQLITE_OK, let database else {
      throw BaseError("sqlite3_open failed")
    }
    return database
  }

  @ZeptosActor final class Sent { var body: [UInt8] = [] }

  /// The provider an operation names.
  static func provider(_ op: JSON) -> Provider {
    let apiKey = op["apiKey"]?.string.map { Credential.value($0) }
    let plan = op["plan"]?.string
    switch op["provider"]?.string {
    case "anthropic":
      return anthropic(.init(apiKey: apiKey, plan: plan.map { token in { @Sendable in token } }))
    case "openai":
      return openai(
        .init(
          apiKey: apiKey,
          plan: plan.map { token in { @Sendable in OpenAI.Credentials(accessToken: token, accountId: "acct") } }))
    case "openaiCompatible":
      return openaiCompatible(
        .init(apiKey: apiKey, baseUrl: op["baseUrl"]?.string ?? "", id: op["id"]?.string))
    default:
      return ollama()
    }
  }

  /// A provider's base URL, id, plan flag, and the headers it adds to a request.
  @ZeptosActor static func describe(_ entry: Provider) async throws -> JSON {
    let request = Transport.Request(
      body: [], headers: Headers(), method: "POST", session: "s", signal: AbortController().signal,
      url: entry.baseUrl)
    var headers = Headers()
    for (name, value) in try await entry.headers?(request) ?? [] { headers.set(name, value) }
    return .object([
      ("baseUrl", .string(entry.baseUrl)),
      ("headers", .object(headers.map { ($0.0, .string($0.1)) }.sorted { $0.0 < $1.0 })),
      ("id", .string(entry.id)), ("plan", .bool(entry.plan)),
    ])
  }
}

/// The differential corpus on the Swift binding, against the TypeScript package's results.
@Suite(.serialized) struct DifferentialRuns {
  @Test(.timeLimit(.minutes(1)), arguments: Differential.cases.compactMap { $0["name"]?.string })
  func returnsWhatTheReferenceRecords(_ name: String) async throws {
    let entry = Differential.cases.first { $0["name"]?.string == name } ?? .null
    let actual = Differential.sorted(try await Differential.run(entry))
    let expected = Differential.golden[name] ?? .null
    #expect(actual.text(indent: 1) == expected.text(indent: 1))
  }
}

extension Differential {
  /// The login operations, as the reference runs them on `Login`.
  @ZeptosActor static func loginOp(_ op: JSON, _ slots: Slots, _ baseUrl: String) async throws
    -> JSON
  {
    let file = { (login: Login) in "\(slots.home)/\(login.issuer.rawValue).json" }
    switch op["op"]?.string ?? "" {
    case "loginCreate":
      slots.login = Login.create(
        .init(
          authorizeUrl: "\(baseUrl)/oauth/authorize", home: slots.home,
          issuer: Login.Issuer(rawValue: op["issuer"]?.string ?? "") ?? .claude,
          tokenUrl: op["tokenUrl"]?.string ?? "\(baseUrl)/v1/oauth/token"))
      return "ok"
    case "loginWrite":
      try (op["text"]?.string ?? "").write(
        toFile: file(slots.login!), atomically: false, encoding: .utf8)
      return .null
    case "loginFile":
      // The deadline depends on the clock, so it reads as 0.
      let path = file(slots.login!)
      let text = try String(contentsOfFile: path, encoding: .utf8)
      let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
        as? Int) ?? 0
      let fixed = text.replacingOccurrences(
        of: #""expires_at_ms":\d+"#, with: #""expires_at_ms":0"#, options: .regularExpression)
      // Whether the deadline lies about an hour ahead, as a fresh sign-in sets it.
      let expires = text.range(of: #"(?<="expires_at_ms":)\d+"#, options: .regularExpression)
        .flatMap { Double(text[$0]) } ?? 0
      let now = Date().timeIntervalSince1970 * 1000
      return .object([
        ("expiresInHour", .bool(expires - now > 3_590_000)), ("mode", .number(Double(mode))),
        ("text", .string(fixed)),
      ])
    case "loginRead":
      guard let saved = try slots.login!.read() else { return .null }
      return .object([
        ("accessToken", .string(saved.accessToken)),
        ("accountId", saved.accountId.map { .string($0) } ?? .null),
      ])
    case "loginPlan":
      let login = slots.login!
      if login.issuer == .claude { return .string(try await login.plan()) }
      let credentials = try await login.credentials()
      return .object([
        ("accessToken", .string(credentials.accessToken)),
        ("accountId", .string(credentials.accountId)),
      ])
    case "loginSignOut":
      return .bool(try await slots.login!.signOut())
    case "loginSignIn":
      let via = op["via"]?.string ?? "redirect"
      final class Seen: @unchecked Sendable { var authorization = "", page = "", pasted = "" }
      let seen = Seen()
      if via == "bad-code" { seen.pasted = "x#y" }
      let code: @ZeptosActor @Sendable () async throws -> String = { seen.pasted }
      try await slots.login!.signIn(
        .init(
          code: via == "code" || via == "bad-code" ? code : nil,
          open: { url in
            seen.authorization = url
            if via == "bad-code" { return }
            // Follows the authorization URL to the issuer's 302, whose location carries the code.
            let redirect = try await get(url).location
            if via == "code" {
              let query = URLComponents(string: redirect)?.queryItems ?? []
              let code = query.first { $0.name == "code" }?.value ?? ""
              let state = query.first { $0.name == "state" }?.value ?? ""
              seen.pasted = "\(code)#\(state)"
            } else {
              let target =
                via == "forged"
                ? redirect.replacingOccurrences(
                  of: "state=[^&]*", with: "state=forged", options: .regularExpression)
                : redirect
              seen.page = try await get(target).body
            }
          }))
      guard op["report"]?.bool == true else { return .null }
      return .object([
        ("page", .string(seen.page)),
        (
          "url",
          .string(
            unrandom(seen.authorization).replacingOccurrences(of: baseUrl, with: "{mock}"))
        ),
      ])
    case "loginPlanMany":
      // That many logins on one home plan at once.
      let issuer = slots.login!.issuer
      let tokenUrl = op["tokenUrl"]?.string ?? "\(baseUrl)/v1/oauth/token"
      let many = (0..<(op["count"]?.int ?? 0)).map { _ in
        Login.create(.init(home: slots.home, issuer: issuer, tokenUrl: tokenUrl))
      }
      var plans = [String](repeating: "", count: many.count)
      try await withThrowingTaskGroup(of: (Int, String).self) { group in
        for (index, each) in many.enumerated() {
          group.addTask { @ZeptosActor @Sendable in (index, try await each.plan()) }
        }
        for try await (index, plan) in group { plans[index] = plan }
      }
      return .array(plans.map { .string($0) })
    case "loginTokens":
      // The token requests the issuer received, in order: each one's body.
      let names = ((try? FileManager.default.contentsOfDirectory(atPath: record)) ?? [])
        .filter { $0.range(of: #"^req-\d+\.json$"#, options: .regularExpression) != nil }
        .sorted { Int($0.dropFirst(4).dropLast(5))! < Int($1.dropFirst(4).dropLast(5))! }
      let bodies = try names.map { name in
        let data = FileManager.default.contents(atPath: "\(record)/\(name)") ?? Data()
        return try JSON.parse([UInt8](data))["body"]?.string ?? ""
      }
      return .array(
        bodies.filter { $0.range(of: #"grant_type|"token""#, options: .regularExpression) != nil }
          .map { .string(unrandom($0)) })
    case "loginPing":
      let login = slots.login!
      let codex = op["provider"]?.string == "openai"
      let provider =
        codex
        ? openai(
          .init(
            baseUrl: "\(baseUrl)/backend-api/codex", plan: { try await login.credentials() }))
        : anthropic(.init(baseUrl: baseUrl, plan: { try await login.plan() }))
      let client = try Client.Lite.create(.init(providers: [provider]))
      let session = try await client.session.create(
        codex ? .init(harness: "codex", model: "gpt-6.1-sol") : .init(orchestration: "direct"))
      let request = try await session.send(.init(prompt: "ping"))
      let finished = try await session.wait(requestId: request.requestId)
      await client.dispose()
      return finished.result?.ok.map { .string($0.message) } ?? .null
    default:
      throw BaseError("unknown op")
    }
  }

  /// `text` with its random 43-character values and the callback port written as placeholders.
  static func unrandom(_ text: String) -> String {
    text.replacingOccurrences(of: #"[\w-]{43}"#, with: "<random>", options: .regularExpression)
      .replacingOccurrences(
        of: #"localhost(%3A|:)\d+"#, with: "localhost$1<port>", options: .regularExpression)
  }

  /// A GET whose redirect is not followed: its `location` and body.
  @ZeptosActor static func get(_ url: String) async throws -> (location: String, body: String) {
    let response = try await HTTP.send(
      Transport.Request(
        body: [], headers: Headers(), method: "GET", session: "",
        signal: AbortController().signal, url: url))
    var bytes: [UInt8] = []
    while let chunk = try await response.body?.read() { bytes += chunk }
    return (response.headers.get("location") ?? "", String(decoding: bytes, as: UTF8.self))
  }
}

extension Differential {
  /// Headers each transport adds on its own: `std.http`'s, `fetch`'s, and URLSession's.
  static let transportHeaders: Set<String> = [
    "accept-encoding", "accept-language", "connection", "content-length", "host",
    "sec-fetch-mode", "user-agent",
  ]

  /// The providers a `provider` spec describes, with a key from a function when it names
  /// `apiKey`, and a transport over `http()` that logs each request's URL and `header`.
  @ZeptosActor static func made(_ spec: JSON, _ baseUrl: String, _ slots: Slots) -> [Provider] {
    let inner = http()
    let transport = spec["header"]?.string.map { name in
      Transport.from { request in
        let value = request.headers.get(name) ?? "null"
        slots.log.append("sent \(request.url.replacingOccurrences(of: baseUrl, with: "{mock}")) \(value)")
        return try await inner.request(request)
      }
    }
    let apiKey = spec["apiKey"]?.string.map { key in Credential.function { key } }
    let plan = spec["plan"]?.bool == true
    switch spec["id"]?.string ?? "" {
    case "gateway":
      return [
        ollama(),
        Provider.from(
          baseUrl: "\(baseUrl)/v1", id: "gateway", transport: transport ?? inner,
          headers: { _ in [("authorization", "Bearer gateway-token")] }),
      ]
    case "openaiCompatible":
      return [
        openaiCompatible(
          .init(apiKey: apiKey, baseUrl: "\(baseUrl)/v1", id: "local", transport: transport))
      ]
    case "openai":
      return [
        plan
          ? openai(
            .init(
              baseUrl: "\(baseUrl)/backend-api/codex",
              plan: { OpenAI.Credentials(accessToken: "access-1", accountId: "acct-1") },
              transport: transport))
          : openai(.init(apiKey: apiKey, baseUrl: baseUrl, transport: transport))
      ]
    default:
      return [
        plan
          ? anthropic(.init(baseUrl: baseUrl, plan: { "access-1" }, transport: transport))
          : anthropic(.init(apiKey: apiKey, baseUrl: baseUrl, transport: transport))
      ]
    }
  }

  /// A recorded request's path and headers, without the transport's own and Claude's
  /// `x-stainless-*` runtime facts, and its body when `body` is set, with the session, the device
  /// id derived from it, `cch`, and the prompt's machine facts named.
  static func recorded(_ op: JSON, _ id: String) throws -> JSON {
    let path = "\(record)/req-\(op["index"]?.int ?? 0).json"
    guard let data = FileManager.default.contents(atPath: path) else {
      throw BaseError("no request at \(path)")
    }
    let entry = try JSON.parse([UInt8](data))
    let sent = entry["headers"]?.entries ?? []
    let ids = [id, entry["headers"]?["x-claude-code-session-id"]?.string].compactMap { $0 }
    func named(_ text: String) -> String {
      ids.reduce(text) { $0.replacingOccurrences(of: $1, with: "<session>") }
    }
    let headers: [(String, JSON?)] = sent.filter {
      !transportHeaders.contains($0.0) && !$0.0.hasPrefix("x-stainless-")
    }.map { ($0.0, .string(named($0.1.string ?? ""))) }
    let head: [(String, JSON?)] = [("headers", .object(headers)), ("path", entry["path"])]
    guard op["body"]?.bool == true else { return .object(head) }
    func device(_ id: String) -> String {
      SHA256.hash(data: Data("omp-claude-device-id-v1:\(id)".utf8))
        .map { String(format: "%02x", $0) }.joined()
    }
    var body = ids.reduce(named(entry["body"]?.string ?? "")) {
      $0.replacingOccurrences(of: device($1), with: "<device>")
    }
    for (pattern, with) in [
      (#"cch=[0-9a-f]{5};"#, "cch=<cch>;"), (#"\d{4}-\d{2}-\d{2}"#, "<date>"),
      (#"Platform: \w+"#, "Platform: <platform>"), (#"Shell: \w+"#, "Shell: <shell>"),
      (#"<shell>[^<]*</shell>"#, "<shell><shell></shell>"),
      (#"<timezone>[^<]*</timezone>"#, "<timezone><timezone></timezone>"),
    ] {
      body = body.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
    }
    return .object(head + [("body", .string(body))])
  }

  /// A voice provider as a case writes it, where `{mock}` in its base URL names the mock's origin.
  static func voiceProvider(_ spec: JSON?, _ origin: String) -> Voice.Provider? {
    guard let spec else { return nil }
    let apiKey = spec["apiKey"]?.string.map { Credential.value($0) }
    let baseUrl = spec["baseUrl"]?.string?.replacingOccurrences(of: "{mock}", with: origin)
    let model = spec["model"]?.string
    if spec["id"]?.string == "gemini" {
      return gemini(.init(apiKey: apiKey, baseUrl: baseUrl, model: model))
    }
    return gptLive(.init(apiKey: apiKey, baseUrl: baseUrl, model: model))
  }

  /// The tool of a `route` plugin: the user speaks while it runs, so the words steer into the
  /// running request.
  @ZeptosActor static func routing(_ events: [String], _ slots: Slots) async -> Plugin.ToolResult {
    let before = slots.count("routed")
    let routed = Future<Void>()
    slots.onHeard = { if slots.count("routed") > before { routed.resolve(()) } }
    for event in events { slots.voices["a"]?.receive(event) }
    await routed.value
    slots.onHeard = {}
    return "Sunny, 21C"
  }

  /// An outcome in the reference's shape.
  static func outcome(_ outcome: Voice.Outcome) -> JSON {
    .object([
      ("answered", outcome.answered.map { .string($0) }),
      ("failed", outcome.failed.map { .string($0) }),
    ])
  }

  /// The voice operations, as the reference runs them on `Voice`.
  @ZeptosActor static func voiceOp(_ op: JSON, _ at: String, _ slots: Slots, _ baseUrl: String)
    async throws -> JSON
  {
    func voice() throws -> Voice {
      guard let opened = slots.voices[at] else { throw BaseError("no voice \(at)") }
      return opened
    }
    switch op["op"]?.string ?? "" {
    case "voiceCreate":
      guard let session = slots.sessions[at],
        let actions = session.actions("voice", as: VoicePlugin.Actions.self)
      else { throw BaseError("no voice plugin") }
      let options = op["options"] ?? .object([])
      let created = try await actions.create(
        .init(
          instructions: options["instructions"]?.string,
          provider: voiceProvider(options["provider"], baseUrl), voice: options["voice"]?.string))
      created.on(.delegated) { event in
        slots.hear(
          "delegated",
          .object([("id", .string(event.id)), ("prompt", event.prompt.map { .string($0) })]))
      }
      created.on(.ended) { slots.hear("ended", .object([("reason", .string($0.reason))])) }
      created.on(.liveError) { event in
        slots.hear(
          "liveError",
          .object([
            ("code", event.code.map { .string($0) } ?? .null), ("message", .string(event.message)),
          ]))
      }
      created.on(.routed) { event in
        if let id = event.requestId { slots.routedIds.append(id) }
        // A routed request's id is random, so it reads as `<id>`.
        slots.hear(
          "routed",
          .object([
            ("failed", event.failed.map { .string($0) }), ("id", .string(event.id)),
            ("prompt", .string(event.prompt)), ("requestId", event.requestId.map { _ in "<id>" }),
          ]))
      }
      created.on(.send) { slots.hear("send", .string($0)) }
      created.on(.settled) { event in
        slots.hear(
          "settled",
          .object([
            ("ids", .array(event.ids.map { .string($0) })), ("outcome", outcome(event.outcome)),
          ]))
      }
      created.on(.unexpected) { slots.hear("unexpected", .string($0)) }
      slots.voices[at] = created
      return "ok"
    case "voiceConfig":
      return try voice().config
    case "voiceProvider":
      let provider = try voice().provider
      return .object([
        ("id", .string(provider.id)), ("model", provider.model.map { .string($0) }),
        ("provider", provider.provider.map { .string($0.id) }),
      ])
    case "voiceReceive":
      try voice().receive(op["event"]?.string ?? "")
      return .null
    case "voiceDisconnected":
      try voice().disconnected(reason: op["reason"]?.string ?? "")
      return .null
    case "voiceClose":
      let opened = try voice()
      // The close's input queues before the event that answers it.
      let closed = opened.closing()
      if let then = op["then"]?.string { opened.receive(then) }
      return .object([("reason", .string(await closed.value.reason))])
    case "voiceWait":
      return outcome(try await voice().wait(id: op["id"]?.string ?? ""))
    case "voiceStatus":
      return .string(try voice().status.rawValue)
    case "voiceUntil":
      // Resolves once the voices emitted `count` of `event`, which the test's time limit bounds.
      let event = op["event"]?.string ?? ""
      let count = op["count"]?.int ?? 0
      let reached = Future<Void>()
      slots.onHeard = { if slots.count(event) >= count { reached.resolve(()) } }
      slots.onHeard()
      await reached.value
      slots.onHeard = {}
      return .number(Double(slots.count(event)))
    case "voiceLog":
      return .array(slots.heard)
    case "voiceConnect":
      let connected = try await voice().connect(sdp: op["sdp"]?.string)
      let host = URLComponents(string: baseUrl).map { "\($0.host ?? ""):\($0.port ?? 0)" } ?? ""
      let text = JSON.object([
        ("sdp", connected.sdp.map { .string($0) }), ("setup", connected.setup.map { .string($0) }),
        ("token", connected.token.map { .string($0) }), ("url", connected.url.map { .string($0) }),
      ]).text
      return try JSON.parse(text.replacingOccurrences(of: host, with: "<host>"))
    case "voiceRequest":
      let path = "\(record)/req-\(op["index"]?.int ?? 0).json"
      guard let data = FileManager.default.contents(atPath: path) else {
        throw BaseError("no request at \(path)")
      }
      let entry = try JSON.parse([UInt8](data))
      return .object([
        ("authorization", entry["headers"]?["authorization"]),
        ("body", try JSON.parse(entry["body"]?.string ?? "null")),
        ("x-goog-api-key", entry["headers"]?["x-goog-api-key"]),
      ])
    default:
      throw BaseError("unknown op")
    }
  }
}
