/**
 * Gemini Live as a voice vendor, for the `voice()` plugin and `session.voice.create`.
 * @module
 */
import type * as Provider from '../Provider.js'
import type * as Transport from '../Transport.js'
import { http } from '../transports/http.js'
import type * as Voice from '../Voice.js'

/**
 * Returns Gemini Live (`gemini-4-live`) as a voice vendor. With `apiKey`, the voice mints a one-use
 * ephemeral token for each session with it, so the key stays on the server and the browser opens
 * Gemini's WebSocket with the token. Without one, it uses the client's provider whose id is
 * `google`.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { voice } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 * import { gemini } from 'zeptos/voices'
 *
 * const client = Client.create({
 *   plugins: [voice({ provider: gemini({ apiKey: process.env.GEMINI_API_KEY }) })],
 *   providers: [anthropic()],
 * })
 * ```
 */
export function gemini(options: gemini.Options = {}): Voice.Provider<'gemini'> {
  const apiKey = options.apiKey
  if (apiKey === undefined) return { id: 'gemini', model: options.model, provider: undefined }
  const provider: Provider.Provider<'google'> = {
    baseUrl: options.baseUrl ?? 'https://generativelanguage.googleapis.com/v1beta',
    async headers() {
      return { 'x-goog-api-key': typeof apiKey === 'function' ? await apiKey() : apiKey }
    },
    id: 'google',
    transport: options.transport ?? http(),
  }
  return { id: 'gemini', model: options.model, provider }
}

/** Types of {@link gemini}. */
export declare namespace gemini {
  type Options = {
    /**
     * The Gemini API key, sent as `x-goog-api-key` to mint each session's ephemeral token, or a
     * function that returns it for each session.
     * @default the client's `google` provider's
     */
    apiKey?: string | (() => string | Promise<string>) | undefined
    /**
     * The API base URL that `/auth_tokens` is appended to, such as a test server, used with
     * `apiKey`. Its origin also names the WebSocket.
     * @default 'https://generativelanguage.googleapis.com/v1beta'
     */
    baseUrl?: string | undefined
    /** The Gemini Live model. @default 'gemini-4-live' */
    model?: string | undefined
    /** Sends the token request, with `apiKey`. @default http() */
    transport?: Transport.Transport | undefined
  }
}
