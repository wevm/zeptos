/**
 * Transports: how a provider's requests reach its vendor. `http()` sends each request with `fetch`.
 * The engine writes the request, the provider adds its base URL and credentials, and its transport
 * sends it.
 * @module
 */

/** Sends a provider's requests. */
export type Transport = Http

/** A transport that sends each request with `fetch`. */
export type Http = {
  /** Sends one request. */
  request(request: Request): Promise<Response>
  /** The transport's kind. */
  type: 'http'
}

/** One request the engine wrote, for a transport to send. */
export type Request = {
  /** The request body the engine wrote. */
  body: Uint8Array<ArrayBuffer>
  /** The engine's headers, then the provider's. */
  headers: Headers
  /** The HTTP method. */
  method: string
  /** The session the request belongs to. */
  session: string
  /** Aborts when the session is disposed. */
  signal: AbortSignal
  /** The provider's base URL joined with the engine's path. */
  url: string
}

/**
 * Returns a {@link Transport} from a custom implementation.
 *
 * @example
 * ```ts
 * import { Transport } from 'zeptos'
 *
 * const transport = Transport.from({
 *   request: (request) => fetch(request.url, request),
 *   type: 'http',
 * })
 * ```
 */
export function from<const transport extends Transport>(transport: transport): transport {
  return transport
}
