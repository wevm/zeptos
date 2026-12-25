import Foundation
import Testing

@testable import Zeptos

/// What ARC frees after a client and its session finish a turn and are disposed. Swift has no
/// garbage collector, so a reference cycle that the TypeScript package's collector breaks keeps
/// a Swift session, its requests, and its client alive.
@Suite(.serialized) struct Lifetime {
  @ZeptosActor final class Started {
    var count = 0
    let all = Future<Void>()
  }

  @ZeptosActor final class Refs {
    weak var client: Client?
    weak var session: Session?
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func disposedClientAndSessionAreFreed() async throws {
    try await expectFreed(plugins: [])
  }

  /// The `mcp()` plugin listens for its session's close, and the listener must not hold the
  /// session, which holds the listener.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sessionWithMcpServersIsFreed() async throws {
    let fixture = Scenario.root.appendingPathComponent("tests/fixtures/mcp/everything-stdio.json")
    let command = Scenario.root.appendingPathComponent("zig-out/bin/zeptos-mock").path
    try await expectFreed(plugins: [
      mcp(.init(servers: [.init(args: ["mcp", fixture.path], command: command, name: "e")]))
    ])
  }

  /// A stdio MCP server that ignores the end of its stdin and SIGTERM ends with its session.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func stubbornMcpServerIsKilled() async throws {
    let fixture = Scenario.root.appendingPathComponent("tests/fixtures/mcp/silent-stdio.json")
    let mock = Scenario.root.appendingPathComponent("zig-out/bin/zeptos-mock").path
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("zeptos-mcp-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    let script =
      "trap '' TERM; echo $$ > \"$2\"; \"$0\" mcp \"$1\"; while :; do sleep 0.2; done"
    let server = Mcp.Server(
      args: ["-c", script, mock, fixture.path, file.path], command: "sh", name: "stubborn")
    let client = try Client.Lite.create(
      .init(plugins: [mcp(.init(servers: [server]))], providers: [anthropic()]))
    _ = try await client.session.create(.init(orchestration: "direct"))
    let text = try String(contentsOf: file, encoding: .utf8)
    let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == 0)

    await client.dispose()
    for _ in 0..<1000 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(kill(pid, 0) != 0)
  }

  /// A voice released before it ends frees itself and its native conversation, and its session
  /// listeners hold neither.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func abandonedVoiceIsFreed() async throws {
    final class Ref { weak var voice: Voice? }
    let ref = Ref()
    let client = try Client.Lite.create(.init(plugins: [voice()], providers: [anthropic()]))
    let session = try await client.session.create(.init(orchestration: "direct"))
    try await {
      let created = try await session.actions("voice", as: VoicePlugin.Actions.self)!.create()
      created.receive(#"{"type":"session.started"}"#)
      ref.voice = created
    }()
    for _ in 0..<200 where ref.voice != nil { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(ref.voice == nil)
    await client.dispose()
  }

  /// A hand server that listened and closed frees itself, and with it the workspace it ran on.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func closedHandServerIsFreed() async throws {
    final class Ref { weak var server: HandServer? }
    let ref = Ref()
    try await {
      let server = try await HandServer.create(
        .init(listen: "127.0.0.1:0", root: FileManager.default.temporaryDirectory.path, token: "t"))
      await server.close()
      ref.server = server
    }()
    for _ in 0..<200 where ref.server != nil { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(ref.server == nil)
  }

  /// A hand server that cannot bind its address throws `EADDRINUSE` and frees what it opened,
  /// and the next one on the same root starts.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func handServerOnABusyAddressThrows() async throws {
    let root = FileManager.default.temporaryDirectory.path
    let first = try await HandServer.create(.init(listen: "127.0.0.1:0", root: root, token: "t"))
    let busy = "127.0.0.1:\(first.address?.port ?? 0)"
    for _ in 0..<3 {
      await #expect {
        _ = try await HandServer.create(.init(listen: busy, root: root, token: "t"))
      } throws: { ($0 as? HandServer.ListenError)?.code == "EADDRINUSE" }
    }
    await first.close()
    // Another test may take the closed port at once, so the next server binds a fresh one.
    let next = try await HandServer.create(.init(listen: "127.0.0.1:0", root: root, token: "t"))
    await next.close()
  }

  /// Runs a turn on a client with `plugins`, disposes both, and expects ARC to free them.
  @ZeptosActor func expectFreed(plugins: [Plugin]) async throws {
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "replay", record: "/tmp/zeptos-lifetime-swift")
    defer { mock.close() }
    let refs = Refs()
    try await {
      let client = try Client.Lite.create(
        .init(
          plugins: plugins, providers: [anthropic(.init(apiKey: "test-key", baseUrl: mock.url))]))
      let session = try await client.session.create(.init(id: "s", orchestration: "direct"))
      let request = try await session.send(.init(prompt: "ping", requestId: "r1"))
      #expect(try await session.wait(requestId: request.requestId).status == .completed)
      await session.dispose()
      await client.dispose()
      refs.client = client
      refs.session = session
    }()
    // Tasks the engine started may hold it until they end, so the wait is bounded, not exact.
    for _ in 0..<200 where refs.client != nil || refs.session != nil {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(refs.session == nil)
    #expect(refs.client == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func cancelledConsumerReleasesItsListeners() async throws {
    let mock = try Scenario.Mock(
      fixture: "zeptos/tool-wide.json", mode: "replay", record: "/tmp/zeptos-lifetime-swift")
    defer { mock.close() }
    // A tool that waits for its signal keeps the request open while the consumer stops. Once all
    // 16 calls that the cap admits started, the session publishes nothing until the cancel.
    let started = Started()
    let hang = Plugin.from(
      id: "a",
      config: { _ in
        Plugin.Configuration(
          tools: [Plugin.Tool(description: "w", inputSchema: .object([("type", "object")]), name: "weather")])
      },
      ops: Plugin.Ops(tool: { _, call in
        started.count += 1
        if started.count == 16 { started.all.resolve(()) }
        await call.signal.wait()
        return "stopped"
      }))
    let client = try Client.Lite.create(
      .init(
        parallelTools: true, plugins: [hang], providers: [anthropic(.init(apiKey: "test-key", baseUrl: mock.url))]))
    let session = try await client.session.create(.init(id: "s", orchestration: "direct"))
    let before = session.listenerCount(.events)
    let request = try await session.send(.init(prompt: "go", requestId: "r1"))
    let consumer = Task { @ZeptosActor in
      for try await _ in try session.events(.init(requestId: request.requestId)) {}
    }
    await started.all.value
    #expect(session.listenerCount(.events) == before + 1)
    consumer.cancel()
    for _ in 0..<200 where session.listenerCount(.events) > before {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(session.listenerCount(.events) == before)
    // The running calls end only on a cancel, which dispose waits for.
    _ = try await session.cancel()
    await client.dispose()
  }
}
