import Foundation

/// A model vendor a session sends requests to, as `Provider` in TypeScript: its base URL, the
/// headers that carry its credentials, and the transport its requests go through. The engine
/// names each request's path, and the provider adds the base URL.
public struct Provider: Sendable {
  /// The URL each request's path follows.
  public let baseUrl: String
  /// The headers of each request, such as its credentials. Nil adds none.
  public let headers: (@ZeptosActor @Sendable (Transport.Request) async throws -> [(String, String)])?
  /// The provider's id, which `Session.CreateOptions.provider` names.
  public let id: String
  /// Holds this provider's requests after a throttled answer. Nil shares one per client.
  public let limiter: Limiter?
  /// Whether the provider signs in with a subscription plan, which the engine's requests name.
  public let plan: Bool
  /// How requests reach the vendor.
  public let transport: Transport

  /// A provider of these fields, as `Provider.from` returns its argument.
  public static func from(
    baseUrl: String, id: String, transport: Transport,
    headers: (@ZeptosActor @Sendable (Transport.Request) async throws -> [(String, String)])? = nil,
    limiter: Limiter? = nil, plan: Bool = false
  ) -> Provider {
    Provider(
      baseUrl: baseUrl, headers: headers, id: id, limiter: limiter, plan: plan,
      transport: transport)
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
    }, plan: plan != nil)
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
    }, plan: plan != nil)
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
    transport: options.transport ?? http(),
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
    transport: options.transport ?? http())
}
