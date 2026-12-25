/**
 * The conversation, built as AI Elements' Chat builds it: the person's turns as muted bubbles on
 * the right, and each agent turn as a message whose tool calls are Trace rows and whose reply is
 * streamed Markdown. A run of tool calls folds into one Chain of Thought line that names the
 * running step. A row opens to its input and output in code blocks, and a Code Mode `exec` row to
 * its cell's code and what it printed.
 * @module
 */
import { useLayoutEffect, useMemo, useRef, type ReactNode } from 'react'
import type { Event } from 'zeptos'
import { pretty, type Delegate, type Message as Line, type Run } from './api.ts'
import * as styles from './Chat.styles.ts'
import {
  Bubble,
  CodeBlock,
  Message,
  MessageContent,
  Spinner,
  Trace,
  TraceCollapsible,
  TraceCollapsibleContent,
  TraceCollapsibleTrigger,
  TraceIcon,
  TraceLine,
  TraceTitle,
} from './elements.tsx'
import { Icon, type IconName } from './Icon.tsx'
import { Markdown } from './Markdown.tsx'
import { SpokenDraft, useVoiceDraft } from './Voice.tsx'

type Tool = {
  /**
   * A Code Mode cell: its JavaScript, the run's status line, what it printed, and the commands its
   * sandbox delegated, in the order they started.
   */
  cell?: { code: string; delegates: Delegated[]; meta: string; output: string } | undefined
  input: unknown
  kind: 'tool'
  name: string
  result?: string | undefined
  status: string
  summary: string
}

/** A delegated command, `interrupted` once its cell has a result and the command has none. */
type Delegated = Delegate & { interrupted?: true | undefined }

type Item =
  | { kind: 'assistant'; open: boolean; text: string }
  | { agents: readonly number[]; kind: 'child' }
  | { from: number | undefined; kind: 'message'; text: string }
  | { error?: boolean | undefined; kind: 'notice'; text: string }
  | Tool
  | { kind: 'user'; spoken?: boolean | undefined; text: string }
  | { kind: 'voice'; text: string }

/** A file the composer attached, as the prompt carries it. */
export type File = {
  /** The file's name. */
  name: string
  /** The file's text. */
  text: string
}

const attachment = /\n*<attachment name="([^"\n]*)">\n([\s\S]*?)\n<\/attachment>/g

/** A prompt with its files in `<attachment>` blocks after what was typed, which the model reads. */
export function withFiles(text: string, files: readonly File[]) {
  return [
    text,
    ...files.map((file) => `<attachment name="${file.name}">\n${file.text}\n</attachment>`),
  ]
    .filter(Boolean)
    .join('\n\n')
}

function parseFiles(prompt: string) {
  const names = [...prompt.matchAll(attachment)].map((match) => match[1]!)
  return { names, text: prompt.replace(attachment, '').trim() }
}

/**
 * A tool call's one-line summary: the argument a person reads first, such as the command or path.
 */
function summarize(input: unknown, tool: string) {
  const value = (() => {
    try {
      return typeof input === 'string' ? (JSON.parse(input) as unknown) : input
    } catch {
      return input
    }
  })()
  if (!value || typeof value !== 'object') return String(value ?? '')
  const record = value as Record<string, unknown>
  const prompt = typeof record.prompt === 'string' ? record.prompt.trim() : ''
  if (tool === 'spawn_agent') {
    const mode = record.mode === 'foreground' ? 'foreground' : 'background'
    const task = prompt || record.task
    return `${mode} agent${task ? `: ${task}` : ''}`
  }
  if (tool === 'send_agent_message') {
    const target = record.agent_id === undefined ? 'agent' : `agent ${record.agent_id}`
    const body = prompt || record.message
    return body ? `${target}: ${body}` : target
  }
  const keys = [
    'command',
    'cmd',
    'file_path',
    'path',
    'pattern',
    'role',
    'title',
    'task',
    'message',
  ]
  for (const key of keys) if (typeof record[key] === 'string') return record[key] as string
  return Object.values(record).find((entry) => typeof entry === 'string') ?? ''
}

/** A Code Mode `exec` call's JavaScript, or undefined for any other call. */
function cellCode(tool: string, input: unknown) {
  if (tool !== 'exec') return undefined
  if (typeof input === 'string') return input
  const code = (input as { code?: unknown } | null)?.code
  return typeof code === 'string' ? code : undefined
}

/** A verb in the present participle and the past tense, with the irregular verbs agents use. */
function conjugate(verb: string): [string, string] {
  const irregular: Record<string, [string, string]> = {
    build: ['building', 'built'],
    find: ['finding', 'found'],
    get: ['getting', 'got'],
    make: ['making', 'made'],
    read: ['reading', 'read'],
    run: ['running', 'ran'],
    see: ['seeing', 'saw'],
    set: ['setting', 'set'],
    show: ['showing', 'showed'],
    write: ['writing', 'wrote'],
  }
  const known = irregular[verb.toLowerCase()]
  if (known) return known
  if (/[^aeiou]y$/.test(verb)) return [`${verb}ing`, `${verb.slice(0, -1)}ied`]
  if (verb.endsWith('e')) return [`${verb.slice(0, -1)}ing`, `${verb}d`]
  return [`${verb}ing`, `${verb}ed`]
}

/** A string's last quoted literal, so `dir + "/notes.txt"` reads as `/notes.txt`. */
function literal(expression: string) {
  const found = [...expression.matchAll(/"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|`([^`]*)`/g)].pop()
  return found ? (found[1] ?? found[2] ?? found[3] ?? '') : expression.trim()
}

const basename = (path: string) => path.split('/').filter(Boolean).pop() ?? path

/**
 * What a Code Mode cell does, read from the `tools.X({ ... })` calls in its JavaScript, as one
 * phrase per call in each tense: a Bash call by its description, a file tool by the file's name.
 */
function cellSteps(code: string): readonly [string, string][] {
  const verbs: Record<string, string> = {
    Edit: 'edit',
    Glob: 'find',
    Grep: 'search for',
    Read: 'read',
    Write: 'write',
    send_agent_message: 'message',
    spawn_agent: 'start',
  }
  return [...code.matchAll(/tools\.(\w+)\(\s*\{([\s\S]*?)\}\s*\)/g)].map((call) => {
    const fields: Record<string, string> = {}
    for (const field of call[2]!.matchAll(
      /(\w+)\s*:\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`|[^,]+)/g,
    ))
      fields[field[1]!] = literal(field[2]!)
    const tool = call[1]!
    const sentence = (verb: string, rest: string): [string, string] => {
      const [first, ...more] = verb.split(' ')
      const [doing, done] = conjugate(first!)
      const tail = [...more, rest].filter(Boolean).join(' ')
      return [`${doing} ${tail}`.trim(), `${done} ${tail}`.trim()]
    }
    if (tool === 'Bash' && fields.description) {
      const [verb, ...rest] = fields.description.split(' ')
      return sentence(
        verb!.toLowerCase(),
        rest.join(' ').replace(/^./, (c) => c.toLowerCase()),
      )
    }
    if (tool === 'Bash') return sentence('run', fields.command ?? '')
    const what = fields.file_path ? basename(fields.file_path) : summarize(fields, tool)
    return sentence(verbs[tool] ?? `call ${tool}`, what)
  })
}

/** Phrases joined as a sentence: the first three, then how many more. */
function sentence(phrases: readonly string[]) {
  const shown = phrases.slice(0, 3)
  const more = phrases.length - shown.length
  const text = more > 0 ? `${shown.join(', ')}, and ${more} more` : shown.join(', ')
  return text.replace(/^./, (c) => c.toUpperCase())
}

/**
 * A cell's result as its status line and its output. The result is a list of text blocks whose
 * first block reads `Script completed`, the wall time, then `Output:` before what the cell printed.
 */
function cellOutput(result: string) {
  const text = (() => {
    try {
      const blocks = JSON.parse(result) as unknown
      if (typeof blocks === 'string') return blocks
      if (Array.isArray(blocks))
        return blocks.map((block) => (block as { text?: string }).text ?? '').join('')
    } catch {}
    return result
  })()
  const at = text.indexOf('Output:\n')
  if (at < 0) return { meta: '', output: text }
  return { meta: text.slice(0, at).trim().replace(/\n/g, ' · '), output: text.slice(at + 8) }
}

/**
 * The request id of a child's completion that `event` accepts, as a new turn or steered into the
 * running one.
 */
function completionId(event: Extract<Event.Event, { type: 'input.accepted' }>) {
  const id = event.payload.kind === 'steer' ? event.payload.requestId : event.requestId
  // A completion into a conversation with the host is `host-message-agent-completion-…`.
  return id?.includes('agent-completion-') ? id : undefined
}

/** A message another agent sent with `send_agent_message`, as its sender and body. */
function agentMessage(event: Extract<Event.Event, { type: 'input.accepted' }>) {
  const id = event.payload.kind === 'steer' ? event.payload.requestId : event.requestId
  if (!id?.startsWith('agent-message')) return undefined
  const input = event.payload.input
  const from = Number(/^A directed message from agent (\d+)/.exec(input)?.[1])
  const body = input.split('\nMessage body:\n')[1] ?? input
  return { from: Number.isNaN(from) ? undefined : from, kind: 'message', text: body } as const
}

/**
 * The transcript: text joined across deltas, each tool call with its result, and notices worth
 * reading.
 */
function transcript(messages: readonly Line[]) {
  const items: Item[] = []
  const tools = new Map<string, Tool>()
  // Each delegated command by its call id, and the cell that started the latest one.
  const delegates = new Map<string, Delegated>()
  let cell: Tool | undefined
  // A turn resumed after a crash accepts its prompt again under the same request id.
  const accepted = new Set<string>()
  // Each speaker's latest spoken bubble, where it sits in `items`, and its last delta's start.
  const spoken = new Map<
    'user' | 'voice',
    { index: number; item: Extract<Item, { kind: 'user' | 'voice' }>; last: number }
  >()
  // Prompts sent from this page. A transcript rebuilt from the store has only their accepted input.
  const prompts: string[] = []
  for (const message of messages)
    if (message.kind === 'voice' && message.voice.type === 'routed')
      prompts.push(message.voice.prompt)
  let text: Extract<Item, { kind: 'assistant' }> | undefined
  const notice = (line: string, error?: boolean) =>
    items.push({ error, kind: 'notice', text: line })
  for (const message of messages) {
    if (message.kind === 'prompt') {
      text = undefined
      spoken.clear()
      prompts.push(message.text)
      items.push({ kind: 'user', text: message.text })
    } else if (message.kind === 'delegate') {
      const known = delegates.get(message.callId)
      if (known) Object.assign(known, message)
      else if (cell?.cell) {
        const line = { ...message }
        delegates.set(message.callId, line)
        cell.cell.delegates.push(line)
      }
    } else if (message.kind === 'log' && message.level === 'error') notice(message.text, true)
    else if (message.kind === 'log' && message.text.startsWith('Model: ')) notice(message.text)
    else if (message.kind === 'request') {
      const request = message.request
      if (request.result && !request.result.steered && request.status !== 'completed')
        notice(`${request.status}${request.result.error ? `: ${request.result.error}` : ''}`, true)
    } else if (message.kind === 'voice') {
      const line = message.voice
      if (line.type === 'transcript') {
        // GPT-Live stamps each delta with its own start time, so one bubble per speaker keeps
        // growing. A new one starts once the other speaker answered and this one resumes after a
        // pause.
        const open = spoken.get(line.speaker)
        const other = line.speaker === 'user' ? 'voice' : 'user'
        const answered = (spoken.get(other)?.index ?? -1) > (open?.index ?? -1)
        const paused = open !== undefined && line.start - open.last > 1500
        if (open && !(answered && paused)) {
          open.item.text += line.delta
          open.last = line.start
        } else {
          text = undefined
          const item: Extract<Item, { kind: 'user' | 'voice' }> =
            line.speaker === 'user'
              ? { kind: 'user', spoken: true, text: line.delta.trimStart() }
              : { kind: 'voice', text: line.delta.trimStart() }
          spoken.set(line.speaker, { index: items.length, item, last: line.start })
          items.push(item)
        }
      } else if (line.type === 'routed' && line.failed)
        notice(`Voice could not send "${line.prompt}": ${line.failed}`, true)
      else if (line.type === 'started' || line.type === 'ended') {
        spoken.clear()
        notice(line.type === 'started' ? 'Voice on' : `Voice off (${line.reason})`)
      } else if (line.type === 'error') notice(`Voice: ${line.text}`, true)
    } else if (message.kind === 'event') {
      const event = message.event
      if (event.type === 'assistant.delta') {
        if (!text) items.push((text = { kind: 'assistant', open: true, text: '' }))
        text.text += event.payload.text
      } else if (event.type === 'assistant.message') {
        if (text) text.open = false
        else items.push({ kind: 'assistant', open: false, text: event.payload.text })
        text = undefined
      } else if (event.type === 'tool.call') {
        // The cell's own row shows the calls it makes.
        if (event.payload.parentCallId) continue
        text = undefined
        const code = cellCode(event.payload.tool, event.payload.arguments)
        const item: Tool = {
          cell: code === undefined ? undefined : { code, delegates: [], meta: '', output: '' },
          input: event.payload.arguments,
          kind: 'tool',
          name: event.payload.tool,
          status: 'running',
          summary:
            code === undefined
              ? summarize(event.payload.arguments, event.payload.tool)
              : [...new Set([...code.matchAll(/tools\.(\w+)/g)].map((m) => m[1]))].join(', ') ||
                code.trim().split('\n')[0]!,
        }
        tools.set(event.payload.callId, item)
        if (item.cell) cell = item
        items.push(item)
      } else if (event.type === 'tool.result') {
        const item = tools.get(event.payload.callId)
        // A command still open when its cell ends lost its reply, as after a crash of the brain.
        for (const line of item?.cell?.delegates ?? [])
          if (line.endedAt === undefined) line.interrupted = true
        if (item)
          Object.assign(item, {
            cell: item.cell && { ...item.cell, ...cellOutput(event.payload.result) },
            result: event.payload.result,
            status: event.payload.status,
          })
      } else if (event.type === 'input.accepted' && agentMessage(event)) {
        text = undefined
        items.push(agentMessage(event)!)
      } else if (
        event.type === 'input.accepted' &&
        event.payload.kind === 'prompt' &&
        event.requestId !== undefined &&
        accepted.has(event.requestId)
      ) {
        // The prompt shows once, where the turn first accepted it.
      } else if (event.type === 'input.accepted' && !completionId(event)) {
        if (event.payload.kind === 'prompt' && event.requestId) accepted.add(event.requestId)
        const raw = event.payload.input.replace(/\n\n<agent_context>[\s\S]*$/, '')
        // The assignment envelope describes the tool protocol, not the person's message.
        const task =
          event.requestId === 'agent-task' && raw.startsWith('You are an agent ')
            ? raw.match(/\n\nDelegated task:\n([\s\S]*)\n\nTo finish, call `submit_result`/)
            : undefined
        const input = task?.[1] ?? raw
        const sent = prompts.indexOf(input)
        if (sent >= 0) prompts.splice(sent, 1)
        else {
          text = undefined
          items.push({ kind: 'user', text: input })
        }
      } else if (event.type === 'input.accepted') {
        text = undefined
        // `agent-completion-1.2+3.1~1` names agents 1 and 3.
        const agents = [...completionId(event)!.matchAll(/(\d+)\.\d+/g)].map((m) => Number(m[1]))
        if (agents.length > 0) items.push({ agents, kind: 'child' })
      } else if (event.type === 'run.failed')
        notice(`${event.payload.status}: ${event.payload.error.message}`, true)
      else if (event.type === 'model.attempt.retrying')
        notice(`Retrying (${event.payload.nextAttempt}/${event.payload.maxAttempts})`)
      else if (event.type === 'model.compaction.completed') notice('Compacted the context')
    }
  }
  return items
}

/** The conversation of the session's main agent. */
export function Chat(props: { messages: readonly Line[]; run: Run | undefined }) {
  const run = props.run
  const items = useMemo(() => transcript(props.messages), [props.messages])
  const draft = useVoiceDraft(run?.id ?? '')
  // While the voice is live, the open Spoken bubble holds the draft: the last user item, when it
  // was spoken in this voice session and the voice has not answered since. Otherwise the draft
  // opens one.
  const draftAt = (() => {
    if (!draft.live) return -1
    for (let index = items.length - 1; index >= 0; index--) {
      const item = items[index]!
      if (item.kind === 'voice' || (item.kind === 'notice' && item.text === 'Voice on')) break
      if (item.kind === 'user') return item.spoken ? index : items.length
    }
    return items.length
  })()
  const running = run?.status === 'running'
  const turns = useMemo(() => group(items), [items])
  const follow = useMemo(() => [items, draft], [items, draft])
  const last = turns.at(-1)
  return (
    <Scroller deps={follow}>
      {/* One keyed list, so a draft bubble at the end stays mounted once its first words land. */}
      {[
        ...turns.map((turn) => {
          if (turn.kind !== 'user')
            return (
              <AgentTurn blocks={turn.blocks} key={turn.index} live={running && turn === last} />
            )
          if (turn.index === draftAt)
            return <SpokenDraft draft={draft.text} key={turn.index} text={turn.item.text} />
          return <UserTurn item={turn.item} key={turn.index} />
        }),
        draft.text && draftAt === items.length && (
          <SpokenDraft draft={draft.text} key={items.length} text="" />
        ),
      ]}
      {running && last?.kind !== 'agent' && (
        <Message>
          <MessageContent>
            <Trace>
              <TraceLine status="running">
                <TraceIcon>
                  <Spinner />
                </TraceIcon>
                <TraceTitle>Thinking</TraceTitle>
              </TraceLine>
            </Trace>
          </MessageContent>
        </Message>
      )}
    </Scroller>
  )
}

type UserItem = Extract<Item, { kind: 'user' }>
type Block =
  | { kind: 'steps'; tools: Tool[] }
  | { item: Exclude<Item, Tool | UserItem>; kind: 'item' }
type Turn =
  | { index: number; item: UserItem; kind: 'user' }
  | { blocks: Block[]; index: number; kind: 'agent' }

/**
 * The person's turns, and between them one agent turn whose consecutive tool calls form one block
 * of steps.
 */
function group(items: readonly Item[]) {
  const turns: Turn[] = []
  items.forEach((item, index) => {
    if (item.kind === 'user') return void turns.push({ index, item, kind: 'user' })
    let turn = turns.at(-1)
    if (turn?.kind !== 'agent') turns.push((turn = { blocks: [], index, kind: 'agent' }))
    const blocks = turn.blocks
    const tail = blocks.at(-1)
    if (item.kind !== 'tool') return void blocks.push({ item, kind: 'item' })
    if (tail?.kind === 'steps') tail.tools.push(item)
    else blocks.push({ kind: 'steps', tools: [item] })
  })
  return turns
}

/**
 * A column that scrolls and follows new items while the reader is at the bottom. Scrolling up
 * stops following, and scrolling back down resumes it, so a streamed reply never pulls the view.
 */
function Scroller(props: { children: ReactNode; deps: unknown }) {
  const ref = useRef<HTMLDivElement>(null)
  const following = useRef(true)
  useLayoutEffect(() => {
    const element = ref.current
    if (element && following.current) element.scrollTop = element.scrollHeight
  }, [props.deps])
  return (
    <div
      onScroll={(event) => {
        const element = event.currentTarget
        following.current = element.scrollHeight - element.scrollTop - element.clientHeight < 48
      }}
      ref={ref}
      {...styles.scroller()}
    >
      <div {...styles.column()}>{props.children}</div>
    </div>
  )
}

function UserTurn(props: { item: UserItem }) {
  const { names, text } = useMemo(() => parseFiles(props.item.text), [props.item.text])
  return (
    <Message align="end">
      <MessageContent align="end">
        {names.length > 0 && (
          <div {...styles.files()}>
            {names.map((name, index) => (
              <span key={index} {...styles.file()}>
                <Icon name="file.text" size={14} />
                {name}
              </span>
            ))}
          </div>
        )}
        {text && <Bubble>{text}</Bubble>}
      </MessageContent>
    </Message>
  )
}

function AgentTurn(props: { blocks: readonly Block[]; live: boolean }) {
  return (
    <Message>
      <MessageContent gap="loose">
        {props.blocks.map((block, index) => {
          const last = index === props.blocks.length - 1
          if (block.kind === 'steps')
            return <Steps key={index} live={props.live && last} tools={block.tools} />
          const item = block.item
          if (item.kind === 'assistant')
            return <Markdown key={index} streaming={props.live && item.open} text={item.text} />
          return <ItemLine item={item} key={index} />
        })}
      </MessageContent>
    </Message>
  )
}

/**
 * A lone line for what is not a tool call or a reply: notices, voice lines, and other agents'
 * messages.
 */
function ItemLine(props: { item: Exclude<Item, Tool | UserItem | { kind: 'assistant' }> }) {
  const item = props.item
  if (item.kind === 'voice') return <Markdown text={item.text} />
  if (item.kind === 'message')
    return (
      <Trace>
        <TraceCollapsible defaultOpen>
          <TraceCollapsibleTrigger>
            <TraceLine>
              <TraceIcon>
                <Icon name="message.square" size={16} />
              </TraceIcon>
              <TraceTitle>
                Message from {item.from === undefined ? 'an agent' : `agent ${item.from}`}
              </TraceTitle>
            </TraceLine>
          </TraceCollapsibleTrigger>
          <TraceCollapsibleContent>{item.text}</TraceCollapsibleContent>
        </TraceCollapsible>
      </Trace>
    )
  const [icon, text, error]: [IconName, string, boolean] =
    item.kind === 'child'
      ? [
          'bot',
          `Result from agent${item.agents.length > 1 ? 's' : ''} ${item.agents.join(', ')}`,
          false,
        ]
      : [item.error ? 'circle.alert' : 'circle.check', item.text, !!item.error]
  return (
    <Trace>
      <TraceLine status={error ? 'error' : undefined}>
        <TraceIcon>
          <Icon name={icon} size={16} />
        </TraceIcon>
        <TraceTitle>{text}</TraceTitle>
      </TraceLine>
    </Trace>
  )
}

/**
 * A run of tool calls. Two or more fold into a Chain of Thought: one line that names the step
 * running now and expands into one row per call.
 */
function Steps(props: { live: boolean; tools: readonly Tool[] }) {
  const rows = props.tools.map((tool, index) => <ToolRow key={index} tool={tool} />)
  if (props.tools.length === 1) return <Trace>{rows}</Trace>
  // While the turn runs, the line follows the work: the running step, or between steps the last
  // one, until the reply ends.
  const headline = (() => {
    if (!props.live) return undefined
    const running = props.tools.findLast((tool) => tool.status === 'running')
    if (running) return phrase(running).text[0]
    const last = props.tools.at(-1)!
    return phrase(last).text[failedStatus(last.status) ? 2 : 1]
  })()
  const failed = props.tools.filter((tool) => failedStatus(tool.status)).length
  return (
    <Trace>
      <ChainOfThought failed={failed} headline={headline} rows={rows} steps={props.tools.length} />
    </Trace>
  )
}

/** While the turn runs, the summary line names the latest step, and it opens to every step. */
function ChainOfThought(props: {
  failed: number
  headline: string | undefined
  rows: ReactNode
  steps: number
}) {
  const running = props.headline !== undefined
  const status = (() => {
    if (running) return 'running'
    return props.failed > 0 ? 'error' : undefined
  })()
  return (
    <TraceCollapsible>
      <TraceCollapsibleTrigger>
        <TraceLine status={status}>
          <TraceIcon>
            {running ? (
              <Spinner />
            ) : (
              <Icon name={props.failed ? 'circle.alert' : 'circle.check'} size={16} />
            )}
          </TraceIcon>
          <TraceTitle>
            {running
              ? props.headline
              : `Worked in ${props.steps} steps${props.failed ? `, ${props.failed} failed` : ''}`}
          </TraceTitle>
        </TraceLine>
      </TraceCollapsibleTrigger>
      <TraceCollapsibleContent keepMounted>
        <Trace>{props.rows}</Trace>
      </TraceCollapsibleContent>
    </TraceCollapsible>
  )
}

const failedStatus = (status: string) => status !== 'completed' && status !== 'running'

/** How a row names a call in each tense, and its icon, by tool. */
function phrase(tool: Tool): { icon: IconName; text: [string, string, string] } {
  const what = tool.summary
  if (tool.cell) {
    const steps = cellSteps(tool.cell.code)
    if (steps.length === 0)
      return { icon: 'braces', text: ['Running code', 'Ran code', 'Failed to run code'] }
    const done = sentence(steps.map((step) => step[1]))
    return {
      icon: 'braces',
      text: [
        sentence(steps.map((step) => step[0])),
        done,
        `Failed: ${done.replace(/^./, (c) => c.toLowerCase())}`,
      ],
    }
  }
  const name = tool.name
  const by: Record<string, { icon: IconName; text: [string, string, string] }> = {
    Bash: { icon: 'terminal', text: ['Running', 'Ran', 'Failed to run'] },
    Edit: { icon: 'pencil', text: ['Editing', 'Edited', 'Failed to edit'] },
    Glob: { icon: 'search', text: ['Finding', 'Found', 'Failed to find'] },
    Grep: { icon: 'search', text: ['Searching for', 'Searched for', 'Failed to search for'] },
    Read: { icon: 'file.text', text: ['Reading', 'Read', 'Failed to read'] },
    Write: { icon: 'pencil', text: ['Writing', 'Wrote', 'Failed to write'] },
    apply_patch: { icon: 'pencil', text: ['Patching', 'Patched', 'Failed to patch'] },
    exec_command: { icon: 'terminal', text: ['Running', 'Ran', 'Failed to run'] },
    send_agent_message: {
      icon: 'message.square',
      text: ['Messaging', 'Messaged', 'Failed to message'],
    },
    spawn_agent: {
      icon: 'bot',
      text: ['Starting', 'Started', 'Failed to start'],
    },
    submit_result: { icon: 'circle.check', text: ['Submitting', 'Submitted', 'Failed to submit'] },
  }
  const found = by[name]
  if (found)
    return {
      icon: found.icon,
      text: found.text.map((verb) => `${verb} ${what}`.trim()) as [string, string, string],
    }
  return {
    icon: 'terminal',
    text: [
      `Calling ${name} ${what}`,
      `Called ${name} ${what}`,
      `Failed to call ${name} ${what}`,
    ].map((line) => line.trim()) as [string, string, string],
  }
}

/** One call as a Trace row, as Chat's ToolRow draws one: it opens to the input and output. */
function ToolRow(props: { tool: Tool }) {
  const tool = props.tool
  const running = tool.status === 'running'
  const failed = failedStatus(tool.status)
  const { icon, text } = phrase(tool)
  const shell = tool.name === 'Bash' || tool.name === 'exec_command'
  const status = (() => {
    if (running) return 'running'
    return failed ? 'error' : undefined
  })()
  const waiting = tool.cell?.delegates.findLast((line) => line.endedAt === undefined)
  const title = (() => {
    if (running && waiting && !waiting.interrupted)
      return `Waiting on the ${waiting.target}: ${waiting.argv.join(' ')}`
    if (running) return text[0]
    return failed ? text[2] : text[1]
  })()
  const outputTitle = (() => {
    if (tool.cell) return tool.cell.meta || 'Output'
    return shell ? undefined : 'Output'
  })()
  return (
    <TraceCollapsible>
      <TraceCollapsibleTrigger>
        <TraceLine status={status}>
          <TraceIcon>
            <Icon name={icon} size={16} />
          </TraceIcon>
          <TraceTitle>{title}</TraceTitle>
        </TraceLine>
      </TraceCollapsibleTrigger>
      <TraceCollapsibleContent>
        <div {...styles.blocks()}>
          {tool.cell ? (
            <>
              <CodeBlock title="Code">{tool.cell.code.trimEnd()}</CodeBlock>
              {tool.cell.delegates.length > 0 && (
                <CodeBlock title={`Delegated (${tool.cell.delegates.length})`}>
                  {tool.cell.delegates.map(delegateLine).join('\n')}
                </CodeBlock>
              )}
            </>
          ) : (
            !shell && <CodeBlock title="Input">{pretty(tool.input)}</CodeBlock>
          )}
          {tool.result !== undefined && (
            <CodeBlock title={outputTitle} variant={failed ? 'destructive' : 'default'}>
              {(tool.cell ? tool.cell.output : pretty(tool.result)).trimEnd() || '(no output)'}
            </CodeBlock>
          )}
        </div>
      </TraceCollapsibleContent>
    </TraceCollapsible>
  )
}

/** One delegated command as a line: where it ran, the command, and how its reply came back. */
function delegateLine(line: Delegated) {
  const command = `${line.target} $ ${line.argv.join(' ')}`
  if (line.interrupted) return `${command}  -> no reply, outcome unknown`
  if (line.endedAt === undefined) return `${command}  ... running`
  const took = `${line.endedAt - line.startedAt} ms`
  if (line.error !== undefined) return `${command}  -> failed after ${took}: ${line.error}`
  const files = line.changed?.length ?? 0
  // The sandbox lands the files after the reply, all or none, and the cell's output names a conflict.
  return `${command}  -> replied exit ${line.exit}, ${files} changed file${files === 1 ? '' : 's'}, ${took}`
}
