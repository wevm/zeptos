/**
 * A subscription plan in place of an API key: the `login()` plugin puts the Claude login
 * `zeptos login claude` saves in `$HOME/.zeptos` on the client, refreshes it past its deadline, and
 * returns its token for each request as the provider's `plan`, and the engine shapes the requests
 * as Claude Code's. Without a saved login it signs in first through the browser. Prints the answer.
 * @module
 */
// Sign in to a Claude subscription once, then send each request on the saved login.
import { Client } from 'zeptos'
import { login } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const claude = login({ issuer: 'claude' })
const client = Client.create({ plugins: [claude], providers: [anthropic({ plan: claude.plan })] })

if (!(await client.login.read()))
  await client.login.signIn({ open: (url) => void process.stderr.write(`Visit ${url}\n`) })

const session = await client.session.create()

const finished = await session.wait(await session.send({ prompt: 'ping' }))
process.stdout.write(`${finished.result?.ok?.message ?? finished.result?.error}\n`)
await client.dispose()
