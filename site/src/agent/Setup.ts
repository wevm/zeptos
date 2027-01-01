/**
 * The landing agent's session: the claude harness in Code Mode, whose cells run in a Zembed
 * sandbox seeded with a copy of the repository, on the proxy's model. The page and
 * `scripts/record.ts` both open it here, so the cached first turn comes from the session visitors
 * run.
 * @module
 */
import type * as Lite from 'zeptos/lite'
import type * as Plugins from 'zeptos/plugins'
import type * as Providers from 'zeptos/providers'
import * as Proxy from '../Proxy.ts'

/** The prompt the page runs on load, from its recording. */
export const prompt = 'what is zeptos?'

/** The most model calls one visitor turn makes. */
const modelCalls = 16

/**
 * The page's own system prompt, in place of Claude Code's, which assumes a machine with its
 * tools. Code Mode's `exec` description declares the sandbox's tools, and this names the
 * repository's files and the shell commands that suit them.
 */
export const system = `You answer questions about zeptos, an agent kernel in Blood, in a terminal \
on its website. A copy of its repository is in /workspace: README.md, examples/*.zig, and \
bindings/ts/examples/*.ts.

Read it with the exec tool. Inside a cell, \`tools\` reaches the sandbox that holds the copy:
- \`await tools.sh.exec('grep -rn "resume" /workspace')\` runs a shell (ls, cat, grep, rg, find, \
sed, head, wc) and returns { exitCode, stderr, stdout }.
- \`await tools.fs.readFile('/workspace/README.md', 'utf8')\` returns a file's text.
- \`await tools.py.exec(source)\` runs Python on the same files.
Print what you need with text(...), and read only what the question needs.

Answer in a few short paragraphs of Markdown, and name the files you read.`

/**
 * Opens a session over `files`, keyed by repository path, whose model requests go through
 * `transport` to `baseUrl`. `cells` is Zembed's module with the shell and Python, which the page
 * compiles, and Node reads itself when it is undefined.
 */
export async function open(options: {
  baseUrl: string
  cells?: WebAssembly.Module | undefined
  files: Readonly<Record<string, string>>
  lite: typeof Lite
  module: WebAssembly.Module
  plugins: typeof Plugins
  providers: typeof Providers
  transport: Lite.Transport.Transport
}) {
  const files = Object.fromEntries(
    Object.entries(options.files).map(([path, text]) => [`/workspace/${path}`, text]),
  )
  const client = options.lite.Client.create({
    limits: { modelCalls },
    module: options.module,
    plugins: [
      options.plugins.sandbox({ files, module: options.cells }),
      options.plugins.codeMode(),
    ],
    providers: [
      // The proxy adds the key, so the page sends a placeholder.
      options.providers.anthropic({
        apiKey: 'proxy',
        baseUrl: options.baseUrl,
        transport: options.transport,
      }),
    ],
  })
  return client.session.create({ harness: 'claude', model: Proxy.model, system })
}
