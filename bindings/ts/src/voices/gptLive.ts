/**
 * GPT-Live as a voice vendor, for the `voice()` plugin and `session.voice.create`.
 * @module
 */
import { openai } from '../providers/openai.js'
import type * as Transport from '../Transport.js'
import type * as Voice from '../Voice.js'

/**
 * Returns GPT-Live as a voice vendor. With `apiKey` or `baseUrl`, the voice creates its GPT-Live
 * sessions with them. Without either, it uses the client's `openai` provider, so a client that
 * already has one passes no key twice.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { voice } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 * import { gptLive } from 'zeptos/voices'
 *
 * const client = Client.create({
 *   plugins: [voice({ provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }) })],
 *   providers: [anthropic()],
 * })
 * ```
 */
export function gptLive(options: gptLive.Options = {}): Voice.Provider<'gpt-live'> {
  const own = options.apiKey !== undefined || options.baseUrl !== undefined
  return {
    id: 'gpt-live',
    model: options.model,
    provider: own
      ? openai({ apiKey: options.apiKey, baseUrl: options.baseUrl, transport: options.transport })
      : undefined,
  }
}

/** Types of {@link gptLive}. */
export declare namespace gptLive {
  type Options = {
    /**
     * The OpenAI API key sent as a bearer token, or a function that returns it for each session.
     * @default the client's `openai` provider's
     */
    apiKey?: string | (() => string | Promise<string>) | undefined
    /**
     * The API base URL that `/live/sessions` is appended to, such as a gateway or a test server.
     * @default 'https://api.openai.com/v1' with `apiKey`, else the client's `openai` provider's
     */
    baseUrl?: string | undefined
    /** The GPT-Live model. @default 'gpt-live-1.1' */
    model?: string | undefined
    /** Sends the session request, with `apiKey` or `baseUrl`. @default http() */
    transport?: Transport.Transport | undefined
  }
}
