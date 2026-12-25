/**
 * @module The Mastra row of the harness metrics: one `Agent` with a `bash` tool on the AI SDK's
 * Anthropic provider, streamed to stdout, as Mastra's agent guide builds it. `--version` loads
 * the framework and exits, so the startup row measures its import.
 */
import { createAnthropic } from '@ai-sdk/anthropic'
import { Agent } from '@mastra/core/agent'
import { createTool } from '@mastra/core/tools'
import type { ModelMessage } from 'ai'
import * as childProcess from 'node:child_process'
import * as process from 'node:process'
import { z } from 'zod'

if (process.argv[2] === '--version') {
  process.stdout.write(`mastra ${typeof Agent}\n`)
  process.exit(0)
}

const anthropic = createAnthropic({
  apiKey: process.env.METRICS_API_KEY ?? 'sk-metrics',
  baseURL: `${process.env.METRICS_BASE_URL}/v1`,
})

const bash = createTool({
  description: 'Runs a shell command and returns its output.',
  execute: async (input) => {
    const run = childProcess.spawnSync('/bin/sh', ['-c', input.command], { encoding: 'utf8' })
    return run.stdout + run.stderr
  },
  id: 'bash',
  inputSchema: z.object({ command: z.string() }),
})

const agent = new Agent({
  id: 'metrics',
  instructions: 'You are a coding agent.',
  model: anthropic('claude-haiku-5-5'),
  name: 'metrics',
  tools: { bash },
})

// `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
const turns = process.argv[2] === '--turns' ? Number(process.argv[3]) : 1
const prompt = process.argv.at(-1) ?? ''
const turnPrompt = (n: number) => (turns === 1 ? prompt : `${prompt} ${n}`)
const messages: ModelMessage[] = []
for (let n = 1; n <= turns; n++) {
  messages.push({ content: turnPrompt(n), role: 'user' })
  const result = await agent.stream(messages, { maxSteps: 100 })
  for await (const text of result.textStream) process.stdout.write(text)
  const error = result.error
  if (error) throw error
  process.stdout.write('\n')
  messages.push(...((await result.response).messages ?? []))
}
