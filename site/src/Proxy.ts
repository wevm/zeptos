/**
 * The landing agent's model proxy. The page runs the zeptos engine and sends its Messages requests
 * here, and the Worker adds the Anthropic key, which never reaches the page. A request must come
 * from the site's own pages, stay under the rate limit, and fit {@link limit}, which pins the
 * model and bounds what one request can spend.
 * @module
 */

/** The model the landing's agent runs. The proxy refuses any other. */
export const model = 'claude-haiku-5-5'

/** Code Mode's tools, the only tools the agent offers. Its cells reach the sandbox. */
const tools = new Set(['exec', 'wait'])

/** The most output tokens one request may ask for. */
const maxTokens = 8192

/** The most messages one request may carry, about 30 tool calls. */
const maxMessages = 64

/** The largest request body, enough for several reads of the README. */
const maxBytes = 1 << 20

/** What the Worker reads from its bindings. */
export type Env = {
  /** The Anthropic key, a Worker secret. Absent, the proxy answers 403. */
  ANTHROPIC_API_KEY?: string | undefined
  /** Another Messages endpoint, such as `zeptos-mock`, for development. */
  ANTHROPIC_BASE_URL?: string | undefined
  /** Cloudflare's rate limiter, keyed by client address. */
  LIMITER?: { limit(options: { key: string }): Promise<{ success: boolean }> } | undefined
}

type Body = {
  max_tokens?: unknown
  messages?: unknown
  model?: unknown
  stream?: unknown
  tools?: readonly { name?: unknown }[] | undefined
}

/**
 * Checks a Messages request body against the proxy's bounds and returns it with `max_tokens`
 * capped, or the reason it is refused.
 */
export function limit(text: string): { body: string } | { error: string } {
  if (text.length > maxBytes) return { error: 'request too large' }
  const body = (() => {
    try {
      return JSON.parse(text) as Body
    } catch {
      return undefined
    }
  })()
  if (!body || typeof body !== 'object') return { error: 'body is not JSON' }
  if (body.model !== model) return { error: `model must be ${model}` }
  if (body.stream !== true) return { error: 'stream must be true' }
  if (!Array.isArray(body.messages) || body.messages.length > maxMessages)
    return { error: `at most ${maxMessages} messages` }
  for (const tool of body.tools ?? [])
    if (typeof tool.name !== 'string' || !tools.has(tool.name))
      return { error: `tool ${String(tool.name)} is not offered` }
  const asked = typeof body.max_tokens === 'number' ? body.max_tokens : maxTokens
  return { body: JSON.stringify({ ...body, max_tokens: Math.min(asked, maxTokens) }) }
}

/** Answers `POST /api/anthropic/v1/messages`. */
export async function respond(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url)
  const refuse = (status: number, message: string) =>
    Response.json({ error: { message, type: 'zeptos_site' }, type: 'error' }, { status })
  if (request.method !== 'POST') return refuse(405, 'POST only')
  // Browsers send `Origin` on every POST, so a request without the site's own is not the page.
  if (request.headers.get('origin') !== url.origin) return refuse(403, 'not from this site')
  // The engine retries a 5xx, and a missing key will not appear on retry.
  if (!env.ANTHROPIC_API_KEY) return refuse(403, 'the demo has no model key')
  const address = request.headers.get('cf-connecting-ip') ?? 'local'
  if (env.LIMITER && !(await env.LIMITER.limit({ key: address })).success)
    return refuse(429, 'too many requests, try again in a minute')

  const checked = limit(await request.text())
  if ('error' in checked) return refuse(400, checked.error)
  const headers = new Headers({
    'anthropic-version': request.headers.get('anthropic-version') ?? '2023-06-01',
    'content-type': 'application/json',
    'x-api-key': env.ANTHROPIC_API_KEY,
  })
  const beta = request.headers.get('anthropic-beta')
  if (beta) headers.set('anthropic-beta', beta)
  const base = env.ANTHROPIC_BASE_URL ?? 'https://api.anthropic.com'
  const upstream = await fetch(`${base}/v1/messages`, {
    body: checked.body,
    headers,
    method: 'POST',
    signal: request.signal,
  })
  return new Response(upstream.body, {
    headers: {
      'cache-control': 'no-store',
      'content-type': upstream.headers.get('content-type') ?? 'text/event-stream',
    },
    status: upstream.status,
  })
}
