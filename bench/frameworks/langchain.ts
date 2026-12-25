/**
 * @module The LangChain row of the harness metrics: one `createAgent` agent, which runs on
 * LangGraph, with a `bash` tool on `ChatAnthropic`, its tokens streamed to stdout, as
 * LangChain's agent guide builds it. `--version` loads the framework and exits, so the startup
 * row measures its import.
 */
import { ChatAnthropic } from '@langchain/anthropic'
import { AIMessageChunk, type BaseMessage, HumanMessage } from '@langchain/core/messages'
import { tool } from '@langchain/core/tools'
import { createAgent } from 'langchain'
import * as childProcess from 'node:child_process'
import * as process from 'node:process'
import { z } from 'zod'

if (process.argv[2] === '--version') {
  process.stdout.write(`langchain ${typeof createAgent}\n`)
  process.exit(0)
}

const bash = tool(
  async (input) => {
    const run = childProcess.spawnSync('/bin/sh', ['-c', input.command], { encoding: 'utf8' })
    return run.stdout + run.stderr
  },
  {
    description: 'Runs a shell command and returns its output.',
    name: 'bash',
    schema: z.object({ command: z.string() }),
  },
)

const model = new ChatAnthropic({
  anthropicApiUrl: process.env.METRICS_BASE_URL,
  apiKey: process.env.METRICS_API_KEY ?? 'sk-metrics',
  model: 'claude-haiku-5-5',
})

// `--turns N` runs N turns in one session, each prompt numbered so the mock routes it.
const turns = process.argv[2] === '--turns' ? Number(process.argv[3]) : 1
const prompt = process.argv.at(-1) ?? ''
const turnPrompt = (n: number) => (turns === 1 ? prompt : `${prompt} ${n}`)
const agent = createAgent({ model, tools: [bash] })
let messages: BaseMessage[] = []
for (let n = 1; n <= turns; n++) {
  const input = [...messages, new HumanMessage(turnPrompt(n))]
  const options = { recursionLimit: 250, streamMode: ['messages', 'values'] as const }
  for await (const [mode, data] of await agent.stream({ messages: input }, options)) {
    // Anthropic replies stream as content blocks, so `text` joins their text parts.
    if (mode === 'messages' && AIMessageChunk.isInstance(data[0])) process.stdout.write(data[0].text)
    if (mode === 'values') messages = data.messages
  }
  process.stdout.write('\n')
}
