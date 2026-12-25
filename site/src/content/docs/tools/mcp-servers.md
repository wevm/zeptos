# MCP servers

The `mcp()` plugin opens MCP servers for each session, over stdio or Streamable HTTP, and offers their tools as `mcp__<server>__<tool>`. Each harness frames the results as Claude Code or Codex CLI does:

```ts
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
```

`zeptos exec --mcp-config servers.json` reads Claude Code's `mcpServers` config. Examples: [`mcp.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/mcp.ts), [`mcp.zig`](https://github.com/wevm/zeptos/blob/main/examples/mcp.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/McpServers/main.swift).
