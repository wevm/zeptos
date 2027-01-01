/**
 * Ollama: a local Ollama server's Chat Completions API, which the generic harness runs every model
 * on, with no key.
 * @module
 */
import type * as Provider from '../Provider.js'
import type * as Transport from '../Transport.js'
import { http } from '../transports/http.js'

/**
 * Returns a provider that sends the generic harness's Chat Completions requests to an Ollama
 * server, as the `ollama` entry of the engine's provider catalog (`bindings/zig/core/catalog.zig`) does. It
 * sends no credentials. The engine names the path `/chat/completions`, so `baseUrl` includes the
 * API version.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { ollama } from 'zeptos/providers'
 *
 * const client = Client.create({ providers: [ollama()] })
 * const session = await client.session.create({ harness: 'generic', model: 'qwen2.5:0.5b' })
 * ```
 */
export function ollama(options: ollama.Options = {}): Provider.Provider<'ollama'> {
  return {
    baseUrl: options.baseUrl ?? 'http://localhost:11434/v1',
    harness: 'generic',
    id: 'ollama',
    transport: options.transport ?? http(),
  }
}

/** Types of {@link ollama}. */
export declare namespace ollama {
  type Options = {
    /**
     * The Chat Completions base URL of the Ollama server, with its version.
     * @default 'http://localhost:11434/v1'
     */
    baseUrl?: string | undefined
    /** Sends the requests, which stream responses as server-sent events. @default http() */
    transport?: Transport.Transport | undefined
  }
}
