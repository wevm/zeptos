/**
 * A realtime voice in front of a session: the user talks to the voice, the voice hands each request
 * to the session's agent, and it speaks the gist of the agent's answer. Every decision comes from
 * `zeptos-voice.wasm`, the Zig code the Zig SDK's `Voice` runs (`src/voice/conversation.blood`).
 *
 * The browser owns the audio and the connection to the voice model. {@link connect} opens the
 * session with the voice's {@link Provider}, from `zeptos/voices`, which holds its own credentials
 * or falls back to the client's provider of the vendor. GPT-Live trades the browser's SDP offer for
 * an answer, and the browser holds a WebRTC peer with an `oai-events` data channel. Gemini Live
 * mints a one-use ephemeral token, and the browser opens a WebSocket with it and sends the setup
 * first. The client's providers otherwise serve only the agent, so the voice and the agent pick
 * their vendors apart. The host relays each server event to {@link receive}, a closed connection
 * to {@link disconnected}, and sends each `send` event back. A delegation's words go to the session
 * with `steer`, which starts a request when the session is idle and steers the running one
 * otherwise. The session's events reach the voice model as silent context, the thread so far
 * first, and the end of the request that took a delegation's words is spoken under its id.
 * {@link wait} resolves with that answer, and {@link close} once the voice ends.
 *
 * Difference from the Zig SDK, which pulls: the voice listens to the session's `events` itself
 * and reads the thread so far from the session's log, where Zig takes both from the host. Its
 * `connect` result is typed by the provider, where Zig returns a union.
 * @module
 */
import * as Client from './Client.js'
import * as Errors from './Errors.js'
import * as Event from './Event.js'
import * as Emitter from './internal/Emitter.js'
import * as Core from './internal/Voice.js'
import type * as ModelProvider from './Provider.js'
import * as Session from './Session.js'
import type * as Transport from './Transport.js'

const encoder = new TextEncoder()

/** How the agent answered one or more delegations. */
export type Outcome =
  | {
      /** The request's last assistant message. */
      answered: string
      failed?: undefined
    }
  | {
      answered?: undefined
      /** Why there is no answer. */
      failed: string
    }

/**
 * A voice vendor: the realtime model a voice speaks through, and the credentials {@link connect}
 * reaches it with. Build one with a factory from `zeptos/voices`, such as `gptLive()` or
 * `gemini()`.
 */
export type Provider<id extends Core.Dialect = Core.Dialect> = {
  /** The voice protocol, which decides the session config, the events, and {@link connect}. */
  readonly id: id
  /** The realtime model, or `undefined` for the protocol's default. */
  readonly model: string | undefined
  /**
   * The base URL, credentials, and transport {@link connect} sends with, or `undefined` to use the
   * client's provider of the vendor: `openai` for GPT-Live, `google` for Gemini.
   */
  readonly provider: ModelProvider.Provider | undefined
}

/** The events a voice emits. */
export type EventMap = {
  /**
   * The voice model delegated `id`. `prompt` is the user's words before it, or `undefined` when
   * none came, so it waits for the next request to end.
   */
  delegated: { id: string; prompt: string | undefined }
  /**
   * The voice ended, with the reason `session.closed` or {@link disconnected} gave, or
   * `client_closed` after the {@link close} that ends it.
   */
  ended: { reason: string }
  /** GPT-Live reported an error. Its code may be `null`. */
  liveError: { code: string | null; message: string }
  /** A delegation's words reached the session as request `requestId`, or failed with `failed`. */
  routed: { failed: string | undefined; id: string; prompt: string; requestId: string | undefined }
  /** A client event to send to the voice model, as JSON text. */
  send: string
  /** An answer reached the delegations `ids`, spoken under the last one while the voice is open. */
  settled: { ids: readonly string[]; outcome: Outcome }
  /** An input the voice cannot use, such as one after it ended. */
  unexpected: string
}

/** A voice: its session config, its emitter, and its built-in actions. */
export type Voice<provider extends Provider = Provider> = Emitter.Emitter<EventMap> & {
  /** Ends the voice. Same as {@link close}. */
  close(): Promise<EventMap['ended']>
  /**
   * The session config: the `session` GPT-Live's {@link connect} posts to
   * `POST /v1/live/sessions`, or the `setup` Gemini's first WebSocket message holds.
   */
  readonly config: Record<string, unknown>
  /** Opens the voice model's session. Same as {@link connect}. */
  connect(
    ...options: connect.Parameters<provider['id']>
  ): Promise<connect.ReturnType<provider['id']>>
  /** Ends the voice because its connection closed. Same as {@link disconnected}. */
  disconnected(options: disconnected.Options): void
  /** The voice vendor the voice speaks through. */
  readonly provider: provider
  /** Takes one server event. Same as {@link receive}. */
  receive(event: string): void
  /** The session the voice hands requests to. */
  readonly session: Session.Session
  /** `open` until the voice ends. */
  readonly status: 'ended' | 'open'
  /** Resolves with the answer to a delegation. Same as {@link wait}. */
  wait(options: wait.Options): Promise<Outcome>
  /** @internal */
  readonly [internal]: Internal
}

/** @internal The key of a voice's private state. */
export const internal = Symbol('zeptos.voice')

type Internal = {
  /** Resolves once the voice ends. */
  ended: Promise<EventMap['ended']>
  input(input: Core.Input): void
  /** Each settled delegation's outcome, by delegation id. */
  outcomes: ReadonlyMap<string, Outcome>
}

/**
 * Creates a voice in front of `session`, and queues the thread so far for the voice model.
 * Resolves once the voice listens to the session. Bound to `session.voice.create` by the `voice()`
 * plugin.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { voice as voicePlugin } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 * import { gptLive } from 'zeptos/voices'
 *
 * const client = Client.create({ plugins: [voicePlugin()], providers: [anthropic()] })
 * const session = await client.session.create()
 * const voice = await session.voice.create({
 *   provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }),
 *   voice: 'marin',
 * })
 * const answer = await voice.connect({ sdp: offer })
 * voice.on('send', (event) => channel.send(event))
 * channel.onmessage = (message) => voice.receive(message.data)
 * ```
 */
export async function create<const provider extends Provider = Provider<'gpt-live'>>(
  session: Session.Session,
  options: create.Options<provider> = {},
): Promise<Voice<provider>> {
  const module = await session.client[Client.internal].voiceModule()
  // Without a provider the voice speaks GPT-Live, the default `provider` names.
  const provider = (options.provider ?? defaultProvider) as provider
  const core = Core.open(module, provider.id)
  const { emit, emitter } = Emitter.create<EventMap>()
  let status: Voice['status'] = 'open'
  let end: (ending: EventMap['ended']) => void = () => {}
  const ended = new Promise<EventMap['ended']>((resolve) => (end = resolve))
  // One entry per settled delegation, as a session keeps each request, so a late `wait` resolves.
  const outcomes = new Map<string, Outcome>()
  // Inputs run one at a time, in order. A route waits for its send, so the session's events for
  // the request it starts step after its result, as the core requires.
  let chain = Promise.resolve()
  // Events published before the log is read wait here, so none slips between the two.
  const buffered: Event.Event[] = []
  let buffering = true

  function onEvents(batch: readonly Event.Event[]) {
    if (buffering) return void buffered.push(...batch)
    for (const event of batch) {
      const reduced = reduce(event)
      if (reduced) input({ type: 'event', ...reduced })
    }
  }
  function onStatus(state: Session.Status) {
    if (state === 'closed') detach()
  }
  function detach() {
    session.off('events', onEvents)
    session.off('status', onStatus)
  }

  function input(next: Core.Input) {
    chain = chain.then(() => run(next)).catch((error: unknown) => emit('unexpected', reason(error)))
  }

  async function run(next: Core.Input) {
    if (status === 'ended') {
      emit('unexpected', 'input after the voice session ended')
      return
    }
    for (const action of core.step(next)) {
      if (action.type === 'route') {
        const routed = await Session.send(session, { prompt: action.prompt, steer: true }).then(
          (request): Core.Input => ({
            id: action.id,
            request_id: request.requestId,
            type: 'routed',
          }),
          (error: unknown): Core.Input => ({
            failed: reason(error),
            id: action.id,
            type: 'routed',
          }),
        )
        await run(routed)
      } else if (action.type === 'send') emit('send', action.event)
      else if (action.type === 'delegated')
        emit('delegated', { id: action.id, prompt: action.prompt ?? undefined })
      else if (action.type === 'routed')
        emit('routed', {
          failed: action.failed ?? undefined,
          id: action.id,
          prompt: action.prompt,
          requestId: action.request_id ?? undefined,
        })
      else if (action.type === 'settled') {
        const outcome: Outcome =
          action.outcome === 'answered' ? { answered: action.text } : { failed: action.text }
        for (const id of action.ids) outcomes.set(id, outcome)
        emit('settled', { ids: action.ids, outcome })
      } else if (action.type === 'live_error')
        emit('liveError', { code: action.code, message: action.message })
      else if (action.type === 'unexpected') emit('unexpected', action.text)
      else {
        status = 'ended'
        detach()
        core.close()
        emit('ended', { reason: action.reason })
        end({ reason: action.reason })
      }
    }
  }

  session.on('events', onEvents)
  session.on('status', onStatus)
  const history = await readLog(session).catch((error: unknown) => {
    detach()
    core.close()
    throw error
  })
  const last = history.at(-1)?.seq ?? -1
  for (const event of history) {
    const reduced = reduce(event)
    if (reduced) input({ type: 'history', ...reduced })
  }
  buffering = false
  onEvents(buffered.splice(0).filter((event) => event.seq > last))

  const voice: Voice<provider> = {
    ...emitter,
    close: () => close(voice),
    config: Core.sessionConfig(module, {
      dialect: provider.id,
      instructions: options.instructions,
      model: provider.model,
      voice: options.voice,
    }),
    connect: (...options) => connect(voice, ...options),
    disconnected: (options) => disconnected(voice, options),
    provider,
    receive: (event) => receive(voice, event),
    session,
    get status() {
      return status
    },
    wait: (options) => wait(voice, options),
    [internal]: { ended, input, outcomes },
  }
  return voice
}

/** Types of {@link create}. */
export declare namespace create {
  type Options<provider extends Provider = Provider> = {
    /**
     * The voice model's instructions, in place of zeptos's, which speak for a coding agent. On
     * Gemini, zeptos's sentences about the `delegate` function follow them. The `voice()` plugin
     * passes its own `instructions` when this is unset. @default zeptos's coding-agent instructions
     */
    instructions?: string | undefined
    /**
     * The voice vendor, from `zeptos/voices`. The `voice()` plugin passes its own `provider` when
     * this is unset. @default gptLive()
     */
    provider?: provider | undefined
    /**
     * The vendor's output voice, such as GPT-Live's `marin` or Gemini's `Kore`.
     * @default the vendor's default
     */
    voice?: string | undefined
  }
}

/** GPT-Live through the client's `openai` provider, as `gptLive()` returns it. */
const defaultProvider: Provider<'gpt-live'> = {
  id: 'gpt-live',
  model: undefined,
  provider: undefined,
}

/**
 * Takes one server event: a GPT-Live data-channel message or a Gemini WebSocket message, as text.
 *
 * @example
 * ```ts
 * import { Voice } from 'zeptos'
 *
 * Voice.receive(voice, '{"type":"session.started"}')
 * ```
 */
export function receive(voice: Voice, event: string): void {
  voice[internal].input({ json: event, type: 'live' })
}

/**
 * Ends the voice because its connection closed, with the close's reason, such as a WebSocket close
 * frame's. Gemini reports its errors this way.
 *
 * @example
 * ```ts
 * import { Voice } from 'zeptos'
 *
 * socket.onclose = (event) => Voice.disconnected(voice, { reason: event.reason })
 * ```
 */
export function disconnected(voice: Voice, options: disconnected.Options): void {
  voice[internal].input({ reason: options.reason, type: 'disconnected' })
}

/** Types of {@link disconnected}. */
export declare namespace disconnected {
  type Options = {
    /** Why the connection closed. */
    reason: string
  }
}

/**
 * Ends the voice. On GPT-Live the first call sends `session.close` and the voice ends at
 * `session.closed`, and a second ends it at once. A Gemini voice ends at once, and the host closes
 * the socket. Resolves with the reason once the voice ends.
 *
 * @example
 * ```ts
 * import { Voice } from 'zeptos'
 *
 * const { reason } = await Voice.close(voice)
 * ```
 */
export function close(voice: Voice): Promise<EventMap['ended']> {
  voice[internal].input({ type: 'close' })
  return voice[internal].ended
}

/**
 * Opens the voice model's session with the base URL, credentials, and transport of the voice's
 * provider, or of the client's provider of the vendor when the voice's has none. GPT-Live: posts
 * the voice's `config` and the browser's SDP offer to `POST /v1/live/sessions` and resolves with
 * the answer. Gemini: mints a one-use ephemeral token locked to the `config` at
 * `POST /v1beta/auth_tokens` and resolves with the WebSocket URL, which holds the token, and the
 * setup message the browser sends first. Throws {@link ProviderError} when neither provider is
 * there or the one used is a ChatGPT plan, and {@link ConnectError} when the vendor refuses.
 *
 * @example
 * ```ts
 * import { Voice } from 'zeptos'
 *
 * const answer = await Voice.connect(voice, { sdp: offer })
 * ```
 */
export async function connect<provider extends Provider>(
  voice: Voice<provider>,
  ...options: connect.Parameters<provider['id']>
): Promise<connect.ReturnType<provider['id']>> {
  const gemini = voice.provider.id === 'gemini'
  const vendor = gemini ? 'google' : 'openai'
  const provider =
    voice.provider.provider ?? voice.session.client.providers.find((entry) => entry.id === vendor)
  // A ChatGPT plan's transport sends to the Codex backend, which serves no GPT-Live sessions.
  if (!provider || provider.plan) throw new ProviderError()

  // Wire order, as the Zig SDK writes it: Gemini's token takes one use, locked to the setup.
  const body = gemini
    ? { uses: 1, bidiGenerateContentSetup: voice.config }
    : { session: voice.config, transport: { sdp: options[0]?.sdp, type: 'webrtc' } }
  const request: Transport.Request = {
    body: encoder.encode(JSON.stringify(body)),
    headers: new Headers({ 'content-type': 'application/json' }),
    method: 'POST',
    session: voice.session.id,
    signal: new AbortController().signal,
    url: `${provider.baseUrl}${gemini ? '/auth_tokens' : '/live/sessions'}`,
  }
  new Headers(await provider.headers?.(request)).forEach((value, name) =>
    request.headers.set(name, value),
  )
  const response = await provider.transport.request(request)
  const text = await response.text()
  if (!response.ok) throw new ConnectError({ details: text, status: response.status })

  const answer = (() => {
    try {
      return JSON.parse(text) as { name?: unknown; transport?: { sdp?: unknown } }
    } catch {
      return undefined
    }
  })()
  const opened = gemini ? answer?.name : answer?.transport?.sdp
  if (typeof opened !== 'string' || opened === '')
    throw new ConnectError({ details: text, status: response.status })
  if (!gemini) return { sdp: opened } as connect.ReturnType<provider['id']>
  return {
    setup: JSON.stringify({ setup: voice.config }),
    token: opened,
    url: socketUrl(provider.baseUrl, opened),
  } as connect.ReturnType<provider['id']>
}

/** Types of {@link connect}. */
export declare namespace connect {
  type Parameters<id extends Core.Dialect = Core.Dialect> = id extends 'gpt-live'
    ? [options: Options<id>]
    : [options?: Options<id>]
  type Options<id extends Core.Dialect = Core.Dialect> = id extends 'gpt-live'
    ? {
        /** The browser's SDP offer. */
        sdp: string
      }
    : {
        /** Gemini takes no offer. */
        sdp?: undefined
      }
  type ReturnType<id extends Core.Dialect = Core.Dialect> = id extends 'gpt-live'
    ? {
        /** GPT-Live's SDP answer, which the browser sets as its remote description. */
        sdp: string
      }
    : {
        /** The first message the browser sends on the socket, `{"setup":config}` as JSON text. */
        setup: string
        /** The one-use ephemeral token, which lets the browser start one session for a minute. */
        token: string
        /** Gemini's WebSocket URL, with the token as its `access_token` query. */
        url: string
      }
}

/** Gemini's WebSocket URL for `token`: `baseUrl`'s origin on `ws` or `wss`, and the socket path. */
function socketUrl(baseUrl: string, token: string): string {
  const url = new URL(baseUrl)
  const scheme = url.protocol === 'http:' ? 'ws:' : 'wss:'
  return (
    `${scheme}//${url.host}/ws/google.ai.generativelanguage.v1beta.GenerativeService.` +
    `BidiGenerateContentConstrained?access_token=${encodeURIComponent(token)}`
  )
}

/**
 * Resolves with the answer to delegation `id` once it settles, at once when it already has.
 * Rejects with {@link EndedError} if the voice ends first.
 *
 * @example
 * ```ts
 * import { Voice } from 'zeptos'
 *
 * const outcome = await Voice.wait(voice, { id: 'item_1' })
 * ```
 */
export function wait(voice: Voice, options: wait.Options): Promise<Outcome> {
  const id = options.id
  const settled = voice[internal].outcomes.get(id)
  if (settled) return Promise.resolve(settled)
  if (voice.status === 'ended') return Promise.reject(new EndedError())

  return new Promise<Outcome>((resolve, reject) => {
    function done() {
      voice.off('settled', onSettled)
      voice.off('ended', onEnded)
    }
    function onSettled(event: EventMap['settled']) {
      if (!event.ids.includes(id)) return
      done()
      resolve(event.outcome)
    }
    function onEnded() {
      done()
      reject(new EndedError())
    }

    voice.on('settled', onSettled)
    voice.on('ended', onEnded)
  })
}

/** Types of {@link wait}. */
export declare namespace wait {
  type Options = {
    /** The delegation's id, from GPT-Live's `session.delegation.created` or Gemini's `toolCall`. */
    id: string
  }
}

/** The session's log so far, once every event published is in it. */
async function readLog(session: Session.Session): Promise<readonly Event.Event[]> {
  await session[Session.internal].writing
  const events: Event.Event[] = []
  for (;;) {
    const rows = await session.client.store.read(`log/${session.id}`, events.length, 256)
    for (const row of rows) events.push(Event.fromWire(JSON.parse(row) as Event.Wire))
    if (rows.length < 256) return events
  }
}

/** The core's view of a session event, or `undefined` for one it does not read. */
function reduce(event: Event.Event): Core.Event | undefined {
  const request_id = event.requestId
  switch (event.type) {
    case 'input.accepted':
      if (event.payload.kind === 'steer')
        return { from: event.payload.requestId ?? '', kind: 'steered', request_id }
      return { kind: 'prompt', request_id, text: event.payload.input }
    case 'run.started':
      return { kind: 'started', request_id }
    case 'assistant.message':
      return { kind: 'message', request_id, text: event.payload.text }
    case 'tool.call':
      return { kind: 'tool', request_id, tool: event.payload.tool }
    case 'run.completed':
      return { kind: 'completed', request_id }
    case 'run.failed':
      return { kind: 'failed', reason: event.payload.error.message, request_id }
    case 'result':
      return event.payload.steered ? undefined : { kind: 'failed', reason: 'cancelled', request_id }
    default:
      return undefined
  }
}

/** A failed send's reason: the engine's status code, or the message. */
function reason(error: unknown): string {
  if (error instanceof Session.CommandError) return error.code
  if (error instanceof Error) return error.message
  return String(error)
}

/**
 * Thrown by {@link connect} when the voice vendor refuses the session, or answers without an SDP or
 * a token.
 */
export class ConnectError extends Errors.BaseError {
  override readonly name = 'Voice.ConnectError'

  /** The vendor's HTTP status. */
  readonly status: number

  constructor(options: { details: string; status: number }) {
    super(`The voice vendor refused the session (${options.status}).`, {
      details: options.details,
    })
    this.status = options.status
  }
}

/** Thrown by {@link wait} when the voice ends before the delegation settles. */
export class EndedError extends Errors.BaseError {
  override readonly name = 'Voice.EndedError'

  constructor() {
    super('The voice ended.')
  }
}

/**
 * Thrown by {@link connect} when neither the voice's provider nor the client has the vendor's
 * credentials on an API key.
 */
export class ProviderError extends Errors.BaseError {
  override readonly name = 'Voice.ProviderError'

  constructor() {
    super(
      'The voice needs a key: `gptLive({ apiKey })` or an `openai` provider for GPT-Live, ' +
        '`gemini({ apiKey })` or a `google` provider for Gemini.',
    )
  }
}
