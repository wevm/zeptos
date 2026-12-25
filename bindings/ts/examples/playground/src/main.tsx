/**
 * The zeptos playground's page: sessions on the left, the conversation and composer in the
 * middle, and the agent tree on the right. Below 1024 px the side panels slide over the chat from
 * buttons in its header. Everything reads the server's event stream.
 * @module
 */
import { StrictMode, useCallback, useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { api, useStream, type Info, type Message, type Run } from './api.ts'
import * as styles from './App.styles.ts'
import { Chat } from './Chat.tsx'
import { Composer } from './Composer.tsx'
import { Button } from './elements.tsx'
import { Icon } from './Icon.tsx'
import { Agents, Sessions } from './Panels.tsx'
import { heardEvent, heardKey } from './Voice.tsx'

function App() {
  const [info, setInfo] = useState<Info>()
  const [runs, setRuns] = useState<readonly Run[]>([])
  const [current, setCurrent] = useState<string>()
  const [changing, setChanging] = useState(false)
  const [error, setError] = useState('')
  const [messages, setMessages] = useState<readonly Message[]>([])
  const [drawer, setDrawer] = useState<'agents' | 'sessions'>()
  const [composer, setComposer] = useState('new')
  const selected = useRef<string>(undefined)
  const heard = useRef(new Set<string>())
  // Prompts the page drew before the server's copy came back, as `run text`.
  const sent = useRef(new Set<string>())
  // Every session's lines, loaded once and kept current from the stream, so a click shows a
  // session at once and its fetch only catches up.
  const cache = useRef(new Map<string, readonly Message[]>())

  const fetchRun = useCallback(async (id: string) => {
    const run = await api<{ messages: readonly Message[] }>(`/api/runs/${id}`)
    cache.current.set(id, run.messages)
    return run.messages
  }, [])

  const loadRuns = useCallback(() => api<readonly Run[]>('/api/runs').then(setRuns), [])
  /** Opens a session, or the new-session page. `created` keeps the composer that started it. */
  const select = useCallback(
    async (id: string | undefined, created = false) => {
      if (selected.current !== id) {
        setMessages((id && cache.current.get(id)) || [])
      }
      selected.current = id
      setError('')
      setCurrent(id)
      setDrawer(undefined)
      if (!created) setComposer(id ?? 'new')
      const [, messages] = await Promise.all([loadRuns(), id ? fetchRun(id) : undefined])
      if (id && messages && selected.current === id) setMessages(messages)
    },
    [fetchRun, loadRuns],
  )

  useEffect(() => {
    void api<Info>('/api/info').then(setInfo)
    // The listed sessions load in the background, newest first, so opening one waits on nothing.
    void api<readonly Run[]>('/api/runs').then(async (list) => {
      setRuns(list)
      for (const run of list.filter((entry) => !entry.parent).slice(0, 20))
        if (!cache.current.has(run.id)) await fetchRun(run.id).catch(() => undefined)
    })
  }, [fetchRun])

  // A transcript line the Voice button heard is drawn at once, a round trip before the server's
  // copy.
  useEffect(() => {
    function onHeard(event: Event) {
      const message = (event as CustomEvent<Parameters<typeof heardKey>[0]>).detail
      if (message.run !== selected.current) return
      heard.current.add(heardKey(message))
      const kept = cache.current.get(message.run)
      if (kept) cache.current.set(message.run, [...kept, message])
      setMessages((old) => [...old, message])
    }
    window.addEventListener(heardEvent, onHeard)
    return () => window.removeEventListener(heardEvent, onHeard)
  }, [])

  /**
   * Draws a prompt and the running state at once, a round trip before the server's copy, and
   * returns what takes them back when the send fails.
   */
  const sendLocally = useCallback(
    (id: string, text: string) => {
      const message: Message = { at: Date.now(), kind: 'prompt', run: id, steer: true, text }
      const key = `${id} ${text}`
      sent.current.add(key)
      const kept = cache.current.get(id)
      if (kept) cache.current.set(id, [...kept, message])
      if (selected.current === id) setMessages((old) => [...old, message])
      setRuns((old) => old.map((run) => (run.id === id ? { ...run, status: 'running' } : run)))
      return () => {
        sent.current.delete(key)
        const without = (list: readonly Message[]) => list.filter((entry) => entry !== message)
        if (kept) cache.current.set(id, without(cache.current.get(id) ?? []))
        setMessages(without)
        void loadRuns()
      }
    },
    [loadRuns],
  )

  // ⌘1 to ⌘9 open the sessions in the list's order.
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (!(event.metaKey || event.ctrlKey) || !/^[1-9]$/.test(event.key)) return
      const run = runs.filter((entry) => !entry.parent)[Number(event.key) - 1]
      if (!run) return
      event.preventDefault()
      void select(run.id)
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [runs, select])

  useStream(
    (message) => {
      if (
        message.kind === 'status' ||
        (message.kind === 'prompt' && !runs.some((run) => run.title))
      )
        void loadRuns()
      if (message.kind === 'status')
        setRuns((old) =>
          old.map((run) => (run.id === message.run ? { ...run, status: message.status } : run)),
        )
      if (message.kind === 'prompt' && sent.current.delete(`${message.run} ${message.text}`)) return
      if (
        message.kind === 'voice' &&
        message.voice.type === 'transcript' &&
        heard.current.delete(heardKey({ ...message, voice: message.voice }))
      )
        return
      if (!('run' in message)) return
      const kept = cache.current.get(message.run)
      if (kept) cache.current.set(message.run, [...kept, message])
      if (message.run === selected.current) setMessages((old) => [...old, message])
    },
    // A reconnect may have missed lines, so the selected session reloads.
    () => void select(selected.current),
  )

  if (!info) return <div {...styles.loading()}>Loading</div>
  const run = runs.find((entry) => entry.id === current)
  const parent = runs.find((entry) => entry.id === run?.parent)
  // The session at the top of the foreground agents' chain, which the left column lists.
  const root = (() => {
    let top = run
    for (let step = 0; step < runs.length && top?.parent; step++) {
      const up = runs.find((entry) => entry.id === top!.parent)
      if (!up) break
      top = up
    }
    return top
  })()
  async function changeAgent(action: 'children' | 'retain') {
    if (!run || changing) return
    setChanging(true)
    setError('')
    try {
      const target = await api<Run>(`/api/runs/${run.id}/${action}`, {
        body: { requestId: crypto.randomUUID() },
        method: 'POST',
      })
      if (selected.current === run.id) await select(target.id)
    } catch (cause) {
      if (selected.current === run.id) setError((cause as Error).message)
    } finally {
      setChanging(false)
    }
  }

  const inspect = run?.node?.background || run?.node?.closed
  const agents = !!root && runs.some((entry) => entry.parent === root.id)
  const title = run?.title ?? (parent ? 'New agent' : 'New session')
  return (
    <div {...styles.app({ agents })}>
      <div {...styles.left({ open: drawer === 'sessions' })}>
        <Sessions
          current={root?.id}
          info={info}
          onInfo={setInfo}
          onNew={() => void select(undefined)}
          onSelect={(id) => void select(id)}
          runs={runs.filter((entry) => !entry.parent)}
        />
      </div>
      <main {...styles.main()}>
        <header {...styles.header({ bare: !run })}>
          <button
            aria-label="Sessions"
            onClick={() => setDrawer('sessions')}
            type="button"
            {...styles.headerButton({ narrow: true })}
          >
            <Icon name="menu" size={18} />
          </button>
          {parent && (
            <button onClick={() => void select(parent.id)} type="button" {...styles.crumb()}>
              {parent.title ?? 'Session'}
              <Icon name="chevron.right" size={12} />
            </button>
          )}
          <h1 {...styles.title()}>{title}</h1>
          {run && run.depth > 0 && !inspect && (
            <Button
              disabled={changing}
              onClick={() => void changeAgent('children')}
              size="xs"
              variant="ghost"
            >
              <Icon name="plus" size={14} /> New agent
            </Button>
          )}
          {agents && (
            <button
              aria-label="Agents"
              onClick={() => setDrawer('agents')}
              type="button"
              {...styles.headerButton({ narrow: true })}
            >
              <Icon name="users" size={18} />
            </button>
          )}
        </header>
        <Chat messages={messages} run={run} />
        {error && (
          <div role="alert" {...styles.inspector()}>
            {error}
          </div>
        )}
        {inspect ? (
          <div {...styles.inspector()}>
            {run?.node?.closed ? (
              'This agent is closed.'
            ) : (
              <>
                <span>Background agent · Read only</span>
                <Button
                  disabled={changing}
                  onClick={() => void changeAgent('retain')}
                  variant="default"
                >
                  Bring to foreground
                </Button>
              </>
            )}
          </div>
        ) : (
          <Composer
            info={info}
            key={composer}
            onCreate={(created) => select(created.id, true)}
            onSend={sendLocally}
            run={run}
          />
        )}
      </main>
      {root && agents && (
        <div {...styles.right({ open: drawer === 'agents' })}>
          <Agents
            key={root.id}
            current={current}
            onSelect={(id) => void select(id)}
            root={root}
            runs={runs}
          />
        </div>
      )}
      {drawer && (
        <button
          aria-label="Close"
          onClick={() => setDrawer(undefined)}
          type="button"
          {...styles.scrim()}
        />
      )}
    </div>
  )
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
