import CZeptos
import Foundation

/// A session's inbox and lease over the client's store, through the inbox exports of the static
/// library (`src/inbox/wasm.zig`), as `internal/Inbox.ts` runs them through `zeptos-inbox.wasm`.
/// The module decides every row, and this file reads and appends them. A sender appends its
/// message and waits for the owner's answer row (`send`). An owner holds the lease, renews it,
/// claims each message, and appends its answer (`acquire`). Each rule here carries its law from
/// `specs/008-inbox`.
enum InboxCore {
  /// How long a lease lasts unless its holder renews it, in ms.
  static let defaultLeaseMs = 30_000
  /// How often a sender and an owner read the scope, in ms.
  static let pollMs: Double = 100
  /// The same for a store that reports each row that lands, whose reads may cross a network.
  private static let watchedMs: Double = 5000
  /// The most messages that wait unclaimed.
  private static let limit: UInt32 = 64
  private static let page = 256

  /// An answer of the inbox.
  static let answers: Set<String> = [
    "busy", "cancelled", "closing", "conflict", "existing", "inbox-full", "invalid-command", "lost",
    "moved", "not-queued", "not-running", "out-of-memory", "queue-full", "queued", "refused",
    "replaced", "sent", "steered", "switched", "too-large", "unknown-agent", "unowned",
    "unread-full", "withdrawn",
  ]

  /// One process's view of a scope's rows.
  @ZeptosActor final class Log {
    private let log: OpaquePointer
    private let scope: String
    private let store: Store
    let fence: Store.Fence

    init(sessionId: String, store: Store) throws {
      scope = "inbox/\(sessionId)"
      self.store = store
      fence = Store.Fence(owner: randomUUID(), scope: scope)
      let me = Array(fence.owner.utf8)
      guard let log = me.withUnsafeBufferPointer({ zi_open($0.baseAddress, UInt32($0.count), limit) })
      else { throw outOfMemory() }
      self.log = log
    }

    private func with<Value>(_ text: String, _ body: (UnsafePointer<UInt8>?, UInt32) -> Value) -> Value {
      let bytes = Array(text.utf8)
      return bytes.withUnsafeBufferPointer { body($0.baseAddress, UInt32($0.count)) }
    }

    private func take(_ result: OpaquePointer?) throws -> (kind: UInt32, text: String, value: UInt32) {
      guard let result else { throw outOfMemory() }
      defer { zi_result_free(result) }
      let len = Int(zi_result_len(result))
      let text =
        len == 0
        ? "" : String(decoding: UnsafeBufferPointer(start: zi_result_ptr(result), count: len), as: UTF8.self)
      return (zi_result_kind(result), text, zi_result_value(result))
    }

    private func ingest(_ row: String) throws {
      if with(row, { zi_ingest(log, $0, $1) }) == 0 { throw outOfMemory() }
    }

    func append(_ expected: Int, _ row: String) async throws -> Bool {
      do {
        try await store.append(scope, expected, [row])
      } catch is Store.ConflictError {
        return false
      }
      if Int(zi_length(log)) == expected { try ingest(row) }
      return true
    }

    func answerRow(_ seq: UInt64, _ text: String) throws -> String {
      try take(with(text) { zi_answer_row(log, seq, $0, $1) }).text
    }
    func answered() { zi_answered(log) }
    func claimRow(_ seq: UInt64) throws -> String { try take(zi_claim_row(log, seq)).text }

    func claimed(_ seq: UInt64) async throws -> String? {
      let result = try take(zi_claimed(log, seq))
      if result.kind != 0 { return nil }
      if !result.text.isEmpty { return result.text }
      let row = try await store.read(scope, Int(seq) - 1, 1).first ?? ""
      return try take(with(row) { zi_body(log, seq, $0, $1) }).text
    }

    func close() { zi_close(log) }
    func crashes() -> UInt32 { zi_crashes(log) }
    func existing(_ known: Bool) -> Bool { zi_existing(log, known ? 1 : 0) == 1 }

    func identify(host: String, pid: UInt32) throws {
      if with(host, { zi_identify(log, $0, $1, pid) }) == 0 { throw outOfMemory() }
    }

    func leaseRow(_ until: Double) throws -> String {
      try take(zi_lease_row(log, UInt64(max(0, until)))).text
    }
    func length() -> Int { Int(zi_length(log)) }
    func mayLease(_ now: Double, dead: Bool) -> Bool {
      zi_may_lease(log, UInt64(now), dead ? 1 : 0) == 1
    }
    func next() -> UInt64 { zi_next(log) }
    func owned() -> Bool { zi_owned(log) == 1 }
    func probe(_ now: Double) -> UInt32 { zi_probe(log, UInt64(now)) }
    func quiet() -> Bool { zi_quiet(log) == 1 }

    /// Ingests every row past the ones this process read.
    func readNew() async throws {
      while true {
        let from = length()
        let rows = try await store.read(scope, from, page)
        for (i, row) in rows.enumerated() where from + i == length() { try ingest(row) }
        if rows.count < page { return }
      }
    }

    /// Starts reading at the last lease row with `open`, so a long inbox is not read whole.
    func seek() async throws {
      if let base = try await InboxCore.seek(store, scope, isBase: InboxCore.isBase) {
        zi_begin(log, UInt32(base))
      }
    }

    func send(_ command: String, _ now: Double) throws -> (kind: UInt32, text: String, value: UInt32) {
      try take(with(command) { zi_send(log, $0, $1, UInt64(now)) })
    }
    func sent(_ expected: UInt32) { zi_sent(log, expected) }
    func storing(_ record: [UInt8]) -> Bool { record.count >= 16 && zi_storing(log, record) == 1 }
  }

  /// The position of the last row of `scope` that `isBase` accepts, or nil when its last four
  /// pages hold none or it is shorter than one page.
  @ZeptosActor static func seek(_ store: Store, _ scope: String, isBase: (String) -> Bool)
    async throws -> Int?
  {
    func exists(_ position: Int) async throws -> Bool {
      try await store.read(scope, position, 1).count == 1
    }
    if !(try await exists(page)) { return nil }
    var known = page
    var missing = page * 2
    while try await exists(missing) {
      known = missing
      missing *= 2
    }
    while missing - known > 1 {
      let mid = known + (missing - known) / 2
      if try await exists(mid) { known = mid } else { missing = mid }
    }
    var end = known + 1
    for _ in 0..<4 {
      let from = max(0, end - page)
      let rows = try await store.read(scope, from, end - from)
      for i in stride(from: rows.count - 1, through: 0, by: -1) where isBase(rows[i]) {
        return from + i
      }
      if from == 0 { return nil }
      end = from
    }
    return nil
  }

  /// Whether `row` of an inbox is one a reader may start at.
  static func isBase(_ row: String) -> Bool {
    let bytes = Array(row.utf8)
    return bytes.withUnsafeBufferPointer { zi_base($0.baseAddress, UInt32($0.count)) } == 1
  }

  /// Sends `command` to session `sessionId` and waits for its owner's answer. The first check comes
  /// after 1 ms and each wait doubles up to `pollMs`, since an owner that heard of the row
  /// answers within a few milliseconds.
  @ZeptosActor static func send(
    command: String, sessionId: String, signal: AbortSignal?, store: Store
  ) async throws -> String {
    let log = try Log(sessionId: sessionId, store: store)
    defer { log.close() }
    try await log.seek()
    var waitMs = 1.0
    while true {
      try signal?.throwIfAborted()
      try await log.readNew()
      let next = try log.send(command, wallMs())
      switch next.kind {
      case 0:
        if try await log.append(Int(next.value), next.text) { log.sent(next.value) }
      case 1:
        await sleep(ms: waitMs)
        waitMs = min(waitMs * 2, pollMs)
      case 2: return answers.contains(next.text) ? next.text : "refused"
      case 3: return "inbox-full"
      default: return ["unowned", "withdrawn", "lost"][Int(min(next.value, 2))]
      }
    }
  }

  /// A message an owner claimed.
  struct Claim {
    var command: String
    var seq: UInt64
  }

  /// The owner of a session's lease.
  @ZeptosActor final class Owner {
    let fence: Store.Fence
    let answer: (Claim, String) async throws -> Void
    /// A view of a store whose calls fail once they last past the lease's margin.
    let bounded: (Store) -> Store
    /// The last message this process claimed, by its row's position plus one, or 0.
    let claimed: () -> UInt64
    /// Holds the lease and reads the rows since the last read, so a lease that another process took
    /// is known now and not at the next renewal. Throws `LeaseLostError` then.
    let confirm: () async throws -> Void
    /// How many holders stopped in the middle of the turn this process goes on with.
    let crashes: UInt32
    let existing: (Bool) -> Bool
    /// Renews the lease once a third of it passed. Throws `LeaseLostError` once another process
    /// holds it. Nil when no renewal is due.
    let hold: () throws -> Future<Result<Void, Error>>?
    let lost: () -> Bool
    /// The next message this process claimed, or nil. Unless told that a row landed, it reads at
    /// most every 100 ms, or every 5 s from a store that reports each row.
    let poll: (Bool) async throws -> Claim?
    /// Releases the lease when nothing waits (X4). With `true`, the lease ends at once but does
    /// not read as released, since a turn is open (`specs/009-follow` F9).
    let release: (Bool) async -> Void
    /// The next `hold` comes before the append of this journal record. The first record of a turn
    /// ends the count of the holders that stopped before it.
    let storing: ([UInt8]) -> Void
    /// Calls the closure for each row of the inbox that lands, until the signal aborts.
    let watch: (AbortSignal, @escaping @ZeptosActor () -> Void) -> Void

    init(
      fence: Store.Fence,
      answer: @escaping (Claim, String) async throws -> Void,
      bounded: @escaping (Store) -> Store, claimed: @escaping () -> UInt64,
      confirm: @escaping () async throws -> Void, crashes: UInt32,
      existing: @escaping (Bool) -> Bool,
      hold: @escaping () throws -> Future<Result<Void, Error>>?, lost: @escaping () -> Bool,
      poll: @escaping (Bool) async throws -> Claim?, release: @escaping (Bool) async -> Void,
      storing: @escaping ([UInt8]) -> Void,
      watch: @escaping (AbortSignal, @escaping @ZeptosActor () -> Void) -> Void
    ) {
      self.fence = fence
      self.answer = answer
      self.bounded = bounded
      self.claimed = claimed
      self.confirm = confirm
      self.crashes = crashes
      self.existing = existing
      self.hold = hold
      self.lost = lost
      self.poll = poll
      self.release = release
      self.storing = storing
      self.watch = watch
    }

    /// Waits for a due renewal, rethrowing its failure.
    func held() async throws {
      if let renewal = try hold() { try await renewal.value.get() }
    }
  }

  /// The two clocks one moment reads.
  private struct Moment {
    var monotonic: Double
    var wall: Double
  }

  private static func moment() -> Moment { Moment(monotonic: monotonicMs(), wall: wallMs()) }

  /// The time since `from` on whichever clock moved more, so neither a suspended monotonic clock
  /// nor a wall clock stepped back shortens a lease.
  private static func age(_ from: Moment) -> Double {
    let now = moment()
    return max(0, now.monotonic - from.monotonic, now.wall - from.wall)
  }

  /// This machine and process, for the lease rows: the host name and the pid.
  static func identity() -> (host: String, pid: UInt32) {
    // `gethostname` reads the name without the network lookup `ProcessInfo.hostName` may make.
    var name = [CChar](repeating: 0, count: 256)
    gethostname(&name, name.count)
    let end = name.firstIndex(of: 0) ?? name.count
    let host = String(decoding: name[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return (host, UInt32(ProcessInfo.processInfo.processIdentifier))
  }

  /// Whether process `pid` still runs.
  private static func alive(_ pid: UInt32) -> Bool {
    kill(pid_t(pid), 0) == 0 || errno != ESRCH
  }

  /// Takes session `sessionId`'s lease (X1), or returns nil while another process holds it.
  @ZeptosActor static func acquire(leaseMs: Int, sessionId: String, store: Store) async throws
    -> Owner?
  {
    let state = OwnerState()
    let lease = Double(leaseMs)
    let bounded = { (base: Store) -> Store in
      Store.from(
        append: { scope, expected, rows in
          try await state.within(lease) { try await base.append(scope, expected, rows) }
        },
        follow: base.follow,
        read: { scope, from, limit in
          try await state.within(lease) { try await base.read(scope, from, limit) }
        },
        send: base.send, session: base.session, treeSnapshot: base.treeSnapshot, wake: base.wake)
    }
    let log = try Log(sessionId: sessionId, store: bounded(store))
    let taken: Bool
    do {
      taken = try await {
        let me = identity()
        try log.identify(host: me.host, pid: me.pid)
        try await log.seek()
        for _ in 0..<8 {
          try await log.readNew()
          let started = moment()
          let probed = log.probe(started.wall)
          if !log.mayLease(started.wall, dead: probed != 0 && !alive(probed)) { return false }
          if !(try await log.append(log.length(), try log.leaseRow(started.wall + lease))) {
            continue
          }
          state.renewed = started
          state.taken = true
          state.tookAt = started
          return log.owned()
        }
        throw BaseError("The inbox lease could not be written.")
      }()
    } catch {
      log.close()
      throw error
    }
    if !taken {
      log.close()
      return nil
    }

    let lose = { () -> Error in
      state.lost = true
      return LeaseLostError(sessionId: sessionId)
    }

    let renew = { (started: Moment) async throws in
      let at = state.tookAt.wall + max(0, started.monotonic - state.tookAt.monotonic).rounded(.down)
      while true {
        if !log.mayLease(at, dead: false) { throw lose() }
        if try await log.append(log.length(), try log.leaseRow(at + lease)) { break }
        try await log.readNew()
      }
      if !log.owned() { throw lose() }
      state.renewed = started
      state.stale = false
    }

    let hold = { () throws -> Future<Result<Void, Error>>? in
      if state.lost { throw LeaseLostError(sessionId: sessionId) }
      let started = moment()
      let held = age(state.renewed)
      if held < (lease / 3).rounded(.down) && !state.stale { return nil }
      return Future.run {
        do {
          try await renew(started)
        } catch let error as LeaseLostError {
          return .failure(error)
        } catch {
          // A store outage leaves the previous term in force until its margin. A row that still
          // counts the crashes of an earlier turn stops the record behind it (B11).
          if state.stale { return .failure(error) }
        }
        // A successful renewal can also return after its term if the process stalls in the store.
        if state.lost || age(state.renewed) >= lease - (lease / 4).rounded(.down) {
          return .failure(lose())
        }
        return .success(())
      }
    }

    // Writes the answer that is owed. A second row for one message changes nothing.
    let settle = { () async throws in
      guard let row = state.owed else { return }
      while true {
        if !log.owned() { throw lose() }
        if try await log.append(log.length(), row) { break }
        try await log.readNew()
      }
      state.owed = nil
      log.answered()
    }

    let owner = Owner(
      fence: log.fence,
      answer: { claim, text in
        state.owed = try log.answerRow(claim.seq, text)
        try await settle()
      },
      bounded: bounded,
      claimed: { state.claimed },
      confirm: {
        if let renewal = try hold() { try await renewal.value.get() }
        try await log.readNew()
        if !log.owned() { throw lose() }
      },
      crashes: log.crashes(),
      existing: { log.existing($0) },
      hold: hold,
      lost: { state.lost },
      poll: { landed in
        if let renewal = try hold() { try await renewal.value.get() }
        try await settle()
        let at = monotonicMs()
        let readMs = store.follow == nil ? pollMs : watchedMs
        if !landed && at - state.readAt < readMs { return nil }
        state.readAt = at
        try await log.readNew()
        var seq = log.next()
        while seq != 0 {
          if !log.owned() { throw lose() }
          if !(try await log.append(log.length(), try log.claimRow(seq))) {
            try await log.readNew()
            seq = log.next()
            continue
          }
          state.claimed = seq
          if let command = try await log.claimed(seq) { return Claim(command: command, seq: seq) }
          seq = log.next()
        }
        return nil
      },
      release: { cut in
        defer { log.close() }
        if state.lost { return }
        try? await log.readNew()
        try? await settle()
        if log.owned() && log.quiet() {
          _ = try? await log.append(log.length(), try log.leaseRow(cut ? wallMs() : 0))
        }
      },
      storing: { if !state.lost && log.storing($0) { state.stale = true } },
      watch: { signal, landed in
        // The session's own timer reads a store that does not report its rows.
        if store.follow == nil { return }
        let tail = Rows.Tail(
          scope: log.fence.scope, from: { log.length() }, heard: { _, _ in landed() })
        Task { @ZeptosActor in try? await Rows.tail(store, tail, signal: signal) }
      })
    return owner
  }

  @ZeptosActor private final class OwnerState {
    var renewed = Moment(monotonic: 0, wall: 0)
    var tookAt = Moment(monotonic: 0, wall: 0)
    var claimed: UInt64 = 0
    var readAt: Double = 0
    var lost = false
    /// The answer row that the store did not take, which the next `poll` writes, since the
    /// command already ran.
    var owed: String?
    /// The lease row counts crashes from before the turn that starts, so the next `hold` writes it
    /// again.
    var stale = false
    var taken = false
    /// The renewal whose term a store call outlasted, after which every other call fails at once.
    var outlasted: Double?

    /// Fails a store call that lasts past the lease's margin, since the owner must stop what runs
    /// before another process may take the lease (X1). The row may land all the same. A call that
    /// starts past the margin, as after a machine slept, gets a quarter of the term.
    func within<Value: Sendable>(
      _ lease: Double, _ call: @escaping @ZeptosActor () async throws -> Value
    ) async throws -> Value {
      if !taken { return try await call() }
      let term = renewed.monotonic
      let silent = BaseError("The store did not answer within the lease.")
      if outlasted == term { throw silent }
      let quarter = (lease / 4).rounded(.down)
      let left = lease - quarter - InboxCore.age(renewed)
      let answer = Future<Result<Value, Error>>.run {
        do { return .success(try await call()) } catch { return .failure(error) }
      }
      let ended = Future<Result<Value, Error>>()
      let timer = Task { @ZeptosActor in
        await sleep(ms: left > 0 ? left : quarter)
        if Task.isCancelled { return }
        self.outlasted = term
        ended.resolve(.failure(silent))
      }
      defer { timer.cancel() }
      return try await Future.race([answer, ended]).value.get()
    }
  }

  /// What an owner throws once another process holds its lease.
  struct LeaseLostError: ZeptosError {
    let name = "Inbox.LeaseLostError"
    let shortMessage: String

    init(sessionId: String) {
      shortMessage = "The lease of session \"\(sessionId)\" passed to another process."
    }
  }

  private static func outOfMemory() -> BaseError {
    BaseError("The inbox module is out of memory.")
  }
}
