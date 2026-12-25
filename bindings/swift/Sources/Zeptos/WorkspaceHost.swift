import CZeptos
import Foundation

/// The bridge to the workspace exports of the static library, which hold the Read, Write, Edit,
/// Bash, and TaskStop semantics, the codex catalog, and the generic catalog (`src/workspace/`),
/// as `internal/Workspace.ts` bridges `zeptos-workspace.wasm`. The library calls the filesystem
/// primitives of `WorkspaceFs.swift`, and this file runs the Bash commands it plans. The ABI is
/// documented at the top of `src/workspace/wasm.zig`.
///
/// Background Bash follows the native host (`src/host/workspace.zig`) as TypeScript does: a
/// `run_in_background` command, or a foreground one that reaches its timeout and does not start
/// with `sleep`, keeps running after its call, and its end or a stall queues a notice for its
/// session. The differences from the native host are TypeScript's: a limit or stall is a timer,
/// the stall watch polls every 5 s, and one workspace serves every session of the plugin. A codex
/// or generic command that cannot start reads `failed to spawn bash: ` and the errno name, such
/// as `ENOENT`, as Node's error code reads in TypeScript.
@ZeptosActor final class WorkspaceHost {
  /// `zw_bash_finish` flags.
  private enum Flag {
    static let timedOut: UInt32 = 1
    static let stdoutCut: UInt32 = 2
    static let stderrCut: UInt32 = 4
    static let cwd: UInt32 = 8
    static let capped: UInt32 = 16
  }

  /// `zw_result_kind` values.
  private enum Kind {
    static let reply: UInt32 = 0
    static let retry: UInt32 = 2
    static let stop: UInt32 = 3
    static let command: UInt32 = 4
  }

  /// `zw_task_end` kinds.
  enum End {
    static let exited: UInt32 = 0
    static let failed: UInt32 = 1
    static let expired: UInt32 = 2
    static let capped: UInt32 = 3
    static let stopped: UInt32 = 4
  }

  /// A background task file quiet for `stallSilenceMs` has its tail checked for a prompt, polled
  /// every `stallPollMs` (`tasks.stall_poll_ms` and `tasks.stall_silence_ms`).
  private static let stallPollMs: Double = 5_000
  private static let stallSilenceMs: Double = 45_000
  /// Task ids drawn for one Bash call before it fails, as `max_task_draws` in the native host.
  private static let maxTaskDraws = 8
  /// The u64 maximum, which `zw_read_room` reads as no room.
  private static let noBudget = UInt64.max

  /// The environment every command starts from, computed once from this process's.
  private static let environment: [String] = {
    let block = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)\0" }.joined()
    let text =
      (try? WorkspaceHost.reply(
        WorkspaceHost.withBytes(Array(block.utf8)) { zw_bash_environment($0, $1) }
      ).text) ?? ""
    return text.split(separator: "\0").map(String.init)
  }()

  // Read in `deinit`, which runs off the actor once nothing else holds the host.
  nonisolated(unsafe) private let handle: OpaquePointer
  /// Background tasks whose end is not recorded yet, by task id.
  private var tasks: [String: Background] = [:]
  /// Ends and stalls not handed out yet, in the order they happened.
  private var queued: [(task: Background, text: String?)] = []
  /// The checks of pending `idle` calls, run whenever a task ends or stalls.
  private var waiters: [Int: @ZeptosActor () -> Void] = [:]
  private var nextWaiter = 0
  /// Task id draws so far when ids are counted, as `zeptos-counted` and the counted workspace module
  /// draw them (`counted_task_ids` in `src/workspace/wasm.zig`): draw N fills each byte with N.
  private var draws: UInt64?

  /// A workspace whose relative paths resolve against `root`, an absolute, resolved directory.
  init(root: String, counted: Bool = false) throws {
    draws = counted ? 0 : nil
    guard let handle = Self.withBytes(Array(root.utf8), { zw_open($0, $1) }) else {
      throw Self.outOfMemory()
    }
    self.handle = handle
  }

  deinit { zw_close(handle) }

  private static func outOfMemory() -> BaseError { BaseError("The workspace module is out of memory.") }

  /// Runs `body` with `bytes` as a pointer and a length, the way the exports take them.
  private static func withBytes<T>(
    _ bytes: [UInt8], _ body: (UnsafePointer<UInt8>?, UInt32) -> T
  ) -> T {
    bytes.withUnsafeBufferPointer { body($0.baseAddress, UInt32($0.count)) }
  }

  private static func text(_ ptr: UnsafePointer<UInt8>?, _ len: UInt32) -> String {
    guard let ptr, len > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(len)), as: UTF8.self)
  }

  private static func bytes(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> [UInt8] {
    guard let ptr, len > 0 else { return [] }
    return Array(UnsafeBufferPointer(start: ptr, count: len))
  }

  private static func resultText(_ result: OpaquePointer) -> String {
    text(zw_result_text_ptr(result), zw_result_text_len(result))
  }

  /// The reply of a result, freed, or throws when the module is out of memory.
  private static func reply(_ result: OpaquePointer?) throws -> (error: Bool, text: String) {
    guard let result else { throw outOfMemory() }
    defer { zw_result_free(result) }
    return (zw_result_is_error(result) == 1, resultText(result))
  }

  private func take(_ result: OpaquePointer?) -> String { (try? Self.reply(result).text) ?? "" }

  private func wake() {
    for check in Array(waiters.values) { check() }
  }

  /// Records the end of a task whose job closed, as `endJob` in the native host: appends the
  /// exit line to the task file, deletes the cwd marker of a moved command (zeptos's D22), and
  /// returns its notice, empty for a stopped task.
  private func record(_ task: Background) -> String {
    tasks[task.key] = nil
    let (kind, value) = task.job.end()
    let line = take(Self.withBytes(task.id) { id, _ in zw_task_end(handle, id, kind, value) })
    if task.job.file {
      let fd = open(task.output, O_WRONLY | O_APPEND | O_CLOEXEC)
      if fd >= 0 {
        _ = Array(line.utf8).withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        close(fd)
      }
    }
    if task.moved { unlink(task.marker) }
    return take(Self.withBytes(task.id) { id, _ in zw_task_notice(handle, id) })
  }

  /// Stops a running task without a notice, once its job closed. A queued stall goes with it.
  private func stop(_ task: Background) async {
    task.job.kill(.stopped)
    task.stopping = true
    _ = await task.job.closed.value
    queued.removeAll { $0.task === task }
    _ = record(task)
  }

  /// A planned command that now runs in the background: its limit, its stall watch, and its end,
  /// queued for the session's notices.
  private func adopt(_ job: Job, _ task: Background, limitMs: Double) {
    tasks[task.key] = task
    let limit = Timer(ms: limitMs) { job.kill(.expired) }
    // Once the file stays quiet for the threshold its tail is read, and a prompt at its end
    // queues the stall notice, once. Anything else restarts the quiet.
    final class Quiet { var since = monotonicMs() }
    let quiet = Quiet()
    job.onOutput = { quiet.since = monotonicMs() }
    let watch = Task { @ZeptosActor [weak self] in
      while !Task.isCancelled {
        await sleep(ms: Self.stallPollMs)
        guard let self, !Task.isCancelled else { return }
        if !job.file || monotonicMs() - quiet.since < Self.stallSilenceMs { continue }
        quiet.since = monotonicMs()
        let text = take(Self.withBytes(task.id) { id, _ in zw_task_stall(handle, id) })
        if text.isEmpty { continue }
        queued.append((task, text))
        wake()
        return
      }
    }
    job.closed.then { [weak self] _ in
      limit.cancel()
      watch.cancel()
      // TaskStop and `reap` record a stopped task themselves.
      guard let self, !task.stopping else { return }
      queued.append((task, nil))
      wake()
    }
  }

  /// The temporary directory, as Node's `os.tmpdir()` reads it.
  private static func tmpdir() -> String {
    let env = ProcessInfo.processInfo.environment
    var dir = env["TMPDIR"] ?? env["TMP"] ?? env["TEMP"] ?? "/tmp"
    if dir.count > 1 && dir.hasSuffix("/") { dir.removeLast() }
    return dir
  }

  /// What stays once a Bash call returns: a background task keeps its file, and a moved command
  /// its marker until it ends.
  private enum Keep { case all, output, none }

  /// The reply for a plan the host ran.
  private func finish(_ plan: OpaquePointer, _ outcome: Job.Outcome) -> OpaquePointer? {
    Self.withBytes(outcome.stdout) { stdoutPtr, stdoutLen in
      Self.withBytes(outcome.stderr) { stderrPtr, stderrLen in
        Self.withBytes(outcome.cwd ?? []) { cwdPtr, cwdLen in
          zw_bash_finish(
            handle, plan, stdoutPtr, stdoutLen, stderrPtr, stderrLen, outcome.kind, outcome.value,
            outcome.flags, cwdPtr, cwdLen)
        }
      }
    }
  }

  private func bash(_ call: Plugin.Workspace.Call) async throws -> (error: Bool, text: String) {
    let input = Array(call.input.utf8)
    let callId = Array(call.callId.utf8)
    let temp = Array(Self.tmpdir().utf8)
    let session = Array(call.sessionId.utf8)
    var plan: OpaquePointer?
    for _ in 0..<Self.maxTaskDraws {
      let random: UInt64 = {
        guard let count = draws else { return UInt64.random(in: .min ... .max) }
        draws = count &+ 1
        return UInt64(UInt8(truncatingIfNeeded: count &+ 1)) &* 0x0101_0101_0101_0101
      }()
      let prepared = Self.withBytes(input) { ptr, len in
        Self.withBytes(callId) { callIdPtr, callIdLen in
          Self.withBytes(temp) { tempPtr, tempLen in
            Self.withBytes(session) { sessionPtr, sessionLen in
              zw_bash_prepare(
                handle, ptr, len, callIdPtr, callIdLen, tempPtr, tempLen, sessionPtr, sessionLen,
                random, 1)
            }
          }
        }
      }
      guard let prepared else { throw Self.outOfMemory() }
      if zw_result_kind(prepared) != Kind.retry {
        plan = prepared
        break
      }
      zw_result_free(prepared)
    }
    guard let plan else { return (true, "command executor: Bash could not draw a free task ID") }
    if zw_result_kind(plan) == Kind.reply { return try Self.reply(plan) }
    let marker = Self.text(zw_result_marker_ptr(plan), zw_result_marker_len(plan))
    let output = Self.text(zw_result_output_ptr(plan), zw_result_output_len(plan))
    let id = Self.bytes(zw_result_task_ptr(plan), 9)
    let limitMs = Double(zw_result_limit_ms(plan))
    var keep = Keep.none
    defer {
      zw_result_free(plan)
      if keep != .all { unlink(marker) }
      if keep == .none { unlink(output) }
    }
    let job = Job(
      cap: Int(zw_result_stream_cap(plan)),
      capMarker: Self.bytes(
        zw_result_output_cap_marker_ptr(plan), Int(zw_result_output_cap_marker_len(plan))),
      cwd: Self.text(zw_result_cwd_ptr(plan), zw_result_cwd_len(plan)),
      environment: Self.environment, marker: marker, output: output,
      outputCap: Int(zw_result_output_cap(plan)), script: Self.resultText(plan))
    func background(_ moved: Bool) throws -> (error: Bool, text: String) {
      adopt(
        job,
        Background(
          id: id, job: job, marker: marker, moved: moved, output: output,
          sessionId: call.sessionId),
        limitMs: limitMs)
      return try Self.reply(finish(plan, Job.Outcome(kind: moved ? 5 : 4)))
    }
    if job.failed { return try Self.reply(finish(plan, await job.closed.value)) }
    if zw_result_background(plan) == 1 {
      keep = .all
      return try background(false)
    }
    // A cancel stops a foreground command. One in the background outlives its call.
    let token = call.signal.onAbort { job.kill(.aborted) }
    let timeoutMs = Double(zw_result_timeout_ms(plan))
    let timeout = Future<Bool>()
    let timer = Timer(ms: timeoutMs) { timeout.resolve(true) }
    let timedOut = await Future.race([job.closed.mapped { _ in false }, timeout]).value
    timer.cancel()
    call.signal.removeListener(token)
    // The command keeps running, now with a background limit.
    if timedOut && zw_result_kill_on_timeout(plan) == 0 {
      keep = .all
      return try background(true)
    }
    if timedOut { job.kill(.timedOut) }
    let result = finish(plan, await job.closed.value)
    if let result, zw_result_keep_output(result) == 1 { keep = .output }
    return try Self.reply(result)
  }

  /// The TaskStop tool's call.
  private func taskStop(_ input: [UInt8]) async throws -> (error: Bool, text: String) {
    let prepared = Self.withBytes(input) { zw_task_stop_prepare(handle, $0, $1) }
    guard let prepared, zw_result_kind(prepared) == Kind.stop else { return try Self.reply(prepared) }
    let id = Self.bytes(zw_result_text_ptr(prepared), 9)
    zw_result_free(prepared)
    // A background task stays in `tasks` until its end is recorded, and only that is stopped.
    guard let task = tasks[String(decoding: id, as: UTF8.self)] else {
      throw BaseError("The workspace module named a task this host does not run.")
    }
    let (endKind, endValue) = task.job.done ? task.job.end() : (End.stopped, 0)
    // An end before the stop keeps its notice, which follows in the next round.
    if endKind == End.stopped { await stop(task) }
    return try Self.reply(Self.withBytes(id) { ptr, _ in zw_task_stop_finish(handle, ptr, endKind, endValue) })
  }

  /// One call of the codex or generic catalog, as the native host's `codexCall` and
  /// `genericCall` run it: the module plans the call, and a planned command runs to its end.
  private func command(_ call: Plugin.Workspace.Call, budget: UInt64?) async throws
    -> (error: Bool, text: String)
  {
    let codex = call.harness == "codex"
    let prepared = Self.withBytes(Array(call.name.utf8)) { namePtr, nameLen in
      Self.withBytes(Array(call.input.utf8)) { ptr, len in
        codex
          ? zw_codex_prepare(handle, namePtr, nameLen, ptr, len)
          : zw_generic_prepare(handle, namePtr, nameLen, ptr, len)
      }
    }
    guard let prepared else { throw Self.outOfMemory() }
    if zw_result_kind(prepared) != Kind.command { return try Self.reply(prepared) }
    defer { zw_result_free(prepared) }
    let started = monotonicMs()
    let ran = await WorkspaceProcess.runToEnd(
      cwd: Self.text(zw_result_cwd_ptr(prepared), zw_result_cwd_len(prepared)),
      environment: Self.environment, script: Self.resultText(prepared), signal: call.signal)
    let done: (code: Int32, output: [UInt8])
    switch ran {
    case .failure(let failure): return (true, "failed to spawn bash: \(failure.code)")
    case .success(let value): done = value
    }
    let elapsedNs = UInt64(((monotonicMs() - started) * 1e6).rounded())
    let model = Array(call.model.utf8)
    return try Self.reply(
      Self.withBytes(done.output) { ptr, len in
        if !codex {
          return zw_generic_finish(prepared, ptr, len, UInt32(bitPattern: done.code), elapsedNs / 1_000_000)
        }
        return Self.withBytes(model) { modelPtr, modelLen in
          zw_codex_finish(
            prepared, ptr, len, UInt32(bitPattern: done.code), elapsedNs,
            UInt32.random(in: 0..<(1 << 24)), modelPtr, modelLen,
            budget ?? zw_codex_budget(modelPtr, modelLen))
        }
      })
  }

  /// One `sh.command` the brain's sandbox delegates, as the native host's `delegateCall` runs it:
  /// the module writes the sandbox's files into a scratch tree, the command runs there to its
  /// end, and the module reads the tree back before the scratch directory goes.
  private func delegate(_ call: Plugin.Workspace.Call) async throws -> (error: Bool, text: String) {
    let prepared = Self.withBytes(Array(call.input.utf8)) { ptr, len in
      Self.withBytes(Array(Self.tmpdir().utf8)) { tempPtr, tempLen in
        Self.withBytes(Array(call.sessionId.utf8)) { sessionPtr, sessionLen in
          zw_delegate_prepare(
            handle, ptr, len, tempPtr, tempLen, sessionPtr, sessionLen,
            UInt64.random(in: .min ... .max))
        }
      }
    }
    guard let prepared else { throw Self.outOfMemory() }
    if zw_result_kind(prepared) != Kind.command { return try Self.reply(prepared) }
    let work = Self.text(zw_result_output_ptr(prepared), zw_result_output_len(prepared))
    defer {
      zw_result_free(prepared)
      try? FileManager.default.removeItem(atPath: work)
    }
    let ran = await WorkspaceProcess.runToEnd(
      cwd: Self.text(zw_result_cwd_ptr(prepared), zw_result_cwd_len(prepared)),
      environment: Self.environment, script: Self.resultText(prepared), signal: call.signal)
    switch ran {
    case .failure(let failure): return (true, "failed to spawn bash: \(failure.code)")
    case .success(let done):
      return try Self.reply(
        Self.withBytes(done.output) { ptr, len in
          zw_delegate_finish(prepared, ptr, len, UInt32(bitPattern: done.code))
        })
    }
  }

  /// Runs one call of the harness's catalog. `budget` is a hand call's `output_token_budget`,
  /// which cuts a codex command's output in place of the model's budget and is a Read's room.
  func run(_ call: Plugin.Workspace.Call, budget: UInt64? = nil) async throws
    -> (error: Bool, text: String)
  {
    // A command the brain's sandbox delegates runs alike in every catalog.
    if call.name == "sh.command" { return try await delegate(call) }
    if call.harness != "claude" { return try await command(call, budget: budget) }
    if call.name == "Bash" { return try await bash(call) }
    if call.name == "TaskStop" { return try await taskStop(Array(call.input.utf8)) }
    zw_read_room(handle, budget ?? Self.noBudget)
    return try Self.reply(
      Self.withBytes(Array(call.name.utf8)) { namePtr, nameLen in
        Self.withBytes(Array(call.input.utf8)) {
          zw_run(handle, namePtr, nameLen, $0, $1, call.resumed ? 1 : 0)
        }
      })
  }

  /// The notices of the session's background tasks that ended or stalled since the last call,
  /// in the order they did, each once.
  func notices(_ sessionId: String) -> [String] {
    let mine = queued.filter { $0.task.sessionId == sessionId }
    queued.removeAll { $0.task.sessionId == sessionId }
    return mine.map { $0.text ?? record($0.task) }.filter { !$0.isEmpty }
  }

  /// True once a notice is queued for the session, and false once none of its background tasks
  /// runs or `signal` aborts, as a hold waits.
  func idle(_ sessionId: String, _ signal: AbortSignal) async -> Bool {
    final class Wait { var token: UInt64 = 0; var done = false }
    let wait = Wait()
    nextWaiter += 1
    let key = nextWaiter
    return await withCheckedContinuation { (resume: CheckedContinuation<Bool, Never>) in
      let check: @ZeptosActor () -> Void = { [unowned self] in
        if wait.done { return }
        let ready = queued.contains { $0.task.sessionId == sessionId }
        let running = tasks.values.contains { $0.sessionId == sessionId && !$0.stopping }
        if !signal.aborted && !ready && running { return }
        wait.done = true
        waiters[key] = nil
        signal.removeListener(wait.token)
        resume.resume(returning: ready && !signal.aborted)
      }
      waiters[key] = check
      wait.token = signal.onAbort(check)
      check()
    }
  }

  /// Whether a background task of the session still runs.
  func busy(_ sessionId: String) -> Bool {
    tasks.values.contains { $0.sessionId == sessionId && !$0.stopping }
  }

  /// Reads the rules and skills of the root and of the user's home directory, as `harness` sends
  /// them. `HOME` and `CODEX_HOME` name the user's files.
  func rules(_ harness: String) throws -> Plugin.Workspace.Rules {
    let env = ProcessInfo.processInfo.environment
    let harnesses: [String: UInt32] = ["claude": 0, "codex": 1, "generic": 2]
    guard let kind = harnesses[harness] else { return Plugin.Workspace.Rules() }
    let text = try Self.reply(
      Self.withBytes(Array((env["HOME"] ?? "").utf8)) { homePtr, homeLen in
        Self.withBytes(Array((env["CODEX_HOME"] ?? "").utf8)) {
          zw_rules(handle, kind, homePtr, homeLen, $0, $1)
        }
      }
    ).text
    let found = try JSON.parse(text)
    return Plugin.Workspace.Rules(
      instructions: found["instructions"]?.string ?? "", skills: found["skills"]?.string ?? "")
  }

  /// Stops every background task of the session that still runs, as happens when a turn ends.
  /// Each file ends with the killed line, and no notice follows.
  func reap(_ sessionId: String) {
    // Each task is stopping at once, as `stop` marks it before it awaits the close.
    for task in tasks.values where task.sessionId == sessionId && !task.stopping {
      task.job.kill(.stopped)
      task.stopping = true
      Task { @ZeptosActor in await self.stop(task) }
    }
  }
}

/// A background task: its job and what its notice and end need.
@ZeptosActor final class Background {
  let id: [UInt8]
  let job: Job
  /// `id` as text, its key in the task map.
  let key: String
  let marker: String
  /// It reached its foreground timeout and moved to the background.
  let moved: Bool
  let output: String
  let sessionId: String
  /// TaskStop or `reap` stops it and records its end itself.
  var stopping = false

  init(id: [UInt8], job: Job, marker: String, moved: Bool, output: String, sessionId: String) {
    self.id = id
    self.job = job
    key = String(decoding: id, as: UTF8.self)
    self.marker = marker
    self.moved = moved
    self.output = output
    self.sessionId = sessionId
  }
}

/// One Bash command's process and output, as `spawn` in `internal/Workspace.ts` and a job of the
/// native host: `bash -c` in a new process group, every chunk of both streams appended to the
/// task file in arrival order up to `outputCap` bytes, the first `cap` bytes of each stream kept,
/// the group killed at the file cap, when the host asks, or once bash exits, and the marker read
/// after a command that finished.
@ZeptosActor final class Job {
  /// What a closed command did, as `zw_bash_finish` takes it.
  struct Outcome: Sendable {
    var cwd: [UInt8]?
    var flags: UInt32 = 0
    var kind: UInt32
    var stderr: [UInt8] = []
    var stdout: [UInt8] = []
    var value: Int32 = 0
  }

  /// Why the host killed a job's group.
  enum Stop { case aborted, expired, stopped, timedOut }

  private struct Stream {
    var bytes: [UInt8] = []
    var cut = false
  }

  /// Settles when the command closed, with what it did.
  let closed = Future<Outcome>()
  /// The command closed.
  private(set) var done = false
  /// The command could not start.
  private(set) var failed = false
  /// The task file was created.
  let file: Bool
  /// Called on each chunk of output, for the stall watch.
  var onOutput: @ZeptosActor () -> Void = {}

  private let cap: Int
  private let capMarker: [UInt8]
  private let outputCap: Int
  private var fd: Int32
  private var total = 0
  private var capped = false
  private var error = false
  private var stopped: Stop?
  private var exit: (code: Int32?, signal: Int32?) = (nil, nil)
  private var streams = (stdout: Stream(), stderr: Stream())
  private var child: WorkspaceProcess.Child!

  init(
    cap: Int, capMarker: [UInt8], cwd: String, environment: [String], marker: String,
    output: String, outputCap: Int, script: String
  ) {
    self.cap = cap
    self.capMarker = capMarker
    self.outputCap = outputCap
    // No file when the directory or the file fails.
    fd = {
      do { try makePath((output as NSString).deletingLastPathComponent, mode: 0o700) } catch {
        return -1
      }
      return open(output, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666)
    }()
    file = fd >= 0
    child = WorkspaceProcess.launch(
      cwd: cwd, environment: environment, script: script,
      onStdout: { [unowned self] in keep(\.stdout, $0) },
      onStderr: { [unowned self] in keep(\.stderr, $0) })
    failed = child.pid == nil
    let child = child!
    // Ends what is left of the group once bash exits, so a background child cannot hold the pipes.
    child.exited.then { _ in WorkspaceProcess.killGroup(child.pid) }
    child.closed.then { [self] closed in self.close(closed, marker: marker) }
  }

  private func closeFile() {
    if fd >= 0 { Darwin.close(fd) }
    fd = -1
  }

  /// Appends a chunk to the task file. The chunk that takes the file past its cap is replaced by
  /// the cap marker, and the command stops. A failed write stops the file too.
  private func tee(_ chunk: [UInt8]) {
    if fd < 0 { return }
    total += chunk.count
    let over = total > outputCap
    let bytes = over ? capMarker : chunk
    var at = 0
    while at < bytes.count {
      let n = bytes.withUnsafeBufferPointer { write(fd, $0.baseAddress! + at, bytes.count - at) }
      if n < 0 {
        closeFile()
        return
      }
      at += n
    }
    if !over { return }
    capped = true
    closeFile()
    WorkspaceProcess.killGroup(child.pid)
  }

  /// Each chunk goes to the file before capping.
  private func keep(_ stream: WritableKeyPath<(stdout: Stream, stderr: Stream), Stream>, _ chunk: [UInt8]) {
    onOutput()
    tee(chunk)
    let n = min(chunk.count, cap - streams[keyPath: stream].bytes.count)
    streams[keyPath: stream].bytes += chunk[0..<n]
    if n < chunk.count { streams[keyPath: stream].cut = true }
  }

  private func close(_ how: WorkspaceProcess.Closed, marker: String) {
    closeFile()
    done = true
    switch how {
    case .error(let code):
      error = true
      closed.resolve(Outcome(kind: 3, stdout: Array("spawn bash \(code)".utf8)))
    case .exit(let code, let signal):
      exit = (code, signal)
      let timedOut = stopped == .timedOut
      let cwd: [UInt8]? =
        timedOut || capped ? nil : FileManager.default.contents(atPath: marker).map { [UInt8]($0) }
      var flags: UInt32 = 0
      if timedOut { flags |= 1 }
      if capped { flags |= 16 }
      if streams.stdout.cut { flags |= 2 }
      if streams.stderr.cut { flags |= 4 }
      if cwd != nil { flags |= 8 }
      closed.resolve(
        Outcome(
          cwd: cwd, flags: flags, kind: code != nil ? 0 : (signal != nil ? 1 : 2),
          stderr: streams.stderr.bytes, stdout: streams.stdout.bytes,
          value: code ?? signal ?? 0))
    }
  }

  /// How a closed background command ended, as a `zw_task_end` kind and value: `jobEnd` in the
  /// native host, a stop first, then the limit, the cap, and the status.
  func end() -> (UInt32, Int32) {
    if stopped == .stopped { return (WorkspaceHost.End.stopped, 0) }
    if stopped == .expired { return (WorkspaceHost.End.expired, 0) }
    if capped { return (WorkspaceHost.End.capped, 0) }
    if error { return (WorkspaceHost.End.failed, 0) }
    if let code = exit.code { return (WorkspaceHost.End.exited, code) }
    if let signal = exit.signal { return (WorkspaceHost.End.exited, 128 + signal) }
    return (WorkspaceHost.End.failed, 0)
  }

  /// Kills the group of a command that has not closed, and records why.
  func kill(_ why: Stop) {
    // After `close` the group is gone and its id may name another group.
    if done { return }
    stopped = why
    WorkspaceProcess.killGroup(child.pid)
  }
}
