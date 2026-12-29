/**
 * Points an example at a replay server: loaded with `--import` before the example, it sends each
 * request for a vendor's default origin to the origin in that vendor's `ZEPTOS_<VENDOR>_BASE_URL`
 * instead, so an example names no test origin of its own. The request still goes over real HTTP
 * to `zeptos-mock`.
 * @module
 */

/** Each default base URL an example uses, and the variable that replaces it. */
const routes = [
  { env: 'ZEPTOS_ACME_BASE_URL', from: 'https://api.acme.example' },
  { env: 'ZEPTOS_ANTHROPIC_BASE_URL', from: 'https://api.anthropic.com' },
  // The server that `serve.ts` runs for an app.
  { env: 'ZEPTOS_BRAIN_URL', from: 'https://brain.example.com' },
  // A Claude login's issuer, which refreshes a login past its deadline.
  { env: 'ZEPTOS_CLAUDE_ISSUER_URL', from: 'https://platform.claude.com' },
  { env: 'ZEPTOS_COMPATIBLE_BASE_URL', from: 'http://localhost:8080' },
  { env: 'ZEPTOS_GATEWAY_BASE_URL', from: 'https://gateway.example' },
  // The Gemini API, whose token requests name `/v1beta/auth_tokens`.
  { env: 'ZEPTOS_GEMINI_BASE_URL', from: 'https://generativelanguage.googleapis.com' },
  // A local zeptos-sim, where the local example queues its fault.
  { env: 'ZEPTOS_SIM_URL', from: 'http://localhost:7373' },
  { env: 'ZEPTOS_GROQ_BASE_URL', from: 'https://api.groq.com' },
  { env: 'ZEPTOS_OLLAMA_BASE_URL', from: 'http://localhost:11434' },
  // The engine names `/responses`, after the version the base URL holds.
  { env: 'ZEPTOS_OPENAI_BASE_URL', from: 'https://api.openai.com/v1' },
  { env: 'ZEPTOS_XAI_BASE_URL', from: 'https://api.x.ai' },
] as const
if (!routes.some((route) => process.env[route.env]))
  throw new Error('Set a ZEPTOS_<VENDOR>_BASE_URL to the replay server.')

const send = globalThis.fetch
globalThis.fetch = (input, init) => {
  const url = input instanceof Request ? input.url : String(input)
  for (const route of routes) {
    const replay = process.env[route.env]
    if (replay && url.startsWith(route.from))
      return send(replay + url.slice(route.from.length), init)
  }
  return send(input, init)
}
