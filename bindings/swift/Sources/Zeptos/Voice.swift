import CZeptos
import Foundation

/// A realtime voice in front of a session, as `Voice` in TypeScript: the user talks to the voice,
/// the voice hands each request to the session's agent, and it speaks the gist of the agent's
/// answer. Every decision comes from the static library's voice exports (`src/voice/wasm.zig`),
/// the Zig code the Zig SDK's `Voice` runs (`src/voice/conversation.zig`).
///
/// The app owns the audio and the connection to the voice model. `connect` opens the session with
/// the voice's provider, from `gptLive` or `gemini`, or the client's provider of the vendor. The
/// host relays each server event to `receive`, a closed connection to `disconnected`, and sends
/// each `send` event back. A delegation's words go to the session with `steer`, and the end of
/// the request that took them is spoken under its id. `wait` resolves with that answer.
///
/// Differences the language forces: TypeScript types `connect` by the provider's protocol, and
/// Swift returns one `Connected` whose fields the protocol fills. A voice's events are
/// `EventKey`s, as a session's are.
@ZeptosActor public final class Voice: Emitter<Voice.EventMap> {
  /// The events a voice emits.
  public enum EventMap {}

  /// Whether a voice still takes input.
  public enum Status: String, Sendable { case ended, open }

  /// Why a voice ended: the reason `session.closed` or `disconnected` gave, or `client_closed`.
  public struct Ended: Sendable, Equatable {
    public let reason: String
  }

  /// How the agent answered one or more delegations: its last assistant message, or why there is
  /// none.
  public struct Outcome: Sendable, Equatable {
    /// The request's last assistant message, or nil.
    public let answered: String?
    /// Why there is no answer, or nil.
    public let failed: String?
  }

  /// A voice vendor: the realtime model a voice speaks through, and the credentials `connect`
  /// reaches it with, from `gptLive` or `gemini`.
  public struct Provider: Sendable {
    /// The voice protocol: `gpt-live` or `gemini`.
    public let id: String
    /// The realtime model, or nil for the protocol's default.
    public let model: String?
    /// The base URL, credentials, and transport `connect` sends with, or nil to use the client's
    /// provider of the vendor: `openai` for GPT-Live, `google` for Gemini.
    public let provider: Zeptos.Provider?
  }

  /// The options of `create`.
  public struct CreateOptions: Sendable {
    /// The voice model's instructions, in place of zeptos's, which speak for a coding agent. On
    /// Gemini, zeptos's sentences about the `delegate` function follow them. The `voice()` plugin
    /// passes its own when this is unset. @default zeptos's coding-agent instructions
    public var instructions: String?
    /// The voice vendor. The `voice()` plugin passes its own when this is unset.
    /// @default gptLive()
    public var provider: Provider?
    /// The vendor's output voice, such as GPT-Live's `marin` or Gemini's `Kore`.
    public var voice: String?

    /// Creates the options.
    public init(instructions: String? = nil, provider: Provider? = nil, voice: String? = nil) {
      self.instructions = instructions
      self.provider = provider
      self.voice = voice
    }
  }

  /// What `connect` returns: GPT-Live's SDP answer, or Gemini's socket URL, token, and setup.
  public struct Connected: Sendable, Equatable {
    /// GPT-Live's SDP answer, which the app sets as its remote description.
    public let sdp: String?
    /// The first message the app sends on Gemini's socket, `{"setup":config}` as JSON text.
    public let setup: String?
    /// Gemini's one-use ephemeral token.
    public let token: String?
    /// Gemini's WebSocket URL, with the token as its `access_token` query.
    public let url: String?
  }

  /// The voice model delegated `id`. `prompt` is the user's words before it, or nil when none
  /// came, so it waits for the next request to end.
  public struct Delegated: Sendable, Equatable {
    public let id: String
    public let prompt: String?
  }

  /// A delegation's words reached the session as request `requestId`, or failed with `failed`.
  public struct Routed: Sendable, Equatable {
    public let failed: String?
    public let id: String
    public let prompt: String
    public let requestId: String?
  }

  /// An answer reached the delegations `ids`.
  public struct Settled: Sendable, Equatable {
    public let ids: [String]
    public let outcome: Outcome
  }

  /// GPT-Live reported an error. Its code may be nil.
  public struct LiveError: Sendable, Equatable {
    public let code: String?
    public let message: String
  }

  /// The session the voice hands requests to.
  public let session: Session
  /// The voice vendor the voice speaks through.
  public let provider: Provider
  /// The session config: the `session` GPT-Live's `connect` posts, or the `setup` of Gemini's
  /// first WebSocket message.
  public let config: JSON
  /// `open` until the voice ends.
  public private(set) var status: Status = .open

  private let core: VoiceCore.Owned
  private var outcomes: [String: Outcome] = [:]
  private var chain: Task<Void, Never>?
  private let ended = Future<Ended>()
  private var listeners: [Listener] = []

  private init(session: Session, provider: Provider, config: JSON, core: VoiceCore.Owned) {
    self.session = session
    self.provider = provider
    self.config = config
    self.core = core
  }

  /// GPT-Live through the client's `openai` provider, as `gptLive()` returns it.
  static let defaultProvider = Provider(id: "gpt-live", model: nil, provider: nil)

  /// Creates a voice in front of `session`, and queues the thread so far for the voice model.
  /// Returns once the voice listens to the session.
  public static func create(_ session: Session, _ options: CreateOptions = .init()) async throws
    -> Voice
  {
    let provider = options.provider ?? defaultProvider
    let request = JSON.object([
      ("dialect", .string(provider.id)), ("instructions", options.instructions.map { .string($0) }),
      ("model", provider.model.map { .string($0) }), ("voice", options.voice.map { .string($0) }),
    ])
    let config = try JSON.parse(try VoiceCore.call(request.text) { zv_session_config($0, $1) })
    guard let core = zv_open(provider.id == "gemini" ? 1 : 0) else {
      throw BaseError("The voice module is out of memory.")
    }
    let voice = Voice(
      session: session, provider: provider, config: config, core: VoiceCore.Owned(core))
    // Events published before the log is read wait here, so none slips between the two.
    var buffered: [Event] = []
    var buffering = true
    voice.listeners.append(
      session.on(.events) { [weak voice] batch in
        guard let voice else { return }
        if buffering {
          buffered += batch
          return
        }
        for event in batch {
          if let reduced = reduce(event) { voice.input(.object([("type", "event")] + reduced)) }
        }
      })
    voice.listeners.append(
      session.on(.status) { [weak voice] status in if status == .closed { voice?.detach() } })
    let history: [Event]
    do {
      history = try await readLog(session)
    } catch {
      voice.detach()
      voice.core.release()
      throw error
    }
    let last = history.last?.seq ?? -1
    for event in history {
      if let reduced = reduce(event) { voice.input(.object([("type", "history")] + reduced)) }
    }
    buffering = false
    for event in buffered where event.seq > last {
      if let reduced = reduce(event) { voice.input(.object([("type", "event")] + reduced)) }
    }
    buffered = []
    return voice
  }

  /// Queues one input. Inputs run one at a time, in order, and a route waits for its send, so
  /// the session's events for the request it starts step after its result.
  private func input(_ next: JSON) {
    let previous = chain
    chain = Task { @ZeptosActor in
      await previous?.value
      do {
        try await self.run(next)
      } catch {
        self.emit(.unexpected, Voice.reason(error))
      }
    }
  }

  private func detach() {
    for listener in listeners {
      session.off(.events, listener)
      session.off(.status, listener)
    }
    listeners = []
  }

  private func step(_ input: JSON) throws -> [JSON] {
    try JSON.parse(try VoiceCore.call(input.text) { zv_step(core.pointer, $0, $1) }).array ?? []
  }

  /// Carries out the actions of `next`, and of each route's result before the actions after it.
  private func run(_ next: JSON) async throws {
    if status == .ended {
      emit(.unexpected, "input after the voice session ended")
      return
    }
    // Each route's result steps before the actions that follow the route.
    var stack: [[JSON]] = [try step(next)]
    while !stack.isEmpty {
      if stack[stack.count - 1].isEmpty {
        stack.removeLast()
        continue
      }
      let action = stack[stack.count - 1].removeFirst()
      let text = { (key: String) in action[key]?.string }
      switch text("type") ?? "" {
      case "route":
        let id = text("id") ?? ""
        let routed: JSON
        do {
          let request = try await session.send(.init(prompt: text("prompt") ?? "", steer: true))
          routed = .object([
            ("type", "routed"), ("id", .string(id)), ("request_id", .string(request.requestId)),
          ])
        } catch {
          routed = .object([
            ("type", "routed"), ("id", .string(id)), ("failed", .string(Voice.reason(error))),
          ])
        }
        stack.append(try step(routed))
      case "send": emit(.send, text("event") ?? "")
      case "delegated": emit(.delegated, Delegated(id: text("id") ?? "", prompt: text("prompt")))
      case "routed":
        emit(
          .routed,
          Routed(
            failed: text("failed"), id: text("id") ?? "", prompt: text("prompt") ?? "",
            requestId: text("request_id")))
      case "settled":
        let outcome =
          text("outcome") == "answered"
          ? Outcome(answered: text("text") ?? "", failed: nil)
          : Outcome(answered: nil, failed: text("text") ?? "")
        let ids = (action["ids"]?.array ?? []).compactMap(\.string)
        for id in ids { outcomes[id] = outcome }
        emit(.settled, Settled(ids: ids, outcome: outcome))
      case "live_error":
        emit(.liveError, LiveError(code: text("code"), message: text("message") ?? ""))
      case "unexpected": emit(.unexpected, text("text") ?? "")
      default:
        status = .ended
        detach()
        core.release()
        let reason = Ended(reason: text("reason") ?? "")
        emit(.ended, reason)
        ended.resolve(reason)
      }
    }
  }

  /// Takes one server event: a GPT-Live data-channel message or a Gemini WebSocket message.
  public func receive(_ event: String) {
    input(.object([("type", "live"), ("json", .string(event))]))
  }

  /// Ends the voice because its connection closed, with the close's reason.
  public func disconnected(reason: String) {
    input(.object([("type", "disconnected"), ("reason", .string(reason))]))
  }

  /// Ends the voice. On GPT-Live the first call sends `session.close` and the voice ends at
  /// `session.closed`, and a second ends it at once. A Gemini voice ends at once. Returns the
  /// reason once the voice ends.
  @discardableResult
  public func close() async -> Ended {
    await closing().value
  }

  /// Queues the close at once, and returns the future of the reason.
  func closing() -> Future<Ended> {
    input(.object([("type", "close")]))
    return ended
  }

  /// Opens the voice model's session with the voice's provider, or the client's provider of the
  /// vendor. GPT-Live posts the `config` and the app's SDP offer to `POST /v1/live/sessions`.
  /// Gemini mints a one-use token locked to the `config` at `POST /v1beta/auth_tokens`. Throws
  /// `ProviderError` when neither provider is there or the one used is a ChatGPT plan, and
  /// `ConnectError` when the vendor refuses.
  public func connect(sdp: String? = nil) async throws -> Connected {
    let gemini = provider.id == "gemini"
    let vendor = gemini ? "google" : "openai"
    let fallback = session.client.providers.first { $0.id == vendor }
    guard let target = provider.provider ?? fallback, !target.plan
    else { throw ProviderError() }
    // Wire order, as the Zig SDK writes it: Gemini's token takes one use, locked to the setup.
    let body: JSON =
      gemini
      ? .object([("uses", .number(1)), ("bidiGenerateContentSetup", config)])
      : .object([
        ("session", config),
        ("transport", .object([("sdp", sdp.map { .string($0) }), ("type", "webrtc")])),
      ])
    var request = Transport.Request(
      body: Array(body.text.utf8), headers: Headers([("content-type", "application/json")]),
      method: "POST", session: session.id, signal: AbortController().signal,
      url: target.baseUrl + (gemini ? "/auth_tokens" : "/live/sessions"))
    for (name, value) in try await target.headers?(request) ?? [] {
      request.headers.set(name, value)
    }
    let response = try await target.transport.request(request)
    var bytes: [UInt8] = []
    while let chunk = try await response.body?.read() { bytes += chunk }
    let text = String(decoding: bytes, as: UTF8.self)
    if !response.ok { throw ConnectError(details: text, status: response.status) }
    let answer = try? JSON.parse(text)
    let opened = gemini ? answer?["name"]?.string : answer?["transport"]?["sdp"]?.string
    guard let opened, !opened.isEmpty else {
      throw ConnectError(details: text, status: response.status)
    }
    if !gemini { return Connected(sdp: opened, setup: nil, token: nil, url: nil) }
    return Connected(
      sdp: nil, setup: JSON.object([("setup", config)]).text, token: opened,
      url: Voice.socketUrl(target.baseUrl, opened))
  }

  /// Gemini's WebSocket URL for `token`: `baseUrl`'s origin on `ws` or `wss`, and the socket path.
  static func socketUrl(_ baseUrl: String, _ token: String) -> String {
    let url = URLComponents(string: baseUrl)
    let scheme = url?.scheme == "http" ? "ws" : "wss"
    let host = (url?.host ?? "") + (url?.port.map { ":\($0)" } ?? "")
    // `encodeURIComponent` keeps letters, digits, and `-_.!~*'()`.
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.!~*'()")
    let encoded = token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
    return "\(scheme)://\(host)/ws/google.ai.generativelanguage.v1beta.GenerativeService."
      + "BidiGenerateContentConstrained?access_token=\(encoded)"
  }

  /// Returns the answer to delegation `id` once it settles, at once when it already has. Throws
  /// `EndedError` if the voice ends first.
  public func wait(id: String) async throws -> Outcome {
    if let settled = outcomes[id] { return settled }
    if status == .ended { throw EndedError() }
    let done = Future<Outcome?>()
    let onSettled = on(.settled) { event in
      if event.ids.contains(id) { done.resolve(event.outcome) }
    }
    let onEnded = on(.ended) { _ in done.resolve(nil) }
    let outcome = await done.value
    off(.settled, onSettled)
    off(.ended, onEnded)
    guard let outcome else { throw EndedError() }
    return outcome
  }

  /// The session's log so far, once every event published is in it.
  static func readLog(_ session: Session) async throws -> [Event] {
    await session.writing.value
    var events: [Event] = []
    while true {
      let rows = try await session.client.store.read("log/\(session.id)", events.count, 256)
      for row in rows { events.append(Event.fromWire((try? JSON.parse(row)) ?? .object([]))) }
      if rows.count < 256 { return events }
    }
  }

  /// The core's view of a session event, or nil for one it does not read.
  static func reduce(_ event: Event) -> [(String, JSON?)]? {
    let request: (String, JSON?) = ("request_id", .string(event.requestId))
    switch event.payload {
    case let .inputAccepted(input):
      if input.kind == "steer" {
        return [("kind", "steered"), request, ("from", .string(input.requestId ?? ""))]
      }
      return [("kind", "prompt"), request, ("text", .string(input.input))]
    case .runStarted: return [("kind", "started"), request]
    case let .assistantMessage(text):
      return [("kind", "message"), request, ("text", .string(text.text))]
    case let .toolCall(_, _, _, tool): return [("kind", "tool"), request, ("tool", .string(tool))]
    case .runCompleted: return [("kind", "completed"), request]
    case let .runFailed(error, _, _):
      return [("kind", "failed"), request, ("reason", .string(error.message))]
    case let .result(steered):
      return steered ? nil : [("kind", "failed"), request, ("reason", "cancelled")]
    default: return nil
    }
  }

  /// A failed send's reason: the engine's status code, or the message.
  static func reason(_ error: Error) -> String {
    if let error = error as? Session.CommandError { return error.code }
    return describe(error)
  }

  /// Thrown by `connect` when the voice vendor refuses the session, or answers without an SDP or
  /// a token.
  public struct ConnectError: ZeptosError {
    public let name = "Voice.ConnectError"
    public let details: String
    /// The vendor's HTTP status.
    public let status: Int
    public var shortMessage: String { "The voice vendor refused the session (\(status))." }
  }

  /// Thrown by `wait` when the voice ends before the delegation settles.
  public struct EndedError: ZeptosError {
    public let name = "Voice.EndedError"
    public let shortMessage = "The voice ended."
  }

  /// Thrown by `connect` when neither the voice's provider nor the client has the vendor's
  /// credentials on an API key.
  public struct ProviderError: ZeptosError {
    public let name = "Voice.ProviderError"
    public let shortMessage =
      "The voice needs a key: `gptLive({ apiKey })` or an `openai` provider for GPT-Live, "
      + "`gemini({ apiKey })` or a `google` provider for Gemini."
  }
}

/// The calls into the library's voice exports, each passing its text in and copying the result
/// out.
enum VoiceCore {
  /// A conversation the voice owns, freed once: when the voice ends, or when it is released
  /// before it ends.
  final class Owned: @unchecked Sendable {
    let pointer: OpaquePointer
    private var open = true

    init(_ pointer: OpaquePointer) { self.pointer = pointer }

    func release() {
      if !open { return }
      open = false
      zv_close(pointer)
    }

    deinit { release() }
  }

  static func call(
    _ text: String, _ body: (UnsafePointer<UInt8>?, UInt32) -> OpaquePointer?
  ) throws -> String {
    let bytes = Array(text.utf8)
    let result = bytes.withUnsafeBufferPointer { body($0.baseAddress, UInt32($0.count)) }
    guard let result else { throw BaseError("The voice module is out of memory.") }
    defer { zv_result_free(result) }
    let buffer = UnsafeBufferPointer(
      start: zv_result_ptr(result), count: Int(zv_result_len(result)))
    return String(decoding: buffer, as: UTF8.self)
  }
}

extension EventKey where Map == Voice.EventMap, Value == Voice.Delegated {
  /// The voice model delegated a request.
  public static var delegated: Self { .init("delegated") }
}

extension EventKey where Map == Voice.EventMap, Value == Voice.Ended {
  /// The voice ended, with the reason `session.closed` or `disconnected` gave, or
  /// `client_closed` after the `close` that ends it.
  public static var ended: Self { .init("ended") }
}

extension EventKey where Map == Voice.EventMap, Value == String {
  /// A client event to send to the voice model, as JSON text.
  public static var send: Self { .init("send") }
  /// An input the voice cannot use, such as one after it ended.
  public static var unexpected: Self { .init("unexpected") }
}

extension EventKey where Map == Voice.EventMap, Value == Voice.LiveError {
  /// GPT-Live reported an error.
  public static var liveError: Self { .init("liveError") }
}

extension EventKey where Map == Voice.EventMap, Value == Voice.Routed {
  /// A delegation's words reached the session.
  public static var routed: Self { .init("routed") }
}

extension EventKey where Map == Voice.EventMap, Value == Voice.Settled {
  /// An answer reached delegations.
  public static var settled: Self { .init("settled") }
}

/// Types of `gptLive`.
public enum GptLive {
  /// The options of `gptLive`.
  public struct Options: Sendable {
    /// The OpenAI API key sent as a bearer token. @default the client's `openai` provider's
    public var apiKey: Credential?
    /// The API base URL that `/live/sessions` is appended to.
    /// @default 'https://api.openai.com/v1' with `apiKey`, else the client's `openai` provider's
    public var baseUrl: String?
    /// The GPT-Live model. @default 'gpt-live-1.1'
    public var model: String?
    /// Sends the session request, with `apiKey` or `baseUrl`. @default http()
    public var transport: Transport?

    /// Creates the options.
    public init(
      apiKey: Credential? = nil, baseUrl: String? = nil, model: String? = nil,
      transport: Transport? = nil
    ) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.model = model
      self.transport = transport
    }
  }
}

/// GPT-Live, as `gptLive()` in `zeptos/voices`: the voice speaks over WebRTC, and `connect`
/// trades the app's SDP offer for an answer. Without `apiKey` or `baseUrl` it uses the client's
/// `openai` provider.
public func gptLive(_ options: GptLive.Options = .init()) -> Voice.Provider {
  let own = options.apiKey != nil || options.baseUrl != nil
  return Voice.Provider(
    id: "gpt-live", model: options.model,
    provider: own
      ? openai(
        .init(apiKey: options.apiKey, baseUrl: options.baseUrl, transport: options.transport))
      : nil)
}

/// Types of `gemini`.
public enum Gemini {
  /// The options of `gemini`.
  public struct Options: Sendable {
    /// The Gemini API key, sent as `x-goog-api-key` to mint each session's ephemeral token.
    /// @default the client's `google` provider's
    public var apiKey: Credential?
    /// The API base URL that `/auth_tokens` is appended to, used with `apiKey`. Its origin also
    /// names the WebSocket. @default 'https://generativelanguage.googleapis.com/v1beta'
    public var baseUrl: String?
    /// The Gemini Live model. @default 'gemini-4-live'
    public var model: String?
    /// Sends the token request, with `apiKey`. @default http()
    public var transport: Transport?

    /// Creates the options.
    public init(
      apiKey: Credential? = nil, baseUrl: String? = nil, model: String? = nil,
      transport: Transport? = nil
    ) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.model = model
      self.transport = transport
    }
  }
}

/// Gemini Live, as `gemini()` in `zeptos/voices`: `connect` mints a one-use ephemeral token, and
/// the app opens a WebSocket with it and sends the setup first. Without `apiKey` it uses the
/// client's `google` provider.
public func gemini(_ options: Gemini.Options = .init()) -> Voice.Provider {
  guard let apiKey = options.apiKey else {
    return Voice.Provider(id: "gemini", model: options.model, provider: nil)
  }
  let provider = Provider.from(
    baseUrl: options.baseUrl ?? "https://generativelanguage.googleapis.com/v1beta", id: "google",
    transport: options.transport ?? http(),
    headers: { _ in [("x-goog-api-key", try await apiKey.resolve())] })
  return Voice.Provider(id: "gemini", model: options.model, provider: provider)
}

/// Types of `voice`.
public enum VoicePlugin {
  /// The options of `voice`.
  public struct Options: Sendable {
    /// The instructions of each voice that names none, in place of zeptos's coding-agent ones.
    /// @default zeptos's coding-agent instructions
    public var instructions: String?
    /// The voice vendor of each voice that names none. @default gptLive()
    public var provider: Voice.Provider?

    /// Creates the options.
    public init(instructions: String? = nil, provider: Voice.Provider? = nil) {
      self.instructions = instructions
      self.provider = provider
    }
  }

  /// The actions `voice()` adds to each session, which `session.actions("voice")` returns.
  @ZeptosActor public final class Actions: Sendable {
    private weak var session: Session?
    private let fallback: Options

    fileprivate init(session: Session, fallback: Options) {
      self.session = session
      self.fallback = fallback
    }

    /// Creates a voice in front of the session. Same as `Voice.create`.
    public func create(_ options: Voice.CreateOptions = .init()) async throws -> Voice {
      guard let session else { throw BaseError("The session is gone.") }
      return try await Voice.create(
        session,
        .init(
          instructions: options.instructions ?? fallback.instructions,
          provider: options.provider ?? fallback.provider, voice: options.voice))
    }
  }
}

/// Voices in front of each session, as `voice()` in `zeptos/plugins`: adds
/// `session.actions("voice", as: VoicePlugin.Actions.self)`, whose `create` makes a voice with
/// `options.provider` and `options.instructions` when it names none.
public func voice(_ options: VoicePlugin.Options = .init()) -> Plugin {
  Plugin.from(
    id: "voice",
    actions: { context in VoicePlugin.Actions(session: context.session, fallback: options) })
}
