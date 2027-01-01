/**
 * Calls of the workspace tools, `zw_*`: sessions of an agent on a disk in memory. Files, edits, patches
 * and rules share one pool of lines, so an edit often finds its text. Between two calls another program
 * may change the disk, and the host may fail a call of the module.
 * @module
 */
import * as Files from './internal/Files.ts'
import type * as Module from './internal/Module.ts'
import type * as Random from './internal/Random.ts'

export const fields = [
  'kind', 'is_error', 'keep_output', 'timeout_ms', 'stream_cap', 'background', 'kill_on_timeout', 'limit_ms', 'output_cap',
]
export const files = true
export const prefix = 'zw'
export const texts = [
  ['text'], ['cwd'], ['output'], ['marker'], ['output_cap_marker'], ['task', 9],
] as const

const bytesOf = Files.bytesOf
const encoder = new TextEncoder()
const alphabet = '0123456789abcdefghijklmnopqrstuvwxyz'
const home = '/home/u'
const codes = [
  'EACCES', 'ENOENT', 'ENOTDIR', 'ELOOP', 'EIO', 'EUNKNOWN', '', '\xff\xfe', 'rename: EACCES', 'create temp file: ENOSPC', 'a: b: EROFS', 'E'.repeat(5000),
] as const
const names = [
  'a.txt', 'b.ts', 'c', 'src/d.zig', 'src/e f.md', 'src/deep/g.txt', "it's.txt", 'é.txt', 'README.md', '.env', 'x.ipynb', 'i.png', 'j.JPG', 'k.pdf', 'l.bin', 'm.tar.gz', 'n.webp',
] as const
const lines = [
  'fn main() {', '  return 1', '\treturn 1', '}', '', ' ', 'one', 'two  ', '  three', 'four\r', 'é “quoted” – dash', 'é "quoted" - dash', 'a\u00a0b', 'a b', "it's", '$HOME `x` \\n', 'x = [1, 2]', '*** End Patch', '@@ one', '-minus', '+plus', '#', '# Title', '\ufeffone', '日本語',
] as const
const rules = [
  '---', '---', 'paths: src/**', 'paths:', '  - "**"', '  - src/**', 'paths: [a, "**"]', 'description: does a thing', 'description: >', 'description: |', '  folded text # kept', "description: 'it''s' # no", 'description: "a \\"b\\" \\n c"', 'name: format', 'name: ""', 'when_to_use: on edits', 'disable-model-invocation: true', 'disable-model-invocation: TRUE', '# Heading', '- item', '1. item', '', '', '```', '````', '~~~', '    indented @a.txt', '<!-- note -->', '<!-- open', 'close --> rest', 'see @a.txt and @src/deep/g.txt.', '@README.md', '`@a.txt` @./c *@b.ts*', '@~/notes.md', '@/home/u/w/c', '@it\\ has\\ space', '@../up.md', 'é – text', 'x'.repeat(200),
] as const
/** How many of `rules` belong to front matter. */
const frontLines = rules.indexOf('# Heading')
const scripts = [
  'ls -la', 'echo hi', "echo 'it'\\''s'", 'sleep 5', 'sleep 5 && ls', ' sleep 2 ; ls', 'sleepy', 'sleep', 'sleep 1.5s', 'sleep 30 | cat', 'cd src && ls', 'true\nsleep 9', '', '  ', 'make -j4 &', 'sleep 2m; echo done', 'for i in 1 2; do sleep 1; done', 'echo é', 'sleep 1e3', 'sleep 3 4',
] as const
const outputs = [
  '', 'ok\n', 'line one\nline two\n', '\n\n', '  \n', '\u001b[31mred\u001b[0m\n', '\u001b[2', '\u001b', 'Continue? ', 'Do you want to proceed?', 'overwrite? (y/n) ', 'Are you sure?\n', 'undo you?', 'Press ENTER to go on', '<b>&amp;</b>', '\n[exited with code 0]\n', '\n[killed]\n', 'é日本語', '\xff\xfe', 'x'.repeat(1100),
] as const
const images = [
  '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x02\x00\x00\x00\x03\x08\x02', '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x0f\xa0\x00\x00\x00\x03', '\x89PNG\r\n\x1a\n\x00\x00',
  '\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x03\x00\x02\x00', '\xff\xd8\xff\xff\xe0\x00\x04ab\xff\xc4\x00\x02\xff\xc2\x00\x11\x08\x00\x03\x09\x02\x00', '\xff\xd8\xff\xe0\x00\x01', 'GIF89a\x02\x01\x03\x00', 'GIF87a\x00\x00\x03\x00',
  'RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x01\x01\x00\x02\x00\x00', 'RIFF\x00\x00\x00\x00WEBPVP8L\x0a\x00\x00\x00\x2f\x01\x41\x10\x00\x00\x00\x00\x00\x00', 'RIFF\x00\x00\x00\x00WEBPVP8 \x0a\x00\x00\x00\x00\x00\x00\x9d\x01\x2a\x05\x00\x06\x00', 'RIFF\x00\x00\x00\x00WEBPVP8?' + '\x01'.repeat(20),
  ' <!DOCTYPE html><p>no</p>', '<svg>', '<?xml version="1.0"?>', '{"error":1}', '%PDF', 'plain', '', '\x00\x01\x02\xff',
  '%PDF-1.4\n<</Type/Pages/Count 2>>endobj', '%PDF-1.4\n<</Type /Pages /Count 11>>endobj<</Type/Page>>endobj', '%PDF-1.4\n<</Type/Catalog>>endobj', '%PDF-1.4 <<>>stream/Type/Pages/Count 20 endobj <</Type/Font/Type/Pages/Count 4294967296>>endobj',
] as const

export function* calls(random: Random.Random): Generator<Module.Call, void, Module.Answer> {
  const list = <item>(most: number, item: () => item) => Array.from({ length: random.below(most + 1) }, item)
  const damaged = (text: string | Uint8Array) => {
    const value = typeof text === 'string' ? encoder.encode(text) : text
    return random.chance(60) ? random.damage(value) : value
  }
  const quote = (text: string) => (random.chance(10) ? random.quote(text) : JSON.stringify(text))
  /** A JSON object of `members`, now and then with one missing, repeated, unknown or of another type. */
  const object = (members: readonly (readonly [string, string | undefined])[]) => {
    const parts = members.flatMap(([name, value]) => {
      if (value === undefined || random.chance(80)) return []
      const given = `${quote(name)}:${random.chance(50) ? random.json(1) : value}`
      return random.chance(80) ? [given, `${quote(name)}:${random.json(0)}`] : [given]
    })
    if (random.chance(60)) parts.push(`${random.quote(random.text())}:${random.json(1)}`)
    if (random.chance(10)) parts.reverse()
    return damaged(random.chance(150) ? random.json(2) : `{${parts.join(random.chance(9) ? ' , ' : ',')}}`)
  }
  const maybe = (n: number, value: () => string) => (random.chance(n) ? value() : undefined)
  const number = () =>
    random.chance(6)
      ? random.pick(['0', '-1', '-0', '1.5', '2.0', '1e3', '1e30', '"7"', '" 3 "', '"+2"', '"1e1"', '"2.5"', '"x"', '9223372036854775807', '9223372036854775808', '18446744073709551615', '18446744073709551616', '1e999'])
      : `${random.below(12)}`
  const flag = () => random.pick(['true', 'true', 'false', '"true"', '1'])
  const body = () => {
    const most = random.chance(12) ? 60 : 9
    return list(most, () => random.pick(lines)).join(random.pick(['\n', '\n', '\n', '\r\n'])) + random.pick(['\n', '\n', '', '\r\n'])
  }
  const cell = () =>
    object([
      ['cell_type', maybe(2, () => quote(random.pick(['code', 'markdown', 'raw'])))],
      ['id', maybe(3, () => quote(random.text()))],
      ['source', random.chance(2) ? quote(body()) : JSON.stringify(list(3, () => random.pick(lines) + '\n'))],
      ['outputs', maybe(2, () => `[${list(3, () => {
        const text = random.chance(9) ? 'y'.repeat(random.below(12_000)) : random.pick(lines)
        const data = Buffer.from(random.pick(images), 'latin1').toString('base64')
        return decode(object([
          ['output_type', quote(random.pick(['stream', 'error', 'display_data', 'execute_result', 'other']))],
          ['text', maybe(2, () => quote(text))], ['ename', maybe(2, () => quote('E'))], ['evalue', maybe(2, () => quote(text))],
          ['traceback', maybe(2, () => JSON.stringify(list(3, () => random.pick(lines))))],
          ['data', maybe(2, () => decode(object([
            ['text/plain', maybe(2, () => JSON.stringify([text, 'z']))],
            [random.pick(['image/png', 'image/jpeg', 'text/html']), quote(random.chance(6) ? data.replace(/=+$/, '') : `${data.slice(0, 20)}\n${data.slice(20)}`)],
          ])))],
        ]))
      }).join(',')}]`)],
    ])
  const notebook = () =>
    object([
      ['cells', `[${list(4, () => decode(cell())).join(',')}]`],
      ['metadata', maybe(2, () => `{"language_info":{"name":${quote(random.pick(['python', 'R', 'julia']))}}}`)],
      ['nbformat', '4'],
    ])
  /** The bytes of a file, by the kind its name promises most of the time. */
  const content = (name: string): Uint8Array => {
    if (/\.(png|jpg|pdf|webp)$/i.test(name) || random.chance(60)) {
      const filled = random.chance(40) ? random.pick([300_001, 1_500_001, 3_000_001]) : random.below(40)
      return Uint8Array.from(Buffer.concat([bytesOf(random.pick(images)), Buffer.alloc(filled, 120)]))
    }
    if (name.endsWith('ipynb')) return notebook()
    if (random.chance(300)) {
      const line = random.pick(['x'.repeat(random.below(90_000)), random.pick(lines), 'word '.repeat(20)]) + '\n'
      return encoder.encode(line.repeat(Math.ceil((random.pick([90_000, 120_000, 262_000, 263_000, 3_300_000]) + random.below(900)) / encoder.encode(line).length)))
    }
    return damaged(body())
  }
  const rule = () => {
    const some = (from: number, to: number) => list(random.chance(9) ? 40 : 7, () => rules[from + random.below(to - from)]!)
    // Front matter comes first in the list of lines. Now and then the parts are mixed.
    const text = random.chance(5) ? some(0, rules.length) : [...(random.chance(3) ? [] : ['---', ...some(2, frontLines), '---']), ...some(frontLines, rules.length)]
    return damaged(text.join(random.chance(20) ? '\r\n' : '\n') + random.pick(['\n', '\n', '']))
  }

  while (true) {
    const root = random.pick(['/home/u/w', '/home/u/w', '/home/u/w/src', '/w', '/', '/home/u/w/', '/home/u/w/./src/..'])
    /** The last bytes that the generator wrote to each path, which an edit takes its text from. */
    const known = new Map<string, string>()
    const plans: { background: boolean; id: string; key: string; moved: boolean }[] = []
    const commands: { key: string; tree: string | undefined }[] = []
    const ids: string[] = []
    /** Tasks that were said to run in the background. */
    const running: string[] = []
    let keys = 0
    const base = root === '/' ? '' : root.replace(/\/$/, '')
    const path = () => {
      const files = [...known.keys()].filter((at) => at.startsWith(`${base}/`))
      if (files.length > 0 && random.chance(2)) {
        const at = random.pick(files)
        return random.chance(2) ? at : at.slice(base.length + 1)
      }
      const name = random.pick(names)
      const kind = random.below(12)
      if (kind < 4) return name
      if (kind < 9) return `${base}/${name}`
      if (kind === 9) return random.pick([`./${name}`, `../w/${name}`, `src/../${name}`, `${name}/`, `${name}/x`, `~/${name}`])
      if (kind === 10) return random.pick(['link', 'loop', 'dangling', 'up/a.txt', 'up', 'socket', 'src', '', '.', '/', '..', 'new/deep/file.txt', 'chain', 'n'.repeat(256)])
      return ids.length > 0 ? `/tmp/zeptos/s/tasks/${random.pick(ids)}.output` : random.text()
    }
    const put = (at: string, bytes: Uint8Array) => {
      const full = at.startsWith('/') ? at : `${base}/${at}`
      known.set(full, decode(bytes))
      return (disk: Files.Files) => disk.put(full, bytes)
    }
    const textAt = (at: string) => known.get(at.startsWith('/') ? at : `${base}/${at}`) ?? ''
    const acts = (many: readonly ((disk: Files.Files) => void)[]) => (disk: Files.Files) => many.forEach((act) => act(disk))
    const rulesOf = () => {
      const folder = random.pick([home, '/home', base, base, base, `${base}/src`, home, `${home}/.zeptos`, `${home}/.codex`, '/codex'])
      const skill = random.pick(['lint', 'fmt', 'deep/one', '.hidden', 'a/b/c/d/e/f/g'])
      const file = random.pick([
        'CLAUDE.md', 'CLAUDE.local.md', 'AGENTS.md', 'AGENTS.md', 'AGENTS.override.md', '.claude/CLAUDE.md', '.claude/rules/a.md', '.claude/rules/b/c.md', '.claude/rules/b/d.txt',
        `.claude/skills/${skill}/SKILL.md`, `.agents/skills/${skill}/SKILL.md`, `.codex/skills/${skill}/SKILL.md`, `skills/${skill}/SKILL.md`, 'notes.md', 'up.md', 'it has space', '.git/HEAD',
      ])
      return put(`${folder}/${file}`, rule())
    }
    const change = (): ((disk: Files.Files) => void) => {
      const kind = random.below(20)
      const at = random.pick(names)
      if (kind < 9) return put(at, content(at))
      if (kind < 13) return rulesOf()
      if (kind === 13) return (disk) => disk.remove(`${base}/${at}`)
      if (kind === 14) return (disk) => disk.folder(`${base}/${at}`)
      if (kind === 15) {
        const many = random.below(4) + 1
        const after = random.below(8)
        const code = random.pick(codes)
        const fault = random.pick([{ kind: 'growing' }, { kind: 'wrong' }, { kind: 'code', text: code }, { kind: 'code', text: code }] as const)
        return (disk) => {
          for (let i = 0; i < many; i++) disk.fail(after + i, fault)
        }
      }
      if (kind === 16) {
        const most = random.pick([1, 7, 4096, 65_536, 1e9])
        return (disk) => disk.most(most)
      }
      const [link, target] = random.pick([
        ['link', 'a.txt'], ['link', `${base}/src/d.zig`], ['dangling', 'nowhere/x'], ['dangling', 'gone.txt'], ['loop', 'loop'], ['up', '..'], ['chain', 'link'], ['chain', 'dangling'], ['c', 'src'], ['CLAUDE.md', 'a.txt'], ['AGENTS.md', '/home/u/AGENTS.md'],
      ] as const)
      if (kind === 17) return (disk) => disk.other(`${base}/socket`)
      return (disk) => {
        disk.remove(`${base}/${link}`)
        disk.link(`${base}/${link}`, target)
      }
    }
    /** A part of a file, most often whole lines, with a change now and then. */
    const piece = (text: string) => {
      if (random.chance(25)) return random.pick(['', random.pick(lines), random.text()])
      const shown = text.replaceAll('\r\n', '\n')
      if (random.chance(4)) return shown.slice(random.below(shown.length + 1)).slice(0, 1 + random.below(20))
      const all = shown.split('\n')
      const from = random.below(all.length)
      // Zig's search takes the product of both lengths on a text of one letter.
      const most = text.length > 100_000 ? 200 : text.length
      const part = all.slice(from, from + 1 + random.below(3)).join('\n').slice(0, most)
      if (random.chance(5)) return part.replaceAll('"', '“').replaceAll(' ', random.pick([' ', '  ', '\u00a0']))
      return random.chance(9) ? `${part}\n` : part
    }
    const patch = () => {
      const files = Array.from({ length: 1 + random.below(3) }, () => {
        const at = path()
        const kind = random.below(8)
        if (kind === 0) return [`*** Delete File: ${at}`]
        if (kind < 3) return [`*** Add File: ${at}`, ...list(4, () => `+${random.pick(lines)}`)]
        const text = textAt(at).split('\n').map((line) => (random.chance(9) ? line : line.replace(/\r$/, '')))
        const chunks = Array.from({ length: 1 + random.below(3) }, () => {
          const from = random.below(text.length)
          const part = text.slice(from, from + 1 + random.below(4)).flatMap((line) => {
            const loose = random.chance(12) ? `${line.trim()} `.replaceAll('"', '”') : line
            const kind = random.below(5)
            if (kind === 0) return [`-${loose}`, `+${random.pick(lines)}`]
            if (kind === 1) return [`-${loose}`]
            if (kind === 2) return [` ${loose}`, `+${random.pick(lines)}`]
            return random.chance(20) && loose === '' ? [''] : [` ${loose}`]
          })
          const head = random.pick(['@@', '@@', `@@ ${random.pick(text)}`, '', '@@ ', `@@${random.pick(lines)}`])
          return [...(head === '' ? [] : [head]), ...part, ...(random.chance(8) ? ['*** End of File'] : [])]
        })
        return [`*** Update File: ${at}`, ...(random.chance(8) ? [`*** Move to: ${path()}`] : []), ...chunks.flat()]
      })
      const all = ['*** Begin Patch', ...files.flat(), '*** End Patch']
      if (random.chance(15)) all.splice(random.below(all.length), 1)
      if (random.chance(20)) all.splice(random.below(all.length), 0, random.pick(lines))
      const text = all.join(random.chance(20) ? '\r\n' : '\n') + random.pick(['', '', '\n', ' \n'])
      return random.chance(15) ? `<<'EOF'\n${text}\nEOF` : text
    }
    const script = () => {
      if (random.chance(3)) return random.pick(scripts)
      const quoted = random.pick(["'EOF'", '"EOF"', 'EOF', "'E F'", "'EOF", ''])
      const cd = random.pick(['', '', '', 'cd src && ', "cd 'src' && ", 'cd "src"&&', 'cd $X && ', 'cd src; '])
      const rest = random.pick(['', '', '\n', '\nls\n', ' && ls', '\necho done'])
      return `${random.pick(['', ' '])}${cd}${random.pick(['apply_patch', 'apply_patch', 'applypatch', 'apply'])} ${random.pick(['<<', '<<', '<<-', '<< '])}${quoted}\n${patch()}\nEOF${rest}`
    }
    const command = () => (random.chance(40) ? 'x'.repeat(random.pick([300, 1 << 20, (1 << 20) + 1])) : random.chance(5) ? random.text() : random.pick(scripts))
    const output = () => {
      if (random.chance(25)) return bytesOf(random.pick(outputs).repeat(1 + random.below(400)))
      return bytesOf(list(4, () => random.pick(outputs)).join(''))
    }
    const draw = () => {
      const low = BigInt(random.below(busy ? 200 : random.chance(3) ? 48 : 12))
      const high = random.chance(4) ? BigInt(random.below(2 ** 32)) << 32n : 0n
      const value = low | high
      const id = `b${Array.from({ length: 8 }, (_, i) => alphabet[Number((value >> BigInt(i * 8)) & 255n) % 36]).join('')}`
      return { id, value }
    }
    const idOf = () => {
      if (running.length > 0 && !random.chance(5)) return random.pick(running)
      return ids.length > 0 && !random.chance(9) ? random.pick(ids) : 'b00000000'
    }
    const end = () => [random.below(random.chance(9) ? 6 : 5), random.pick([0, 0, 1, 2, 127, 137, 139, 143, 130, 255, -1, 2147483647, -2147483648])] as const
    const mode = () => (random.chance(5) ? random.pick(['-1', '4294967295', '4294967296', '420.0', '"420"', '1e2', '1.5', 'null']) : random.pick(['420', '493', '448', '511']))
    const inner = () => random.pick(['/a', '/a/b', '/a/b/c', '/d', "/it's", '/é', '/x/y', ...(random.chance(9) ? ['/../e', 'a', '/', '/a//b', '/a/./b', ''] : [])])
    const bare = (text: string) => (random.chance(12) ? JSON.stringify([...encoder.encode(text)]) : quote(text))
    const baseOf = () =>
      random.chance(5)
        ? random.pick(['null', '{}', '[]', '1', ' null ', '{"files":null}'])
        : decode(object([
            ['files', maybe(2, () => `[${list(3, () => decode(object([['path', bare(inner())], ['data', quote(random.chance(9) ? random.pick(['a', 'a=', 'YQ=', 'YQ', '!!!!', 'YWI=\n', 'YR=='] as const) : Buffer.from(random.text()).toString('base64'))], ['mode', maybe(2, mode)]]))).join(',')}]`)],
            ['directories', maybe(2, () => `[${list(3, () => bare(inner())).join(',')}]`)],
            ['deleted', maybe(2, () => `[${list(2, () => bare(inner())).join(',')}]`)],
            ['links', maybe(2, () => `[${list(2, () => decode(object([['path', bare(inner())], ['target', bare(random.pick(['a', '/d', '../x', "it's"]))]]))).join(',')}]`)],
            ['modes', maybe(2, () => `[${list(2, () => decode(object([['path', bare(inner())], ['mode', mode()]]))).join(',')}]`)],
            ['moved', maybe(2, () => `[${list(2, () => decode(object([['from', bare(inner())], ['to', bare(inner())]]))).join(',')}]`)],
            ['version', maybe(2, () => random.pick(['null', '"v1"', '1', '[1,2]']))],
          ]))

    const w: Module.Handle = { handle: 'w' }
    const first = [...list(6, () => { const at = random.pick(names); return put(at, content(at)) }), ...list(14, change), ...list(6, rulesOf)]
    yield {
      act: (disk) => {
        disk.reset()
        disk.folder(base === '' ? '/' : base)
        acts(first)(disk)
      },
      name: 'open',
      returns: w,
      values: [bytesOf(random.chance(60) ? random.pick(['', 'w']) : root)],
    }
    // A busy session starts more tasks than a workspace tracks.
    const busy = random.chance(15)
    for (let left = (busy ? 150 : 20) + random.below(60); left > 0; left--) {
      const act = random.chance(3) ? change() : undefined
      const kind = busy ? random.pick([17, 18, 18, 20, 21, 25, 26, random.below(30)]) : random.below(30)
      if (kind < 5) {
        const at = path()
        const values = object([['file_path', quote(at)], ['offset', maybe(3, number)], ['limit', maybe(3, number)], ['pages', maybe(40, () => quote('1-2'))], ['allow_large', maybe(5, flag)]])
        yield { act, name: 'run', returns: 'result', values: [w, bytesOf('Read'), values, random.below(2)] }
      } else if (kind < 7)
        yield { act, name: 'run', returns: 'result', values: [w, bytesOf('Write'), object([['file_path', quote(path())], ['content', quote(body())]]), random.below(2)] }
      else if (kind < 12) {
        const at = path()
        const text = textAt(at)
        const old = piece(text)
        yield {
          act,
          name: 'run',
          returns: 'result',
          values: [w, bytesOf('Edit'), object([['file_path', quote(at)], ['old_string', quote(old)], ['new_string', quote(random.chance(20) ? old : random.pick([piece(text), random.pick(lines), '', old + '!']))], ['replace_all', maybe(3, flag)]]), random.below(2)],
        }
      } else if (kind === 12) {
        const name = random.pick(['TaskStop', 'Grep', 'Glob', 'Bash', 'Task', '', 'read', 'é'])
        yield { act, name: 'run', returns: 'result', values: [w, damaged(name), object([['task_id', maybe(2, () => quote(random.pick(['b1', ...ids])))], ['command', maybe(3, () => '"ls"')]]), 0] }
      } else if (kind === 13)
        yield { act, name: 'read_room', returns: 'nothing', values: [w, random.pick([0n, 10n, 25_000n, 25_001n, 90_000n, 2_000_000n, 2n ** 63n, 2n ** 64n - 1n, 2n ** 64n - 1n])] }
      else if (kind < 17) {
        if (random.chance(2)) {
          const key = `c${keys++}`
          const more = object([['cmd', quote(script())], ['workdir', maybe(4, () => quote(random.pick(['src', '/tmp', '', '..'])))], ['max_output_tokens', maybe(3, number)], ['yield_time_ms', maybe(5, number)]])
          yield { act, keep: key, name: 'codex_prepare', returns: 'result', values: [w, bytesOf('exec_command'), more] }
          commands.push({ key, tree: undefined })
        } else {
          const given = quote(patch())
          const name = random.chance(30) ? random.pick(['write_stdin', 'view_image', '']) : 'apply_patch'
          yield { act, name: 'codex_prepare', returns: 'result', values: [w, damaged(name), random.chance(2) ? damaged(given) : object([['input', given]])] }
        }
      } else if (kind < 20) {
        const { id, value } = draw()
        const key = `p${keys++}`
        const background = random.chance(3)
        ids.push(id)
        const input = object([['command', quote(command())], ['timeout', maybe(3, () => random.pick([number(), '120000', '7200001', '600001', '1499']))], ['description', maybe(3, () => quote(random.chance(30) ? 'd'.repeat(1025) : random.text()))], ['run_in_background', background ? 'true' : maybe(9, flag)], ['dangerouslyDisableSandbox', maybe(30, flag)]])
        yield { act, keep: key, name: 'bash_prepare', returns: 'result', values: [w, input, bytesOf(random.pick(['toolu_1', 'toolu_1/code-3', '', 'a<b'])), bytesOf(random.pick(['/tmp', '/tmp', '/tmp', '/tmp/', '/tmp//', ''])), bytesOf(random.pick(['s', 's', 's', 's', 's', 'local', ''])), value, random.chance(5) ? 0 : 1] }
        plans.push({ background, id, key, moved: false })
      } else if (kind < 23 && plans.length > 0) {
        const plan = random.pick(plans)
        // A host says once that a command runs in the background.
        const ended = plan.moved ? random.below(4) : random.chance(8) ? random.below(7) : plan.background ? 4 : random.pick([0, 0, 0, 1, 5])
        const text = output()
        const file = `/tmp/zeptos/s/tasks/${plan.id}.output`
        const write = random.chance(4) ? undefined : (disk: Files.Files) => disk.put(file, text)
        if (ended === 4 || ended === 5) {
          plan.moved = true
          running.push(plan.id)
        }
        const cwd = random.pick([`${base}/src`, '/tmp', '/tmp\n', '/nowhere', '', 'src', '/é\xff', `/${'n'.repeat(4096)}`])
        yield { act: write, name: 'bash_finish', returns: 'result', values: [w, { handle: plan.key }, text, random.chance(3) ? output() : bytesOf(''), ended, random.pick([0, 0, 1, 2, 9, 130, -5, 2147483647]), random.chance(2) ? 8 : random.below(32), bytesOf(cwd)] }
      } else if (kind < 25 && plans.length > 0) {
        const plan = plans.splice(random.below(plans.length), 1)[0]!
        yield { name: 'result_free', returns: 'nothing', values: [{ handle: plan.key }] }
      } else if (kind < 27) {
        const id = idOf()
        const named = { bytes: bytesOf(id) }
        const text = output()
        const file = `/tmp/zeptos/s/tasks/${id}.output`
        const write = random.chance(4) ? undefined : (disk: Files.Files) => disk.put(file, text)
        const which = random.below(6)
        if (which < 3) {
          if (which > 0) yield { act: write, name: 'task_end', returns: 'result', values: [w, named, ...end()] }
          if (which < 2 || !random.chance(4)) yield { act: random.chance(4) ? change() : undefined, name: 'task_notice', returns: 'result', values: [w, named] }
        } else if (which === 3) yield { act: write, name: 'task_stall', returns: 'result', values: [w, named] }
        else if (which === 4) yield { act, name: 'task_stop_prepare', returns: 'result', values: [w, object([[random.chance(5) ? 'shell_id' : 'task_id', quote(random.chance(9) ? random.text() : id)]])] }
        else yield { act, name: 'task_stop_finish', returns: 'result', values: [w, named, ...end()] }
      } else if (kind === 27) {
        const at = random.below(9)
        if (at < 6) yield { act: acts(list(6, rulesOf)), name: 'rules', returns: 'result', values: [w, random.below(random.chance(9) ? 4 : 3), bytesOf(random.pick([home, home, home, '/home', '', 'home', '/'])), bytesOf(random.pick(['', '', '/codex', 'codex']))] }
        else if (at < 8) yield { name: 'bash_environment', returns: 'result', values: [damaged(list(8, () => `${random.pick(['PATH', 'HOME', 'API_KEY', 'GH_TOKEN', 'TOKENS', 'my_secret_x', 'SHELL', 'LANG', 'A', '', 'MONKEY', 'AWS_KEY_ID'])}${random.pick(['=', '=', '=', ''])}${random.text()}\0`).join(''))] }
        else yield { name: 'codex_budget', returns: 'number', values: [damaged(random.pick(['', 'gpt-6.2-sol', 'sol', 'kimi', 'other', 'glm53']))] }
      } else if (kind === 28) {
        const { value } = draw()
        const temp = random.chance(20) ? '' : random.pick(['/tmp', '/tmp/'])
        const session = random.pick(['', 's'])
        const tree = `/tmp/zeptos/${session || 'local'}/sh-${Array.from({ length: 8 }, (_, i) => Number((value >> BigInt(i * 8)) & 255n).toString(16).padStart(2, '0')).join('')}/tree`
        const key = `d${keys++}`
        const input = object([
          ['argv', `[${[quote('ls'), ...list(2, () => bare(random.text()))].join(',')}]`], ['cwd', maybe(2, () => bare(random.pick(['/workspace', '/workspace/a', '/workspaces', '', '/workspace/../x', '/m/a'])))],
          ['env', maybe(2, () => decode(object(list(4, () => [random.pick(['A', 'PATH', 'HOME', '1B', 'x-y', '_z', '']), bare(random.text())] as const))))],
          ['stdin', maybe(2, () => bare(random.text()))], ['mount', maybe(5, () => bare(random.pick(['/m', '/m/', 'm', '/', ''])))], ['base', maybe(2, baseOf)],
        ])
        yield { act, keep: key, name: 'delegate_prepare', returns: 'result', values: [w, input, bytesOf(temp), bytesOf(session), value] }
        commands.push({ key, tree })
      } else if (commands.length > 0) {
        const at = random.below(commands.length)
        const { key, tree } = commands[at]!
        const changes = list(4, () => {
          const file = inner()
          const bytes = bytesOf(random.pick(outputs))
          const which = random.below(6)
          return (disk: Files.Files) => {
            if (which === 0) disk.remove(`${tree}${file}`)
            else if (which === 1) disk.folder(`${tree}/new${file}`)
            else if (which === 2) disk.link(`${tree}/l${file}`, '../a\xff')
            else if (which === 3) disk.other(`${tree}/socket`)
            else disk.put(`${tree}${file}`, bytes)
          }
        })
        const edit = tree === undefined ? undefined : acts(changes)
        const text = output()
        if (tree !== undefined && !random.chance(9)) yield { act: edit, name: 'delegate_finish', returns: 'result', values: [{ handle: key }, text, random.pick([0, 1, 126, 137, 4294967295])] }
        else yield { name: 'codex_finish', returns: 'result', values: [{ handle: key }, text, random.pick([0, 1, 137, 4294967295]), random.pick([0n, 49_999n, 50_000n, 1_234_567_890n, 3n * 10n ** 12n, 2n ** 64n - 1n]), random.below(2 ** 32), bytesOf(random.pick(['', 'sol', 'other'])), random.pick([0n, 1n, 5n, 10_000n, 2n ** 64n - 1n])] }
        if (random.chance(2)) {
          commands.splice(at, 1)
          yield { name: 'result_free', returns: 'nothing', values: [{ handle: key }] }
        }
      }
    }
    // A plan ends before its workspace does.
    for (const { key } of [...plans, ...commands]) yield { name: 'result_free', returns: 'nothing', values: [{ handle: key }] }
    yield { name: 'close', returns: 'nothing', values: [w] }
  }
}

/** Bytes as text, for an edit to find, or for a JSON value inside another. */
function decode(bytes: Uint8Array): string {
  return new TextDecoder().decode(bytes)
}
