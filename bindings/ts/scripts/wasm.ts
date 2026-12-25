/**
 * Builds the engine and the workspace module with Zig, and writes the modules that the package
 * ships to `src/internal/`: `zeptos.wasm` (`zig build wasm`), `zeptos-workspace.wasm` (`zig
 * build workspace-wasm`), `zeptos-tree.wasm` (`zig build tree-wasm`), `zeptos-hand.wasm`
 * (`zig build hand-wasm`), `zeptos-hand-server.wasm` (`zig build hand-server-wasm`),
 * `zeptos-inbox.wasm` (`zig build inbox-wasm`), `zeptos-remote.wasm` (`zig build remote-wasm`),
 * `zeptos-mcp.wasm` (`zig build mcp-wasm`),
 * `zeptos-claude-code.wasm` (`zig build claude-code-wasm`),
 * and `zeptos-voice.wasm` (`zig build voice-wasm`).
 * `ZIG` names the compiler, which defaults to `zig` on `PATH`.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs'
import * as Path from 'node:path'

const root = Path.resolve(import.meta.dirname, '..')
const repository = Path.resolve(root, '../..')

const result = ChildProcess.spawnSync(
  process.env.ZIG ?? 'zig',
  [
    'build',
    'wasm',
    'workspace-wasm',
    'tree-wasm',
    'hand-wasm',
    'hand-server-wasm',
    'inbox-wasm',
    'remote-wasm',
    'mcp-wasm',
    'claude-code-wasm',
    'voice-wasm',
  ],
  { cwd: repository, stdio: 'inherit' },
)
if (result.error) throw result.error
if (result.status !== 0) process.exit(result.status ?? 1)

for (const file of [
  'zeptos-claude-code.wasm',
  'zeptos-hand-server.wasm',
  'zeptos-hand.wasm',
  'zeptos-inbox.wasm',
  'zeptos-mcp.wasm',
  'zeptos-remote.wasm',
  'zeptos-tree.wasm',
  'zeptos-voice.wasm',
  'zeptos-workspace.wasm',
  'zeptos.wasm',
])
  Fs.copyFileSync(Path.join(repository, 'zig-out/bin', file), Path.join(root, 'src/internal', file))
