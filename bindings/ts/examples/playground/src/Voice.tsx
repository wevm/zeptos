/**
 * The Voice button: talks to the selected session through GPT-Live or Gemini Live. The server
 * holds the `Voice` and the vendor's key, takes each vendor event over `/voice/event`, and streams
 * back each event the voice sends, which the page passes on to the vendor.
 *
 * - **GPT-Live.** The page holds the WebRTC peer with the microphone, the voice's audio, and the
 *   `oai-events` data channel, as OpenAI's WebRTC guide has the browser do. The server trades the
 *   SDP offer for an answer at `POST /v1/live/sessions`.
 * - **Gemini Live.** The server mints a one-use ephemeral token, and the page opens Gemini's
 *   WebSocket with it and sends the setup first, as Gemini's ephemeral-token guide has the
 *   browser do. The page streams the microphone as 16 kHz PCM and plays Gemini's 24 kHz PCM, and
 *   keeps the audio from the server, which reads the rest.
 * @module
 */
import { Fragment, useEffect, useRef, useState } from 'react'
import { SkeletonBox } from 'skullet/react'
import { api, type Message as Line, type Run, type Vendor } from './api.ts'
import { heardOf } from './heard.ts'
import * as chat from './Chat.styles.ts'
import { Bubble, Button, Message, MessageContent } from './elements.tsx'
import * as styles from './Composer.styles.ts'
import { Icon } from './Icon.tsx'

type State = 'connecting' | 'idle' | 'live' | 'stopping'

type Transcript = Extract<Line, { kind: 'voice' }> & { voice: { type: 'transcript' } }

/**
 * The window event that carries a transcript line as the data channel delivers it. The page draws
 * it at once, a round trip before the server's copy of the same line comes back on its stream.
 */
export const heardEvent = 'playground:heard'

/** The key a heard line and the server's copy of it share. */
export function heardKey(message: Transcript) {
  const line = message.voice
  return `${message.run} ${line.speaker} ${line.start} ${line.delta}`
}

/**
 * The window event that carries the draft: the words the browser's own speech recognizer heard
 * that GPT-Live's transcript has not reached yet, as `{ live, run, text }`.
 */
const draftEvent = 'playground:draft'

/**
 * The browser's speech recognizer, `SpeechRecognition` or WebKit's prefixed one, where it exists.
 */
type Recognizer = {
  continuous: boolean
  interimResults: boolean
  lang: string
  onend: (() => void) | null
  onerror: ((event: { error: string }) => void) | null
  onresult: ((event: { results: ArrayLike<ArrayLike<{ transcript: string }>> }) => void) | null
  abort(): void
  start(): void
}

function recognizer(): Recognizer | undefined {
  const scope = window as unknown as Record<string, (new () => Recognizer) | undefined>
  const Speech = scope.SpeechRecognition ?? scope.webkitSpeechRecognition
  return Speech ? new Speech() : undefined
}

function words(text: string) {
  return text.split(/\s+/).filter(Boolean)
}

/** What a live voice holds, which `stop` and teardown release. */
type Connection = {
  /** Closes the connection to the vendor and its audio. */
  close: () => void
  events: EventSource
  microphone: MediaStream
  recognizer?: Recognizer | undefined
  /** Sends one event the voice sent to the vendor. */
  send: (event: string) => void
  /** The session the voice talks to. */
  run: string
  timer?: ReturnType<typeof setTimeout> | undefined
  /** Measures the voice's audio, so the recognizer skips what the speaker plays. */
  meter?: { context: AudioContext; interval: ReturnType<typeof setInterval> } | undefined
}

/** The selected session's voice: whether it is live, and its draft words. */
export function useVoiceDraft(run: string) {
  const [draft, setDraft] = useState({ live: false, text: '' })
  useEffect(() => {
    setDraft({ live: false, text: '' })
    function onDraft(event: Event) {
      const detail = (event as CustomEvent<{ live: boolean; run: string; text: string }>).detail
      if (detail.run === run) setDraft({ live: detail.live, text: detail.text })
    }
    window.addEventListener(draftEvent, onDraft)
    return () => window.removeEventListener(draftEvent, onDraft)
  }, [run])
  return draft
}

/**
 * The open Spoken bubble while the voice is live. GPT-Live's words show as text, and each draft
 * word after them is a Skullet bone: the recognizer's word laid out unseen, so it wraps and takes
 * the real word's space, under a `SkeletonBox` in the page's shimmer. GPT-Live's words replace the
 * bones in place as its transcript lands.
 */
export function SpokenDraft(props: { draft: string; text: string }) {
  const bones = words(props.draft)
  return (
    <Message align="end">
      <MessageContent align="end">
        <Bubble>
          {props.text}
          {bones.map((word, index) => (
            <Fragment key={index}>
              {index > 0 || (props.text && !/\s$/.test(props.text)) ? ' ' : ''}
              <span aria-hidden {...chat.bone()}>
                {word}
                <SkeletonBox height="auto" style={bone} width="auto" />
              </span>
            </Fragment>
          ))}
        </Bubble>
      </MessageContent>
    </Message>
  )
}

/** A bone covers its word's line box, trimmed to the letters' height. */
const bone = { bottom: '0.2em', left: 0, position: 'absolute', right: 0, top: '0.25em' } as const

/** The Voice button. What the voice hears and says shows in the chat as the server reports it. */
export function VoiceButton(props: {
  create: () => Promise<Run | undefined>
  /** Whether the server holds the vendor's key. */
  ready: boolean
  run: Run | undefined
  vendor: Vendor
}) {
  const [state, setState] = useState<State>('idle')
  const [error, setError] = useState('')
  const connection = useRef<Connection>(undefined)

  function teardown() {
    const held = connection.current
    connection.current = undefined
    if (!held) return
    clearTimeout(held.timer)
    if (held.meter) {
      clearInterval(held.meter.interval)
      void held.meter.context.close()
    }
    held.recognizer?.abort()
    held.recognizer = undefined
    window.dispatchEvent(
      new CustomEvent(draftEvent, { detail: { live: false, run: held.run, text: '' } }),
    )
    held.events.close()
    held.close()
    for (const track of held.microphone.getTracks()) track.stop()
    setState('idle')
  }

  // The voice ends when the page leaves its session. A session the button just started does not
  // count: the composer gains it as the voice connects.
  useEffect(() => {
    const held = connection.current
    if (held && props.run && props.run.id !== held.run) teardown()
  }, [props.run?.id])
  useEffect(() => teardown, [])

  async function start() {
    setError('')
    setState('connecting')
    try {
      const run = props.run ?? (await props.create())
      if (!run) return setState('idle')
      const microphone = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true },
      })
      const events = new EventSource('/api/stream')
      const held: Connection = {
        close: () => {},
        events,
        microphone,
        run: run.id,
        send: () => {},
      }
      connection.current = held

      // The draft is the recognizer's words of this turn past the count GPT-Live transcribed. A
      // turn ends when the voice speaks, and the recognizer ignores what it hears while the voice
      // talks, which is mostly the voice through the speaker.
      const draft = {
        base: 0,
        heard: [] as readonly string[],
        kept: [] as readonly string[],
        real: 0,
        results: 0,
        speaking: 0,
      }
      const publish = () => {
        const detail = { live: true, run: run.id, text: draft.heard.slice(draft.real).join(' ') }
        window.dispatchEvent(new CustomEvent(draftEvent, { detail }))
      }
      // The recognizer starts with the vendor's session: words said before it reach no one, so
      // drawing them would show speech the voice never heard.
      const listen = () => {
        const listener = held.recognizer ? undefined : recognizer()
        if (!listener) return
        listener.continuous = true
        listener.interimResults = true
        listener.lang = navigator.language
        listener.onresult = (event) => {
          draft.results = event.results.length
          if (Date.now() < draft.speaking) {
            draft.base = draft.results
            return
          }
          const said = Array.from(event.results)
            .slice(draft.base)
            .map((result) => result[0]?.transcript ?? '')
          draft.heard = [...draft.kept, ...words(said.join(' '))]
          publish()
        }
        // A recognizer the browser refuses, such as one that has no speech service, stays off.
        listener.onerror = (event) => {
          if (event.error === 'not-allowed' || event.error === 'service-not-allowed')
            held.recognizer = undefined
        }
        // Chrome ends a continuous recognizer after a silence, so it starts again while live.
        listener.onend = () => {
          if (connection.current !== held || held.recognizer !== listener) return
          // A restarted recognizer counts its results from zero, so this turn's words carry over.
          draft.kept = draft.heard
          draft.base = draft.results = 0
          try {
            listener.start()
          } catch {
            held.recognizer = undefined
          }
        }
        held.recognizer = listener
        try {
          listener.start()
        } catch {
          held.recognizer = undefined
        }
      }
      const transcribed = (speaker: 'user' | 'voice', delta: string) => {
        if (speaker === 'user') draft.real += words(delta).length
        else {
          draft.speaking = Date.now() + 1500
          draft.base = draft.results
          draft.heard = []
          draft.kept = []
          draft.real = 0
        }
        publish()
      }

      events.onmessage = (message) => {
        const line = JSON.parse(message.data as string) as Line
        if (line.kind === 'voice-send' && line.voice === run.id) held.send(line.event)
        if (line.kind === 'voice' && line.run === run.id && line.voice.type === 'ended') teardown()
      }
      // Events reach the voice in the order the vendor sent them. Those that arrive while a POST
      // is out go together in the next one, so the relay costs one round trip, not one per event.
      // Each carries when it arrived, which times Gemini's transcript.
      const opened = Date.now()
      let pending: string[] = []
      let times: number[] = []
      let relaying = false
      async function relay() {
        relaying = true
        while (pending.length) {
          const body = { events: pending, times }
          pending = []
          times = []
          await api(`/api/runs/${held.run}/voice/event`, { body, method: 'POST' }).catch(
            (caught: Error) => setError(caught.message),
          )
        }
        relaying = false
      }
      function receive(event: string) {
        const time = Date.now() - opened
        const heard = heardOf(event, time)
        if (heard.started) {
          setState('live')
          listen()
        }
        for (const voice of heard.lines) {
          const detail: Transcript = { at: Date.now(), kind: 'voice', run: held.run, voice }
          window.dispatchEvent(new CustomEvent(heardEvent, { detail }))
          transcribed(voice.speaker, voice.delta)
        }
        pending.push(event)
        times.push(time)
        if (!relaying) void relay()
      }
      const audible = (until: number) => (draft.speaking = Math.max(draft.speaking, until))
      const options = { audible, held, receive }
      if (props.vendor === 'gemini') await openGemini(options)
      else await openGptLive(options)
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : String(caught))
      teardown()
    }
  }

  function stop() {
    const held = connection.current
    if (!held) return
    setState('stopping')
    void api(`/api/runs/${held.run}/voice/close`, { method: 'POST' }).catch(() => undefined)
    // GPT-Live answers session.close with session.closed. Without it, a second close ends the
    // voice. A Gemini voice ends at the first.
    held.timer = setTimeout(() => {
      void api(`/api/runs/${held.run}/voice/close`, { method: 'POST' }).catch(() => undefined)
      teardown()
    }, 5_000)
  }

  const disabled = props.ready
    ? undefined
    : props.vendor === 'gemini'
      ? 'Voice needs GEMINI_API_KEY on the server for Gemini Live.'
      : 'Voice needs OPENAI_API_KEY on the server for GPT-Live.'
  const label = {
    connecting: 'Connecting',
    idle: 'Voice',
    live: 'Stop voice',
    stopping: 'Stopping',
  }[state]
  return (
    <>
      {error && (
        <span title={error} {...styles.voiceError()}>
          {error}
        </span>
      )}
      <Button
        aria-label={label}
        aria-pressed={state === 'live'}
        disabled={!!disabled || state === 'connecting' || state === 'stopping'}
        onClick={state === 'live' ? stop : start}
        size={state === 'live' ? 'sm' : 'icon-sm'}
        title={disabled ?? (state === 'live' ? 'End the voice session' : 'Talk to this session')}
        variant={state === 'live' ? 'destructive' : 'outline'}
      >
        <Icon name="mic" size={16} />
        {state === 'live' && <span {...styles.voiceLabel()}>Listening</span>}
      </Button>
    </>
  )
}

/** What opening a vendor's connection takes from the button. */
type Open = {
  /** Marks the voice audible until a time, so the recognizer skips what the speaker plays. */
  audible: (until: number) => void
  /** The connection, whose `close`, `send`, and `meter` the vendor fills in. */
  held: Connection
  /** Takes one vendor event the server reads. */
  receive: (event: string) => void
}

/**
 * Opens GPT-Live: a WebRTC peer with the microphone and the `oai-events` data channel, and the
 * server's SDP answer.
 */
async function openGptLive(options: Open) {
  const held = options.held
  const peer = new RTCPeerConnection()
  const audio = new Audio()
  audio.autoplay = true
  peer.ontrack = (event) => {
    const stream = new MediaStream([event.track])
    audio.srcObject = stream
    // The recognizer hears the speaker too, since only GPT-Live's audio is echo-cancelled. While
    // the voice is audible, and 600 ms after, what the recognizer hears is not the user.
    const context = new AudioContext()
    const analyser = context.createAnalyser()
    context.createMediaStreamSource(stream).connect(analyser)
    const samples = new Float32Array(analyser.fftSize)
    const interval = setInterval(() => {
      analyser.getFloatTimeDomainData(samples)
      let sum = 0
      for (const sample of samples) sum += sample * sample
      if (Math.sqrt(sum / samples.length) > 0.01) options.audible(Date.now() + 600)
    }, 50)
    held.meter = { context, interval }
  }
  for (const track of held.microphone.getAudioTracks()) peer.addTrack(track, held.microphone)
  // The channel exists before the offer, so the offer negotiates it.
  const channel = peer.createDataChannel('oai-events')
  held.send = (event) => {
    if (channel.readyState === 'open') channel.send(event)
  }
  held.close = () => {
    peer.close()
    audio.srcObject = null
  }
  channel.onmessage = (message) => options.receive(message.data as string)

  await peer.setLocalDescription(await peer.createOffer())
  await gathered(peer)
  const answer = await api<{ sdp: string }>(`/api/runs/${held.run}/voice`, {
    body: { sdp: peer.localDescription?.sdp, vendor: 'gpt-live' },
    method: 'POST',
  })
  await peer.setRemoteDescription({ sdp: answer.sdp, type: 'answer' })
}

/** The worklet that hands each block of microphone samples to the page. */
const capture = `registerProcessor('capture', class extends AudioWorkletProcessor {
  process(inputs) {
    const samples = inputs[0]?.[0]
    if (samples) this.port.postMessage(samples.slice(0))
    return true
  }
})`

/** The microphone samples one Gemini audio message carries: 100 ms at 16 kHz. */
const block = 1_600

/**
 * Opens Gemini Live: the server's ephemeral token, a WebSocket that sends the setup first, the
 * microphone streamed as 16 kHz PCM once the setup completes, and Gemini's 24 kHz PCM played in
 * order and cut off when the user interrupts. The server reads every message but the audio.
 */
async function openGemini(options: Open) {
  const held = options.held
  const answer = await api<{ setup: string; url: string }>(`/api/runs/${held.run}/voice`, {
    body: { vendor: 'gemini' },
    method: 'POST',
  })
  // Chrome resamples the microphone into the 16 kHz context.
  const input = new AudioContext({ sampleRate: 16_000 })
  const output = new AudioContext({ sampleRate: 24_000 })
  const module = URL.createObjectURL(new Blob([capture], { type: 'text/javascript' }))
  await input.audioWorklet.addModule(module)
  URL.revokeObjectURL(module)
  // The socket opens after the last await, so its `open` cannot fire before `onopen` is set.
  const socket = new WebSocket(answer.url)
  socket.binaryType = 'arraybuffer'
  const playing = new Set<AudioBufferSourceNode>()
  let playAt = 0
  let started = false
  held.send = (event) => {
    if (socket.readyState === WebSocket.OPEN) socket.send(event)
  }
  held.close = () => {
    socket.onclose = null
    socket.close()
    void input.close()
    void output.close()
  }

  const node = new AudioWorkletNode(input, 'capture')
  input.createMediaStreamSource(held.microphone).connect(node)
  let samples: number[] = []
  node.port.onmessage = (message: MessageEvent<Float32Array>) => {
    if (!started) return
    samples.push(...message.data)
    if (samples.length < block) return
    const data = base64(pcm16(samples))
    samples = []
    held.send(
      JSON.stringify({ realtimeInput: { audio: { data, mimeType: 'audio/pcm;rate=16000' } } }),
    )
  }

  function play(data: string) {
    const bytes = Uint8Array.from(atob(data), (char) => char.charCodeAt(0))
    const pcm = new Int16Array(bytes.buffer, 0, bytes.length >> 1)
    const buffer = output.createBuffer(1, pcm.length, 24_000)
    buffer.getChannelData(0).set(Float32Array.from(pcm, (sample) => sample / 0x8000))
    const source = output.createBufferSource()
    source.buffer = buffer
    source.connect(output.destination)
    playAt = Math.max(playAt, output.currentTime)
    source.start(playAt)
    playAt += buffer.duration
    playing.add(source)
    source.onended = () => playing.delete(source)
    options.audible(Date.now() + (playAt - output.currentTime) * 1000 + 600)
  }

  socket.onopen = () => socket.send(answer.setup)
  socket.onclose = (event) => {
    const reason = event.reason || `closed (${event.code})`
    void api(`/api/runs/${held.run}/voice/disconnected`, { body: { reason }, method: 'POST' })
  }
  socket.onmessage = (message) => {
    const text =
      typeof message.data === 'string' ? message.data : decoder.decode(message.data as ArrayBuffer)
    const event = JSON.parse(text) as { serverContent?: GeminiContent; setupComplete?: unknown }
    if (event.setupComplete !== undefined) started = true
    const content = event.serverContent
    if (content?.interrupted) {
      for (const source of playing) source.stop()
      playing.clear()
      playAt = 0
    }
    for (const part of content?.modelTurn?.parts ?? [])
      if (part.inlineData) play(part.inlineData.data)
    if (!content?.modelTurn) return options.receive(text)
    // The audio stays in the page: the server gets the message without it, or nothing when the
    // audio was all it held.
    const { modelTurn: _, ...rest } = content
    if (Object.keys(rest).length === 0 && Object.keys(event).length === 1) return
    options.receive(JSON.stringify({ ...event, serverContent: rest }))
  }
}

/** The part of Gemini's `serverContent` the page reads. */
type GeminiContent = {
  interrupted?: boolean
  modelTurn?: { parts?: readonly { inlineData?: { data: string } }[] }
}

const decoder = new TextDecoder()

/** Float samples as 16-bit little-endian PCM. */
function pcm16(samples: readonly number[]) {
  const pcm = new Int16Array(samples.length)
  for (const [index, sample] of samples.entries())
    pcm[index] = Math.max(-0x8000, Math.min(0x7fff, Math.round(sample * 0x8000)))
  return new Uint8Array(pcm.buffer)
}

function base64(bytes: Uint8Array) {
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary)
}

/**
 * Resolves once the peer gathered its ICE candidates, so the offer carries them, as OpenAI's
 * GPT-Live WebRTC guide does. The guide fails after 10 s. Here the offer goes after 2 s with the
 * candidates gathered so far: a host candidate comes within milliseconds, and an interface that
 * never finishes, such as a VPN, otherwise blocks the voice.
 */
function gathered(peer: RTCPeerConnection) {
  return new Promise<void>((resolve) => {
    const timeout = setTimeout(() => {
      peer.removeEventListener('icegatheringstatechange', check)
      resolve()
    }, 2_000)
    function check() {
      if (peer.iceGatheringState !== 'complete') return
      clearTimeout(timeout)
      peer.removeEventListener('icegatheringstatechange', check)
      resolve()
    }
    peer.addEventListener('icegatheringstatechange', check)
    check()
  })
}
