import Foundation
import Network

/// The transport over HTTP/1.1 on Network.framework, as `http()` sends over `fetch`. It reads
/// the response itself, as the Zig host's client does (`bindings/zig/host/net.zig`), because URLSession
/// reads a chunked body that the server cut off as one that ended, and the engine classifies a
/// cut stream apart from one that ended early. A redirect returns its own response, as
/// `redirect: 'manual'` does. The engine's deadlines bound every request, so the client sets no
/// timeout of its own.
///
/// A request takes an idle connection to the same origin before it opens one, so later requests
/// save the TCP and TLS round trips. A connection closes after 4 s without a request, as in
/// `bindings/zig/sdk/remote.zig`, since Node's HTTP server closes one after 5 s. A request whose
/// connection ends without an answer fails and is never sent again here, since the server may
/// have run it.
public func http(_ options: HTTP.Options = .init()) -> Transport {
  let fetch = options.fetch
  let pool = HTTP.Pool()
  return Transport.from(type: "http") { request in
    if let fetch { return try await fetch(request) }
    return try await HTTP.send(request, pool: pool)
  }
}

/// Types of `http`.
public enum HTTP {
  /// The options of `http`.
  public struct Options: Sendable {
    /// Sends a request in place of the built-in client, as `http({ fetch })` takes one.
    public var fetch: (@ZeptosActor @Sendable (Transport.Request) async throws -> Transport.Response)?

    /// Creates the options.
    public init(
      fetch: (@ZeptosActor @Sendable (Transport.Request) async throws -> Transport.Response)? = nil
    ) {
      self.fetch = fetch
    }
  }

  /// A request the client could not send or read, worded as `bindings/zig/host/net.zig` words it.
  struct Failure: ZeptosError {
    let name = "HTTP.Failure"
    let shortMessage: String
  }

  /// A request that never left the device, which has no network.
  struct OfflineError: ZeptosError {
    let name = "HTTP.OfflineError"
    let shortMessage: String
  }

  /// The idle connections of one transport, each open to the origin it is named by.
  final class Pool: @unchecked Sendable {
    /// How long a connection waits for its next request, in seconds.
    static let idleSeconds = 4.0
    /// The most connections that wait. One past it closes at the end of its request.
    private static let limit = 32

    private let lock = NSLock()
    private var idle: [(connection: Connection, since: ContinuousClock.Instant)] = []

    /// Takes the connection to `origin` that was used last. The clock counts a device's sleep, which
    /// a connection's own timer does not.
    func take(_ origin: String) -> Connection? {
      lock.lock()
      defer { lock.unlock() }
      guard let index = idle.lastIndex(where: { $0.connection.origin == origin }) else { return nil }
      let (connection, since) = idle.remove(at: index)
      if since.duration(to: .now) < .seconds(Self.idleSeconds) { return connection }
      connection.close()
      return nil
    }

    /// Keeps a connection whose response ended. Returns false when too many wait.
    func park(_ connection: Connection) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if idle.count >= Self.limit { return false }
      idle.append((connection, .now))
      return true
    }

    /// Forgets a connection that ended while it waited.
    func drop(_ connection: Connection) {
      lock.lock()
      defer { lock.unlock() }
      idle.removeAll { $0.connection === connection }
    }
  }

  /// Sends `request` and returns once its head arrives. Without a pool, the request takes a
  /// connection of its own.
  @ZeptosActor static func send(_ request: Transport.Request, pool: Pool? = nil) async throws
    -> Transport.Response
  {
    guard let url = URL(string: request.url), let host = url.host,
      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
    else { throw Failure(shortMessage: "The request URL is invalid: \(request.url)") }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    // The request line takes the path and query as the caller encoded them, as `fetch` sends them.
    var target = url.path(percentEncoded: true)
    if target.isEmpty { target = "/" }
    if let query = url.query(percentEncoded: true) { target += "?\(query)" }

    var head = "\(request.method) \(target) HTTP/1.1\r\n"
    let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    head += "host: \(host)\(defaultPort ? "" : ":\(port)")\r\n"
    for (name, value) in request.headers where name != "host" && name != "content-length" {
      head += "\(name): \(value)\r\n"
    }
    head += "content-length: \(request.body.count)\r\n"
    head += "connection: \(pool == nil ? "close" : "keep-alive")\r\n\r\n"

    let origin = "\(scheme)://\(host):\(port)"
    let bytes = Array(head.utf8) + request.body
    while true {
      if request.signal.aborted { throw AbortError() }
      let connection =
        pool?.take(origin)
        ?? Connection(
          host: host, port: UInt16(port), tls: scheme == "https", origin: origin, pool: pool)
      let exchange = Connection.Exchange()
      let token = request.signal.onAbort { connection.cancel(exchange) }
      defer { request.signal.removeListener(token) }
      do { return try await connection.start(exchange, bytes) } catch is Connection.Ended {
        // The connection ended before it took the request, so nothing of it left.
        continue
      }
    }
  }

  /// A connection, which carries one request at a time: it writes the request, parses the head, and
  /// decodes the body into a `Transport.Body`. Then it waits in its pool for the next one.
  final class Connection: @unchecked Sendable {
    /// One request and its response. A cancel names it, so a late one never ends the request after
    /// it on the same connection.
    final class Exchange: @unchecked Sendable { fileprivate var cancelled = false }

    /// The connection ended before it took a request.
    struct Ended: Error {}

    /// The scheme, host, and port it is open to.
    let origin: String
    private let connection: NWConnection
    private let pool: Pool?
    private let queue = DispatchQueue(label: "zeptos.http")
    private var request: [UInt8] = []
    private var buffer: [UInt8] = []
    private var exchange: Exchange?
    private var head: CheckedContinuation<Transport.Response, Error>?
    private var body: Transport.Body?
    /// The connection took its last request or ended.
    private var closed = false
    /// The server closed its side, or the response asks for a close.
    private var last = false
    /// The whole request was written.
    private var sent = false
    /// The body's framing once the head is read.
    private var framing: Framing = .head
    private var chunkLeft = 0
    /// How often the connection waited, which tells an old timer from the last one.
    private var waits = 0
    /// This object while its connection runs, released once the connection is cancelled.
    private var retained: Connection?

    private enum Framing {
      case head
      case length(Int)
      case chunked(ChunkState)
      case close
      /// The response failed, or its connection closes.
      case done
      /// The response ended, and the connection waits for the next request.
      case idle
    }

    private enum ChunkState {
      case size
      case data
      case dataEnd
      case trailer
    }

    init(host: String, port: UInt16, tls: Bool, origin: String, pool: Pool?) {
      let parameters: NWParameters = tls ? .tls : .tcp
      if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
        tcp.noDelay = true
      }
      connection = NWConnection(
        host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 443,
        using: parameters)
      self.origin = origin
      self.pool = pool
    }

    /// Sends a request and returns once its head arrives. Throws `Ended` when the connection ended
    /// first.
    func start(_ exchange: Exchange, _ bytes: [UInt8]) async throws -> Transport.Response {
      try await withCheckedThrowingContinuation { continuation in
        queue.async {
          if exchange.cancelled {
            self.end()
            return continuation.resume(throwing: AbortError())
          }
          if self.closed { return continuation.resume(throwing: Ended()) }
          self.exchange = exchange
          self.head = continuation
          self.body = nil
          self.framing = .head
          self.request = bytes
          self.sent = false
          // One that waited is open, and its receive still runs.
          if self.retained != nil { return self.write() }
          self.connection.stateUpdateHandler = { [weak self] state in self?.changed(state) }
          // The connection holds this object until it ends.
          self.retained = self
          self.connection.start(queue: self.queue)
        }
      }
    }

    func cancel(_ exchange: Exchange) {
      queue.async {
        exchange.cancelled = true
        guard self.exchange === exchange else { return }
        self.end()
        self.fail(AbortError())
      }
    }

    /// Ends the connection.
    func close() { queue.async { self.end() } }

    /// Ends the connection from its own queue. A request that waits in the queue then finds it
    /// closed, where a second hop through the queue would let that request go out first.
    private func end() {
      closed = true
      connection.cancel()
    }

    private func write() {
      let exchange = exchange
      connection.send(
        content: Data(request),
        completion: .contentProcessed { [weak self] error in
          guard let self, self.exchange === exchange else { return }
          self.sent = error == nil
          if let error { self.fail(Failure(shortMessage: "\(error)")) }
        })
      request = []
    }

    private func changed(_ state: NWConnection.State) {
      switch state {
      case .ready:
        write()
        receive()
      case let .failed(error), let .waiting(error):
        // A name that does not resolve and a missing network fail alike, but only the second has
        // no path. A request that was written may have left before the network went.
        let offline = !request.isEmpty && connection.currentPath?.status == .unsatisfied
        closed = true
        fail(
          offline
            ? OfflineError(shortMessage: "\(error)") : Failure(shortMessage: "\(error)"))
        connection.cancel()
      case .cancelled:
        closed = true
        pool?.drop(self)
        retained = nil
      default: break
      }
    }

    private func receive() {
      // The callback holds the connection until the response ends, since nothing else does once
      // the head returned.
      connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) {
        data, _, complete, error in
        self.last = self.last || complete || error != nil
        if let data, !data.isEmpty {
          self.buffer += data
          self.parse()
        }
        if let error {
          self.ended(error: error)
          return
        }
        if complete {
          self.ended(error: nil)
          return
        }
        if case .done = self.framing { return }
        // One that waits receives on, which reports its end.
        if case .idle = self.framing { return self.receive() }
        // A body its reader has not drained holds the receive until a read resumes it.
        if let body = self.body, body.pause({ [weak self] in self?.queue.async { self?.receive() } }) {
          return
        }
        self.receive()
      }
    }

    /// The response ended as its framing says. The connection waits for the next request before the
    /// reader learns of the end, so a request sent at once finds it.
    private func finish() {
      exchange = nil
      if sent && !last && buffer.isEmpty && pool?.park(self) == true {
        framing = .idle
        waits += 1
        let wait = waits
        queue.asyncAfter(deadline: .now() + Pool.idleSeconds) { [weak self] in
          if let self, case .idle = self.framing, self.waits == wait { self.end() }
        }
      } else {
        framing = .done
        end()
      }
      body?.end()
    }

    /// The server closed the connection: the end of a body framed by close, or a cut.
    private func ended(error: NWError?) {
      closed = true
      switch framing {
      case .done: return
      case .idle: break
      case .close:
        framing = .done
        body?.end()
      case .head:
        fail(Failure(shortMessage: error.map { "\($0)" } ?? "HttpHeadersInvalid"))
      default:
        // A body cut before its length or its last chunk reads as `bindings/zig/host/net.zig` reports it.
        framing = .done
        body?.fail(Failure(shortMessage: "HttpChunkTruncated"))
      }
      connection.cancel()
    }

    private func fail(_ error: Error) {
      if let head {
        self.head = nil
        head.resume(throwing: error)
      }
      if case .done = framing { return }
      framing = .done
      body?.end()
    }

    private func parse() {
      while true {
        switch framing {
        case .head:
          guard let end = find([13, 10, 13, 10]) else {
            // A head stops at 64 KiB, as std.http's head buffer bounds it.
            if buffer.count > 64 << 10 {
              fail(Failure(shortMessage: "HttpHeadersOversize"))
              connection.cancel()
            }
            return
          }
          let text = String(decoding: buffer[..<end], as: UTF8.self)
          buffer.removeFirst(end + 4)
          readHead(text)
        case let .length(left):
          if buffer.isEmpty { return }
          let take = min(left, buffer.count)
          body?.write(Array(buffer[..<take]))
          buffer.removeFirst(take)
          if take == left { return finish() }
          framing = .length(left - take)
        case .close:
          if buffer.isEmpty { return }
          body?.write(buffer)
          buffer = []
        case let .chunked(state):
          if !chunk(state) { return }
        case .done:
          return
        case .idle:
          if buffer.isEmpty { return }
          // The server answered no request.
          framing = .done
          return end()
        }
      }
    }

    /// Takes one step of chunked decoding, or returns false when it needs more bytes.
    private func chunk(_ state: ChunkState) -> Bool {
      switch state {
      case .size:
        guard let end = find([13, 10]) else { return false }
        let line = String(decoding: buffer[..<end], as: UTF8.self)
        buffer.removeFirst(end + 2)
        let size = Int(line.split(separator: ";").first.map(String.init) ?? "", radix: 16) ?? -1
        if size < 0 {
          framing = .done
          body?.fail(Failure(shortMessage: "HttpChunkInvalid"))
          connection.cancel()
          return false
        }
        chunkLeft = size
        framing = .chunked(size == 0 ? .trailer : .data)
      case .data:
        if buffer.isEmpty { return false }
        let take = min(chunkLeft, buffer.count)
        if take > 0 { body?.write(Array(buffer[..<take])) }
        buffer.removeFirst(take)
        chunkLeft -= take
        if chunkLeft == 0 { framing = .chunked(.dataEnd) }
      case .dataEnd:
        guard buffer.count >= 2 else { return false }
        buffer.removeFirst(2)
        framing = .chunked(.size)
      case .trailer:
        guard let end = find([13, 10]) else { return false }
        buffer.removeFirst(end + 2)
        if end == 0 {
          finish()
          return false
        }
      }
      return true
    }

    private func readHead(_ text: String) {
      let lines = text.components(separatedBy: "\r\n")
      let parts = lines.first?.split(separator: " ", maxSplits: 2) ?? []
      let status = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
      var headers = Headers()
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = String(line[..<colon])
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        headers.set(name, value)
      }
      // A length that is not a whole number of bytes fails the request, as std.http rejects it.
      let length = headers.get("content-length")
      if let length, Int(length).map({ $0 < 0 }) ?? true {
        fail(Failure(shortMessage: "InvalidContentLength"))
        connection.cancel()
        return
      }
      let exchange = self.exchange
      let body = Transport.Body(onCancel: { [weak self] in
        if let exchange { self?.cancel(exchange) }
      })
      self.body = body
      last =
        last || parts.first != "HTTP/1.1"
        || headers.get("connection")?.lowercased().contains("close") == true
      if headers.get("transfer-encoding")?.lowercased().contains("chunked") == true {
        framing = .chunked(.size)
      } else if status == 204 || status == 304 || length.flatMap({ Int($0) }) == 0 {
        finish()
      } else if let length = length.flatMap({ Int($0) }) {
        framing = .length(length)
      } else {
        framing = .close
      }
      let response = Transport.Response(status: status, headers: headers, body: body)
      if let head {
        self.head = nil
        head.resume(returning: response)
      }
    }

    private func find(_ needle: [UInt8]) -> Int? {
      guard buffer.count >= needle.count else { return nil }
      for i in 0...(buffer.count - needle.count) where buffer[i] == needle[0] {
        if Array(buffer[i..<i + needle.count]) == needle { return i }
      }
      return nil
    }
  }
}
