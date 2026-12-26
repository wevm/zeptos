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

  /// The base64 of `length` bytes that no two offsets share.
  private static func file(_ length: Int) -> String {
    Data((0..<length).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 24) })
      .base64EncodedString()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsAFileAheadOfItsPromptAndReadsItOnAnotherDevice() async throws {
    let record = FileManager.default.temporaryDirectory
      .appendingPathComponent("zeptos-file-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: record) }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "replay", record: record.path)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let network = Network()
    var calls: [String] = []
    // The network goes after the first row.
    network.lose = { request in
      if request.method == "POST" { calls.append(String(request.url.split(separator: "/").last!)) }
      return calls.filter { $0 == "append" }.count > 1
    }
    let store = Store.memory()
    let before = try Self.device(server, network: network, store: store)
    let first = try await before.session.create(.init(id: "s1"))
    // Four rows: three of 512 KiB, and a rest.
    let data = Self.file(1_200_000)
    _ = try await first.send(
      .init(
        attachments: [.init(data: data, mediaType: "image/png")], prompt: "ping",
        requestId: "r1"))
    for _ in 0..<1000 where calls.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(first.pending().map(\.prompt) == ["ping"])
    await before.dispose()
    #expect(!calls.contains { $0.hasPrefix("send") })

    calls = []
    network.lose = { request in
      if request.method == "POST" { calls.append(String(request.url.split(separator: "/").last!)) }
      return false
    }
    let after = try Self.device(server, network: network, store: store)
    let session = try await after.session.create(.init(id: "s1"))
    #expect(try await session.wait(requestId: "r1").status == .completed)
    // The row that the server held stays, and the prompt follows the last one.
    let moves = calls.map { $0.split(separator: "?")[0] }.filter { $0 != "wake" }
    #expect(moves == ["append", "append", "append", "send"])
    let sent = try JSON.parse(
      Array(Data(contentsOf: record.appendingPathComponent("req-0.json"))))
    #expect(sent["body"]?.string?.contains(data) == true)

    let copy = Store.memory()
    let lost = Network()
    let mac = try Self.device(server, network: lost, store: copy)
    let other = try await mac.session.create(.init(id: "s1"))
    var named: String?
    for _ in 0..<1000 where named == nil {
      for event in try await other.history().events {
        if case .inputAccepted(let input) = event.payload { named = input.attachments[0].sha256 }
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let sha256 = try #require(named)
    #expect(try await copy.read("file/s1/\(sha256)", 0, 9).isEmpty)
    #expect(try await other.file(sha256: sha256) == data)
    lost.lose = { _ in true }
    #expect(try await other.file(sha256: sha256) == data)
    #expect(try await other.file(sha256: "../s2") == nil)
    await after.dispose()
    await mac.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func refusesFilesThatDifferFromTheirDigestAreNoBase64OrAreTooLarge() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: nil)
    defer { server.close() }
    let providers = [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))]
    let mac = try Self.device(server, providers: providers)
    let session = try await mac.session.create(.init(id: "s1"))
    for (data, code) in [
      ("iVBORw", "invalid-command"), (String(repeating: "A", count: 31 << 20), "too-large"),
    ] {
      do {
        _ = try await session.send(
          .init(attachments: [.init(data: data, mediaType: "image/png")], prompt: "ping"))
        Issue.record("A prompt with \(code) was kept.")
      } catch let error as Session.CommandError { #expect(error.code == code) }
    }
    // The brain on this device writes its journal to the server, which takes no row this long.
    let large = try await session.send(
      .init(attachments: [.init(data: Self.file(10_000_000), mediaType: "image/png")], prompt: "ping"))
    #expect(try await session.wait(requestId: large.requestId).result?.error == "too-large")
    let small = try await session.send(
      .init(attachments: [.init(data: Self.file(30), mediaType: "image/png")], prompt: "ping"))
    #expect(try await session.wait(requestId: small.requestId).status == .completed)
    // A client of another make claims a smaller size than its file has.
    var sha256 = ""
    for event in try await session.history().events {
      if case .inputAccepted(let input) = event.payload { sha256 = input.attachments[0].sha256 }
    }
    let remote = Store.remote(Network().options(server))
    let file = #"{"bytes":29,"media_type":"image/png","sha256":"\#(sha256)"}"#
    let command = #"{"attachments":[\#(file)],"request_id":"r0","text":"ping","type":"send"}"#
    let seq = try #require(try await remote.send?("s1", command, nil))
    let refused = #"{"answer":\#(seq),"text":"invalid-command"}"#
    var rows: [String] = []
    for _ in 0..<1000 where !rows.contains(refused) {
      rows = try await remote.read("inbox/s1", 0, 256)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(rows.contains(refused))
    await mac.dispose()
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

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func promptsAnAgentFromAnotherDeviceAndFollowsItsTurn() async throws {
    let mock = try Scenario.Mock(
      fixture: "zeptos/agents-host-message.json", mode: "script", record: nil)
    defer { mock.close() }
    let server = try Server(provider: nil)
    defer { server.close() }
    let mac = try Self.device(
      server, plugins: [try workspace(.init(root: server.directory.path))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))])
    var live = ""
    var joined = false
    let phone = try Self.device(server, tap: { data in
      guard let deltas = (try? JSON.parse(data))?["deltas"]?.array else { return }
      joined = joined || deltas.isEmpty
      for event in deltas.compactMap({ $0["event"] }) where event["request_id"]?.string == "bye" {
        live += event["payload"]?["text"]?.string ?? ""
      }
    })
    var agents: Set<String> = []
    let brain = try await mac.session.create(
      .init(id: "s1", maxDepth: 2, model: "custom-claude", orchestration: "direct"))
    brain.on(.child) { agents.insert($0.sessionId) }
    let session = try await phone.session.create(.init(id: "s1"))
    let first = try await session.send(.init(prompt: "ping"))
    #expect(try await session.wait(requestId: first.requestId).status == .completed)

    let id = try #require(agents.first)
    let agent = try await phone.session.create(.init(id: id, inbox: false))
    let ended = Self.until(agent, .request) { $0.requestId == "bye" }
    // A channel loses what no one subscribed to yet, so messages without a delta find out when.
    let probe = relay(Network().options(server))
    for _ in 0..<1000 where !joined {
      try await probe.publish("sessions/\(id)/live", #"{"deltas":[],"from":"probe"}"#)
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let sent = try await session.child.send(id: 1, prompt: "Now say bye.", requestId: "bye")
    #expect(sent.requestId == "bye" && sent.status == .queued)
    #expect(await ended.value)
    #expect(agent.get(requestId: "bye")?.result?.ok?.message == "Said bye.")
    // The log can overtake the last deltas, which travel on another connection.
    for _ in 0..<1000 where live != "Said bye." { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(live == "Said bye.")
    #expect(try await agent.history().events.last?.requestId == "bye")

    // The same prompt again runs nothing, and another one under its id is refused.
    #expect(
      try await session.child.send(id: 1, prompt: "Now say bye.", requestId: "bye").requestId
        == "bye")
    await #expect(throws: Session.CommandError.self) {
      _ = try await session.child.send(id: 1, prompt: "Stay.", requestId: "bye")
    }
    await #expect(throws: Session.UnknownChildError.self) {
      _ = try await session.child.send(id: 9, prompt: "Hello?")
    }
    await #expect(throws: Session.CommandError.self) {
      _ = try await agent.send(.init(prompt: "x", requestId: "host-message-id-x"))
    }
    await phone.dispose()
    await mac.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func keepsTheModelThatAnotherDeviceSwitchedToUntilItsHostNamesAnother()
    async throws
  {
    let mock = try Scenario.Mock(fixture: "anthropic/two-turns.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: nil)
    defer { server.close() }
    let phone = try Self.device(server)
    let session = try await phone.session.create(.init(id: "s1"))
    /// The model that the session runs on, once a new process opened it on `model`.
    func turn(_ model: String, _ switched: String? = nil) async throws -> String? {
      let mac = try Self.device(
        server, providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))])
      _ = try await mac.session.create(.init(id: "s1", model: model))
      if let switched {
        try await session.settings(.init(model: switched))
        await mac.dispose()
        return nil
      }
      // A lead may use the prefix that marks an agent's prompts.
      let requestId = "host-message-id-\(model)"
      _ = try await session.send(.init(prompt: "ping", requestId: requestId))
      let ended = try await session.wait(requestId: requestId)
      #expect(try await session.history().events.last?.requestId == requestId)
      await mac.dispose()
      return ended.result?.ok?.model
    }
    _ = try await turn("claude-opus-5-5", "claude-sonnet-5-5")
    #expect(try await turn("claude-opus-5-5") == "claude-sonnet-5-5")
    #expect(try await turn("claude-haiku-5-5") == "claude-haiku-5-5")
    // The host's first model again does not bring the old switch back.
    _ = try await turn("claude-opus-5-5", "claude-opus-5-5")
    let remote = Store.remote(Network().options(server))
    #expect(
      try await remote.read("model/s1", 0, 9) == [
        #"{"model":"claude-sonnet-5-5","over":"claude-opus-5-5"}"#,
        #"{"model":"claude-haiku-5-5","over":"claude-haiku-5-5"}"#,
        #"{"model":"claude-opus-5-5","over":"claude-opus-5-5"}"#,
      ])
    await phone.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func endsARepeatedModelSwitchOnlyWithTheRowOfTheFirst() async throws {
    let store = Store.memory()
    let fenced = try #require(store.appendFenced)
    let slow = Store.from(
      append: store.append,
      appendFenced: { scope, expected, rows, fence in
        if scope.hasPrefix("model/") {
          try await Task.sleep(nanoseconds: 50_000_000)
          throw BaseError("The store is down.")
        }
        try await fenced(scope, expected, rows, fence)
      }, read: store.read)
    let client = try Client.create(
      .init(defaults: [], providers: [anthropic(.init(apiKey: "fixture"))], store: slow))
    let session = try await client.session.create(.init(id: "s1"))
    let first = Task { try await session.settings(.init(model: "claude-sonnet-5-5")) }
    await #expect(throws: Session.ClosedError.self) {
      try await session.settings(.init(model: "claude-sonnet-5-5"))
    }
    await #expect(throws: Session.ClosedError.self) { try await first.value }
    await client.dispose()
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
    // Only the process that runs the session closes its agents.
    for _ in 0..<1000 {
      do { try session.child.close(id: 9) } catch is Session.CommandError {
        try await Task.sleep(nanoseconds: 10_000_000)
        continue
      } catch is Session.UnknownChildError {}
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

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func keepsAnInputThatAnotherProcessAddsWhileTheLastOneEnds() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try Server(provider: mock.url)
    defer { server.close() }
    let network = Network()
    let memory = Store.memory()
    let fenced = try #require(memory.appendFenced)
    let add = #"{"add":{"type":"send","request_id":"r2","steer":false,"text":"next"}}"#
    var added = false
    let store = Store.from(
      append: memory.append,
      appendFenced: { scope, expected, rows, fence in
        if !added && rows[0].hasPrefix(#"{"drop":"#) {
          added = true
          network.lose = { _ in true }
          try await memory.append(scope, expected, [add])
        }
        try await fenced(scope, expected, rows, fence)
      }, follow: memory.follow, read: memory.read)
    let phone = try Self.device(server, network: network, store: store)
    let session = try await phone.session.create(.init(id: "s1"))
    _ = try await session.send(.init(prompt: "ping", requestId: "r1"))
    let drop = #"{"drop":1}"#
    for _ in 0..<1000 where !(try await memory.read("pending/s1", 0, 9).contains(drop)) {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(try await memory.read("pending/s1", 0, 9).contains(drop))
    await phone.dispose()
    let next = try Self.device(server, network: network, store: store)
    let again = try await next.session.create(.init(id: "s1"))
    #expect(again.pending().map(\.prompt) == ["next"])
    await next.dispose()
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
