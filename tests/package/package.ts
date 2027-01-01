/**
 * Builds and runs a consumer of the Zig package from a packed release of this checkout:
 * `node tests/package/package.ts TAG ARCHIVES [TARGET...]`.
 *
 * ARCHIVES holds the release's libraries (tools/pack.sh), which a server on the loopback interface stands
 * in for the release to serve. The consumer has a cache of its own and no Blood compiler on its PATH, and
 * `.paths` in build.zig.zon filters what it reads of the tree. `examples/basic.zig` answers from a
 * recorded reply. Each TARGET, such as `aarch64-linux-musl`, is another that the consumer also links for.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Events from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import type * as Net from 'node:net'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Readline from 'node:readline'

const [tag, folder, ...targets] = process.argv.slice(2)
if (!tag || !folder) throw new Error('usage: package.ts TAG ARCHIVES [TARGET...]')

const root = Path.resolve(import.meta.dirname, '../..')
const archives = Path.resolve(folder)
const work = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-package-'))
const consumer = Path.join(work, 'consumer')
const path = (process.env['PATH'] ?? '').split(Path.delimiter)
const zig = process.env['ZIG'] ?? path.map((dir) => Path.join(dir, 'zig')).find((file) => Fs.existsSync(file))
if (!zig) throw new Error('package.ts needs zig in ZIG or on PATH')
const env = {
  ...process.env,
  PATH: path.filter((dir) => !Fs.existsSync(Path.join(dir, 'blood'))).join(Path.delimiter),
  ZIG_GLOBAL_CACHE_DIR: Path.join(work, 'cache'),
}

/** Runs a command to its end, with the output of its errors on this process's. */
async function run(file: string, args: readonly string[], cwd: string, more = {}): Promise<string> {
  const child = ChildProcess.spawn(file, args, {
    cwd,
    env: { ...env, ...more },
    stdio: ['ignore', 'pipe', 'inherit'],
  })
  let out = ''
  child.stdout.setEncoding('utf8').on('data', (text: string) => (out += text))
  const [code] = (await Events.once(child, 'close')) as [number | null]
  if (code !== 0) throw new Error(`${file} ${args[0]} exited with ${code}\n${out}`)
  return out.trim()
}

const fetched: string[] = []
const server = Http.createServer((request, response) => {
  const name = Path.basename(request.url ?? '')
  fetched.push(name)
  const file = Path.join(archives, name)
  if (!Fs.existsSync(file)) response.writeHead(404).end()
  else Fs.createReadStream(file).pipe(response.writeHead(200, { 'content-type': 'application/gzip' }))
})
try {
  await Events.once(server.listen(0, '127.0.0.1'), 'listening')
  const url = `http://127.0.0.1:${(server.address() as Net.AddressInfo).port}`

  // The release commit pins the archives in build.zig.zon, and GitHub packs that commit under one folder.
  const stage = Path.join(work, 'zeptos')
  Fs.mkdirSync(stage)
  // A runner has no identity, which the commit of the changed files needs.
  const author = ['-c', 'user.name=package', '-c', 'user.email=package@localhost']
  const commit = (await run('git', [...author, 'stash', 'create'], root)) || 'HEAD'
  const source = Path.join(work, 'source.tar')
  await run('git', ['archive', '-o', source, commit], root)
  await run('tar', ['-xf', source, '-C', stage], root)
  const zon = Path.join(stage, 'build.zig.zon')
  const release = `https://github.com/wevm/zeptos/releases/download/${tag}`
  const pins = Fs.readFileSync(zon, 'utf8')
  // A release job has pinned the archives already, where they will be published.
  if (pins.includes(release)) Fs.writeFileSync(zon, pins.replaceAll(release, url))
  else
    await run(zig, ['run', Path.join(root, 'tools/zigpins.zig'), '--', zig, zon, tag, archives, url], root, {
      ZIG_GLOBAL_CACHE_DIR: Path.join(work, 'pins'),
    })
  const archive = Path.join(work, 'zeptos.tar.gz')
  await run('tar', ['-czf', archive, '-C', work, 'zeptos'], root)

  Fs.cpSync(import.meta.dirname, consumer, { recursive: true })
  Fs.mkdirSync(Path.join(consumer, 'src'))
  Fs.copyFileSync(Path.join(root, 'examples/basic.zig'), Path.join(consumer, 'src/main.zig'))
  await run(zig, ['fetch', '--save=zeptos', archive], consumer)
  await run(zig, ['build', '--summary', 'failures'], consumer)
  for (const target of targets) {
    const prefix = ['--prefix', Path.join(work, target)]
    await run(zig, ['build', `-Dtarget=${target}`, ...prefix, '--summary', 'failures'], consumer)
    console.log(`linked for ${target}`)
  }

  const fixture = Path.join(root, 'tests/fixtures/anthropic/hello.json')
  const mock = ChildProcess.spawn(Path.join(consumer, 'zig-out/bin/zeptos-mock'), ['replay', fixture], {
    stdio: ['pipe', 'pipe', 'inherit'],
  })
  try {
    const [line] = (await Events.once(Readline.createInterface(mock.stdout), 'line')) as [string]
    const { port } = JSON.parse(line) as { port: number }
    const answer = await run(Path.join(consumer, 'zig-out/bin/consumer'), ['ping'], consumer, {
      ZEPTOS_ANTHROPIC_API_KEY: 'test',
      ZEPTOS_ANTHROPIC_BASE_URL: `http://127.0.0.1:${port}`,
    })
    if (!answer.includes('Hello from zeptos.')) throw new Error(`the consumer answered: ${answer}`)
    console.log(answer)
  } finally {
    // It ends with its stdin.
    mock.stdin.end()
  }
  console.log(`the consumer fetched ${fetched.join(', ')}`)
} finally {
  server.close()
  Fs.rmSync(work, { force: true, recursive: true })
}
