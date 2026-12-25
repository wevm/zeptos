/**
 * Copies the engine, Zembed's module with the shell and Python, and the repository the landing
 * agent's sandbox starts with into public assets.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'

const root = Path.resolve(import.meta.dirname, '../..')
const wasm = Path.join(root, 'bindings/ts/src/internal/zeptos.wasm')
if (!Fs.existsSync(wasm))
  throw new Error(`${wasm} is missing. Run \`pnpm build:wasm\` in bindings/ts first.`)
Fs.copyFileSync(wasm, Path.resolve(import.meta.dirname, '../public/zeptos.wasm'))

// The page compiles the cells' module itself, since Zembed fetches its own by a URL no bundle
// keeps. The binding's install holds it.
const cells = Path.join(root, 'bindings/ts/node_modules/zembed/dist/internal/zembed-core-py.wasm')
if (!Fs.existsSync(cells))
  throw new Error(`${cells} is missing. Run \`pnpm install\` in bindings/ts first.`)
Fs.copyFileSync(cells, Path.resolve(import.meta.dirname, '../public/zembed-core-py.wasm'))

const readme = Fs.readFileSync(Path.join(root, 'README.md'), 'utf8')
const snapshot: Record<string, string> = { 'README.md': readme }
for (const dir of ['examples', 'bindings/ts/examples'])
  for (const name of Fs.readdirSync(Path.join(root, dir)).sort())
    if (/\.(md|ts|zig)$/.test(name))
      snapshot[`${dir}/${name}`] = Fs.readFileSync(Path.join(root, dir, name), 'utf8')
Fs.writeFileSync(Path.resolve(import.meta.dirname, '../public/repo.json'), JSON.stringify(snapshot))
