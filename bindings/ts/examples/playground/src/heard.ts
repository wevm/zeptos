/**
 * What a voice vendor's event shows in the chat, read the same way by the page, which draws it at
 * once, and by the server, which streams its copy to every page.
 * @module
 */
/** One transcript line of the voice, as the page draws it. */
export type Heard = { delta: string; speaker: 'user' | 'voice'; start: number; type: 'transcript' }

/**
 * What a vendor event shows in the chat: whether the session started, and its transcript lines.
 * GPT-Live stamps each delta with `start_ms`. Gemini's carry no time, so they take `time`, when
 * the page received them, which the page's own copy of the line also uses.
 */
export function heardOf(
  event: string,
  time: number,
): { lines: readonly Heard[]; started: boolean } {
  type Text = { text?: string } | undefined
  const heard = JSON.parse(event) as {
    delta?: string
    serverContent?: { inputTranscription?: Text; outputTranscription?: Text }
    setupComplete?: unknown
    start_ms?: number
    type?: string
  }
  if (heard.type === 'session.started') return { lines: [], started: true }
  if (
    heard.type === 'session.input_transcript.delta' ||
    heard.type === 'session.output_transcript.delta'
  ) {
    if (!heard.delta) return { lines: [], started: false }
    const speaker = heard.type === 'session.input_transcript.delta' ? 'user' : 'voice'
    const line: Heard = {
      delta: heard.delta,
      speaker,
      start: heard.start_ms ?? 0,
      type: 'transcript',
    }
    return { lines: [line], started: false }
  }
  const content = heard.serverContent
  const lines: Heard[] = []
  const user = content?.inputTranscription?.text
  if (user) lines.push({ delta: user, speaker: 'user', start: time, type: 'transcript' })
  const said = content?.outputTranscription?.text
  if (said) lines.push({ delta: said, speaker: 'voice', start: time, type: 'transcript' })
  return { lines, started: heard.setupComplete !== undefined }
}
