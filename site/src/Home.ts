/**
 * The landing's copy that the build also reads: the code of the agent on the page, which
 * `vite.config.ts` highlights, and the features it lists with their docs pages.
 * @module
 */

/** The code that runs the landing's agent, shown below it. */
export const demo = `import { Client } from 'zeptos/lite'
import { stream, tool } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [tool({ actions, name: 'repo' }), stream()],
  providers: [anthropic({ transport: scripted })],
})

const session = await client.session.create()
session.on('live', (events) => render(events))

const request = await session.send({ prompt: 'fix the failing test' })
for await (const event of session.events(request))
  if (event.type === 'tool.result') render([event])`

/** One feature on the landing. */
export type Feature = {
  /** Docs path, such as `sessions/resume`. */
  path: string
  /** One line, with `code` in backticks. */
  text: string
  /** The feature's name. */
  title: string
}

/** The features the landing lists, from the README's feature list. */
export const features: readonly Feature[] = [
  {
    path: 'sessions/resume',
    text: 'A session reopened on its store goes on where it stopped.',
    title: 'Resume',
  },
  {
    path: 'sessions/requests',
    text: 'Send, queue, steer, wait for, and cancel.',
    title: 'Requests',
  },
  {
    path: 'models/providers',
    text: 'Anthropic, OpenAI, Chat Completions, Ollama, or a custom one.',
    title: 'Providers',
  },
  {
    path: 'tools/code-mode',
    text: 'The model calls its tools from JavaScript cells.',
    title: 'Code Mode',
  },
  {
    path: 'tools/workspaces',
    text: 'Read, Write, Edit, and Bash in a directory.',
    title: 'Workspaces',
  },
  {
    path: 'agents/agent-tree',
    text: 'The model starts agents, each a session of its own.',
    title: 'Agent tree',
  },
  {
    path: 'agents/compaction',
    text: 'History summarized before it outgrows the context window.',
    title: 'Compaction',
  },
  { path: 'tools/remote-hands', text: 'Tool calls on another machine.', title: 'Remote hands' },
  {
    path: 'reference/command-line',
    text: '`zeptos exec`, one turn from a 16 MB binary.',
    title: 'Command line',
  },
  {
    path: 'reference/proofs',
    text: 'Every stateful core is model-checked in TLA+.',
    title: 'Proofs',
  },
]
