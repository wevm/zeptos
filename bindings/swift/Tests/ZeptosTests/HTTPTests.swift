import Foundation
import Network
import Testing
import Zeptos

/// Which requests of `http()` share a connection, and what happens when the server ends one. A
/// session's turns run against `zeptos-mock` behind a relay that counts connections. The other
/// cases need a server that ends or holds a response at a point the mock has no script for, so
/// they send through the public transport to a server on a real socket.
@Suite struct HTTPTransport {
  /// Forwards each connection to `port` on this machine and counts them.
  final class Relay: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var opened: [NWConnection] = []

    /// How many connections the client opened.
    var count: Int { lock.withLock { opened.count } }
    var url: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

    init(to port: UInt16) async throws {
      listener = try NWListener(using: .tcp, on: .any)
      let (ready, open) = AsyncStream<Void>.makeStream()
      listener.stateUpdateHandler = { if case .ready = $0 { open.yield() } }
      listener.newConnectionHandler = { [lock] client in
        let server = NWConnection(
          host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        lock.withLock { self.opened.append(client) }
        for (from, to) in [(client, server), (server, client)] {
          from.start(queue: .global())
          Self.pump(from, to)
        }
      }
      listener.start(queue: .global())
      for await _ in ready { break }
    }

    func close() {
      listener.cancel()
      lock.withLock { opened }.forEach { $0.cancel() }
    }

    private static func pump(_ from: NWConnection, _ to: NWConnection) {
      from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, end, error in
        if let data { to.send(content: data, completion: .contentProcessed { _ in }) }
        if end || error != nil { return to.send(content: nil, isComplete: true, completion: .idempotent) }
        pump(from, to)
      }
    }
  }

  /// A server that answers each request by its path, and records which connection carried it.
  final class Server: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var seen: [String] = []
    private let (ended, end) = AsyncStream<Int>.makeStream()

    /// Each request as its connection's number, from 1, and its path.
    var requests: [String] { lock.withLock { seen } }
    var url: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

    init() async throws {
      listener = try NWListener(using: .tcp, on: .any)
      let (ready, open) = AsyncStream<Void>.makeStream()
      listener.stateUpdateHandler = { if case .ready = $0 { open.yield() } }
      listener.newConnectionHandler = { [weak self] in self?.accept($0) }
      listener.start(queue: .global())
      for await _ in ready { break }
    }

    func close() {
      listener.cancel()
      lock.withLock { accepted }.forEach { $0.cancel() }
    }

    /// Returns once the client ended connection `number`.
    func clientEnded(_ number: Int) async {
      for await ended in ended where ended == number { return }
    }

    private func accept(_ connection: NWConnection) {
      let number = lock.withLock {
        accepted.append(connection)
        return accepted.count
      }
      connection.start(queue: .global())
      serve(connection, number)
    }

    private func serve(_ connection: NWConnection, _ number: Int, _ before: String = "") {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, end, error in
        let text = before + String(decoding: data ?? Data(), as: UTF8.self)
        guard text.contains("\r\n\r\n") else {
          if end || error != nil {
            self.end.yield(number)
            return connection.cancel()
          }
          return self.serve(connection, number, text)
        }
        let path = String(text.split(separator: " ")[1])
        self.lock.withLock { self.seen.append("\(number) \(path)") }
        self.answer(path, connection)
        self.serve(connection, number)
      }
    }

    private func answer(_ path: String, _ connection: NWConnection) {
      func send(_ text: String, end: Bool = false) {
        connection.send(
          content: Data(text.utf8), contentContext: end ? .finalMessage : .defaultMessage,
          isComplete: true, completion: .contentProcessed { _ in })
      }
      switch path {
      case "/chunked": send("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n")
      case "/close": send("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
      case "/drop": connection.cancel()
      case "/empty": send("HTTP/1.1 204 No Content\r\n\r\n")
      case "/hang": send("HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\nok")
      case "/slow":
        send("HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\nok")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { send("ok") }
      case "/then-end": send("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", end: true)
      default: send("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")
      }
    }
  }

  @ZeptosActor private static func open(
    _ transport: Transport, _ url: String, signal: AbortSignal = AbortController().signal
  ) async throws -> Transport.Response {
    try await transport.request(
      .init(body: [], headers: Headers(), method: "POST", session: "", signal: signal, url: url))
  }

  /// Sends a request and reads its whole body.
  @ZeptosActor private static func ask(_ transport: Transport, _ url: String) async throws -> String {
    let body = try await open(transport, url).body
    var bytes: [UInt8] = []
    while let chunk = try await body?.read() { bytes += chunk }
    return String(decoding: bytes, as: UTF8.self)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsASessionsTurnsOnOneConnection() async throws {
    let mock = try Scenario.Mock(
      fixture: "anthropic/two-turns.json", mode: "replay", record: nil)
    defer { mock.close() }
    let relay = try await Relay(to: UInt16(try #require(URL(string: mock.url)?.port)))
    defer { relay.close() }
    let client = try Client.Lite.create(.init(
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: relay.url))]))
    let session = try await client.session.create(
      .init(model: "claude-opus-5-5", orchestration: "direct"))
    var answer: String?
    for prompt in ["hi", "again"] {
      let request = try await session.send(.init(prompt: prompt))
      answer = try await session.wait(requestId: request.requestId).result?.ok?.message
    }
    await client.dispose()
    #expect(answer == "Hello again.")
    #expect(mock.refused.isEmpty)
    #expect(relay.count == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsLaterRequestsOnTheSameConnection() async throws {
    let server = try await Server()
    defer { server.close() }
    let transport = http()
    #expect(try await Self.ask(transport, server.url + "/a") == "ok")
    #expect(try await Self.ask(transport, server.url + "/chunked") == "ok")
    #expect(try await Self.ask(transport, server.url + "/empty") == "")
    #expect(try await Self.ask(transport, server.url + "/close") == "ok")
    // The response asked for a close, so the next request opens a connection.
    #expect(try await Self.ask(transport, server.url + "/b") == "ok")
    #expect(server.requests == ["1 /a", "1 /chunked", "1 /empty", "1 /close", "2 /b"])
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func opensAConnectionForARequestBesideAnother() async throws {
    let server = try await Server()
    defer { server.close() }
    let transport = http()
    let first = try await Self.open(transport, server.url + "/hang")
    #expect(try await Self.ask(transport, server.url + "/a") == "ok")
    // A canceled response ends its own connection, and only that one.
    first.body?.cancel()
    #expect(try await Self.ask(transport, server.url + "/b") == "ok")
    #expect(server.requests == ["1 /hang", "2 /a", "2 /b"])
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func keepsAConnectionWhenAnEarlierResponseIsCanceledLate() async throws {
    let server = try await Server()
    defer { server.close() }
    let transport = http()
    let ended = AbortController()
    let first = try await Self.open(transport, server.url + "/a", signal: ended.signal)
    while try await first.body?.read() != nil {}
    let second = try await Self.open(transport, server.url + "/slow")
    first.body?.cancel()
    ended.abort()
    // The second response still reads its last bytes, which the server sends later.
    var bytes: [UInt8] = []
    while let chunk = try await second.body?.read() { bytes += chunk }
    #expect(String(decoding: bytes, as: UTF8.self) == "okok")
    #expect(server.requests == ["1 /a", "1 /slow"])
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func opensAConnectionOnceTheServerEndedTheIdleOne() async throws {
    let server = try await Server()
    defer { server.close() }
    let transport = http()
    #expect(try await Self.ask(transport, server.url + "/then-end") == "ok")
    // The client ends its side once it read the server's end, well before its own 4 s limit.
    let start = ContinuousClock.now
    await server.clientEnded(1)
    #expect(start.duration(to: .now) < .seconds(2))
    #expect(try await Self.ask(transport, server.url + "/a") == "ok")
    #expect(server.requests == ["1 /then-end", "2 /a"])
  }

  /// The server may have run a request that it never answered, so the caller decides whether it goes
  /// again.
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsARequestWithoutAnAnswerOnlyOnce() async throws {
    let server = try await Server()
    defer { server.close() }
    let transport = http()
    #expect(try await Self.ask(transport, server.url + "/a") == "ok")
    await #expect(throws: (any Error).self) { _ = try await Self.ask(transport, server.url + "/drop") }
    #expect(server.requests == ["1 /a", "1 /drop"])
  }
}
