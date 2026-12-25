/**
 * @module The Vercel AI SDK row of the harness metrics: one agent with a `bash` tool on the
 * Anthropic provider, streamed to stdout, as the AI SDK's tool-calling guide builds it.
 * `--version` loads the framework and exits, so the startup row measures its import.
 */
import { createAnthropic } from '@ai-sdk/anthropic'
import { isStepCount, type ModelMessage, streamText, tool } from 'ai'
import * as childProcess from 'node:child_process'
import * as process from 'node:process'
import { z } from 'zod'

if (process.argv[2] === '--version') {
  process.stdout.write(`ai ${typeof streamText}\n`)
  process.exit(0)
}

const anthropic = createAnthropic({
  apiKey: process.env.METRICS_API_KEY ?? 'sk-metrics',
  baseURL: `${process.env.METRICS_BASE_URL}/v1`,
})

const bash = tool({
  description: 'Runs a shell command and returns its output.',
  execute: async (input) => {
    const run = childProcess.spawnSync('/bin/sh', ['-c', input.command], { encoding: 'utf8' })
    return run.stdout + run.stderr
  },
  inputSchema: z.object({ command: z.string() }),
})

// `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
const turns = process.argv[2] === '--turns' ? Number(process.argv[3]) : 1
const prompt = process.argv.at(-1) ?? ''
const turnPrompt = (n: number) => (turns === 1 ? prompt : `${prompt} ${n}`)
const messages: ModelMessage[] = []
for (let n = 1; n <= turns; n++) {
  messages.push({ content: turnPrompt(n), role: 'user' })
  const result = streamText({
    messages,
    model: anthropic('claude-haiku-5-5'),
    // The text stream ends without throwing on a failed request, so the exit code reports it.
    onError: (event) => {
      process.stderr.write(`${String(event.error)}\n`)
      process.exitCode = 1
    },
    stopWhen: isStepCount(100),
    tools: { bash },
  })
  for await (const text of result.textStream) process.stdout.write(text)
  process.stdout.write('\n')
  // `responseMessages` holds every step, where the deprecated `response` held only the last.
  messages.push(...(await result.responseMessages))
}
