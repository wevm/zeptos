import Foundation

/// An event the engine published, read from its wire format (`Event.Wire` in TypeScript): the
/// request it belongs to, its place in the session's log, and its typed payload.
public struct Event: Sendable, Equatable, Codable {
  /// The request the event belongs to.
  public var requestId: String { wire.requestId ?? "" }
  /// The event's position in the session's log. Live deltas carry 0.
  public var seq: Int { wire.seq ?? 0 }
  /// When the session published the event, by the clock of the process that ran it. Nil for an event
  /// stored before events carried a time, and for a live delta from another process.
  public var at: Date? { wire.at.map { Date(timeIntervalSince1970: $0 / 1000) } }
  /// On `toolCall` and `toolResult`, the `exec` call whose cell made the call (the session's
  /// `nestedEvents`), or nil for a call the model made itself. TypeScript and Zig hold it in the payload, where a new value would break each
  /// pattern that matches the case.
  public var parentCallId: String? { wire.payload?["parent_call_id"]?.string }
  /// The event's payload, whose case names its type.
  public let payload: Payload

  /// The event's type as the wire names it, such as `run.completed`.
  public var type: String { payload.type }

  /// The payload of each event type.
  public enum Payload: Sendable, Equatable {
    case assistantDelta(Text)
    case assistantMessage(Text)
    case inputAccepted(InputAccepted)
    /// A `prompt.submit` listener blocked the prompt of `requestId`, which was steered into the
    /// request. No model reads it, and the request goes on without it. `reason` is the listener's, or
    /// empty.
    case inputBlocked(reason: String, requestId: String)
    case modelAttemptRetrying(Retrying)
    case modelCompactionCompleted(afterModelCallIndex: Int, usage: CompactionUsage)
    case modelCompactionFailed(afterModelCallIndex: Int, error: String)
    case modelCompactionStarted(
      activeContextTokens: Int, afterModelCallIndex: Int, autoCompactTokenLimit: Int)
    case queued
    case result(steered: Bool)
    case runCompleted(model: String, output: JSON?, usage: Usage)
    case runFailed(error: RunError, model: String, status: String)
    case runStarted(model: String)
    case runSteered(instructionBytes: Int, messageId: String, steerIndex: Int)
    case runYielded(modelCallIndex: Int)
    case running
    case toolCall(arguments: JSON, callId: String, modelCallIndex: Int, tool: String)
    case toolInputDelta(callId: String, modelCallIndex: Int, text: String, tool: String)
    case toolResult(callId: String, result: String, status: String, tool: String)

    /// The type's wire name.
    public var type: String {
      switch self {
      case .assistantDelta: "assistant.delta"
      case .assistantMessage: "assistant.message"
      case .inputAccepted: "input.accepted"
      case .inputBlocked: "input.blocked"
      case .modelAttemptRetrying: "model.attempt.retrying"
      case .modelCompactionCompleted: "model.compaction.completed"
      case .modelCompactionFailed: "model.compaction.failed"
      case .modelCompactionStarted: "model.compaction.started"
      case .queued: "queued"
      case .result: "result"
      case .runCompleted: "run.completed"
      case .runFailed: "run.failed"
      case .runStarted: "run.started"
      case .runSteered: "run.steered"
      case .runYielded: "run.yielded"
      case .running: "running"
      case .toolCall: "tool.call"
      case .toolInputDelta: "tool.input.delta"
      case .toolResult: "tool.result"
      }
    }
  }

  /// The text of an assistant message or delta.
  public struct Text: Sendable, Equatable {
    /// The provider's id for the output item, or nil.
    public let itemId: String?
    /// The model call the text came from.
    public let modelCallIndex: Int
    /// The phase the provider gave the text, or nil.
    public let phase: String?
    /// The text.
    public let text: String
  }

  /// A prompt or steer the engine accepted.
  public struct InputAccepted: Sendable, Equatable {
    /// The files sent with the prompt, without their bytes.
    public let attachments: [Attachment]
    /// The input's text.
    public let input: String
    /// `prompt` or `steer`.
    public let kind: String
    /// The metadata sent with the prompt, which the model never reads, or nil.
    public let meta: JSON?
    /// The request a steer named, or nil.
    public let requestId: String?
    /// The session that accepted it.
    public let sessionId: String
  }

  /// A file a prompt carried, without its bytes.
  public struct Attachment: Sendable, Equatable {
    public let mediaType: String
    public let name: String
    /// The SHA-256 of the file's bytes, in lowercase hex.
    public let sha256: String
  }

  /// A model call attempt that failed and runs again.
  public struct Retrying: Sendable, Equatable {
    public let attempt: Int
    public let delayNs: Double
    public let error: String
    public let errorClass: String
    public let maxAttempts: Int
    public let modelCallIndex: Int
    /// The next attempt, or `attempt` again when the request never left the device.
    public let nextAttempt: Int
    public let serverRequestedDelay: Bool
    public let throttled: Bool
  }

  /// The tokens a compaction spent.
  public struct CompactionUsage: Sendable, Equatable {
    public let cacheCreationInputTokens: Int
    public let cacheReadInputTokens: Int
    public let inputTokens: Int
    public let outputTokens: Int
  }

  /// The tokens a request spent.
  public struct Usage: Sendable, Equatable, Codable {
    private enum CodingKeys: String, CodingKey {
      case costUsd = "cost_usd", inputTokens = "input_tokens", outputTokens = "output_tokens"
    }

    /// The request's model calls at the provider's list price, in dollars. Nil when the price is
    /// unknown or a subscription pays.
    public let costUsd: Double?
    /// Input tokens.
    public let inputTokens: Int
    /// Output tokens.
    public let outputTokens: Int

    /// Creates a usage, as a host restores one it saved.
    public init(costUsd: Double? = nil, inputTokens: Int, outputTokens: Int) {
      self.costUsd = costUsd
      self.inputTokens = inputTokens
      self.outputTokens = outputTokens
    }
  }

  /// Why a run failed: its message, and `model_calls` when it reached the model call limit,
  /// or `crashes` when it stopped its process 6 times in a row.
  public struct RunError: Sendable, Equatable {
    /// `model_calls`, `crashes`, or nil.
    public let code: String?
    /// The failure's text.
    public let message: String
  }

  // Retain the payload so a save preserves fields the typed projection does not read.
  private let wire: Wire
  private struct Wire: Codable, Sendable {
    let protocolVersion: Int?
    let type: String
    let requestId: String?
    let seq: Int?
    let payload: JSON?
    let at: Double?

    enum CodingKeys: String, CodingKey {
      case protocolVersion = "protocol_version", type, requestId = "request_id", seq, payload, at
    }
  }

  public init(from decoder: Decoder) throws { self.init(try Wire(from: decoder)) }
  public func encode(to encoder: Encoder) throws { try wire.encode(to: encoder) }
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.requestId == rhs.requestId && lhs.seq == rhs.seq && lhs.wire.type == rhs.wire.type
      && lhs.payload == rhs.payload && lhs.wire.at == rhs.wire.at
  }

  /// The event of a wire event the engine wrote, as `Event.fromWire` reads it.
  public static func fromWire(_ wire: JSON) -> Event {
    Event(Wire(
      protocolVersion: wire["protocol_version"]?.int, type: wire["type"]?.string ?? "",
      requestId: wire["request_id"]?.string, seq: wire["seq"]?.int, payload: wire["payload"],
      at: wire["at"]?.number))
  }

  private init(_ wire: Wire) {
    self.wire = wire
    let p = wire.payload ?? .object([])
    let int = { (key: String) in p[key]?.int ?? 0 }
    let str = { (key: String) in p[key]?.string ?? "" }
    let text = {
      Text(
        itemId: p["item_id"]?.string, modelCallIndex: int("model_call_index"),
        phase: p["phase"]?.string, text: str("text"))
    }
    payload = {
      switch wire.type {
      case "assistant.delta": return .assistantDelta(text())
      case "assistant.message": return .assistantMessage(text())
      case "input.accepted":
        return .inputAccepted(
          InputAccepted(
            attachments: (p["attachments"]?.array ?? []).map {
              Attachment(
                mediaType: $0["media_type"]?.string ?? "", name: $0["name"]?.string ?? "",
                sha256: $0["sha256"]?.string ?? "")
            },
            input: str("input"), kind: str("kind"), meta: p["meta"],
            requestId: p["request_id"]?.string, sessionId: str("session_id")))
      case "input.blocked":
        return .inputBlocked(reason: str("reason"), requestId: str("request_id"))
      case "model.attempt.retrying":
        return .modelAttemptRetrying(
          Retrying(
            attempt: int("attempt"), delayNs: p["delay_ns"]?.number ?? 0, error: str("error"),
            errorClass: str("error_class"), maxAttempts: int("max_attempts"),
            modelCallIndex: int("model_call_index"), nextAttempt: int("next_attempt"),
            serverRequestedDelay: p["server_requested_delay"]?.bool ?? false,
            throttled: p["throttled"]?.bool ?? false))
      case "model.compaction.completed":
        let u = p["usage"] ?? .object([])
        return .modelCompactionCompleted(
          afterModelCallIndex: int("after_model_call_index"),
          usage: CompactionUsage(
            cacheCreationInputTokens: u["cache_creation_input_tokens"]?.int ?? 0,
            cacheReadInputTokens: u["cache_read_input_tokens"]?.int ?? 0,
            inputTokens: u["input_tokens"]?.int ?? 0, outputTokens: u["output_tokens"]?.int ?? 0))
      case "model.compaction.failed":
        return .modelCompactionFailed(
          afterModelCallIndex: int("after_model_call_index"), error: str("error"))
      case "model.compaction.started":
        return .modelCompactionStarted(
          activeContextTokens: int("active_context_tokens"),
          afterModelCallIndex: int("after_model_call_index"),
          autoCompactTokenLimit: int("auto_compact_token_limit"))
      case "result": return .result(steered: p["steered"]?.bool ?? false)
      case "run.completed":
        let u = p["usage"] ?? .object([])
        return .runCompleted(
          model: str("model"), output: p["output"],
          usage: Usage(
            costUsd: u["cost_usd"]?.number, inputTokens: u["input_tokens"]?.int ?? 0, outputTokens: u["output_tokens"]?.int ?? 0))
      case "run.failed":
        let e = p["error"] ?? .object([])
        return .runFailed(
          error: RunError(code: e["code"]?.string, message: e["message"]?.string ?? ""),
          model: str("model"), status: str("status"))
      case "run.started": return .runStarted(model: str("model"))
      case "run.steered":
        return .runSteered(
          instructionBytes: int("instruction_bytes"), messageId: str("message_id"),
          steerIndex: int("steer_index"))
      case "run.yielded": return .runYielded(modelCallIndex: int("model_call_index"))
      case "running": return .running
      case "tool.call":
        return .toolCall(
          arguments: p["arguments"] ?? .null, callId: str("call_id"),
          modelCallIndex: int("model_call_index"), tool: str("tool"))
      case "tool.input.delta":
        return .toolInputDelta(
          callId: str("call_id"), modelCallIndex: int("model_call_index"), text: str("text"),
          tool: str("tool"))
      case "tool.result":
        return .toolResult(
          callId: str("call_id"), result: str("result"), status: str("status"), tool: str("tool"))
      default: return .queued
      }
    }()
  }
}
