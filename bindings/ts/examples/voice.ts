/**
 * A GPT-Live voice in front of a session: the voice hands each request the user speaks to the
 * agent and speaks the agent's answer. The voice names its vendor, GPT-Live with its own key, apart
 * from the agent's Anthropic provider. A web server relays the browser's `oai-events` data channel,
 * here played as the events GPT-Live sends for one spoken request.
 * @module
 */
// A GPT-Live voice in front of a session.
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gptLive } from 'zeptos/voices'

// The agent runs on Anthropic, and each voice on GPT-Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'marin' })

// Trades the browser's SDP offer for GPT-Live's answer, with the voice provider's key.
const offer = 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
await live.connect({ sdp: offer })

// A host sends each event on the browser's data channel, and passes each message it gets to
// `live.receive`.
live.on('send', () => {})
live.on('delegated', (delegation) =>
  process.stdout.write(`delegated: ${delegation.prompt ?? ''}\n`),
)

// GPT-Live's events for one spoken request, as the data channel delivers them.
live.receive('{"type":"session.started"}')
live.receive('{"type":"session.input_transcript.delta","delta":"ping","start_ms":0}')
live.receive('{"type":"session.delegation.created","offset_ms":900,"delegation":{"id":"item_1"}}')

// Resolves once the agent's answer is spoken under the delegation.
const outcome = await live.wait({ id: 'item_1' })
process.stdout.write(`spoken under item_1: ${outcome.answered ?? outcome.failed}\n`)

// Resolves once GPT-Live closes the session.
const closed = live.close()
live.receive('{"type":"session.closed","reason":"close_requested"}')
process.stdout.write(`ended: ${(await closed).reason}\n`)

await client.dispose()
