import Foundation

/// Sessions: one agent conversation on one engine, and its log in the client's store, as
/// `Session` in TypeScript. Every action is a static function that takes the session first, and
/// is also an instance method.
///
/// The engine journals every session in the store's `journal/<id>`, one base64 row per record, and
/// `create` with the id of a session in the store resumes it: the conversation comes back, and a
/// request a crash cut off starts again, with a tool call it cut off ending interrupted.
///
/// `events` returns an `AsyncThrowingStream`, whose `onTermination` runs off the actor, so a loop
/// that breaks removes its listeners one actor hop later. TypeScript's generator removes them
/// before the loop's next statement.
///
/// On a client with `remote`, a session is this device's view of one that several devices share
/// (`specs/009-follow`, `Shared.swift`). It reads its copy of the log, keeps input until the log
/// shows it, and follows whichever process holds the lease, which may be a session of its own.
@ZeptosActor public final class Session: Emitter<Session.EventMap> {
  /// The events a session emits.
  public enum EventMap {}

  /// A session's lifecycle: open from `create` until `dispose`.
  public enum Status: String, Sendable, Codable { case closed, open }

  /// A request's lifecycle status.
  public enum RequestStatus: String, Sendable, Codable {
    case cancelled, completed, failed
    /// Sent on this device, on a client with `remote`, and not yet in the session's log.
    case pending
    case queued, running
  }

  /// A prompt sent to the session, and how it ended.
  public struct Request: Sendable, Equatable, Codable {
    private enum CodingKeys: String, CodingKey { case requestId = "request_id", result, status }

    /// The id the host sent the request with.
    public let requestId: String
    /// The request's result, once it finished.
    public let result: Result?
    /// Where the request is in its lifecycle.
    public let status: RequestStatus

    /// Creates a request, as a host restores one it saved.
    public init(requestId: String, result: Result? = nil, status: RequestStatus) {
      self.requestId = requestId
      self.result = result
      self.status = status
    }
  }

  /// How a request ended.
  public struct Result: Sendable, Equatable, Codable {
    /// `completed`, `cancelled`, or `failed`.
    public let status: RequestStatus
    /// What a completed request answered.
    public let ok: Ok?
    /// Why the request failed, or `cancelled`.
    public let error: String?
    /// Whether the request was steered into the running request instead of running on its own.
    public let steered: Bool

    /// Creates a result, as a host restores one it saved.
    public init(status: RequestStatus, ok: Ok? = nil, error: String? = nil, steered: Bool = false) {
      self.status = status
      self.ok = ok
      self.error = error
      self.steered = steered
    }

    /// What a completed request answered: the text of its last assistant message, its model, its
    /// structured output when the session set `outputSchema`, and its usage.
    public struct Ok: Sendable, Equatable, Codable {
      public let message: String
      public let model: String
      public let output: JSON?
      public let usage: Event.Usage

      // An explicit JSON null is an output. Only an absent key means no structured answer.
      public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try c.decode(String.self, forKey: .message)
        model = try c.decode(String.self, forKey: .model)
        output = c.contains(.output) ? try c.decode(JSON.self, forKey: .output) : nil
        usage = try c.decode(Event.Usage.self, forKey: .usage)
      }

      /// Creates an answer, as a host restores one it saved.
      public init(message: String, model: String, output: JSON? = nil, usage: Event.Usage) {
        self.message = message
        self.model = model
        self.output = output
        self.usage = usage
      }
    }
  }

  /// Context compaction.
  public struct Compaction: Sendable {
    /// The context window, in tokens.
    public var windowTokens: Int?

    /// Creates the option.
    public init(windowTokens: Int? = nil) { self.windowTokens = windowTokens }
  }

  /// The options of `create`.
  public struct CreateOptions: Sendable {
    /// Labels that the model may give an agent it starts, as `label` in `spawn_agent`. Say in
    /// `system` what each one means. `Tree.Node.label` returns it. At most 16, each of 1 to 64
    /// bytes. @default no labels
    public var agentLabels: [String]?
    /// Context compaction. @default the client's
    public var compaction: Compaction?
    /// When the session yields, in ms since the epoch. @default no deadline
    public var deadline: Date?
    /// The reasoning effort, such as `high`. The provider decides which levels a model takes, and
    /// nil keeps its default.
    public var effort: String?
    /// The default hand id. Required when the client offers multiple named hands.
    public var hand: String?
    /// `claude`, `plain`, `codex`, `generic`, `grok`, or `gemini`. @default the one the provider
    /// names
    public var harness: String?
    /// The session id. @default a random UUID
    public var id: String?
    /// Hold the session's lease and serve its inbox. @default true when the client has a store
    public var inbox: Bool?
    /// How long the lease lasts unless renewed, in ms. @default 30_000
    public var leaseMs: Int?
    /// The most active agents. Idle host-created threads keep their identities. @default 255
    public var maxAgents: Int?
    /// How many levels deep the model may start agents, on their parent's harness and
    /// provider. A plain agent gets only the agent tools. @default 0
    public var maxDepth: Int?
    /// The most agents whose turns run at once. @default 64
    public var maxDrives: Int?
    /// The most tokens one model response may hold. @default 32_768
    public var maxTokens: Int?
    /// The model. @default 'claude-opus-5-5'
    public var model: String?
    /// Each call a Code Mode cell makes also sends `toolCall` and `toolResult`, with its `exec`
    /// call's id as the event's `parentCallId`, for the session and its agents. @default true
    public var nestedEvents: Bool?
    /// `code-mode` or `direct`. @default 'code-mode' where it runs
    public var orchestration: String?
    /// A JSON Schema each request's answer follows.
    public var outputSchema: JSON?
    /// Who may act on whom in the agent tree. @default strict ancestors only
    public var policy: JSON?
    /// The provider's id. @default the client's first
    public var provider: String?
    /// The agent tools also address agents by kinship. @default false
    public var relativeAddressing: Bool?
    /// Stable resource and API version for recovery, for example `room/42/v1`.
    public var resourceId: String?
    /// The system prompt in place of the harness's: Claude Code's on `claude`, Codex CLI's base
    /// prompt on `codex` and `generic`, and zeptos's own on `grok` and `gemini`. @default the harness's
    /// prompt
    public var system: String?

    /// Creates the options.
    public init(
      agentLabels: [String]? = nil,
      compaction: Compaction? = nil, deadline: Date? = nil, effort: String? = nil,
      hand: String? = nil, harness: String? = nil, id: String? = nil, inbox: Bool? = nil,
      leaseMs: Int? = nil,
      maxAgents: Int? = nil, maxDepth: Int? = nil, maxDrives: Int? = nil, maxTokens: Int? = nil,
      model: String? = nil, nestedEvents: Bool? = nil, orchestration: String? = nil,
      outputSchema: JSON? = nil,
      policy: JSON? = nil, provider: String? = nil, relativeAddressing: Bool? = nil,
      resourceId: String? = nil, system: String? = nil
    ) {
      self.agentLabels = agentLabels
      self.compaction = compaction
      self.deadline = deadline
      self.effort = effort
      self.hand = hand
      self.harness = harness
      self.id = id
      self.inbox = inbox
      self.leaseMs = leaseMs
      self.maxAgents = maxAgents
      self.maxDepth = maxDepth
      self.maxDrives = maxDrives
      self.maxTokens = maxTokens
      self.model = model
      self.nestedEvents = nestedEvents
      self.orchestration = orchestration
      self.outputSchema = outputSchema
      self.policy = policy
      self.provider = provider
      self.relativeAddressing = relativeAddressing
      self.resourceId = resourceId
      self.system = system
    }
  }

  /// The options of `send`.
  public struct SendOptions: Sendable {
    /// Images and PDFs the model reads with the prompt, before its text. At most 20. The send
    /// throws `CommandError` with code `invalid-command` for another media type or data that is
    /// not base64.
    public var attachments: [Attachment]
    /// The hand for this turn. A steer defaults to the running hand.
    public var hand: String?
    /// The app's own data on the prompt, such as who sent it: a JSON object of at most 4 KiB. The
    /// model never reads it, and the request's `input.accepted` event carries it.
    public var meta: JSON?
    /// The prompt's text.
    public var prompt: String
    /// The request's id. @default a random UUID
    public var requestId: String?
    /// Steers the prompt into the running request. @default false
    public var steer: Bool?

    /// Creates the options.
    public init(
      attachments: [Attachment] = [], hand: String? = nil, meta: JSON? = nil, prompt: String,
      requestId: String? = nil, steer: Bool? = nil
    ) {
      self.attachments = attachments
      self.hand = hand
      self.meta = meta
      self.prompt = prompt
      self.requestId = requestId
      self.steer = steer
    }
  }

  /// A file sent with a prompt.
  public struct Attachment: Sendable, Equatable {
    /// The file's bytes as standard base64 with padding.
    public var data: String
    /// `image/png`, `image/jpeg`, `image/gif`, `image/webp`, or `application/pdf`.
    public var mediaType: String
    /// The file's name, which a PDF sends to the model.
    public var name: String?

    /// Creates the attachment.
    public init(data: String, mediaType: String, name: String? = nil) {
      self.data = data
      self.mediaType = mediaType
      self.name = name
    }
  }

  /// The options of `move`.
  public struct MoveOptions: Sendable {
    /// The queued request it starts right before. Nil puts it at the back.
    public var before: String?
    /// The queued request to move.
    public var requestId: String

    /// Creates the options.
    public init(before: String? = nil, requestId: String) {
      self.before = before
      self.requestId = requestId
    }
  }

  /// The options of `replace`.
  public struct ReplaceOptions: Sendable {
    public var editId: String
    public var prompt: String
    public var requestId: String

    /// Creates the options.
    public init(editId: String, prompt: String, requestId: String) {
      self.editId = editId
      self.prompt = prompt
      self.requestId = requestId
    }
  }

  /// The options of `events`.
  public struct EventsOptions: Sendable {
    /// Yields only events after this seq.
    public var after: Int?
    public var requestId: String

    /// Creates the options.
    public init(after: Int? = nil, requestId: String) {
      self.after = after
      self.requestId = requestId
    }
  }

  /// The options of `settings`.
  public struct SettingsOptions: Sendable {
    /// The model later requests run.
    public var model: String?

    /// Creates the options.
    public init(model: String? = nil) { self.model = model }
  }

  /// The id the session's log and journal take in the store.
  public nonisolated let id: String
  /// The client that opened the session.
  public let client: Client
  /// The session's lifecycle status.
  public private(set) var status: Status = .open

  var agents: AgentTree?
  var compacting = false
  var disposing: Future<Void>?
  /// What plugins still close after the session's `closed` status, such as a hand's connection.
  /// Node keeps a process alive until they end, so `dispose` waits for them.
  var closings: [Future<Void>] = []
  var engine: Engine!
  /// The device's side of a shared session, on a client with `remote`. It runs no engine.
  var shared: Shared?
  /// The log is an agent's, whose prompts it names with a prefix. A device follows an agent with
  /// `inbox: false`, and a lead may use the prefix in a name of its own.
  var ofAgent = false
  var hands: Set<String> = []
  var inbox:
    (claimed: () -> UInt64, release: (Bool) async -> Void, stop: () async -> Void)?
  var known: (requests: Set<String>, steered: Set<String>)?
  /// The harness and the provider's id that the session opened on. Empty on a device that shares a
  /// session.
  var lead = AgentTree.Place(harness: "", provider: "")
  /// The context window of a model on the session's provider, or 0 when it is unknown. Nil when
  /// the caller set the window or the provider has no definition.
  var windowOf: ((String) -> Int)?
  /// The list price of a model on the session's provider, or nil when it is unknown.
  var priceOf: ((String) -> String?)?
  var model: String
  var requests = Requests()
  var running: String?
  var saving = Future<Void>(value: ())
  /// With a lease, what `model/<id>` holds.
  var switches: Switches?
  var starts: [String: Int] = [:]
  let store: Store
  var storeFailure: Error?
  var timer: Timer?
  var yielding: Future<Result2<Void>>?
  var writing = Future<Void>(value: ())
  var namespaces: [String: any Sendable] = [:]
  private let resourceId: String?

  /// The names a plugin namespace cannot take.
  static let reserved: Set<String> = Emitter<EventMap>.members.union([
    "cancel", "child", "client", "compact", "dispose", "events", "get", "history", "id", "move",
    "pending", "replace", "send", "settings", "settle", "status", "steer", "tree", "wait", "yield",
  ])

  init(id: String, client: Client, model: String, resourceId: String?, store: Store) {
    self.id = id
    self.client = client
    self.model = model
    self.resourceId = resourceId
    self.store = store
  }

  /// The session actions of plugin `id`, as `Value`, or nil.
  public func actions<Value>(_ id: String, as type: Value.Type = Value.self) -> Value? {
    namespaces[id] as? Value
  }

  /// `options` with the harness and context window its provider names for its model, and the route
  /// they come from. A provider without a `route` changes only a missing harness, to its own.
  private static func route(_ client: Client, _ options: CreateOptions) throws
    -> (CreateOptions, Provider.Route?)
  {
    let provider =
      options.provider == nil
      ? client.providers.first : client.providers.first { $0.id == options.provider }
    guard let provider else { return (options, nil) }
    guard let route = provider.route else {
      var routed = options
      routed.harness = options.harness ?? provider.harness
      return (routed, nil)
    }
    guard let model = options.model else {
      throw InvalidOptionError(
        option: "model", reason: "needs to name a model of the `\(provider.id)` provider")
    }
    guard let target = route(model, options.harness) else {
      throw InvalidOptionError(
        option: "harness",
        reason: "names a harness that the `\(provider.id)` provider does not serve")
    }
    var routed = options
    routed.harness = target.harness
    return (routed, target)
  }

  /// Creates a session on `client`, on its own engine. Opening the same id again returns the open
  /// session unless `resourceId` differs. Each plugin's `config` runs once.
  public static func create(_ client: Client, _ given: CreateOptions = .init()) async throws
    -> Session
  {
    let id = given.id ?? randomUUID()
    // An open or shared session keeps its own provider, so only a new one is routed.
    let routes = client.sessions[id] == nil && client.options.remote == nil
    let (options, route) = routes ? try Session.route(client, given) : (given, nil)
    func reuse(_ session: Session) throws -> Session {
      guard session.resourceId == options.resourceId else { throw CommandError(code: "unsupported") }
      return session
    }
    if let open = client.sessions[id] { return try reuse(open) }
    if client.options.remote != nil { return try await share(client, options, id: id) }

    let chosen =
      options.provider == nil
      ? client.providers.first : client.providers.first { $0.id == options.provider }
    guard let chosen else {
      throw options.provider == nil
        ? InvalidOptionError(option: "providers", reason: "needs at least one provider")
        : InvalidOptionError(option: "provider", reason: "names no provider of the client")
    }
    let provider = route.map { chosen.at($0.baseUrl) } ?? chosen

    let leaseMs = options.leaseMs ?? InboxCore.defaultLeaseMs
    // A store the host passed may be shared with other processes, so the session holds its lease.
    let leased = options.inbox ?? (client.options.store != nil)
    if leased && leaseMs < 3 {
      throw InvalidOptionError(option: "leaseMs", reason: "needs to be a whole number of at least 3")
    }
    let base = client.store.session?(id) ?? client.store
    // X1: the lease first, so only its holder resumes and appends to the journal.
    let owner =
      leased
      ? try await InboxCore.acquire(leaseMs: leaseMs, sessionId: id, store: base) : nil
    if leased && owner == nil { throw LeaseHeldError(sessionId: id) }
    let scoped = base.scoped(owner?.fence)
    let store = owner?.bounded(scoped) ?? scoped
    let model = options.model ?? "claude-opus-5-5"
    let journal: [String]
    let log: [String]
    var switches: Switches?
    do {
      guard try await store.read("owner/\(id)", 0, 1).isEmpty else {
        throw CommandError(code: "invalid-command")
      }
      // A session that exists in the store continues its log and its journal.
      journal = try await readAll(store, "journal/\(id)")
      if owner != nil { switches = try await restoreModel(store, id, over: model) }
      log = try await readAll(store, "log/\(id)")
    } catch {
      // A turn of an earlier process may be open, so a session that does not open releases
      // nothing (B2).
      await owner?.release(true)
      throw error
    }

    let session = Session(
      id: id, client: client, model: switches?.model ?? model,
      resourceId: options.resourceId, store: store)
    session.switches = switches
    session.lead = AgentTree.Place(harness: options.harness ?? "claude", provider: chosen.id)
    session.priceOf = chosen.price
    let state = OpenState(journaled: journal.count, written: log.count)
    if let own = chosen.route, let route,
      (given.compaction ?? client.options.compaction)?.windowTokens == nil
    {
      session.windowOf = { model in own(model, route.harness)?.contextWindow ?? 0 }
    }
    // An owner answers a message that names a request the journal holds with it (X6).
    if owner != nil { session.known = ([], []) }

    // The requests the log ended come back, so a send of one of their ids returns it and `wait`
    // resolves. An open one comes back only when the engine resumes it.
    var logged: [String: String] = [:]
    // The model that ran each request without an end in the log.
    var models: [String: String] = [:]
    for row in log {
      let event = Event.fromWire((try? JSON.parse(row)) ?? .object([]))
      if session.starts[event.requestId] == nil { session.starts[event.requestId] = event.seq }
      if case let .assistantMessage(text) = event.payload { logged[event.requestId] = text.text }
      if case let .runStarted(model) = event.payload { models[event.requestId] = model }
      guard Session.endsRequest(event) else { continue }
      // The log names a request before the journal holds it, so only its end proves the record.
      // The engine names each open request it restores.
      session.known?.requests.insert(event.requestId)
      session.requests[event.requestId] = ended(event, logged[event.requestId])
      logged[event.requestId] = nil
      models[event.requestId] = nil
    }

    let configured: Plugin.Configured
    do {
      configured = try await Plugin.configure(
        client.plugins, context: Plugin.Context(session: session), defaults: client.defaults)
    } catch {
      // The session never opens, so no later dispose releases its lease.
      session.emit(.status, .closed)
      await owner?.release(true)
      throw error
    }
    // Each turn runs on the session's own hand when it has one. The others take commands only.
    session.hands = configured.workspace == nil ? Set(configured.hands.keys) : []
    for plugin in configured.plugins {
      if let actions = plugin.actions {
        session.namespaces[plugin.id] = actions(Plugin.Context(session: session))
      }
    }

    // Another create of the same id may have finished while this one awaited.
    if let raced = client.sessions[id] {
      session.emit(.status, .closed)
      await owner?.release(false)
      return try reuse(raced)
    }

    let mcpTools = Set(configured.definitions.filter { $0.server != nil }.map(\.name))
    let waits = Set(configured.definitions.filter(\.waits).map(\.name))
    let permit =
      client.options.permit
      ?? { _ in "No permit handler is configured, so this call was denied." }
    // Reports what an operation of an engine's host threw, and closes the session.
    let fail: @ZeptosActor (Error) -> Void = { failure in
      session.emit(.error, ListenerError(error: failure, event: nil))
      Task { @ZeptosActor in await session.dispose() }
    }
    let named = !session.hands.isEmpty
    let defaultHand = options.hand ?? (session.hands.count == 1 ? session.hands.first : nil)
    let workspace = defaultHand.flatMap { configured.hands[$0] } ?? configured.workspace
    let harness = options.harness ?? "claude"
    let toolMs = client.options.deadlines?.toolMs ?? 900_000

    // Runs a `run_on_hand` call: each step is an `sh.command` on the turn's hand or the other.
    func offload(
      _ call: Engine.Call, _ signal: AbortSignal, _ sessionId: String, _ own: String,
      _ workspace: Plugin.Workspace?, harness: String, model: String?
    ) async -> (error: Bool, text: String) {
      func reach(_ hand: String) async -> String? {
        guard let target = configured.hands[hand],
          let catalog = try? await target.selectHand?(false)
        else { return nil }
        return catalog.workspace ?? target.environment.workdir
      }
      var count = 0
      var release: (@ZeptosActor () -> Void)?
      defer { release?() }
      do {
        return try await HandCodec.offload(
          call.raw, own: own,
          here: (own.isEmpty ? workspace?.environment.workdir : await reach(own)) ?? "",
          reach: { hand in
            release = configured.hands[hand]?.hold?()
            return await reach(hand)
          },
          run: { hand, input in
            count += 1
            return await run(
              Engine.Call(
                cell: false, id: "\(call.id)-\(count)", input: .null, name: "sh.command", raw: input),
              signal, sessionId, hand == own ? workspace : configured.hands[hand],
              harness: harness, model: model)
          })
      } catch {
        return (true, describe(error))
      }
    }

    // Whether work under `signal` may still start, inside the owner's lease and a deadline.
    func dispatching(_ signal: AbortSignal) -> @ZeptosActor @Sendable () async throws -> Bool {
      let expires = monotonicMs() + toolMs
      return {
        if session.status == .closed || signal.aborted { return false }
        try await owner?.held()
        return session.status != .closed && !signal.aborted && monotonicMs() < expires
      }
    }

    // Runs one call of a plugin tool or the workspace for session `sessionId` on `harness`. `model`
    // is the child's, or nil for the root, whose model can change between requests.
    func run(
      _ call: Engine.Call, _ signal: AbortSignal, _ sessionId: String,
      _ workspace: Plugin.Workspace?, harness: String, model: String?, hand: String = "",
      resumed: Bool = false
    ) async -> (
      error: Bool, text: String
    ) {
      let dispatch = dispatching(signal)
      if call.name == configured.offload {
        return await offload(
          call, signal, sessionId, hand, workspace, harness: harness, model: model)
      }
      guard let plugin = configured.tools[call.name], let tool = plugin.ops.tool else {
        // The workspace answers every other name, with its own text for one it lacks.
        guard let workspace else { return (true, "No tool named \(call.name) is available.") }
        do {
          guard try await dispatch() else { return (true, "The tool call did not start.") }
          return try await workspace.run(
            Plugin.Workspace.Call(
              callId: call.operationId.map { "zeptos/code-\($0)" } ?? call.id, cell: call.cell,
              dispatch: dispatch,
              // The gemini harness's one tool is the generic one's `exec_command`.
              harness: harness == "gemini" ? "generic" : harness == "plain" ? "claude" : harness,
              input: call.raw, model: model ?? session.model, name: call.name,
              receipt: call.receipt,
              resumed: resumed, sessionId: sessionId,
              signal: signal,
              // A cell on a hand calls the plugin tools back through the brain.
              tools: call.cell && !configured.tools.isEmpty
                ? Plugin.Workspace.NestedTools(
                  names: Array(configured.tools.keys).sorted(),
                  run: { callId, input, name in
                    await run(
                      Engine.Call(
                        cell: false, id: callId, input: (try? JSON.parse(input)) ?? .null,
                        name: name, raw: input), signal, sessionId, workspace,
                      harness: harness, model: model, resumed: resumed)
                  }) : nil))
        } catch {
          return (true, describe(error))
        }
      }
      do {
        guard try await dispatch() else { return (true, "The tool call did not start.") }
        let start = monotonicMs()
        let value = try await tool(
          Plugin.Context(session: session),
          Plugin.ToolCall(
            callId: call.id, fence: owner?.fence, input: call.input, name: call.name,
            operationId: call.operationId,
            requestId: sessionId == id ? (session.running ?? "") : "", sessionId: sessionId,
            signal: signal))
        let text = value.text
        if !mcpTools.contains(call.name) { return (false, text) }
        // An MCP tool's result goes to the engine in an envelope with the call's wall time.
        let wallUs = max(0, Int((monotonicMs() - start) * 1000))
        return (false, "{\"result\":\(text),\"wall_us\":\(wallUs)}")
      } catch {
        return (true, describe(error))
      }
    }

    // The Messages deadlines: 10 minutes to the first byte, 5 minutes between bytes, and 30
    // minutes for an attempt. A tool call has 15 minutes, past Bash's 10-minute timeout, and a
    // permit 30.
    let d = client.options.deadlines
    let deadlines = Engine.Deadlines(
      attemptMs: d?.attemptMs ?? 1_800_000, firstByteMs: d?.firstByteMs ?? 600_000,
      permitMs: d?.permitMs ?? 1_800_000, stallMs: d?.stallMs ?? 300_000,
      toolMs: toolMs)
    let modelCalls = client.options.limits?.modelCalls ?? 500
    // A throttled answer to one session holds the provider's other sessions too.
    func limiterOf(_ provider: Provider) -> Provider.Limiter {
      if let own = provider.limiter { return own }
      if let shared = client.limiters.known[provider.id] { return shared }
      let made = Provider.limiter()
      client.limiters.known[provider.id] = made
      return made
    }
    let limiter = limiterOf(provider)
    let maxDepth = options.maxDepth ?? 0
    let maxDrives = options.maxDrives ?? 64
    let hand = configured.workspace?.hand
    let hands = hand != nil || named || configured.workspace?.selectHand != nil
    // One place for every turn's cells, whichever hand it selects.
    let onHand = workspace?.cells != nil
    // Code Mode is the default wherever it runs, as in `zeptos exec`: the claude and codex harnesses,
    // with the workspace that runs the cells' calls, or the default `codeMode()`. Asked for by a
    // client plugin, it runs without a workspace too, and its cells call only the plugins' tools.
    let orchestration =
      options.orchestration ?? (configured.codeMode == .requested ? "code-mode" : nil)
    let codeFits =
      (harness == "claude" || harness == "codex")
      && (workspace != nil || configured.codeMode == .default)
    let refused: InvalidOptionError? = {
      if named && defaultHand == nil {
        return InvalidOptionError(option: "hand", reason: "must name a default for multiple hands")
      }
      if let defaultHand, !session.hands.contains(defaultHand) {
        return InvalidOptionError(option: "hand", reason: "names no hand of the client")
      }
      if named && configured.hands.values.contains(where: { ($0.cells != nil) != onHand }) {
        return InvalidOptionError(
          option: "hand", reason: "needs the same `cells` on every hand of the client")
      }
      if onHand, let sandbox = configured.sandbox,
        sandbox.files?.isEmpty == false || sandbox.image != nil
      {
        return InvalidOptionError(
          option: "sandbox", reason: "takes no `files` or `image` with `cells: .hand`")
      }
      if named && options.deadline != nil {
        return InvalidOptionError(option: "deadline", reason: "cannot accompany named hands")
      }
      if maxDepth > 0 && workspace == nil {
        return InvalidOptionError(option: "maxDepth", reason: "needs the workspace plugin")
      }
      // As `setAgentLabels` of `src/engine` checks them.
      let labels = options.agentLabels ?? []
      if labels.count > 16 || Set(labels).count < labels.count
        || labels.contains(where: { label in
          !(1...64).contains(label.utf8.count) || label.utf8.contains { $0 < 32 || $0 == 127 }
        })
      {
        return InvalidOptionError(
          option: "agentLabels",
          reason: "takes at most 16 different labels, each of 1 to 64 bytes")
      }
      if hands && harness == "plain" {
        return InvalidOptionError(
          option: "harness", reason: "cannot be `plain` with the hand plugin")
      }
      if orchestration == "code-mode" && harness != "codex" && harness != "claude" {
        return InvalidOptionError(
          option: "harness", reason: "needs to be `codex` or `claude` with Code Mode")
      }
      if maxDrives < 1 {
        return InvalidOptionError(
          option: "maxDrives", reason: "needs to be a whole number of at least 1")
      }
      if options.deadline != nil && maxDepth > 0 {
        return InvalidOptionError(
          option: "deadline", reason: "needs no agent tree")
      }
      if let seeded = CellModule.refused(configured.sandbox?.files ?? [:]) {
        return InvalidOptionError(
          option: "sandbox", reason: "needs each file at a path under /workspace: \(seeded)")
      }
      return nil
    }()
    if let refused {
      // The session never opens, so plugins release what they opened for it.
      session.emit(.status, .closed)
      await owner?.release(true)
      throw refused
    }

    let cellsServed = onHand || CellModule.available
    if orchestration == "code-mode" && !cellsServed {
      session.emit(.status, .closed)
      await owner?.release(true)
      throw InvalidOptionError(option: "cellModule", reason: "is required on a host that cannot read files")
    }
    // A default session whose host cannot run cells runs direct calls.
    let codeMode = cellsServed && (orchestration == "code-mode" || (orchestration == nil && codeFits))
    let cellLimits = CellModule.Limits(
      files: configured.sandbox?.files ?? [:],
      image: configured.sandbox?.image,
      interruptChecks: configured.sandbox?.interruptChecks ?? 1_000_000,
      memoryBytes: configured.sandbox?.memoryBytes ?? 64 << 20)

    let compaction = options.compaction ?? client.options.compaction
    let env = workspace?.environment
    // The root's cells open first, so a model without a workspace learns the sandbox's tools
    // from their declaration.
    var rootCells = codeMode && !onHand ? try CellModule.open(cellLimits) : nil
    var declared: String?
    if env == nil, let cells = rootCells { declared = try await CellModule.declarations(cells) }
    // A hand's files may be on another machine, where the workspace plugin does not read.
    func rulesOf(_ harness: String) async throws -> Plugin.Workspace.Rules? {
      if harness == "plain" || defaultHand != nil { return nil }
      // The gemini harness's texts are zeptos's own too, so it reads the generic one's files.
      return try await configured.workspace?.rules?(harness == "gemini" ? "generic" : harness)
    }
    let rules: Plugin.Workspace.Rules?
    do {
      rules = try await rulesOf(harness)
    } catch {
      // The session never opens, so no later dispose releases its lease.
      session.emit(.status, .closed)
      await owner?.release(true)
      throw error
    }
    func text(_ value: String?) -> JSON? { (value ?? "").isEmpty ? nil : .string(value!) }
    // The harness that runs an agent on `model` of a provider other than the session's.
    func agentHarness(_ chosen: Provider, _ model: String) throws -> String {
      let target = chosen.route?(model, nil)
      if chosen.route != nil && target == nil {
        throw InvalidOptionError(
          option: "harness",
          reason: "names a harness that the `\(chosen.id)` provider does not serve")
      }
      let harness = target?.harness ?? chosen.harness ?? "claude"
      if hands && harness == "plain" {
        throw InvalidOptionError(
          option: "provider",
          reason: "cannot run the model on `plain` with the hand plugin")
      }
      // A Claude subscription expects Claude Code's prompt.
      if chosen.plan && harness == "claude" && options.system != nil {
        throw InvalidOptionError(
          option: "provider", reason: "takes no `system` on a Claude subscription")
      }
      return harness
    }
    // The models that `chosen` lists and agents can run, on `fixed` when it is given.
    func agentModels(_ chosen: Provider, _ fixed: String?) -> [String] {
      (chosen.models?() ?? []).filter { model in
        guard let fixed else { return (try? agentHarness(chosen, model)) != nil }
        // Without a route the provider serves every model on the session's harness.
        guard let route = chosen.route else { return true }
        guard let natural = route(model, nil)?.harness else { return false }
        return Provider.WireProtocol(harness: natural) == Provider.WireProtocol(harness: fixed)
      }
    }
    // The providers that agents on `own`, which runs `on`, may start agents on, `own` first. Nil
    // without another one, so a session on one provider sends what it always did.
    func agentProviders(_ own: Provider, _ on: String) -> JSON? {
      if maxDepth == 0 { return nil }
      var list = [(own.id, agentModels(own, on))]
      for entry in client.providers where entry.id != own.id {
        // The session's provider keeps its harness for every agent that comes back to it.
        let fixed = entry.id == provider.id ? harness : nil
        let models = agentModels(entry, fixed)
        // A provider that lists no models is there when its default harness runs agents.
        let unlisted =
          (entry.models?() ?? []).isEmpty && (try? agentHarness(entry, "")) != nil
        if fixed != nil || !models.isEmpty || unlisted { list.append((entry.id, models)) }
      }
      if list.count == 1 { return nil }
      return .array(
        list.map { id, models in
          .object([("id", .string(id)), ("models", .array(models.map { .string($0) }))])
        })
    }
    let opening: [(String, JSON?)] =
      [
        ("type", "settings"),
        ("harness", options.harness.map { .string($0) }),
        ("model", options.model.map { .string($0) }),
        // Decides whose reasoning a request may hold. Every `openaiCompatible` has one id.
        ("provider", .string("\(provider.id) \(provider.baseUrl)")),
        ("plan", provider.plan ? .bool(true) : nil),
        ("system", options.system.map { .string($0) }),
        ("max_tokens", options.maxTokens.map { .number(Double($0)) }),
        ("effort", options.effort.map { .string($0) }),
        ("permission_mode", client.options.permissionMode.map { .string($0) }),
        // R3: the retry jitter's seed, from entropy unless the client fixes it.
        ("retry_seed", .number(Double(client.options.retrySeed ?? UInt32.random(in: .min ... .max)))),
        ("parallel_tools", client.options.parallelTools.map { .bool($0) }),
        ("eager_calls", client.options.eagerCalls == true ? .bool(true) : nil),
        ("date", .string(Session.today())),
        // The time zone every harness but claude and plain tells the model, as the native host
        // reads it.
        ("timezone", Session.readsTimezone(harness) ? .string(Session.timezone()) : nil),
        ("context_window_tokens", compaction?.windowTokens.map { .number(Double($0)) }),
        ("max_depth", maxDepth > 0 ? .number(Double(maxDepth)) : nil),
        ("relative_addressing", options.relativeAddressing == true ? .bool(true) : nil),
        (
          "agent_labels",
          options.agentLabels.flatMap { $0.isEmpty ? nil : .array($0.map { .string($0) }) }
        ),
        ("agent_providers", agentProviders(provider, harness)),
        ("resource_id", options.resourceId.map { .string($0) }),
        ("orchestration", codeMode ? "code-mode" : nil),
        ("live_deltas", configured.stream != nil ? .bool(true) : nil),
        ("tool_input_deltas", configured.stream.map { .bool($0.toolInput ?? false) }),
        ("nested_events", options.nestedEvents ?? true ? .bool(true) : nil),
        (
          "tools",
          configured.definitions.isEmpty
            ? nil
            : .array(
              configured.definitions.map { tool in
                .object([
                  ("name", .string(tool.name)), ("description", .string(tool.description)),
                  ("input_schema", tool.inputSchema),
                  ("effect", .string(tool.effect ?? "external")),
                  ("server", tool.server.map { .string($0) }),
                  ("waits", tool.waits ? .bool(true) : nil),
                ])
              })
        ),
        (
          "servers",
          configured.servers.isEmpty
            ? nil
            : .array(
              configured.servers.map { server in
                .object([
                  ("name", .string(server.name)), ("instructions", .string(server.instructions ?? "")),
                ])
              })
        ),
        ("arch", env?.arch.map { .string($0) }),
        ("is_git", env.map { .bool($0.isGit) }),
        ("os_version", env.map { .string($0.osVersion) }),
        ("platform", env.map { .string($0.platform) }),
        ("shell", env.map { .string($0.shell) }),
        ("workdir", env.map { .string($0.workdir) }),
        ("instructions", text(rules?.instructions)),
        ("skills", text(rules?.skills)),
        // Nothing could run the harness's own tools without a workspace, so it offers none.
        ("harness_tools", env == nil ? .bool(false) : nil),
        ("sandbox_tools", declared.map { .string($0) }),
        ("hand_name", hand.map { .string($0.name) }),
        ("hand_tools", hand.map { .number(Double($0.tools)) }),
        ("hand_workspace", hand?.workspace.map { .string($0) }),
      ]

    let messages = MessageMap()
    messages.text = logged
    let stream = configured.stream
    let open: AgentTree.Opening = { node, sessionId, model, journaled, profile in
      let root = node == 0
      let log = session.agents?.logs[node]
      let current = root ? state : OpenState(journaled: journaled, written: log?.written ?? 0)
      current.workspace = configured.workspace
      let own = root
        ? nil : session.agents.flatMap { configured.workspace?.forAgent?($0.agent(of: node)) }
      if let own {
        current.workspace?.cells = own.cells
        current.workspace?.run = own.run
      }
      // The cells of this engine on its hand.
      var remote: CellModule.Remote?
      if onHand, codeMode, profile.harness == "claude" || profile.harness == "codex" {
        remote = CellModule.Remote(
          drop: { op in current.workspace?.cells?.drop(sessionId, op) },
          step: { op, payload, signal in
            guard let cells = current.workspace?.cells else {
              return CellModule.failed("This session has no hand to run cells.")
            }
            return await cells.step(
              CellModule.Step(
                dispatch: dispatching(signal), limits: cellLimits, op: op, payload: payload,
                sessionId: sessionId, signal: signal))
          })
      }
      let onHandCells = remote
      let host = try Engine.Host(
        call: { call, signal in
          if let tree = session.agents, AgentTree.names.contains(call.name) {
            return await tree.call(
              node, call, hand: root ? current.hand : "", signal: signal)
          }
          return await run(
            call, signal, sessionId, current.workspace, harness: profile.harness, model: model,
            hand: current.hand, resumed: journaled > 0)
        },
        cells: try {
          if let onHandCells { return onHandCells }
          // Code Mode runs on two harnesses, and an agent on another one calls its tools directly.
          guard codeMode, profile.harness == "claude" || profile.harness == "codex" else {
            return nil
          }
          // The root takes the cells opened above, and each agent opens its own.
          if root, let cells = rootCells {
            rootCells = nil
            return cells
          }
          return try CellModule.open(cellLimits)
        }(), closed: own?.close, deadlines: deadlines,
        emit: { json in
          // A script that computes on the hand would hold up the next turn's.
          if let onHandCells, let type = (try? JSON.parse(json))?["type"]?.string,
            type == "run.completed" || type == "run.failed"
          {
            onHandCells.close()
          }
          if root {
            session.published(json, state: state, messages: messages, stream: stream)
          } else if let log, let wire = try? JSON.parse(json) {
            let event = ChildLog.event(wire)
            if stream == nil || !["assistant.delta", "tool.input.delta"].contains(event.type) {
              session.record(json, node: node, id: sessionId, state: current)
              log.observe(event, committing: session.writing, state: current)
              if Session.endsRequest(event) || event.type == "assistant.message" {
                current.ending = session.writing
              }
              if Session.endsRequest(event) {
                own?.endTurn()
                session.writing.then { _ in session.agents?.wake() }
              }
            }
            session.agents?.emit(node, json, type: event.type)
            session.emit(
              .child, ChildEvent(events: [event], id: Int(node), sessionId: sessionId))
          } else {
            session.storeFailed(BaseError("The child emitted an invalid event."))
          }
        },
        fail: fail,
        hook: { payload, signal in
          await client.hooks.run(
            payload: payload, agentId: root ? nil : Int(node), sessionId: id, signal: signal
          ) { client.emit(.error, $0) }
        },
        idle: { signal in await current.workspace?.idle?(sessionId, signal) ?? false },
        modelCalls: modelCalls, limiter: profile.limiter,
        notices: { current.workspace?.notices?(sessionId) ?? [] },
        permit: { call, signal in
          do {
            return try await permit(
              Plugin.ToolCall(
                callId: call.id, input: call.input, name: call.name,
                requestId: root ? (session.running ?? "") : "", sessionId: sessionId,
                signal: signal))
          } catch { return describe(error) }
        },
        provider: profile.provider, reap: { current.workspace?.reap?(sessionId) },
        selectHand: { selector, signal in
          // A failed or cancelled selection cannot leave another turn's workspace available.
          current.hand = ""
          current.workspace = nil
          guard let target = configured.hands[selector], let select = target.selectHand,
            let catalog = try? await select(root), !signal.aborted, session.status == .open
          else { return nil }
          current.hand = selector
          current.workspace = target
          let cwd = catalog.workspace ?? target.environment.workdir
          return cwd
        },
        session: sessionId,
        store: { records in try await append(records, node, sessionId, current) }, waits: waits)
      let engine = try Engine(host: host)
      // The engine learns the events that have listeners now and whenever they change.
      engine.unwatch = client.hooks.watch(agent: !root) { [weak engine] names in
        _ = engine?.command(
          .object([("type", .string("hooks")), ("hooks", .array(names.map { .string($0) }))]))
      }
      return engine
    }

    func append(_ records: [[UInt8]], _ node: UInt32, _ sessionId: String, _ current: OpenState)
      async throws
    {
      // Appends run in order, each against the length it expects. X1: the records land only
      // inside the lease's term, and the engine acts on them only when the term still holds.
      do {
        // J15: a checkpoint drops the records that a lost end is read back from, so the journal
        // goes on only once the log holds each end before it, and a finished turn's message.
        if node != 0 {
          await session.saving.value
          await current.ending?.value
          if let failure = session.storeFailure { throw failure }
        } else {
          await current.ending?.value
          if current.logFailed { throw session.storeFailure ?? ClosedError() }
        }
        if node == 0 { for record in records { owner?.storing([UInt8](record.prefix(16))) } }
        try await owner?.held()
        try await store.append(
          "journal/\(sessionId)", current.journaled, records.map(base64))
        current.journaled += records.count
        try await owner?.held()
      } catch {
        if error is Store.FenceError || error is InboxCore.LeaseLostError {
          current.journalRefused = true
          session.storeFailed(error)
          throw error
        }
        if node != 0 {
          session.agents?.fail(node, "the journal store failed: \(describe(error))")
          throw error
        }
        state.journalRefused = true
        // The engine stopped with its request open, as after a crash, so the session closes.
        Task { @ZeptosActor in await session.dispose() }
        throw error
      }
    }
    let profile = AgentTree.Profile(
      // As `childEffort` in `src/engine`: these APIs apply the model's own effort when none is
      // set.
      effort: options.effort ?? (harness == "claude" || harness == "codex" ? "medium" : ""),
      harness: harness, limiter: limiter, priceOf: session.priceOf, provider: provider,
      settings: Array(JSON.object(opening).text.dropLast().utf8), windowOf: session.windowOf)
    // What agents on other providers than the session's take from them.
    var profiles: [AgentTree.Place: @ZeptosActor (_ model: String) -> AgentTree.Profile] = [:]

    // Adds the profiles of the agents at `place`, once.
    func addProfile(_ place: AgentTree.Place) async throws {
      if profiles[place] != nil { return }
      // An agent restored on a provider the client no longer has ends its turn with that error, and
      // goes on once a client has the provider again.
      let chosen =
        client.providers.first { $0.id == place.provider } ?? missingProvider(place.provider)
      let harness = place.harness
      let rules = try await rulesOf(harness)
      let limiter = limiterOf(chosen)
      let cells = codeMode && (harness == "claude" || harness == "codex")
      // The effort, the token limit, and the window that the caller chose are for the lead's model.
      let own: [String: JSON?] = [
        "agent_providers": agentProviders(chosen, harness),
        "context_window_tokens": nil, "effort": nil, "harness": .string(harness),
        "instructions": text(rules?.instructions), "max_tokens": nil, "model": nil,
        "orchestration": cells ? .string("code-mode") : nil,
        "plan": chosen.plan ? .bool(true) : nil, "skills": text(rules?.skills),
        "timezone": Session.readsTimezone(harness) ? .string(Session.timezone()) : nil,
      ]
      let shared: [(String, JSON?)] = opening.map { field in
        if let value = own[field.0] { return (field.0, value) }
        return field
      }
      profiles[place] = { model in
        // A `route` may serve each model at a URL of its own.
        let provider = chosen.route?(model, harness).map { chosen.at($0.baseUrl) } ?? chosen
        let identity: JSON? = .string("\(provider.id) \(provider.baseUrl)")
        let settings: [(String, JSON?)] = shared.map { field in
          field.0 == "provider" ? (field.0, identity) : field
        }
        return AgentTree.Profile(
          effort: "", harness: harness, limiter: limiter, priceOf: chosen.price,
          provider: provider, settings: Array(JSON.object(settings).text.dropLast().utf8),
          windowOf: chosen.route.map { route in { route($0, harness)?.contextWindow ?? 0 } })
      }
    }

    let place: AgentTree.Placing = { id, model in
      guard let chosen = client.providers.first(where: { $0.id == id }) else {
        throw InvalidOptionError(option: "provider", reason: "names no provider of the client")
      }
      let harness = try agentHarness(chosen, model)
      try await addProfile(AgentTree.Place(harness: harness, provider: id))
      return harness
    }
    // As `placeChild` of `bindings/zig/sdk/session.zig`.
    let placeChild: AgentTree.PlacingChild = { own, input in
      let model = input["model"]?.string
      guard let id = input["provider"]?.string else {
        guard let model else { return nil }
        let listing = client.providers.filter { $0.models?().contains(model) == true }
        if listing.contains(where: { $0.id == own }) { return nil }
        let other = listing.first {
          $0.id == provider.id || (try? agentHarness($0, model)) != nil
        }
        return other.map {
          (.object([("kind", "elsewhere"), ("provider", .string($0.id))]), nil)
        }
      }
      if id == own { return nil }
      guard let chosen = client.providers.first(where: { $0.id == id }) else {
        return (.object([("kind", "unknown")]), nil)
      }
      guard let model else { return (.object([("kind", "no_model")]), nil) }
      func other(_ harness: String, _ provider: String) -> JSON {
        .object([
          ("kind", "other"), ("harness", .string(harness)), ("provider", .string(provider)),
        ])
      }
      if id == provider.id { return (other(harness, ""), nil) }
      guard let runs = try? agentHarness(chosen, model) else {
        return (.object([("kind", "unserved")]), nil)
      }
      let place = AgentTree.Place(harness: runs, provider: id)
      return (other(runs, id), profiles[place] == nil ? place : nil)
    }
    do {
      if maxDepth > 0 {
        let saved = try await AgentTree.read(session, journal: journal, hands: session.hands)
        if let raced = client.sessions[id] {
          let open = try reuse(raced)
          session.emit(.status, .closed)
          await owner?.release(false)
          return open
        }
        for place in saved.places { try await addProfile(place) }
        session.agents = try AgentTree(
          session, options: options, profile: profile, defaultHand: defaultHand, saved: saved,
          crashes: owner?.crashes ?? 0,
          // `createChild` and the restore add each entry before its agent runs.
          profileOf: { place, model in profiles[place]!(model) }, place: place,
          placeChild: placeChild, ready: { place in try await addProfile(place) }, open: open)
      }
      session.engine = try open(0, id, nil, journal.count, profile)
    } catch {
      session.agents?.close()
      session.agents = nil
      session.emit(.status, .closed)
      await owner?.release(true)
      throw error
    }

    let window = session.windowOf?(session.model) ?? 0
    let first = session.engine.command(
      .object(
        opening.filter { $0.0 != "model" || session.model == model } + [
          ("model", session.model == model ? nil : .string(session.model)),
          // Each agent takes the window and the price of its own model.
          ("context_window_tokens", window > 0 ? .number(Double(window)) : nil),
          ("price", session.priceOf?(session.model).map { .string($0) }),
          ("default_hand", defaultHand.map { .string($0) }),
          ("session_id", .string(id)), ("journal", .bool(true)),
          ("output_schema", options.outputSchema),
        ]))
    // The journal's rows are already base64, and the restored turn's events continue the log's
    // seq.
    let resumed =
      first == "ok" && !journal.isEmpty
      ? session.engine.command(
        .object([
          ("type", "resume"), ("entries", .array(journal.map { .string($0) })),
          ("crashes", .number(Double(owner?.crashes ?? 0))),
          ("restore_queue", .bool(true)), ("seq", .number(Double(state.written))),
        ])) : first
    state.restoring = false
    if resumed == "ok" {
      for requestId in state.lost {
        _ = session.engine.command(
          .object([
            ("type", "report"), ("request_id", .string(requestId)),
            ("model", models[requestId].map { .string($0) }),
          ]))
      }
    }
    if resumed != "ok" {
      session.agents?.close()
      session.agents = nil
      session.engine.close()
      // The engine's host closures hold the session, so releasing the engine frees both.
      session.engine = nil
      session.emit(.status, .closed)
      await owner?.release(true)
      throw CommandError(code: resumed)
    }

    if let owner { session.inbox = serveInbox(session, owner) }
    if let deadline = options.deadline { arm(session, deadline.timeIntervalSince1970 * 1000) }
    client.opened(session)
    return session
  }

  /// The mutable counters of an open session's host.
  @ZeptosActor final class OpenState {
    var hand = ""
    var restoring = true
    var workspace: Plugin.Workspace?
    var journaled: Int
    var journalRefused = false
    var written: Int
    var logFailed = false
    var unwritten: [String] = []
    /// Settles once the log holds the last message or end the engine published.
    var ending: Future<Void>?
    /// Requests the journal ended, whose end the log lost with the process.
    var lost: [String] = []

    init(journaled: Int, written: Int) {
      self.journaled = journaled
      self.written = written
    }
  }

  @ZeptosActor final class MessageMap {
    var text: [String: String] = [:]
  }

  /// Receives one event the engine published.
  private func published(
    _ json: String, state: OpenState, messages: MessageMap, stream: Plugin.Stream?
  ) {
    let event = Event.fromWire((try? JSON.parse(json)) ?? .object([]))
    if state.restoring, Session.endsRequest(event) {
      // The journal can hold an end that its event outlived. Keep the end the log has.
      if requests[event.requestId]?.result == nil {
        state.lost.append(event.requestId)
        if case .result = event.payload {
          requests[event.requestId] = Session.ended(event, nil)
        } else {
          requests[event.requestId] = Request(
            requestId: event.requestId, result: nil, status: .running)
        }
      }
      known?.requests.insert(event.requestId)
      return
    }
    if state.restoring, case .queued = event.payload {
      requests[event.requestId] = Request(requestId: event.requestId, result: nil, status: .queued)
      known?.requests.insert(event.requestId)
      return
    }
    agents?.emit(0, json, type: event.type)
    // With `live_deltas`, the engine writes deltas with seq 0 and takes no seq for them.
    if stream != nil, ["assistant.delta", "tool.input.delta"].contains(event.type) {
      emit(.live, [event])
      return
    }
    if known != nil {
      known!.requests.insert(event.requestId)
      if case let .inputAccepted(input) = event.payload, input.kind == "steer",
        let steered = input.requestId
      {
        known!.steered.insert(steered)
      }
    }
    record(json, node: 0, id: id, state: state)
    if Session.endsRequest(event) { state.ending = writing }
    if case let .assistantMessage(text) = event.payload {
      state.ending = writing
      messages.text[event.requestId] = text.text
    }
    if starts[event.requestId] == nil { starts[event.requestId] = event.seq }

    emit(.events, [event])
    // A request starts on the model a `settings` call named before it began.
    if case let .runStarted(model) = event.payload { self.model = model }
    if case .running = event.payload {
      // A queued request starts once the one before it ended.
      running = event.requestId
      requests[event.requestId] = Request(requestId: event.requestId, result: nil, status: .running)
      return
    }
    guard Session.endsRequest(event) else { return }
    if running == event.requestId { running = nil }
    let request = Session.ended(event, messages.text[event.requestId])
    messages.text[event.requestId] = nil
    // A request ends once the store holds its events.
    if !state.journalRefused {
      writing.then { _ in
        if state.logFailed { return }
        self.requests[request.requestId] = request
        self.emit(.request, request)
      }
    }
  }

  static func endsRequest(_ event: Event) -> Bool {
    switch event.payload {
    case .runCompleted, .runFailed, .result: return true
    default: return false
    }
  }

  /// The request `event` ends, with `message`, its last assistant message.
  static func ended(_ event: Event, _ message: String?) -> Request {
    switch event.payload {
    case let .runCompleted(model, output, usage):
      return Request(
        requestId: event.requestId,
        result: Result(
          status: .completed,
          ok: Result.Ok(message: message ?? "", model: model, output: output, usage: usage),
          error: nil, steered: false), status: .completed)
    case let .runFailed(error, _, status):
      let s = RequestStatus(rawValue: status) ?? .failed
      return Request(
        requestId: event.requestId,
        result: Result(status: s, ok: nil, error: error.message, steered: false), status: s)
    case let .result(steered):
      // A queued request that ended without running, as the log records it.
      return Request(
        requestId: event.requestId,
        result: Result(status: .cancelled, ok: nil, error: "cancelled", steered: steered),
        status: .cancelled)
    default:
      return Request(requestId: event.requestId, result: nil, status: .running)
    }
  }

  /// Today's date in UTC, as `new Date().toISOString().slice(0, 10)` writes it.
  static func today() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: Date())
  }

  /// Whether the harness tells the model the time zone.
  static func readsTimezone(_ harness: String) -> Bool { harness != "claude" && harness != "plain" }

  /// The time zone the codex harness tells the model: `TZ`, else the zone `/etc/localtime`
  /// links to, else the system's, as `Environment.timezone` reads it.
  static func timezone() -> String {
    if let tz = ProcessInfo.processInfo.environment["TZ"], !tz.isEmpty {
      return tz.hasPrefix(":") ? String(tz.dropFirst()) : tz
    }
    if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/etc/localtime"),
      let range = link.range(of: "zoneinfo/", options: .backwards)
    {
      return String(link[range.upperBound...])
    }
    return TimeZone.current.identifier
  }

  /// Yields the session once the wall clock reaches `at`, in ms since the epoch.
  static func arm(_ session: Session, _ at: Double) {
    let left = at - wallMs()
    if left <= 0 {
      Task { @ZeptosActor in try? await session.yield() }
      return
    }
    session.timer = Timer(ms: min(left, 0x7fff_ffff)) { arm(session, at) }
  }

  /// Renews the lease and runs the messages the owner claims every 100 ms until `stop`, each
  /// answered as `zeptos exec` answers it (`bindings/zig/host/inbox.zig`). Once another process holds the
  /// lease the session disposes (X1).
  private static func serveInbox(_ session: Session, _ owner: InboxCore.Owner) -> (
    claimed: () -> UInt64, release: (Bool) async -> Void, stop: () async -> Void
  ) {
    let loop = InboxLoop()
    let watching = AbortController()
    func serve() {
      let previous = loop.round
      let next = Future<Void>()
      loop.round = next
      previous.then { _ in
        Task { @ZeptosActor in
          do {
            let fresh = loop.landed
            loop.landed = false
            var claim = loop.stopped ? nil : try await owner.poll(fresh)
            while let current = claim {
              let answer = try await answerFor(session, current.command, owner)
              guard await session.engine?.committed() == true else { throw ClosedError() }
              try await owner.answer(current, answer)
              claim = try await owner.poll(true)
            }
          } catch is InboxCore.LeaseLostError {
            Task { @ZeptosActor in await session.dispose() }
          } catch {}
          next.resolve(())
        }
      }
    }
    let ticker = Task { @ZeptosActor in
      while !Task.isCancelled {
        await sleep(ms: InboxCore.pollMs)
        if Task.isCancelled { return }
        serve()
      }
    }
    serve()
    owner.watch(watching.signal) {
      loop.landed = true
      serve()
    }
    return (
      claimed: owner.claimed,
      release: { await owner.release($0) },
      stop: {
        loop.stopped = true
        watching.abort()
        ticker.cancel()
        await loop.round.value
      }
    )
  }

  @ZeptosActor private final class InboxLoop {
    var landed = false
    var round = Future<Void>(value: ())
    var stopped = false
  }

  /// Runs one message's command on the session and returns its answer.
  private static func answerFor(_ session: Session, _ command: String, _ owner: InboxCore.Owner)
    async throws -> String
  {
    guard let head = try? JSON.parse(command), let kind = head["type"]?.string,
      ["send", "steer", "cancel", "replace", "move", "agent", "switch"].contains(kind)
    else { return "invalid-command" }
    if kind == "switch" {
      _ = owner.existing(false)
      do { try await session.settings(.init(model: head["model"]?.string ?? "")) }
      catch is CommandError { return "invalid-command" }
      return "switched"
    }
    if kind == "agent" {
      _ = owner.existing(false)
      guard let number = head["agent"]?.number, let id = Int(exactly: number),
        let text = head["text"]?.string
      else { return "invalid-command" }
      do {
        let steer = head["steer"]?.bool == true
        if let field = head["request_id"] {
          guard let request = field.string else { return "invalid-command" }
          _ = try await sendChild(session, id: id, prompt: text, requestId: request, steer: steer)
        } else {
          try messageChild(session, id: id, prompt: text, steer: steer)
        }
        return "sent"
      } catch let error as CommandError {
        return error.code == "conflict" ? "conflict" : "invalid-command"
      } catch is UnknownChildError {
        return "unknown-agent"
      } catch let error as ChildRefusedError {
        return ["closing", "unread-full"].contains(error.reason) ? error.reason : "refused"
      } catch {
        return "refused"
      }
    }
    let requestId = head["request_id"]?.string
    // X6: a send that names a request the session holds is answered with it.
    let known = kind == "send" && requestId != nil && session.known!.requests.contains(requestId!)
    if owner.existing(known) { return "existing" }
    // A send goes through `send`, so the session tracks the request as one it sent.
    let status: String = try await {
      guard kind == "send", let requestId, let text = head["text"]?.string else {
        // The inbox stops before the engine is released, so a released engine is a closed one.
        return session.engine?.command(head) ?? "closed"
      }
      let attachments: [Attachment]
      do { attachments = try await session.files.fill(head) } catch let error as CommandError {
        return error.code
      } catch {
        // The store does not answer. The next process that opens the session reads the claimed
        // message again.
        Task { @ZeptosActor in await session.dispose() }
        throw error
      }
      do {
        _ = try await session.send(
          SendOptions(
            attachments: attachments,
            hand: head["hand"]?.string, meta: head["meta"], prompt: text, requestId: requestId,
            steer: head["steer"]?.bool == true))
        return "ok"
      } catch let error as CommandError {
        return error.code
      } catch {
        return "invalid-command"
      }
    }()
    if status == "ok" {
      if kind == "send" { return session.known!.steered.contains(requestId ?? "") ? "steered" : "queued" }
      return ["cancel": "cancelled", "move": "moved", "replace": "replaced", "steer": "steered"][kind]
        ?? "queued"
    }
    if ["busy", "conflict", "not-queued", "not-running", "out-of-memory", "queue-full", "too-large"]
      .contains(status)
    {
      return status
    }
    return "invalid-command"
  }

  /// Every row of `scope`, read a page at a time.
  static func readAll(_ store: Store, _ scope: String) async throws -> [String] {
    var rows: [String] = []
    while true {
      let next = try await store.read(scope, rows.count, page)
      rows += next
      if next.count < page { return rows }
    }
  }

  private static let page = 256

  func active() throws -> Session {
    if status == .closed || storeFailure != nil { throw ClosedError() }
    return self
  }

  /// Moves a queued request right before another queued request, or to the back without
  /// `before`, so it starts in that place. The same move again changes nothing, so retrying it is
  /// safe, and a session restored from its store keeps the order. Returns `moved`, or
  /// `not-queued` when the request or the one it goes before isn't queued.
  public static func move(_ session: Session, _ options: MoveOptions) async throws -> String {
    if session.shared != nil {
      if let brain = session.brain { return try await move(brain, options) }
      let answer = try await session.ask(
        "move", options.requestId, [("before", options.before.map { .string($0) })])
      return answer == "moved" ? answer : "not-queued"
    }
    let state = try session.active()
    let status = state.engine.command(
      .object([
        ("type", "move"), ("request_id", .string(options.requestId)),
        ("before", options.before.map { .string($0) }),
      ]))
    if status == "ok" {
      guard await state.engine.committed() else { throw ClosedError() }
      return "moved"
    }
    if status == "not-queued" { return status }
    throw CommandError(code: status)
  }

  /// Replaces the prompt of a queued request. Applying the same `editId` again is a no-op, and
  /// applying it with another prompt is a conflict. Returns `replaced`, `not-queued`, or
  /// `conflict`.
  public static func replace(_ session: Session, _ options: ReplaceOptions) async throws -> String {
    if session.shared != nil {
      if let brain = session.brain { return try await replace(brain, options) }
      let answer = try await session.ask(
        "replace", options.requestId,
        [("edit_id", .string(options.editId)), ("text", .string(options.prompt))])
      return ["conflict", "replaced"].contains(answer) ? answer : "not-queued"
    }
    let state = try session.active()
    let status = state.engine.command(
      .object([
        ("type", "replace"), ("request_id", .string(options.requestId)),
        ("edit_id", .string(options.editId)), ("text", .string(options.prompt)),
      ]))
    if status == "ok" {
      guard await state.engine.committed() else { throw ClosedError() }
      return "replaced"
    }
    if status == "conflict" || status == "not-queued" { return status }
    throw CommandError(code: status)
  }

  /// Sends a request. It starts at once when no request runs, and otherwise waits as `queued`.
  /// With `steer`, it steers the request into the running request instead. Sending a `requestId`
  /// the session already has returns that request. Throws `CommandError` with code `queue-full`
  /// once 16 requests wait, and `ClosedError` once the session is disposed.
  public static func send(_ session: Session, _ options: SendOptions) async throws -> Request {
    let state = try session.active()
    if state.shared != nil { return try await state.keep(options) }
    if let hand = options.hand, !state.hands.contains(hand) {
      throw InvalidOptionError(option: "hand", reason: "names no hand of the client")
    }
    let requestId = options.requestId ?? randomUUID()
    if let sent = state.requests[requestId] {
      if sent.result == nil, !(await state.engine.committed()) { throw ClosedError() }
      if options.steer != true || sent.status != .queued { return sent }
      _ = try await steer(session, requestId: requestId)
      return state.requests[requestId] ?? sent
    }

    // Registered first: the engine may finish the request before `command` returns.
    let starts = state.running == nil && !state.queued() && !state.compacting
    let request = Request(requestId: requestId, result: nil, status: starts ? .running : .queued)
    let previous = state.running
    state.requests[requestId] = request
    if starts { state.running = requestId }

    // An immediate steer first appears on the running request. Its result waits for the journal.
    var heard = false
    let hear = session.on(.events) { batch in
      for event in batch {
        if event.requestId == requestId { heard = true }
        if case let .inputAccepted(input) = event.payload, input.requestId == requestId { heard = true }
      }
    }
    let status = state.engine.command(
      .object([
        ("type", "send"), ("request_id", .string(requestId)), ("text", .string(options.prompt)),
        ("hand", options.hand.map { .string($0) }),
        ("steer", .bool(options.steer ?? false)),
        (
          "attachments",
          options.attachments.isEmpty
            ? nil
            : .array(
              options.attachments.map {
                .object([
                  ("media_type", .string($0.mediaType)), ("data", .string($0.data)),
                  ("name", .string($0.name ?? "")),
                ])
              })
        ),
        ("meta", options.meta),
      ]))
    session.off(.events, hear)
    if status != "ok" {
      state.requests[requestId] = nil
      state.running = previous
      throw CommandError(code: status)
    }
    if heard {
      guard await state.engine.committed() else { throw ClosedError() }
      return request
    }
    state.running = previous
    let lost = Request(
      requestId: requestId,
      result: Result(status: .failed, ok: nil, error: Session.lostError, steered: false),
      status: .failed)
    state.requests[requestId] = lost
    return lost
  }

  /// The error of a request whose outcome the log lost, the text the Zig SDK reports.
  static let lostError = "the event log lost the outcome of this request"

  private func queued() -> Bool { requests.values.contains { $0.status == .queued } }

  static func open(_ request: Request) -> Bool { request.result == nil }

  /// Steers a queued request into the running request. Returns `steered`, `not-queued`,
  /// `not-running`, or `queue-full`.
  public static func steer(_ session: Session, requestId: String) async throws -> String {
    if session.shared != nil {
      if let brain = session.brain { return try await steer(brain, requestId: requestId) }
      let answer = try await session.ask("steer", requestId)
      return ["not-running", "queue-full", "steered"].contains(answer) ? answer : "not-queued"
    }
    let state = try session.active()
    let status = state.engine.command(.object([("type", "steer"), ("request_id", .string(requestId))]))
    if status == "ok" {
      guard await state.engine.committed() else { throw ClosedError() }
      return "steered"
    }
    if ["not-queued", "not-running", "queue-full"].contains(status) { return status }
    throw CommandError(code: status)
  }

  /// Resolves with a request once it finishes. Throws `RequestNotFoundError` for an id the
  /// session lacks, and `ClosedError` once the session closes first.
  public static func wait(_ session: Session, requestId: String) async throws -> Request {
    if session.status == .closed { throw ClosedError() }
    guard let request = session.requests[requestId] else {
      throw RequestNotFoundError(requestId: requestId)
    }
    if !open(request) { return request }
    return try await withCheckedThrowingContinuation { continuation in
      var done = false
      var onRequest: Listener?
      var onStatus: Listener?
      let finish = { (result: Swift.Result<Request, Error>) in
        if done { return }
        done = true
        if let onRequest { session.off(.request, onRequest) }
        if let onStatus { session.off(.status, onStatus) }
        continuation.resume(with: result)
      }
      onRequest = session.on(.request) { request in
        if request.requestId == requestId { finish(.success(request)) }
      }
      onStatus = session.on(.status) { status in
        if status == .closed { finish(.failure(ClosedError())) }
      }
    }
  }

  /// Iterates a request's events from the log and then live, ending after its last.
  public static func events(_ session: Session, _ options: EventsOptions) throws
    -> AsyncThrowingStream<Event, Error>
  {
    let state = try session.active()
    let requestId = options.requestId
    if state.requests[requestId] == nil { throw RequestNotFoundError(requestId: requestId) }
    return AsyncThrowingStream { continuation in
      // The producer waits on the waker, which a consumer that stops iterating also wakes.
      let waker = Waker()
      let task = Task { @ZeptosActor in
        var queue: [Event] = []
        var buffered: [Event] = []
        var buffering = true
        var closed = false
        var last = options.after ?? -1
        let onEvents = session.on(.events) { batch in
          let mine = batch.filter { $0.requestId == requestId }
          if buffering { buffered += mine } else { queue += mine }
          waker.wake?()
        }
        let onRequest = session.on(.request) { request in
          if request.requestId == requestId { waker.wake?() }
        }
        let onStatus = session.on(.status) { status in
          if status == .closed {
            closed = true
            waker.wake?()
          }
        }
        defer {
          session.off(.events, onEvents)
          session.off(.request, onRequest)
          session.off(.status, onStatus)
        }
        do {
          if let start = state.starts[requestId] {
            // Every event published before the listener is in the store once these appends
            // settle.
            await state.writing.value
            var from = start
            while true {
              let rows = try await session.client.store.read("log/\(session.id)", from, page)
              for row in rows {
                let wire = (try? JSON.parse(row)) ?? .object([])
                let event = session.ofAgent ? ChildLog.event(wire) : Event.fromWire(wire)
                if event.requestId == requestId { queue.append(event) }
              }
              if rows.count < page { break }
              from += page
            }
          }
          queue += buffered
          buffered = []
          buffering = false
          while !Task.isCancelled {
            if !queue.isEmpty {
              let event = queue.removeFirst()
              // The log and the live events overlap, and both run in seq order.
              if event.seq <= last { continue }
              last = event.seq
              continuation.yield(event)
              if endsRequest(event) { break }
            } else if let request = state.requests[requestId], !open(request) {
              break
            } else if closed {
              throw ClosedError()
            } else {
              await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                waker.wake = {
                  waker.wake = nil
                  resume.resume()
                }
              }
            }
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        Task { @ZeptosActor in
          task.cancel()
          waker.wake?()
        }
      }
    }
  }

  /// Reads a request.
  public static func get(_ session: Session, requestId: String) -> Request? {
    session.requests[requestId]
  }

  /// Cancels every queued and running request, the queued ones first, and returns them.
  public static func cancel(_ session: Session) async throws -> [Request] {
    let state = try session.active()
    // The queued requests first, so none starts when the running one ends.
    let open = state.requests.values.filter(open)
    let pending = open.filter { $0.status != .running } + open.filter { $0.status == .running }
    if state.shared != nil {
      // Those that never left end first, so none leaves while a cancel waits for the brain.
      for request in pending where request.status == .pending {
        _ = try await state.withdraw(request.requestId)
      }
      for request in pending { try await state.cancelShared(request) }
      return pending
    }
    for request in pending { try state.cancelRequest(request.requestId) }
    guard await state.engine.committed() else { throw ClosedError() }
    return pending
  }

  /// Cancels the request `requestId`, and returns it as it was. In a shared session, a `pending`
  /// request that this device never tried to send ends at once, also without a network.
  /// Reports `busy` until an interrupted turn's named hand confirms the workspace.
  ///
  /// With `note` false, the next prompt does not tell the model that the turn was interrupted. That
  /// suits a turn that the host ends itself, such as one whose question the next prompt answers.
  public static func cancel(_ session: Session, requestId: String, note: Bool = true) async throws
    -> Request?
  {
    let state = try session.active()
    let request = state.requests[requestId]
    if let request, open(request), state.shared != nil {
      try await state.cancelShared(request, note: note)
    } else if let request, open(request) {
      try state.cancelRequest(requestId, note: note)
      guard await state.engine.committed() else { throw ClosedError() }
    }
    return request
  }

  private func cancelRequest(_ requestId: String, note: Bool = true) throws {
    let status = engine.command(
      .object([("type", "cancel"), ("request_id", .string(requestId)), ("note", .bool(note))]))
    // The engine may have ended it already, with the store write of its end still pending.
    if status != "ok" && status != "not-queued" { throw CommandError(code: status) }
  }

  /// Compacts the conversation into a summary. Returns `compacted`, or `busy` while a request
  /// runs. Throws `CompactionError` when the summary fails.
  public static func compact(_ session: Session) async throws -> String {
    if session.shared != nil { return try await compact(session.leading()) }
    let state = try session.active()
    let requestId = randomUUID()
    let settled = Future<String?>()
    let onEvents = session.on(.events) { events in
      for event in events where event.requestId == requestId {
        if case .modelCompactionCompleted = event.payload { settled.resolve(nil) }
        if case let .modelCompactionFailed(_, error) = event.payload { settled.resolve(error) }
      }
    }
    let onStatus = session.on(.status) { _ in settled.resolve("closed") }
    defer {
      state.compacting = false
      session.off(.events, onEvents)
      session.off(.status, onStatus)
    }
    let status = state.engine.command(.object([("type", "compact"), ("request_id", .string(requestId))]))
    // `no-run`: history holds nothing to summarize besides an earlier summary.
    if status == "busy" { return "busy" }
    if status == "no-run" { return "compacted" }
    if status != "ok" { throw CommandError(code: status) }
    state.compacting = true
    let error = await settled.value
    if error == "closed" { throw ClosedError() }
    if let error { throw CompactionError(reason: error) }
    // The summary event precedes the finished record that releases the queue.
    guard await state.engine.committed() else { throw ClosedError() }
    await state.writing.value
    return "compacted"
  }

  /// Changes settings for later requests.
  ///
  /// On a client with `remote`, any device may switch the model while it is online. A session that
  /// holds a lease keeps the model in its store, and reopens on it while its `model` option stays
  /// the same. Another `model` option starts over.
  public static func settings(_ session: Session, _ options: SettingsOptions) async throws {
    guard let model = options.model else { return }
    if try session.active().shared != nil, session.brain == nil {
      let answer = try await session.ask("switch", nil, [("model", .string(model))])
      if answer != "switched" { throw Store.RemoteError(code: "unavailable") }
      return
    }
    let state = try session.leading()
    let window = state.windowOf?(model)
    let status = state.engine.command(
      .object(
        [
          ("type", "switch"), ("context_window_tokens", window.map { .number(Double($0)) }),
          ("model", .string(model)), ("price", state.priceOf?(model).map { .string($0) }),
        ].compactMap { name, value in value.map { (name, $0) } }))
    if status != "ok" { throw CommandError(code: status) }
    try await state.keepModel(model)
  }

  /// What `model/<id>` holds: how many rows, and the last one, which names the model that the
  /// session switched to and the one that its host opened it on. `kept` tells whether the row of
  /// the last switch landed.
  struct Switches {
    var count: Int
    var kept: Future<Bool>?
    var model: String
    let over: String

    var row: String {
      JSON.object([("model", .string(model)), ("over", .string(over))]).text
    }
  }

  /// Reads the model that an earlier process switched to. A host that names another one since
  /// starts over, which a row records, so the old switch stays gone when the host names its first
  /// model again.
  private static func restoreModel(_ store: Store, _ id: String, over: String) async throws
    -> Switches
  {
    let rows = try await readAll(store, "model/\(id)")
    var switches = Switches(count: rows.count, model: over, over: over)
    guard let row = rows.last else { return switches }
    let last = try JSON.parse(row)
    if last["over"]?.string == over, let model = last["model"]?.string {
      switches.model = model
      return switches
    }
    try await store.append("model/\(id)", rows.count, [switches.row])
    switches.count += 1
    return switches
  }

  /// Keeps the model that a session with a lease switched to, for the process that opens it next.
  private func keepModel(_ model: String) async throws {
    guard var next = switches else { return }
    // A host may set its model again and again. A repeat waits for the row of the first call.
    if next.model != model {
      let kept = Future<Bool>()
      let at = next.count
      next.model = model
      next.count += 1
      next.kept = kept
      switches = next
      let row = next.row
      let previous = saving
      saving = Future.run {
        await previous.value
        do {
          try await self.store.append("model/\(self.id)", at, [row])
          kept.resolve(true)
        } catch {
          self.storeFailed(error)
          kept.resolve(false)
        }
      }
    }
    if await switches?.kept?.value == false { throw ClosedError() }
  }

  /// Resolves once no request runs and the store holds every event.
  public static func settle(_ session: Session) async throws {
    let state = try session.active()
    while true {
      _ = try state.active()
      let unfinished = state.requests.values.filter(open)
      if unfinished.isEmpty {
        if let tree = state.agents, !tree.quiet {
          await tree.changed.value
          continue
        }
        await state.writing.value
        await state.saving.value
        _ = try state.active()
        if !state.writing.isSettled || !state.saving.isSettled || state.agents?.quiet == false
          || state.requests.values.contains(where: open)
        {
          continue
        }
        if let pump = state.agents?.evictIdle() {
          await pump.value
          continue
        }
        return
      }
      for request in unfinished { _ = try await wait(session, requestId: request.requestId) }
    }
  }

  /// Closes the engine once the records it asked to store reach the store, and releases the
  /// lease last. A second call settles with the first.
  public static func dispose(_ session: Session) async {
    if let disposing = session.disposing { return await disposing.value }
    let disposing = Future<Void>()
    session.disposing = disposing
    let cut = session.requests.values.contains { $0.result == nil }
    session.status = .closed
    session.timer?.cancel()
    if let shared = session.shared {
      await shared.close()
      session.emit(.status, .closed)
      return disposing.resolve(())
    }
    // The inbox stops first, so no message runs on a closing engine.
    await session.inbox?.stop()
    // The records the engine asked to store reach the store, so a cancel holds (J12).
    await session.engine.drain()
    await session.agents?.drainEngines()
    session.agents?.close()
    session.agents = nil
    session.engine.close()
    await session.writing.value
    await session.saving.value
    // The lease goes last, so no process resumes before every record landed (J12, X1).
    await session.inbox?.release(cut)
    // The engine's host closures, the inbox, and the timer hold the session, so releasing them
    // frees it once the client drops it.
    session.engine = nil
    session.inbox = nil
    session.timer = nil
    session.emit(.status, .closed)
    for closing in session.closings { await closing.value }
    session.closings = []
    disposing.resolve(())
  }

  /// Stops the session at a safe point and disposes it.
  public static func yieldSession(_ session: Session) async throws {
    if let yielding = session.yielding { return try await yielding.value.get() }
    let state = try session.active()
    if state.shared != nil {
      if let brain = state.brain { try await yieldSession(brain) }
      return await dispose(session)
    }
    let status = state.engine.command(.object([("type", "yield")]))
    if status != "ok" { throw CommandError(code: status) }
    let running = state.running
    let yielding = Future<Result2<Void>>()
    session.yielding = yielding
    // The engine stops at the request's `run.yielded`, or after its end, once the store holds
    // its events.
    if let running {
      let stopped = Future<Void>()
      let a = session.on(.events) { events in
        if events.contains(where: { $0.type == "run.yielded" }) { stopped.resolve(()) }
      }
      let b = session.on(.request) { request in
        if request.requestId == running { stopped.resolve(()) }
      }
      let c = session.on(.status) { next in if next == .closed { stopped.resolve(()) } }
      await stopped.value
      session.off(.events, a)
      session.off(.request, b)
      session.off(.status, c)
    }
    await dispose(session)
    yielding.resolve(.success(()))
  }

  public func cancel() async throws -> [Request] { try await Session.cancel(self) }
  public func cancel(requestId: String, note: Bool = true) async throws -> Request? {
    try await Session.cancel(self, requestId: requestId, note: note)
  }
  public func compact() async throws -> String { try await Session.compact(self) }
  public func dispose() async { await Session.dispose(self) }
  public func events(_ options: EventsOptions) throws -> AsyncThrowingStream<Event, Error> {
    try Session.events(self, options)
  }
  public func get(requestId: String) -> Request? { Session.get(self, requestId: requestId) }
  public func move(_ options: MoveOptions) async throws -> String { try await Session.move(self, options) }
  public func replace(_ options: ReplaceOptions) async throws -> String {
    try await Session.replace(self, options)
  }
  public func send(_ options: SendOptions) async throws -> Request { try await Session.send(self, options) }
  public func settings(_ options: SettingsOptions) async throws { try await Session.settings(self, options) }
  public func settle() async throws { try await Session.settle(self) }
  public func steer(requestId: String) async throws -> String {
    try await Session.steer(self, requestId: requestId)
  }
  public func wait(requestId: String) async throws -> Request {
    try await Session.wait(self, requestId: requestId)
  }
  public func yield() async throws { try await Session.yieldSession(self) }

  /// A step refused because the session is closed.
  public struct ClosedError: ZeptosError {
    public let name = "Session.ClosedError"
    public let shortMessage = "The session is closed."
  }

  /// The engine refused a command, with its status as `code`.
  public struct CommandError: ZeptosError {
    public let name = "Session.CommandError"
    /// The engine's status in kebab-case, such as `queue-full`. An input of a shared session adds
    /// `pending-full` once 64 wait, and `too-large` for a prompt that passes 16 MiB, or whose
    /// attachments hold more than 22 MiB together.
    public let code: String
    public var shortMessage: String { "The engine refused the command (\(code))." }
  }

  /// A compaction failed.
  public struct CompactionError: ZeptosError {
    public let name = "Session.CompactionError"
    public let reason: String
    public var shortMessage: String { "The compaction failed (\(reason))." }
  }

  /// An option the session cannot take.
  public struct InvalidOptionError: ZeptosError {
    public let name = "Session.InvalidOptionError"
    public let shortMessage: String

    init(option: String, reason: String) { shortMessage = "The option `\(option)` \(reason)." }
  }

  /// Another process holds the session's lease.
  public struct LeaseHeldError: ZeptosError {
    public let name = "Session.LeaseHeldError"
    public let sessionId: String
    public var shortMessage: String {
      "Another process holds the lease of session \"\(sessionId)\"."
    }
  }

  /// The session has no request of this id.
  public struct RequestNotFoundError: ZeptosError {
    public let name = "Session.RequestNotFoundError"
    public let requestId: String
    public var shortMessage: String { "The session has no request \"\(requestId)\"." }
  }
}

/// A result whose failure is any error, which a `Future` carries.
typealias Result2<Value> = Swift.Result<Value, Error>

extension EventKey where Map == Session.EventMap, Value == [Event] {
  /// Events the engine published, in seq order.
  public static var events: Self { .init("events") }
  /// Live deltas, each with seq 0, with the `stream()` plugin.
  public static var live: Self { .init("live") }
}

extension EventKey where Map == Session.EventMap, Value == Session.Request {
  /// A request finished, and the store holds all of its events.
  public static var request: Self { .init("request") }
}

extension EventKey where Map == Session.EventMap, Value == Session.Status {
  /// The session's status changed.
  public static var status: Self { .init("status") }
}

extension EventKey where Map == Session.EventMap, Value == ListenerError {
  /// A listener threw, or with `event` nil, an operation of the session's host threw.
  public static var error: Self { .init("error") }
}

/// The resume of a producer that waits for its next event.
@ZeptosActor final class Waker {
  var wake: (() -> Void)?
}

/// A session's requests by id, in the order each id first arrived, as a JavaScript `Map`
/// keeps them, so `cancel()` returns them in the order TypeScript does.
struct Requests {
  private var ids: [String] = []
  private var items: [String: Session.Request] = [:]

  subscript(_ id: String) -> Session.Request? {
    get { items[id] }
    set {
      if newValue == nil {
        if items.removeValue(forKey: id) != nil { ids.removeAll { $0 == id } }
        return
      }
      if items.updateValue(newValue!, forKey: id) == nil { ids.append(id) }
    }
  }

  /// The requests in arrival order.
  var values: [Session.Request] { ids.compactMap { items[$0] } }
}

/// Refuses every request of an agent whose provider the client no longer has.
private func missingProvider(_ id: String) -> Provider {
  let message = "The client has no provider named \(id), which this agent runs on."
  let body = JSON.object([
    ("type", .string("error")),
    ("error", .object([("type", .string("invalid_request_error")), ("message", .string(message))])),
  ]).text
  return Provider.from(
    baseUrl: "missing://provider", id: id,
    transport: Transport.from { _ in .init(status: 400, body: .init(bytes: Array(body.utf8))) })
}
