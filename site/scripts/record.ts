/**
 * Records the landing agent's first turn into `src/agent/cached.json`, which the page replays on
 * load, so visitors watch a real answer without a model call each. It opens the page's session,
 * sends `Setup.prompt`, and keeps each response's SSE bytes with their times. Requests pass
 * `Proxy.limit` and gain the key here, as the Worker's proxy does.
 *
 * A model call costs money, so it stops after an estimate unless run with `--yes`.
 * `ANTHROPIC_BASE_URL` points it at another endpoint, such as `zeptos-mock`.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'
// Node runs the package's sources, so this imports them by path, with
// `--import ../bindings/ts/scripts/internal/resolve.ts` to find their `.ts` files.
import * as Lite from '../../bindings/ts/src/lite/index.ts'
import * as Plugins from '../../bindings/ts/src/plugins/index.ts'
import * as Providers from '../../bindings/ts/src/providers/index.ts'
import type * as Model from '../src/agent/Model.ts'
import * as Setup from '../src/agent/Setup.ts'
import * as Proxy from '../src/Proxy.ts'

const site = Path.resolve(import.meta.dirname, '..')
const base = process.env.ANTHROPIC_BASE_URL ?? 'https://api.anthropic.com'
const key = process.env.ANTHROPIC_API_KEY
if (!key) throw new Error('ANTHROPIC_API_KEY is not set.')
if (base === 'https://api.anthropic.com' && !process.argv.includes('--yes')) {
  process.stdout.write(
    `Records "${Setup.prompt}" on ${Proxy.model}: about 4 model calls of 3,000 to 20,000 input ` +
      'tokens each. Run again with --yes to spend it.\n',
  )
  process.exit(0)
}

const responses: Model.Chunk[][] = []
const transport: Lite.Transport.Transport = {
  async request(request) {
    const checked = Proxy.limit(new TextDecoder().decode(request.body))
    if ('error' in checked) throw new Error(`The proxy would refuse this request: ${checked.error}`)
    const headers = new Headers(request.headers)
    headers.set('x-api-key', key)
    const started = performance.now()
    const response = await fetch(request.url, {
      body: checked.body,
      headers,
      method: 'POST',
    })
    if (!response.ok || !response.body)
      throw new Error(`${response.status}: ${await response.text()}`)
    const chunks: Model.Chunk[] = []
    responses.push(chunks)
    const decoder = new TextDecoder()
    const tap = new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) {
        chunks.push([Math.round(performance.now() - started), decoder.decode(chunk)])
        controller.enqueue(chunk)
      },
    })
    return new Response(response.body.pipeThrough(tap), response)
  },
  type: 'http',
}

const repo = JSON.parse(Fs.readFileSync(Path.join(site, 'public/repo.json'), 'utf8')) as Record<
  string,
  string
>
const session = await Setup.open({
  baseUrl: base,
  files: repo,
  lite: Lite,
  module: await WebAssembly.compile(Fs.readFileSync(Path.join(site, 'public/zeptos.wasm'))),
  plugins: Plugins,
  providers: Providers,
  transport,
})
const request = await session.send({ prompt: Setup.prompt })
const result = await session.wait(request)
if (result.status !== 'completed') throw new Error(`The turn ended ${result.status}.`)

const recording: Model.Recording = { model: Proxy.model, prompt: Setup.prompt, responses }
Fs.writeFileSync(
  Path.join(site, 'src/agent/cached.json'),
  `${JSON.stringify(recording, null, 2)}\n`,
)
process.stdout.write(`Recorded ${responses.length} responses from ${base}.\n`)
