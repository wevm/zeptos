/**
 * A session that follows a repository's own rules: `workspace({ rules: true })` reads its
 * `AGENTS.md`, `CLAUDE.md`, and skills, and the user's, as `zeptos exec` does. `sharedSkills` lists
 * the same skills for every model.
 *
 * Usage: `pnpm example examples/rules.ts PROMPT DIRECTORY`
 * @module
 */
// A session that reads the rules and skills of a repository and its user.
import { Client } from 'zeptos'
import { workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  plugins: [workspace({ root: process.argv[3] ?? '.', rules: true, sharedSkills: true })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: process.argv[2] ?? 'Run the checks' })
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
