/**
 * The page's side of `server.ts`: JSON requests, the shapes they return, and the server-sent
 * events stream every component reads from.
 * @module
 */
import { useEffect, useRef } from 'react'
import type { Event } from 'zeptos'

/** One line of `/api/stream`, about a session (`run`). */
export type Message =
  | ({ at: number; kind: 'delegate'; run: string } & Delegate)
  | { at: number; event: Event.Event; kind: 'event'; run: string }
  | { at: number; kind: 'log'; level?: string; run: string; text: string }
  | { at: number; kind: 'prompt'; run: string; steer: boolean; text: string }
  | { at: number; kind: 'request'; request: Request; run: string }
  | { at: number; kind: 'status'; run: string; status: Status }
  | { at: number; kind: 'voice'; run: string; voice: VoiceLine }
  | { event: string; kind: 'voice-send'; voice: string }

/**
 * A command the brain's sandbox delegated to the hand or workspace (`sh.command`). The server
 * sends it when the command starts, and again with `endedAt` when its reply comes back.
 */
export type Delegate = {
  /** The command's arguments. */
  argv: readonly string[]
  /** `zeptos/code-` and the Zembed operation id of the call. */
  callId: string
  /** The paths the command wrote or deleted, which the sandbox lands all or none. */
  changed?: readonly string[] | undefined
  /** The sandbox directory the command ran in. */
  cwd: string
  /** When the reply came back. */
  endedAt?: number | undefined
  /** Why the command has no reply. */
  error?: string | undefined
  /** The command's exit status. */
  exit?: number | undefined
  /** When the brain sent the command. */
  startedAt: number
  /** Who ran the command. */
  target: 'hand' | 'workspace'
}

/** The realtime vendor a voice speaks through. */
export type Vendor = 'gemini' | 'gpt-live'

/** A session's state on the server. */
export type Status = 'closed' | 'open' | 'running'

/** What the session's voice did, as the server reports it from `Voice`'s events. */
export type VoiceLine =
  | { prompt: string | undefined; type: 'delegated' }
  | { failed: string | undefined; prompt: string; requestId: string | undefined; type: 'routed' }
  | { reason: string; type: 'ended' }
  | { text: string; type: 'error' }
  | { type: 'started' }
  | { delta: string; speaker: 'user' | 'voice'; start: number; type: 'transcript' }

/** A request of a session, as the server reports it. */
export type Request = {
  /** The request's id. */
  requestId: string
  /** How the request ended, once it ended. */
  result?: { error?: string; steered?: true } | undefined
  /** The request's status, such as `running` or `completed`. */
  status: string
}

/** Who serves a session's model. Anthropic and OpenAI sign in with a subscription or an API key. */
export type Provider = 'anthropic' | 'ollama' | 'openai'

/** Where a session's tools run. */
export type HandTarget =
  | { kind: 'local' }
  | { kind: 'none' }
  | { kind: 'remote'; token: string; url: string }

/** A session's model and where its tools run. */
export type Config = {
  /** Whether the session runs Code Mode, on where the harness has it when undefined. */
  codeMode?: boolean | undefined
  /** Where the session's tools run. */
  hand?: HandTarget | undefined
  /** The model's id. */
  model: string
  /** Who serves the model. */
  provider: Provider
}

/** A session the server holds. */
export type Run = {
  /** Whether the session runs Code Mode. */
  codeMode: boolean
  /** The configuration the session started with. */
  config: Config
  /** When the session started, in milliseconds since the epoch. */
  created: number
  /** How deep the background subagent tree goes, 0 for no subagents. */
  depth: number
  /** Where the session's tools run. */
  hand: HandTarget['kind']
  /** The harness the session runs. */
  harness: 'claude' | 'codex' | 'generic'
  /** The session's id. */
  id: string
  /** SDK children share the root's writer. Background agents open read-only. */
  node?: { background: boolean; closed: boolean; id: number; root: string }
  /** The session directly above this one. */
  parent?: string | undefined
  /** The session's state. */
  status: Status
  /** The session's title, once it has one. */
  title?: string | undefined
}

/** The credentials and Ollama models the server found. */
export type Info = {
  /** Which API keys and subscription logins the server holds. */
  credentials: {
    anthropic: boolean
    chatgptLogin: boolean
    claudeLogin: boolean
    gemini: boolean
    openai: boolean
  }
  /** The models of the local Ollama server, or `undefined` when none answers. */
  ollama: readonly string[] | undefined
}

/** Sends a JSON request to the server and returns its JSON answer. */
export async function api<T = unknown>(path: string, options: api.Options = {}) {
  const body = options.body
  const response = await fetch(path, {
    headers: { 'content-type': 'application/json' },
    method: options.method ?? 'GET',
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  })
  const json = await response.json()
  if (!response.ok) throw new Error((json as { error: string }).error)
  return json as T
}

/** Types of {@link api}. */
export declare namespace api {
  type Options = {
    /** The request's body, sent as JSON. */
    body?: unknown
    /** The HTTP method. @default 'GET' */
    method?: 'GET' | 'POST' | undefined
  }
}

/**
 * Calls `onMessage` with each line of `/api/stream`, and `onOpen` on each connect, including a
 * reconnect.
 */
export function useStream(onMessage: (message: Message) => void, onOpen: () => void) {
  const handlers = useRef({ onMessage, onOpen })
  handlers.current = { onMessage, onOpen }
  useEffect(() => {
    const stream = new EventSource('/api/stream')
    stream.onmessage = (event) => handlers.current.onMessage(JSON.parse(event.data) as Message)
    stream.onopen = () => handlers.current.onOpen()
    return () => stream.close()
  }, [])
}

/** Pretty JSON for a value or a JSON string, or the text as it is. */
export function pretty(value: unknown) {
  try {
    return JSON.stringify(typeof value === 'string' ? JSON.parse(value) : value, null, 2)
  } catch {
    return String(value)
  }
}

/** A model the composer offers, with the provider that serves it. */
export type Choice = {
  /** The session configuration the choice starts. */
  config: Config
  /** The menu group, such as the provider and how it signs in. */
  group: string
  /** The model's name for people. */
  label: string
  /** Whether the server holds the credentials the choice needs. */
  ready: boolean
}

/**
 * Every model the composer offers: Claude and GPT, by subscription login or API key, then Ollama's.
 */
export function choices(info: Info): readonly Choice[] {
  /** One provider's models under one menu group. */
  type Group = { group: string; models: readonly string[]; ready: boolean }
  const of = (provider: Provider, options: Group) =>
    options.models.map((model) => ({
      config: { model, provider },
      group: options.group,
      label: modelName(model),
      ready: options.ready,
    }))
  const credentials = info.credentials
  return [
    ...of('anthropic', {
      group: 'Claude',
      models: ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5'],
      ready: credentials.claudeLogin || credentials.anthropic,
    }),
    ...of('openai', {
      group: 'GPT',
      models: ['gpt-6.1-sol', 'gpt-6-astra'],
      ready: credentials.chatgptLogin || credentials.openai,
    }),
    ...of('ollama', { group: 'Ollama', models: info.ollama ?? [], ready: !!info.ollama }),
  ]
}

/**
 * A model's display name, such as `Claude Opus 5.5` for `claude-opus-5-5`. Ollama's keep their own.
 */
export function modelName(model: string) {
  const claude = /^claude-(\w+)-(\d+)-(\d+)$/.exec(model)
  if (claude)
    return `Claude ${claude[1]![0]!.toUpperCase()}${claude[1]!.slice(1)} ${claude[2]}.${claude[3]}`
  const gpt = /^gpt-([\d.]+)-(\w+)$/.exec(model)
  if (gpt) return `GPT-${gpt[1]} ${gpt[2]![0]!.toUpperCase()}${gpt[2]!.slice(1)}`
  return model
}

/** The harness a provider's models run, as the server picks it. */
export function harnessOf(config: Config) {
  if (config.provider === 'anthropic') return 'claude'
  if (config.provider === 'openai') return 'codex'
  return 'generic'
}

/** The key a choice and a session's config share in the model picker. */
export function choiceKey(config: Config) {
  return `${config.provider}:${config.model}`
}
