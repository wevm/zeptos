import CZeptos

/// The frame ABI of `src/hand/wasm.zig`, as `internal/Hand.ts` calls it. The static library
/// borrows Swift buffers for one call. Copy both strings before freeing a result.
@ZeptosActor enum HandCodec {
  struct Catalog {
    let hand: Plugin.Workspace.Hand
    let resumable: Bool
    let runtime: String
  }

  private struct Frame {
    let kind: UInt32
    let failed: Bool
    let value: UInt32
    let text: String
    let extra: String?

    init(_ result: OpaquePointer?) throws {
      guard let result else { throw Hand.AttachError(reason: "bad-frame") }
      defer { zh_result_free(result) }
      kind = zh_result_kind(result)
      failed = zh_result_error(result) == 1
      value = zh_result_value(result)
      text = Self.string(zh_result_ptr(result), zh_result_len(result))
      extra = zh_result_extra(result) == 1
        ? Self.string(zh_result_extra_ptr(result), zh_result_extra_len(result)) : nil
    }

    private static func string(_ pointer: UnsafePointer<UInt8>?, _ count: UInt32) -> String {
      String(decoding: UnsafeBufferPointer(start: pointer, count: Int(count)), as: UTF8.self)
    }
  }

  private static func bytes(
    _ text: String, _ body: (UnsafePointer<UInt8>?, UInt32) -> OpaquePointer?
  ) throws -> Frame {
    var input = text
    return try input.withUTF8 { buffer in
      guard let count = UInt32(exactly: buffer.count) else {
        throw Hand.AttachError(reason: "bad-frame")
      }
      return try Frame(body(buffer.baseAddress, count))
    }
  }

  /// What a request asks of the hand.
  enum Ask {
    case call(Plugin.Workspace.Call)
    /// Ends the session's turn.
    case endTurn
    case piece(Piece)
  }

  /// A piece of a cell operation: its payload's bytes from `at`, or with nil `data` a request for
  /// its report's bytes from `at`.
  struct Piece {
    let at: Int
    let data: ArraySlice<UInt8>?
    let more: Bool
    let run: UInt64
    let step: CellModule.Step
  }

  static func catalog(_ text: String) throws -> Catalog {
    let frame = try bytes(text) { zh_catalog($0, $1) }
    // Without a runtime id a restart could turn an unknown outcome into a false non-dispatch.
    guard frame.kind == 0, let fields = try? JSON.parse(text),
      let runtime = fields["runtime_id"]?.string
    else { throw Hand.AttachError(reason: "bad-frame") }
    return Catalog(
      hand: .init(
        cells: !frame.failed, name: frame.text, tools: Int(frame.value), workspace: frame.extra),
      resumable: fields["resumable"]?.bool == true, runtime: runtime)
  }

  static func request(
    _ ask: Ask, id: UInt64, resumable: Bool, fresh: Bool, session: String, turn: UInt32,
    host: String
  ) throws -> String {
    let flag: UInt32 = resumable ? 1 : 0
    let call: Plugin.Workspace.Call
    switch ask {
    case .call(let asked): call = asked
    case .endTurn: return try bytes(session) { zh_cancel_turn(id, flag, $0, $1) }.text
    case .piece(let piece):
      let step = piece.step
      let at = UInt64(piece.at)
      return try bytes(step.sessionId) { name, count in
        guard let data = piece.data else {
          return zh_cell_read(id, flag, name, count, piece.run, step.op, at)
        }
        return data.withUnsafeBufferPointer {
          zh_cell_step(
            id, flag, name, count, piece.run, step.op, at, $0.baseAddress, UInt32($0.count),
            piece.more ? 1 : 0, UInt64(clamping: step.limits.interruptChecks),
            UInt64(clamping: step.limits.memoryBytes))
        }
      }.text
    }
    let tools = call.tools?.names.joined(separator: "\n") ?? ""
    let fields = [call.harness, call.model, call.sessionId, call.callId, host, call.name,
      call.input, tools]
    let lengths = fields.map { $0.utf8.count }
    guard lengths.allSatisfy({ UInt32(exactly: $0) != nil }) else {
      throw Hand.AttachError(reason: "bad-frame")
    }
    let n = lengths.map { UInt32($0) }
    // A single allocation keeps the eight byte ranges live together across the C call.
    var storage: [UInt8] = []
    storage.reserveCapacity(lengths.reduce(0, +))
    let offsets = fields.map { field in
      let start = storage.count
      storage.append(contentsOf: field.utf8)
      return start
    }
    return try storage.withUnsafeBufferPointer { buffer in
      let p = offsets.map { buffer.baseAddress?.advanced(by: $0) }
      if call.cell {
        return try Frame(zh_cell(
          id, flag, p[0], n[0], p[1], n[1], p[2], n[2], p[3], n[3], turn,
          p[4], n[4], p[5], n[5], p[6], n[6], p[7], n[7])).text
      }
      return try Frame(zh_call(
        id, flag | (fresh ? 2 : 0), p[0], n[0], p[1], n[1], p[2], n[2], p[3], n[3], turn,
        p[4], n[4], p[5], n[5], p[6], n[6])).text
    }
  }

  /// The `run_on_hand` tool for hands that say what they are good for.
  static func offloadTool(_ hands: [(id: String, description: String)]) throws -> Plugin.Tool {
    let input = JSON.array(
      hands.map {
        .object([("id", .string($0.id)), ("description", .string($0.description))])
      })
    let frame = try bytes(input.text) { zh_offload_tool($0, $1) }
    return Plugin.Tool(
      description: frame.text, inputSchema: try JSON.parse(frame.extra ?? "{}"),
      name: "run_on_hand")
  }

  /// Runs one `run_on_hand` call, as `offload` in `internal/Hand.ts`: `reach` returns the
  /// directory of the hand the model named, and `run` runs one `sh.command` on either hand.
  static func offload(
    _ input: String, own: String, here: String, reach: (String) async -> String?,
    run: (_ hand: String, _ input: String) async -> (error: Bool, text: String)
  ) async throws -> (error: Bool, text: String) {
    var strings = (Array(input.utf8), Array(own.utf8), Array(here.utf8))
    let key = UInt64.random(in: 0...UInt64.max)
    guard
      let call = zh_offload_open(
        strings.0, UInt32(strings.0.count), strings.1, UInt32(strings.1.count), key)
    else { throw Hand.AttachError(reason: "bad-frame") }
    defer { zh_offload_close(call) }
    let named = try Frame(zh_offload_hand(call))
    if named.failed { return (true, named.text) }
    let there = await reach(named.text)
    strings.0 = Array((there ?? "").utf8)
    var step = try Frame(
      zh_offload_start(
        call, there == nil ? 0 : 1, strings.2, UInt32(strings.2.count), strings.0,
        UInt32(strings.0.count)))
    while step.kind != 0 {
      let reply = await run(step.kind == 1 ? own : named.text, step.text)
      step = try bytes(reply.text) { zh_offload_next(call, reply.error ? 1 : 0, $0, $1) }
    }
    return (step.failed, step.text)
  }

  /// The frame that drops the cell that operation `op` last drove, or with nil every cell.
  static func drop(_ session: String, op: UInt64?, id: UInt64, run: UInt64) throws -> String {
    try bytes(session) { zh_cell_drop(id, $0, $1, run, op ?? 0) }.text
  }

  static func callbackResult(_ id: UInt64, _ answer: (Bool, String)) throws -> String {
    try bytes(answer.1) { zh_callback_result(id, answer.0 ? 1 : 0, $0, $1) }.text
  }

  static func reply(_ text: String, id: UInt64, ask: Ask) throws -> (Bool, String)? {
    if case .endTurn = ask {
      // CancelTurn returns null, not a tool output. Only the reply's id matters here.
      let fields = try JSON.parse(text)
      guard fields["type"]?.string == "reply", fields["id"]?.number == Double(id) else {
        return nil
      }
      return (fields["result"]?["Err"] != nil, "")
    }
    let frame = try bytes(text) {
      switch ask {
      case .call(let call) where call.cell: zh_cell_reply($0, $1, id)
      case .piece: zh_value($0, $1, id)
      default: zh_reply($0, $1, id)
      }
    }
    if frame.kind == 1 { return nil }
    guard frame.kind == 0 else { throw Hand.AttachError(reason: "bad-frame") }
    return (frame.failed, frame.text)
  }
}
