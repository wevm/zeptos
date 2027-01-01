import Foundation

/// The commands the workspace runs, as `internal/Workspace.ts` launches them on Node's
/// `child_process` and the native host on `std.process` (`bindings/zig/host/workspace.zig`): `bash -c` in
/// a new process group under `groupGuard`, with every signal at its default. One thread reads
/// both pipes with `poll` and one waits for the exit, and both deliver to an `AsyncStream`, so the
/// actor sees each stream's chunks in arrival order, as Node's `data` events arrive. iOS lets an
/// app start no process, so there every command fails to start with `ENOTSUP`.
enum WorkspaceProcess {
  /// The text every command starts with, as `groupGuard` in `internal/Workspace.ts` and
  /// `group_guard` in the native host. A sentinel in the command's group reads the pipe this
  /// process holds as stdin, and kills the group once it ends, which happens when this process
  /// ends by any signal.
  static let groupGuard =
    "if [ -p /dev/stdin ] || [ -S /dev/stdin ]; then "
    + "( { read -r _; kill -KILL 0; } 0<&0 >/dev/null 2>&1 & ); fi; exec </dev/null; "

  /// How a command closed: its code or signal, or why it could not start.
  enum Closed: Sendable {
    case exit(code: Int32?, signal: Int32?)
    case error(code: String)
  }

  /// A started command, as the `Child` of `internal/Workspace.ts`.
  @ZeptosActor final class Child {
    /// Settles once bash exited and both pipes closed.
    let closed = Future<Closed>()
    /// Settles once bash exits, before its pipes close. Never settles when it could not start.
    let exited = Future<Void>()
    /// Nil when it could not start.
    fileprivate(set) var pid: pid_t?
  }

  private enum Event: Sendable {
    case stdout([UInt8])
    case stderr([UInt8])
    case eof
    case exit(Int32)
  }

  /// Starts `bash -c script` in `cwd` in a new process group, with stdin closed to the command,
  /// and passes each chunk of stdout, and of stderr when `onStderr` is set, to its callback.
  @ZeptosActor static func launch(
    cwd: String, environment: [String], script: String,
    onStdout: @escaping @ZeptosActor ([UInt8]) -> Void,
    onStderr: (@ZeptosActor ([UInt8]) -> Void)? = nil
  ) -> Child {
    let child = Child()
    var guardPipe: [Int32] = [-1, -1]
    var outPipe: [Int32] = [-1, -1]
    var errPipe: [Int32] = [-1, -1]
    let piped =
      pipe(&guardPipe) == 0 && pipe(&outPipe) == 0 && (onStderr == nil || pipe(&errPipe) == 0)
    // The parent's ends stay out of every other child this process starts.
    for fd in [guardPipe[1], outPipe[0], errPipe[0]] where fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

    var pid: pid_t = 0
    let spawned: Int32 = {
      if !piped { return errno }
      #if !os(macOS)
        // iOS lets an app start no process, and its SDK lacks `addchdir_np`.
        return ENOTSUP
      #else
      var actions: posix_spawn_file_actions_t?
      var attributes: posix_spawnattr_t?
      posix_spawn_file_actions_init(&actions)
      posix_spawnattr_init(&attributes)
      defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
      }
      posix_spawn_file_actions_adddup2(&actions, guardPipe[0], 0)
      posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
      if errPipe[1] >= 0 {
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
      } else {
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
      }
      posix_spawn_file_actions_addchdir_np(&actions, cwd)
      // A new group, only the three descriptors above, and every signal at its default, as
      // libuv resets them for Node's children.
      var all = sigset_t()
      var none = sigset_t()
      sigfillset(&all)
      sigemptyset(&none)
      posix_spawnattr_setsigdefault(&attributes, &all)
      posix_spawnattr_setsigmask(&attributes, &none)
      posix_spawnattr_setpgroup(&attributes, 0)
      posix_spawnattr_setflags(
        &attributes,
        Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
          | POSIX_SPAWN_CLOEXEC_DEFAULT))
      let words: [String] = ["bash", "-c", groupGuard + script, "bash"]
      let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
      let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
      defer { for p in argv + envp { free(p) } }
      return posix_spawnp(&pid, "bash", &actions, &attributes, argv, envp)
      #endif
    }()
    // The child's ends belong to the child now.
    for fd in [guardPipe[0], outPipe[1], errPipe[1]] where fd >= 0 { close(fd) }
    if spawned != 0 {
      for fd in [guardPipe[1], outPipe[0], errPipe[0]] where fd >= 0 { close(fd) }
      child.closed.resolve(.error(code: errnoName(spawned)))
      return child
    }
    child.pid = pid

    let (stream, continuation) = AsyncStream<Event>.makeStream()
    let reads = [outPipe[0], errPipe[0]].filter { $0 >= 0 }
    let stdout = outPipe[0]
    let started = pid
    // At most `chunksInFlight` chunks wait for the actor, each at most 64 KiB, so a command that
    // writes faster than the actor reads blocks in its pipe instead of filling memory.
    let credits = DispatchSemaphore(value: chunksInFlight)
    Thread.detachNewThread { readPipes(reads, stdout: stdout, credits, continuation) }
    Thread.detachNewThread {
      var status: Int32 = 0
      while waitpid(started, &status, 0) < 0 && errno == EINTR {}
      continuation.yield(.exit(status))
    }
    let guardEnd = guardPipe[1]
    Task { @ZeptosActor in
      var status: Int32?
      var eof = false
      for await event in stream {
        switch event {
        case .stdout(let chunk):
          onStdout(chunk)
          credits.signal()
        case .stderr(let chunk):
          onStderr?(chunk)
          credits.signal()
        case .eof: eof = true
        case .exit(let raw):
          status = raw
          // The guard's pipe carries no bytes. Closing it after bash exits ends the group too.
          close(guardEnd)
          child.exited.resolve(())
        }
        guard let status, eof else { continue }
        continuation.finish()
        // `WIFEXITED` and `WTERMSIG` are macros Swift does not import.
        let signal = status & 0x7f
        child.closed.resolve(
          signal == 0 ? .exit(code: (status >> 8) & 0xff, signal: nil) : .exit(code: nil, signal: signal))
      }
    }
    return child
  }

  /// The chunks of one command that the reader delivers before the actor takes them.
  private static let chunksInFlight = 16

  /// Reads `fds` until each ends, and delivers every chunk, then `eof`. Each chunk takes one of
  /// `credits`, which the actor returns once it handled the chunk.
  private static func readPipes(
    _ fds: [Int32], stdout: Int32, _ credits: DispatchSemaphore,
    _ continuation: AsyncStream<Event>.Continuation
  ) {
    var open = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while !open.isEmpty {
      if poll(&open, nfds_t(open.count), -1) < 0 {
        if errno == EINTR { continue }
        break
      }
      var ended: [Int32] = []
      for entry in open where entry.revents != 0 {
        let n = buffer.withUnsafeMutableBytes { read(entry.fd, $0.baseAddress, $0.count) }
        if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        if n <= 0 {
          ended.append(entry.fd)
          continue
        }
        let chunk = Array(buffer[0..<n])
        credits.wait()
        continuation.yield(entry.fd == stdout ? .stdout(chunk) : .stderr(chunk))
      }
      for fd in ended { close(fd) }
      open.removeAll { ended.contains($0.fd) }
    }
    for entry in open { close(entry.fd) }
    continuation.yield(.eof)
  }

  /// Kills a command's process group, which is gone already when it ended.
  static func killGroup(_ pid: pid_t?) {
    guard let pid else { return }
    kill(-pid, SIGKILL)
  }

  /// The output a codex catalog command keeps, as `headTail` in `internal/Workspace.ts` and
  /// the native host's `HeadTail`: Codex CLI's `HeadTailBuffer` of 1 MiB (`codex-rs` at
  /// rust-v0.169.1). The first 512 KiB and the newest 512 KiB stay, with Codex's omission marker
  /// between them once bytes were dropped.
  struct HeadTail {
    private static let half = 512 * 1024
    private var head: [UInt8] = []
    private var tail: [[UInt8]] = []
    private var tailLength = 0
    private var omitted = 0

    mutating func push(_ chunk: [UInt8]) {
      let fits = min(chunk.count, Self.half - head.count)
      head += chunk[0..<fits]
      if fits == chunk.count { return }
      // Old tail bytes go first, then the oldest of the chunk when it alone overfills the tail.
      var rest = chunk[fits...]
      var excess = max(0, tailLength + rest.count - Self.half)
      omitted += excess
      while excess > 0 && !tail.isEmpty {
        let first = tail[0]
        if first.count <= excess {
          tail.removeFirst()
          tailLength -= first.count
          excess -= first.count
          continue
        }
        tail[0] = Array(first[excess...])
        tailLength -= excess
        excess = 0
      }
      rest = rest.dropFirst(excess)
      tail.append(Array(rest))
      tailLength += rest.count
    }

    var joined: [UInt8] {
      let marker = omitted == 0 ? [] : Array("\n... \(omitted) bytes omitted ...\n".utf8)
      return head + marker + tail.flatMap { $0 }
    }
  }

  /// Runs `bash -c script` in `cwd` to its end, as `runToEnd` in `internal/Workspace.ts`, with
  /// stdout and stderr on the same pipe (the script starts with `exec 2>&1`). Once bash exits its
  /// group is killed. Returns the kept output and the exit code, or 128 plus the signal, or the
  /// reason it could not start. An abort kills its process group.
  @ZeptosActor static func runToEnd(
    cwd: String, environment: [String], script: String, signal: AbortSignal
  ) async -> Result<(code: Int32, output: [UInt8]), FsFailure> {
    final class Capture { var buffer = HeadTail() }
    let capture = Capture()
    let child = launch(
      cwd: cwd, environment: environment, script: script,
      onStdout: { capture.buffer.push($0) })
    let token = signal.onAbort { killGroup(child.pid) }
    // Ends what is left of the group once bash exits, so a background child cannot hold the call.
    child.exited.then { _ in killGroup(child.pid) }
    let closed = await child.closed.value
    signal.removeListener(token)
    switch closed {
    case .error(let code): return .failure(FsFailure(code: code))
    case .exit(let code, let sig):
      return .success((code ?? sig.map { 128 + $0 } ?? 1, capture.buffer.joined))
    }
  }
}
