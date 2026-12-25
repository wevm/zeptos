import Foundation
import Testing
import Zeptos

/// Sessions that several devices share: clients with `remote` on `zeptos serve` over real HTTP, with
/// requests lost, a device that restarts, and a brain on a device. The cases follow
/// `bindings/ts/src/internal/Follow.test.ts`.
@Suite struct SharedSessions {
  /// A running `zeptos serve` on its own directory, whose brain sends its calls to `provider`.
  final class Server {
    let directory: URL
    let url: String
    private let process = Process()

    init(provider: String?) throws {
      directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("zeptos-serve-\(UUID().uuidString)")
      let work = directory.appendingPathComponent("work")
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
      process.executableURL = URL(
        fileURLWithPath: ProcessInfo.processInfo.environment["ZEPTOS"]
          ?? Scenario.root.appendingPathComponent("zig-out/bin/zeptos").path)
      process.arguments = [
        "serve", "--listen", "127.0.0.1:0", "--token", "t", "--orchestration", "direct",
        "--home", directory.appendingPathComponent("home").path, "-C", work.path,
      ] + (provider == nil ? ["--no-brain"] : [])
      process.environment = ProcessInfo.processInfo.environment.merging([
        "ZEPTOS_ANTHROPIC_API_KEY": "fixture", "ZEPTOS_ANTHROPIC_BASE_URL": provider ?? "",
      ]) { $1 }
      let output = Pipe()
      process.standardOutput = output
      try process.run()
      var line: [UInt8] = []
      while let byte = try output.fileHandleForReading.read(upToCount: 1)?.first, byte != 10 {
        line.append(byte)
      }
      let port = try JSON.parse(line)["port"]?.int
      url = "http://127.0.0.1:\(try #require(port))"
    }

    func close() {
      let pid = process.processIdentifier
      kill(pid, SIGKILL)
      var status: Int32 = 0
      for _ in 0..<1000 where waitpid(pid, &status, WNOHANG) == 0 { usleep(10_000) }
      try? FileManager.default.removeItem(at: directory)
    }
  }

  /// A network that forwards each request, and loses those `lose` names.
  @ZeptosActor final class Network {
    var lose: (Transport.Request) -> Bool = { _ in false }
    var sends = 0

    func options(_ server: Server) -> Store.RemoteOptions {
      let real = http()
      return .init(
        headers: { Headers([("authorization", "Bearer t")]) },
        transport: .from { request in
          if request.url.contains("/send") { self.sends += 1 }
          if self.lose(request) { throw BaseError("The network is down.") }
          return try await real.request(request)
        }, url: server.url)
    }
  }

  @ZeptosActor private static func device(
    _ server: Server, network: Network? = nil, plugins: [Plugin] = [],
    providers: [Provider] = [], store: Store? = nil, tap: (@ZeptosActor (String) -> Void)? = nil
  ) throws -> Client {
    let access = (network ?? Network()).options(server)
    let channel = relay(access)
    let tapped = Channel.from(
      publish: channel.publish,
      subscribe: { topic, listener in
        channel.subscribe(topic) { data in
          tap?(data)
          listener(data)
        }
      })
    return try Client.create(
      .init(
        channel: tapped, defaults: [], plugins: plugins, providers: providers,
        remote: .remote(access), store: store ?? .memory()))
  }

  /// Returns once `event` of `session` satisfies `when`, or after 20 s, which fails the test.
  @ZeptosActor private static func until<Value: Sendable>(
    _ session: Session, _ event: EventKey<Session.EventMap, Value>,
    _ when: @escaping @ZeptosActor (Value) -> Bool
  ) -> Task<Bool, Never> {
    let (stream, heard) = AsyncStream<Bool>.makeStream()
    session.on(event) { if when($0) { heard.yield(true) } }
    let deadline = Task {
      try await Task.sleep(nanoseconds: 20_000_000_000)
      heard.yield(false)
    }
    return Task {
      defer { deadline.cancel() }
      for await value in stream { return value }
      return false
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func showsAnInputAtOnceAndFollowsTheTurnTheServerRuns() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let network = Network()
    let phone = try Self.device(server, network: network)
    let mac = try Self.device(server)
    let session = try await phone.session.create(.init(id: "s1"))
    let other = try await mac.session.create(.init(id: "s1"))
    let seen = Self.until(other, .request) { $0.status == .completed }

    let request = try await session.send(
      .init(meta: .object([("user", "ana")]), prompt: "ping", requestId: "r1"))
    #expect(request == .init(requestId: "r1", status: .pending))
    #expect(session.pending().map(\.prompt) == ["ping"])
    let finished = try await session.wait(requestId: "r1")
    #expect(finished.result?.ok?.message == "Hello from zeptos.")
    #expect(session.pending().isEmpty)
    #expect(await seen.value)
    #expect(other.get(requestId: "r1") == finished)

    #expect(try await phone.session.list().map(\.id) == ["s1"])

    // The device reads its copies without a network.
    network.lose = { _ in true }
    let history = try await session.history()
    #expect(
      history.events.map(\.type) == [
        "input.accepted", "run.started", "assistant.message", "run.completed",
      ])
    #expect(try await phone.session.list().map(\.id) == ["s1"])
    await phone.dispose()
    await mac.dispose()
    #expect(mock.refused.isEmpty)
  }

  /// Another device shows a reply while the model writes it. The model stalls after its first
  /// word, since a finished message on another connection may overtake the words before it.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func showsAReplyOnAnotherDeviceWhileTheModelWritesIt() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/stall.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let phone = try Self.device(server)
    var heard = 0
    let mac = try Self.device(server, tap: { _ in heard += 1 })
    let session = try await phone.session.create(.init(id: "s1"))
    let other = try await mac.session.create(.init(id: "s1"))
    var live = ""
    other.on(.live) { events in
      for event in events {
        if case .assistantDelta(let text) = event.payload { live += text.text }
      }
    }
    // A channel loses what no one subscribed to yet, so messages without a delta find out when.
    let probe = relay(Network().options(server))
    for _ in 0..<1000 where heard == 0 {
      try await probe.publish("sessions/s1/live", #"{"deltas":[],"from":"probe"}"#)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    try #require(heard > 0)
    let request = try await session.send(.init(prompt: "ping"))
    for _ in 0..<1000 where live != "Hello" { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(live == "Hello")
    _ = try await session.cancel(requestId: request.requestId)
    #expect(try await session.wait(requestId: request.requestId).status == .cancelled)
    await phone.dispose()
    await mac.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func keepsAnInputOverARestartWithoutANetworkAndRunsItOnce() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let store = Store.memory()
    let network = Network()
    network.lose = { _ in true }
    let before = try Self.device(server, network: network, store: store)
    let first = try await before.session.create(.init(id: "s1"))
    _ = try await first.send(.init(prompt: "ping", requestId: "r1"))
    await before.dispose()

    let after = try Self.device(server, network: network, store: store)
    let session = try await after.session.create(.init(id: "s1"))
    #expect(session.pending().map(\.prompt) == ["ping"])
    #expect(session.get(requestId: "r1")?.status == .pending)
    let online = Self.until(session, .connection) { $0 == .online }
    // The first send is lost, so the device sends again.
    let sent = network.sends
    network.lose = { $0.url.contains("/send") && network.sends == sent + 1 }
    #expect(await online.value)
    #expect(try await session.wait(requestId: "r1").status == .completed)
    #expect(network.sends >= sent + 2)
    // `hello.json` holds one exchange, so a second run would fail.
    try await session.settle()
    let types = try await session.history().events.map(\.type)
    #expect(types.filter { $0 == "run.completed" }.count == 1)
    await after.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func takesBackAnInputWithoutANetworkAndRunsOnlyTheOthers() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let network = Network()
    network.lose = { _ in true }
    let phone = try Self.device(server, network: network)
    let session = try await phone.session.create(.init(id: "s1"))
    _ = try await session.send(.init(prompt: "wrong", requestId: "r1"))
    _ = try await session.send(.init(prompt: "ping", requestId: "r2"))
    _ = try await session.cancel(requestId: "r1")
    let taken = try await session.wait(requestId: "r1")
    #expect(taken.status == .cancelled)
    #expect(taken.result?.error == "cancelled")
    #expect(session.pending().map(\.prompt) == ["ping"])

    // No server takes a prompt this long, so it never holds back the one that waits.
    let long = String(repeating: "a", count: (16 << 20) + 1)
    do {
      _ = try await session.send(.init(prompt: long))
      Issue.record("A prompt over 16 MiB was kept.")
    } catch let error as Session.CommandError { #expect(error.code == "too-large") }

    network.lose = { _ in false }
    // `hello.json` holds one exchange, so a second run would fail.
    #expect(try await session.wait(requestId: "r2").status == .completed)
    try await session.settle()
    #expect(Set(try await session.history().events.map(\.requestId)) == ["r2"])
    await phone.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func runsTheSessionOnADeviceWithAProviderAndCancelsItFromAnother() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/tool.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: nil)
    defer { server.close() }
    let (started, start) = AsyncStream<Void>.makeStream()
    let weather = tools(
      .init(
        call: { call in
          start.yield()
          await call.signal.wait()
          return "Sunny, 21C"
        },
        definitions: [
          .init(
            description: "Returns the weather in a city.", effect: "none",
            inputSchema: .object([("type", "object")]), name: "weather")
        ]))
    let mac = try Self.device(
      server, plugins: [weather],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))])
    let phone = try Self.device(server)
    let brain = try await mac.session.create(.init(id: "s1"))
    let session = try await phone.session.create(.init(id: "s1"))
    let request = try await session.send(.init(prompt: "Weather in Paris?"))
    for await _ in started { break }
    _ = try await session.cancel(requestId: request.requestId)
    #expect(try await session.wait(requestId: request.requestId).status == .cancelled)
    // Only the process that runs the session takes a command of its engine.
    await #expect(throws: Session.CommandError.self) { _ = try await session.compact() }
    let ended = try await brain.wait(requestId: request.requestId)
    #expect(ended.status == .cancelled)
    await phone.dispose()
    await mac.dispose()
  }

  /// Appends `row` where `scope` ends, and returns its position plus one.
  @ZeptosActor private static func append(_ store: Store, _ scope: String, _ row: String)
    async throws -> Int
  {
    while true {
      let at = try await store.read(scope, 0, 256).count
      do { try await store.append(scope, at, [row]) } catch is Store.ConflictError { continue }
      return at + 1
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func runsNoInputThatItsBrainRefusedForAnotherProcessOfTheDevice() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/two-turns.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: nil)
    defer { server.close() }
    let remote = Store.remote(Network().options(server))
    let store = Store.memory()
    let lease = "inbox/pending/s1"
    var armed = false
    let local = Store.from(
      append: store.append, appendFenced: store.appendFenced, follow: store.follow,
      read: { scope, from, limit in
        let rows = try await store.read(scope, from, limit)
        if scope != lease || !armed { return rows }
        armed = false
        // The device still holds its lease in `rows`. Another process takes it before they arrive.
        let until = Int(Date().timeIntervalSince1970 * 1000) + 1000
        _ = try await Self.append(store, lease, #"{"lease":"other","open":[],"until":\#(until)}"#)
        // Its message for the same input is one that the brain refuses.
        let message = #"{"msg":{"request_id":"r1","type":"send"}}"#
        let seq = try await Self.append(remote, "inbox/s1", message)
        let answer = #"{"answer":\#(seq),"text":"invalid-command"}"#
        for _ in 0..<1000 {
          if try await remote.read("inbox/s1", 0, 256).contains(answer) { break }
          try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(try await remote.read("inbox/s1", 0, 256).contains(answer))
        let refusal = #"{"refuse":1,"code":"invalid-command"}"#
        _ = try await Self.append(store, "pending/s1", refusal)
        return rows
      })
    let mac = try Self.device(
      server, providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: local)
    let session = try await mac.session.create(.init(id: "s1"))
    // Only the process that runs the session takes a change of its settings.
    for _ in 0..<1000 {
      do { try await session.settings(.init()) } catch is Session.CommandError {
        try await Task.sleep(nanoseconds: 10_000_000)
        continue
      }
      break
    }
    armed = true
    _ = try await session.send(.init(prompt: "ping", requestId: "r1"))
    let refused = try await session.wait(requestId: "r1")
    #expect(refused.status == .failed)
    #expect(refused.result?.error == "invalid-command")
    _ = try await session.send(.init(prompt: "ping", requestId: "r2"))
    #expect(try await session.wait(requestId: "r2").status == .completed)
    #expect(!(try await remote.read("log/s1", 0, 256).joined().contains(#""r1""#)))
    await mac.dispose()
  }

  @Test @ZeptosActor func refusesAStoreThatCannotCheckALeaseAsItAppends() async throws {
    let fenced = Store.memory()
    let plain = Store.from(append: fenced.append, read: fenced.read)
    for (remote, store) in [(plain, fenced), (fenced, plain)] {
      let client = try Client.create(
        .init(defaults: [], plugins: [], providers: [], remote: remote, store: store))
      await #expect(throws: Session.InvalidOptionError.self) {
        _ = try await client.session.create(.init(id: "s1"))
      }
      await client.dispose()
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func followsAnAppScope() async throws {
    let server = try Server(provider: nil)
    defer { server.close() }
    let client = try Self.device(server)
    let remote = Store.remote(Network().options(server))
    try await remote.append("app/threads", 0, [#"{"title":"a"}"#])
    var titles: [String] = []
    for try await rows in try client.follow(scope: "app/threads") {
      titles += rows
      if titles.count == 2 { break }
      try await remote.append("app/threads", 1, [#"{"title":"b"}"#])
    }
    #expect(titles == [#"{"title":"a"}"#, #"{"title":"b"}"#])
    #expect(try await client.store.read("app/threads", 0, 10) == titles)
    await #expect(throws: Store.ConflictError.self) {
      try await remote.append("app/threads", 0, ["x"])
    }
    await client.dispose()
  }
}
