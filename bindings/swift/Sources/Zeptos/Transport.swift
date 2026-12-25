import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// How a provider's requests reach its vendor, as `Transport` in TypeScript. The one kind is
/// `http`, whose `request` sends a request and returns its response head with a streamed body.
public struct Transport: Sendable {
  /// The transport's kind.
  public let type: String
  /// Sends one request and returns its response once the head arrives.
  public let request: @ZeptosActor @Sendable (Request) async throws -> Response

  /// A transport of `type` that sends with `request`.
  public static func from(
    type: String = "http", request: @escaping @ZeptosActor @Sendable (Request) async throws -> Response
  ) -> Transport {
    Transport(type: type, request: request)
  }

  /// One model request.
  public struct Request {
    /// The request body.
    public var body: [UInt8]
    /// The request headers.
    public var headers: Headers
    /// The method, such as `POST`.
    public var method: String
    /// The session that sends the request.
    public var session: String
    /// Aborts once the engine stops waiting for the request.
    public var signal: AbortSignal
    /// The provider's base URL and the engine's path.
    public var url: String

    /// Creates a request.
    public init(
      body: [UInt8], headers: Headers, method: String, session: String, signal: AbortSignal,
      url: String
    ) {
      self.body = body
      self.headers = headers
      self.method = method
      self.session = session
      self.signal = signal
      self.url = url
    }
  }

  /// A response head and its body.
  public struct Response: Sendable {
    /// The HTTP status.
    public let status: Int
    /// The response headers.
    public let headers: Headers
    /// The body, which the engine reads a chunk at a time.
    public let body: Body?

    /// Creates a response.
    public init(status: Int, headers: Headers = Headers(), body: Body? = nil) {
      self.status = status
      self.headers = headers
      self.body = body
    }

    /// Whether the status is 2xx.
    public var ok: Bool { (200..<300).contains(status) }
  }

  /// A response body that a transport writes chunks into and the engine reads, as a
  /// `ReadableStream` reader. A read waits for the next chunk and never drops one, so a read that
  /// loses a deadline race leaves its chunk for the next read.
  public final class Body: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [[UInt8]] = []
    private var ended = false
    private var failure: Error?
    private var waiter: CheckedContinuation<[UInt8]?, Error>?
    private var onCancel: (@Sendable () -> Void)?
    private var bytes = 0
    private var resume: (@Sendable () -> Void)?

    /// The bytes a body holds unread before its transport stops receiving, 1 MiB. A read that
    /// takes the body below it resumes the transport.
    static let highWater = 1 << 20

    /// An empty body whose transport writes with `write`, `end`, and `fail`. `onCancel` runs
    /// once when the reader cancels the body.
    public init(onCancel: (@Sendable () -> Void)? = nil) { self.onCancel = onCancel }

    /// A body of `bytes`.
    public convenience init(bytes: [UInt8]) {
      self.init()
      write(bytes)
      end()
    }

    /// Adds a chunk.
    public func write(_ chunk: [UInt8]) {
      lock.lock()
      if let waiter {
        self.waiter = nil
        lock.unlock()
        waiter.resume(returning: chunk)
        return
      }
      chunks.append(chunk)
      bytes += chunk.count
      lock.unlock()
    }

    /// Stores `resume` and returns true when the body holds `highWater` bytes unread, so the
    /// transport stops receiving until a read calls it. Returns false otherwise.
    func pause(_ resume: @escaping @Sendable () -> Void) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if bytes < Body.highWater || ended { return false }
      self.resume = resume
      return true
    }

    /// Ends the body after the chunks written.
    public func end() { finish(nil) }

    /// Ends the body with `error`, which the next read throws.
    public func fail(_ error: Error) { finish(error) }

    private func finish(_ error: Error?) {
      lock.lock()
      guard !ended else {
        lock.unlock()
        return
      }
      ended = true
      failure = error
      // A paused transport's resume holds its connection, so an ended body lets both go.
      resume = nil
      let waiting = waiter
      waiter = nil
      lock.unlock()
      if let waiting {
        if let error { waiting.resume(throwing: error) } else { waiting.resume(returning: nil) }
      }
    }

    /// The next chunk, or nil once the body ended. Throws the error the body failed with.
    public func read() async throws -> [UInt8]? {
      try await withCheckedThrowingContinuation { continuation in
        lock.lock()
        if !chunks.isEmpty {
          let chunk = chunks.removeFirst()
          bytes -= chunk.count
          let resuming = bytes < Body.highWater ? resume : nil
          if resuming != nil { resume = nil }
          lock.unlock()
          continuation.resume(returning: chunk)
          resuming?()
          return
        }
        if ended {
          let error = failure
          lock.unlock()
          if let error { continuation.resume(throwing: error) } else {
            continuation.resume(returning: nil)
          }
          return
        }
        waiter = continuation
        lock.unlock()
      }
    }

    /// Cancels the body: the transport stops, and a waiting read ends.
    public func cancel() {
      lock.lock()
      let cancel = onCancel
      onCancel = nil
      lock.unlock()
      cancel?()
      finish(nil)
    }
  }
}

/// HTTP headers with names compared without case, as Fetch's `Headers`.
public struct Headers: Sendable, Sequence {
  private var entries: [(String, String)] = []

  /// Headers of `entries`, by name.
  public init(_ entries: [(String, String)] = []) {
    for entry in entries { set(entry.0, entry.1) }
  }

  /// The value of `name`, or nil.
  public func get(_ name: String) -> String? {
    let key = name.lowercased()
    return entries.first { $0.0 == key }?.1
  }

  /// Sets `name` to `value`, replacing an earlier value.
  public mutating func set(_ name: String, _ value: String) {
    let key = name.lowercased()
    if let index = entries.firstIndex(where: { $0.0 == key }) {
      entries[index].1 = value
    } else {
      entries.append((key, value))
    }
  }

  public func makeIterator() -> IndexingIterator<[(String, String)]> {
    entries.makeIterator()
  }
}

