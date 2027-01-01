import Foundation

/// A model vendor a session sends requests to, as `Provider` in TypeScript: its base URL, the
/// headers that carry its credentials, and the transport its requests go through. The engine
/// names each request's path, and the provider adds the base URL.
public struct Provider: Sendable {
  /// The URL each request's path follows.
  public let baseUrl: String
  /// The harness that runs the provider's models when neither the caller nor `route` names one.
  /// Nil is `claude`.
  public let harness: String?
  /// The headers of each request, such as its credentials. Nil adds none.
  public let headers: (@ZeptosActor @Sendable (Transport.Request) async throws -> [(String, String)])?
  /// The provider's id, which `Session.CreateOptions.provider` names.
  public let id: String
  /// Holds this provider's requests after a throttled answer. Nil shares one per client.
  public let limiter: Limiter?
  /// The ids of the models the provider lists. A lead whose agents may run on several providers
  /// reads them, so it can name one. Nil lists none, and a lead must know their names.
  public let models: (@Sendable () -> [String])?
  /// Picks the harness, base URL, and context window of a model, on a harness when the caller names
  /// one. Returns nil when the provider does not serve the harness's protocol, or serves it to
  /// another harness. A session on a provider with it needs a model. Nil runs `harness` at
  /// `baseUrl`.
  public let route: (@Sendable (_ model: String, _ harness: String?) -> Route?)?
  /// A model's list price, as `Model.price` writes it, or nil when it is unknown. Each finished
  /// request's usage then holds its cost.
  public let price: (@Sendable (_ model: String) -> String?)?
  /// Whether the provider signs in with a subscription plan, which the engine's requests name.
  public let plan: Bool
  /// How requests reach the vendor.
  public let transport: Transport

  /// A provider of these fields, as `Provider.from` returns its argument.
  public static func from(
    baseUrl: String, id: String, transport: Transport,
    harness: String? = nil,
    headers: (@ZeptosActor @Sendable (Transport.Request) async throws -> [(String, String)])? = nil,
    limiter: Limiter? = nil, models: (@Sendable () -> [String])? = nil, plan: Bool = false,
    price: (@Sendable (_ model: String) -> String?)? = nil,
    route: (@Sendable (_ model: String, _ harness: String?) -> Route?)? = nil
  ) -> Provider {
    Provider(
      baseUrl: baseUrl, harness: harness, headers: headers, id: id, limiter: limiter,
      models: models, route: route, price: price, plan: plan, transport: transport)
  }

  /// The provider with its requests at `baseUrl`.
  func at(_ baseUrl: String) -> Provider {
    Provider(
      baseUrl: baseUrl, harness: harness, headers: headers, id: id, limiter: limiter,
      models: models, route: route, price: price, plan: plan, transport: transport)
  }

  /// The wire protocols the engine speaks.
  public enum WireProtocol: String, Sendable {
    case anthropicMessages = "anthropic-messages"
    case geminiInteractions = "gemini-interactions"
    case openaiChatCompletions = "openai-chat-completions"
    case openaiResponses = "openai-responses"

    /// The protocol `harness` speaks.
    init(harness: String) {
      switch harness {
      case "codex", "grok": self = .openaiResponses
      case "gemini": self = .geminiInteractions
      case "generic": self = .openaiChatCompletions
      default: self = .anthropicMessages
      }
    }
  }

  /// Where a session sends a model's requests.
  public struct Route: Sendable {
    /// The base URL that serves the harness's protocol.
    public let baseUrl: String
    /// The model's context window in tokens, or nil when the provider does not say.
    public let contextWindow: Int?
    /// The harness that runs the model.
    public let harness: String

    /// Creates the route.
    public init(baseUrl: String, contextWindow: Int? = nil, harness: String) {
      self.baseUrl = baseUrl
      self.contextWindow = contextWindow
      self.harness = harness
    }
  }

  /// What a definition knows of one model.
  public struct Model: Sendable {
    /// The context window in tokens, at which a long session compacts.
    public var contextWindow: Int?
    /// Dollars for a million tokens of input, output, cache reads, and cache writes, such as
    /// `4/20/0.2/5`. A cache price left out is the input's. `2/10>272000:4/15` charges the second
    /// prices for a call whose input passes 272,000 tokens.
    public var price: String?
    /// The protocol the model answers on. Nil is the provider's default.
    public var wireProtocol: WireProtocol?

    /// Creates the model.
    public init(
      contextWindow: Int? = nil, price: String? = nil, wireProtocol: WireProtocol? = nil
    ) {
      self.contextWindow = contextWindow
      self.price = price
      self.wireProtocol = wireProtocol
    }
  }

  /// A provider as data: its id, its base URL, and the protocols and models it serves.
  public struct Definition: Sendable {
    /// The name a session picks the provider by.
    public var id: String
    /// The URL the engine's request path is appended to: `/chat/completions`, `/responses`,
    /// `/v1/messages`, or `/interactions`.
    public var baseUrl: String
    /// The protocol `baseUrl` serves.
    public var wireProtocol: WireProtocol
    /// The base URLs of the other protocols the provider serves.
    public var endpoints: [WireProtocol: String]
    /// The harness whose requests the provider's Responses API takes, `codex` or `grok`.
    public var responsesHarness: String
    /// What is known of the models, by id.
    public var models: [String: Model]
    /// More models, one a line, as the generated providers list them: the id, the context window,
    /// `chat`, `interactions`, `messages`, or `responses` when it is not the provider's
    /// `wireProtocol`, and the price.
    var modelLines = ""

    /// Creates the definition.
    public init(
      id: String, baseUrl: String, wireProtocol: WireProtocol = .openaiChatCompletions,
      endpoints: [WireProtocol: String] = [:], responsesHarness: String = "codex",
      models: [String: Model] = [:]
    ) {
      self.id = id
      self.baseUrl = baseUrl
      self.wireProtocol = wireProtocol
      self.endpoints = endpoints
      self.responsesHarness = responsesHarness
      self.models = models
    }

    init(
      id: String, baseUrl: String, wireProtocol: WireProtocol = .openaiChatCompletions,
      endpoints: [WireProtocol: String] = [:], responsesHarness: String = "codex",
      modelLines: String
    ) {
      self.init(
        id: id, baseUrl: baseUrl, wireProtocol: wireProtocol, endpoints: endpoints,
        responsesHarness: responsesHarness)
      self.modelLines = modelLines
    }

    /// The harness that runs a model on `spoken`.
    func harness(_ spoken: WireProtocol) -> String {
      switch spoken {
      case .anthropicMessages: return "claude"
      case .geminiInteractions: return "gemini"
      case .openaiChatCompletions: return "generic"
      case .openaiResponses: return responsesHarness
      }
    }

    /// The ids of the known models, sorted, as `Definition.list` in `bindings/zig/core/catalog.zig`.
    func list() -> [String] { (Array(models.keys) + Definition.list(modelLines)).sorted() }

    /// The ids in `lines`, sorted.
    static func list(_ lines: String) -> [String] {
      lines.utf8.split(separator: UInt8(ascii: "\n"))
        .map { String(decoding: $0.prefix { $0 != UInt8(ascii: " ") }, as: UTF8.self) }.sorted()
    }

    /// What the definition knows of the model `id`.
    func model(_ id: String) -> Model? {
      models[id] ?? Definition.find(modelLines, id)
    }

    /// What `lines` say of the model `id`, as `readModel` in `bindings/zig/core/catalog.zig` reads a line.
    static func find(_ lines: String, _ id: String) -> Model? {
      // The lines are ASCII, and comparing bytes keeps a search of 300 lines under 0.1 ms.
      let wanted = Array(id.utf8) + [UInt8(ascii: " ")]
      for line in lines.utf8.split(separator: UInt8(ascii: "\n"))
      where line.starts(with: wanted) {
        let parts = line.dropFirst(wanted.count).split(separator: UInt8(ascii: " "))
          .map { String(decoding: $0, as: UTF8.self) }
        let window = Int(parts[0]) ?? 0
        return Model(
          contextWindow: window > 0 ? window : nil,
          // Only a price holds a slash.
          price: parts.dropFirst().first { $0.contains("/") },
          wireProtocol: parts.count > 1 ? words[parts[1]] : nil)
      }
      return nil
    }

    private static let words: [String: WireProtocol] = [
      "chat": .openaiChatCompletions, "interactions": .geminiInteractions,
      "messages": .anthropicMessages, "responses": .openaiResponses,
    ]

    /// The URL that serves `served` when `own` replaces `baseUrl`. A protocol the vendor serves at
    /// another path moves with it, and an `own` of another shape serves every protocol.
    func rebase(_ own: String, _ served: String) -> String {
      let from = baseUrl.split(separator: "/", omittingEmptySubsequences: false)
      let to = served.split(separator: "/", omittingEmptySubsequences: false)
      var shared = 0
      while shared < from.count, shared < to.count, from[shared] == to[shared] { shared += 1 }
      let ending = from[shared...].map { "/" + $0 }.joined()
      guard own.hasSuffix(ending) else { return own }
      return own.dropLast(ending.count) + to[shared...].map { "/" + $0 }.joined()
    }
  }

  /// The options of a function `define` returns.
  public struct Options: Sendable {
    /// The API key, sent as a bearer token, as `x-api-key` on the Messages protocol, or as
    /// `x-goog-api-key` on Interactions.
    public var apiKey: Credential?
    /// Replaces the base URL of the provider's default protocol, such as a proxy.
    public var baseUrl: String?
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(apiKey: Credential? = nil, baseUrl: String? = nil, transport: Transport? = nil) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.transport = transport
    }
  }

  /// `Options` for a base URL that names a value of the caller's account.
  public struct HostedOptions: Sendable {
    /// The API key, sent as a bearer token, as `x-api-key` on the Messages protocol, or as
    /// `x-goog-api-key` on Interactions.
    public var apiKey: Credential?
    /// The base URL with the account's values in place of its `${NAME}` parts.
    public var baseUrl: String
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(apiKey: Credential? = nil, baseUrl: String, transport: Transport? = nil) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.transport = transport
    }

    var options: Options { Options(apiKey: apiKey, baseUrl: baseUrl, transport: transport) }
  }

  /// Returns a provider's function from its definition, as `Provider.define` in TypeScript. A
  /// session on such a provider runs a model on the harness of the protocol its definition names.
  public static func define(_ definition: Definition) -> @Sendable (Options) -> Provider {
    { options in
      let apiKey = options.apiKey
      return Provider.from(
        baseUrl: options.baseUrl ?? definition.baseUrl, id: definition.id,
        transport: options.transport ?? http(),
        headers: { request in
          guard let key = try await apiKey?.resolve(), !key.isEmpty else { return [] }
          // Only Messages and Interactions have these paths, and each takes the key in its own
          // header.
          let path = request.url.prefix { $0 != "?" }
          if path.hasSuffix("/v1/messages") { return [("x-api-key", key)] }
          if path.hasSuffix("/interactions") { return [("x-goog-api-key", key)] }
          return [("authorization", "Bearer \(key)")]
        },
        models: { definition.list() },
        price: { model in definition.model(model)?.price },
        route: { model, harness in
          let known = definition.model(model)
          let spoken =
            harness.map(WireProtocol.init(harness:)) ?? known?.wireProtocol ?? definition.wireProtocol
          guard
            let served = spoken == definition.wireProtocol
              ? definition.baseUrl : definition.endpoints[spoken]
          else { return nil }
          let own = definition.harness(spoken)
          if spoken == .openaiResponses, let harness, harness != own { return nil }
          return Route(
            baseUrl: options.baseUrl.map { definition.rebase($0, served) } ?? served,
            contextWindow: known?.contextWindow, harness: harness ?? own)
        })
    }
  }

  /// Reads the list prices in `lines`. A subscription charges nothing for each token.
  static func listPrice(_ lines: String, plan: Bool) -> (@Sendable (String) -> String?)? {
    if plan { return nil }
    return { model in Definition.find(lines, model)?.price }
  }

  /// Holds requests after a throttled answer, as `Provider.Limiter`.
  public struct Limiter: Sendable {
    /// Holds later requests for `ms` milliseconds, at most 60 s.
    public let hold: @ZeptosActor @Sendable (Double) -> Void
    /// Waits until the hold ends, or `signal` aborts.
    public let ready: @ZeptosActor @Sendable (AbortSignal) async -> Void
  }

  /// A limiter that holds requests until the latest Retry-After passes, plus a random share of a
  /// quarter of the wait, so sessions that wait together do not retry in lockstep.
  @ZeptosActor public static func limiter() -> Limiter {
    let state = LimiterState()
    return Limiter(
      hold: { ms in state.until = max(state.until, monotonicMs() + min(ms, 60_000)) },
      ready: { signal in
        let left = state.until - monotonicMs()
        if left <= 0 || signal.aborted { return }
        let share = Double(UInt16.random(in: .min ... .max)) / 65_536
        let done = Future<Void>()
        let timer = Timer(ms: left + (left / 4) * share) { done.resolve(()) }
        let token = signal.onAbort { done.resolve(()) }
        await done.value
        timer.cancel()
        signal.removeListener(token)
      })
  }
}

@ZeptosActor private final class LimiterState {
  var until: Double = 0
}

/// A credential that is a fixed string or a function that returns one, as an `apiKey` option.
public enum Credential: Sendable, ExpressibleByStringLiteral {
  case value(String)
  case function(@ZeptosActor @Sendable () async throws -> String)

  public init(stringLiteral value: String) { self = .value(value) }

  @ZeptosActor func resolve() async throws -> String {
    switch self {
    case let .value(text): return text
    case let .function(read): return try await read()
    }
  }
}

/// Types of `anthropic`.
public enum Anthropic {
  /// The options of `anthropic`.
  public struct Options: Sendable {
    /// The API key, sent as `x-api-key`.
    public var apiKey: Credential?
    /// The base URL. @default 'https://api.anthropic.com'
    public var baseUrl: String?
    /// Returns a Claude subscription's access token, sent as a bearer token in place of the key.
    public var plan: (@ZeptosActor @Sendable () async throws -> String)?
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(
      apiKey: Credential? = nil, baseUrl: String? = nil,
      plan: (@ZeptosActor @Sendable () async throws -> String)? = nil, transport: Transport? = nil
    ) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.plan = plan
      self.transport = transport
    }
  }
}

/// Anthropic's Messages API, which the `claude` and `plain` harnesses send to.
public func anthropic(_ options: Anthropic.Options = .init()) -> Provider {
  let plan = options.plan
  let apiKey = options.apiKey
  return Provider.from(
    baseUrl: options.baseUrl ?? "https://api.anthropic.com", id: "anthropic",
    transport: options.transport ?? http(),
    headers: { _ in
      if let plan { return [("authorization", "Bearer \(try await plan())")] }
      guard let key = try await apiKey?.resolve(), !key.isEmpty else { return [] }
      return [("x-api-key", key)]
    }, models: { Provider.Definition.list(anthropicModels) }, plan: plan != nil,
    price: Provider.listPrice(anthropicModels, plan: plan != nil))
}

/// Types of `openai`.
public enum OpenAI {
  /// The options of `openai`.
  public struct Options: Sendable {
    /// The API key, sent as a bearer token.
    public var apiKey: Credential?
    /// The base URL. @default 'https://api.openai.com/v1', or ChatGPT's Codex endpoint with `plan`
    public var baseUrl: String?
    /// Returns a ChatGPT subscription's credentials, sent in place of the key.
    public var plan: (@ZeptosActor @Sendable () async throws -> Credentials)?
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(
      apiKey: Credential? = nil, baseUrl: String? = nil,
      plan: (@ZeptosActor @Sendable () async throws -> Credentials)? = nil,
      transport: Transport? = nil
    ) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.plan = plan
      self.transport = transport
    }
  }

  /// A ChatGPT subscription's credentials.
  public struct Credentials: Sendable {
    /// The access token.
    public let accessToken: String
    /// The ChatGPT account id.
    public let accountId: String

    /// Creates the credentials.
    public init(accessToken: String, accountId: String) {
      self.accessToken = accessToken
      self.accountId = accountId
    }
  }

  /// `body` framed as one zstd frame of raw blocks, which Codex's endpoint reads as Codex CLI
  /// sends it (`zstd` in `providers/openai.ts`).
  static func zstd(_ body: [UInt8]) -> [UInt8] {
    let block = 128 << 10
    var out: [UInt8] = [0x28, 0xb5, 0x2f, 0xfd, 0x00, 7 << 3]
    var at = 0
    while true {
      let size = min(body.count - at, block)
      let last = at + size == body.count
      let header = (size << 3) | (last ? 1 : 0)
      out += [UInt8(header & 0xff), UInt8((header >> 8) & 0xff), UInt8((header >> 16) & 0xff)]
      out += body[at..<at + size]
      at += size
      if last { return out }
    }
  }
}

/// OpenAI's Responses API, which the `codex` harness sends to.
public func openai(_ options: OpenAI.Options = .init()) -> Provider {
  let plan = options.plan
  let apiKey = options.apiKey
  let transport = options.transport ?? http()
  return Provider.from(
    baseUrl: options.baseUrl
      ?? (plan != nil ? "https://chatgpt.com/backend-api/codex" : "https://api.openai.com/v1"),
    id: "openai",
    transport: plan == nil
      ? transport
      : Transport.from(type: "http") { request in
        var framed = request
        framed.body = OpenAI.zstd(request.body)
        return try await transport.request(framed)
      },
    harness: "codex",
    headers: { _ in
      if let plan {
        let credentials = try await plan()
        return [
          ("authorization", "Bearer \(credentials.accessToken)"),
          ("chatgpt-account-id", credentials.accountId), ("content-encoding", "zstd"),
        ]
      }
      guard let key = try await apiKey?.resolve(), !key.isEmpty else { return [] }
      return [("authorization", "Bearer \(key)")]
    }, models: { Provider.Definition.list(openaiModels) }, plan: plan != nil,
    price: Provider.listPrice(openaiModels, plan: plan != nil))
}

/// Types of `openaiCompatible`.
public enum OpenAICompatible {
  /// The options of `openaiCompatible`.
  public struct Options: Sendable {
    /// The API key, sent as a bearer token.
    public var apiKey: Credential?
    /// The base URL of the Chat Completions API.
    public var baseUrl: String
    /// The provider's id. @default 'openaiCompatible'
    public var id: String?
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(
      apiKey: Credential? = nil, baseUrl: String, id: String? = nil, transport: Transport? = nil
    ) {
      self.apiKey = apiKey
      self.baseUrl = baseUrl
      self.id = id
      self.transport = transport
    }
  }
}

/// Any Chat Completions API, which the `generic` harness sends to.
public func openaiCompatible(_ options: OpenAICompatible.Options) -> Provider {
  let apiKey = options.apiKey
  return Provider.from(
    baseUrl: options.baseUrl, id: options.id ?? "openaiCompatible",
    transport: options.transport ?? http(), harness: "generic",
    headers: { _ in
      guard let key = try await apiKey?.resolve(), !key.isEmpty else { return [] }
      return [("authorization", "Bearer \(key)")]
    })
}

/// Types of `ollama`.
public enum Ollama {
  /// The options of `ollama`.
  public struct Options: Sendable {
    /// The base URL. @default 'http://localhost:11434/v1'
    public var baseUrl: String?
    /// The transport. @default `http()`
    public var transport: Transport?

    /// Creates the options.
    public init(baseUrl: String? = nil, transport: Transport? = nil) {
      self.baseUrl = baseUrl
      self.transport = transport
    }
  }
}

/// A local Ollama server's Chat Completions API.
public func ollama(_ options: Ollama.Options = .init()) -> Provider {
  Provider.from(
    baseUrl: options.baseUrl ?? "http://localhost:11434/v1", id: "ollama",
    transport: options.transport ?? http(), harness: "generic")
}
