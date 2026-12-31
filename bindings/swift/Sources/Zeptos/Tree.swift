/// A snapshot of the session's agent tree, in node id order as in `Tree.ts`.
public struct Tree: Sendable {
  /// One agent, or the session itself at id zero.
  public struct Node: Sendable, Equatable, Codable {
    public let depth: Int
    /// The harness that runs the node's model. Empty when decoded from data that predates it.
    public let harness: String
    public let id: Int
    /// Which of the session's `agentLabels` the agent that started the node gave it, or nil.
    public let label: String?
    public let mode: Session.ChildMode
    /// The model the node runs. Empty when decoded from data that predates it.
    public internal(set) var model: String
    public let parentId: Int?
    public let prompt: String
    /// The id of the provider that the node runs on. Empty when decoded from data that predates it.
    public internal(set) var provider: String
    public let status: String
    /// The durable session that owns this node's history.
    public internal(set) var sessionId: String

    private enum CodingKeys: String, CodingKey {
      case depth, harness, id, label, mode, model, parentId = "parent", prompt, provider, status
      case sessionId = "session"
    }
  }

  /// Steps from one node to the common ancestor, then down to the other node.
  public struct Relation: Sendable, Equatable {
    public let down: Int
    public let up: Int
  }

  /// Every node, with the root first.
  public let nodes: [Node]

  /// The relation between two agents, or nil for an unknown id.
  public func relation(from: Int, to: Int) -> Relation? {
    guard nodes.indices.contains(from), nodes.indices.contains(to) else { return nil }
    var a = nodes[from]
    var b = nodes[to]
    for _ in nodes.indices {
      if a.id == b.id {
        return Relation(down: nodes[to].depth - a.depth, up: nodes[from].depth - a.depth)
      }
      if a.depth >= b.depth, let parent = a.parentId { a = nodes[parent] }
      if b.depth > a.depth, let parent = b.parentId { b = nodes[parent] }
    }
    return nil
  }

  /// The agents at this relation to `of`, in id order.
  public func relatives(down: Int, of: Int, up: Int) -> [Int] {
    nodes.indices.filter { relation(from: of, to: $0) == Relation(down: down, up: up) }
  }
}

extension Session {
  /// A background child needs a prompt. A foreground child can wait for its first prompt.
  public enum ChildMode: String, Sendable, Codable { case background, foreground }

  /// A completion can reach the host, the parent or another node in this tree.
  public enum ChildRecipient: Sendable, Equatable { case host, parent, node(Int) }

  /// One recipient or a list of one to sixteen, for example `[.host, .node(1)]`.
  public struct ChildCompletion: Sendable, ExpressibleByArrayLiteral {
    public static let host = ChildCompletion([.host])
    public static let parent = ChildCompletion([.parent])
    public static func node(_ id: Int) -> Self { Self([.node(id)]) }

    private let recipients: [ChildRecipient]
    public init(_ recipients: [ChildRecipient]) { self.recipients = recipients }
    public init(arrayLiteral elements: ChildRecipient...) { self.init(elements) }

    func wire(hostOnly: Bool) throws -> JSON {
      guard recipients.count <= 16 else { throw CommandError(code: "invalid-command") }
      let values = recipients.map { recipient -> JSON in
        switch recipient {
        case .host: return .string("host")
        case .parent: return .string("parent")
        case .node(let id): return .number(Double(id))
        }
      }
      let route = values.count == 1 ? values[0] : .array(values)
      guard Self.valid(route, hostOnly: hostOnly) else {
        throw CommandError(code: "invalid-command")
      }
      return route
    }

    static func valid(_ route: JSON, hostOnly: Bool) -> Bool {
      let values = route.array ?? [route]
      guard (1...16).contains(values.count) else { return false }
      for value in values where value != .string("host") {
        if hostOnly { return false }
        if value == .string("parent") { continue }
        guard let id = value.number, UInt32(exactly: id) != nil else { return false }
      }
      return true
    }
  }

  /// One batch of events from a child engine.
  public struct ChildEvent: Sendable {
    public let events: [Event]
    public let id: Int
    /// The agent's session, which a device that shares the parent opens to follow the agent.
    public let sessionId: String
  }

  /// No child has this id.
  public struct UnknownChildError: ZeptosError {
    public let name = "Session.UnknownChildError"
    public let id: Int
    public var shortMessage: String { "The session has no agent \(id)." }
  }

  /// The tree refused a host prompt or child creation.
  public struct ChildRefusedError: ZeptosError {
    public let name = "Session.ChildRefusedError"
    public let id: Int
    public let reason: String
    public var details: String { reason }
    public var shortMessage: String { "The agent \(id) takes no more prompts." }
  }

  /// The tree now, or just the root when no tree runs. Only the process that runs a shared session
  /// has its tree, so elsewhere TypeScript throws, and this returns the root with an empty
  /// `harness` and `provider`.
  public static func tree(_ session: Session) -> Tree {
    let state = session.brain ?? session
    if let agents = state.agents { return Tree(nodes: agents.snapshot()) }
    return Tree(nodes: [
      .init(depth: 0, harness: state.lead.harness, id: 0, label: nil, mode: .foreground,
        model: state.model, parentId: nil, prompt: "", provider: state.lead.provider,
        status: "running", sessionId: session.id)
    ])
  }

  /// Lists agents below the session through `depth`.
  public static func children(_ session: Session, depth: Int? = nil) -> [Tree.Node] {
    tree(session).nodes.filter { $0.id != 0 && $0.depth <= (depth ?? .max) }
  }

  /// Lists children after an exclusive node id. The optional limit accepts 1 to 500 nodes.
  public static func children(
    _ session: Session, after: Int = 0, depth: Int? = nil, limit: Int? = nil
  ) throws -> [Tree.Node] {
    guard after >= 0 else {
      throw InvalidOptionError(option: "after", reason: "needs a nonnegative integer")
    }
    if let limit, !(1...500).contains(limit) {
      throw InvalidOptionError(option: "limit", reason: "needs an integer from 1 to 500")
    }
    guard after < UInt32.max, let agents = (session.brain ?? session).agents else {
      return []
    }
    return agents.snapshot(
      start: UInt32(after) + 1, limit: UInt32(clamping: limit ?? .max),
      depth: UInt32(clamping: depth ?? .max))
  }

  /// Creates a child under the root or another agent. An initial prompt reports to the parent
  /// by default. An empty foreground child accepts only host completion. Supply a request id
  /// to retry the same creation under that parent, otherwise the host generates a UUID.
  ///
  /// `provider` is the id of the client's provider that serves the child, on the harness that the
  /// provider names for `model`, and defaults to the parent's. Another provider than the parent's
  /// needs `model`, and the child then runs at its model's own effort.
  public static func createChild(
    _ session: Session, parentId: Int = 0, requestId: String? = nil, prompt: String? = nil,
    mode: ChildMode = .background, completion: ChildCompletion? = nil, hand: String? = nil,
    model: String? = nil, provider: String? = nil
  ) async throws -> Tree.Node {
    let state = try session.leading()
    guard let parent = UInt32(exactly: parentId) else { throw UnknownChildError(id: parentId) }
    guard let tree = state.agents else {
      throw ChildRefusedError(id: parentId, reason: "too-deep")
    }
    let text = prompt ?? ""
    guard !text.isEmpty || mode == .foreground else { throw CommandError(code: "invalid-command") }
    let route = completion ?? (text.isEmpty ? .host : .parent)
    return try await tree.create(
      parent, requestId: requestId ?? randomUUID(), prompt: text, mode: mode,
      completion: route.wire(hostOnly: text.isEmpty), hand: hand, model: model,
      provider: provider)
  }

  /// Keeps a model-created child under host control. Repeated calls leave the child unchanged.
  public static func retainChild(_ session: Session, id: Int) async throws {
    let (tree, node) = try target(session, id)
    try await tree.retain(node)
  }

  /// Closes the agent and every agent below it, leaves first.
  public static func closeChild(_ session: Session, id: Int) throws {
    guard let tree = try session.leading().agents, let node = UInt32(exactly: id),
      tree.closeNode(node)
    else { throw UnknownChildError(id: id) }
  }

  /// Inbox messages without a request id bypass the admission log.
  static func messageChild(_ session: Session, id: Int, prompt: String, steer: Bool)
    throws
  {
    guard let tree = try session.leading().agents, let node = UInt32(exactly: id) else {
      throw UnknownChildError(id: id)
    }
    guard let reason = tree.message(node, prompt, steer: steer) else { return }
    if reason == "unknown" || reason == "self" { throw UnknownChildError(id: id) }
    throw ChildRefusedError(id: id, reason: reason)
  }

  private static func target(_ session: Session, _ id: Int) throws -> (AgentTree, UInt32) {
    guard let tree = try session.leading().agents, let node = UInt32(exactly: id), node != 0,
      tree.logs[node] != nil
    else { throw UnknownChildError(id: id) }
    return (tree, node)
  }

  /// Sends once per child and request id, which defaults to a random UUID. A steer joins a
  /// running turn and accepts only host completion.
  ///
  /// On a client with `remote`, the process that runs the session takes the prompt, so the device
  /// needs a network, and `completion` stays `host`. Open the agent's `sessionId` as a session to
  /// follow its turn.
  public static func sendChild(
    _ session: Session, id: Int, prompt: String, requestId: String? = nil, steer: Bool = false,
    completion: ChildCompletion = .host
  ) async throws -> Request {
    if try session.active().shared != nil, session.brain == nil {
      return try await session.askChild(
        id, prompt, requestId ?? randomUUID(), steer, completion.wire(hostOnly: steer))
    }
    let (tree, node) = try target(session, id)
    return try await tree.submit(node, prompt, requestId ?? randomUUID(), steer,
      completion: completion.wire(hostOnly: steer))
  }

  /// Reads an initial turn or a follow-up request.
  public static func getChildRequest(_ session: Session, id: Int, requestId: String) async throws
    -> Request?
  {
    let (tree, node) = try target(session, id)
    await tree.admitting.value
    return try await tree.load(node).get(requestId)
  }

  /// Waits until the child's log holds the outcome.
  public static func waitChild(_ session: Session, id: Int, requestId: String) async throws
    -> Request
  {
    let (tree, node) = try target(session, id)
    await tree.admitting.value
    while true {
      let log = try await tree.load(node)
      guard let request = log.get(requestId) else {
        throw RequestNotFoundError(requestId: requestId)
      }
      if request.result != nil { return request }
      await tree.changed.value
    }
  }

  /// Withdraws a queued prompt or cancels only the matching engine request.
  public static func cancelChild(_ session: Session, id: Int, requestId: String) async throws
    -> Request?
  {
    let (tree, node) = try target(session, id)
    return try await tree.cancel(node, requestId)
  }

  /// Reads a child's committed events in sequence order, even after the child closes.
  public static func childHistory(_ session: Session, id: Int, after: Int = 0, limit: Int = 100)
    async throws -> History
  {
    let (tree, node) = try target(session, id)
    guard let log = tree.logs[node] else { throw UnknownChildError(id: id) }
    return try await session.leading().page(log.id, after, limit, child: log)
  }

  /// The actions on agents below this session.
  @ZeptosActor public struct Child {
    fileprivate let session: Session

    public func close(id: Int) throws { try Session.closeChild(session, id: id) }
    public func cancel(id: Int, requestId: String) async throws -> Request? {
      try await Session.cancelChild(session, id: id, requestId: requestId)
    }
    public func create(
      parentId: Int = 0, requestId: String? = nil, prompt: String? = nil,
      mode: ChildMode = .background, completion: ChildCompletion? = nil, hand: String? = nil,
      model: String? = nil, provider: String? = nil
    ) async throws -> Tree.Node {
      try await Session.createChild(
        session, parentId: parentId, requestId: requestId, prompt: prompt, mode: mode,
        completion: completion, hand: hand, model: model, provider: provider)
    }
    public func get(id: Int, requestId: String) async throws -> Request? {
      try await Session.getChildRequest(session, id: id, requestId: requestId)
    }
    public func history(id: Int, after: Int = 0, limit: Int = 100) async throws -> History {
      try await Session.childHistory(session, id: id, after: after, limit: limit)
    }
    public func list(depth: Int? = nil) -> [Tree.Node] { Session.children(session, depth: depth) }
    /// Lists children after an exclusive id, optionally up to 500 at a time.
    public func list(after: Int = 0, depth: Int? = nil, limit: Int? = nil) throws -> [Tree.Node] {
      try Session.children(session, after: after, depth: depth, limit: limit)
    }
    public func retain(id: Int) async throws {
      try await Session.retainChild(session, id: id)
    }
    public func send(
      id: Int, prompt: String, requestId: String? = nil, steer: Bool = false,
      completion: ChildCompletion = .host
    ) async throws -> Request {
      try await Session.sendChild(
        session, id: id, prompt: prompt, requestId: requestId, steer: steer, completion: completion)
    }
    public func wait(id: Int, requestId: String) async throws -> Request {
      try await Session.waitChild(session, id: id, requestId: requestId)
    }
  }

  public var child: Child { Child(session: self) }
  public func tree() -> Tree { Session.tree(self) }
}

extension EventKey where Map == Session.EventMap, Value == Session.ChildEvent {
  /// A child's events in its own sequence order.
  public static var child: Self { .init("child") }
}

extension Tree.Node {
  /// Reads a node, also one that an earlier version wrote without a harness, model, or provider.
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      depth: try values.decode(Int.self, forKey: .depth),
      harness: try values.decodeIfPresent(String.self, forKey: .harness) ?? "",
      id: try values.decode(Int.self, forKey: .id),
      label: try values.decodeIfPresent(String.self, forKey: .label),
      mode: try values.decode(Session.ChildMode.self, forKey: .mode),
      model: try values.decodeIfPresent(String.self, forKey: .model) ?? "",
      parentId: try values.decodeIfPresent(Int.self, forKey: .parentId),
      prompt: try values.decode(String.self, forKey: .prompt),
      provider: try values.decodeIfPresent(String.self, forKey: .provider) ?? "",
      status: try values.decode(String.self, forKey: .status),
      sessionId: try values.decode(String.self, forKey: .sessionId))
  }
}
