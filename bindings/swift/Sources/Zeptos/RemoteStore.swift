import Foundation

/// The store that a server serves over HTTP, as `Store.remote` in TypeScript: `zeptos serve`, the Zig
/// SDK's `Server`, or a TypeScript client with the `server()` plugin. Each stream takes a connection
/// of its own, since the package has no WebSocket transport for it, and the other requests take
/// turns on those that `http()` keeps.
extension Store {
  /// The options of `remote` and `relay`.
  public struct RemoteOptions: Sendable {
    /// Headers for each request, such as `authorization`. It runs before each one.
    public var headers: @ZeptosActor @Sendable () async throws -> Headers
    /// How the requests reach the server. @default `http()`
    public var transport: Transport
    /// The server's URL, with the path its routes live under.
    public var url: String

    /// Creates the options.
    public init(
      headers: @escaping @ZeptosActor @Sendable () async throws -> Headers = { Headers() },
      transport: Transport = http(), url: String
    ) {
      self.headers = headers
      self.transport = transport
      self.url = url
    }
  }

  /// A store over a server's HTTP routes, for a client's `remote`.
  ///
  /// A call that fails on the way is sent again up to five times with growing, jittered waits. An
  /// append whose answer was lost may have landed, so a later conflict reads the rows back, and
  /// rows equal to the caller's count as its own. Throws `RemoteError` once the server refuses a
  /// call or stays away.
  public static func remote(_ options: RemoteOptions) -> Store {
    Remote(call: RemoteCaller(options), session: nil).store
  }

  /// A server refused a call or cannot be reached.
  public struct RemoteError: ZeptosError {
    public let name = "Store.RemoteError"
    /// `unavailable` once every attempt failed on the way, and otherwise the server's refusal:
    /// `forbidden`, `invalid-request`, `invalid-response`, `not-found`, `too-large`, or
    /// `unauthorized`.
    public let code: String
    public let details: String
    public var shortMessage: String { "The remote store refused the call (\(code))." }

    /// Creates the error.
    public init(code: String, details: String = "") {
      self.code = code
      self.details = details
    }

    /// Whether the same call would fail again.
    public var final: Bool { code != "unavailable" }
  }
}

/// Percent-encodes `text` as `encodeURIComponent` does.
func encodeComponent(_ text: String) -> String {
  let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8)
  return text.utf8.reduce(into: "") { out, byte in
    if plain.contains(byte) { return out.unicodeScalars.append(Unicode.Scalar(byte)) }
    out += String(format: "%%%02X", Int(byte))
  }
}

/// Sends requests to a store server, for `Store.remote` and `relay`.
@ZeptosActor struct RemoteCaller {
  /// How long one request may take.
  private static let requestMs: Double = 30_000
  /// How often a request that fails on the way is sent.
  private static let attempts = 5

  private let options: Store.RemoteOptions
  private let base: String

  nonisolated init(_ options: Store.RemoteOptions) {
    self.options = options
    var url = options.url
    while url.hasSuffix("/") { url.removeLast() }
    base = url
  }

  struct Answer {
    let status: Int
    let text: String

    /// What a refused request's body says. A proxy's own page counts as `unavailable`.
    var code: String {
      if status < 500, let code = (try? JSON.parse(text))?["code"]?.string { return code }
      if status == 401 { return "unauthorized" }
      if status == 403 { return "forbidden" }
      return status >= 500 || status == 429 ? "unavailable" : "invalid-response"
    }
  }

  private func request(
    _ method: String, _ path: String, body: String, signal: AbortSignal
  ) async throws -> Transport.Response {
    var headers = try await options.headers()
    if !body.isEmpty { headers.set("content-type", "application/json") }
    return try await options.transport.request(
      Transport.Request(
        body: Array(body.utf8), headers: headers, method: method, session: "", signal: signal,
        url: base + path))
  }

  /// Sends one request and reads its whole answer within `requestMs`.
  func ask(_ method: String, _ path: String, body: String = "") async throws -> Answer {
    let deadline = AbortController()
    let timer = Timer(ms: Self.requestMs) { deadline.abort() }
    defer { timer.cancel() }
    let response = try await request(method, path, body: body, signal: deadline.signal)
    let token = deadline.signal.onAbort { response.body?.cancel() }
    defer { deadline.signal.removeListener(token) }
    var bytes: [UInt8] = []
    while let chunk = try await response.body?.read() { bytes += chunk }
    try deadline.signal.throwIfAborted()
    return Answer(status: response.status, text: String(decoding: bytes, as: UTF8.self))
  }

  /// Opens a stream and passes on its events until it ends or `signal` aborts.
  func stream(
    _ path: String, signal: AbortSignal, _ heard: @ZeptosActor (String?) async throws -> Void
  ) async throws {
    let ended = AbortController()
    let token = signal.onAbort { ended.abort() }
    defer { signal.removeListener(token) }
    // The head has a deadline, and a server that answers it pings.
    let timer = Timer(ms: Self.requestMs) { ended.abort() }
    defer { timer.cancel() }
    let response = try await request("GET", path, body: "", signal: ended.signal)
    timer.cancel()
    guard response.status == 200, let body = response.body else {
      var bytes: [UInt8] = []
      while let chunk = try await response.body?.read(), bytes.count < 1 << 16 { bytes += chunk }
      let text = String(decoding: bytes, as: UTF8.self)
      throw Store.RemoteError(code: Answer(status: response.status, text: text).code)
    }
    try await Rows.events(body, signal: ended.signal, heard)
  }

  /// Runs `body` until it settles for good: a failure on the way is tried again.
  static func retrying<Value: Sendable>(
    _ body: () async throws -> Value
  ) async throws -> Value {
    var attempt = 0
    while true {
      do { return try await body() } catch {
        if error is Store.ConflictError || error is Store.FenceError { throw error }
        let refused = error as? Store.RemoteError
        if refused?.final == true { throw error }
        attempt += 1
        if attempt >= attempts {
          throw refused ?? Store.RemoteError(code: "unavailable", details: describe(error))
        }
      }
      await sleep(ms: Rows.backoff(attempt - 1) / 2)
    }
  }
}

/// The store of `Store.remote`, whose agents' scopes belong to `session` when it is set.
private struct Remote: Sendable {
  /// The longest row that an append's body holds beside its other fields.
  private static let maxRowBytes = (16 << 20) - (64 << 10)

  let call: RemoteCaller
  let session: String?

  var store: Store {
    let me = self
    return Store.from(
      append: { try await me.append($0, $1, $2, nil) },
      appendFenced: { try await me.append($0, $1, $2, $3) },
      follow: { try await me.follow($0, $1, $2, $3) },
      maxRowBytes: Self.maxRowBytes, read: { try await me.read($0, $1, $2) },
      send: { try await me.send($0, $1, $2) },
      session: { Remote(call: me.call, session: $0).store },
      wake: { try await me.wake($0) })
  }

  /// The route of `scope`: its session's, or the namespace's for `app/` and `sessions`.
  private func route(_ scope: String) -> String {
    guard let slash = scope.firstIndex(of: "/"), !scope.hasPrefix("app/") else { return "/v1" }
    return Self.path(session ?? String(scope[scope.index(after: slash)...]))
  }

  private static func path(_ sessionId: String) -> String {
    "/v1/sessions/\(encodeComponent(sessionId))"
  }

  @ZeptosActor private func append(
    _ scope: String, _ expected: Int, _ rows: [String], _ fence: Store.Fence?
  ) async throws {
    let body = JSON.object([
      ("scope", .string(scope)), ("expected", .number(Double(expected))),
      ("rows", .array(rows.map { .string($0) })),
      (
        "fence",
        fence.map { .object([("owner", .string($0.owner)), ("scope", .string($0.scope))]) }
      ),
    ]).text
    var unsure = false
    try await RemoteCaller.retrying {
      let answer: RemoteCaller.Answer
      do { answer = try await call.ask("POST", "\(route(scope))/append", body: body) } catch {
        unsure = true
        throw error
      }
      if answer.status == 204 { return }
      let code = answer.code
      if code == "fenced" { throw Store.FenceError() }
      if code == "unavailable" { unsure = true }
      // A refusal of a later attempt says nothing about an earlier one that may have landed.
      if code != "conflict" { throw Store.RemoteError(code: unsure ? "unavailable" : code) }
      // An earlier attempt may have landed these rows without its answer arriving.
      if unsure, try await read(scope, expected, rows.count) == rows { return }
      let actual = (try? JSON.parse(answer.text))?["actual"]?.int ?? 0
      throw Store.ConflictError(actual: actual, expected: expected, scope: scope)
    }
  }

  @ZeptosActor private func read(_ scope: String, _ from: Int, _ limit: Int) async throws
    -> [String]
  {
    var rows: [String] = []
    while rows.count < limit {
      let query =
        "scope=\(encodeComponent(scope))&from=\(from + rows.count)&limit=\(limit - rows.count)"
      let page: JSON = try await RemoteCaller.retrying {
        let answer = try await call.ask("GET", "\(route(scope))/read?\(query)")
        if answer.status != 200 { throw Store.RemoteError(code: answer.code) }
        guard let page = try? JSON.parse(answer.text), page["rows"]?.array != nil else {
          throw Store.RemoteError(code: "invalid-response")
        }
        return page
      }
      let next = (page["rows"]?.array ?? []).compactMap(\.string)
      rows += next
      if next.isEmpty || page["more"]?.bool != true { break }
    }
    return rows
  }

  @ZeptosActor private func follow(
    _ scope: String, _ from: Int, _ signal: AbortSignal, _ heard: Rows.Heard
  ) async throws {
    var next = from
    let path = "\(route(scope))/follow?scope=\(encodeComponent(scope))&from=\(from)"
    try await call.stream(path, signal: signal) { data in
      guard let data else { return try await heard([]) }
      guard let batch = try? JSON.parse(data), batch["from"]?.int == next,
        let rows = batch["rows"]?.array?.compactMap(\.string)
      else { throw Store.RemoteError(code: "invalid-response") }
      next += rows.count
      try await heard(rows)
    }
  }

  @ZeptosActor private func send(_ sessionId: String, _ command: String, _ after: Int?)
    async throws -> Int?
  {
    var unsure = false
    let path = Self.path(sessionId) + "/send" + (after.map { "?from=\($0)" } ?? "")
    return try await RemoteCaller.retrying {
      let answer: RemoteCaller.Answer
      do { answer = try await call.ask("POST", path, body: command) } catch {
        unsure = true
        throw error
      }
      if answer.status == 200 {
        guard let seq = (try? JSON.parse(answer.text))?["seq"]?.int else {
          throw Store.RemoteError(code: "invalid-response")
        }
        return seq
      }
      let code = answer.code
      if code == "inbox-full" { return nil }
      if code == "unavailable" { unsure = true }
      // As with an append: an earlier attempt may have queued the command.
      throw Store.RemoteError(code: unsure ? "unavailable" : code)
    }
  }

  @ZeptosActor private func wake(_ sessionId: String) async throws {
    try await RemoteCaller.retrying {
      let answer = try await call.ask("POST", Self.path(sessionId) + "/wake")
      if answer.status != 204 { throw Store.RemoteError(code: answer.code) }
    }
  }
}
