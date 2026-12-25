/**
 * A Gemini Live voice in front of a session: the voice hands each request the user speaks to the
 * agent and speaks the agent's answer. The voice mints a one-use ephemeral token with its own Gemini
 * key, and the browser opens Gemini's WebSocket with it. A web server relays the socket, here
 * played as the messages Gemini sends for one spoken request.
 * @module
 */
// A Gemini Live voice in front of a session.
import { Client } from 'zeptos'
import { voice } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { gemini } from 'zeptos/voices'

// The agent runs on Anthropic, and each voice on Gemini Live with its own key.
const client = Client.create({
  plugins: [voice({ provider: gemini({ apiKey: process.env.GEMINI_API_KEY }) })],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const live = await session.voice.create({ voice: 'Kore' })

// Mints the ephemeral token. The browser opens `url` and sends `setup` first.
const { token } = await live.connect()
process.stdout.write(`token: ${token}\n`)

// A host sends each event on the browser's socket, and passes each message it gets to
// `live.receive`.
live.on('send', () => {})
live.on('delegated', (delegation) =>
  process.stdout.write(`delegated: ${delegation.prompt ?? ''}\n`),
)

// Gemini's messages for one spoken request, as the socket delivers them.
live.receive('{"setupComplete":{}}')
live.receive('{"serverContent":{"inputTranscription":{"text":"ping"}}}')
live.receive('{"toolCall":{"functionCalls":[{"id":"call_1","name":"delegate"}]}}')

// Resolves once the agent's answer goes back as the call's response.
const outcome = await live.wait({ id: 'call_1' })
process.stdout.write(`spoken under call_1: ${outcome.answered ?? outcome.failed}\n`)

// Gemini has no close event, so the voice ends here and the host closes the socket.
process.stdout.write(`ended: ${(await live.close()).reason}\n`)

await client.dispose()
