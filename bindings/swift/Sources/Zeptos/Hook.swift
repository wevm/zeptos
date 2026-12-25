/// Claude Code's hooks, which the client runs at five points of a turn, as `Hook` in TypeScript:
/// each event takes matchers, each matcher callbacks, and each callback reads the event's input
/// and returns an output in Claude Code's shape, or nil for none. A callback that throws adds a
/// null output, which the engine reads as a failed hook.
///
/// When the process ends before the session stores an answer, a resumed turn runs the callback again,
/// so its own effects must be safe to repeat. A `postToolUse` input's `toolUseId` names the call that
/// the callback already handled.
public enum Hook {
  /// The events a hook runs at.
  public enum Event: String, Sendable, CaseIterable {
    case SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop
  }

  /// The hooks of a client: matchers by event.
  public typealias Hooks = [Event: [Matcher]]

  /// Callbacks that run for a tool or a session source that `matcher` names: `*`, empty, or
  /// names joined by `|`.
  public struct Matcher: Sendable {
    /// The callbacks.
    public var hooks: [Callback]
    /// The tool names or session sources, `|`-separated. @default every subject
    public var matcher: String?

    /// Creates a matcher.
    public init(hooks: [Callback], matcher: String? = nil) {
      self.hooks = hooks
      self.matcher = matcher
    }
  }

  /// A hook callback: it reads the input and returns an output or nil.
  public typealias Callback = @ZeptosActor @Sendable (Input, CallbackOptions) async throws -> Output?

  /// What a callback receives besides its input.
  public struct CallbackOptions: Sendable {
    /// Aborts once the engine stops waiting for the hook.
    public let signal: AbortSignal
  }

  /// A hook's input, by event.
  public enum Input: Sendable {
    case postToolUse(toolInput: JSON?, toolName: String, toolResponse: JSON?, toolUseId: String)
    case preToolUse(toolInput: JSON?, toolName: String, toolUseId: String)
    case sessionStart(source: String)
    case stop(lastAssistantMessage: String, stopHookActive: Bool)
    case userPromptSubmit(prompt: String)

    /// The event the input belongs to.
    public var hookEventName: Event {
      switch self {
      case .postToolUse: .PostToolUse
      case .preToolUse: .PreToolUse
      case .sessionStart: .SessionStart
      case .stop: .Stop
      case .userPromptSubmit: .UserPromptSubmit
      }
    }
  }

  /// A hook's output, in Claude Code's shape.
  public struct Output: Sendable {
    /// `approve` or `block`.
    public var decision: String?
    /// The event's own fields.
    public var hookSpecificOutput: SpecificOutput?
    /// Why the hook decided.
    public var reason: String?

    /// Creates an output.
    public init(decision: String? = nil, hookSpecificOutput: SpecificOutput? = nil, reason: String? = nil) {
      self.decision = decision
      self.hookSpecificOutput = hookSpecificOutput
      self.reason = reason
    }

    var json: JSON {
      .object([
        ("decision", decision.map { .string($0) }),
        ("hookSpecificOutput", hookSpecificOutput?.json),
        ("reason", reason.map { .string($0) }),
      ])
    }
  }

  /// An event's own output fields.
  public struct SpecificOutput: Sendable {
    public var additionalContext: String?
    public var hookEventName: Event
    /// `allow`, `ask`, or `deny`.
    public var permissionDecision: String?
    public var permissionDecisionReason: String?
    public var updatedInput: JSON?
    public var updatedToolOutput: String?

    /// Creates the fields.
    public init(
      additionalContext: String? = nil, hookEventName: Event, permissionDecision: String? = nil,
      permissionDecisionReason: String? = nil, updatedInput: JSON? = nil,
      updatedToolOutput: String? = nil
    ) {
      self.additionalContext = additionalContext
      self.hookEventName = hookEventName
      self.permissionDecision = permissionDecision
      self.permissionDecisionReason = permissionDecisionReason
      self.updatedInput = updatedInput
      self.updatedToolOutput = updatedToolOutput
    }

    var json: JSON {
      .object([
        ("additionalContext", additionalContext.map { .string($0) }),
        ("hookEventName", .string(hookEventName.rawValue)),
        ("permissionDecision", permissionDecision.map { .string($0) }),
        ("permissionDecisionReason", permissionDecisionReason.map { .string($0) }),
        ("updatedInput", updatedInput),
        ("updatedToolOutput", updatedToolOutput.map { .string($0) }),
      ])
    }
  }

  /// The events that have hooks, in the order the engine lists them.
  static func events(_ hooks: Hooks) -> [String] {
    Event.allCases.filter { !(hooks[$0] ?? []).isEmpty }.map(\.rawValue)
  }

  /// Runs the hooks of one hook operation, Claude Code's hook input as JSON, and returns their
  /// outputs as a JSON array, as `internal/Hooks.ts` does.
  @ZeptosActor static func run(_ hooks: Hooks, payload: String, signal: AbortSignal) async -> String {
    let wire = (try? JSON.parse(payload)) ?? .object([])
    guard let event = Event(rawValue: wire["hook_event_name"]?.string ?? "") else { return "[]" }
    let input = toInput(event, wire)
    let subject = wire["tool_name"]?.string ?? wire["source"]?.string ?? ""
    var outputs: [JSON] = []
    for matcher in hooks[event] ?? [] {
      if !subject.isEmpty && !matches(matcher.matcher ?? "", subject) { continue }
      for callback in matcher.hooks {
        do {
          let output = try await callback(input, CallbackOptions(signal: signal))
          outputs.append(output?.json ?? .object([]))
        } catch {
          outputs.append(.null)
        }
      }
    }
    return JSON.array(outputs).text
  }

  private static func toInput(_ event: Event, _ wire: JSON) -> Input {
    let toolInput = wire["tool_input"]
    let toolName = wire["tool_name"]?.string ?? ""
    let toolUseId = wire["tool_use_id"]?.string ?? ""
    switch event {
    case .SessionStart: return .sessionStart(source: wire["source"]?.string ?? "startup")
    case .UserPromptSubmit: return .userPromptSubmit(prompt: wire["prompt"]?.string ?? "")
    case .Stop:
      return .stop(
        lastAssistantMessage: wire["last_assistant_message"]?.string ?? "",
        stopHookActive: wire["stop_hook_active"]?.bool ?? false)
    case .PreToolUse: return .preToolUse(toolInput: toolInput, toolName: toolName, toolUseId: toolUseId)
    case .PostToolUse:
      return .postToolUse(
        toolInput: toolInput, toolName: toolName, toolResponse: wire["tool_response"],
        toolUseId: toolUseId)
    }
  }

  private static func matches(_ matcher: String, _ subject: String) -> Bool {
    if matcher.isEmpty || matcher == "*" { return true }
    return matcher.split(separator: "|").contains {
      $0.trimmingCharacters(in: .whitespaces) == subject
    }
  }
}

import Foundation
