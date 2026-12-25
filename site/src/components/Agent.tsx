/**
 * The landing's coding agent: a zeptos session on the wasm engine in the page, in Code Mode, whose
 * cells run in a Zembed sandbox that holds a copy of the repository, and a real model behind the
 * site's proxy. On load it asks `Setup.prompt` and replays a recorded answer, so a visitor
 * watches a real turn without a model call. Each prompt the visitor sends goes to the model live.
 *
 * Each turn folds its thinking and tool calls into one line that shows the current step, and
 * expands once the turn ends. Words the model writes before a tool call are thinking too, but
 * Claude writes them first, so the page holds a message's first words until they are long enough
 * to be the answer or a tool call claims them.
 * @module
 */
import { useCallback, useEffect, useRef, useState } from 'react'
import type * as Model from '../agent/Model.ts'
import * as Setup from '../agent/Setup.ts'
import * as Proxy from '../Proxy.ts'

type Step =
  | { text: string; type: 'thought' }
  | {
      id: string
      input: Record<string, unknown>
      name: string
      result?: { error: boolean; text: string }
      type: 'tool'
    }

/** One prompt and its reply: the folded steps, the thinking that streams now, and the answer. */
type Turn = {
  answer: string
  cached: boolean
  error?: string
  ms?: number
  prompt: string
  steps: readonly Step[]
  thought: string
}

type Stats = { firstWord?: number; tools: number; wasm?: number }

/** Words held before they count as the answer: a sentence or two, about 40 tokens. */
const holdChars = 160

const suggestions = [
  Setup.prompt,
  'how does a session resume after a crash?',
  'show me examples/basic.zig',
]

/** The first line of a cell's code that does something, as a step names it. */
function first(code: unknown): string {
  const lines = String(code ?? '').split('\n')
  const line = lines.find((text) => text.trim() !== '' && !text.trim().startsWith('//'))
  return (line ?? '').trim()
}

type Handle = {
  /** Receives the parts of the model call in flight. */
  observe: { current: ((part: Model.Part) => void) | undefined }
  /** The recorded responses, when the recording answers `Setup.prompt`. */
  recorded: readonly (readonly Model.Chunk[])[] | undefined
  /** The responses left to replay, set while the page replays its first turn. */
  replay: { current: (readonly Model.Chunk[])[] | undefined }
  session: Awaited<ReturnType<typeof Setup.open>>
}

// The package, its engine, the sandbox's module, the repository, and the recording load in the
// browser only, after the page renders, as their own chunks.
async function open(wasm: (bytes: number) => void): Promise<Handle> {
  const [lite, plugins, providers, ModelModule, response, cells, repo, recording] =
    await Promise.all([
      import('zeptos/lite'),
      import('zeptos/plugins'),
      import('zeptos/providers'),
      import('../agent/Model.ts'),
      fetch('/zeptos.wasm'),
      // Zembed's module with the shell and Python, which runs the cells.
      fetch('/zembed-core-py.wasm').then(async (r) => WebAssembly.compile(await r.arrayBuffer())),
      fetch('/repo.json').then((r) => r.json() as Promise<Record<string, string>>),
      // JSON imports type tuples as arrays, so the recording's shape comes from `record.ts`.
      import('../agent/cached.json').then((m) => m.default as unknown as Model.Recording),
    ])
  const bytes = await response.arrayBuffer()
  wasm(bytes.byteLength)
  const observe: Handle['observe'] = { current: undefined }
  const replay: Handle['replay'] = { current: undefined }
  const transport = ModelModule.transport({
    cached: () => replay.current?.shift(),
    live: lite.Transport.from({ request: (r) => fetch(r.url, r), type: 'http' }),
    observe: (part) => observe.current?.(part),
  })
  const session = await Setup.open({
    baseUrl: `${location.origin}/api/anthropic`,
    cells,
    files: repo,
    lite,
    module: await WebAssembly.compile(bytes),
    plugins,
    providers,
    transport,
  })
  const recorded = recording.prompt === Setup.prompt ? recording.responses : undefined
  return { observe, recorded: recorded?.length ? recorded : undefined, replay, session }
}

/**
 * Folds the parts of each model call into the turn. A message's words wait in `held` until they
 * pass {@link holdChars} or the message ends, when they become the answer, or until a tool call
 * claims them as thinking.
 */
function fold(edit: (fn: (turn: Turn) => Turn) => void) {
  let held = ''
  let answering = false
  // Thinking that streams joins the steps once the next step starts.
  const settle = (turn: Turn): Turn =>
    turn.thought.trim() === ''
      ? { ...turn, thought: '' }
      : { ...turn, steps: [...turn.steps, { text: turn.thought, type: 'thought' }], thought: '' }
  const commit = () => {
    const text = held
    held = ''
    answering = true
    edit((turn) => ({ ...settle(turn), answer: turn.answer + text }))
  }
  return (part: Model.Part) => {
    if (part.type === 'thinking') edit((turn) => ({ ...turn, thought: turn.thought + part.text }))
    if (part.type === 'text') {
      if (answering) edit((turn) => ({ ...turn, answer: turn.answer + part.text }))
      else {
        held += part.text
        if (held.length >= holdChars || held.includes('\n\n')) commit()
      }
    }
    if (part.type === 'tool') {
      // The message's words, held or already shown as the answer, were thinking before the call.
      const said = held
      held = ''
      answering = false
      const call: Step = { id: part.id, input: {}, name: part.name, type: 'tool' }
      edit((turn) => {
        const words = `${turn.answer}${said}`.trim()
        const settled = settle({ ...turn, thought: `${turn.thought}${words ? ` ${words}` : ''}` })
        return { ...settled, answer: '', steps: [...settled.steps, call] }
      })
    }
    if (part.type === 'input')
      edit((turn) => ({
        ...turn,
        steps: turn.steps.map((step) =>
          step.type === 'tool' && step.id === part.id ? { ...step, input: part.input } : step,
        ),
      }))
    if (part.type === 'end') {
      if (held !== '') commit()
      answering = false
    }
    if (part.type === 'error') edit((turn) => ({ ...turn, error: part.message }))
  }
}

export function Agent() {
  const [turns, setTurns] = useState<readonly Turn[]>([])
  const [busy, setBusy] = useState(false)
  const [draft, setDraft] = useState('')
  const [stats, setStats] = useState<Stats>({ tools: 0 })
  const live = useRef<Promise<Handle> | undefined>(undefined)
  const root = useRef<HTMLDivElement>(null)
  const scroller = useRef<HTMLDivElement>(null)
  const input = useRef<HTMLInputElement>(null)
  const played = useRef(false)

  const connect = useCallback(() => {
    live.current ??= open((wasm) => setStats((s) => ({ ...s, wasm })))
    return live.current
  }, [])

  const send = useCallback(
    async (prompt: string, options: { cached?: boolean } = {}) => {
      if (busy || prompt.trim() === '') return
      const cached = options.cached ?? false
      setBusy(true)
      setDraft('')
      setTurns((t) => [...t, { answer: '', cached, prompt, steps: [], thought: '' }])
      // Every update belongs to the turn this prompt just opened, the last one.
      const edit = (fn: (turn: Turn) => Turn) =>
        setTurns((t) => (t.length === 0 ? t : [...t.slice(0, -1), fn(t.at(-1)!)]))
      const started = performance.now()
      const handle = await connect().catch((error: unknown) => {
        edit((turn) => ({ ...turn, error: String(error) }))
        return undefined
      })
      try {
        if (!handle) return
        handle.replay.current = cached ? handle.recorded?.map((chunks) => chunks) : undefined
        const into = fold(edit)
        let first = true
        handle.observe.current = (part) => {
          if (first && (part.type === 'text' || part.type === 'thinking')) {
            first = false
            setStats((s) => ({ ...s, firstWord: performance.now() - started }))
          }
          into(part)
        }
        const request = await handle.session.send({ prompt })
        for await (const event of handle.session.events(request)) {
          if (event.type === 'run.failed')
            edit((turn) => ({ ...turn, error: turn.error ?? event.payload.error.message }))
          if (event.type !== 'tool.result' || event.payload.parentCallId) continue
          const payload = event.payload
          setStats((s) => ({ ...s, tools: s.tools + 1 }))
          const result = { error: payload.status !== 'completed', text: output(payload.result) }
          edit((turn) => ({
            ...turn,
            steps: turn.steps.map((step) =>
              step.type === 'tool' && step.id === payload.callId ? { ...step, result } : step,
            ),
          }))
        }
      } catch (error) {
        edit((turn) => ({ ...turn, error: error instanceof Error ? error.message : String(error) }))
      } finally {
        if (handle) {
          handle.replay.current = undefined
          handle.observe.current = undefined
        }
        edit((turn) => ({ ...turn, ms: performance.now() - started }))
        setBusy(false)
        input.current?.focus({ preventScroll: true })
      }
    },
    [busy, connect],
  )

  // The first prompt types itself once the window is on screen, and replays its recorded answer.
  useEffect(() => {
    const element = root.current
    if (!element) return
    const observer = new IntersectionObserver((entries) => {
      if (!entries.some((entry) => entry.isIntersecting) || played.current) return
      played.current = true
      observer.disconnect()
      void type(Setup.prompt)
    })
    observer.observe(element)
    return () => observer.disconnect()
    async function type(text: string) {
      const handle = await connect().catch(() => undefined)
      // Without a recording the page waits for the visitor, so a page view costs no model call.
      if (!handle?.recorded) return
      for (let i = 1; i <= text.length; i++) {
        setDraft(text.slice(0, i))
        await new Promise((resolve) => setTimeout(resolve, 34 + (i % 3) * 18))
      }
      await new Promise((resolve) => setTimeout(resolve, 280))
      void send(text, { cached: true })
    }
    // Runs once, on mount.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  useEffect(() => {
    const element = scroller.current
    if (element) element.scrollTop = element.scrollHeight
  }, [turns])

  const last = turns.at(-1)
  return (
    <div className="agent-wrap">
      <div
        className="agent"
        ref={root}
        onClick={() => input.current?.focus({ preventScroll: true })}
      >
        <i aria-hidden className="tick" data-corner="tl" />
        <i aria-hidden className="tick" data-corner="tr" />
        <i aria-hidden className="tick" data-corner="bl" />
        <i aria-hidden className="tick" data-corner="br" />
        <div className="agent-bar">
          <span>~/zeptos</span>
          <span
            title={
              last?.cached
                ? 'A recorded turn of this model, replayed at its own pace. Ask your own.'
                : 'The engine runs in this page. The model answers live.'
            }
          >
            {Proxy.model} · {last?.cached ? 'cached' : 'live'}
          </span>
        </div>

        <div className="agent-log" ref={scroller} aria-live="polite">
          <p className="agent-hello">
            zeptos.wasm in this tab, in Code Mode over a sandbox with a copy of this repository.
          </p>
          {turns.map((turn, i) => (
            <Exchange key={i} turn={turn} />
          ))}
        </div>

        <form
          className="agent-prompt"
          onSubmit={(event) => {
            event.preventDefault()
            void send(draft)
          }}
        >
          <span className="agent-caret" aria-hidden>
            ›
          </span>
          <input
            aria-label="Prompt"
            disabled={busy}
            onChange={(event) => setDraft(event.target.value)}
            placeholder={busy ? '' : 'ask about zeptos'}
            ref={input}
            spellCheck={false}
            value={draft}
          />
        </form>
      </div>

      <div className="agent-measure" aria-live="polite">
        <span>
          {stats.wasm ? `zeptos.wasm ${Math.round(stats.wasm / 1024)} KB` : 'loading zeptos.wasm'}
        </span>
        {stats.firstWord !== undefined && <span>first word {stats.firstWord.toFixed(0)} ms</span>}
        {stats.tools > 0 && (
          <span>
            {stats.tools} tool {stats.tools === 1 ? 'call' : 'calls'}
          </span>
        )}
      </div>

      <div className="agent-suggest">
        {suggestions.map((prompt) => (
          <button disabled={busy} key={prompt} onClick={() => void send(prompt)} type="button">
            {prompt}
          </button>
        ))}
      </div>
    </div>
  )
}

function Exchange(props: { turn: Turn }) {
  const turn = props.turn
  const done = turn.ms !== undefined
  const thinking = turn.steps.length > 0 || turn.thought !== '' || (!done && turn.answer === '')
  return (
    <>
      <p className="agent-user">
        <span aria-hidden>›</span> {turn.prompt}
      </p>
      {thinking && <Thought turn={turn} />}
      {turn.answer !== '' && <div className="agent-text">{markdown(turn.answer)}</div>}
      {turn.error && <p className="agent-error">{turn.error}</p>}
    </>
  )
}

/** The last sentence of streamed thinking, which the line shows as it grows. */
function latest(text: string): string {
  const sentences = text.trim().split(/(?<=[.!?])\s+/)
  return sentences.at(-1) || sentences.at(-2) || ''
}

/**
 * A cell's output as text. Code Mode answers `exec` with content blocks whose first holds the
 * cell's status and wall time, which the row leaves out.
 */
function output(result: string): string {
  const blocks = (() => {
    try {
      return JSON.parse(result) as unknown
    } catch {
      return undefined
    }
  })()
  if (!Array.isArray(blocks)) return result
  const texts = blocks.flatMap((block: { text?: unknown }) =>
    typeof block.text === 'string' ? [block.text] : [],
  )
  const head = texts[0] ?? ''
  const rest = head.startsWith('Script ') ? (head.split('\nOutput:\n')[1] ?? '') : head
  return [rest, ...texts.slice(1)].join('').trim()
}

/** Names a tool call's step, as the line shows it while the call runs. */
function describe(step: Extract<Step, { type: 'tool' }>): string {
  return step.name === 'exec' ? `Running ${first(step.input.code)}` : step.name
}

/**
 * The turn's chain of thought on one line. While the turn runs, the line shows its latest step
 * and replaces it with the next. Once the turn ends, it reads how long the turn took and expands
 * to every step.
 */
function Thought(props: { turn: Turn }) {
  const turn = props.turn
  const [open, setOpen] = useState(false)
  const done = turn.ms !== undefined
  const last = turn.steps.at(-1)
  const calls = turn.steps.filter((step) => step.type === 'tool').length
  const streaming = !done && turn.thought !== ''
  const label = (() => {
    if (done) {
      const seconds = (turn.ms! / 1000).toFixed(1)
      if (calls === 0) return `Thought for ${seconds} s`
      return `Worked for ${seconds} s · ${calls} tool ${calls === 1 ? 'call' : 'calls'}`
    }
    if (streaming) return latest(turn.thought)
    if (!last) return 'Thinking'
    if (last.type === 'thought') return latest(last.text)
    return describe(last)
  })()
  const active = !done && !streaming && turn.answer === ''
  return (
    <div className="agent-thought" data-open={open}>
      <button
        aria-expanded={open}
        className="agent-thought-line"
        disabled={turn.steps.length === 0}
        onClick={(event) => {
          event.stopPropagation()
          setOpen((value) => !value)
        }}
        type="button"
      >
        <span aria-hidden className="agent-thought-mark" />
        <span
          className="agent-thought-label"
          data-active={active}
          data-streaming={streaming}
          // A new step enters with its own animation, and streamed words extend the same step.
          key={streaming ? `thought-${turn.steps.length}` : label}
        >
          {inline(label)}
        </span>
      </button>
      <div className="agent-thought-body">
        <div>
          {turn.steps.map((step, i) =>
            step.type === 'thought' ? (
              <p className="agent-thought-text" key={i}>
                {inline(step.text.trim())}
              </p>
            ) : (
              <Row key={i} step={step} />
            ),
          )}
        </div>
      </div>
    </div>
  )
}

function Row(props: { step: Extract<Step, { type: 'tool' }> }) {
  const step = props.step
  const label = step.name
  const target = step.name === 'exec' ? first(step.input.code) : ''
  const result = step.result
  const lines = result ? result.text.split('\n').length : 0
  const summary = (() => {
    if (!result) return '…'
    if (result.error) return 'failed'
    return `${lines} ${lines === 1 ? 'line' : 'lines'}`
  })()
  return (
    <div className="agent-tool" data-pending={!result}>
      <p className="agent-tool-head">
        <span className="agent-tool-name">{label}</span>
        <span className="agent-tool-target">{target}</span>
        <span className="agent-tool-sum" data-bad={result?.error === true}>
          {summary}
        </span>
      </p>
      {result && (
        <pre className="agent-out" data-bad={result.error}>
          {result.text.split('\n').slice(0, 6).join('\n')}
          {lines > 6 ? `\n… ${lines - 6} more` : ''}
        </pre>
      )}
    </div>
  )
}

/**
 * Renders the Markdown a model answers in: paragraphs, lists, fenced code, and headings as bold
 * lines, with inline code, bold, and links. Other syntax shows as written.
 */
function markdown(text: string) {
  const blocks: React.ReactNode[] = []
  const lines = text.split('\n')
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!
    if (line.startsWith('```')) {
      const code: string[] = []
      for (i++; i < lines.length && !lines[i]!.startsWith('```'); i++) code.push(lines[i]!)
      blocks.push(<pre key={i}>{code.join('\n')}</pre>)
      continue
    }
    if (/^\s*([-*]|\d+\.)\s/.test(line)) {
      const items: string[] = []
      for (; i < lines.length && /^\s*([-*]|\d+\.)\s/.test(lines[i]!); i++)
        items.push(lines[i]!.replace(/^\s*([-*]|\d+\.)\s/, ''))
      i--
      blocks.push(
        <ul key={i}>
          {items.map((item, j) => (
            <li key={j}>{inline(item)}</li>
          ))}
        </ul>,
      )
      continue
    }
    if (line.trim() === '') continue
    const heading = /^#{1,6}\s+(.*)$/.exec(line)
    blocks.push(
      <p className={heading ? 'agent-text-heading' : undefined} key={i}>
        {inline(heading ? heading[1]! : line)}
      </p>,
    )
  }
  return blocks
}

/** Renders inline code, bold, and links. */
function inline(text: string) {
  return text.split(/(`[^`]+`|\*\*[^*]+\*\*|\[[^\]]+\]\([^)]+\))/).map((part, i) => {
    if (part.startsWith('`') && part.endsWith('`') && part.length > 1)
      return <code key={i}>{part.slice(1, -1)}</code>
    if (part.startsWith('**') && part.endsWith('**') && part.length > 4)
      return <strong key={i}>{part.slice(2, -2)}</strong>
    const link = /^\[([^\]]+)\]\(([^)]+)\)$/.exec(part)
    if (link) return <span key={i}>{link[1]}</span>
    return part
  })
}
