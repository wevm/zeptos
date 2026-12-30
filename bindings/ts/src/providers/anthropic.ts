/**
 * Anthropic: Claude models over the Messages API.
 * @module
 */
import type * as Provider from '../Provider.js'
import * as Models from '../internal/Models.js'
import { anthropic as models } from '../internal/Vendors.js'
import type * as Transport from '../Transport.js'
import { http } from '../transports/http.js'

/**
 * Returns a provider that sends Claude requests to the Anthropic Messages API, with an API key or
 * a Claude subscription's access token. With `plan`, the engine shapes the requests as Claude
 * Code's, as native `zeptos` does on a saved Claude login.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 * ```
 */
export function anthropic(options: anthropic.Options = {}): Provider.Provider<'anthropic'> {
  return {
    baseUrl: options.baseUrl ?? 'https://api.anthropic.com',
    async headers() {
      if (options.plan) return { authorization: `Bearer ${await options.plan()}` }
      const key = typeof options.apiKey === 'function' ? await options.apiKey() : options.apiKey
      return key ? { 'x-api-key': key } : {}
    },
    id: 'anthropic',
    models: () => Models.list(models),
    plan: options.plan !== undefined,
    // A subscription charges nothing for each token.
    price: (model) => (options.plan ? undefined : Models.find(models, model)?.price),
    transport: options.transport ?? http(),
  }
}

/** Types of {@link anthropic}. */
export declare namespace anthropic {
  type Options = {
    /**
     * The API key sent as `x-api-key`, or a function that returns it for each request, such as a
     * short-lived key a secrets manager rotates. Omit it when the transport adds credentials
     * itself.
     */
    apiKey?: string | (() => string | Promise<string>) | undefined
    /** The API origin, such as a gateway or a test server. @default 'https://api.anthropic.com' */
    baseUrl?: string | undefined
    /**
     * Returns a Claude subscription's access token, sent as a bearer token, for each request, so
     * a refreshed token takes effect at once. Replaces `apiKey`.
     */
    plan?: (() => string | Promise<string>) | undefined
    /** Sends the requests, such as `http({ fetch })` through a gateway. @default http() */
    transport?: Transport.Transport | undefined
  }
}
