/**
 * Providers: the model vendors a session sends model requests to. The engine writes each request
 * and names its path. The provider adds its base URL and credentials, so the engine never holds a
 * token, and its transport sends the request. A provider's limiter holds the requests of every
 * session on it after a throttled answer.
 * @module
 */
import * as Models from './internal/Models.js'
import type * as Transport from './Transport.js'
import { http } from './transports/http.js'

/**
 * A provider's function, made by {@link define}, with the parts of its definition an application
 * reads. A definition whose base URL names a value of the caller's account requires `baseUrl`.
 */
export type Definition<
  id extends string = string,
  model extends string = string,
  options extends DefinedOptions = DefinedOptions,
> = {
  (...options: {} extends options ? [options?: options] : [options: options]): Provider<id, model>
  /** The base URL of the provider's default protocol. */
  readonly baseUrl: string
  /** The id a session picks the provider by. */
  readonly id: id
  /** The variables that usually hold the key, first set wins. Empty for a provider without one. */
  readonly keyEnv: readonly string[]
}

/** The options of a function {@link define} returns. */
export type DefinedOptions = {
  /**
   * The API key, or a function that returns it for each request. It travels as a bearer token, as
   * `x-api-key` on the Messages protocol, or as `x-goog-api-key` on Interactions. Omit it for a
   * server that needs none.
   */
  apiKey?: string | (() => string | Promise<string>) | undefined
  /**
   * Replaces the base URL of the provider's default protocol, such as a proxy. A protocol the
   * vendor serves at another path moves with it. @default the definition's
   */
  baseUrl?: string | undefined
  /** Sends the requests, which stream responses as server-sent events. @default http() */
  transport?: Transport.Transport | undefined
}

/** {@link DefinedOptions} for a base URL that names a value of the caller's account. */
export type HostedOptions = DefinedOptions & {
  /** The base URL with the account's values in place of its `${NAME}` parts. */
  baseUrl: string
}

/** The harnesses a session runs a model on. */
export type Harness = 'claude' | 'codex' | 'gemini' | 'generic' | 'grok' | 'plain'

/** The model ids a provider lists, and any other string, since a provider may add models. */
export type ModelId<provider extends Provider> =
  | (provider extends Provider<string, infer model> ? model : never)
  | (string & {})

/** The wire protocols the engine speaks. */
export type Protocol =
  | 'anthropic-messages'
  | 'gemini-interactions'
  | 'openai-chat-completions'
  | 'openai-responses'

/** Where a session sends a model's requests. */
export type Route = {
  /** The base URL that serves the harness's protocol. */
  readonly baseUrl: string
  /** The model's context window in tokens, or undefined when the provider does not say. */
  readonly contextWindow: number | undefined
  /** The harness that runs the model. */
  readonly harness: Harness
}

/** A model vendor. */
export type Provider<id extends string = string, model extends string = string> = {
  /** The model ids the provider lists, for {@link ModelId}. Only the type is set. */
  readonly '~models'?: model | undefined
  /** The API origin that the engine's request paths, such as `/v1/messages`, are appended to. */
  readonly baseUrl: string
  /**
   * The harness that runs the provider's models when neither the caller nor `route` names one.
   * @default 'claude'
   */
  readonly harness?: Harness | undefined
  /** Returns the credentials to add to one request. */
  headers?: ((request: Transport.Request) => HeadersInit | Promise<HeadersInit>) | undefined
  /** Names the provider when a client has several. */
  readonly id: id
  /**
   * Holds the provider's requests after a throttled answer, shared by every session on it. A
   * host may pass one that processes share, such as one backed by a database.
   * @default a {@link limiter} for each client
   */
  readonly limiter?: Limiter | undefined
  /**
   * Returns the ids of the models the provider lists. A lead whose agents may run on several
   * providers reads them, so it can name one. @default no models, and a lead must know their names
   */
  readonly models?: (() => readonly string[]) | undefined
  /**
   * Whether a subscription plan authorizes the requests instead of an API key, so the engine
   * shapes Claude requests as Claude Code's, as native `zeptos` does on a saved login. @default false
   */
  readonly plan?: boolean | undefined
  /**
   * Returns a model's list price, as {@link define.Model.price} writes it, or undefined when it is
   * unknown. Each finished request's usage then holds its cost. @default no costs
   */
  readonly price?: ((model: string) => string | undefined) | undefined
  /**
   * Picks the harness, base URL, and context window of a model, on `harness` when the caller names
   * one. Returns undefined when the provider does not serve the harness's protocol, or serves it to
   * another harness. A session on a provider with it needs a `model`.
   * @default `harness` at `baseUrl`
   */
  readonly route?:
    | ((options: { harness: Harness | undefined; model: string }) => Route | undefined)
    | undefined
  /** Sends the provider's requests. */
  readonly transport: Transport.Transport
}

/**
 * Returns a provider's function from its definition: its id, its base URL, and the protocols and
 * models it serves. `zeptos/providers` holds one for each vendor zeptos knows. A session on such a
 * provider runs a model on the harness of the protocol its definition names: `generic` over Chat
 * Completions, `claude` over Messages, `responsesHarness` over Responses, and `gemini` over
 * Interactions.
 *
 * @example
 * ```ts
 * import { Client, Provider } from 'zeptos'
 *
 * const acme = Provider.define({
 *   baseUrl: 'https://api.acme.example/v1',
 *   id: 'acme',
 *   models: { 'acme-large': { contextWindow: 200_000 } },
 * })
 * const client = Client.create({ providers: [acme({ apiKey: process.env.ACME_API_KEY })] })
 * const session = await client.session.create({ model: 'acme-large' })
 * ```
 */
export function define<const id extends string, const model extends string>(
  definition: define.Options<id> & { models: Readonly<Record<model, define.Model>> },
): Definition<id, model>
export function define<
  const id extends string,
  const model extends string = string,
  options extends DefinedOptions = DefinedOptions,
>(definition: define.Options<id>): Definition<id, model, options>
export function define(definition: define.Options): Definition {
  const {
    endpoints,
    id,
    keyEnv = [],
    protocol = 'openai-chat-completions',
    responsesHarness = 'codex',
  } = definition

  function create(options: DefinedOptions = {}): Provider {
    const baseUrl = options.baseUrl ?? definition.baseUrl
    return {
      baseUrl,
      async headers(request) {
        const key = typeof options.apiKey === 'function' ? await options.apiKey() : options.apiKey
        if (!key) return {}
        // Only Messages and Interactions have these paths, each with a key header of its own.
        const path = new URL(request.url).pathname
        if (path.endsWith('/v1/messages')) return { 'x-api-key': key }
        if (path.endsWith('/interactions')) return { 'x-goog-api-key': key }
        return { authorization: `Bearer ${key}` }
      },
      id,
      models: () => Models.list(definition.models),
      price: (model) => Models.find(definition.models, model)?.price,
      route(target) {
        const known = Models.find(definition.models, target.model)
        const spoken = target.harness
          ? Models.protocols[target.harness]
          : (known?.protocol ?? protocol)
        const served = spoken === protocol ? definition.baseUrl : endpoints?.[spoken]
        if (served === undefined) return undefined
        const own = spoken === 'openai-responses' ? responsesHarness : harnesses[spoken]
        if (spoken === 'openai-responses' && target.harness && target.harness !== own)
          return undefined
        return {
          baseUrl:
            options.baseUrl === undefined
              ? served
              : rebase(options.baseUrl, { default: definition.baseUrl, served }),
          contextWindow: known?.contextWindow || undefined,
          harness: target.harness ?? own,
        }
      },
      transport: options.transport ?? http(),
    }
  }
  return Object.assign(create, { baseUrl: definition.baseUrl, id, keyEnv })
}

/** Types of {@link define}. */
export declare namespace define {
  type Options<id extends string = string> = {
    /**
     * The URL the engine's request path is appended to: `/chat/completions`, `/responses`,
     * `/v1/messages`, or `/interactions`.
     */
    baseUrl: string
    /** The base URLs of the other protocols the provider serves. */
    endpoints?: Readonly<Partial<Record<Protocol, string>>> | undefined
    /** The name a session picks the provider by. */
    id: id
    /** The variables that usually hold the key, first set wins. @default [] */
    keyEnv?: readonly string[] | undefined
    /**
     * What is known of the models, by id. A string holds one a line, as `zeptos/providers` writes
     * them: the id, the context window, `chat`, `interactions`, `messages`, or `responses` when it
     * is not the provider's `protocol`, and the price.
     */
    models?: Readonly<Record<string, Model>> | string | undefined
    /** The protocol `baseUrl` serves. @default 'openai-chat-completions' */
    protocol?: Protocol | undefined
    /** The harness whose requests the provider's Responses API takes. @default 'codex' */
    responsesHarness?: 'codex' | 'grok' | undefined
  }

  /** What a definition knows of one model. */
  type Model = {
    /** The context window in tokens, at which a long session compacts. */
    contextWindow?: number | undefined
    /**
     * Dollars for a million tokens of input, output, cache reads, and cache writes, such as
     * `4/20/0.2/5`. A cache price left out is the input's. `2/10>272000:4/15` charges the second
     * prices for a call whose input passes 272,000 tokens.
     */
    price?: string | undefined
    /** The protocol the model answers on. @default the provider's */
    protocol?: Protocol | undefined
  }
}

/** The harness that runs a model on each protocol, beside Responses' `responsesHarness`. */
const harnesses = {
  'anthropic-messages': 'claude',
  'gemini-interactions': 'gemini',
  'openai-chat-completions': 'generic',
} as const satisfies Partial<Record<Protocol, Harness>>

/**
 * The URL that serves `urls.served` when `own` replaces `urls.default`. With defaults of
 * `https://api.example/v1` and `https://api.example/anthropic`, `http://proxy/v1` serves the second
 * at `http://proxy/anthropic`. An `own` of another shape serves every protocol.
 */
function rebase(own: string, urls: { default: string; served: string }): string {
  const from = urls.default.split('/')
  const to = urls.served.split('/')
  let shared = 0
  while (shared < from.length && shared < to.length && from[shared] === to[shared]) shared++

  const ending = from
    .slice(shared)
    .map((part) => `/${part}`)
    .join('')
  if (!own.endsWith(ending)) return own
  const path = to
    .slice(shared)
    .map((part) => `/${part}`)
    .join('')
  return own.slice(0, own.length - ending.length) + path
}

/**
 * Returns a {@link Provider} from a custom implementation.
 *
 * @example
 * ```ts
 * import { Provider } from 'zeptos'
 * import { http } from 'zeptos/transports'
 *
 * const gateway = Provider.from({
 *   baseUrl: 'https://gateway.example',
 *   headers: () => ({ authorization: `Bearer ${process.env.GATEWAY_TOKEN}` }),
 *   id: 'gateway',
 *   transport: http(),
 * })
 * ```
 */
export function from<const provider extends Provider>(provider: provider): provider {
  return provider
}

/**
 * Holds requests after a throttled answer. A 429 or 529 with a Retry-After calls `hold`, and each
 * request first awaits `ready`.
 */
export type Limiter = {
  /** Holds later requests for `ms` milliseconds from now, unless an earlier hold lasts longer. */
  hold(ms: number): void
  /** Settles once the hold passed, or once `signal` aborts. */
  ready(signal: AbortSignal): Promise<void>
}

/**
 * Returns a {@link Limiter} in memory. It holds a request until the latest hold passed, plus a
 * random share of up to a quarter of the wait, so the sessions it holds do not resume together.
 * A hold lasts at most 60 s, the longest wait a model call takes for a plain retry.
 *
 * @example
 * ```ts
 * import { Client, Provider } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * // Two clients whose sessions hold back together after a 429.
 * const limiter = Provider.limiter()
 * const a = Client.create({ providers: [{ ...anthropic(), limiter }] })
 * const b = Client.create({ providers: [{ ...anthropic(), limiter }] })
 * ```
 */
export function limiter(): Limiter {
  let until = 0
  return {
    hold(ms) {
      until = Math.max(until, performance.now() + Math.min(ms, 60_000))
    },
    async ready(signal) {
      const left = until - performance.now()
      if (left <= 0 || signal.aborted) return
      const share = crypto.getRandomValues(new Uint16Array(1))[0]! / 65_536
      await new Promise<void>((resolve) => {
        const timer = setTimeout(done, left + (left / 4) * share)
        function done() {
          clearTimeout(timer)
          signal.removeEventListener('abort', done)
          resolve()
        }
        signal.addEventListener('abort', done, { once: true })
      })
    },
  }
}
