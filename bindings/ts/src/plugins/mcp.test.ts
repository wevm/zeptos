/**
 * MCP servers on the wasm engine: the recorded exchange `zeptos/mcp-claude.json` makes ten calls to
 * two `zeptos-mock mcp` servers, `alpha` (the reference server, which speaks the 2026-07-28 era) and
 * `beta` (the legacy one, which refuses discovery). Their tool definitions and results must equal
 * what `zeptos --mcp-config` sends against the same servers, which `tests/golden/mcp-claude` records,
 * over stdio and over HTTP. The servers go in the replay case's order, `beta` first, so the engine
 * must sort what it sorts. Without the plugin the calls fail.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Plugin } from 'zeptos'
import { mcp } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import * as Replay from '../../test/Replay.js'

const root = new URL('../../../../', import.meta.url).pathname
const mock = process.env.ZEPTOS_MOCK ?? `${root}zig-out/bin/zeptos-mock`

/** The path of the MCP fixture `name`. */
const fixture = (name: string) => `${root}tests/fixtures/mcp/${name}.json`

type Tool = { name: string }
type Result = { content: unknown; is_error?: boolean; tool_use_id: string; type: string }
type Body = {
  messages: readonly { content: readonly Result[]; role: string }[]
  tools: readonly Tool[]
}

/** The MCP tool definitions of a first request and the tool results of the second. */
function mcpParts(first: Body, second: Body) {
  return {
    results: second.messages.at(-1)!.content,
    tools: first.tools.filter((tool) => tool.name.startsWith('mcp__')),
  }
}

/** Runs the exchange with `plugins`, and returns the answer and the two requests' MCP parts. */
async function run(plugins: readonly Plugin.Plugin[]) {
  const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-mcp-'))
  try {
    const server = await Replay.start({ fixture: 'zeptos/mcp-claude.json', record })
    const client = Client.create({
      plugins,
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: server.url })],
    })
    // The recorded exchange calls the tools directly, so Code Mode is off.
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const request = await session.send({ prompt: 'ping', requestId: 'r1' })
    const finished = await session.wait(request)
    await client.dispose()
    await server.close()
    const first = (await Replay.request(record, 0)).body as Body
    const second = (await Replay.request(record, 1)).body as Body
    return { finished, ...mcpParts(first, second) }
  } finally {
    await Fs.rm(record, { force: true, recursive: true })
  }
}

/** The parts `zeptos --mcp-config` sent, which `tests/golden/mcp-claude` records. */
async function golden() {
  const read = async (name: string) =>
    (
      JSON.parse(await Fs.readFile(`${root}tests/golden/mcp-claude/${name}`, 'utf8')) as {
        body: Body
      }
    ).body
  return mcpParts(await read('req-0.json'), await read('req-1.json'))
}

describe('mcp', () => {
  test('offers stdio servers and sends what zeptos sends', async () => {
    const outcome = await run([
      mcp({
        servers: [
          {
            args: ['mcp', `${root}tests/fixtures/mcp/legacy-stdio.json`],
            command: mock,
            name: 'beta',
          },
          {
            args: ['mcp', `${root}tests/fixtures/mcp/everything-stdio.json`],
            command: mock,
            name: 'alpha',
          },
        ],
      }),
    ])
    const expected = await golden()

    expect(outcome.finished.result?.ok?.message).toBe('Done.')
    expect(outcome.tools).toStrictEqual(expected.tools)
    expect(outcome.results).toStrictEqual(expected.results)
  })

  test('offers HTTP servers and sends what zeptos sends', async () => {
    const alpha = await Replay.start({ fixture: 'mcp/everything-http.json', mode: 'mcp' })
    const beta = await Replay.start({ fixture: 'mcp/legacy-http.json', mode: 'mcp' })
    const outcome = await run([
      mcp({
        servers: [
          { name: 'beta', url: `${beta.url}/mcp` },
          { name: 'alpha', url: `${alpha.url}/mcp` },
        ],
      }),
    ])
    const expected = await golden()

    expect(outcome.finished.result?.ok?.message).toBe('Done.')
    expect(outcome.tools).toStrictEqual(expected.tools)
    expect(outcome.results).toStrictEqual(expected.results)
  })

  test('fails each call without the plugin', async () => {
    const outcome = await run([])

    expect(outcome.tools).toStrictEqual([])
    expect(outcome.results.every((result) => result.is_error === true)).toBe(true)
  })

  test('opens a server that sends no instructions', async () => {
    const client = Client.create({
      plugins: [
        mcp({
          servers: [
            {
              args: ['mcp', fixture('quiet-stdio')],
              command: mock,
              name: 'quiet',
            },
          ],
        }),
      ],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
    })
    const session = await client.session.create({ id: 'quiet', model: 'claude-opus-5-5' })

    expect(session.id).toBe('quiet')
    await client.dispose()
  })

  // The Zig SDK runs a session on its caller's thread, so no scenario cancels a call midway.
  test.each(['stdio', 'http'])('tells a server over %s of a canceled call', async (transport) => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-mcp-'))
    const model = await Replay.start({ fixture: 'zeptos/mcp-cancelled-turn.json', record })
    const tools =
      transport === 'http'
        ? await Replay.start({ fixture: 'mcp/cancelled-http.json', mode: 'mcp' })
        : undefined
    const client = Client.create({
      parallelTools: true,
      plugins: [
        mcp({
          servers: [
            tools
              ? { name: 'slow', url: `${tools.url}/mcp` }
              : { args: ['mcp', fixture('cancelled-stdio')], command: mock, name: 'slow' },
          ],
        }),
      ],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: model.url })],
    })
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    // The server answers `ready` after 400 ms, so it has the call of `hold` by then.
    const ready = new Promise<void>((resolve) => {
      session.on('events', (events) => {
        if (events.some((event) => event.type === 'tool.result')) resolve()
      })
    })
    const first = await session.send({ prompt: 'call both tools' })
    await ready
    await session.cancel()
    await session.wait(first)
    await session.wait(await session.send({ prompt: 'list the calls that ended' }))

    const heard = (await Replay.request(record, 2)).body as Body
    expect(heard.messages.at(-1)!.content[0]!.content).toStrictEqual([
      { text: `given up: ${transport === 'http' ? 5 : 4}`, type: 'text' },
    ])
    await client.dispose()
    await model.close()
    await tools?.close()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('kills a server that ignores the end of its stdin and SIGTERM', async () => {
    const temporary = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-mcp-'))
    const pidFile = Path.join(temporary, 'pid')
    const script = `trap '' TERM; echo $$ > "$2"; "$0" mcp "$1"; while :; do sleep 0.2; done`
    const client = Client.create({
      plugins: [
        mcp({
          servers: [
            {
              args: ['-c', script, mock, fixture('silent-stdio'), pidFile],
              command: 'sh',
              name: 'stubborn',
            },
          ],
        }),
      ],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
    })
    await client.session.create({ model: 'claude-opus-5-5' })
    const pid = Number(await Fs.readFile(pidFile, 'utf8'))
    const alive = () => {
      try {
        return process.kill(pid, 0)
      } catch {
        return false
      }
    }
    expect(alive()).toBe(true)

    await client.dispose()
    await expect.poll(alive, { timeout: 10_000 }).toBe(false)
    await Fs.rm(temporary, { force: true, recursive: true })
  })

  test('fails the session when a server cannot start', async () => {
    const client = Client.create({
      plugins: [mcp({ servers: [{ command: `${root}zig-out/bin/no-such-server`, name: 'gone' }] })],
      providers: [anthropic({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9' })],
    })

    await expect(client.session.create({ model: 'claude-opus-5-5' })).rejects.toMatchObject({
      name: 'Mcp.ConnectError',
      reason: 'connect-failed',
    })
  })
})
