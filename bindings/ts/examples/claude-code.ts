/**
 * A session on the Claude Code login: each turn runs in the installed, signed-in `claude`, with
 * Claude Code's own tools off and the session's tools run here. The probe sends only
 * `initialize`, so it calls no model.
 *
 * Usage: `pnpm example examples/claude-code.ts PROMPT`
 *
 * Reads `ZEPTOS_CLAUDE_CODE` for the program, `claude` on `PATH` by default. With
 * `ZEPTOS_ANTHROPIC_BASE_URL`, Claude Code sends its requests there, so a test server can stand in.
 * @module
 */
// Run each turn in the installed `claude`, on its login.
import { Client } from 'zeptos'
import { claudeCode } from 'zeptos/providers'

const gateway = process.env.ZEPTOS_ANTHROPIC_BASE_URL
const options: claudeCode.Options = {
  env: gateway ? { ANTHROPIC_API_KEY: 'test', ANTHROPIC_BASE_URL: gateway } : undefined,
  path: process.env.ZEPTOS_CLAUDE_CODE ?? 'claude',
}

// Whether `claude` is installed and signed in, without a model call.
const status = await claudeCode.probe(options)
if (status.state !== 'ready') {
  process.stderr.write(
    `claude-code: ${status.state}${status.message ? `: ${status.message}` : ''}\n`,
  )
  process.exit(1)
}

const client = Client.create({ providers: [claudeCode(options)] })
// Direct tools: each call reaches Claude Code as `mcp__zeptos__NAME`.
const session = await client.session.create({ orchestration: 'direct' })

const finished = await session.wait(await session.send({ prompt: process.argv[2] ?? 'ping' }))
if (finished.result?.ok) process.stdout.write(`${finished.result.ok.message}\n`)
else {
  process.stderr.write(`claude-code: ${finished.result?.error}\n`)
  process.exitCode = 1
}

await client.dispose()
