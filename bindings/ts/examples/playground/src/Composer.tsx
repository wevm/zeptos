/**
 * The composer, AI Elements' Prompt Input: an Input Group with the attached files on top, the text
 * field, and a row under it with attach, the model menu, voice, and send. Every Claude and GPT
 * session runs Code Mode. A new GPT session also takes its hand from the model menu, and the menu
 * also picks the voice's vendor. A running
 * session changes only its model, and a message sent while it runs steers into the running request.
 * @module
 */
import { useRef, useState } from 'react'
import {
  api,
  choiceKey,
  choices,
  harnessOf,
  modelName,
  type Config,
  type HandTarget,
  type Info,
  type Run,
  type Vendor,
} from './api.ts'
import { withFiles, type File } from './Chat.tsx'
import * as styles from './Composer.styles.ts'
import {
  Button,
  DropdownMenu,
  DropdownMenuItem,
  DropdownMenuSeparator,
  Input,
  InputGroup,
  InputGroupAddon,
  InputGroupTextarea,
} from './elements.tsx'
import { Icon } from './Icon.tsx'
import { VoiceButton } from './Voice.tsx'

/** The first model this machine can run, Claude first. */
function firstReady(info: Info) {
  const all = choices(info)
  return (all.find((choice) => choice.ready) ?? all[0])!.config
}

const hands = { local: 'Local hand', none: 'No hand', remote: 'Remote hand' } as const

const vendors = { gemini: 'Gemini Live voice', 'gpt-live': 'GPT-Live voice' } as const

/** Whether the server holds the key of each voice vendor. */
function vendorsReady(info: Info): Record<Vendor, boolean> {
  return { gemini: info.credentials.gemini, 'gpt-live': info.credentials.openai }
}

/** Renders the composer: the prompt box, its attachments, and the model and hand menus. */
export function Composer(props: {
  info: Info
  onCreate: (run: Run) => Promise<void>
  /** Draws the prompt at once, and returns what takes it back when the send fails. */
  onSend: (run: string, prompt: string) => () => void
  run: Run | undefined
}) {
  const run = props.run
  const [text, setText] = useState('')
  const [files, setFiles] = useState<readonly File[]>([])
  const [error, setError] = useState('')
  const [picked, setPicked] = useState<Config>(() => firstReady(props.info))
  const [hand, setHand] = useState<HandTarget>({ kind: 'local' })
  const ready = vendorsReady(props.info)
  // GPT-Live first, as before Gemini was a choice, unless only Gemini's key is there.
  const [vendor, setVendor] = useState<Vendor>(() =>
    !ready['gpt-live'] && ready.gemini ? 'gemini' : 'gpt-live',
  )
  const form = useRef<HTMLFormElement>(null)
  const picker = useRef<HTMLInputElement>(null)
  const all = choices(props.info)
  const config = run?.config ?? picked
  // A session keeps its provider, so its menu offers only that provider's models.
  const offered = run ? all.filter((choice) => choice.config.provider === run.config.provider) : all
  const groups = [...new Set(offered.map((choice) => choice.group))]
  const running = run?.status === 'running'
  const stop = running && !text.trim() && files.length === 0
  // A hand runs a codex session's tools, so only a new GPT session picks one.
  const pickHand = !run && harnessOf(config) === 'codex'

  /** Starts a session on the picked model and selects it. */
  async function create() {
    const created = await api<Run>('/api/runs', { body: { ...picked, hand }, method: 'POST' })
    await props.onCreate(created)
    return created
  }

  async function send() {
    setError('')
    try {
      if (stop) return void (await api(`/api/runs/${run.id}/cancel`, { method: 'POST' }))
      const typed = text.trim()
      if (!typed && files.length === 0) return
      const target = run ?? (await create())
      if (!target) return
      const prompt = withFiles(typed, files)
      setText('')
      setFiles([])
      // Child input appears once the SDK accepts it, including after a restart.
      const undo = target.node ? undefined : props.onSend(target.id, prompt)
      await api(`/api/runs/${target.id}/send`, { body: { prompt }, method: 'POST' }).catch(
        (caught: Error) => {
          undo?.()
          setText(typed)
          setFiles(files)
          throw caught
        },
      )
    } catch (caught) {
      setError((caught as Error).message)
    }
  }

  async function pick(next: Config) {
    if (!run) return setPicked(next)
    await api(`/api/runs/${run.id}/model`, { body: { model: next.model }, method: 'POST' }).catch(
      (caught: Error) => setError(caught.message),
    )
  }

  async function attach(list: FileList | null) {
    const read = await Promise.all(
      [...(list ?? [])].map(async (file) => ({ name: file.name, text: await file.text() })),
    )
    setFiles((old) => [...old, ...read])
  }

  const placeholder = running ? 'Steer the running request' : 'Ask the agent...'
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault()
        void send()
      }}
      ref={form}
      {...styles.wrap()}
    >
      {error && <div {...styles.error()}>{error}</div>}
      {pickHand && hand.kind === 'remote' && (
        <div {...styles.remote()}>
          <Input
            onChange={(e) => setHand({ ...hand, url: e.target.value })}
            placeholder="ws://host:port"
            value={hand.url}
          />
          <Input
            onChange={(e) => setHand({ ...hand, token: e.target.value })}
            placeholder="Token"
            type="password"
            value={hand.token}
          />
        </div>
      )}
      <input
        multiple
        onChange={(e) => {
          void attach(e.target.files)
          e.target.value = ''
        }}
        ref={picker}
        tabIndex={-1}
        type="file"
        {...styles.hidden()}
      />
      <InputGroup
        onDragOver={(e) => e.preventDefault()}
        onDrop={(e) => {
          e.preventDefault()
          void attach(e.dataTransfer.files)
        }}
      >
        {files.length > 0 && (
          <InputGroupAddon align="block-start">
            {files.map((file, index) => (
              <span key={index} {...styles.file()}>
                <Icon name="file.text" size={14} />
                <span {...styles.fileName()}>{file.name}</span>
                <button
                  aria-label={`Remove ${file.name}`}
                  onClick={() => setFiles(files.filter((_, at) => at !== index))}
                  type="button"
                  {...styles.fileRemove()}
                >
                  <Icon name="x" size={12} />
                </button>
              </span>
            ))}
          </InputGroupAddon>
        )}
        <InputGroupTextarea
          aria-label="Message"
          onChange={(e) => setText(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) {
              e.preventDefault()
              form.current?.requestSubmit()
            }
          }}
          placeholder={placeholder}
          rows={1}
          value={text}
        />
        <InputGroupAddon align="block-end">
          <Button
            aria-label="Attach files"
            onClick={() => picker.current?.click()}
            size="icon-sm"
            variant="outline"
          >
            <Icon name="paperclip" size={16} />
          </Button>
          <span {...styles.spacer()} />
          {run?.node ? (
            <span {...styles.muted()}>{modelName(config.model)}</span>
          ) : (
            <>
              <DropdownMenu
                align="end"
                trigger={(trigger) => (
                  <Button
                    {...trigger}
                    aria-label={`Model: ${modelName(config.model)}`}
                    variant="outline"
                  >
                    <span {...styles.model()}>{modelName(config.model)}</span>
                    {pickHand && <span {...styles.muted()}>{hands[hand.kind]}</span>}
                    <Icon name="chevron.down" size={14} />
                  </Button>
                )}
              >
                {groups.map((group, index) => (
                  <div key={group}>
                    {index > 0 && <DropdownMenuSeparator />}
                    {offered
                      .filter((choice) => choice.group === group)
                      .map((choice) => (
                        <DropdownMenuItem
                          checked={choiceKey(choice.config) === choiceKey(config)}
                          disabled={!choice.ready}
                          key={choiceKey(choice.config)}
                          onSelect={() => void pick(choice.config)}
                          shortcut={choice.ready ? undefined : 'Sign in'}
                        >
                          {choice.label}
                        </DropdownMenuItem>
                      ))}
                  </div>
                ))}
                {pickHand && (
                  <>
                    <DropdownMenuSeparator />
                    {(['local', 'remote', 'none'] as const).map((kind) => (
                      <DropdownMenuItem
                        checked={hand.kind === kind}
                        key={kind}
                        onSelect={() =>
                          setHand(kind === 'remote' ? { kind, token: '', url: '' } : { kind })
                        }
                      >
                        {hands[kind]}
                      </DropdownMenuItem>
                    ))}
                  </>
                )}
                <DropdownMenuSeparator />
                {(['gpt-live', 'gemini'] as const).map((kind) => (
                  <DropdownMenuItem
                    checked={vendor === kind}
                    key={kind}
                    onSelect={() => setVendor(kind)}
                    shortcut={ready[kind] ? undefined : 'No key'}
                  >
                    {vendors[kind]}
                  </DropdownMenuItem>
                ))}
              </DropdownMenu>
              <VoiceButton create={create} ready={ready[vendor]} run={run} vendor={vendor} />
            </>
          )}
          <Button
            aria-label={stop ? 'Stop' : 'Send'}
            disabled={!stop && !text.trim() && files.length === 0}
            size="icon-sm"
            type="submit"
            variant="default"
          >
            <Icon name={stop ? 'stop.fill' : 'arrow.up'} size={16} />
          </Button>
        </InputGroupAddon>
      </InputGroup>
    </form>
  )
}
