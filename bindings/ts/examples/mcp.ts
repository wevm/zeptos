/**
 * Offers the model the tools of an MCP server after the harness's own. The plugin starts the
 * server over its stdin and stdout when the session opens and lists its tools, which the model
 * calls as `mcp__everything__<tool>`. The session runs direct calls, so the model calls them as
 * tools.
 *
 * Usage: `pnpm example examples/mcp.ts PROMPT COMMAND [ARG...]`, such as
 * `pnpm example examples/mcp.ts "Echo hi" npx -y @modelcontextprotocol/server-everything`
 * @module
 */
// An MCP server the session starts, whose tools the model calls
import { Client } from 'zeptos'
import { mcp } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const [prompt = 'Echo hi', command = 'npx', ...args] = process.argv.slice(2)

// The server starts when the session opens, and stops when it closes.
const client = Client.create({
  plugins: [mcp({ servers: [{ args, command, name: 'everything' }] })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create({ orchestration: 'direct' })

const request = await session.send({ prompt })
for await (const event of session.events(request))
  if (event.type === 'tool.result')
    process.stdout.write(`${event.payload.tool}: ${event.payload.result}\n`)
const finished = await session.wait(request)
process.stdout.write(`${finished.result?.ok?.message}\n`)

await client.dispose()
