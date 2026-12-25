/**
 * @module The OpenAI Agents SDK row of the harness metrics: one `Agent` with a `bash` function
 * tool on the Responses API, streamed to stdout, as the SDK's quickstart builds it. The
 * environment points the OpenAI client at the mock and turns tracing off, so nothing leaves
 * loopback. `--version` loads the framework and exits, so the startup row measures its import.
 */
import { Agent, type AgentInputItem, run, tool } from '@openai/agents'
import * as childProcess from 'node:child_process'
import * as process from 'node:process'
import { z } from 'zod'

if (process.argv[2] === '--version') {
  process.stdout.write(`openai-agents ${typeof run}\n`)
  process.exit(0)
}

const bash = tool({
  description: 'Runs a shell command and returns its output.',
  execute: async (input) => {
    const out = childProcess.spawnSync('/bin/sh', ['-c', input.command], { encoding: 'utf8' })
    return out.stdout + out.stderr
  },
  name: 'bash',
  parameters: z.object({ command: z.string() }),
})

const agent = new Agent({
  instructions: 'You are a coding agent.',
  model: 'gpt-5-codex',
  name: 'metrics',
  tools: [bash],
})

// `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
const turns = process.argv[2] === '--turns' ? Number(process.argv[3]) : 1
const prompt = process.argv.at(-1) ?? ''
const turnPrompt = (n: number) => (turns === 1 ? prompt : `${prompt} ${n}`)
let history: AgentInputItem[] = []
for (let n = 1; n <= turns; n++) {
  const input: AgentInputItem[] = [...history, { content: turnPrompt(n), role: 'user' }]
  const result = await run(agent, input, { maxTurns: 100, stream: true })
  for await (const text of result.toTextStream()) process.stdout.write(text)
  await result.completed
  if (result.error) throw result.error
  process.stdout.write('\n')
  history = result.history
}
