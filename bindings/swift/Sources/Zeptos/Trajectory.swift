import Foundation

/// Trajectories: a session's events folded into one Harbor ATIF-v1.8 trajectory
/// (harbor-framework/harbor `rfcs/0001-trajectory-format.md`, Harbor 0.27.0), the document
/// `zeptos exec --trajectory` writes, as `Trajectory` and `internal/Trajectory.ts` in TypeScript. The
/// steps follow `bindings/zig/host/trajectory.zig`: a prompt is a user step, a steered prompt one with
/// `extra.steering`, each assistant message opens an agent step that its model call's tool calls
/// join, a result goes to the step that holds its call, and a compaction is a system step. Each
/// agent of the tree is embedded as `agent-N`, which the result of the `spawn_agent` call that
/// started it refers to.
///
/// TypeScript types the document. Swift returns it as `JSON`, which keeps ATIF's snake_case keys
/// and `zeptos`'s field order, since the document is an external format that a host writes out.
public enum Trajectory {
  /// The options of `from`.
  public struct FromOptions: Sendable {
    /// Each agent's events by its id, from the session's `child` listeners.
    public var agents: [Int: [Event]]
    /// The session's events in the order it published them.
    public var events: [Event]
    /// The session's id.
    public var sessionId: String
    /// The host's version, written as the agent's.
    public var version: String

    /// Creates the options.
    public init(
      agents: [Int: [Event]] = [:], events: [Event], sessionId: String, version: String
    ) {
      self.agents = agents
      self.events = events
      self.sessionId = sessionId
      self.version = version
    }
  }

  /// The trajectory of a session's events, with each agent's events embedded as `agent-N`.
  /// Events of other types, such as deltas, are skipped.
  public static func from(_ options: FromOptions) -> JSON {
    let root = fold(options.events)
    let agents = options.agents.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
      .map { ($0.key, fold($0.value)) }
    return object(root, agent: nil, agents: agents, options: options)
  }

  /// A step while events fold into it.
  struct Step {
    var calls: [JSON] = []
    var callIds: [String] = []
    var message: String
    var modelCall: Int?
    var results: [(agent: Int?, content: String, status: String, callId: String)] = []
    var source: String
    var steering = false
  }

  struct Fold {
    var completion = 0
    var model: String?
    /// The agent step of the latest model call, which that call's tool calls join.
    var open: Int?
    var prompt = 0
    var steps: [Step] = []

    mutating func step(_ source: String, _ message: String, modelCall: Int? = nil) -> Int {
      steps.append(Step(message: message, modelCall: modelCall, source: source))
      return steps.count - 1
    }
  }

  /// Folds `events` into steps, as `Trajectory.add` in `bindings/zig/host/trajectory.zig` does.
  static func fold(_ events: [Event]) -> Fold {
    var state = Fold()
    for event in events {
      switch event.payload {
      case let .inputAccepted(input):
        state.open = nil
        let index = state.step("user", input.input)
        state.steps[index].steering = input.kind == "steer"
      case let .runStarted(model):
        if state.model == nil { state.model = model }
      case let .assistantMessage(text):
        state.open = state.step("agent", text.text, modelCall: text.modelCallIndex)
      case let .toolCall(arguments, callId, modelCallIndex, tool):
        // ATIF lists the calls the model made, and a cell's own calls are its `exec`'s.
        if event.parentCallId != nil { continue }
        let index =
          state.open.flatMap { state.steps[$0].modelCall == modelCallIndex ? $0 : nil }
          ?? state.step("agent", "", modelCall: modelCallIndex)
        state.open = index
        let input: JSON = {
          if case .object = arguments { return arguments }
          return .object([("value", arguments)])
        }()
        // ATIF's field order, as `zeptos` writes it.
        state.steps[index].calls.append(
          .object([
            ("tool_call_id", .string(callId)), ("function_name", .string(tool)),
            ("arguments", input),
          ]))
        state.steps[index].callIds.append(callId)
      case let .toolResult(callId, result, status, tool):
        // A result whose call no step holds is skipped.
        guard let holder = state.steps.firstIndex(where: { $0.callIds.contains(callId) }) else {
          continue
        }
        // `spawn_agent` answers with the new agent's id (`agent_id`).
        let spawned = tool == "spawn_agent" ? agentId(result) : nil
        state.steps[holder].results.append((spawned, result, status, callId))
      case .modelCompactionCompleted:
        state.open = nil
        _ = state.step("system", "Context compacted.")
      case let .runCompleted(_, _, usage):
        state.prompt += usage.inputTokens
        state.completion += usage.outputTokens
      default:
        continue
      }
    }
    return state
  }

  /// The digits after the first `"agent_id":` in `text`, as `/"agent_id":(\d+)/` reads them.
  static func agentId(_ text: String) -> Int? {
    guard let range = text.range(of: "\"agent_id\":") else { return nil }
    let digits = text[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
    return digits.isEmpty ? nil : Int(digits)
  }

  /// The ATIF object of `state`, in the field order `zeptos` writes.
  static func object(
    _ state: Fold, agent: Int?, agents: [(Int, Fold)], options: FromOptions
  ) -> JSON {
    let steps: [JSON] = state.steps.enumerated().map { index, entry in
      let results: [JSON] = entry.results.map { result in
        .object([
          ("source_call_id", .string(result.callId)), ("content", .string(result.content)),
          (
            "subagent_trajectory_ref",
            result.agent.map { id in
              .array([
                .object([
                  ("trajectory_id", .string("agent-\(id)")),
                  ("session_id", .string(options.sessionId)),
                ])
              ])
            }
          ),
          ("extra", .object([("status", .string(result.status))])),
        ])
      }
      return .object([
        ("step_id", .number(Double(index + 1))), ("source", .string(entry.source)),
        ("model_name", entry.source == "agent" ? state.model.map { .string($0) } : nil),
        ("message", .string(entry.message)),
        ("tool_calls", entry.calls.isEmpty ? nil : .array(entry.calls)),
        ("observation", results.isEmpty ? nil : .object([("results", .array(results))])),
        ("extra", entry.steering ? .object([("steering", .bool(true))]) : nil),
      ])
    }
    // The root's totals include its agents' totals.
    let prompt = agents.reduce(state.prompt) { $0 + $1.1.prompt }
    let completion = agents.reduce(state.completion) { $0 + $1.1.completion }
    return .object([
      ("schema_version", .string("ATIF-v1.8")), ("session_id", .string(options.sessionId)),
      ("trajectory_id", agent.map { .string("agent-\($0)") }),
      (
        "agent",
        .object([
          ("name", .string("zeptos")), ("version", .string(options.version)),
          ("model_name", state.model.map { .string($0) }),
        ])
      ),
      ("steps", .array(steps)),
      (
        "final_metrics",
        .object([
          ("total_prompt_tokens", .number(Double(prompt))),
          ("total_completion_tokens", .number(Double(completion))),
          ("total_steps", .number(Double(steps.count))),
        ])
      ),
      (
        "subagent_trajectories",
        agents.isEmpty
          ? nil
          : .array(agents.map { object($0.1, agent: $0.0, agents: [], options: options) })
      ),
    ])
  }

  /// The actions `trajectory()` adds to each session, which `session.actions("trajectory")`
  /// returns.
  @ZeptosActor public final class Actions: Sendable {
    private weak var session: Session?
    // The tree publishes agents' events only to listeners, so they are kept from here on.
    fileprivate var agents: [Int: [Event]] = [:]

    fileprivate init(session: Session) { self.session = session }

    /// The session's trajectory so far: its log in the client's store folded, with each agent
    /// the session started since it opened embedded. Read it after `wait` or `settle`, once the
    /// store holds the events.
    public func get(version: String) async throws -> JSON {
      guard let session else { throw BaseError("The session is gone.") }
      var events: [Event] = []
      let scope = "log/\(session.id)"
      while true {
        let rows = try await session.client.store.read(scope, events.count, 256)
        for row in rows { events.append(Event.fromWire((try? JSON.parse(row)) ?? .object([]))) }
        if rows.count < 256 { break }
      }
      return Trajectory.from(
        .init(agents: agents, events: events, sessionId: session.id, version: version))
    }
  }
}

/// Trajectories, as `trajectory()` in `zeptos/plugins`: a plugin that adds
/// `session.actions("trajectory", as: Trajectory.Actions.self)`, whose `get` folds the session's
/// log in the client's store into one ATIF trajectory, with each agent the session started since
/// it opened embedded as `agent-N`.
public func trajectory() -> Plugin {
  Plugin.from(
    id: "trajectory",
    actions: { context in
      let actions = Trajectory.Actions(session: context.session)
      context.session.on(.child) { [weak actions] child in
        actions?.agents[child.id, default: []] += child.events
      }
      return actions
    })
}
