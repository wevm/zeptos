import CZeptos

/// One process's view of a device's pending list, inbox, and copy of the log, through the remote
/// exports of the static library (`src/remote/wasm.zig`), as `internal/Remote.ts` runs them. The
/// module decides each step (`specs/009-follow`), and `Follow` carries them out.
@ZeptosActor final class RemoteDevice {
  /// The most messages that wait unclaimed in an inbox, `limits.inbox`.
  private static let inboxLimit: UInt32 = 64

  /// What a device does next, `Plan` in `src/remote/device.zig`.
  struct Plan {
    enum Kind: UInt32 { case none, send, admit, wake, drop, refuse, copy, read, mark, upload }

    /// The input that `send`, `admit`, `drop`, and `refuse` name.
    let id: UInt64
    /// The step.
    let kind: Kind
    /// The row of `send`, `drop`, `refuse`, and `mark`, the command of `admit`, or the digest of
    /// `upload`.
    let text: String
    /// The rows to skip for `copy`, the position to read from for `read`, or the rows of the file
    /// for `upload`.
    let value: Int
  }

  private let device: OpaquePointer

  /// Opens a view with at most `pending` inputs.
  init(pending: Int) throws {
    let me = Array(randomUUID().utf8)
    guard
      let device = me.withUnsafeBufferPointer({
        zr_open($0.baseAddress, UInt32($0.count), UInt32(pending), Self.inboxLimit)
      })
    else { throw Self.outOfMemory() }
    self.device = device
  }

  func close() { zr_close(device) }

  private static func with<Value>(_ text: String, _ body: (UnsafePointer<UInt8>?, UInt32) -> Value)
    -> Value
  {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBufferPointer { body($0.baseAddress, UInt32($0.count)) }
  }

  private func take(_ result: OpaquePointer?) throws -> (kind: UInt32, plan: Plan) {
    guard let result else { throw Self.outOfMemory() }
    defer { zr_result_free(result) }
    let bytes = UnsafeBufferPointer(
      start: zr_result_ptr(result), count: Int(zr_result_len(result)))
    let kind = zr_result_kind(result)
    return (
      kind,
      Plan(
        id: zr_result_id(result), kind: Plan.Kind(rawValue: kind) ?? .none,
        text: bytes.isEmpty ? "" : String(decoding: bytes, as: UTF8.self),
        value: Int(zr_result_value(result)))
    )
  }

  /// The pending row that adds `command`, or nil when the list holds its request already. Throws `CommandError` when the list is full (F8), or the
  /// command is longer than a server takes. With `ready` the caller sends it at once.
  func add(_ command: String, ready: Bool) throws -> String? {
    let row = try take(Self.with(command) { zr_add(device, $0, $1, ready ? 1 : 0) })
    if row.kind == 0 { return row.plan.text }
    if row.kind == 3 { return nil }
    throw Session.CommandError(code: row.kind == 1 ? "pending-full" : "too-large")
  }

  /// The row that marks or ends an input, after rows of another process of the device took its place.
  func again(_ row: String) throws -> Plan {
    try take(Self.with(row) { zr_again(device, $0, $1) }).plan
  }
  func copied(_ length: Int) { zr_copied(device, UInt32(length)) }
  func direct(_ id: UInt64) throws -> Plan { try take(zr_direct(device, id)).plan }
  /// The server, or the brain on this device, refused input `id` for good.
  func deny(_ id: UInt64, code: String) throws -> Plan {
    try take(Self.with(code) { zr_deny(device, id, $0, $1) }).plan
  }
  func hold(_ holding: Bool) { zr_hold(device, holding ? 1 : 0) }
  /// Whether some process holds the session's lease.
  func live(_ now: Double) -> Bool { zr_holder(device, UInt64(now)) != 0 }
  func next(_ now: Double, current: Bool) throws -> Plan {
    try take(zr_next(device, UInt64(now), current ? 1 : 0)).plan
  }
  func rows(from: Int, count: Int) throws -> Plan {
    try take(zr_rows(device, UInt32(from), UInt32(count))).plan
  }
  func show(_ row: String) throws -> Plan {
    try take(Self.with(row) { zr_show(device, $0, $1) }).plan
  }
  /// The remote store holds the file that the last `upload` of input `id` named (F10).
  func uploaded(_ id: UInt64) { zr_uploaded(device, id) }
  /// The row that takes back the input of `requestId`, or no step once an attempt began.
  func withdraw(_ requestId: String) throws -> Plan {
    try take(Self.with(requestId) { zr_withdraw(device, $0, $1) }).plan
  }
  /// The host read the stored list to its end, so an input read from now on was never sent.
  func start() { zr_start(device) }

  var pendingLength: Int { Int(zr_pending_length(device)) }
  func beginPending(_ position: Int) { zr_pending_begin(device, UInt32(position)) }
  func ingestPending(_ row: String) throws {
    if Self.with(row, { zr_pending(device, $0, $1) }) == 0 { throw Self.outOfMemory() }
  }

  var inboxLength: Int { Int(zr_inbox_length(device)) }
  func beginInbox(_ position: Int) { zr_inbox_begin(device, UInt32(position)) }
  func ingestInbox(_ row: String) throws {
    if Self.with(row, { zr_inbox(device, $0, $1) }) == 0 { throw Self.outOfMemory() }
  }

  /// Whether a reader of a pending list may start at `row`.
  static func isPendingBase(_ row: String) -> Bool { with(row) { zr_pending_base($0, $1) } == 1 }

  private static func outOfMemory() -> BaseError {
    BaseError("The remote module is out of memory.")
  }
}
