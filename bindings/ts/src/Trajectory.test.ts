/**
 * Trajectories against native `zeptos exec --trajectory`: each script runs through a session on the
 * wasm engine with the `trajectory()` plugin, which folds its log and its agents' events, and
 * through `zeptos`, and the two documents must be the same text, in the same field order, once the
 * session id and version, which each host names, are replaced and the tool arguments' whitespace is
 * read away. The scripts are the ones `zig build replay` checks `--trajectory` on.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Trajectory } from 'zeptos'
import { trajectory, workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import * as Replay from '../test/Replay.js'

const root = new URL('../../../', import.meta.url)

/** `doc` with its session id and version replaced, as `zeptos` and this package each name them. */
function normalized(doc: Trajectory.Trajectory): unknown {
  const text = Replay.spawnSessions(JSON.stringify(doc))
    .replaceAll(`"${doc.session_id}"`, '"s"')
    .replaceAll(`"version":"${doc.agent.version}"`, '"version":"v"')
  return JSON.parse(text)
}

describe('trajectory', () => {
  test.each([
    // Parallel calls in one reply, a compaction between replies, and an agent the root spawns.
    ['bash-parallel.json', 0],
    ['compact-auto.json', 0],
    ['agents-spawn.json', 1],
  ])('folds %s as zeptos exec --trajectory writes it', async (script, maxDepth) => {
    const dir = await Fs.realpath(await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-trajectory-')))
    await Fs.mkdir(Path.join(dir, 'ts'))
    await Fs.mkdir(Path.join(dir, 'native'))

    const server = await Replay.start({ fixture: `zeptos/${script}`, mode: 'script' })
    const client = Client.create({
      plugins: [trajectory(), workspace({ root: Path.join(dir, 'ts') })],
      providers: [anthropic({ apiKey: 'sk-replay', baseUrl: server.url })],
    })
    const session = await client.session.create({
      id: 's1',
      model: 'custom-claude',
      orchestration: 'direct',
      ...(maxDepth > 0 ? { maxDepth } : {}),
    })
    await session.send({ prompt: 'go', requestId: 'r1' })
    await session.settle()
    const ours = await session.trajectory.get({ version: '0.0.0' })
    await client.dispose()
    await server.close()

    const native = await Replay.start({ fixture: `zeptos/${script}`, mode: 'script' })
    const file = Path.join(dir, 'trajectory.json')
    await new Promise<void>((resolve, reject) => {
      const child = ChildProcess.execFile(
        new URL('zig-out/bin/zeptos', root).pathname,
        [
          'exec',
          '--orchestration',
          'direct',
          '--ephemeral',
          '-m',
          'custom-claude',
          '--max-depth',
          String(maxDepth),
          '--trajectory',
          file,
          'go',
        ],
        {
          cwd: Path.join(dir, 'native'),
          env: {
            ...process.env,
            ZEPTOS_ANTHROPIC_API_KEY: 'sk-replay',
            ZEPTOS_ANTHROPIC_BASE_URL: native.url,
          },
        },
        (error) => (error ? reject(error) : resolve()),
      )
      child.stdin?.end()
    })
    await native.close()
    const theirs = JSON.parse(await Fs.readFile(file, 'utf8')) as Trajectory.Trajectory

    expect(JSON.stringify(normalized(ours))).toBe(JSON.stringify(normalized(theirs)))
    await Fs.rm(dir, { force: true, recursive: true })
  })
})
