/**
 * The bridge to `zeptos-workspace.wasm`, which holds the Read, Write, Edit, Bash, and
 * TaskStop semantics, its codex catalog (`exec_command` and `apply_patch`), and its generic
 * catalog (`src/workspace/`). This module performs the filesystem primitives the wasm
 * imports with Node's synchronous `fs` calls, and runs the Bash commands the wasm plans. The ABI
 * is documented at the top of `src/workspace/wasm.zig`.
 *
 * Background Bash follows the native host (`src/host/workspace.zig`), which merges notices into the
 * turn. A `run_in_background` command, or a foreground one that reaches its timeout and does not
 * start with `sleep`, keeps running after its call. Its end, or a stall at an interactive prompt,
 * queues a notice for its session, which `notices` hands to the engine. `idle` resolves when one is
 * queued or nothing of the session runs, and `reap` stops what still runs when a request ends.
 *
 * Differences from the native host, each where it is made: a limit or stall is a timer, where
 * the native pump wakes on its 5 s read deadline. The stall watch polls every 5 s, so a stall
 * notice comes up to 5 s after the quiet reaches 45 s, where the native pump
 * wakes at once. One workspace serves every session of the plugin, so notices, `idle`, and
 * `reap` take a session id, and a TaskStop can name a task of another session of the plugin. A
 * codex or generic command that cannot start reads `failed to spawn bash: ` and Node's error
 * code, such as `ENOENT`, where the native host names its Zig error.
 * @module
 */
import type * as ChildProcess from 'node:child_process'
import type * as Fs from 'node:fs'
import type * as Os from 'node:os'
import type * as Path from 'node:path'
import * as Errors from '../Errors.js'
import type * as Plugin from '../Plugin.js'

/** Node built-ins, loaded at call time so the package still imports in a browser. */
type Node = { fs: typeof Fs; launch: Launch; os: typeof Os; path: typeof Path }

/**
 * Starts `bash -c script` in `cwd` in a new process group, with stdin closed, and passes each
 * chunk of stdout, and of stderr when `onStderr` is set, to its callback.
 */
type Launch = (options: {
  cwd: string
  environment: Record<string, string>
  onStderr?: ((chunk: Uint8Array) => void) | undefined
  onStdout: (chunk: Uint8Array) => void
  script: string
}) => Child

/** A started command. */
type Child = {
  /**
   * Settles once bash exited and both pipes closed, with its code or signal, or with the reason it
   * could not start.
   */
  closed: Promise<
    { code: number | null; signal: NodeJS.Signals | null } | { error: NodeJS.ErrnoException }
  >
  /** Settles once bash exits, before its pipes close. Never settles when it could not start. */
  exited: Promise<void>
  /** Undefined when it could not start. */
  pid: number | undefined
}

/** The part of Bun's `Bun.spawn` that {@link Launch} uses. */
type BunSpawn = (
  command: readonly string[],
  options: {
    cwd: string
    detached: true
    env: Record<string, string>
    stderr: 'ignore' | 'pipe'
    stdin: 'pipe'
    stdout: 'pipe'
  },
) => {
  exitCode: number | null
  exited: Promise<number>
  pid: number
  signalCode: NodeJS.Signals | null
  stderr: ReadableStream<Uint8Array>
  /** Bun's `FileSink` for a piped stdin. */
  stdin: { end(): unknown }
  stdout: ReadableStream<Uint8Array>
}

/** A workspace rooted at one directory, with its read state and shell working directory. */
export type Workspace = {
  /** Whether a background task of the session still runs, as the native host's `busy`. */
  busy(sessionId: string): boolean
  /** Ends the workspace and frees its state in the module. */
  close(): void
  /**
   * Runs one call of the `harness`'s catalog: Read, Write, Edit, Bash, or TaskStop for `claude`,
   * `exec_command` or `apply_patch` for `codex`, and the generic tools for `generic`. `input` is
   * the JSON the model sent, `callId` its tool_use id, `sessionId` the session's, which names the
   * directory of Bash task files, and `model` the session's, which sets how a codex command's
   * output is cut. `budget` is a hand call's `output_token_budget`, which cuts a codex command's
   * output and is the room a Read with `allow_large` may use. Without it a codex command takes
   * the model's budget, and a Read has no room. `resumed` says that the session may have read files
   * before the workspace opened, so a Write over a file the workspace never saw needs a Read first.
   */
  run(options: {
    budget?: bigint | undefined
    callId: string
    harness: 'claude' | 'codex' | 'generic'
    input: string
    model: string
    name: string
    resumed?: boolean | undefined
    sessionId: string
    signal: AbortSignal
  }): Promise<{ error: boolean; text: string }>
  /**
   * The notices of the session's background tasks that ended or stalled since the last call, in
   * the order they did, each once. Ending a task appends its exit line to its task file first.
   */
  notices(sessionId: string): readonly string[]
  /**
   * Resolves `true` once a notice is queued for the session, and `false` once none of its
   * background tasks runs or `signal` aborts, as a hold waits.
   */
  idle(options: { sessionId: string; signal: AbortSignal }): Promise<boolean>
  /**
   * Stops every background task of the session that still runs, as happens
   * when a turn ends. Each file ends with the killed line, and no notice follows.
   */
  reap(sessionId: string): void
  /**
   * Reads the rules and skills of the root and of the user's home directory, as `harness` sends
   * them. `HOME` and `CODEX_HOME` name the user's files.
   */
  rules(harness: 'claude' | 'codex' | 'generic'): Plugin.Rules
}

type Exports = {
  memory: WebAssembly.Memory
  zw_allocate(len: number): number
  zw_free(ptr: number, len: number): void
  zw_open(ptr: number, len: number): number
  zw_read_room(handle: number, room: bigint): void
  zw_close(handle: number): void
  zw_run(
    handle: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
    resumed: number,
  ): number
  zw_codex_prepare(
    handle: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
  ): number
  zw_codex_budget(modelPtr: number, modelLen: number): bigint
  zw_delegate_finish(command: number, outputPtr: number, outputLen: number, code: number): number
  zw_delegate_prepare(
    handle: number,
    inputPtr: number,
    inputLen: number,
    tempPtr: number,
    tempLen: number,
    sessionPtr: number,
    sessionLen: number,
    random: bigint,
  ): number
  zw_codex_finish(
    command: number,
    outputPtr: number,
    outputLen: number,
    code: number,
    elapsedNs: bigint,
    chunk: number,
    modelPtr: number,
    modelLen: number,
    budget: bigint,
  ): number
  zw_generic_prepare(
    handle: number,
    namePtr: number,
    nameLen: number,
    inputPtr: number,
    inputLen: number,
  ): number
  zw_generic_finish(
    command: number,
    outputPtr: number,
    outputLen: number,
    code: number,
    durationMs: bigint,
  ): number
  zw_bash_prepare(
    handle: number,
    inputPtr: number,
    inputLen: number,
    callIdPtr: number,
    callIdLen: number,
    tempPtr: number,
    tempLen: number,
    sessionPtr: number,
    sessionLen: number,
    random: bigint,
    background: number,
  ): number
  zw_bash_finish(
    handle: number,
    plan: number,
    stdoutPtr: number,
    stdoutLen: number,
    stderrPtr: number,
    stderrLen: number,
    statusKind: number,
    statusValue: number,
    flags: number,
    cwdPtr: number,
    cwdLen: number,
  ): number
  zw_task_end(handle: number, id: number, endKind: number, endValue: number): number
  zw_task_notice(handle: number, id: number): number
  zw_task_stall(handle: number, id: number): number
  zw_task_stop_prepare(handle: number, inputPtr: number, inputLen: number): number
  zw_task_stop_finish(handle: number, id: number, endKind: number, endValue: number): number
  zw_bash_environment(ptr: number, len: number): number
  zw_rules(
    handle: number,
    harness: number,
    homePtr: number,
    homeLen: number,
    codexHomePtr: number,
    codexHomeLen: number,
  ): number
  zw_result_text_ptr(result: number): number
  zw_result_text_len(result: number): number
  zw_result_is_error(result: number): number
  zw_result_keep_output(result: number): number
  zw_result_kind(result: number): number
  zw_result_cwd_ptr(result: number): number
  zw_result_cwd_len(result: number): number
  zw_result_timeout_ms(result: number): bigint
  zw_result_stream_cap(result: number): number
  zw_result_output_ptr(result: number): number
  zw_result_output_len(result: number): number
  zw_result_marker_ptr(result: number): number
  zw_result_marker_len(result: number): number
  zw_result_task_ptr(result: number): number
  zw_result_background(result: number): number
  zw_result_kill_on_timeout(result: number): number
  zw_result_limit_ms(result: number): bigint
  zw_result_output_cap(result: number): bigint
  zw_result_output_cap_marker_ptr(result: number): number
  zw_result_output_cap_marker_len(result: number): number
  zw_result_free(result: number): void
}

/** `zw_bash_finish` flags. */
const flag = { capped: 16, cwd: 8, stderrCut: 4, stdoutCut: 2, timedOut: 1 } as const

/** `zw_result_kind` values. */
const kind = { command: 4, plan: 1, reply: 0, retry: 2, stop: 3 } as const

/** `zw_rules` harnesses. */
const rulesHarness = { claude: 0, codex: 1, generic: 2 } as const

/** `zw_bash_finish` status kinds past those of a command that ran. */
const status = { moved: 5, started: 4 } as const

/** `zw_task_end` kinds. */
const ends = { capped: 3, exited: 0, expired: 2, failed: 1, stopped: 4 } as const

/**
 * A background task file quiet for `stallSilenceMs` has its tail checked for
 * a prompt, polled every `stallPollMs` (`tasks.stall_poll_ms` and `tasks.stall_silence_ms`).
 */
const stallPollMs = 5_000
const stallSilenceMs = 45_000

/**
 * Task ids drawn for one Bash call before it fails, as `max_task_draws` in
 * `src/host/workspace.zig`. With at most 32 of 36^8 ids taken, a second draw almost never happens.
 */
const maxTaskDraws = 8

/** The u64 maximum, which `zw_read_room` reads as no room. */
const noBudget = 2n ** 64n - 1n

const decoder = new TextDecoder()
const encoder = new TextEncoder()

/**
 * Compiles the `zeptos-workspace.wasm` shipped beside this file, which `pnpm build:wasm` writes.
 */
export async function compile(): Promise<WebAssembly.Module> {
  const bytes = builtins().fs.readFileSync(
    new URL(/* @vite-ignore */ './zeptos-workspace.wasm', import.meta.url),
  )
  return WebAssembly.compile(bytes)
}

/** Instantiates the module and returns a function that opens workspaces on it. */
export async function load(compiled: WebAssembly.Module): Promise<(root: string) => Workspace> {
  const node = builtins()
  let exports: Exports | undefined
  const memory = () => new Uint8Array(exports!.memory.buffer)
  // A pointer past 2 GiB arrives as a negative i32, so each one is read unsigned.
  const slice = (ptr: number, len: number) => memory().slice(ptr >>> 0, (ptr >>> 0) + len)
  const text = (ptr: number, len: number) =>
    decoder.decode(memory().subarray(ptr >>> 0, (ptr >>> 0) + len))

  /** Writes an answer into the module's buffer and returns the import's status. */
  const answer = (out: number, cap: number, fn: () => Uint8Array | string): number => {
    try {
      const value = fn()
      const bytes = typeof value === 'string' ? encoder.encode(value) : value
      if (bytes.length <= cap) memory().set(bytes, out >>> 0)
      return bytes.length
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code
      if (code === 'ENOENT') return -1
      const reason = encoder
        .encode(code ?? (error instanceof Error ? error.message : String(error)))
        .subarray(0, cap)
      memory().set(reason, out >>> 0)
      return -2 - reason.length
    }
  }

  const imports = {
    env: {
      zw_fs_list: (ptr: number, len: number, out: number, cap: number) =>
        answer(out, cap, () =>
          node.fs
            .readdirSync(text(ptr, len))
            .map((name) => `${name}\0`)
            .join(''),
        ),
      zw_fs_make_path: (ptr: number, len: number, out: number, cap: number) =>
        answer(out, cap, () => {
          node.fs.mkdirSync(text(ptr, len), { recursive: true })
          return ''
        }),
      zw_fs_read: (
        ptr: number,
        len: number,
        offset: bigint,
        max: number,
        out: number,
        cap: number,
      ) =>
        answer(out, cap, () => {
          const fd = node.fs.openSync(text(ptr, len), 'r')
          try {
            const buffer = new Uint8Array(max)
            const n = node.fs.readSync(fd, buffer, 0, max, offset)
            return buffer.subarray(0, n)
          } finally {
            node.fs.closeSync(fd)
          }
        }),
      zw_fs_read_link: (ptr: number, len: number, out: number, cap: number) =>
        answer(out, cap, () => node.fs.readlinkSync(text(ptr, len))),
      zw_fs_real_path: (ptr: number, len: number, out: number, cap: number) =>
        answer(out, cap, () => node.fs.realpathSync.native(text(ptr, len))),
      zw_fs_stat: (ptr: number, len: number, follow: number, out: number, cap: number) =>
        answer(out, cap, () => {
          const path = text(ptr, len)
          const stats = follow
            ? node.fs.statSync(path, { bigint: true })
            : node.fs.lstatSync(path, { bigint: true })
          const kind = (() => {
            if (stats.isFile()) return 0
            if (stats.isDirectory()) return 1
            if (stats.isSymbolicLink()) return 2
            return 3
          })()
          const bytes = new Uint8Array(24)
          const view = new DataView(bytes.buffer)
          view.setUint32(0, kind, true)
          view.setBigUint64(8, stats.size, true)
          view.setBigInt64(16, stats.mtimeNs, true)
          return bytes
        }),
      zw_fs_remove: (ptr: number, len: number, out: number, cap: number) =>
        answer(out, cap, () => {
          node.fs.unlinkSync(text(ptr, len))
          return ''
        }),
      zw_fs_write_atomic: (
        ptr: number,
        len: number,
        data: number,
        dataLen: number,
        out: number,
        cap: number,
      ) =>
        answer(out, cap, () => {
          writeAtomic(node, text(ptr, len), slice(data, dataLen))
          return ''
        }),
    },
  }
  const instance = await WebAssembly.instantiate(compiled, imports)
  exports = instance.exports as unknown as Exports
  const module = exports

  /** Copies `bytes` into the module, runs `fn` with the range, and frees it. */
  const withBytes = <T>(bytes: Uint8Array, fn: (ptr: number, len: number) => T): T => {
    const ptr = bytes.length === 0 ? 0 : module.zw_allocate(bytes.length) >>> 0
    if (bytes.length > 0 && ptr === 0)
      throw new Errors.BaseError('The workspace module is out of memory.')
    memory().set(bytes, ptr)
    try {
      return fn(ptr, bytes.length)
    } finally {
      if (ptr !== 0) module.zw_free(ptr, bytes.length)
    }
  }
  const resultText = (result: number) =>
    text(module.zw_result_text_ptr(result), module.zw_result_text_len(result))
  const reply = (result: number) => {
    if (result === 0) throw new Errors.BaseError('The workspace module is out of memory.')
    try {
      return { error: module.zw_result_is_error(result) === 1, text: resultText(result) }
    } finally {
      module.zw_result_free(result)
    }
  }

  // The environment every command starts from, computed once from this process's.
  const environment = (() => {
    const block = Object.entries(process.env)
      .map((entry) => `${entry[0]}=${entry[1] ?? ''}\0`)
      .join('')
    const entries = reply(
      withBytes(encoder.encode(block), (ptr, len) => module.zw_bash_environment(ptr, len)),
    ).text
    return Object.fromEntries(
      entries
        .split('\0')
        .filter((entry) => entry.length > 0)
        .map((entry) => [entry.slice(0, entry.indexOf('=')), entry.slice(entry.indexOf('=') + 1)]),
    )
  })()

  return (root) => {
    const handle = withBytes(encoder.encode(root), (ptr, len) => module.zw_open(ptr, len))
    if (handle === 0) throw new Errors.BaseError('The workspace module is out of memory.')

    /** Background tasks whose end is not recorded yet, by task id. */
    const tasks = new Map<string, Task>()
    /** Ends and stalls not handed out yet, in the order they happened. */
    let queued: { task: Task; text?: string | undefined }[] = []
    /** The checks of pending `idle` calls, run whenever a task ends or stalls. */
    const waiters = new Set<() => void>()
    const wake = () => {
      // A check that resolves deletes itself, which a Set's iteration allows.
      for (const check of waiters) check()
    }

    /** The text of a result, freed, or throws when the module is out of memory. */
    const take = (result: number) => reply(result).text

    /**
     * Records the end of a task whose job closed, as `endJob` in the native host: appends the exit
     * line to the task file, deletes the cwd marker of a
     * moved command (zeptos's D22), and returns its notice, empty for a stopped task.
     */
    const record = (task: Task): string => {
      tasks.delete(task.key)
      const [kind, value] = task.job.end()
      const line = take(withBytes(task.id, (id) => module.zw_task_end(handle, id, kind, value)))
      if (task.job.file)
        try {
          node.fs.appendFileSync(task.output, line)
        } catch {}
      if (task.moved) node.fs.rmSync(task.marker, { force: true })
      return take(withBytes(task.id, (id) => module.zw_task_notice(handle, id)))
    }

    /** Stops a running task without a notice, once its job closed. A queued stall goes with it. */
    const stop = async (task: Task): Promise<void> => {
      task.job.kill('stopped')
      task.stopping = true
      await task.job.closed
      queued = queued.filter((entry) => entry.task !== task)
      record(task)
    }

    /**
     * A planned command that now runs in the background: its limit, its
     * stall watch, and its end, queued for the session's notices.
     */
    const adopt = (
      job: Job,
      plan: {
        limitMs: number
        marker: string
        moved: boolean
        output: string
        sessionId: string
        id: Uint8Array
      },
    ) => {
      const task: Task = {
        id: plan.id,
        job,
        key: decoder.decode(plan.id),
        marker: plan.marker,
        moved: plan.moved,
        output: plan.output,
        sessionId: plan.sessionId,
        stopping: false,
      }
      tasks.set(task.key, task)
      const limit = setTimeout(() => job.kill('expired'), plan.limitMs)
      // Once the file stays quiet for the threshold its tail is read, and
      // a prompt at its end queues the stall notice, once. Anything else restarts the quiet.
      let quietSince = Date.now()
      job.onOutput = () => {
        quietSince = Date.now()
      }
      const watch = setInterval(() => {
        if (!job.file || Date.now() - quietSince < stallSilenceMs) return
        quietSince = Date.now()
        const text = take(withBytes(task.id, (id) => module.zw_task_stall(handle, id)))
        if (text.length === 0) return
        clearInterval(watch)
        queued.push({ task, text })
        wake()
      }, stallPollMs)
      void job.closed.then(() => {
        clearTimeout(limit)
        clearInterval(watch)
        // TaskStop and `reap` record a stopped task themselves.
        if (task.stopping) return
        queued.push({ task })
        wake()
      })
    }

    const bash = async (options: Parameters<Workspace['run']>[0]) => {
      const input = encoder.encode(options.input)
      const prepare = () =>
        withBytes(input, (ptr, len) =>
          withBytes(encoder.encode(options.callId), (callIdPtr, callIdLen) =>
            withBytes(encoder.encode(node.os.tmpdir()), (tempPtr, tempLen) =>
              withBytes(encoder.encode(options.sessionId), (sessionPtr, sessionLen) =>
                module.zw_bash_prepare(
                  handle,
                  ptr,
                  len,
                  callIdPtr,
                  callIdLen,
                  tempPtr,
                  tempLen,
                  sessionPtr,
                  sessionLen,
                  crypto.getRandomValues(new BigUint64Array(1))[0]!,
                  1,
                ),
              ),
            ),
          ),
        )
      const plan = (() => {
        for (let draw = 0; draw < maxTaskDraws; draw++) {
          const prepared = prepare()
          if (prepared === 0) throw new Errors.BaseError('The workspace module is out of memory.')
          if (module.zw_result_kind(prepared) !== kind.retry) return prepared
          module.zw_result_free(prepared)
        }
        return undefined
      })()
      if (plan === undefined)
        return { error: true, text: 'command executor: Bash could not draw a free task ID' }
      if (module.zw_result_kind(plan) === kind.reply) return reply(plan)
      const marker = text(module.zw_result_marker_ptr(plan), module.zw_result_marker_len(plan))
      const output = text(module.zw_result_output_ptr(plan), module.zw_result_output_len(plan))
      const id = slice(module.zw_result_task_ptr(plan), 9)
      const limitMs = Number(module.zw_result_limit_ms(plan))
      const finish = (outcome: Outcome) =>
        withBytes(outcome.stdout, (stdoutPtr, stdoutLen) =>
          withBytes(outcome.stderr, (stderrPtr, stderrLen) =>
            withBytes(outcome.cwd ?? new Uint8Array(), (cwdPtr, cwdLen) =>
              module.zw_bash_finish(
                handle,
                plan,
                stdoutPtr,
                stdoutLen,
                stderrPtr,
                stderrLen,
                outcome.kind,
                outcome.value,
                outcome.flags,
                cwdPtr,
                cwdLen,
              ),
            ),
          ),
        )
      let keep: 'all' | 'output' | 'none' = 'none'
      const background = (moved: boolean) => {
        adopt(job, { id, limitMs, marker, moved, output, sessionId: options.sessionId })
        return reply(finish({ ...noOutcome, kind: moved ? status.moved : status.started }))
      }
      const job = spawn(node, {
        cap: module.zw_result_stream_cap(plan),
        capMarker: slice(
          module.zw_result_output_cap_marker_ptr(plan),
          module.zw_result_output_cap_marker_len(plan),
        ),
        cwd: text(module.zw_result_cwd_ptr(plan), module.zw_result_cwd_len(plan)),
        environment,
        marker,
        output,
        outputCap: Number(module.zw_result_output_cap(plan)),
        script: resultText(plan),
      })
      try {
        if (job.failed) return reply(finish(await job.closed))
        // A background task keeps its file, and a moved command its marker until it ends.
        if (module.zw_result_background(plan) === 1) {
          keep = 'all'
          return background(false)
        }
        // A cancel stops a foreground command. One in the background outlives its call.
        const abort = () => job.kill('aborted')
        options.signal.addEventListener('abort', abort, { once: true })
        const timedOut = await new Promise<boolean>((resolve) => {
          const timer = setTimeout(() => resolve(true), Number(module.zw_result_timeout_ms(plan)))
          void job.closed.then(() => {
            clearTimeout(timer)
            resolve(false)
          })
        })
        options.signal.removeEventListener('abort', abort)
        // The command keeps running, now with a background limit.
        if (timedOut && module.zw_result_kill_on_timeout(plan) === 0) {
          keep = 'all'
          return background(true)
        }
        if (timedOut) job.kill('timedOut')
        const result = finish(await job.closed)
        if (result !== 0 && module.zw_result_keep_output(result) === 1) keep = 'output'
        return reply(result)
      } finally {
        module.zw_result_free(plan)
        if (keep !== 'all') node.fs.rmSync(marker, { force: true })
        if (keep === 'none') node.fs.rmSync(output, { force: true })
      }
    }

    /** The TaskStop tool's call. */
    const taskStop = async (input: Uint8Array) => {
      const prepared = withBytes(input, (ptr, len) => module.zw_task_stop_prepare(handle, ptr, len))
      if (prepared === 0 || module.zw_result_kind(prepared) !== kind.stop) return reply(prepared)
      const id = slice(module.zw_result_text_ptr(prepared), 9)
      module.zw_result_free(prepared)
      // A background task stays in `tasks` until its end is recorded, and only that is stopped.
      const task = tasks.get(decoder.decode(id))!
      const [endKind, endValue] = task.job.done ? task.job.end() : [ends.stopped, 0]
      // An end before the stop keeps its notice, which follows in the next round.
      if (endKind === ends.stopped) await stop(task)
      return reply(
        withBytes(id, (ptr) => module.zw_task_stop_finish(handle, ptr, endKind, endValue)),
      )
    }

    /**
     * One call of the codex or generic catalog, as the native host's `codexCall` and
     * `genericCall` run it: the module plans the call, and a planned command runs to its end as
     * `bash -c` with stderr on stdout, in its own process group, which an abort kills.
     */
    const command = async (options: Parameters<Workspace['run']>[0]) => {
      const codex = options.harness === 'codex'
      const name = encoder.encode(options.name)
      const prepared = withBytes(name, (namePtr, nameLen) =>
        withBytes(encoder.encode(options.input), (ptr, len) =>
          codex
            ? module.zw_codex_prepare(handle, namePtr, nameLen, ptr, len)
            : module.zw_generic_prepare(handle, namePtr, nameLen, ptr, len),
        ),
      )
      if (prepared === 0) throw new Errors.BaseError('The workspace module is out of memory.')
      if (module.zw_result_kind(prepared) !== kind.command) return reply(prepared)
      try {
        const started = performance.now()
        const ran = await runToEnd(node, {
          cwd: text(module.zw_result_cwd_ptr(prepared), module.zw_result_cwd_len(prepared)),
          environment,
          script: resultText(prepared),
          signal: options.signal,
        })
        if ('failed' in ran) return { error: true, text: `failed to spawn bash: ${ran.failed}` }
        const elapsed = BigInt(Math.round((performance.now() - started) * 1e6))
        const chunk = crypto.getRandomValues(new Uint8Array(3))
        return reply(
          withBytes(ran.output, (ptr, len) =>
            codex
              ? withBytes(encoder.encode(options.model), (modelPtr, modelLen) =>
                  module.zw_codex_finish(
                    prepared,
                    ptr,
                    len,
                    ran.code,
                    elapsed,
                    chunk[0]! | (chunk[1]! << 8) | (chunk[2]! << 16),
                    modelPtr,
                    modelLen,
                    options.budget ?? module.zw_codex_budget(modelPtr, modelLen),
                  ),
                )
              : module.zw_generic_finish(prepared, ptr, len, ran.code, elapsed / 1_000_000n),
          ),
        )
      } finally {
        module.zw_result_free(prepared)
      }
    }

    /**
     * One `sh.command` the brain's sandbox delegates, as the native host's `delegateCall` runs
     * it: the module writes the sandbox's files into a scratch tree, the command runs there to
     * its end, and the module reads the tree back before the scratch directory goes.
     */
    const delegate = async (options: Parameters<Workspace['run']>[0]) => {
      const random = new BigUint64Array(1)
      crypto.getRandomValues(random)
      const prepared = withBytes(encoder.encode(options.input), (ptr, len) =>
        withBytes(encoder.encode(node.os.tmpdir()), (tempPtr, tempLen) =>
          withBytes(encoder.encode(options.sessionId), (sessionPtr, sessionLen) =>
            module.zw_delegate_prepare(
              handle,
              ptr,
              len,
              tempPtr,
              tempLen,
              sessionPtr,
              sessionLen,
              random[0]!,
            ),
          ),
        ),
      )
      if (prepared === 0) throw new Errors.BaseError('The workspace module is out of memory.')
      if (module.zw_result_kind(prepared) !== kind.command) return reply(prepared)
      const work = text(
        module.zw_result_output_ptr(prepared),
        module.zw_result_output_len(prepared),
      )
      try {
        const ran = await runToEnd(node, {
          cwd: text(module.zw_result_cwd_ptr(prepared), module.zw_result_cwd_len(prepared)),
          environment,
          script: resultText(prepared),
          signal: options.signal,
        })
        if ('failed' in ran) return { error: true, text: `failed to spawn bash: ${ran.failed}` }
        return reply(
          withBytes(ran.output, (ptr, len) =>
            module.zw_delegate_finish(prepared, ptr, len, ran.code),
          ),
        )
      } finally {
        module.zw_result_free(prepared)
        node.fs.rmSync(work, { force: true, recursive: true })
      }
    }

    return {
      busy(sessionId) {
        return [...tasks.values()].some((task) => task.sessionId === sessionId && !task.stopping)
      },
      close() {
        module.zw_close(handle)
      },
      idle(options) {
        return new Promise((resolve) => {
          const check = () => {
            const ready = queued.some((entry) => entry.task.sessionId === options.sessionId)
            const running = [...tasks.values()].some(
              (task) => task.sessionId === options.sessionId && !task.stopping,
            )
            if (!options.signal.aborted && !ready && running) return
            waiters.delete(check)
            options.signal.removeEventListener('abort', check)
            resolve(ready && !options.signal.aborted)
          }
          waiters.add(check)
          options.signal.addEventListener('abort', check)
          check()
        })
      },
      notices(sessionId) {
        const notices: string[] = []
        const mine = queued.filter((entry) => entry.task.sessionId === sessionId)
        queued = queued.filter((entry) => entry.task.sessionId !== sessionId)
        for (const entry of mine) {
          const notice = entry.text ?? record(entry.task)
          if (notice.length > 0) notices.push(notice)
        }
        return notices
      },
      reap(sessionId) {
        // `stop` deletes a task only after its job closed, past this loop.
        for (const task of tasks.values())
          if (task.sessionId === sessionId && !task.stopping) void stop(task)
      },
      rules(harness) {
        const home = encoder.encode(process.env.HOME ?? '')
        const codexHome = encoder.encode(process.env.CODEX_HOME ?? '')
        const text = take(
          withBytes(home, (homePtr, homeLen) =>
            withBytes(codexHome, (ptr, len) =>
              module.zw_rules(handle, rulesHarness[harness], homePtr, homeLen, ptr, len),
            ),
          ),
        )

        return JSON.parse(text) as Plugin.Rules
      },
      async run(options) {
        const input = encoder.encode(options.input)
        // A command the brain's sandbox delegates runs alike in every catalog.
        if (options.name === 'sh.command') return delegate(options)
        if (options.harness !== 'claude') return command(options)
        if (options.name === 'Bash') return bash(options)
        if (options.name === 'TaskStop') return taskStop(input)
        const name = encoder.encode(options.name)
        module.zw_read_room(handle, options.budget ?? noBudget)
        return reply(
          withBytes(name, (namePtr, nameLen) =>
            withBytes(input, (ptr, len) =>
              module.zw_run(handle, namePtr, nameLen, ptr, len, options.resumed ? 1 : 0),
            ),
          ),
        )
      },
    }
  }
}

function builtins(): Node {
  const get = <T>(name: string) => {
    const module = process.getBuiltinModule?.(name) as T | undefined
    if (!module)
      throw new Errors.BaseError(
        `The workspace plugin needs Node's ${name}. Run it on Node 23.6 or later.`,
      )
    return module
  }
  // Bun's `node:child_process` costs 1.5 to 2.4 ms to load and 5.7 to 8.9 ms for its first spawn,
  // where `Bun.spawn`'s first spawn takes 1.8 to 3.5 ms. Both fail with the same message and code.
  const bun = (globalThis as { Bun?: { spawn: BunSpawn } }).Bun
  return {
    fs: get<typeof Fs>('node:fs'),
    launch: bun ? bunLaunch(bun.spawn) : nodeLaunch(get<typeof ChildProcess>('node:child_process')),
    os: get<typeof Os>('node:os'),
    path: get<typeof Path>('node:path'),
  }
}

/**
 * The text every command starts with, before the command itself, with a pipe this process holds as
 * stdin, as the native host's `group_guard` (`src/host/workspace.zig`). A sentinel in the
 * command's process group reads the pipe and kills the group once it ends, which happens when this
 * process ends by any signal, so a call a crash cut off stops with it. The sentinel starts from a
 * subshell, so `wait` does not wait for it and `$!` stays empty, and the command runs in the same
 * bash with stdin at `/dev/null`, its line numbers and error texts unchanged.
 */
const groupGuard =
  'if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then ' +
  '( { read -r _; kill -KILL 0; } 0<&0 >/dev/null 2>&1 & ); fi; exec </dev/null; '

/** {@link Launch} on Node's `child_process`. */
function nodeLaunch(childProcess: typeof ChildProcess): Launch {
  return (options) => {
    const child = childProcess.spawn('bash', ['-c', groupGuard + options.script, 'bash'], {
      cwd: options.cwd,
      detached: true,
      env: options.environment,
      stdio: ['pipe', 'pipe', options.onStderr ? 'pipe' : 'ignore'],
    })
    // The guard's pipe carries no bytes. Closing it after bash exits ends the group too.
    child.stdin?.on('error', () => {})
    child.once('exit', () => child.stdin?.destroy())
    child.stdout?.on('data', options.onStdout)
    if (options.onStderr) child.stderr?.on('data', options.onStderr)
    return {
      closed: new Promise((resolve) => {
        child.once('error', (error) => resolve({ error }))
        child.once('close', (code, signal) => resolve({ code, signal }))
      }),
      exited: new Promise((resolve) => child.once('exit', () => resolve())),
      pid: child.pid,
    }
  }
}

/* v8 ignore start -- `pnpm test:bun` runs this on Bun, which collects no v8 coverage. */
/** {@link Launch} on `Bun.spawn`, which throws where `child_process` emits `error`. */
function bunLaunch(spawn: BunSpawn): Launch {
  const drain = async (stream: ReadableStream<Uint8Array>, fn: (chunk: Uint8Array) => void) => {
    const reader = stream.getReader()
    for (let read = await reader.read(); !read.done; read = await reader.read()) fn(read.value)
  }
  return (options) => {
    const child = (() => {
      try {
        return spawn(['bash', '-c', groupGuard + options.script, 'bash'], {
          cwd: options.cwd,
          detached: true,
          env: options.environment,
          stderr: options.onStderr ? 'pipe' : 'ignore',
          stdin: 'pipe',
          stdout: 'pipe',
        })
      } catch (error) {
        return error as NodeJS.ErrnoException
      }
    })()
    if (child instanceof Error)
      return {
        closed: Promise.resolve({ error: child }),
        exited: new Promise(() => {}),
        pid: undefined,
      }
    const exited = child.exited.then(() => {
      void child.stdin.end()
    })
    const pipes = Promise.all([
      drain(child.stdout, options.onStdout),
      options.onStderr ? drain(child.stderr, options.onStderr) : undefined,
    ])
    return {
      closed: Promise.all([exited, pipes]).then(() => ({
        code: child.exitCode,
        signal: child.signalCode,
      })),
      exited,
      pid: child.pid,
    }
  }
}
/* v8 ignore stop */

/** An atomic write: a temporary file beside the path, synced, then renamed. */
function writeAtomic(node: Node, path: string, bytes: Uint8Array): void {
  const step = <T>(name: string, fn: () => T): T => {
    try {
      return fn()
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code
      throw Object.assign(new Error(`${name}: ${code}`), { code: `${name}: ${code}` })
    }
  }
  const mode = (() => {
    try {
      return node.fs.statSync(path).mode & 0o7777
    } catch {
      return undefined
    }
  })()
  const temp = node.path.join(
    node.path.dirname(path),
    `.${node.path.basename(path)}.${crypto.randomUUID()}.tmp`,
  )
  const fd = step('create temp file', () => node.fs.openSync(temp, 'wx', 0o644))
  try {
    step('write', () => node.fs.writeSync(fd, bytes))
    step('sync', () => node.fs.fsyncSync(fd))
  } catch (error) {
    node.fs.closeSync(fd)
    node.fs.rmSync(temp, { force: true })
    throw error
  }
  node.fs.closeSync(fd)
  try {
    if (mode !== undefined) step('permissions', () => node.fs.chmodSync(temp, mode))
    step('rename', () => node.fs.renameSync(temp, path))
  } catch (error) {
    node.fs.rmSync(temp, { force: true })
    throw error
  }
}

type Outcome = {
  cwd: Uint8Array | undefined
  flags: number
  kind: number
  stderr: Uint8Array
  stdout: Uint8Array
  value: number
}

/** The outcome passed with `zw_bash_finish` kinds that ignore it. */
const noOutcome: Outcome = {
  cwd: undefined,
  flags: 0,
  kind: 0,
  stderr: new Uint8Array(),
  stdout: new Uint8Array(),
  value: 0,
}

/** A background task: its job and what its notice and end need. */
type Task = {
  id: Uint8Array
  job: Job
  /** `id` as text, its key in the task map. */
  key: string
  marker: string
  /** It reached its foreground timeout and moved to the background. */
  moved: boolean
  output: string
  sessionId: string
  /** TaskStop or `reap` stops it and records its end itself. */
  stopping: boolean
}

/** Why the host killed a job's group. */
type Stop = 'aborted' | 'expired' | 'stopped' | 'timedOut'

/** One Bash command's process and output, as a job of the native host. */
type Job = {
  /** Settles when the command closed, with what it did. */
  closed: Promise<Outcome>
  /** The command closed. */
  done: boolean
  /** How a closed background command ended, as a `zw_task_end` kind and value. */
  end(): [kind: number, value: number]
  /** The command could not start. */
  failed: boolean
  /** The task file was created. */
  file: boolean
  /** Kills the group of a command that has not closed, and records why. */
  kill(why: Stop): void
  /** Called on each chunk of output, for the stall watch. */
  onOutput: () => void
}

/**
 * Starts a planned command as the native host does (`src/host/workspace.zig`): `bash -c` in a new
 * process group under `groupGuard`, with stdin closed to the command, every chunk of both streams
 * appended to the task file `output` in arrival order up to `outputCap` bytes, the first `cap`
 * bytes of each stream kept, the group killed at the file cap, when the host asks, or once bash
 * exits, and the marker read after a command that finished.
 */
function spawn(
  node: Node,
  options: {
    cap: number
    capMarker: Uint8Array
    cwd: string
    environment: Record<string, string>
    marker: string
    output: string
    outputCap: number
    script: string
  },
): Job {
  // No file when the directory or the file fails.
  let file = (() => {
    try {
      node.fs.mkdirSync(node.path.dirname(options.output), { mode: 0o700, recursive: true })
      return node.fs.openSync(options.output, 'w')
    } catch {
      return undefined
    }
  })()
  const closeFile = () => {
    if (file === undefined) return
    node.fs.closeSync(file)
    file = undefined
  }
  // Each stream's buffer grows to what arrives, up to `cap`. Two buffers of `cap` bytes on every
  // call were most of the garbage a 50-step turn left for the collector.
  const capture = () => ({ bytes: new Uint8Array(0), cut: false, len: 0 })
  const streams = { stderr: capture(), stdout: capture() }
  let stopped: Stop | undefined
  let capped = false
  let error = false
  /** How the process exited, once it did. */
  type Exit = { code: number | null; signal: NodeJS.Signals | null }
  let exit: Exit = { code: null, signal: null }
  // The chunk that takes the file past its cap is replaced by the cap
  // marker, and the command stops. A failed write stops the file too.
  let total = 0
  const tee = (chunk: Uint8Array) => {
    if (file === undefined) return
    total += chunk.length
    const over = total > options.outputCap
    const bytes = over ? options.capMarker : chunk
    try {
      for (let at = 0; at < bytes.length;) at += node.fs.writeSync(file, bytes, at)
    } catch {
      closeFile()
      return
    }
    if (!over) return
    capped = true
    closeFile()
    killGroup(child.pid)
  }
  // Each chunk goes to the file before capping.
  const keep = (stream: ReturnType<typeof capture>) => (chunk: Uint8Array) => {
    job.onOutput()
    tee(chunk)
    const n = Math.min(chunk.length, options.cap - stream.len)
    if (stream.len + n > stream.bytes.length) {
      const grown = new Uint8Array(Math.min(options.cap, Math.max(stream.len + n, stream.len * 2)))
      grown.set(stream.bytes.subarray(0, stream.len))
      stream.bytes = grown
    }
    stream.bytes.set(chunk.subarray(0, n), stream.len)
    stream.len += n
    stream.cut ||= n < chunk.length
  }
  const child = node.launch({
    cwd: options.cwd,
    environment: options.environment,
    onStderr: keep(streams.stderr),
    onStdout: keep(streams.stdout),
    script: options.script,
  })

  const job: Job = {
    // Ends what is left of the group once bash exits, so a background child cannot hold the pipes.
    closed: (void child.exited.then(() => killGroup(child.pid)), child.closed).then((closed) => {
      closeFile()
      job.done = true
      if ('error' in closed) {
        error = true
        return { ...noOutcome, kind: 3, stdout: encoder.encode(closed.error.message) }
      }
      const { code, signal } = closed
      exit = { code, signal }
      const timedOut = stopped === 'timedOut'
      const cwd = (() => {
        if (timedOut || capped) return undefined
        try {
          return node.fs.readFileSync(options.marker)
        } catch {
          return undefined
        }
      })()
      const flags =
        (timedOut ? flag.timedOut : 0) |
        (capped ? flag.capped : 0) |
        (streams.stdout.cut ? flag.stdoutCut : 0) |
        (streams.stderr.cut ? flag.stderrCut : 0) |
        (cwd ? flag.cwd : 0)
      return {
        cwd: cwd ? new Uint8Array(cwd) : undefined,
        flags,
        kind: (() => {
          if (code !== null) return 0
          if (signal) return 1
          return 2
        })(),
        stderr: streams.stderr.bytes.subarray(0, streams.stderr.len),
        stdout: streams.stdout.bytes.subarray(0, streams.stdout.len),
        value: code ?? (signal ? node.os.constants.signals[signal] : 0),
      }
    }),
    done: false,
    // `jobEnd` in the native host: a stop first, then the limit, the cap, and the status.
    end() {
      if (stopped === 'stopped') return [ends.stopped, 0]
      if (stopped === 'expired') return [ends.expired, 0]
      if (capped) return [ends.capped, 0]
      if (error) return [ends.failed, 0]
      if (exit.code !== null) return [ends.exited, exit.code]
      if (exit.signal) return [ends.exited, 128 + node.os.constants.signals[exit.signal]]
      return [ends.failed, 0]
    },
    failed: child.pid === undefined,
    file: file !== undefined,
    kill(why) {
      // After `close` the group is gone and its id may name another group.
      if (job.done) return
      stopped = why
      killGroup(child.pid)
    },
    onOutput: () => {},
  }
  return job
}

/** Kills a command's process group, which is gone already when it ended. */
function killGroup(pid: number | undefined): void {
  if (pid === undefined) return
  try {
    process.kill(-pid, 'SIGKILL')
  } catch {}
}

/**
 * The output a codex or generic command keeps, as the native host's `HeadTail` keeps it: Codex
 * CLI's `HeadTailBuffer` of `UNIFIED_EXEC_OUTPUT_MAX_BYTES` (1 MiB, `codex-rs` at
 * rust-v0.169.1). The first 512 KiB and the newest 512 KiB stay, with Codex's omission marker
 * between them once bytes were dropped.
 */
function headTail(): { joined: () => Uint8Array; push: (chunk: Uint8Array) => void } {
  const half = 512 * 1024
  const head = new Uint8Array(half)
  let headLength = 0
  const tail: Uint8Array[] = []
  let tailLength = 0
  let omitted = 0
  return {
    joined() {
      const marker =
        omitted === 0 ? new Uint8Array() : encoder.encode(`\n... ${omitted} bytes omitted ...\n`)
      const output = new Uint8Array(headLength + marker.length + tailLength)
      output.set(head.subarray(0, headLength))
      output.set(marker, headLength)
      let at = headLength + marker.length
      for (const chunk of tail) {
        output.set(chunk, at)
        at += chunk.length
      }
      return output
    },
    push(chunk) {
      const fits = Math.min(chunk.length, half - headLength)
      head.set(chunk.subarray(0, fits), headLength)
      headLength += fits
      // Old tail bytes go first, then the oldest of the chunk when it alone overfills the tail.
      let rest = chunk.subarray(fits)
      if (rest.length === 0) return
      let excess = Math.max(0, tailLength + rest.length - half)
      omitted += excess
      while (excess > 0 && tail.length > 0) {
        const first = tail[0]!
        if (first.length <= excess) {
          tail.shift()
          tailLength -= first.length
          excess -= first.length
          continue
        }
        tail[0] = first.subarray(excess)
        tailLength -= excess
        excess = 0
      }
      rest = rest.subarray(excess)
      tail.push(rest.slice())
      tailLength += rest.length
    },
  }
}

/**
 * Runs `bash -c script` in `cwd` to its end, as `runScript` in the native host does, with stdout
 * and stderr on the same pipe (the script starts with `exec 2>&1`) and stdin closed. Once bash
 * exits its process group is killed, as a Bash command's is. Resolves with the output
 * {@link headTail} kept and the exit code, or 128 plus the signal, or the reason it could not
 * start. An abort kills its process group.
 */
function runToEnd(
  node: Node,
  options: {
    cwd: string
    environment: Record<string, string>
    script: string
    signal: AbortSignal
  },
): Promise<{ code: number; output: Uint8Array } | { failed: string }> {
  const capture = headTail()
  const child = node.launch({
    cwd: options.cwd,
    environment: options.environment,
    onStdout: capture.push,
    script: options.script,
  })
  const abort = () => killGroup(child.pid)
  options.signal.addEventListener('abort', abort, { once: true })
  // Ends what is left of the group once bash exits, so a background child cannot hold the call.
  return (void child.exited.then(abort), child.closed).then((closed) => {
    options.signal.removeEventListener('abort', abort)
    if ('error' in closed) return { failed: closed.error.code ?? closed.error.message }
    const output = capture.joined()
    return {
      code: closed.code ?? (closed.signal ? 128 + node.os.constants.signals[closed.signal] : 1),
      output,
    }
  })
}
