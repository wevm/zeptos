/**
 * Builds each WebAssembly module that the package ships with `tools/built.sh`, which builds nothing for a
 * module whose sources did not change, and writes it to `src/internal/`. `src/capi` holds the sources. It
 * builds `ZEPTOS_JOBS` modules at once, or 2.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Path from 'node:path'

const root = Path.resolve(import.meta.dirname, '..')
const script = Path.resolve(root, '../../tools/built.sh')

// Each module of `src/capi` and the file it becomes, the largest first.
const modules = [
  ['engine', 'zeptos.wasm'],
  ['workspace', 'zeptos-workspace.wasm'],
  ['hand_server', 'zeptos-hand-server.wasm'],
  ['tree', 'zeptos-tree.wasm'],
  ['claude_code', 'zeptos-claude-code.wasm'],
  ['hand', 'zeptos-hand.wasm'],
  ['voice', 'zeptos-voice.wasm'],
  ['remote', 'zeptos-remote.wasm'],
  ['mcp', 'zeptos-mcp.wasm'],
  ['inbox', 'zeptos-inbox.wasm'],
] as const

const waiting = [...modules]
await Promise.all(
  Array.from({ length: Number(process.env.ZEPTOS_JOBS ?? 2) }, async () => {
    for (let next = waiting.shift(); next; next = waiting.shift()) {
      const [module, file] = next
      const code = await new Promise<number | null>((resolve, reject) => {
        ChildProcess.spawn(script, ['wasm', module, Path.join(root, 'src/internal', file)], {
          stdio: 'inherit',
        })
          .once('error', reject)
          .once('exit', resolve)
      })
      if (code !== 0) throw new Error(`${module} did not build`)
    }
  }),
)
