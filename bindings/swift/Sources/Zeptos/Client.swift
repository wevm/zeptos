/// Clients: the providers, store, and plugins that sessions share, as `Client` in TypeScript.
/// `Client.create` adds the default plugins of `defaults()`, so a session's harness runs its tools
/// in the working directory. `Client.Lite.create` is the same client without them, as
/// `zeptos/lite`.
///
/// TypeScript loads the engine and each module from wasm and takes a module in the options on a
/// host that cannot read files. Swift links them statically, so the options have no module.
@ZeptosActor public final class Client: Emitter<Client.EventMap> {
  /// The events a client emits.
  public enum EventMap {}

  /// The client's providers.
  public let providers: [Provider]
  /// Where the client's sessions keep their logs.
  public let store: Store
  /// The open sessions by id.
  public private(set) var sessions: [String: Session] = [:]
  /// The client's inbox actions. Each read builds them, so the client holds no reference to
  /// itself.
  public var inbox: InboxActions { InboxActions(client: self) }
  /// The client's session actions, built on each read as `inbox` is.
  public var session: SessionActions { SessionActions(client: self) }

  let options: CreateOptions
  let defaults: [Plugin]
  let plugins: [Plugin]
  let limiters: Limiters
  let hooks: HookListeners
  private var namespaces: [String: any Sendable] = [:]

  /// The names a plugin with client actions cannot take.
  static let reserved: Set<String> = Emitter<EventMap>.members.union([
    "dispose", "follow", "inbox", "providers", "session", "sessions", "store",
  ])

  /// The options of `create`.
  public struct CreateOptions: Sendable {
    /// Carries a reply's deltas from the device that runs a session to those that follow it, and
    /// the app's own topics. @default nil, so a following session shows whole messages
    public var channel: Channel?
    /// Context compaction for every session. @default each harness's default
    public var compaction: Session.Compaction?
    /// The model call, tool call, permit, and listener deadlines.
    public var deadlines: Deadlines?
    /// Plugins a plugin of the same id or capability replaces. @default `defaults()`
    public var defaults: [Plugin]?
    /// Whether a model call goes out while its journal record is still being saved. It saves one
    /// append of latency on a distant store. A crash in between sends that call again, and the
    /// provider bills both. A tool call always waits for its record. @default false, or true for
    /// sessions that share a `remote` store
    public var eagerCalls: Bool?
    /// The engine's limits.
    public var limits: Limits?
    /// Whether every tool call of a reply runs beside the others. Without it, only consecutive
    /// calls of tools whose `effect` is `none` do. @default false
    public var parallelTools: Bool?
    /// `ask` gates calls through `permit`, and `bypass` runs every call. @default 'bypass'
    public var permissionMode: String?
    /// Answers a permit: nil allows the call, and a string is the reason it is denied.
    public var permit: (@ZeptosActor @Sendable (Plugin.ToolCall) async throws -> String?)?
    /// The plugins every session takes.
    public var plugins: [Plugin]?
    /// The model vendors sessions send to. The first is the default.
    public var providers: [Provider]
    /// The store that sessions share with other devices, usually `Store.remote`. A session then
    /// keeps its copy in `store`, shows input before the remote store has it, and follows whichever
    /// process holds its lease. Both stores need `appendFenced`, as every built-in store has.
    /// @default nil, so sessions run on `store` alone
    public var remote: Store?
    /// The seed of the retry jitter. @default entropy
    public var retrySeed: UInt32?
    /// Where sessions keep their logs. @default `Store.memory()`
    public var store: Store?

    /// Creates the options.
    public init(
      channel: Channel? = nil, compaction: Session.Compaction? = nil, deadlines: Deadlines? = nil,
      defaults: [Plugin]? = nil, eagerCalls: Bool? = nil, limits: Limits? = nil,
      parallelTools: Bool? = nil, permissionMode: String? = nil,
      permit: (@ZeptosActor @Sendable (Plugin.ToolCall) async throws -> String?)? = nil,
      plugins: [Plugin]? = nil, providers: [Provider], remote: Store? = nil,
      retrySeed: UInt32? = nil, store: Store? = nil
    ) {
      self.channel = channel
      self.compaction = compaction
      self.deadlines = deadlines
      self.defaults = defaults
      self.eagerCalls = eagerCalls
      self.limits = limits
      self.parallelTools = parallelTools
      self.permissionMode = permissionMode
      self.permit = permit
      self.plugins = plugins
      self.providers = providers
      self.remote = remote
      self.retrySeed = retrySeed
      self.store = store
    }
  }

  /// How long a model request may wait for its head, between two reads, and in all, and how
  /// long a tool call, a permit, and a listener's answer may take, in milliseconds.
  public struct Deadlines: Sendable {
    /// @default 1_800_000
    public var attemptMs: Double?
    /// @default 600_000
    public var firstByteMs: Double?
    /// The time a listener that answers an event may take, such as one of `.toolCall`, before it
    /// counts as failed. @default 600_000
    public var hookMs: Double?
    /// @default 1_800_000
    public var permitMs: Double?
    /// @default 300_000
    public var stallMs: Double?
    /// A call of a tool that `waits` has no deadline. @default 900_000
    public var toolMs: Double?

    /// Creates the deadlines.
    public init(
      attemptMs: Double? = nil, firstByteMs: Double? = nil, hookMs: Double? = nil,
      permitMs: Double? = nil, stallMs: Double? = nil, toolMs: Double? = nil
    ) {
      self.attemptMs = attemptMs
      self.firstByteMs = firstByteMs
      self.hookMs = hookMs
      self.permitMs = permitMs
      self.stallMs = stallMs
      self.toolMs = toolMs
    }
  }

  /// The engine's limits.
  public struct Limits: Sendable {
    /// The most model calls in one turn. @default 500
    public var modelCalls: Int?

    /// Creates the limits.
    public init(modelCalls: Int? = nil) { self.modelCalls = modelCalls }
  }

  /// `client.inbox`: messages to sessions that any process sharing the store owns.
  public struct InboxActions: Sendable {
    let client: Client

    /// Sends a message to a session. Same as `Inbox.send`.
    public func send(_ options: Inbox.SendOptions) async throws -> String {
      try await Inbox.send(client, options)
    }

    /// Cancels a request of a session another process holds. Same as `Inbox.cancel`.
    public func cancel(_ options: Inbox.RequestOptions) async throws -> String {
      try await Inbox.cancel(client, options)
    }

    /// Steers a queued request into a running turn another process holds. Same as `Inbox.steer`.
    public func steer(_ options: Inbox.RequestOptions) async throws -> String {
      try await Inbox.steer(client, options)
    }

    /// Moves a queued request of a session another process holds. Same as `Inbox.move`.
    public func move(_ options: Inbox.MoveOptions) async throws -> String {
      try await Inbox.move(client, options)
    }
  }

  /// `client.session`: sessions on this client.
  public struct SessionActions: Sendable {
    let client: Client

    /// Creates a session. Same as `Session.create`.
    public func create(_ options: Session.CreateOptions = .init()) async throws -> Session {
      try await Session.create(client, options)
    }

    /// Lists the sessions the remote store holds. Same as `Client.list`.
    public func list() async throws -> [Entry] { try await Client.list(client) }
  }

  /// The provider limiters, which a session and its brain share.
  @ZeptosActor final class Limiters { var known: [String: Provider.Limiter] = [:] }

  private init(
    _ options: CreateOptions, defaults: [Plugin], hooks: HookListeners? = nil,
    limiters: Limiters? = nil
  ) throws {
    let plugins = options.plugins ?? []
    for list in [defaults, plugins] {
      var ids = Set<String>()
      let hands = list.compactMap(\.handId)
      let unnamed = hands.count { $0 == nil }
      if unnamed > 1 {
        throw Session.InvalidOptionError(option: "hand", reason: "needs an id on each hand but one")
      }
      if unnamed > 0
        && list.contains(where: { $0.handId.flatMap { $0 } != nil && !$0.handDescribed })
      {
        throw Session.InvalidOptionError(
          option: "hand", reason: "needs a description on each hand beside one without an id")
      }
      for plugin in list {
        if Session.reserved.contains(plugin.id) { throw Plugin.ReservedError(id: plugin.id) }
        if plugin.clientActions != nil && Client.reserved.contains(plugin.id) {
          throw Plugin.ReservedError(id: plugin.id)
        }
        if ids.contains(plugin.id) { throw Plugin.ConflictError(id: plugin.id) }
        ids.insert(plugin.id)
      }
    }
    self.hooks = hooks ?? HookListeners(timeoutMs: options.deadlines?.hookMs ?? 600_000)
    self.limiters = limiters ?? Limiters()
    self.options = options
    self.defaults = defaults
    self.plugins = plugins
    providers = options.providers
    store = options.store ?? Store.memory()
    super.init()
    for plugin in plugins {
      if let actions = plugin.clientActions {
        namespaces[plugin.id] = actions(Plugin.ClientContext(client: self))
      }
    }
  }

  /// Creates a client with the default plugins of `defaults()`.
  public static func create(_ options: CreateOptions) throws -> Client {
    try Client(options, defaults: options.defaults ?? Zeptos.defaults())
  }

  /// This client for the brain of a shared session on `store`, with its limiters and hook
  /// listeners. Its sessions stream their deltas, so a remote log takes whole messages.
  func fork(_ store: Store) throws -> Client {
    var options = self.options
    options.channel = nil
    options.eagerCalls = options.eagerCalls ?? true
    options.remote = nil
    options.store = store
    let streams = (defaults + plugins).contains { $0.id == "stream" }
    return try Client(
      options, defaults: streams ? defaults : defaults + [stream()], hooks: hooks,
      limiters: limiters)
  }

  /// The client without default plugins, as `zeptos/lite`.
  public enum Lite {
    /// Creates a client whose sessions take only `options.plugins` and `options.defaults`.
    @ZeptosActor public static func create(_ options: CreateOptions) throws -> Client {
      try Client(options, defaults: options.defaults ?? [])
    }
  }

  /// The client actions of plugin `id`, as `Value`, or nil.
  public func actions<Value>(_ id: String, as type: Value.Type = Value.self) -> Value? {
    namespaces[id] as? Value
  }

  /// Adds `listener` for a hook event. Each session and agent of the client asks it from its next
  /// turn on, and what it returns changes the turn.
  @discardableResult
  public func on<Input, Answer>(
    _ event: Hook.Key<Input, Answer>, _ listener: @escaping Hook.Listener<Input, Answer>
  ) -> Listener {
    hooks.add(event, once: false, listener)
  }

  /// Adds `listener` for a hook event. Same as `on`.
  @discardableResult
  public func addListener<Input, Answer>(
    _ event: Hook.Key<Input, Answer>, _ listener: @escaping Hook.Listener<Input, Answer>
  ) -> Listener {
    hooks.add(event, once: false, listener)
  }

  /// Adds `listener` for the next hook `event` only.
  @discardableResult
  public func once<Input, Answer>(
    _ event: Hook.Key<Input, Answer>, _ listener: @escaping Hook.Listener<Input, Answer>
  ) -> Listener {
    hooks.add(event, once: true, listener)
  }

  /// Removes `listener` from a hook event.
  public func off<Input, Answer>(_ event: Hook.Key<Input, Answer>, _ listener: Listener) {
    hooks.remove(event.event, listener.id)
  }

  /// Removes `listener` from a hook event. Same as `off`.
  public func removeListener<Input, Answer>(
    _ event: Hook.Key<Input, Answer>, _ listener: Listener
  ) {
    hooks.remove(event.event, listener.id)
  }

  /// Removes every listener of a hook event.
  public func removeAllListeners<Input, Answer>(_ event: Hook.Key<Input, Answer>) {
    hooks.removeAll(event.event)
  }

  /// Removes every listener of every event, also of the hook events.
  public override func removeAllListeners() {
    super.removeAllListeners()
    hooks.removeAll()
  }

  /// The number of listeners of a hook event.
  public func listenerCount<Input, Answer>(_ event: Hook.Key<Input, Answer>) -> Int {
    hooks.count(event.event)
  }

  /// Disposes every open session.
  public func dispose() async { await Client.dispose(self) }

  /// Disposes every open session of `client`.
  public static func dispose(_ client: Client) async {
    for session in Array(client.sessions.values) { await session.dispose() }
  }

  /// Registers an opened session, which leaves `sessions` once it closes.
  func opened(_ session: Session) {
    sessions[session.id] = session
    session.on(.status) { [weak self, weak session] status in
      guard let self, let session else { return }
      if status == .closed && self.sessions[session.id] === session {
        self.sessions[session.id] = nil
      }
    }
    emit(.session, session)
  }
}

extension EventKey where Map == Client.EventMap, Value == ListenerError {
  /// A listener threw, or one that answers a hook event missed `deadlines.hookMs`.
  public static var error: Self { .init("error") }
}

extension EventKey where Map == Client.EventMap, Value == Session {
  /// A session opened on the client.
  public static var session: Self { .init("session") }
}

extension Emitter {
  /// The members a plugin namespace cannot take.
  nonisolated static var members: Set<String> {
    [
      "addListener", "listenerCount", "off", "on", "once", "removeAllListeners",
      "removeListener",
    ]
  }
}
