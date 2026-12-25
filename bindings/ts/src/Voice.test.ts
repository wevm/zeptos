/**
 * A voice in front of a session on the wasm engine, against recorded Anthropic exchanges, with
 * GPT-Live's data channel and Gemini's WebSocket played as the JSON events each sends.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, Voice } from 'zeptos'
import { voice as voicePlugin } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import { gemini, gptLive } from 'zeptos/voices'

import * as Replay from '../test/Replay.js'
import { tools } from '../test/Tools.js'

/** The client events a voice sent, parsed. */
function parsed(sent: readonly string[]) {
  return sent.map(
    (text) => JSON.parse(text) as { content?: string; delegation_id?: string | null; type: string },
  )
}

/** Resolves with the next `event` the voice emits. */
function next<event extends keyof Voice.EventMap>(voice: Voice.Voice, event: event) {
  return new Promise<Voice.EventMap[event]>((resolve) => voice.once(event, resolve))
}

describe('create', () => {
  test('sends the thread so far once GPT-Live starts, and speaks the answer under its delegation', async () => {
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const client = Client.create({
      plugins: [voicePlugin()],
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create()
    await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))

    const voice = await session.voice.create({ voice: 'marin' })
    const sent: string[] = []
    voice.on('send', (event) => sent.push(event))
    expect(voice.config).toMatchObject({
      audio: { output: { voice: 'marin' } },
      delegation: { type: 'client' },
      model: 'gpt-live-1.1',
    })
    // Without its own instructions the voice speaks for a coding agent.
    expect(String(voice.config.instructions)).toMatch(/^You speak for a coding agent\. /)

    // Nothing goes out before session.started.
    voice.receive(
      '{"type":"session.input_transcript.delta","delta":" say it again ","start_ms":10}',
    )
    const delegated = next(voice, 'delegated')
    voice.receive(
      '{"type":"session.delegation.created","offset_ms":20,' +
        '"delegation":{"id":"item_1","type":"delegation","target":"client"}}',
    )
    expect(await delegated).toStrictEqual({ id: 'item_1', prompt: 'say it again' })
    expect(sent).toStrictEqual([])

    voice.receive('{"type":"session.started","session":{"id":"live_1"}}')
    expect(await voice.wait({ id: 'item_1' })).toStrictEqual({ answered: 'Hello again.' })

    const events = parsed(sent)
    expect(events[0]).toMatchObject({
      content:
        'The thread so far, before this voice session started:\n\nUser: ping\n\nAgent: Hello ' +
        'from zeptos.',
      delegation_id: null,
      type: 'session.thinking.append',
    })
    expect(events.filter((event) => event.type === 'session.commentary.append')).toMatchObject([
      { content: 'Hello again.', delegation_id: 'item_1' },
    ])

    const closed = voice.close()
    voice.receive('{"type":"session.closed","reason":"close_requested","usage":{}}')
    expect(await closed).toStrictEqual({ reason: 'close_requested' })
    expect(sent.at(-1)).toBe('{"type":"session.close"}')
    expect(voice.status).toBe('ended')
    expect(await voice.wait({ id: 'item_1' })).toStrictEqual({ answered: 'Hello again.' })
    // A delegation the voice never saw fails once the voice has ended.
    await expect(voice.wait({ id: 'item_9' })).rejects.toThrow(Voice.EndedError)
    await client.dispose()
  })

  test('answers a delegation steered into the running request with that request reply', async () => {
    const server = await Replay.start({ fixture: 'anthropic/tool.json' })
    let voice: Voice.Voice | undefined
    const routed: Voice.EventMap['routed'][] = []
    const client = Client.create({
      plugins: [
        tools({
          // The user speaks while the tool runs, so the words steer into the running request.
          call: async () => {
            const done = next(voice!, 'routed')
            voice!.receive(
              '{"type":"session.input_transcript.delta","delta":"also say hi","start_ms":5}',
            )
            voice!.receive(
              '{"type":"session.delegation.created","offset_ms":9,' +
                '"delegation":{"id":"item_7","target":"client"}}',
            )
            routed.push(await done)
            return 'Sunny, 21C'
          },
          definitions: [
            {
              description: 'Returns the weather in a city.',
              effect: 'none',
              inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
              name: 'weather',
            },
          ],
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
    })
    // The recorded exchange calls the tool directly, so the default workspace's Code Mode is off.
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    voice = await Voice.create(session)
    voice.receive('{"type":"session.started"}')
    const settled = next(voice, 'settled')

    const finished = await session.wait(await session.send({ prompt: 'Weather in Paris?' }))

    expect(routed).toMatchObject([{ failed: undefined, id: 'item_7', prompt: 'also say hi' }])
    expect(await session.wait({ requestId: routed[0]!.requestId! })).toMatchObject({
      result: { steered: true },
    })
    expect(finished.result?.ok?.message).toBe('It is sunny in Paris.')
    expect(await settled).toStrictEqual({
      ids: ['item_7'],
      outcome: { answered: 'It is sunny in Paris.' },
    })
    await client.dispose()
  })

  test("speaks a Gemini call's answer as its response, settles a cancel, and ends at close", async () => {
    const server = await Replay.start({ fixture: 'anthropic/two-turns.json' })
    const client = Client.create({
      plugins: [voicePlugin({ provider: gemini({ apiKey: 'gemini-test' }) })],
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create()
    await session.wait(await session.send({ prompt: 'ping', requestId: 'r1' }))

    const voice = await session.voice.create({
      instructions: 'You talk to a producer.',
      voice: 'Kore',
    })
    const sent: string[] = []
    voice.on('send', (event) => sent.push(event))
    expect(voice.config).toMatchObject({
      // The host's instructions, then how the voice delegates, which Gemini always needs.
      systemInstruction: {
        parts: [
          {
            text:
              "You talk to a producer. To delegate, call the delegate function with the user's " +
              "request in their own words. Its result is the agent's reply, and an error is why " +
              'there is none.',
          },
        ],
      },
      generationConfig: {
        responseModalities: ['AUDIO'],
        speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: 'Kore' } } },
      },
      inputAudioTranscription: {},
      model: 'models/gemini-4-live',
      tools: [{ functionDeclarations: [{ behavior: 'NON_BLOCKING', name: 'delegate' }] }],
    })

    // The user's words come before the call, which also names its request.
    voice.receive('{"serverContent":{"inputTranscription":{"text":" say it "}}}')
    voice.receive('{"serverContent":{"inputTranscription":{"text":"again "}}}')
    const delegated = next(voice, 'delegated')
    voice.receive(
      '{"toolCall":{"functionCalls":[{"id":"call_1","name":"delegate",' +
        '"args":{"request":"repeat that"}}]}}',
    )
    expect(await delegated).toStrictEqual({ id: 'call_1', prompt: 'say it again' })
    expect(sent).toStrictEqual([])

    voice.receive('{"setupComplete":{}}')
    expect(await voice.wait({ id: 'call_1' })).toStrictEqual({ answered: 'Hello again.' })
    const events = sent.map((text) => JSON.parse(text) as Record<string, unknown>)
    expect(events[0]).toStrictEqual({
      clientContent: {
        turnComplete: false,
        turns: [
          {
            parts: [
              {
                text:
                  'The thread so far, before this voice session started:\n\nUser: ping\n\n' +
                  'Agent: Hello from zeptos.',
              },
            ],
            role: 'user',
          },
        ],
      },
    })
    expect(events.at(-1)).toStrictEqual({
      toolResponse: {
        functionResponses: [
          {
            id: 'call_1',
            name: 'delegate',
            response: { result: 'Hello again.', scheduling: 'WHEN_IDLE' },
          },
        ],
      },
    })

    // A call without words waits for the next request, and Gemini's cancel settles it at once.
    voice.receive('{"toolCall":{"functionCalls":[{"id":"call_2","name":"delegate"}]}}')
    const count = sent.length
    voice.receive('{"toolCallCancellation":{"ids":["call_2"]}}')
    expect(await voice.wait({ id: 'call_2' })).toStrictEqual({
      failed: 'The voice model cancelled the delegation.',
    })
    expect(sent.length).toBe(count)

    expect(await voice.close()).toStrictEqual({ reason: 'client_closed' })
    expect(sent.length).toBe(count)
    await client.dispose()
  })

  test("ends a voice whose connection closed with the close's reason", async () => {
    const client = Client.create({ plugins: [voicePlugin()], providers: [anthropic()] })
    const session = await client.session.create()
    const voice = await session.voice.create({ provider: gemini() })
    const ended = next(voice, 'ended')

    voice.disconnected({ reason: '1008 invalid token' })
    expect(await ended).toStrictEqual({ reason: '1008 invalid token' })
    expect(voice.status).toBe('ended')
    await client.dispose()
  })
})

describe('connect', () => {
  test('mints a Gemini token locked to the setup, and returns the socket and the setup', async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-voice-'))
    const server = await Replay.start({ fixture: 'zeptos/voice-gemini.json', record })
    const client = Client.create({ plugins: [voicePlugin()], providers: [anthropic()] })
    const session = await client.session.create()
    const voice = await session.voice.create({
      provider: gemini({ apiKey: 'gemini-test', baseUrl: `${server.url}/v1beta` }),
    })

    const host = new URL(server.url).host
    expect(await voice.connect()).toStrictEqual({
      setup: JSON.stringify({ setup: voice.config }),
      token: 'auth_tokens/fixture',
      url:
        `ws://${host}/ws/google.ai.generativelanguage.v1beta.GenerativeService.` +
        'BidiGenerateContentConstrained?access_token=auth_tokens%2Ffixture',
    })
    const minted = await Replay.request(record, 0)
    // The mock redacts the key, and its contract requires one.
    expect(minted.headers['x-goog-api-key']).toBe('<redacted>')
    expect(minted.body).toStrictEqual({ bidiGenerateContentSetup: voice.config, uses: 1 })
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('refuses a Gemini voice without a key or a google provider', async () => {
    const client = Client.create({ plugins: [voicePlugin()], providers: [anthropic()] })
    const session = await client.session.create()
    const voice = await session.voice.create({ provider: gemini() })

    await expect(voice.connect()).rejects.toThrow(Voice.ProviderError)
    await client.dispose()
  })

  test("creates the GPT-Live session with the client's openai provider", async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-voice-'))
    const server = await Replay.start({ fixture: 'zeptos/voice-hello.json', record })
    const client = Client.create({
      plugins: [voicePlugin()],
      providers: [
        anthropic({ baseUrl: server.url }),
        openai({ apiKey: 'sk-test', baseUrl: `${server.url}/v1` }),
      ],
    })
    const session = await client.session.create()
    const voice = await session.voice.create({ voice: 'marin' })

    expect(await voice.connect({ sdp: 'v=0\r\n' })).toStrictEqual({
      sdp: 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n',
    })
    const created = await Replay.request(record, 0)
    // The mock redacts the key, and its contract requires a bearer key.
    expect(created.headers.authorization).toBe('<redacted>')
    expect(created.body).toStrictEqual({
      session: voice.config,
      transport: { sdp: 'v=0\r\n', type: 'webrtc' },
    })
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test("uses the plugin's voice provider and instructions, and a voice's own over them", async () => {
    const record = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-voice-'))
    const server = await Replay.start({ fixture: 'zeptos/voice-hello.json', record })
    // The client has no openai provider, and the plugin's default points nowhere, so only the
    // voice's own provider reaches the mock.
    const client = Client.create({
      plugins: [
        voicePlugin({
          instructions: 'You talk to a producer.',
          provider: gptLive({ apiKey: 'sk-test', baseUrl: 'http://127.0.0.1:9/v1', model: 'a' }),
        }),
      ],
      providers: [anthropic({ baseUrl: server.url })],
    })
    const session = await client.session.create()
    const fallback = await session.voice.create()
    expect(fallback.config).toMatchObject({ instructions: 'You talk to a producer.', model: 'a' })

    const provider = gptLive({ apiKey: 'sk-test', baseUrl: `${server.url}/v1`, model: 'b' })
    const voice = await session.voice.create({
      instructions: 'You mix the song.',
      provider,
      voice: 'marin',
    })
    expect(voice.provider).toBe(provider)
    expect(await voice.connect({ sdp: 'v=0\r\n' })).toStrictEqual({
      sdp: 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n',
    })
    const created = await Replay.request(record, 0)
    expect(created.headers.authorization).toBe('<redacted>')
    expect(created.body).toMatchObject({ session: { audio: { output: { voice: 'marin' } } } })
    expect(created.body).toMatchObject({
      session: { instructions: 'You mix the song.', model: 'b' },
    })
    await client.dispose()
    await Fs.rm(record, { force: true, recursive: true })
  })

  test('refuses a client without an openai provider on an API key', async () => {
    const client = Client.create({ plugins: [voicePlugin()], providers: [anthropic()] })
    const session = await client.session.create()
    const voice = await session.voice.create()

    await expect(voice.connect({ sdp: 'v=0\r\n' })).rejects.toThrow(Voice.ProviderError)
    await client.dispose()
  })
})
