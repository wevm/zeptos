import Foundation

/// Hook listeners: functions that a client asks at five points of a turn, on every harness, as
/// `Hook` in TypeScript. A listener returns what should change, or nil when it has no opinion.
/// `client.on` adds one.
///
/// Listeners of an event run one at a time, in the order the client added them. Each reads a tool's
/// input as the ones before it changed it, and the first `deny` ends the round. A listener added
/// during a turn answers from the next event on.
///
/// When the process ends before the session stores an answer, a resumed turn asks again, so a
/// listener's own effects must be safe to repeat.
///
/// Swift has no string literal types, so an event is a `Key` such as `.toolCall`, which ties the
/// listener's input to its answer. Swift closures have no identity, so `on` returns the token that
/// `off` takes.
public enum Hook {
  /// The name of an event that asks its listeners, with what they read and return.
  public struct Key<Input: Sendable, Answer: Sendable>: Sendable {
    /// The event's name, such as `tool.call`.
    public var name: String { event.rawValue }
    let event: Event
  }

  /// Answers one event, or returns nil. When a `.toolCall` listener throws or misses
  /// `deadlines.hookMs`, the call is denied, since a broken guard must not approve. In the other
  /// events a failure adds nothing. The client's `.error` listeners read each failure.
  public typealias Listener<Input: Sendable, Answer: Sendable> =
    @ZeptosActor @Sendable (Input) async throws -> Answer?

  /// Before the first prompt after a session opens. Asked for the lead only.
  public struct SessionStart: Sendable {
    /// The id of the session.
    public let sessionId: String
    /// Aborts when the engine no longer waits for the answer, such as after a cancel.
    public let signal: AbortSignal
    /// `startup`, or `resume` for a session restored from its store.
    public let source: String
  }

  /// Before a model reads a prompt, also one sent with `steer` or by an agent. Asked for the lead
  /// only.
  public struct PromptSubmit: Sendable {
    /// The prompt.
    public let prompt: String
    /// The id of the session.
    public let sessionId: String
    /// Aborts when the engine no longer waits for the answer, such as after a cancel.
    public let signal: AbortSignal
  }

  /// Before a tool call runs, in its permit's place, also one from a Code Mode cell.
  public struct ToolCall: Sendable {
    /// The id in `session.child` of the agent that asks. Nil for the lead.
    public let agentId: Int?
    /// The model's id for the call. After a crash it names a call that was already asked about.
    public let callId: String
    /// The command line of a shell tool, whatever the harness calls the tool.
    public let command: String?
    /// The tool's input.
    public let input: JSON
    /// The id of the session, also when one of its agents asks.
    public let sessionId: String
    /// Aborts when the engine no longer waits for the answer, such as after a cancel.
    public let signal: AbortSignal
    /// The tool's name on the session's harness, such as `Bash` or `exec_command`.
    public let tool: String
  }

  /// After a tool call ran without an error.
  public struct ToolResult: Sendable {
    /// The id in `session.child` of the agent that asks. Nil for the lead.
    public let agentId: Int?
    /// The model's id for the call. After a crash it names a call that was already asked about.
    public let callId: String
    /// The command line of a shell tool, whatever the harness calls the tool.
    public let command: String?
    /// The input the call ran with.
    public let input: JSON
    /// The result: its text, or a cell's output object.
    public let result: JSON
    /// The id of the session, also when one of its agents asks.
    public let sessionId: String
    /// Aborts when the engine no longer waits for the answer, such as after a cancel.
    public let signal: AbortSignal
    /// The tool's name on the session's harness, such as `Bash` or `exec_command`.
    public let tool: String
  }

  /// When the model would end its turn. Asked for the lead only.
  public struct TurnEnd: Sendable {
    /// Whether a listener already kept this turn going.
    public let continued: Bool
    /// The text of the model's last reply.
    public let message: String
    /// The id of the session.
    public let sessionId: String
    /// Aborts when the engine no longer waits for the answer, such as after a cancel.
    public let signal: AbortSignal
  }

  /// What a `.sessionStart` listener returns.
  public struct StartAnswer: Sendable {
    /// Text that the model reads with the prompt.
    public var context: String?

    /// Creates an answer.
    public init(context: String? = nil) { self.context = context }
  }

  /// What a `.promptSubmit` listener returns.
  public struct PromptAnswer: Sendable {
    /// Text that the model reads with the prompt.
    public var context: String?
    /// Blocks the prompt with a reason, which the caller reads.
    public var deny: String?

    /// Creates an answer.
    public init(context: String? = nil, deny: String? = nil) {
      self.context = context
      self.deny = deny
    }
  }

  /// What a `.toolCall` listener decides about the call's permit.
  public enum Decision: String, Sendable {
    /// Skips the permit.
    case allow
    /// Asks for the permit.
    case ask
  }

  /// What a `.toolCall` listener returns.
  public struct CallAnswer: Sendable {
    /// Text that the model reads after the round's results.
    public var context: String?
    /// Whether the call skips its permit or asks for it.
    public var decision: Decision?
    /// Stops the call with a reason, which the model reads. It takes precedence over the rest.
    public var deny: String?
    /// The input the call runs with instead, an object.
    public var input: JSON?

    /// Creates an answer.
    public init(
      context: String? = nil, decision: Decision? = nil, deny: String? = nil, input: JSON? = nil
    ) {
      self.context = context
      self.decision = decision
      self.deny = deny
      self.input = input
    }
  }

  /// What a `.toolResult` listener returns.
  public struct ResultAnswer: Sendable {
    /// Text that the model reads after the round's results.
    public var context: String?
    /// The text the model reads instead of the result.
    public var result: String?

    /// Creates an answer.
    public init(context: String? = nil, result: String? = nil) {
      self.context = context
      self.result = result
    }
  }

  /// What a `.turnEnd` listener returns.
  public struct EndAnswer: Sendable {
    /// Keeps the turn going, up to eight times a turn. The model reads it as the reason to go on.
    public var `continue`: String

    /// Creates an answer.
    public init(`continue`: String) { self.continue = `continue` }
  }

  /// A listener gave no answer within `deadlines.hookMs`.
  public struct TimeoutError: ZeptosError {
    public let name = "Hook.TimeoutError"
    public let shortMessage: String

    init(event: Event, ms: Double) {
      shortMessage = "A `\(event.rawValue)` listener gave no answer within \(Int(ms)) ms."
    }
  }

  /// A `.toolCall` listener returned an input that is no object.
  public struct InvalidInputError: ZeptosError {
    public let name = "Hook.InvalidInputError"
    public let shortMessage = "A `tool.call` listener returned an input that is no object."
  }

  /// The events, in the order the engine's settings list them.
  enum Event: String, Sendable, CaseIterable {
    case sessionStart = "session.start"
    case promptSubmit = "prompt.submit"
    case toolCall = "tool.call"
    case toolResult = "tool.result"
    case turnEnd = "turn.end"

    /// The event's name on the wire, which is Claude Code's.
    var wire: String {
      switch self {
      case .sessionStart: "SessionStart"
      case .promptSubmit: "UserPromptSubmit"
      case .toolCall: "PreToolUse"
      case .toolResult: "PostToolUse"
      case .turnEnd: "Stop"
      }
    }
  }

  /// Any event's answer, whose fields the event's type limits.
  struct Answer: Sendable {
    var context: String?
    var `continue`: String?
    var decision: Decision?
    var deny: String?
    var input: JSON?
    var result: String?
  }

  /// One hook operation, as its listeners read it.
  struct Question: Sendable {
    let agentId: Int?
    let event: Event
    var input: JSON
    var result: JSON
    let sessionId: String
    let signal: AbortSignal
    let wire: JSON

    var tool: String { wire["tool_name"]?.string ?? "" }
    var callId: String { wire["tool_use_id"]?.string ?? "" }

    /// The command line in the input when the tool is a harness's shell tool.
    var command: String? {
      if tool == "Bash" { return input["command"]?.string }
      return tool == "exec_command" ? input["cmd"]?.string : nil
    }
  }
}

extension Hook.Key where Input == Hook.SessionStart, Answer == Hook.StartAnswer {
  /// Before the first prompt after a session opens.
  public static var sessionStart: Self { .init(event: .sessionStart) }
}

extension Hook.Key where Input == Hook.PromptSubmit, Answer == Hook.PromptAnswer {
  /// Before a model reads a prompt.
  public static var promptSubmit: Self { .init(event: .promptSubmit) }
}

extension Hook.Key where Input == Hook.ToolCall, Answer == Hook.CallAnswer {
  /// Before a tool call runs.
  public static var toolCall: Self { .init(event: .toolCall) }
}

extension Hook.Key where Input == Hook.ToolResult, Answer == Hook.ResultAnswer {
  /// After a tool call ran without an error.
  public static var toolResult: Self { .init(event: .toolResult) }
}

extension Hook.Key where Input == Hook.TurnEnd, Answer == Hook.EndAnswer {
  /// When the model would end its turn.
  public static var turnEnd: Self { .init(event: .turnEnd) }
}

/// The hook listeners of one client, which its sessions, their agents, and its forks share. It asks
/// them as `internal/Hooks.ts` does. The engine writes Claude Code's hook input and merges answers
/// in that shape, so this type turns both into the events of `Hook` and back.
@ZeptosActor final class HookListeners {
  private struct Entry {
    let id: UInt64
    let once: Bool
    let ask: @ZeptosActor @Sendable (Hook.Question) async throws -> Hook.Answer
  }

  /// What the model reads when a guard broke. The error itself goes to the client's listeners.
  private static let broken =
    "A `tool.call` listener of the application failed, so this call did not run."

  private var entries: [Hook.Event: [Entry]] = [:]
  private var next: UInt64 = 0
  private var watching: [UInt64: @ZeptosActor () -> Void] = [:]
  private let timeoutMs: Double

  init(timeoutMs: Double) { self.timeoutMs = timeoutMs }

  func add<Input, Answer>(
    _ key: Hook.Key<Input, Answer>, once: Bool, _ listener: @escaping Hook.Listener<Input, Answer>
  ) -> Listener {
    next += 1
    let entry = Entry(id: next, once: once) { question in
      // Each key's extension fixes both types, so the casts below never fail.
      guard let input = HookListeners.input(question) as? Input else { return .init() }
      return HookListeners.normal(try await listener(input))
    }
    entries[key.event, default: []].append(entry)
    changed()
    return Listener(id: next)
  }

  func remove(_ event: Hook.Event, _ id: UInt64) {
    entries[event]?.removeAll { $0.id == id }
    changed()
  }

  func removeAll(_ event: Hook.Event? = nil) {
    if let event { entries[event] = nil } else { entries = [:] }
    changed()
  }

  func count(_ event: Hook.Event) -> Int { entries[event]?.count ?? 0 }

  /// Calls `told` with the wire names of the events that have listeners, now if any and at each
  /// change. An agent asks about its tools alone. Returns the function that stops it.
  func watch(
    agent: Bool, _ told: @escaping @ZeptosActor ([String]) -> Void
  ) -> @ZeptosActor () -> Void {
    var last: [String] = []
    let tell: @ZeptosActor () -> Void = { [weak self] in
      guard let self else { return }
      let names = Hook.Event.allCases.filter {
        (!agent || $0 == .toolCall || $0 == .toolResult) && self.count($0) > 0
      }.map(\.wire)
      if names == last { return }
      last = names
      told(names)
    }
    next += 1
    let id = next
    watching[id] = tell
    tell()
    return { [weak self] in self?.watching[id] = nil }
  }

  private func changed() { for tell in Array(watching.values) { tell() } }

  /// Asks the listeners of one hook operation, and returns their answers as a JSON array. `fail`
  /// receives what a listener threw.
  func run(
    payload: String, agentId: Int?, sessionId: String, signal: AbortSignal,
    fail: @ZeptosActor (ListenerError) -> Void
  ) async -> String {
    let wire = (try? JSON.parse(payload)) ?? .object([])
    guard
      let event = Hook.Event.allCases.first(where: { $0.wire == wire["hook_event_name"]?.string })
    else { return "[]" }
    var question = Hook.Question(
      agentId: agentId, event: event, input: wire["tool_input"] ?? .object([]),
      result: wire["tool_response"] ?? .null, sessionId: sessionId, signal: signal, wire: wire)

    var answers: [Hook.Answer] = []
    for entry in entries[event] ?? [] {
      if entry.once {
        // Two rounds can hold the same list, and a `once` listener answers in one of them.
        guard entries[event]?.contains(where: { $0.id == entry.id }) == true else { continue }
        remove(event, entry.id)
      }
      let outcome = await ask(entry, question)
      if signal.aborted { return "[]" }
      switch outcome {
      case let .failure(error):
        fail(ListenerError(error: error, event: event.rawValue))
        if event == .toolCall { answers.append(.init(deny: HookListeners.broken)) }
      case let .success(answer):
        // The engine takes the first input and the first result, and the last one counts here.
        if let input = answer.input {
          question.input = input
          for i in answers.indices { answers[i].input = nil }
        }
        if let result = answer.result {
          question.result = .string(result)
          for i in answers.indices { answers[i].result = nil }
        }
        answers.append(answer)
      }
      if let last = answers.last, last.deny != nil || last.continue != nil { break }
    }
    return JSON.array(answers.map { HookListeners.output(event, $0) }).text
  }

  /// Asks one listener. One that misses the deadline fails, and its signal aborts.
  private func ask(
    _ entry: Entry, _ question: Hook.Question
  ) async -> Result<Hook.Answer, Error> {
    let asking = AbortController()
    let outer = question.signal.onAbort { asking.abort() }
    defer { question.signal.removeListener(outer) }
    let asked = Hook.Question(
      agentId: question.agentId, event: question.event, input: question.input,
      result: question.result, sessionId: question.sessionId, signal: asking.signal,
      wire: question.wire)
    let ended = Future<Result<Hook.Answer, Error>>()
    let ran = Future<Result<Hook.Answer, Error>>.run {
      do {
        let answer = try await entry.ask(asked)
        // The engine would skip an answer whose input is no object, and the call would run.
        if let input = answer.input, input.entries == nil { throw Hook.InvalidInputError() }
        return .success(answer)
      } catch { return .failure(error) }
    }
    let timeout = Hook.TimeoutError(event: question.event, ms: timeoutMs)
    let timer = Timer(ms: timeoutMs) {
      ended.resolve(.failure(timeout))
      asking.abort()
    }
    let token = asking.signal.onAbort { ended.resolve(.failure(AbortError())) }
    let outcome = await Future.race([ran, ended]).value
    timer.cancel()
    asking.signal.removeListener(token)
    return outcome
  }

  /// What a listener of the question's event reads.
  private static func input(_ q: Hook.Question) -> any Sendable {
    switch q.event {
    case .sessionStart:
      return Hook.SessionStart(
        sessionId: q.sessionId, signal: q.signal, source: q.wire["source"]?.string ?? "startup")
    case .promptSubmit:
      return Hook.PromptSubmit(
        prompt: q.wire["prompt"]?.string ?? "", sessionId: q.sessionId, signal: q.signal)
    case .toolCall:
      return Hook.ToolCall(
        agentId: q.agentId, callId: q.callId, command: q.command, input: q.input,
        sessionId: q.sessionId, signal: q.signal, tool: q.tool)
    case .toolResult:
      return Hook.ToolResult(
        agentId: q.agentId, callId: q.callId, command: q.command, input: q.input,
        result: q.result, sessionId: q.sessionId, signal: q.signal, tool: q.tool)
    case .turnEnd:
      return Hook.TurnEnd(
        continued: q.wire["stop_hook_active"]?.bool ?? false,
        message: q.wire["last_assistant_message"]?.string ?? "", sessionId: q.sessionId,
        signal: q.signal)
    }
  }

  /// An event's answer in the shape all of them share.
  private static func normal(_ answer: (any Sendable)?) -> Hook.Answer {
    switch answer {
    case let a as Hook.StartAnswer: return .init(context: a.context)
    case let a as Hook.PromptAnswer: return .init(context: a.context, deny: a.deny)
    case let a as Hook.CallAnswer:
      return .init(context: a.context, decision: a.decision, deny: a.deny, input: a.input)
    case let a as Hook.ResultAnswer: return .init(context: a.context, result: a.result)
    case let a as Hook.EndAnswer: return .init(continue: a.continue)
    default: return .init()
    }
  }

  /// `answer` as Claude Code's hook output, which the engine merges.
  private static func output(_ event: Hook.Event, _ answer: Hook.Answer) -> JSON {
    func text(_ value: String?) -> JSON? { value.map { .string($0) } }
    if event == .turnEnd {
      guard let reason = answer.continue else { return .object([]) }
      return .object([("decision", .string("block")), ("reason", .string(reason))])
    }
    var specific: [(String, JSON?)] = [
      ("additionalContext", text(answer.context)), ("hookEventName", .string(event.wire)),
    ]
    if event == .toolCall {
      let decision = answer.deny == nil ? answer.decision?.rawValue : "deny"
      specific.append(("permissionDecision", text(decision)))
      specific.append(("permissionDecisionReason", text(answer.deny)))
      specific.append(("updatedInput", answer.input))
      return .object([("hookSpecificOutput", .object(specific))])
    }
    specific.append(("updatedToolOutput", text(answer.result)))
    return .object([
      ("decision", answer.deny == nil ? nil : .string("block")), ("reason", text(answer.deny)),
      ("hookSpecificOutput", .object(specific)),
    ])
  }
}
