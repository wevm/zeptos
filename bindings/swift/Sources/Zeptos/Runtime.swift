import Foundation

/// The actor every client, session, and engine of the package runs on, as every client of the
/// TypeScript package runs on one JavaScript thread. The engine is not thread-safe, and a host may
/// not call into it from an operation, so one serial executor orders every call as the event loop
/// does in TypeScript.
@globalActor public actor ZeptosActor {
  /// The one instance.
  public static let shared = { Diag.start(); return ZeptosActor() }()
}

/// The base of every error the package throws: a namespaced `name`, such as
/// `Session.ClosedError`, the message, and its details, as `Errors.BaseError` in TypeScript.
public protocol ZeptosError: Error, CustomStringConvertible, Sendable {
  /// The error's namespaced name, which mirrors the TypeScript class's `name`.
  var name: String { get }
  /// The message without details.
  var shortMessage: String { get }
  /// What caused the error, or empty.
  var details: String { get }
}

extension ZeptosError {
  public var details: String { "" }

  /// The message with its details, as `BaseError.message` joins them.
  public var message: String {
    details.isEmpty ? shortMessage : "\(shortMessage)\n\nDetails: \(details)"
  }

  public var description: String { message }
}

/// The plain error the package throws where TypeScript throws a `BaseError` with no subclass.
public struct BaseError: ZeptosError {
  public let name = "BaseError"
  public let shortMessage: String
  public let details: String

  /// Creates the error.
  public init(_ shortMessage: String, details: String = "") {
    self.shortMessage = shortMessage
    self.details = details
  }
}

/// A host error's text, as `String(error)` or `error.message` reads it in TypeScript.
func describe(_ error: Error) -> String {
  if let error = error as? ZeptosError { return error.message }
  if let error = error as? LocalizedError, let text = error.errorDescription { return text }
  return String(describing: error)
}

/// A value that settles once, which callers await or subscribe to, as a JavaScript promise that
/// never rejects. Losing a race leaves the work that settles it running, as `Promise.race` does,
/// so a body read that times out still delivers its chunk to the next read.
@ZeptosActor final class Future<Value: Sendable> {
  private var settled: Value?
  private var waiters: [CheckedContinuation<Value, Never>] = []
  private var callbacks: [(token: Int, call: @ZeptosActor (Value) -> Void)] = []
  private var tokens = 0

  init() {}

  init(value: Value) { settled = value }

  /// Whether the future settled.
  var isSettled: Bool { settled != nil }

  /// Settles the future, once. A later call changes nothing.
  func resolve(_ value: Value) {
    guard settled == nil else { return }
    settled = value
    let waiting = waiters
    let calls = callbacks
    waiters = []
    callbacks = []
    for waiter in waiting { waiter.resume(returning: value) }
    for entry in calls { entry.call(value) }
  }

  /// Runs `callback` once the future settles, or at once when it has. Returns a token that `off`
  /// takes, so a waiter that stops waiting releases what its callback holds.
  @discardableResult
  func then(_ callback: @escaping @ZeptosActor (Value) -> Void) -> Int {
    if let settled {
      callback(settled)
      return 0
    }
    tokens += 1
    callbacks.append((tokens, callback))
    return tokens
  }

  /// Removes the callback `then` returned `token` for.
  func off(_ token: Int) {
    callbacks.removeAll { $0.token == token }
  }

  /// The settled value.
  var value: Value {
    get async {
      if let settled { return settled }
      return await withCheckedContinuation { waiters.append($0) }
    }
  }

  /// A future of `body`, which starts now in its own task.
  static func run(_ body: @escaping @ZeptosActor () async -> Value) -> Future<Value> {
    let future = Future<Value>()
    Task { @ZeptosActor in future.resolve(await body()) }
    return future
  }

  /// The first of `futures` to settle. Once one settles, the race leaves the others, so a
  /// long-lived loser, such as a session's stop signal, holds no settled value.
  static func race(_ futures: [Future<Value>]) -> Future<Value> {
    let first = Future<Value>()
    var joined: [(future: Future<Value>, token: Int)] = []
    for future in futures {
      if first.isSettled { break }
      joined.append((future, future.then { first.resolve($0) }))
    }
    if first.isSettled {
      for entry in joined { entry.future.off(entry.token) }
    } else {
      first.then { _ in for entry in joined { entry.future.off(entry.token) } }
    }
    return first
  }
}

/// A timer, as `setTimeout`, which `cancel` clears.
@ZeptosActor final class Timer {
  private var task: Task<Void, Never>?

  /// Calls `fire` after `ms` milliseconds unless cancelled first.
  init(ms: Double, _ fire: @escaping @ZeptosActor () -> Void) {
    task = Task { @ZeptosActor in
      try? await Task.sleep(nanoseconds: nanoseconds(ms))
      if Task.isCancelled { return }
      fire()
    }
  }

  /// Clears the timer, so it never fires.
  func cancel() {
    task?.cancel()
    task = nil
  }
}

/// `ms` in nanoseconds, from 0 to about 570 years. A wait from outside the process, such as a
/// brain's `yield_time_ms`, can exceed `UInt64` nanoseconds, where the conversion would trap.
nonisolated func nanoseconds(_ ms: Double) -> UInt64 {
  if !(ms > 0) { return 0 }
  return UInt64(min(ms, 1.8e13) * 1_000_000)
}

/// Waits `ms` milliseconds.
func sleep(ms: Double) async {
  try? await Task.sleep(nanoseconds: nanoseconds(ms))
}

/// Ends an operation, as a JavaScript `AbortController` does: it aborts its `signal` once.
@ZeptosActor public final class AbortController {
  /// The signal this controller aborts.
  public let signal = AbortSignal()

  /// Creates a controller whose signal has not aborted.
  public init() {}

  /// Aborts the signal, which runs each of its listeners once.
  public func abort() { signal.fire() }
}

/// Reports that an operation should end, as a JavaScript `AbortSignal` does.
@ZeptosActor public final class AbortSignal {
  /// Whether the signal aborted.
  public private(set) var aborted = false
  private var listeners: [(UInt64, @ZeptosActor () -> Void)] = []
  private var next: UInt64 = 0

  init() {}

  /// A signal that aborts once any of `signals` aborts.
  public static func any(_ signals: [AbortSignal]) -> AbortSignal {
    let joined = AbortSignal()
    for signal in signals {
      if signal.aborted {
        joined.fire()
        break
      }
      _ = signal.onAbort { joined.fire() }
    }
    return joined
  }

  /// Runs `listener` once the signal aborts, or at once when it has. Returns the token that
  /// `removeListener` takes.
  @discardableResult
  public func onAbort(_ listener: @escaping @ZeptosActor () -> Void) -> UInt64 {
    if aborted {
      listener()
      return 0
    }
    next += 1
    listeners.append((next, listener))
    return next
  }

  /// Removes the listener `token` names.
  public func removeListener(_ token: UInt64) {
    listeners.removeAll { $0.0 == token }
  }

  /// Waits until the signal aborts.
  public func wait() async {
    if aborted { return }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      onAbort { done.resume() }
    }
  }

  /// Throws `AbortError` once the signal aborted.
  public func throwIfAborted() throws {
    if aborted { throw AbortError() }
  }

  fileprivate func fire() {
    guard !aborted else { return }
    aborted = true
    let calls = listeners
    listeners = []
    for call in calls { call.1() }
  }
}

/// What an aborted operation throws.
public struct AbortError: ZeptosError {
  public let name = "AbortError"
  public let shortMessage = "This operation was aborted."
}

/// A typed event name of the emitter whose map `Map` names, as a key of a TypeScript `EventMap`.
public struct EventKey<Map, Value>: Sendable {
  /// The event's name.
  public let name: String

  /// The key of event `name`.
  public init(_ name: String) { self.name = name }
}

/// A listener registered on an emitter, which `off` takes. Swift closures have no identity, so
/// `on` returns this token where TypeScript passes the same function to `off`.
public struct Listener: Hashable, Sendable {
  let id: UInt64
}

/// What a listener that threw reports to the `error` event.
public struct ListenerError: Sendable {
  /// What the listener threw.
  public let error: Error
  /// The event whose listener threw.
  public let event: String?
}

/// Typed event listeners: `on`, `once`, `off`, `addListener`, `removeListener`,
/// `removeAllListeners`, and `listenerCount`, with the semantics of eventemitter3, as
/// `internal/Emitter.ts` has them. A listener that throws reports to `error` and the next
/// listener runs.
@ZeptosActor public class Emitter<Map> {
  private struct Entry {
    let id: UInt64
    let once: Bool
    let call: @ZeptosActor (Any) throws -> Void
  }

  private var entries: [String: [Entry]] = [:]
  private var next: UInt64 = 0

  init() {}

  /// Adds `listener` for `event`.
  @discardableResult
  public func on<Value>(
    _ event: EventKey<Map, Value>, _ listener: @escaping @ZeptosActor (Value) throws -> Void
  ) -> Listener {
    add(event.name, once: false, listener)
  }

  /// Adds `listener` for `event`. Same as `on`.
  @discardableResult
  public func addListener<Value>(
    _ event: EventKey<Map, Value>, _ listener: @escaping @ZeptosActor (Value) throws -> Void
  ) -> Listener {
    add(event.name, once: false, listener)
  }

  /// Adds `listener` for the next `event` only.
  @discardableResult
  public func once<Value>(
    _ event: EventKey<Map, Value>, _ listener: @escaping @ZeptosActor (Value) throws -> Void
  ) -> Listener {
    add(event.name, once: true, listener)
  }

  /// Removes `listener` from `event`.
  public func off<Value>(_ event: EventKey<Map, Value>, _ listener: Listener) {
    remove(event.name) { $0.id == listener.id }
  }

  /// Removes `listener` from `event`. Same as `off`.
  public func removeListener<Value>(_ event: EventKey<Map, Value>, _ listener: Listener) {
    remove(event.name) { $0.id == listener.id }
  }

  /// Removes every listener of `event`, or of every event when nil.
  public func removeAllListeners<Value>(_ event: EventKey<Map, Value>? = nil) {
    if let event { entries[event.name] = nil } else { entries = [:] }
  }

  /// Removes every listener of every event.
  public func removeAllListeners() { entries = [:] }

  /// The number of listeners of `event`.
  public func listenerCount<Value>(_ event: EventKey<Map, Value>) -> Int {
    entries[event.name]?.count ?? 0
  }

  private func add<Value>(
    _ name: String, once: Bool, _ listener: @escaping @ZeptosActor (Value) throws -> Void
  ) -> Listener {
    next += 1
    let entry = Entry(id: next, once: once) { value in
      if let value = value as? Value { try listener(value) }
    }
    entries[name, default: []].append(entry)
    return Listener(id: next)
  }

  private func remove(_ name: String, where drop: (Entry) -> Bool) {
    let kept = (entries[name] ?? []).filter { !drop($0) }
    entries[name] = kept.isEmpty ? nil : kept
  }

  private func call(_ name: String, _ value: Any) -> [Error] {
    var thrown: [Error] = []
    // A snapshot: a listener added during the emit runs from the next one.
    for entry in entries[name] ?? [] {
      if entry.once { remove(name) { $0.id == entry.id } }
      do { try entry.call(value) } catch { thrown.append(error) }
    }
    return thrown
  }

  /// Calls every listener of `event` with `value`. A listener that throws reports to `error`.
  func emit<Value>(_ event: EventKey<Map, Value>, _ value: Value) {
    let thrown = call(event.name, value)
    if event.name == "error" { return }
    for error in thrown { _ = call("error", ListenerError(error: error, event: event.name)) }
  }
}

/// A random UUID in lowercase, as `crypto.randomUUID()` writes it.
func randomUUID() -> String { UUID().uuidString.lowercased() }

/// The monotonic clock in milliseconds, as `performance.now()` reads it.
func monotonicMs() -> Double {
  Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
}

/// The wall clock in whole milliseconds since the epoch, as `Date.now()` reads it.
func wallMs() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

/// `bytes` in standard base64.
func base64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }
