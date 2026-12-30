import Foundation
import Testing

@testable import Zeptos

/// The agent tree restored from a store against native `zeptos exec --resume`, as `restores the tree`
/// in `bindings/ts/src/Tree.test.ts` checks TypeScript's: a run on `agents-wait.json` or
/// `agents-spawn.json` saves its tree, and a second session on the same store answers
/// `agents-restart.json`, which needs the saved agent's id, result, and usage. Both hosts must
/// send the same requests in every session of the second run.
@Suite(.serialized) struct TreeRestore {
  init() { Scenario.pin() }

  static let zeptos = "\(HandServers.repository)/zig-out/bin/zeptos"

  /// Each session's request bodies in `record`, in the order it sent them, with the working
  /// directory and the date named and `metadata`, which names the session, removed. Sessions run
  /// at once, so the list is sorted, not in arrival order.
  static func sessions(_ record: String, _ work: String) throws -> [String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: record).sorted {
      Int($0.dropFirst(4).dropLast(5)) ?? 0 < Int($1.dropFirst(4).dropLast(5)) ?? 0
    }
    var order: [String] = []
    var bySession: [String: [JSON]] = [:]
    for name in names {
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(record)/\(name)"))
      let text = Scenario.undated(try JSON.parse([UInt8](data))["body"]?.string ?? "")
      let body = try JSON.parse(Array(text.replacingOccurrences(of: work, with: "<workdir>").utf8))
      let user = body["metadata"]?["user_id"]?.string ?? ""
      let session = (try? JSON.parse(Array(user.utf8)))?["session_id"]?.string ?? ""
      if bySession[session] == nil { order.append(session) }
      bySession[session, default: []].append(
        .object((body.entries ?? []).filter { $0.0 != "metadata" }.map { ($0.0, $0.1) }))
    }
    return order.map { Scenario.spawnSessions(JSON.array(bySession[$0]!).text) }.sorted()
  }

  /// Native `zeptos exec --max-depth 2` with `args` in `work` on `script`. Returns its stdout, its
  /// stderr, and the directory where the mock recorded its requests.
  @ZeptosActor static func native(_ script: String, _ args: [String], work: String) async throws
    -> (stdout: String, stderr: String, record: String)
  {
    let record = try HandServers.temporary("zeptos-tree-rec-")
    let mock = try Scenario.Mock(fixture: "zeptos/\(script)", mode: "script", record: record)
    defer { mock.close() }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: zeptos)
    process.arguments =
      ["exec", "--orchestration", "direct", "-m", "custom-claude", "--max-depth", "2"] + args
    process.currentDirectoryURL = URL(fileURLWithPath: work)
    var environment = ProcessInfo.processInfo.environment
    environment["ZEPTOS_ANTHROPIC_API_KEY"] = "sk-replay"
    environment["ZEPTOS_ANTHROPIC_BASE_URL"] = mock.url
    process.environment = environment
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let errors = Task {
      try await HandServers.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
    }
    let out = try await HandServers.finish(process, stdout)
    let err = String(decoding: try await errors.value, as: UTF8.self)
    #expect(process.terminationStatus == 0, "\(err)")
    return (String(decoding: out, as: UTF8.self), err, record)
  }

  /// One Swift session with agents on `store` that sends `prompt` on `script` and settles.
  /// Returns the root's messages and the directory where the mock recorded its requests.
  @ZeptosActor static func swift(
    _ script: String, store: Store, work: String, id: String? = nil, prompt: String = "ping",
    requestId: String = "r1"
  ) async throws -> (messages: [String], record: String, id: String) {
    let record = try HandServers.temporary("zeptos-tree-rec-")
    let mock = try Scenario.Mock(fixture: "zeptos/\(script)", mode: "script", record: record)
    defer { mock.close() }
    let client = try Client.create(
      .init(
        plugins: [try workspace(.init(root: work))],
        providers: [anthropic(.init(apiKey: "sk-replay", baseUrl: mock.url))], store: store))
    let session = try await client.session.create(
      .init(id: id, maxDepth: 2, model: "custom-claude", orchestration: "direct"))
    var messages: [String] = []
    session.on(.request) { request in
      if let message = request.result?.ok?.message { messages.append(message) }
    }
    _ = try await session.send(.init(prompt: prompt, requestId: requestId))
    try await session.settle()
    let opened = session.id
    await client.dispose()
    return (messages, record, opened)
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [("agents-wait.json", "Waiting.\nWaited.\n"), ("agents-spawn.json", "Waiting.\nDone.\n")])
  @ZeptosActor func restoresTheTreeASavedRunHeldAsZcResumeDoes(script: String, first: String)
    async throws
  {
    let work = try HandServers.temporary("zeptos-tree-work-")
    let home = try HandServers.temporary("zeptos-tree-home-")
    let once = try await Self.native(script, ["--home", home, "ping"], work: work)
    let id = once.stderr.firstMatch(of: /zeptos: session (\S+)/).map { String($0.output.1) } ?? ""
    let again = try await Self.native(
      "agents-restart.json", ["--home", home, "--resume", id, "again"], work: work)
    #expect(once.stdout == first)
    #expect(again.stdout == "Waiting again.\nWaited again.\n")

    let store = Store.memory()
    let ours = try await Self.swift(script, store: store, work: work)
    let resumed = try await Self.swift(
      "agents-restart.json", store: store, work: work, id: ours.id, prompt: "again",
      requestId: "r2")

    #expect(ours.messages.map { "\($0)\n" }.joined() == first)
    #expect(resumed.messages == ["Waiting again.", "Waited again."])
    HandPlugins.same(
      try Self.sessions(resumed.record, work), try Self.sessions(again.record, work))
    for dir in [work, home, once.record, again.record, ours.record, resumed.record] {
      try? FileManager.default.removeItem(atPath: dir)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsEachAgentToTheUrlThatItsProviderRoutesItsModelTo() async throws {
    let lead = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: nil)
    let records = try (0..<2).map { _ in try HandServers.temporary("zeptos-tree-rec-") }
    let mocks = try records.map {
      try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: $0)
    }
    let urls = ["custom-first": mocks[0].url, "custom-second": mocks[1].url]
    let split = Provider.from(
      baseUrl: "http://unrouted.test", id: "split", transport: http(),
      route: { model, _ in urls[model].map { Provider.Route(baseUrl: $0, harness: "claude") } })
    let client = try Client.create(
      .init(providers: [anthropic(.init(apiKey: "sk-replay", baseUrl: lead.url)), split]))
    let session = try await client.session.create(
      .init(maxDepth: 1, model: "custom-claude", orchestration: "direct"))
    for model in ["custom-first", "custom-second"] {
      let child = try await session.child.create(
        prompt: "Say hello.", completion: .host, model: model, provider: "split")
      let task = try await session.child.wait(id: child.id, requestId: "agent-task")
      #expect(task.result?.ok?.message == "Hello from zeptos.")
    }
    await #expect(throws: Session.InvalidOptionError.self) {
      _ = try await session.child.create(prompt: "Say hello.", model: "other", provider: "split")
    }
    await client.dispose()
    for (record, model) in zip(records, ["custom-first", "custom-second"]) {
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(record)/req-0.json"))
      let body = try JSON.parse([UInt8](data))["body"]?.string ?? ""
      #expect(try JSON.parse(Array(body.utf8))["model"]?.string == model)
      try? FileManager.default.removeItem(atPath: record)
    }
    for mock in mocks + [lead] { mock.close() }
  }
}
