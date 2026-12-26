import Foundation
import Network

/// The transport over HTTP/1.1 on Network.framework, as `http()` sends over `fetch`. It reads
/// the response itself, as the Zig host's client does (`src/host/net.zig`), because URLSession
/// reads a chunked body that the server cut off as one that ended, and the engine classifies a
/// cut stream apart from one that ended early. A redirect returns its own response, as
/// `redirect: 'manual'` does. The engine's deadlines bound every request, so the client sets no
/// timeout of its own. Each request opens its own connection and closes it at the end.
public func http(_ options: HTTP.Options = .init()) -> Transport {
  let fetch = options.fetch
  return Transport.from(type: "http") { request in
    if let fetch { return try await fetch(request) }
    return try await HTTP.send(request)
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

  /// A request the client could not send or read, worded as `src/host/net.zig` words it.
  struct Failure: ZeptosError {
    let name = "HTTP.Failure"
    let shortMessage: String
  }

  /// A request that never left the device, which has no network.
  struct OfflineError: ZeptosError {
    let name = "HTTP.OfflineError"
    let shortMessage: String
  }

  /// Sends `request` and returns once its head arrives.
  @ZeptosActor static func send(_ request: Transport.Request) async throws -> Transport.Response {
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
    head += "content-length: \(request.body.count)\r\nconnection: close\r\n\r\n"

    let connection = Connection(
      host: host, port: UInt16(port), tls: scheme == "https",
      bytes: Array(head.utf8) + request.body)
    if request.signal.aborted { throw AbortError() }
    let token = request.signal.onAbort { connection.cancel() }
    defer { request.signal.removeListener(token) }
    return try await connection.start()
  }

  /// One request's connection: it writes the request, parses the head, and decodes the body into
  /// a `Transport.Body`.
  final class Connection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "zeptos.http")
    private let request: [UInt8]
    private var buffer: [UInt8] = []
    private var head: CheckedContinuation<Transport.Response, Error>?
    private var body: Transport.Body?
    private var cancelled = false
    /// The body's framing once the head is read.
    private var framing: Framing = .head
    private var chunkLeft = 0
    /// This object while its connection runs, released once the connection is cancelled.
    private var retained: Connection?

    private enum Framing {
      case head
      case length(Int)
      case chunked(ChunkState)
      case close
      case done
    }

    private enum ChunkState {
      case size
      case data
      case dataEnd
      case trailer
    }

    init(host: String, port: UInt16, tls: Bool, bytes: [UInt8]) {
      let parameters: NWParameters = tls ? .tls : .tcp
      if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
        tcp.noDelay = true
      }
      connection = NWConnection(
        host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 443,
        using: parameters)
      request = bytes
    }

    func start() async throws -> Transport.Response {
      try await withCheckedThrowingContinuation { continuation in
        queue.async {
          if self.cancelled {
            continuation.resume(throwing: AbortError())
            return
          }
          self.head = continuation
          self.connection.stateUpdateHandler = { [weak self] state in self?.changed(state) }
          // The connection holds this object until it ends.
          self.retained = self
          self.connection.start(queue: self.queue)
        }
      }
    }

    func cancel() {
      queue.async {
        self.cancelled = true
        self.connection.cancel()
        self.fail(AbortError())
      }
    }

    private func changed(_ state: NWConnection.State) {
      switch state {
      case .ready:
        connection.send(
          content: Data(request),
          completion: .contentProcessed { [weak self] error in
            if let error { self?.fail(Failure(shortMessage: "\(error)")) }
          })
        receive()
      case let .failed(error), let .waiting(error):
        // A name that does not resolve and a missing network fail alike, but only the second has
        // no path.
        let offline = connection.currentPath?.status == .unsatisfied
        fail(
          offline
            ? OfflineError(shortMessage: "\(error)") : Failure(shortMessage: "\(error)"))
        connection.cancel()
      case .cancelled:
        retained = nil
      default: break
      }
    }

    private func receive() {
      // The callback holds the connection until the response ends, since nothing else does once
      // the head returned.
      connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) {
        data, _, complete, error in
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
        // A body its reader has not drained holds the receive until a read resumes it.
        if let body = self.body, body.pause({ [weak self] in self?.queue.async { self?.receive() } }) {
          return
        }
        self.receive()
      }
    }

    /// The server closed the connection: the end of a body framed by close, or a cut.
    private func ended(error: NWError?) {
      switch framing {
      case .done: return
      case .close:
        framing = .done
        body?.end()
      case .head:
        fail(Failure(shortMessage: error.map { "\($0)" } ?? "HttpHeadersInvalid"))
      default:
        // A body cut before its length or its last chunk reads as `src/host/net.zig` reports it.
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
          if take == left {
            framing = .done
            body?.end()
            connection.cancel()
            return
          }
          framing = .length(left - take)
        case .close:
          if buffer.isEmpty { return }
          body?.write(buffer)
          buffer = []
        case let .chunked(state):
          if !chunk(state) { return }
        case .done:
          return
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
          framing = .done
          body?.end()
          connection.cancel()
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
      let connection = self.connection
      let queue = self.queue
      let body = Transport.Body(onCancel: {
        queue.async { connection.cancel() }
      })
      self.body = body
      if headers.get("transfer-encoding")?.lowercased().contains("chunked") == true {
        framing = .chunked(.size)
      } else if let length = length.flatMap({ Int($0) }) {
        framing = length == 0 ? .done : .length(length)
        if length == 0 { body.end() }
      } else if status == 204 || status == 304 {
        framing = .done
        body.end()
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
