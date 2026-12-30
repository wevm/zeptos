/**
 * OpenAI: models the codex harness runs, over the Responses API with an API key or a ChatGPT login.
 * @module
 */
import type * as Provider from '../Provider.js'
import * as Models from '../internal/Models.js'
import { openai as models } from '../internal/Vendors.js'
import * as Transport from '../Transport.js'
import { http } from '../transports/http.js'

/**
 * Returns a provider that sends the codex harness's Responses requests to the OpenAI API, its key
 * as a bearer token, or with `plan` to ChatGPT's Codex backend on a ChatGPT login. A plan's
 * requests name the account and carry the body as a zstd frame, as native `zeptos` sends
 * them. The engine names the path `/responses`, so `baseUrl` includes the API version.
 * It does not stream over a WebSocket, offer web search, or list a model catalog.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { openai } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   providers: [openai({ apiKey: process.env.OPENAI_API_KEY })],
 * })
 * const session = await client.session.create({ harness: 'codex', model: 'my-gpt' })
 * ```
 */
export function openai(options: openai.Options = {}): Provider.Provider<'openai'> {
  const plan = options.plan
  const transport = options.transport ?? http()
  return {
    baseUrl:
      options.baseUrl ??
      (plan ? 'https://chatgpt.com/backend-api/codex' : 'https://api.openai.com/v1'),
    harness: 'codex',
    async headers() {
      if (plan) {
        const credentials = await plan()
        return {
          authorization: `Bearer ${credentials.accessToken}`,
          'chatgpt-account-id': credentials.accountId,
          'content-encoding': 'zstd',
        }
      }
      const key = typeof options.apiKey === 'function' ? await options.apiKey() : options.apiKey
      return key ? { authorization: `Bearer ${key}` } : {}
    },
    id: 'openai',
    models: () => Models.list(models),
    plan: plan !== undefined,
    // A subscription charges nothing for each token.
    price: (model) => (plan ? undefined : Models.find(models, model)?.price),
    transport: plan
      ? Transport.from({
          request: (request) => transport.request({ ...request, body: zstd(request.body) }),
          type: 'http',
        })
      : transport,
  }
}

/** Types of {@link openai}. */
export declare namespace openai {
  type Options = {
    /**
     * The API key sent as a bearer token, or a function that returns it for each request, such as
     * a short-lived key a secrets manager rotates. Omit it when the transport adds credentials
     * itself.
     */
    apiKey?: string | (() => string | Promise<string>) | undefined
    /**
     * The Responses API base URL, such as a gateway or a test server.
     * @default 'https://api.openai.com/v1', or 'https://chatgpt.com/backend-api/codex' with `plan`
     */
    baseUrl?: string | undefined
    /**
     * Returns a ChatGPT login's credentials, for each request, so a refreshed token takes effect at
     * once. Replaces `apiKey`.
     */
    plan?: (() => Credentials | Promise<Credentials>) | undefined
    /** Sends the requests, which stream responses as server-sent events. @default http() */
    transport?: Transport.Transport | undefined
  }

  /** A ChatGPT login's credentials. */
  type Credentials = {
    /** The access token, sent as a bearer token. */
    accessToken: string
    /** The ChatGPT account the token acts for, sent as `chatgpt-account-id`. */
    accountId: string
  }
}

/** The largest zstd block, `Block_Maximum_Size` for a 128 KiB window (RFC 8878, 3.1.1.2). */
const zstdBlock = 128 << 10

/**
 * `body` as one zstd frame of raw blocks (RFC 8878, 3.1.1), the bytes native `zeptos` writes: the
 * magic number, a frame header with a 128 KiB window and no content size, checksum, or
 * dictionary, then blocks of at most 128 KiB, the last one marked. It is not smaller, only the
 * encoding the Codex backend reads.
 */
function zstd(body: Uint8Array): Uint8Array<ArrayBuffer> {
  const blocks = Math.max(1, Math.ceil(body.length / zstdBlock))
  const out = new Uint8Array(6 + 3 * blocks + body.length)
  out.set([0x28, 0xb5, 0x2f, 0xfd, 0x00, 7 << 3])
  let at = 0
  let offset = 6
  for (;;) {
    const size = Math.min(body.length - at, zstdBlock)
    const last = at + size === body.length
    const header = (size << 3) | (last ? 1 : 0)
    out.set([header & 0xff, (header >> 8) & 0xff, (header >> 16) & 0xff], offset)
    out.set(body.subarray(at, at + size), offset + 3)
    offset += 3 + size
    at += size
    if (last) return out
  }
}
