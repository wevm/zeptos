import Foundation
import Testing

@testable import Zeptos

/// The `workspace()` plugin against native `zeptos exec`, as
/// `bindings/ts/src/plugins/workspace.test.ts` checks TypeScript's: every case in
/// `evals/workspace/cases.json`, a Bash command whose output passes the stream cap, and three
/// background Bash cases replay their recorded model answers twice, once through the Swift host
/// and once through the native binary. Both must send the same requests and leave the same files
/// behind, task files included. The background cases draw counted task ids on both hosts:
/// natively through `zig-out/bin/zeptos-counted`, and in Swift through the workspace's internal
/// `counted` option, where TypeScript loads the counted module.
@Suite(.serialized) struct Workspaces {
  init() { Scenario.pin() }

  static let repository = HandServers.repository
  static let casesPath = "\(repository)/evals/workspace/cases.json"

  /// One case: its fixture, prompt, files, and the task files its requests name.
  struct Case: Sendable, CustomTestStringConvertible {
    let id: String
    let fixture: String
    let prompt: String
    var files: [(String, String)] = []
    var counted = false
    var tasks: [String] = []
    var testDescription: String { id }
  }

  /// What one run sent and left: its normalized requests, its files, and its task files.
  struct Outcome: Equatable {
    let bodies: [String]
    let files: [String: String]
    let tasks: [String]
  }

  static let cases: [Case] = {
    guard let data = FileManager.default.contents(atPath: casesPath),
      let parsed = try? JSON.parse([UInt8](data)), case let .array(entries) = parsed
    else { return [] }
    return entries.map { entry in
      var files: [(String, String)] = []
      if case let .object(pairs)? = entry["files"] {
        files = pairs.map { ($0.0, $0.1.string ?? "") }
      }
      return Case(
        id: entry["id"]?.string ?? "",
        fixture: "../../evals/workspace/\(entry["fixture"]?.string ?? "")",
        prompt: entry["prompt"]?.string ?? "", files: files)
    }
  }()

  /// `seq 1 20000` prints 108,894 bytes, past the 30,000-byte stream cap.
  static let persisted = Case(
    id: "bash-persisted", fixture: "zeptos/bash-persisted.json",
    prompt: "go", tasks: [(1...20_000).map { "\($0)\n" }.joined()])

  /// The background fixtures of `tests/fixtures/zeptos`, with the task files their commands leave,
  /// each ending in its exit line.
  static let background: [Case] = [
    // `sleep 1; echo bg; exit 3` ends during the foreground `sleep 3; echo fg`, whose file goes.
    ("bash-background-round", ["bg\n\n[exited with code 3]\n"]),
    // `echo start; sleep 2; echo end` moves after 1 s, and the hold waits for its end.
    ("bash-moved", ["start\nend\n\n[exited with code 0]\n"]),
    // TaskStop of `sleep 20` (b11111111), then `sleep 1` (b22222222), which the hold waits for.
    ("task-stop", ["\n[killed]\n", "\n[exited with code 0]\n"]),
  ].map { id, tasks in
    Case(
      id: id, fixture: "zeptos/\(id).json", prompt: "go",
      counted: true, tasks: tasks)
  }

  /// A fresh directory holding `files`, resolved as the hosts report it.
  static func directory(_ files: [(String, String)]) throws -> String {
    let dir = try HandServers.temporary("zeptos-ws-")
    for (name, text) in files {
      let path = "\(dir)/\(name)"
      try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try text.write(toFile: path, atomically: false, encoding: .utf8)
    }
    return dir
  }

  /// Every file under `dir` and its contents, without Python's bytecode caches.
  static func tree(_ dir: String) -> [String: String] {
    var files: [String: String] = [:]
    let walker = FileManager.default.enumerator(atPath: dir)
    while let name = walker?.nextObject() as? String {
      var directory: ObjCBool = false
      let path = "\(dir)/\(name)"
      guard FileManager.default.fileExists(atPath: path, isDirectory: &directory),
        !directory.boolValue, !name.contains("__pycache__")
      else { continue }
      files[name] = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }
    return files
  }

  /// The request bodies in `record`, in order.
  static func recorded(_ record: String) throws -> [String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: record).sorted {
      Int($0.dropFirst(4).dropLast(5)) ?? 0 < Int($1.dropFirst(4).dropLast(5)) ?? 0
    }
    return try names.map { name in
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(record)/\(name)"))
      return try JSON.parse([UInt8](data))["body"]?.string ?? ""
    }
  }

  /// A Bash task file a tool result names: `{tmp}/zeptos/{session}/tasks/{id}.output`.
  static let taskFile = #"/[^"\\\s]*/zeptos/[^/"\\\s]+/tasks/b[0-9a-z]{8}\.output"#
  /// The cwd marker in the label of a command moved to the background,
  /// `{tmp}/zeptos-{session}-{id}-cwd`, which names the session as replay's `<marker>` does.
  static let marker = #"/[^"\\\s']*/zeptos-[^/"\\\s']+-b[0-9a-z]{8}-cwd"#
  /// The metadata's `user_id`, which names the session.
  static let userId = #""user_id":"(?:[^"\\]|\\.)*""#

  /// One run of the case through `body`, returning its requests, the files it left, and the
  /// contents of the task files its requests name, which it then deletes.
  @ZeptosActor static func run(
    _ entry: Case, _ body: @ZeptosActor (String, String) async throws -> Void
  ) async throws -> Outcome {
    let work = try directory(entry.files)
    let record = try HandServers.temporary("zeptos-rec-")
    defer {
      for dir in [work, record] { try? FileManager.default.removeItem(atPath: dir) }
    }
    let mock = try Scenario.Mock(fixture: entry.fixture, mode: "replay", record: record)
    try await body(mock.url, work)
    mock.close()
    let texts = try recorded(record)
    var paths: [String] = []
    for text in texts {
      for match in text.matches(of: try Regex(taskFile)) where !paths.contains(String(match.0)) {
        paths.append(String(match.0))
      }
    }
    let tasks = paths.map { HandPlugins.read($0) }
    for path in paths {
      let dir = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
      try? FileManager.default.removeItem(atPath: dir)
    }
    let bodies = texts.map { text in
      text.replacingOccurrences(of: work, with: "<workdir>")
        .replacingOccurrences(
          of: taskFile, with: "<tasks>/<task>.output", options: .regularExpression)
        .replacingOccurrences(of: marker, with: "<marker>", options: .regularExpression)
        .replacingOccurrences(of: userId, with: #""user_id":"""#, options: .regularExpression)
    }
    return Outcome(bodies: bodies, files: tree(work), tasks: tasks)
  }

  /// `zig-out/bin/NAME` with `args` in `work` and the test's environment plus `environment`,
  /// which must exit 0 within 20 s, and its stdout. A hung `zeptos` is killed at the deadline.
  static func zeptos(
    _ name: String, _ args: [String], work: String, environment: [String: String?]
  ) async throws -> String {
    var env = ProcessInfo.processInfo.environment
    for (key, value) in environment { env[key] = value }
    let child = try SQLite.Child(
      "\(repository)/zig-out/bin/\(name)", args, cwd: work, environment: [:], replacing: env)
    let (code, stdout, stderr) = try await child.finish(ms: 20_000)
    #expect(code == 0, "\(stderr)")
    return stdout
  }

  /// Runs `entry` through native `zeptos exec`, which must exit 0.
  @ZeptosActor static func native(_ entry: Case) async throws -> Outcome {
    try await run(entry) { url, work in
      _ = try await zeptos(
        entry.counted ? "zeptos-counted" : "zeptos",
        ["exec", "--orchestration", "direct", "-m", "claude-opus-5-5", entry.prompt], work: work,
        environment: ["ZEPTOS_ANTHROPIC_API_KEY": "sk-test", "ZEPTOS_ANTHROPIC_BASE_URL": url])
    }
  }

  /// One Swift session on `entry` that must complete.
  @ZeptosActor static func swift(
    _ entry: Case, parallelTools: Bool? = nil, retrySeed: UInt32? = nil,
    events: (@ZeptosActor ([Event]) -> Void)? = nil
  ) async throws -> Outcome {
    try await run(entry) { url, work in
      var options = Workspace.Options(root: work)
      options.counted = entry.counted
      let client = try Client.create(
        .init(
          parallelTools: parallelTools, plugins: [try workspace(options)],
          providers: [anthropic(.init(apiKey: "sk-test", baseUrl: url))], retrySeed: retrySeed))
      let session = try await client.session.create(
        .init(model: "claude-opus-5-5", orchestration: "direct"))
      if let events { session.on(.events, events) }
      let finished = try await session.wait(
        requestId: try await session.send(.init(prompt: entry.prompt)).requestId)
      #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
      await client.dispose()
    }
  }

  /// Expects equal outcomes, and reports only where their requests first differ.
  static func same(
    _ got: Outcome, _ want: Outcome, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    HandPlugins.same(got.bodies, want.bodies, sourceLocation: sourceLocation)
    #expect(got.files == want.files, sourceLocation: sourceLocation)
    #expect(got.tasks == want.tasks, sourceLocation: sourceLocation)
  }

  @Test(.timeLimit(.minutes(2)), arguments: cases + [persisted] + background)
  @ZeptosActor func sendsWhatNativeZcSendsAndLeavesTheSameFiles(_ entry: Case) async throws {
    let native = try await Self.native(entry)
    let swift = try await Self.swift(entry)
    Self.same(swift, native)
    #expect(native.tasks == entry.tasks)
  }

  /// A codex or generic fixture of `tests/fixtures/zeptos` that calls the harness's own tools.
  struct HarnessCase: Sendable, CustomTestStringConvertible {
    let fixture: String
    let harness: String
    let model: String
    let prompt: String
    var files: [(String, String)] = []
    /// Text a request must carry, from outside the code under test.
    var expected: String? = nil
    var testDescription: String { fixture }
  }

  static let notes = [("notes.txt", "old line\n")]
  static let harnessCases: [HarnessCase] = [
    // `exec_command` of `echo hi`.
    .init(fixture: "codex-exec-echo", harness: "codex", model: "custom-gpt", prompt: "say hi"),
    // An `apply_patch` heredoc inside `exec_command`, which deletes nothing, then `cat`.
    .init(
      fixture: "codex-apply-patch", harness: "codex", model: "custom-gpt", prompt: "fix notes",
      files: notes),
    // An unquoted heredoc whose body Bash would expand, refused before anything runs.
    .init(
      fixture: "codex-heredoc-refused", harness: "codex", model: "custom-gpt",
      prompt: "fix notes", files: notes,
      expected: "apply_patch heredoc may require shell expansion; quote the delimiter or use the "
        + "apply_patch tool with the intended literal patch"),
    // `Bash`, which the catalog lacks, a failing heredoc, and stderr with exit 3.
    .init(fixture: "codex-errors", harness: "codex", model: "custom-gpt", prompt: "go"),
    // A known model's freeform `apply_patch`.
    .init(
      fixture: "codex-known-apply-patch", harness: "codex", model: "gpt-6.1-sol",
      prompt: "fix notes", files: notes),
    // The `shell` and file tools of the generic harness, and their failures, modes, and paging.
    .init(fixture: "generic-tools", harness: "generic", model: "custom-chat", prompt: "do it"),
    .init(
      fixture: "generic-tool-edges", harness: "generic", model: "custom-chat", prompt: "do it"),
  ]

  /// The requests of a harness run, with the session and the measured values named: a codex
  /// result's chunk id and wall time and a generic result's `duration_ms`.
  static func harnessBodies(_ texts: [String], work: String) throws -> [String] {
    try texts.map { text in
      let body = try JSON.parse(text)
      var named = text
      // A known model's item ids name the session, and its cache key is another id.
      for id in [body["client_metadata"]?["session_id"]?.string, body["prompt_cache_key"]?.string]
      {
        if let id { named = named.replacingOccurrences(of: id, with: "<session>") }
      }
      return named.replacingOccurrences(of: work, with: "<workdir>")
        .replacingOccurrences(
          of: "<timezone>[^<]*</timezone>", with: "<timezone><tz></timezone>",
          options: .regularExpression)
        .replacingOccurrences(
          of: "Chunk ID: [0-9a-f]{6}", with: "Chunk ID: <chunk>", options: .regularExpression)
        .replacingOccurrences(
          of: #"Wall time: \d+\.\d{4} seconds"#, with: "Wall time: <t> seconds",
          options: .regularExpression)
        .replacingOccurrences(
          of: #"duration_ms\\":\d+"#, with: #"duration_ms\\":<ms>"#, options: .regularExpression)
    }
  }

  /// One run of a harness case through `body`, with its requests and the files it left.
  @ZeptosActor static func harnessRun(
    _ entry: HarnessCase, _ body: @ZeptosActor (String, String) async throws -> Void
  ) async throws -> Outcome {
    let work = try directory(entry.files)
    let record = try HandServers.temporary("zeptos-rec-")
    defer {
      for dir in [work, record] { try? FileManager.default.removeItem(atPath: dir) }
    }
    let mock = try Scenario.Mock(
      fixture: "zeptos/\(entry.fixture).json", mode: "script", record: record)
    try await body(mock.url, work)
    mock.close()
    return Outcome(
      bodies: try harnessBodies(try recorded(record), work: work), files: tree(work), tasks: [])
  }

  @Test(.timeLimit(.minutes(1)), arguments: harnessCases)
  @ZeptosActor func runsTheHarnessCatalogAsNativeZcDoesAndLeavesTheSameFiles(
    _ entry: HarnessCase
  ) async throws {
    let codex = entry.harness == "codex"
    let native = try await Self.harnessRun(entry) { url, work in
      var environment: [String: String?] = [
        "OPENAI_API_KEY": nil, "ZEPTOS_ANTHROPIC_BASE_URL": nil, "ZEPTOS_OPENAI_BASE_URL": nil,
      ]
      if codex {
        environment["ZEPTOS_OPENAI_API_KEY"] = "sk-test"
        environment["ZEPTOS_OPENAI_BASE_URL"] = url
      } else {
        environment["ZEPTOS_CHAT_API_KEY"] = "test-key"
        environment["ZEPTOS_CHAT_BASE_URL"] = "\(url)/v1"
      }
      let stdout = try await Self.zeptos(
        "zeptos", ["exec", "--orchestration", "direct", "--ephemeral", "-m", entry.model, entry.prompt],
        work: work, environment: environment)
      #expect(stdout == "Done.\n")
    }
    let swift = try await Self.harnessRun(entry) { url, work in
      let provider =
        codex
        ? openai(.init(apiKey: "sk-test", baseUrl: url))
        : openaiCompatible(.init(apiKey: "sk-test", baseUrl: "\(url)/v1"))
      let client = try Client.create(
        .init(plugins: [try workspace(.init(root: work))], providers: [provider]))
      let session = try await client.session.create(
        .init(harness: entry.harness, model: entry.model, orchestration: "direct"))
      let finished = try await session.wait(
        requestId: try await session.send(.init(prompt: entry.prompt)).requestId)
      #expect(finished.result?.ok?.message == "Done.")
      await client.dispose()
    }
    Self.same(swift, native)
    // Every call reached a tool of the catalog: no claude workspace text.
    #expect(!native.bodies.joined().contains("No such tool available"))
    if let expected = entry.expected { #expect(swift.bodies.joined().contains(expected)) }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func runsConsecutiveReadsTogetherOnlyWithParallelTools() async throws {
    // One reply with three Read calls. No tool is parallel safe, so without parallel tools each
    // Read is a batch of its own.
    let entry = try #require(Self.cases.first { $0.id == "parallel-signature" })
    let native = try await Self.native(entry)
    var orders: [[String]] = []
    for parallelTools in [false, true] {
      var order: [String] = []
      let sent = try await Self.swift(entry, parallelTools: parallelTools) { events in
        for event in events {
          switch event.payload {
          case let .toolCall(_, callId, _, tool) where tool == "Read":
            order.append("call \(callId)")
          case let .toolResult(callId, _, _, tool) where tool == "Read":
            order.append("result \(callId)")
          default: break
          }
        }
      }
      orders.append(order)
      // The batches change when calls run, not what the model reads.
      Self.same(sent, native)
    }
    #expect(
      orders[0] == [
        "call toolu_01", "result toolu_01", "call toolu_02", "result toolu_02", "call toolu_03",
        "result toolu_03",
      ])
    #expect(Array(orders[1].prefix(3)) == ["call toolu_01", "call toolu_02", "call toolu_03"])
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func retriesAnHTTP500AfterItsWaitAndSendsWhatNativeZcSends() async throws {
    // HTTP 500 `api_error`, then `Done.`, as the golden claude-direct-retry-500 records.
    let entry = Case(
      id: "retry-500", fixture: "zeptos/retry-500.json",
      prompt: "go")
    let native = try await Self.native(entry)
    var retries: [Event.Retrying] = []
    var retried = Date()
    var waited: Double?
    // Seed 0 pins the jitter at 117%.
    let swift = try await Self.swift(entry, retrySeed: 0) { events in
      for event in events {
        switch event.payload {
        case let .modelAttemptRetrying(retry):
          retries.append(retry)
          retried = Date()
        case .assistantDelta where waited == nil:
          waited = Date().timeIntervalSince(retried) * 1000
        default: break
        }
      }
    }
    // Attempt 1 of call 0 waits 500 ms * 117 / 100, the backoff with seed 0's jitter.
    #expect(retries.count == 1)
    let retry = try #require(retries.first)
    #expect(retry.attempt == 1)
    #expect(retry.delayNs == 585_000_000)
    #expect(
      retry.error
        == #"Messages HTTP 500: {"type":"error","error":{"type":"api_error","message":"Internal "#
        + #"server error"},"request_id":"req_zc"}"#)
    #expect(retry.errorClass == "http_server")
    #expect(retry.maxAttempts == 11)
    #expect(retry.modelCallIndex == 0)
    #expect(retry.nextAttempt == 2)
    #expect(!retry.serverRequestedDelay)
    #expect(!retry.throttled)
    // The timer held the second attempt for the delay.
    #expect((waited ?? 0) >= 585)
    #expect(swift.bodies.count == 2)
    #expect(swift.bodies.count == 2 && swift.bodies[1] == swift.bodies[0])
    Self.same(swift, native)
  }
}
