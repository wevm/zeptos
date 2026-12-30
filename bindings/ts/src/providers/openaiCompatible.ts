/**
 * OpenAI-compatible: any server that speaks the OpenAI Chat Completions API, which the generic
 * harness runs every other model on.
 * @module
 */
import type * as Provider from '../Provider.js'
import type * as Transport from '../Transport.js'
import { http } from '../transports/http.js'

/**
 * Returns a provider that sends the generic harness's Chat Completions requests to an
 * OpenAI-compatible server, its key as a bearer token when there is one. The engine names the path
 * `/chat/completions`, so `baseUrl` includes the API version.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { openaiCompatible } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   providers: [openaiCompatible({ baseUrl: 'http://localhost:11434/v1' })],
 * })
 * const session = await client.session.create({ harness: 'generic', model: 'qwen3' })
 * ```
 */
export function openaiCompatible<const id extends string = 'openaiCompatible'>(
  options: openaiCompatible.Options<id>,
): Provider.Provider<id> {
  return {
    baseUrl: options.baseUrl,
    harness: 'generic',
    async headers() {
      const key = typeof options.apiKey === 'function' ? await options.apiKey() : options.apiKey
      return key ? { authorization: `Bearer ${key}` } : {}
    },
    id: options.id ?? ('openaiCompatible' as id),
    transport: options.transport ?? http(),
  }
}

/** Types of {@link openaiCompatible}. */
export declare namespace openaiCompatible {
  type Options<id extends string = 'openaiCompatible'> = {
    /**
     * The API key sent as a bearer token, or a function that returns it for each request. Omit it
     * for a server that needs none, such as a local one.
     */
    apiKey?: string | (() => string | Promise<string>) | undefined
    /** The Chat Completions base URL, with its version, such as `http://localhost:11434/v1`. */
    baseUrl: string
    /** Names the provider when a client has several. @default 'openaiCompatible' */
    id?: id | undefined
    /** Sends the requests, which stream responses as server-sent events. @default http() */
    transport?: Transport.Transport | undefined
  }
}
