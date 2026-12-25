/// A session's inbox across processes that share a store, as `Inbox` in TypeScript. A session
/// that holds its lease serves the messages any process sends it, as `zeptos exec` serves `zeptos send`.
public enum Inbox {
  /// The options of `send`.
  public struct SendOptions: Sendable {
    /// An agent of the session's tree to send to, by id. @default the session itself
    public var agent: Int?
    /// Images and PDFs sent with the prompt, as `Session.send` takes them. Not with `agent`.
    public var attachments: [Session.Attachment]
    /// The app's own data on the prompt, as `Session.send` takes it. Not with `agent`.
    public var meta: JSON?
    /// The prompt's text.
    public var prompt: String
    /// The request's id. Omit it for an untracked agent message or a random root id.
    public var requestId: String?
    /// The session to send to.
    public var sessionId: String
    /// Stops waiting for the answer.
    public var signal: AbortSignal?
    /// Steers the prompt into the running request. @default false
    public var steer: Bool?

    /// Creates the options.
    public init(
      agent: Int? = nil, attachments: [Session.Attachment] = [], meta: JSON? = nil,
      prompt: String, requestId: String? = nil, sessionId: String,
      signal: AbortSignal? = nil, steer: Bool? = nil
    ) {
      self.agent = agent
      self.attachments = attachments
      self.meta = meta
      self.prompt = prompt
      self.requestId = requestId
      self.sessionId = sessionId
      self.signal = signal
      self.steer = steer
    }
  }

  /// Sends a prompt to session `options.sessionId` through `client`'s store and returns its
  /// owner's answer, such as `queued`, `steered`, `existing`, or `unowned` when no process holds
  /// the session's lease.
  @ZeptosActor public static func send(_ client: Client, _ options: SendOptions) async throws
    -> String
  {
    if options.agent != nil && (!options.attachments.isEmpty || options.meta != nil) {
      return "invalid-command"
    }
    let files: [JSON] = options.attachments.map { file in
      .object([
        ("media_type", .string(file.mediaType)), ("data", .string(file.data)),
        ("name", .string(file.name ?? "")),
      ])
    }
    let text = JSON.string(options.prompt)
    let steer = JSON.bool(options.steer ?? false)
    let command: JSON
    if let agent = options.agent {
      command = .object([
        ("type", "agent"), ("agent", .number(Double(agent))),
        ("request_id", options.requestId.map { .string($0) }), ("text", text), ("steer", steer),
      ])
    } else {
      command = .object([
        ("type", "send"), ("request_id", .string(options.requestId ?? randomUUID())),
        ("text", text), ("steer", steer), ("attachments", files.isEmpty ? nil : .array(files)),
        ("meta", options.meta),
      ])
    }
    return try await InboxCore.send(
      command: command.text, sessionId: options.sessionId, signal: options.signal,
      store: client.store)
  }

  /// The options of `cancel` and `steer`.
  public struct RequestOptions: Sendable {
    /// The request to act on.
    public var requestId: String
    /// The session to send to.
    public var sessionId: String
    /// Stops waiting for the answer.
    public var signal: AbortSignal?

    /// Creates the options.
    public init(requestId: String, sessionId: String, signal: AbortSignal? = nil) {
      self.requestId = requestId
      self.sessionId = sessionId
      self.signal = signal
    }
  }

  /// Cancels request `options.requestId` of the session another process holds, as
  /// `session.cancel` does on the owner, and returns the owner's answer, `cancelled` or
  /// `not-queued`, or `unowned`, `withdrawn`, or `lost` once no process holds the lease.
  @ZeptosActor public static func cancel(_ client: Client, _ options: RequestOptions) async throws
    -> String
  {
    try await request(client, "cancel", options)
  }

  /// Steers queued request `options.requestId` into the running turn of the session another
  /// process holds, as `session.steer` does on the owner, and returns `steered`, `not-queued`,
  /// `not-running`, or `queue-full`, or `unowned`, `withdrawn`, or `lost` once no process holds
  /// the lease.
  @ZeptosActor public static func steer(_ client: Client, _ options: RequestOptions) async throws
    -> String
  {
    try await request(client, "steer", options)
  }

  /// The options of `move`.
  public struct MoveOptions: Sendable {
    /// The queued request it starts right before. Nil puts it at the back.
    public var before: String?
    /// The queued request to move.
    public var requestId: String
    /// The session to send to.
    public var sessionId: String
    /// Stops waiting for the answer.
    public var signal: AbortSignal?

    /// Creates the options.
    public init(
      before: String? = nil, requestId: String, sessionId: String, signal: AbortSignal? = nil
    ) {
      self.before = before
      self.requestId = requestId
      self.sessionId = sessionId
      self.signal = signal
    }
  }

  /// Moves queued request `options.requestId` of the session another process holds right before
  /// queued request `options.before`, or to the back without it, as `session.move` does on the
  /// owner, and returns `moved` or `not-queued`, or `unowned`, `withdrawn`, or `lost` once no
  /// process holds the lease. The same move again changes nothing, so a resend after `lost` is
  /// safe.
  @ZeptosActor public static func move(_ client: Client, _ options: MoveOptions) async throws
    -> String
  {
    var fields: [(String, JSON?)] = [("type", "move"), ("request_id", .string(options.requestId))]
    if let before = options.before { fields.append(("before", .string(before))) }
    return try await InboxCore.send(
      command: JSON.object(fields).text, sessionId: options.sessionId, signal: options.signal,
      store: client.store)
  }

  @ZeptosActor private static func request(
    _ client: Client, _ type: String, _ options: RequestOptions
  ) async throws -> String {
    let command: JSON = .object([
      ("type", .string(type)), ("request_id", .string(options.requestId)),
    ])
    return try await InboxCore.send(
      command: command.text, sessionId: options.sessionId, signal: options.signal,
      store: client.store)
  }
}
