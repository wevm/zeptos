import Foundation
import enum Zembed.Images

@testable import Zeptos

/// Runs the scenarios of `tests/scenarios/scenarios.json` through the Swift binding, as
/// `zig build scenarios` runs them through the Zig SDK and `bindings/ts/test/Scenario.ts` through
/// the wasm engine, and writes each one's transcript in the same shape, so all three bindings
/// check against the same goldens in `tests/scenarios/golden`. The transcript and its
/// normalizations are described in `tests/scenarios/scenarios.zig`. A transcript that differs
/// from its golden is written to `/tmp/zeptos-scenarios/swift/<name>.json`.
enum Scenario {
  /// The repository root, four directories above this file.
  static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()

  /// Every scenario, parsed.
  static let all: [JSON] = {
    let url = root.appendingPathComponent("tests/scenarios/scenarios.json")
    let data = (try? Data(contentsOf: url)) ?? Data()
    return (try? JSON.parse([UInt8](data)))?.array ?? []
  }()

  /// The names of every scenario but those with a Zembed `sandbox`, since Zembed has no Swift
  /// surface for the Swift binding to pass one through.
  static let names: [String] = all.filter { $0["sandbox"] == nil }.compactMap { $0["name"]?.string }

  /// The scenario named `name`.
  static func named(_ name: String) -> JSON {
    all.first { $0["name"]?.string == name } ?? .null
  }

  /// The provider every runner defines for the `defined-*` scenarios, with one model on each
  /// protocol and Messages at a path of its own. Its `gemini-helium` has the id of a model of
  /// `google`.
  static let acme = Provider.define(
    .init(
      id: "acme", baseUrl: "https://api.acme.example/v1",
      endpoints: [
        .anthropicMessages: "https://api.acme.example/anthropic",
        .geminiInteractions: "https://api.acme.example/v1beta",
        .openaiResponses: "https://api.acme.example/v1",
      ],
      models: [
        "acme-chat": .init(contextWindow: 200_000),
        "acme-claude": .init(wireProtocol: .anthropicMessages),
        "acme-claude-long": .init(contextWindow: 1_000_000, wireProtocol: .anthropicMessages),
        "acme-claude-small": .init(contextWindow: 100_000, wireProtocol: .anthropicMessages),
        "acme-gpt": .init(wireProtocol: .openaiResponses),
        "acme-long": .init(contextWindow: 1_000_000),
        "acme-priced": .init(price: "2/10/0.2>1000:4/15/0.4"),
        "gemini-helium": .init(wireProtocol: .geminiInteractions),
      ]))

  static let zeptos = root.appendingPathComponent("zig-out/bin/zeptos").path

  /// Read the address that `zeptos hand` bound, as the Zig scenario runner does.
  static func listen(_ process: Process, workdir: String) throws -> String {
    let stderr = Pipe()
    process.executableURL = URL(fileURLWithPath: zeptos)
    process.arguments = [
      "hand", "--listen", "127.0.0.1:0", "--name", "h1", "--token", "t", "-C", workdir,
    ]
    process.standardError = stderr
    try process.run()
    var line = Data()
    while line.count < 512 {
      let byte = stderr.fileHandleForReading.readData(ofLength: 1)
      if byte.isEmpty || byte.first == 10 { break }
      line.append(byte)
    }
    let words = String(decoding: line, as: UTF8.self).split(separator: " ")
    guard let address = words.first(where: { $0.hasPrefix("127.0.0.1:") }) else {
      throw BaseError("The hand did not listen.")
    }
    return "ws://\(address)"
  }

  /// The golden transcript of `name`, parsed.
  static func golden(_ name: String) throws -> JSON {
    let url = root.appendingPathComponent("tests/scenarios/golden/\(name).json")
    return try JSON.parse([UInt8](try Data(contentsOf: url)))
  }

  /// Writes a transcript that differs from its golden.
  static func write(_ name: String, _ transcript: JSON) {
    let dir = "/tmp/zeptos-scenarios/swift"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? (transcript.text(indent: 1) + "\n").write(
      toFile: "\(dir)/\(name).json", atomically: true, encoding: .utf8)
  }

  /// The first lines where a transcript differs from its golden, with the line before them.
  static func difference(_ actual: JSON, from golden: JSON) -> String {
    let got = actual.text(indent: 1).split(separator: "\n", omittingEmptySubsequences: false)
    let want = golden.text(indent: 1).split(separator: "\n", omittingEmptySubsequences: false)
    let first = zip(got, want).enumerated().first { $0.element.0 != $0.element.1 }?.offset
      ?? min(got.count, want.count)
    let shown = max(0, first - 1)..<(first + 4)
    let lines = { (sign: String, all: [Substring]) in
      shown.filter { $0 < all.count }.map { "\(sign) \($0 + 1): \(all[$0].prefix(400))" }
    }
    return (lines("-", want) + lines("+", got)).joined(separator: "\n")
  }

  /// A running `zeptos-mock`.
  final class Mock: @unchecked Sendable {
    let process = Process()
    let stdin = Pipe()
    let url: String
    private let lock = NSLock()
    private var refusedLines: [String] = []

    /// `zeptos-sim` is the same mock with its queue at `/zeptos-sim/queue`.
    init(fixture: String, mode: String, record: String?, issuer: Bool = false, zeptosSim: Bool = false)
      throws
    {
      let name = zeptosSim ? "zeptos-sim" : "zeptos-mock"
      let path =
        ProcessInfo.processInfo.environment[zeptosSim ? "ZEPTOS_SIM" : "ZEPTOS_MOCK"]
        ?? root.appendingPathComponent("zig-out/bin/\(name)").path
      process.executableURL = URL(fileURLWithPath: path)
      process.arguments = [
        mode, root.appendingPathComponent("tests/fixtures/\(fixture)").path,
      ] + (record.map { ["--record", $0] } ?? []) + (issuer ? ["--issuer"] : [])
      let stdout = Pipe()
      let stderr = Pipe()
      process.standardInput = stdin
      process.standardOutput = stdout
      process.standardError = stderr
      try process.run()
      // The mock prints `{"port":N}` first.
      var line: [UInt8] = []
      while true {
        let byte = stdout.fileHandleForReading.readData(ofLength: 1)
        if byte.isEmpty || byte.first == 10 { break }
        line.append(byte.first!)
      }
      let port = (try? JSON.parse(line))?["port"]?.int ?? 0
      url = "http://127.0.0.1:\(port)"
      // The mock logs each request it refused as `zeptos-mock: request <n>: `.
      // At the end of the stream the handler fires with no data until it is cleared.
      stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
        let data = handle.availableData
        if data.isEmpty {
          handle.readabilityHandler = nil
          return
        }
        let text = String(decoding: data, as: UTF8.self)
        for row in text.split(separator: "\n") where row.hasPrefix("\(name): request ") {
          self?.lock.lock()
          self?.refusedLines.append(String(row))
          self?.lock.unlock()
        }
      }
    }

    var refused: [String] {
      lock.lock()
      defer { lock.unlock() }
      return refusedLines
    }

    /// Closes the mock's stdin, which ends it, and waits up to 10 s for it to exit.
    /// `waitUntilExit` hung on a blocked cooperative thread after the mock had exited, so this
    /// polls `waitpid`, which reports the exit or that Foundation already reaped the process.
    func close() {
      try? stdin.fileHandleForWriting.close()
      let pid = process.processIdentifier
      var status: Int32 = 0
      for _ in 0..<1000 where waitpid(pid, &status, WNOHANG) == 0 { usleep(10_000) }
    }
  }

  /// The client store that forwards to a memory store, remembers each scope written, and refuses
  /// appends as `storeFails` says, as the Zig runner's `Failing` does.
  @ZeptosActor final class Recording {
    let memory = Store.memory()
    var scopes = Set<String>()
    var appended = 0
    var refused = 0

    func store(_ fails: JSON?) -> Store {
      let memory = self.memory
      return Store.from(
        append: { scope, expected, rows in
          if let fails, let prefix = fails["prefix"]?.string, scope.hasPrefix(prefix) {
            let after = fails["after"]?.int ?? 0
            let times = fails["times"]?.int ?? Int.max
            if self.appended >= after && self.refused < times {
              self.refused += 1
              throw BaseError("unavailable")
            }
            let room = after - self.appended
            if fails["torn"]?.bool == true, self.refused < times, rows.count > room {
              self.appended = after
              self.refused += 1
              try await memory.append(scope, expected, Array(rows.prefix(room)))
              throw BaseError("unavailable")
            }
            self.appended += fails["rows"]?.bool == true ? rows.count : 1
          }
          self.scopes.insert(scope)
          try await memory.append(scope, expected, rows)
        },
        read: { scope, from, limit in try await memory.read(scope, from, limit) })
    }
  }

  /// A connect that URLSession could not make.
  struct Refused: LocalizedError, CustomNSError {
    static let errorDomain = NSURLErrorDomain
    let offline: Bool

    var errorCode: Int {
      offline ? NSURLErrorNotConnectedToInternet : NSURLErrorCannotConnectToHost
    }

    var errorDescription: String? {
      "RequestFailed: \(offline ? "NetworkUnreachable" : "HostUnreachable")"
    }
  }

  @ZeptosActor final class Counts {
    var refused = 0
    var seen: [String: Int] = [:]
    var calls: [String: Int] = [:]
    var asked: [JSON] = []
    /// The scenario's listeners that the client has yet to add.
    var listeners: [JSON] = []
    var admissions: Future<Void>?
    var notify: () -> Void = {}
  }

  /// Pins the machine facts the token estimate of a restored history reads, as the Zig runner
  /// and the TypeScript suite pin them. A suite that compares native `zeptos` with Swift pins them
  /// before either runs, since the first scenario sets them for the whole process.
  static func pin() {
    setenv("SHELL", "/bin/bash", 1)
    setenv("TMPDIR", "/tmp", 1)
    setenv("TZ", "Etc/UTC", 1)
  }

  /// Runs `scenario` and returns its transcript.
  @ZeptosActor static func run(_ scenario: JSON) async throws -> JSON {
    pin()
    let name = scenario["name"]?.string ?? ""
    // The scenario running now, for a run that hangs.
    try? name.write(toFile: "/tmp/zeptos-scenarios-swf.current", atomically: true, encoding: .utf8)
    // As long as the Zig side's `/tmp/zeptos-scenarios-zig`, so journal rows match in length.
    let base = "/tmp/zeptos-scenarios-swf/\(name)"
    let record = "\(base)/record"
    let fm = FileManager.default
    try? fm.removeItem(atPath: base)
    try fm.createDirectory(atPath: record, withIntermediateDirectories: true)
    try fm.createDirectory(atPath: "\(base)/root", withIntermediateDirectories: true)
    // `realpath`, as the workspace resolves its root. Foundation's `resolvingSymlinksInPath` drops
    // the `/private` that `/tmp` resolves to on macOS.
    let workdir: String = {
      guard let resolved = realpath("\(base)/root", nil) else { return "\(base)/root" }
      defer { free(resolved) }
      return String(cString: resolved)
    }()
    for (file, content) in scenario["workspace"]?.entries ?? [] {
      let path = "\(workdir)/\(file)"
      try fm.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try (content.string ?? "").write(toFile: path, atomically: true, encoding: .utf8)
    }
    // Scenarios run one at a time, so each sets the home directory its own session reads.
    let rules = scenario["rules"]?.bool == true
    if rules {
      unsetenv("CODEX_HOME")
      setenv("HOME", "\(workdir)/home", 1)
    }

    let mock = try Mock(
      fixture: scenario["fixture"]?.string ?? "", mode: scenario["mode"]?.string ?? "replay",
      record: record)
    let baseUrl = mock.url
    // Each refused request fails as URLSession does, worded as the Zig host words it.
    let counts = Counts()
    let refusals = (scenario["refused"]?.array ?? []).compactMap(\.string)
    let transport =
      refusals.isEmpty
      ? nil
      : http(
        .init(fetch: { request in
          if counts.refused == refusals.count { return try await http().request(request) }
          let offline = refusals[counts.refused] == "offline"
          counts.refused += 1
          throw Refused(offline: offline)
        }))
    let second = acme(.init(apiKey: "test-key", baseUrl: "\(baseUrl)/v1"))
    let provider: Provider = {
      switch scenario["provider"]?.string {
      case "acme": return second
      case "deepseek": return deepseek(.init(apiKey: "test-key", baseUrl: baseUrl))
      case "google": return google(.init(apiKey: "test-key", baseUrl: baseUrl))
      case "openai": return openai(.init(apiKey: "test-key", baseUrl: baseUrl))
      case "openaiCompatible":
        return openaiCompatible(.init(apiKey: "test-key", baseUrl: baseUrl))
      case "xai": return xai(.init(apiKey: "test-key", baseUrl: baseUrl))
      default:
        return anthropic(.init(apiKey: "test-key", baseUrl: baseUrl, transport: transport))
      }
    }()

    let recording = Recording()
    let specs = scenario["tools"]?.array ?? []
    var plugins: [Plugin] = []
    // The plugin asks for Code Mode, as the Zig runner's does, so a session without a workspace
    // runs it too.
    let checks = scenario["interruptChecks"]?.int
    if scenario["codeMode"]?.bool == true || checks != nil {
      let image = try scenario["image"]?.array.map { try Images.build($0.compactMap(\.string)) }
      plugins.append(codeMode())
      let files = scenario["files"]?.entries.map { entries in
        Dictionary(uniqueKeysWithValues: entries.map { ($0.0, Array(($0.1.string ?? "").utf8)) })
      }
      plugins.append(sandbox(.init(files: files, image: image, interruptChecks: checks)))
    }
    // A hand serves the workspace itself, so the root's files reach it through the hand.
    let listener = Process()
    defer { if listener.isRunning { listener.terminate() } }
    if let target = scenario["hand"] {
      let cells = Hand.Options.Cells(rawValue: target["cells"]?.string ?? "brain") ?? .brain
      if let ids = target["ids"]?.array {
        for id in ids.compactMap(\.string) {
          let command = "\(zeptos) hand --stdio -C \(workdir)/\(id)"
          let description = target["describe"]?[id]?.string
          guard let lazy = target["lazy"] else {
            plugins.append(
              try hand(
                .init(
                  cells: cells, command: command, description: description, id: id, root: workdir)))
            continue
          }
          let misplaced = lazy["misplaced"]?.array?.contains { $0.string == id } == true
          plugins.append(
            try hand(
              .init(
                cells: cells,
                command: "echo $$ >> \(workdir)/\(id)/starts && exec \(command)",
                description: description, id: id,
                idleMs: lazy["idleMs"]?.number, root: workdir,
                workspace: misplaced ? workdir : "\(workdir)/\(id)")))
        }
      } else if target["transport"]?.string == "listen" {
        let url = try listen(listener, workdir: workdir)
        plugins.append(try hand(.init(cells: cells, root: workdir, token: "t", url: url)))
      } else {
        let command = "\(zeptos) hand --stdio --name h1 -C \(workdir)"
        plugins.append(try hand(.init(cells: cells, command: command, root: workdir)))
      }
    } else if scenario["workspace"] != nil {
      plugins.append(
        try workspace(
          .init(
            root: workdir, rules: rules, sharedSkills: scenario["sharedSkills"]?.bool == true)))
    }
    // Each MCP server is `zeptos-mock mcp` on a recorded fixture, over stdio or Streamable HTTP.
    var mcpMocks: [Mock] = []
    defer { for mock in mcpMocks { mock.close() } }
    if let spec = scenario["mcp"] {
      let stdio = spec["transport"]?.string == "stdio"
      var servers: [Mcp.Server] = []
      for server in spec["servers"]?.array ?? [] {
        let name = server["name"]?.string ?? ""
        let fixture = server["fixture"]?.string ?? ""
        if stdio {
          let path =
            ProcessInfo.processInfo.environment["ZEPTOS_MOCK"]
            ?? root.appendingPathComponent("zig-out/bin/zeptos-mock").path
          let file = root.appendingPathComponent("tests/fixtures/\(fixture)").path
          servers.append(.init(args: ["mcp", file], command: path, name: name))
        } else {
          let served = try Mock(fixture: fixture, mode: "mcp", record: nil)
          mcpMocks.append(served)
          servers.append(.init(name: name, url: "\(served.url)/mcp"))
        }
      }
      plugins.append(mcp(.init(servers: servers)))
    }
    if scenario["trajectory"]?.bool == true { plugins.append(trajectory()) }

    if !specs.isEmpty {
      plugins.append(
        tools(
          .init(
            call: { call in
              guard let spec = specs.first(where: { $0["name"]?.string == call.name }) else {
                throw BaseError("UnknownTool")
              }
              let n = counts.calls[call.name] ?? 0
              counts.calls[call.name] = n + 1
              if let ms = spec["delayMs"]?.number {
                try await Task.sleep(for: .milliseconds(ms))
              }
              let result: String = {
                if let results = spec["results"]?.array {
                  return results[min(n, results.count - 1)].string ?? ""
                }
                return spec["result"]?.string ?? ""
              }()
              if spec["isError"]?.bool == true { throw BaseError(result) }
              return .text(result)
            },
            definitions: specs.map { spec in
              Plugin.Tool(
                description: spec["description"]?.string ?? "",
                effect: spec["effect"]?.string ?? "external",
                inputSchema: spec["inputSchema"] ?? .object([]), name: spec["name"]?.string ?? "",
                server: spec["server"]?.string, waits: spec["waits"]?.bool ?? false)
            },
            servers: scenario["servers"]?.array.map { list in
              list.map {
                Plugin.McpServer(
                  instructions: $0["instructions"]?.string, name: $0["name"]?.string ?? "")
              }
            })))
    }

    let allow: @ZeptosActor @Sendable (Plugin.ToolCall) async throws -> String? = { _ in nil }
    let deadlines = scenario["deadlines"].map {
      Client.Deadlines(
        attemptMs: $0["attemptMs"]?.number, stallMs: $0["stallMs"]?.number,
        toolMs: $0["toolMs"]?.number)
    }
    let client = try Client.Lite.create(
      .init(
        deadlines: deadlines, eagerCalls: scenario["eagerCalls"]?.bool ?? false,
        limits: scenario["modelCalls"]?.int.map { Client.Limits(modelCalls: $0) },
        parallelTools: scenario["parallelTools"]?.bool ?? false,
        permissionMode: scenario["permissionMode"]?.string ?? "bypass",
        permit: scenario["permit"]?.string == "allow" ? allow : nil, plugins: plugins,
        // `spawn_agent` lists `acme` only in a tree that asks for it.
        providers: scenario["provider"]?.string == "acme"
          || ((scenario["session"]?["maxDepth"]?.int ?? 0) > 0 && scenario["mixed"]?.bool != true)
          ? [provider] : [provider, second],
        // A fixed seed keeps each retry's wait the same in both bindings and in the goldens.
        retrySeed: 0, store: recording.store(scenario["storeFails"])))
    counts.listeners = scenario["listeners"]?.array ?? []
    addDue(client, counts)

    let s = scenario["session"] ?? .object([])
    var sessionOptions = Session.CreateOptions(
      agentLabels: s["agentLabels"]?.array?.compactMap(\.string),
      compaction: s["compaction"].map { Session.Compaction(windowTokens: $0["windowTokens"]?.int) },
      effort: s["effort"]?.string, hand: s["hand"]?.string,
      harness: s["harness"]?.string, id: s["id"]?.string,
      inbox: s["inbox"]?.bool, maxDepth: s["maxDepth"]?.int, maxTokens: s["maxTokens"]?.int,
      model: s["model"]?.string, nestedEvents: s["nestedEvents"]?.bool,
      orchestration: scenario["codeMode"]?.bool == true ? nil : "direct",
      outputSchema: s["outputSchema"], relativeAddressing: s["relativeAddressing"]?.bool,
      system: s["system"]?.string)
    func open() async throws -> Session {
      let session = try await client.session.create(sessionOptions)
      session.on(.events) { events in
        for event in events { counts.seen[event.type, default: 0] += 1 }
        counts.notify()
      }
      return session
    }
    var session = try await open()

    var results: [JSON] = []
    let steps = scenario["steps"]?.array ?? []
    for (index, step) in steps.enumerated() {
      try? "\(name) step \(index)".write(
        toFile: "/tmp/zeptos-scenarios-swf.current", atomically: true, encoding: .utf8)
      do {
        if let send = step["send"] {
          // The Zig runner admits consecutive sends before `next` can ask a listener.
          // A Swift listener can otherwise race the caller when the first admission commits.
          let more = index + 1 < steps.count && steps[index + 1]["send"] != nil
          if more && counts.admissions == nil { counts.admissions = Future() }
          defer {
            if !more {
              counts.admissions?.resolve(())
              counts.admissions = nil
            }
          }
          _ = try await session.send(
            .init(
              attachments: (send["attachments"]?.array ?? []).map {
                .init(
                  data: $0["data"]?.string ?? "", mediaType: $0["mediaType"]?.string ?? "",
                  name: $0["name"]?.string)
              },
              hand: send["hand"]?.string, meta: send["meta"], prompt: send["prompt"]?.string ?? "",
              requestId: send["requestId"]?.string,
              steer: send["steer"]?.bool))
        } else if let wait = step["wait"]?.string {
          results.append(outcome(try await session.wait(requestId: wait)))
        } else if let child = step["child"] {
          let node = try await Session.createChild(
            session, parentId: child["parentId"]?.int ?? 0, requestId: child["requestId"]?.string,
            prompt: child["prompt"]?.string,
            completion: child["private"]?.bool == true ? .host : nil,
            model: child["model"]?.string, provider: child["provider"]?.string)
          let fields: [(String, JSON?)] = [
            ("harness", .string(node.harness)), ("id", .number(Double(node.id))),
            ("model", .string(node.model)), ("provider", .string(node.provider)),
          ]
          results.append(.object([("child", .object(fields))]))
        } else if let send = step["childSend"] {
          _ = try await Session.sendChild(
            session, id: send["id"]?.int ?? 0, prompt: send["prompt"]?.string ?? "",
            requestId: send["requestId"]?.string)
        } else if let wait = step["childWait"] {
          // The first turn has a request once it starts.
          try await session.settle()
          let request = try await Session.waitChild(
            session, id: wait["id"]?.int ?? 0, requestId: wait["requestId"]?.string ?? "")
          results.append(outcome(request))
        } else if let steer = step["steer"]?.string {
          _ = try await session.steer(requestId: steer)
        } else if let cancel = step["cancel"] {
          if let requestId = cancel["requestId"]?.string {
            _ = try await session.cancel(
              requestId: requestId, note: cancel["note"]?.bool ?? true)
          } else {
            _ = try await session.cancel()
          }
        } else if step["compact"] != nil {
          _ = try await session.compact()
        } else if let settings = step["settings"] {
          try await session.settings(.init(model: settings["model"]?.string))
        } else if let inbox = step["inbox"] {
          let answer = try await client.inbox.send(
            .init(
              agent: inbox["agent"]?.int,
              attachments: (inbox["attachments"]?.array ?? []).map {
                .init(
                  data: $0["data"]?.string ?? "", mediaType: $0["mediaType"]?.string ?? "",
                  name: $0["name"]?.string)
              },
              meta: inbox["meta"], prompt: inbox["prompt"]?.string ?? "",
              requestId: inbox["requestId"]?.string, sessionId: s["id"]?.string ?? "",
              steer: inbox["steer"]?.bool))
          results.append(.object([("inbox", .string(answer))]))
        } else if let until = step["until"] {
          let event = until["event"]?.string ?? ""
          let count = until["count"]?.int ?? 1
          await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var resumed = false
            counts.notify = {
              if !resumed && (counts.seen[event] ?? 0) >= count {
                resumed = true
                done.resume()
              }
            }
            counts.notify()
          }
        } else if step["yield"] != nil {
          try await session.yield()
        } else if step["reopen"] != nil {
          await session.dispose()
          if let crashes = step["crashes"]?.int {
            let scope = "inbox/\(s["id"]?.string ?? "")"
            let rows = try await recording.memory.read(scope, 0, 1000)
            let lease = #"{"lease":"gone","until":1,"crashes":\#(crashes),"open":[]}"#
            try await recording.memory.append(scope, rows.count, [lease])
          }
          // `acme` is the client's second provider.
          if let model = step["model"]?.string { sessionOptions.model = model }
          if let provider = step["provider"]?.string { sessionOptions.provider = provider }
          session = try await open()
        }
      } catch {
        guard let refusal = refusal(error) else { throw error }
        results.append(.object([("error", .string(refusal))]))
      }
    }
    try? "\(name) settle".write(toFile: "/tmp/zeptos-scenarios-swf.current", atomically: true, encoding: .utf8)
    if session.status != .closed { try await session.settle() }
    let folded = try await session.actions("trajectory", as: Trajectory.Actions.self)?.get(
      version: "0.0.0")
    await session.dispose()
    await client.dispose()
    mock.close()

    var requests: [JSON] = []
    for index in 0... {
      guard let data = fm.contents(atPath: "\(record)/req-\(index).json"),
        let entry = try? JSON.parse([UInt8](data))
      else { break }
      let body = entry["body"]?.string ?? ""
      requests.append(
        .object([
          ("method", entry["method"] ?? .null), ("path", entry["path"] ?? .null),
          ("body", body.isEmpty ? .null : ((try? JSON.parse(body)) ?? .null)),
        ]))
    }

    let dates = Scenario.dates()
    let fix = { (value: JSON) in normalize(value, workdir: workdir, dates: dates) }
    // Each scope under its normalized name, sorted, and a name that normalizes alike ordered by
    // its rows and numbered. Lease rows hold wall-clock deadlines, so the inbox is compared by the
    // answers.
    var scoped: [(name: String, rows: JSON, text: String)] = []
    for scope in recording.scopes where !scope.hasPrefix("inbox/") {
      // An agent's own rows can name its random session id, as codex item ids do.
      let own = scope.range(of: #"/[0-9a-f]{32}$"#, options: .regularExpression).map {
        String(scope[$0].dropFirst())
      }
      let all = try await recording.memory.read(scope, 0, Int.max).map { row in
        if scope.hasPrefix("journal/") { return journalRow(row) }
        return scope.hasPrefix("log/") ? try eventRow(row) : ((try? JSON.parse(row)) ?? .null)
      }.map { row in
        own.flatMap { try? JSON.parse(row.text.replacingOccurrences(of: $0, with: "<hex>")) } ?? row
      }
      let rows = fix(
        scenario["concurrent"]?.bool == true && scope.hasPrefix("tree/")
          ? lastByNode(all) : .array(all))
      let name = scope.replacingOccurrences(
        of: #"^(child|journal|log|owner)/[0-9a-f]{32}$"#, with: "$1/<hex>", options: .regularExpression)
      scoped.append((fix(.string(name)).string ?? name, rows, rows.text))
    }
    scoped.sort { ($0.name, $0.text) < ($1.name, $1.text) }
    var saved: [(String, JSON)] = []
    for (index, scope) in scoped.enumerated() {
      let same = scoped[..<index].filter { $0.name == scope.name }.count
      saved.append((same == 0 ? scope.name : "\(scope.name)#\(same)", scope.rows))
    }
    try? fm.removeItem(atPath: base)
    for served in mcpMocks { served.close() }
    let refused = mock.refused + mcpMocks.flatMap(\.refused)
    if !refused.isEmpty {
      throw BaseError("zeptos-mock refused requests", details: refused.joined(separator: "\n"))
    }

    return .object([
      (
        "requests",
        scenario["concurrent"]?.bool == true ? bySession(requests, fix) : fix(.array(requests))
      ),
      ("results", fix(.array(results))),
      ("asked", scenario["listeners"] != nil ? fix(.array(counts.asked)) : nil),
      ("store", .object(saved)),
      ("trajectory", folded.map(fix)),
    ])
  }

  /// Adds the listeners whose turn has come: each once the ones before it read `after` events.
  @ZeptosActor static func addDue(_ client: Client, _ counts: Counts) {
    let read = counts.asked.count
    let due = counts.listeners.filter { ($0["after"]?.int ?? 0) <= read }
    counts.listeners.removeAll { ($0["after"]?.int ?? 0) <= read }
    for spec in due { addListener(spec, client, counts) }
  }

  /// Adds a scenario's listener `spec` to `client`, which records into `counts.asked`.
  @ZeptosActor static func addListener(_ spec: JSON, _ client: Client, _ counts: Counts) {
    let on = spec["on"]?.string ?? ""
    let script = Answers(spec, client, counts)
    switch on {
    case "session.start":
      client.on(.sessionStart) { event in
        let answer = try await script.next(event.source, [("source", .string(event.source))])
        return answer.map { .init(context: $0["context"]?.string) }
      }
    case "prompt.submit":
      client.on(.promptSubmit) { event in
        let answer = try await script.next("", [("prompt", .string(event.prompt))])
        return answer.map { .init(context: $0["context"]?.string, deny: $0["deny"]?.string) }
      }
    case "tool.call":
      client.on(.toolCall) { event in
        let answer = try await script.next(
          event.tool,
          [
            ("agentId", event.agentId.map { .number(Double($0)) }),
            ("callId", .string(event.callId)), ("command", event.command.map { .string($0) }),
            ("input", event.input), ("tool", .string(event.tool)),
          ])
        return answer.map {
          .init(
            context: $0["context"]?.string,
            decision: $0["decision"]?.string.flatMap { Hook.Decision(rawValue: $0) },
            deny: $0["deny"]?.string, input: $0["input"])
        }
      }
    case "tool.result":
      client.on(.toolResult) { event in
        let answer = try await script.next(
          event.tool,
          [
            ("agentId", event.agentId.map { .number(Double($0)) }),
            ("callId", .string(event.callId)), ("command", event.command.map { .string($0) }),
            ("input", event.input), ("result", event.result), ("tool", .string(event.tool)),
          ])
        return answer.map { .init(context: $0["context"]?.string, result: $0["result"]?.string) }
      }
    case "turn.end":
      client.on(.turnEnd) { event in
        let answer = try await script.next(
          "", [("continued", .bool(event.continued)), ("message", .string(event.message))])
        return answer?["continue"]?.string.map { .init(continue: $0) }
      }
    default:
      client.on(.error) { failure in
        counts.asked.append(
          .object([("on", .string("error")), ("event", failure.event.map { .string($0) })]))
        addDue(client, counts)
      }
    }
  }

  /// The answers of one listener, in turn, the last for every later event.
  @ZeptosActor final class Answers {
    private var calls = 0
    private weak var client: Client?
    private let counts: Counts
    private let spec: JSON

    init(_ spec: JSON, _ client: Client, _ counts: Counts) {
      self.client = client
      self.counts = counts
      self.spec = spec
    }

    /// Records an event about `subject`, a tool or a session source, and returns its answer. Returns
    /// nil without a record for a subject that the spec does not name.
    func next(_ subject: String, _ fields: [(String, JSON?)]) async throws -> JSON? {
      let names = spec["for"]?.string?.split(separator: "|").map(String.init)
      if let names, !names.contains(subject) { return nil }
      await counts.admissions?.value
      counts.asked.append(.object([("on", spec["on"])] + fields))
      if let client { addDue(client, counts) }
      let answers = spec["answers"]?.array ?? []
      let answer = answers[min(calls, answers.count - 1)]
      calls += 1
      if answer == .null { throw BaseError("The scenario fails this listener.") }
      return answer
    }
  }

  /// The last of `rows` for each `node`, by node.
  static func lastByNode(_ rows: [JSON]) -> JSON {
    var last: [Int: JSON] = [:]
    for row in rows { last[row["node"]?.int ?? 0] = row }
    return .array(last.keys.sorted().map { last[$0]! })
  }

  /// What names a request's session in `bySession`. One expression over them all took the compiler
  /// too long to type-check.
  static func sessionOf(_ request: JSON) -> String {
    guard let body = request["body"] else { return "" }
    if let key = body["prompt_cache_key"]?.string { return key }
    if let user = body["metadata"]?["user_id"]?.string {
      let metadata = try? JSON.parse(user)
      return metadata?["session_id"]?.string ?? ""
    }
    if let steps = body["input"]?.array {
      return steps.first?["content"]?.array?.first?["text"]?.string ?? ""
    }
    let messages: [JSON] = body["messages"]?.array ?? []
    let users: [JSON] = messages.filter { (message: JSON) -> Bool in
      message["role"]?.string == "user"
    }
    if let first = users.first?["content"]?.array?.first { return first["text"]?.string ?? "" }
    guard users.count > 1 else { return "" }
    return users[1]["content"]?.string ?? ""
  }

  /// The requests by session, as `bySession` in `tests/scenarios/scenarios.zig` sorts them: by
  /// `metadata.user_id` on the claude harness, `prompt_cache_key` on the codex harness, the first
  /// message after the environment over Chat Completions, and the first message over Interactions
  /// and on the plain harness, whose requests name no session.
  static func bySession(_ requests: [JSON], _ fix: (JSON) -> JSON) -> JSON {
    var order: [String] = []
    var groups: [String: [JSON]] = [:]
    for request in requests {
      let session = sessionOf(request)
      if groups[session] == nil { order.append(session) }
      groups[session, default: []].append(request)
    }
    // A codex agent's requests name its random session id throughout.
    let hex = #"^[0-9a-f]{32}$"#
    return .array(
      order.map { session -> JSON in
        let group = JSON.array(groups[session]!)
        guard session.range(of: hex, options: .regularExpression) != nil,
          groups[session]![0]["body"]?["prompt_cache_key"] != nil,
          let named = try? JSON.parse(group.text.replacingOccurrences(of: session, with: "<hex>"))
        else { return fix(group) }
        return fix(named)
      }.map { ($0, $0.text) }.sorted { $0.1 < $1.1 }.map(\.0))
  }

  /// A `wait` step's outcome, in the shape `tests/scenarios/scenarios.zig` writes.
  static func outcome(_ request: Session.Request) -> JSON {
    if let ok = request.result?.ok {
      return .object([
        ("requestId", .string(request.requestId)), ("status", .string(request.status.rawValue)),
        ("message", .string(ok.message)), ("model", .string(ok.model)),
        ("inputTokens", .number(Double(ok.usage.inputTokens))),
        ("outputTokens", .number(Double(ok.usage.outputTokens))),
        ("costUsd", ok.usage.costUsd.map { .number($0) }), ("output", ok.output),
      ])
    }
    return .object([
      ("requestId", .string(request.requestId)), ("status", .string(request.status.rawValue)),
      ("error", request.result?.error.map { .string($0) }),
      ("steered", request.result?.steered == true ? .bool(true) : nil),
    ])
  }

  /// A log row as `eventRow` in `tests/scenarios/scenarios.zig` reads it.
  static func eventRow(_ row: String) throws -> JSON {
    let event = try JSON.parse(row)
    let age = Date().timeIntervalSince1970 * 1000 - (event["at"]?.number ?? 0)
    // The time holds whole milliseconds.
    guard age > -1, age < 600_000 else { throw BaseError("The event's time is off: \(row)") }
    return .object((event.entries ?? []).filter { $0.0 != "at" })
  }

  /// A journal row as `journalRow` in `tests/scenarios/scenarios.zig` reads it.
  static func journalRow(_ row: String) -> JSON {
    let bytes = [UInt8](Data(base64Encoded: row) ?? Data())
    guard bytes.count >= 16 else { return .object([("record", ""), ("fields", [])]) }
    let payload = Array(bytes[16...])
    var fields: [JSON] = []
    var i = 0
    while i + 4 <= payload.count {
      let length =
        Int(payload[i]) | Int(payload[i + 1]) << 8 | Int(payload[i + 2]) << 16
        | Int(payload[i + 3]) << 24
      let end = i + 4 + length
      if length > 0, end <= payload.count, !payload[(i + 4)..<end].contains(0),
        let text = String(bytes: payload[(i + 4)..<end], encoding: .utf8)
      {
        // Control characters read as spaces, as the Zig runner writes them. A cell's snapshot
        // differs between engines, so it reads `<snapshot>`.
        // A writer's tag hashes the mock's port, so it reads `<tag>` (`untagged`).
        let untagged = text.replacingOccurrences(
          of: "\u{3}[0-9a-f]{16}", with: " <tag>", options: .regularExpression)
        let field = String(
          String.UnicodeScalarView(untagged.unicodeScalars.map { $0.value < 0x20 ? " " : $0 }))
        let snapshot =
          field.utf16.count >= 256
          && field.range(of: "^[A-Za-z0-9+/]+=*$", options: .regularExpression) != nil
        fields.append(.string(snapshot ? "<snapshot>" : field))
        i = end
      } else {
        i += 1
      }
    }
    let record = bytes[8..<16].map { String(format: "%02x", $0) }.joined()
    return .object([("record", .string(record)), ("fields", .array(fields))])
  }

  /// The Zig SDK's name for each error a step may end with.
  static func refusal(_ error: Error) -> String? {
    switch error {
    case is Session.ClosedError: return "Closed"
    case let error as Session.CommandError where error.code == "queue-full": return "QueueFull"
    case let error as Session.CommandError where error.code == "invalid-command":
      return "InvalidCommand"
    case let error as Session.CommandError where error.code == "conflict": return "Conflict"
    case let error as Session.InvalidOptionError
    where error.shortMessage.hasPrefix("The option `provider` "):
      return "UnknownProvider"
    case is Session.CompactionError: return "CompactionFailed"
    case is Session.RequestNotFoundError: return "RequestNotFound"
    default: return nil
    }
  }

  static let markers = [
    "Chunk ID: ", "Wall time: ", "Wall time ", "running for ", "duration_ms\":",
    "duration_ms\\\":", "wall_us\":", "wall_us\\\":", "(ID: ", "/tasks/", "<task-id>",
    "/tmp/zeptos-", "\"seed\":", "\"started_at\":", "\"now\":", "\"clock\":", "\"chunk_id\":\"",
    "\"wall_time_seconds\":", "time\\\":1", "remote frame of ",
  ]
  static let facts = [
    "OS Version: ", "operating_system: ", "Platform: ", "Time zone: ", "<timezone>",
  ]

  // Each quote in a spawn result has the same escape depth inside a cell or journal.
  static func spawnSessions(_ text: String) -> String {
    text.replacingOccurrences(
      of: #"(\{(\\*")agent_id\2:[0-9]+,\2session_id\2:\2)[0-9a-f]{32}(?=\2,\2mode\2:)"#,
      with: "$1<hex>", options: .regularExpression)
  }

  /// The UTC dates that a run just ended can hold: of ten minutes ago and of now, as
  /// `YYYY-MM-DD`. A session tells the model today's date, so a run that passes midnight holds
  /// both.
  static func dates() -> [String] {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = .withFullDate
    let now = Date()
    return [now.addingTimeInterval(-600), now].map { formatter.string(from: $0) }
  }

  /// `text` with `dates` read as `<date>`, so two runs of a session on either side of midnight
  /// compare equal. Any other date stays, so a comparison still finds a wrong one.
  /// `tests/midnight.zig` does the same.
  static func undated(_ text: String, dates: [String] = Scenario.dates()) -> String {
    dates.reduce(text) { $0.replacingOccurrences(of: $1, with: "<date>") }
  }

  /// `value` with `workdir` read as `<root>`, `dates` as `<date>`, the temporary directory as
  /// `/tmp`, and `times` applied.
  static func normalize(_ value: JSON, workdir: String, dates: [String]) -> JSON {
    switch value {
    case let .string(text):
      var out = text.replacingOccurrences(of: workdir, with: "<root>")
      out = undated(out, dates: dates)
      let tmp = NSTemporaryDirectory().hasSuffix("/")
        ? String(NSTemporaryDirectory().dropLast()) : NSTemporaryDirectory()
      out = out.replacingOccurrences(of: tmp, with: "/tmp")
      if out.contains("session_id") {
        out = out.replacingOccurrences(
          of: #"^(\{"device_id":"","account_uuid":"","session_id":")[0-9a-f]{32}"\}$"#,
          with: #"$1<hex>"}"#, options: .regularExpression)
        out = spawnSessions(out)
      }
      return .string(times(out))
    case let .array(items):
      return .array(items.map { normalize($0, workdir: workdir, dates: dates) })
    case let .object(entries):
      return .object(entries.map { key, item in
        let child = (key == "session" && (value["node"] != nil || value["harness"] != nil))
          || (key == "session_id" && (value["kind"] != nil
            || (value["agent_id"] != nil && value["mode"] != nil)))
        if child, item.string?.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil {
          return (key, .string("<hex>"))
        }
        return (key, normalize(item, workdir: workdir, dates: dates))
      })
    default: return value
    }
  }

  /// `text` with the run after each marker read as `<n>`, and each UUID as `<uuid>`.
  static func times(_ text: String) -> String {
    let chars = Array(text.unicodeScalars)
    var out = String.UnicodeScalarView()
    var i = 0
    func starts(_ prefix: String, at index: Int) -> Bool {
      let p = Array(prefix.unicodeScalars)
      guard index + p.count <= chars.count else { return false }
      return Array(chars[index..<index + p.count]) == p
    }
    func isHex(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) || ("a"..."f").contains(c) }
    outer: while i < chars.count {
      if i + 36 <= chars.count {
        let slice = chars[i..<i + 36]
        let shape = slice.enumerated().allSatisfy { index, c in
          [8, 13, 18, 23].contains(index) ? c == "-" : isHex(c)
        }
        if shape {
          out.append(contentsOf: "<uuid>".unicodeScalars)
          i += 36
          continue
        }
      }
      for fact in facts where starts(fact, at: i) {
        out.append(contentsOf: fact.unicodeScalars)
        i += fact.unicodeScalars.count
        let start = i
        while i < chars.count, !"\n\\<\"".unicodeScalars.contains(chars[i]) { i += 1 }
        if i > start { out.append(contentsOf: "<fact>".unicodeScalars) }
        continue outer
      }
      for marker in markers where starts(marker, at: i) {
        out.append(contentsOf: marker.unicodeScalars)
        i += marker.unicodeScalars.count
        let start = i
        // A run of clock readings is an array of pairs, so it also takes `[`, `]`, and `,`.
        let pairs = marker == "\"clock\":"
        while i < chars.count,
          ("0"..."9").contains(chars[i]) || ("a"..."z").contains(chars[i]) || chars[i] == "."
            || chars[i] == "-" || (pairs && "[],".unicodeScalars.contains(chars[i]))
        { i += 1 }
        if i > start { out.append(contentsOf: "<n>".unicodeScalars) }
        continue outer
      }
      out.append(chars[i])
      i += 1
    }
    return String(out)
  }
}
