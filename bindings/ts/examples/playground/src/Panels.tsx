/**
 * The two side panels, built from shadcn's Sidebar parts: sessions on the left as a menu of plain
 * titles with Claude and ChatGPT sign-in buttons under them, and the agent tree on the right.
 * @module
 */
import { useState } from 'react'
import { api, type Info, type Run } from './api.ts'
import { Button, Input, Spinner } from './elements.tsx'
import { Brand, Icon } from './Icon.tsx'
import * as styles from './Panels.styles.ts'

/** Renders the sessions panel: the list of sessions and the sign-in buttons. */
export function Sessions(props: {
  current: string | undefined
  info: Info
  onInfo: (info: Info) => void
  onNew: () => void
  onSelect: (id: string) => void
  runs: readonly Run[]
}) {
  return (
    <nav aria-label="Sessions" {...styles.panel()}>
      <div {...styles.group()}>
        <div {...styles.groupLabel()}>Sessions</div>
        <button
          aria-label="New session"
          onClick={props.onNew}
          type="button"
          {...styles.groupAction()}
        >
          <Icon name="plus" size={16} />
        </button>
        <div {...styles.menu()}>
          {props.runs.map((run) => (
            <button
              aria-current={run.id === props.current ? 'page' : undefined}
              data-active={run.id === props.current || undefined}
              key={run.id}
              onClick={() => props.onSelect(run.id)}
              type="button"
              {...styles.menuButton()}
            >
              <span {...styles.menuText()}>{run.title ?? 'New session'}</span>
              {run.status === 'running' && <Spinner size={14} />}
            </button>
          ))}
        </div>
      </div>
      <Accounts info={props.info} onInfo={props.onInfo} />
    </nav>
  )
}

const accounts = [
  { issuer: 'claude', label: 'Claude', signedIn: 'claudeLogin' },
  { issuer: 'chatgpt', label: 'ChatGPT', signedIn: 'chatgptLogin' },
] as const

/**
 * Sign-in for the Claude and ChatGPT subscriptions, which `zeptos login` shares. The issuer's page
 * opens in a new tab. Claude then shows a code to paste here. ChatGPT sends the browser to a
 * localhost address, which finishes on its own when the server runs on this machine, and otherwise
 * is pasted.
 */
function Accounts(props: { info: Info; onInfo: (info: Info) => void }) {
  const [pending, setPending] = useState<'chatgpt' | 'claude'>()
  const [text, setText] = useState('')
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)

  async function start(issuer: 'chatgpt' | 'claude') {
    setError('')
    setText('')
    const tab = window.open('', '_blank')
    try {
      const started = await api<{ url: string }>(`/api/login/${issuer}`, { method: 'POST' })
      if (tab) tab.location.href = started.url
      else window.open(started.url, '_blank')
      setPending(issuer)
      // A ChatGPT sign-in whose redirect reaches the server finishes without a paste.
      if (issuer === 'chatgpt') void poll()
    } catch (caught) {
      tab?.close()
      setError((caught as Error).message)
    }
  }

  async function poll() {
    for (let tries = 0; tries < 150; tries++) {
      await new Promise((resolve) => setTimeout(resolve, 2000))
      const info = await api<Info>('/api/info')
      if (info.credentials.chatgptLogin) {
        props.onInfo(info)
        setPending(undefined)
        return
      }
    }
  }

  async function finish() {
    if (!pending) return
    setBusy(true)
    setError('')
    try {
      props.onInfo(
        await api<Info>(`/api/login/${pending}/finish`, {
          body: { text: text.trim() },
          method: 'POST',
        }),
      )
      setPending(undefined)
    } catch (caught) {
      setError((caught as Error).message)
    } finally {
      setBusy(false)
    }
  }

  async function signOut(issuer: 'chatgpt' | 'claude') {
    props.onInfo(await api<Info>(`/api/login/${issuer}/out`, { method: 'POST' }))
  }

  return (
    <div {...styles.footer()}>
      {accounts.some((account) => !props.info.credentials[account.signedIn]) && (
        <div {...styles.groupLabel()}>Sign in to</div>
      )}
      <div {...styles.accounts()}>
        {accounts.map((account) => {
          const signedIn = props.info.credentials[account.signedIn]
          return (
            <Button
              aria-label={
                signedIn ? `Sign out of ${account.label}` : `Sign in with ${account.label}`
              }
              key={account.issuer}
              onClick={() => {
                if (!signedIn) return void start(account.issuer)
                void signOut(account.issuer)
              }}
              title={signedIn ? `Signed in. Click to sign out.` : `Sign in with ${account.label}`}
              variant="outline"
            >
              <Brand name={account.issuer} size={14} />
              {account.label}
              {signedIn && <Icon name="check" size={14} />}
            </Button>
          )
        })}
      </div>
      {pending && (
        <form
          onSubmit={(event) => {
            event.preventDefault()
            void finish()
          }}
          {...styles.paste()}
        >
          <span {...styles.hint()}>
            {pending === 'claude'
              ? 'Paste the code Claude shows after you authorize.'
              : 'If the tab ends on a localhost page that does not load, paste its address.'}
          </span>
          <Input
            aria-label="Sign-in code"
            autoFocus
            onChange={(event) => setText(event.target.value)}
            placeholder={
              pending === 'claude' ? 'code#state' : 'http://localhost:1455/auth/callback?…'
            }
            value={text}
          />
          <div {...styles.pasteActions()}>
            <Button onClick={() => setPending(undefined)} size="xs" variant="ghost">
              Cancel
            </Button>
            <Button disabled={!text.trim() || busy} size="xs" type="submit" variant="default">
              {busy ? 'Signing in' : 'Sign in'}
            </Button>
          </div>
        </form>
      )}
      {error && <span {...styles.error()}>{error}</span>}
    </div>
  )
}

type BranchProps = {
  current: string | undefined
  onSelect: (id: string) => void
  run: Run
  runs: readonly Run[]
}

/** Keep the same branch and selection when a background agent moves to the foreground. */
function Branch(props: BranchProps) {
  const run = props.run
  const kids = props.runs.filter((entry) => entry.parent === run.id).toReversed()
  const selected = props.current === run.id
  return (
    <div {...styles.branch()}>
      <button
        aria-current={selected ? 'true' : undefined}
        data-active={selected || undefined}
        onClick={() => props.onSelect(run.id)}
        type="button"
        {...(props.runs.some((entry) => entry.id === run.parent && !entry.parent)
          ? styles.menuButton()
          : styles.subButton())}
      >
        <span {...styles.menuText()}>{run.title ?? 'New agent'}</span>
        {run.status === 'running' && <Spinner size={14} />}
        {run.node?.background && !run.node.closed && <span {...styles.status()}>background</span>}
        {run.status === 'closed' && <span {...styles.status()}>closed</span>}
      </button>
      {kids.length > 0 && (
        <div {...styles.sub()}>
          {kids.map((kid) => (
            <Branch {...props} key={kid.id} run={kid} />
          ))}
        </div>
      )}
    </div>
  )
}

/** The selected root's agents in parent order. */
export function Agents(props: {
  current: string | undefined
  onSelect: (id: string) => void
  root: Run
  runs: readonly Run[]
}) {
  const [showAll, setShowAll] = useState(false)
  const background = new Map<string, string>()
  for (const run of props.runs) {
    if (run.node?.root === props.root.id && run.node.background && run.parent)
      background.set(run.id, run.parent)
  }
  // Keep foreground descendants visible under their nearest visible ancestor.
  const runs =
    showAll || !background.size
      ? props.runs
      : props.runs
          .filter((run) => !background.has(run.id))
          .map((run) => {
            let parent = run.parent
            for (let i = 0; parent && i < background.size; i++) {
              const next = background.get(parent)
              if (!next) break
              parent = next
            }
            return parent === run.parent ? run : { ...run, parent }
          })
  // The runs come newest first, and agents read in the order they started.
  const top = runs.filter((run) => run.parent === props.root.id).toReversed()
  return (
    <aside aria-label="Agents" {...styles.panel()}>
      <div {...styles.group()}>
        <div {...styles.groupLabel()}>
          Agents
          {background.size > 0 && (
            <button
              aria-expanded={showAll}
              onClick={() => setShowAll(!showAll)}
              type="button"
              {...styles.visibility()}
            >
              {showAll ? 'Hide background' : 'Show all'}
            </button>
          )}
        </div>
        <div {...styles.menu()}>
          {top.map((run) => (
            <Branch
              current={props.current}
              key={run.id}
              onSelect={props.onSelect}
              run={run}
              runs={runs}
            />
          ))}
        </div>
      </div>
    </aside>
  )
}
