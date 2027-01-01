/**
 * Writes the fixed texts of each harness as Blood constants, from the files that `tools/capture.zig`
 * captured and the ones zeptos wrote in src/core/harness: `node tools/harness/main.ts`. With
 * `--check` it writes nothing, and fails when a constant is stale.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'

import * as Agents from './agents.ts'
import * as Claude from './claude.ts'
import * as Codex from './codex.ts'
import * as Pool from './pool.ts'

const root = Path.resolve(import.meta.dirname, '../..')
const files = (harness: string) => (name: string) =>
  Fs.readFileSync(Path.join(root, 'src/core/harness', harness, name), 'utf8')

const own = (harness: 'gemini' | 'grok', system: string, compact: string): Pool.Texts => ({
  COMPACT: {
    doc: 'The prompt that asks for a summary.',
    text: Agents.escape(files(harness)(compact)),
  },
  SYSTEM: { doc: 'The system prompt.', text: Agents.escape(files(harness)(system)) },
  TOOLS: { doc: "The harness's own tools.", text: Codex.elements(files(harness)('tools.json')) },
})
const prefix = files('grok')('summary-prefix.md')
const outputs: Record<string, readonly string[]> = {
  agents: [
    Agents.nameList(),
    Pool.render(Agents.texts(JSON.parse(files('claude')('agents.json')) as readonly Agents.Tool[])),
  ],
  claude: [strings(Claude.strings(files('claude'))), Pool.render(Claude.texts(files('claude')))],
  codex: [strings(Codex.strings(files('codex'))), Pool.render(Codex.texts(files('codex')))],
  'codex/shared': [Pool.render(Codex.shared(files('codex')))],
  gemini: [Pool.render(own('gemini', 'system.md', 'compact.md'))],
  grok: [
    strings({
      SUMMARY_LEAD: {
        doc: 'How a summary starts, up to a byte that JSON escapes.',
        text: prefix.slice(0, prefix.search(/["\\\n]/)),
      },
    }),
    Pool.render({
      ...own('grok', 'system-prompt.md', 'compact-prompt.md'),
      SUMMARY_PREFIX: { doc: 'What comes before a summary.', text: Agents.escape(`${prefix}\n`) },
    }),
  ],
}

let stale = 0
for (const [name, parts] of Object.entries(outputs)) {
  const path = Path.join(root, 'blood/core/harness', name, 'texts.blood')
  const text = [
    '// Written by tools/harness/main.ts from the files in src/core/harness. Do not edit it.',
    `namespace core.harness.${name.replace('/', '.')}\n`,
    `${parts.join('\n').trimEnd()}\n`,
  ].join('\n')
  if (!process.argv.includes('--check')) {
    Fs.mkdirSync(Path.dirname(path), { recursive: true })
    Fs.writeFileSync(path, text)
  } else if (!Fs.existsSync(path) || Fs.readFileSync(path, 'utf8') !== text) {
    console.error(`${Path.relative(root, path)} is stale: run node tools/harness/main.ts`)
    stale++
  }
}
if (stale > 0) process.exit(1)

/** Short texts as public constants. */
function strings(entries: ReturnType<typeof Claude.strings>): string {
  return Object.entries(entries)
    .map(([name, entry]) => {
      const head = `/// ${entry.doc}\npub const ${name}: `
      if (typeof entry.text === 'string') return `${head}str = ${Pool.literal(entry.text)}\n`
      const items = entry.text.map((text) => `    ${Pool.literal(text)},\n`).join('')
      return `${head}[str; ${entry.text.length}] = [\n${items}]\n`
    })
    .join('\n')
}
