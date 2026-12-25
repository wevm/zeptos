import Foundation

/// Waits for rows of a store's scope, as `internal/Rows.ts`: over the store's own connection where
/// it has one, and otherwise by reading every 100 ms. Swift passes each batch to a closure where
/// TypeScript yields it.
enum Rows {
  /// The fewest milliseconds between two reads of a store without `follow`.
  static let pollMs: Double = 100
  static let page = 256

  /// Receives a batch of rows, or none when only the connection answered.
  typealias Heard = @ZeptosActor ([String]) async throws -> Void

  /// Waits `ms`, or until `signal` aborts.
  @ZeptosActor static func pause(_ ms: Double, _ signal: AbortSignal) async {
    let done = Future<Void>()
    let timer = Timer(ms: ms) { done.resolve(()) }
    let token = signal.onAbort { done.resolve(()) }
    await done.value
    timer.cancel()
    signal.removeListener(token)
  }

  /// A random wait between half of `ms` and all of it, so devices do not retry in step.
  static func jitter(_ ms: Double) -> Double { ms * Double.random(in: 0.5...1) }

  /// The wait before attempt `attempt`, from 0, of something that keeps failing.
  static func backoff(_ attempt: Int) -> Double { jitter(min(5000, 100 * pow(2, Double(attempt)))) }

  /// Reads every row of `scope` from `from` on.
  @ZeptosActor static func readAll(
    _ store: Store, scope: String, from start: Int, _ heard: Heard
  ) async throws {
    var from = start
    while true {
      let rows = try await store.read(scope, from, page)
      from += rows.count
      if !rows.isEmpty { try await heard(rows) }
      if rows.count < page { return }
    }
  }

  /// Passes on the rows of a scope from `from` on, over one connection where the store has one.
  @ZeptosActor static func follow(
    _ store: Store, scope: String, from start: Int, signal: AbortSignal, _ heard: @escaping Heard
  ) async throws {
    if let follow = store.follow { return try await follow(scope, start, signal, heard) }
    var from = start
    var first = true
    while !signal.aborted {
      let rows = try await store.read(scope, from, page)
      if signal.aborted { return }
      if !rows.isEmpty || first { try await heard(rows) }
      first = false
      from += rows.count
      if rows.isEmpty { await pause(pollMs, signal) }
    }
  }

  /// What `tail` reads and whom it tells.
  struct Tail {
    let scope: String
    /// The position to read from, which each connection asks for.
    let from: @ZeptosActor () -> Int
    /// Receives rows and the position of the first.
    let heard: @ZeptosActor ([String], Int) async throws -> Void
    /// Whether the connection stands, with the error that ended it.
    var state: (@ZeptosActor (Bool, Error?) -> Void)?
  }

  /// Passes on the rows of a scope in order until `signal` aborts, and connects again with
  /// growing, jittered waits when the store cuts it off. Throws only what `heard` does.
  @ZeptosActor static func tail(_ store: Store, _ tail: Tail, signal: AbortSignal) async throws {
    var attempt = 0
    while !signal.aborted {
      var from = tail.from()
      var thrown: Error?
      var failure: Error?
      do {
        try await follow(store, scope: tail.scope, from: from, signal: signal) { rows in
          if signal.aborted { return }
          attempt = 0
          tail.state?(true, nil)
          if rows.isEmpty { return }
          do { try await tail.heard(rows, from) } catch {
            thrown = error
            throw error
          }
          from += rows.count
        }
      } catch { failure = error }
      if let thrown { throw thrown }
      if signal.aborted { return }
      tail.state?(false, failure)
      await pause(backoff(attempt), signal)
      attempt += 1
    }
  }

  /// Adds a session to the `sessions` index. A session may stand there twice.
  @ZeptosActor static func index(_ store: Store, sessionId: String) async throws {
    let row = JSON.object([("session", .string(sessionId)), ("at", .number(wallMs()))]).text
    var length = 0
    while true {
      try await readAll(store, scope: "sessions", from: length) { length += $0.count }
      do {
        return try await store.append("sessions", length, [row])
      } catch is Store.ConflictError {}
    }
  }

  /// Passes on the rows of `scope`: first those of the copy in `local`, then each one `remote` has
  /// past them, which joins the copy first. With `live` false it returns once the copy holds every
  /// row there was. An outage pauses it.
  @ZeptosActor static func copy(
    scope: String, live: Bool, local: Store, remote: Store, signal: AbortSignal,
    _ heard: @escaping Heard
  ) async throws {
    var length = 0
    func held() async throws {
      try await readAll(local, scope: scope, from: length) {
        length += $0.count
        try await heard($0)
      }
    }
    func join(_ rows: [String]) async throws {
      do {
        try await local.append(scope, length, rows)
        length += rows.count
        try await heard(rows)
      } catch is Store.ConflictError {
        // Another process of this device copied them first.
        try await held()
      }
    }
    try await held()
    if live {
      return try await tail(
        remote,
        Tail(
          scope: scope, from: { length },
          heard: { rows, from in
            // Rows that another process copied meanwhile are read already.
            let fresh = Array(rows.dropFirst(max(0, length - from)))
            if !fresh.isEmpty { try await join(fresh) }
          }), signal: signal)
    }
    do {
      while true {
        let rows = try await remote.read(scope, length, page)
        if rows.isEmpty { return }
        try await join(rows)
      }
    } catch let error as Store.RemoteError where !error.final {}
  }

  /// A server sends a ping every 15 s, so a stream silent for three of them is cut.
  static let stallMs: Double = 45_000

  /// Passes on the data of each server-sent event of `body`, and nil for each ping, until it ends
  /// or `signal` aborts, as `internal/Sse.ts`. Throws when nothing arrives for `stallMs`.
  @ZeptosActor static func events(
    _ body: Transport.Body, signal: AbortSignal,
    _ heard: @ZeptosActor (String?) async throws -> Void
  ) async throws {
    let token = signal.onAbort { body.cancel() }
    defer {
      signal.removeListener(token)
      body.cancel()
    }
    var buffer: [UInt8] = []
    while true {
      var stalled = false
      let timer = Timer(ms: stallMs) {
        stalled = true
        body.cancel()
      }
      let chunk = try await body.read()
      timer.cancel()
      if stalled { throw BaseError("The stream stalled.") }
      guard let chunk, !signal.aborted else { return }
      // Only the new bytes can end an event, so a long one is not searched again.
      var searched = max(0, buffer.count - 1)
      buffer += chunk
      var start = 0
      while let end = blank(buffer, from: searched) {
        let line = String(decoding: buffer[start..<end], as: UTF8.self)
        start = end + 2
        searched = start
        try await heard(line.hasPrefix("data: ") ? String(line.dropFirst(6)) : nil)
        if signal.aborted { return }
      }
      buffer.removeFirst(start)
    }
  }

  /// Where the next empty line's first newline stands.
  private static func blank(_ bytes: [UInt8], from: Int) -> Int? {
    var i = from
    while i + 1 < bytes.count {
      if bytes[i] == 10 && bytes[i + 1] == 10 { return i }
      i += 1
    }
    return nil
  }
}
