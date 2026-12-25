import CZeptos
import Foundation

/// Types of `mcp`, and the MCP servers of one session, as `internal/Mcp.ts` carries them: the
/// processes and connections live here, and the static library's MCP exports
/// (`src/mcp/wasm.zig`) render every message and header and read every answer with the code
/// `zeptos --mcp-config` runs (`src/mcp/client.zig`).
///
/// `connect` opens each server in the 2026-07-28 era and falls back to the 2025 era when the
/// server refuses `server/discover`. It then lists the server's tools, page by page. A stdio
/// server runs with the host's environment and its own `env`, and its stderr is dropped, as Codex
/// CLI drops it. A request the server sends gets `-32601`, and a line that is no JSON-RPC message
/// is skipped. A stdio server that ends on `server/discover` is started again, and one silent for
/// `probeSeconds` keeps its process. Both then open in the 2025 era. A server hears of a call that
/// its caller gave up from `notifications/cancelled`, or, in the 2026-07-28 era over HTTP, from the
/// closed response. A 2025 server over HTTP that forgot its session gets a new one, and each call it
/// refused with 404 is sent once more.
///
/// A call sends the input as `JSON.text` writes it, as TypeScript sends `JSON.stringify`, and a
/// deadline here bounds only the messages that open a server, since the client's
/// `deadlines.toolMs` ends a call through its signal. iOS lets an app start no process, so there a
/// stdio server fails with `connect-failed`.
public enum Mcp {
  /// The most bytes one message holds, `max_message_bytes` in `src/host/mcp.zig`.
  static let maxMessageBytes = 8 << 20
  /// The most pages of `tools/list` one server sends, `max_pages`.
  static let maxPages = 64
  /// The most tools a session offers, `max_tools`.
  static let maxTools = 1024
  /// The most servers a session opens, `max_servers`.
  static let maxServers = 32
  /// The deadline of each message that opens a server, `default_open_ms`.
  static let openSeconds = 300.0
  /// The deadline of the notice of a given up call over HTTP, `post_notice_ms`.
  static let postNoticeSeconds = 2.0
  /// The longest wait for a stdio server's answer to `server/discover`, `probe_ms`.
  static let probeSeconds = 60.0
  /// How long an exited server's stdout may still deliver an answer.
  static let exitSeconds = 0.1
  /// How long a server has to exit before it is killed, `stop_ms`.
  static let stopSeconds = 2.0

  /// The options of `mcp`.
  public struct Options: Sendable {
    /// The servers, each with a name unique among them, made of `[A-Za-z0-9_-]`.
    public var servers: [Server]

    /// Creates the options.
    public init(servers: [Server]) { self.servers = servers }
  }

  /// How to reach one server: a command to start, or a URL to POST to.
  public struct Server: Sendable {
    /// The arguments of `command`.
    public var args: [String]?
    /// The program a stdio server runs.
    public var command: String?
    /// Variables the stdio server gets besides the host's.
    public var env: [String: String]?
    /// Headers each HTTP request sends besides the protocol's, such as `authorization`.
    public var headers: [String: String]?
    /// The name the model's tool names carry: `[A-Za-z0-9_-]`, at most 64 bytes.
    public var name: String
    /// The endpoint of a Streamable HTTP server.
    public var url: String?

    /// Creates a server.
    public init(
      args: [String]? = nil, command: String? = nil, env: [String: String]? = nil,
      headers: [String: String]? = nil, name: String, url: String? = nil
    ) {
      self.args = args
      self.command = command
      self.env = env
      self.headers = headers
      self.name = name
      self.url = url
    }
  }

  /// Thrown when a server cannot start, refuses both eras, or lists tools the session cannot
  /// offer.
  public struct ConnectError: ZeptosError {
    public let name = "Mcp.ConnectError"
    public let shortMessage = "The MCP servers could not be opened."
    /// Why the servers could not be opened, as the native host's error set names it:
    /// `cancelled`, `connect-failed`, `invalid-message`, `invalid-server`, `out-of-memory`,
    /// `server-refused`, `timed-out`, `too-many-tools`, or `tool-name-collision`.
    public let reason: String
    public var details: String { reason }

    init(_ reason: String) { self.reason = reason }
  }

  /// The era of the messages: 0 for 2026-07-28, 1 for 2025.
  typealias Era = UInt32

  /// One message a server sent, as `zm_read` reads it.
  struct Message {
    var error: (code: Int, message: String)?
    var id: Int?
    var method: String?
    /// The `result` member's bytes as the server wrote them, or nil.
    var result: String?
  }

  /// The tool call of a `tools/call` request.
  struct Call {
    var arguments: String
    var name: String
    var schema: String
    /// The notice that the caller gave the call up.
    var withdrawal = ""
  }

  /// One tool of a `tools/list` page, with the server's own name for it in `tool`.
  struct PageTool {
    var description: String
    var inputSchema: JSON
    /// An `x-mcp-header` breaks the specification's rules, so a modern HTTP client drops the tool.
    var invalidHeaders: Bool
    var name: String
    var tool: String
  }

  /// One way to exchange messages with a server.
  @ZeptosActor protocol Channel: AnyObject {
    func close()
    /// Sends a notification.
    func notify(_ body: String, method: String, signal: AbortSignal) async throws
    /// Sends request `id` and returns its response, or nil when the server refused it. A `call` that
    /// its caller gives up sends the server the call's `withdrawal`.
    func request(body: String, call: Call?, id: Int, method: String, signal: AbortSignal?)
      async throws -> Message?
  }

  /// The method of the notice that a call is over.
  static let withdrawn = "notifications/cancelled"

  /// The ids of one server's requests, which its connection and its channel share.
  @ZeptosActor final class RequestIds {
    private var next = 1

    func take() -> Int {
      defer { next += 1 }
      return next
    }
  }

  /// One open server.
  @ZeptosActor final class Connection {
    let name: String
    /// Replaced when a server that ended on discovery is started again.
    var channel: any Channel
    var era: Era = 0
    let ids: RequestIds
    var instructions = ""
    var tools: [PageTool] = []

    init(name: String, channel: any Channel, ids: RequestIds) {
      self.name = name
      self.channel = channel
      self.ids = ids
    }

    /// Sends a request in the server's era and returns its response, or nil when the server
    /// refused it. A refusal of discovery leads to the 2025 era.
    func send(
      _ method: String, call: Call? = nil, cursor: String? = nil, signal: AbortSignal? = nil
    )
      async throws -> Message?
    {
      let id = ids.take()
      let params: UInt32 = {
        if call != nil { return 3 }
        if method == "initialize" { return 1 }
        if cursor != nil { return 2 }
        return 0
      }()
      let body = try Bridge.message(
        era: era, id: Int64(id), method: method, params: params,
        a: call?.name ?? cursor ?? "", b: call?.arguments ?? "")
      let message = try await {
        // Only a tool call has a signal of its own.
        if var call {
          call.withdrawal = try Bridge.message(
            era: era, id: -1, method: Mcp.withdrawn, params: 4, a: "\(id)", b: "")
          return try await channel.request(
            body: body, call: call, id: id, method: method, signal: signal)
        }
        let probe = method == "server/discover" && channel is Stdio
        return try await Mcp.within(probe ? Mcp.probeSeconds : Mcp.openSeconds) { signal in
          try await channel.request(body: body, call: nil, id: id, method: method, signal: signal)
        }
      }()
      guard let message else { return nil }
      if method == "server/discover" && message.result == nil { return nil }
      return message
    }
  }

  /// Runs `body` with a signal that aborts after `seconds`, and throws `timed-out` once it did.
  @ZeptosActor static func within<Value>(
    _ seconds: Double, _ body: @ZeptosActor (AbortSignal) async throws -> Value
  ) async throws -> Value {
    let deadline = AbortController()
    let timer = Task { @ZeptosActor in
      try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
      deadline.abort()
    }
    defer { timer.cancel() }
    do {
      return try await body(deadline.signal)
    } catch let error as ConnectError {
      throw error.reason == "cancelled" ? ConnectError("timed-out") : error
    }
  }

  /// The servers of one session.
  @ZeptosActor final class Servers {
    struct Entry {
      let connection: Connection
      let tool: Plugin.Tool
      let schema: String
      let serverTool: String
    }

    let connections: [Connection]
    let entries: [Entry]

    init(connections: [Connection], entries: [Entry]) {
      self.connections = connections
      self.entries = entries
    }

    /// Each server's name and instructions, in config order.
    var servers: [Plugin.McpServer] {
      connections.map { Plugin.McpServer(instructions: $0.instructions, name: $0.name) }
    }

    /// Stops every stdio server.
    func close() { for c in connections { c.channel.close() } }

    /// Calls the tool the model names `name`, and returns the server's `CallToolResult` text.
    func call(name: String, input: JSON, signal: AbortSignal) async throws -> String {
      guard let found = entries.first(where: { $0.tool.name == name }) else {
        throw BaseError("No MCP tool named \(name) is available.")
      }
      let c = found.connection
      let arguments = input == .null ? "{}" : input.text
      let message: Message
      do {
        guard
          let answered = try await c.send(
            "tools/call",
            call: Call(arguments: arguments, name: found.serverTool, schema: found.schema),
            signal: signal)
        else { throw ConnectError("server-refused") }
        message = answered
      } catch {
        let reason = (error as? ConnectError)?.reason ?? "connect-failed"
        throw BaseError("The MCP server \(c.name) failed: \(reason).")
      }
      if let error = message.error { throw BaseError("MCP error \(error.code): \(error.message)") }
      guard let result = message.result else {
        throw BaseError("The MCP server \(c.name) sent no result.")
      }
      return result
    }
  }

  /// Opens every server and lists its tools. Throws `ConnectError`.
  @ZeptosActor static func connect(_ servers: [Server]) async throws -> Servers {
    if servers.count > maxServers { throw ConnectError("invalid-server") }
    var connections: [Connection] = []
    do {
      for server in servers {
        if !Bridge.validServer(server.name) { throw ConnectError("invalid-server") }
        if connections.contains(where: { $0.name == server.name }) {
          throw ConnectError("invalid-server")
        }
        connections.append(try await open(server))
      }
    } catch {
      for c in connections { c.channel.close() }
      throw error
    }

    var entries: [Servers.Entry] = []
    var names = Set<String>()
    for connection in connections {
      for tool in connection.tools {
        let reason: String? =
          entries.count == maxTools
          ? "too-many-tools" : names.contains(tool.name) ? "tool-name-collision" : nil
        if let reason {
          for c in connections { c.channel.close() }
          throw ConnectError(reason)
        }
        names.insert(tool.name)
        entries.append(
          Servers.Entry(
            connection: connection,
            tool: Plugin.Tool(
              description: tool.description, inputSchema: tool.inputSchema, name: tool.name,
              server: connection.name),
            schema: tool.inputSchema.text, serverTool: tool.tool))
      }
    }
    return Servers(connections: connections, entries: entries)
  }

  /// Opens `server`: the channel, the handshake with its fallback, and the tool pages.
  @ZeptosActor private static func open(_ server: Server) async throws -> Connection {
    let ids = RequestIds()
    let connection = Connection(name: server.name, channel: try start(server, ids), ids: ids)
    do {
      if let discovered = try await discover(server, connection), let result = discovered.result {
        connection.instructions = try Bridge.instructions(result)
      } else {
        connection.era = 1
        guard let opened = try await connection.send("initialize"), let result = opened.result
        else { throw ConnectError("server-refused") }
        let method = "notifications/initialized"
        let notice = try Bridge.message(era: 1, id: -1, method: method, params: 0, a: "", b: "")
        try await within(openSeconds) { signal in
          try await connection.channel.notify(notice, method: method, signal: signal)
        }
        connection.instructions = try Bridge.instructions(result)
      }

      var cursor: String?
      for page in 0...maxPages {
        if page == maxPages { throw ConnectError("too-many-tools") }
        guard let listed = try await connection.send("tools/list", cursor: cursor),
          let result = listed.result
        else { throw ConnectError("server-refused") }
        let read = try Bridge.tools(server: server.name, result: result)
        if connection.tools.count + read.tools.count > maxTools {
          throw ConnectError("too-many-tools")
        }
        let mirrors = server.url != nil && connection.era == 0
        connection.tools += read.tools.filter { !mirrors || !$0.invalidHeaders }
        guard let next = read.next else { break }
        cursor = next
      }
      return connection
    } catch {
      connection.channel.close()
      throw error
    }
  }

  @ZeptosActor private static func start(_ server: Server, _ ids: RequestIds) throws
    -> any Channel
  {
    if let command = server.command, server.url == nil {
      return Stdio(command: command, args: server.args ?? [], env: server.env ?? [:])
    }
    if let url = server.url, server.command == nil {
      let headers = server.headers ?? [:]
      if !headers.allSatisfy({ isHeader($0.key, $0.value) }) { throw ConnectError("invalid-server") }
      return Http(url: url, headers: headers, ids: ids)
    }
    throw ConnectError("invalid-server")
  }

  /// Asks a server for the 2026-07-28 era. Nil leads to the 2025 era: a refusal, or a stdio server
  /// that ended, which is started again, or stayed silent.
  @ZeptosActor private static func discover(_ server: Server, _ connection: Connection) async throws
    -> Message?
  {
    do {
      return try await connection.send("server/discover")
    } catch let error as ConnectError where server.command != nil {
      if error.reason == "timed-out" { return nil }
      if error.reason != "connect-failed" { throw error }
      connection.channel.close()
      connection.channel = try start(server, connection.ids)
      return nil
    }
  }

  /// Whether HTTP can carry the header, as `fetch` and the native host check it: a token for its
  /// name, and a value without a control character.
  static func isHeader(_ name: String, _ value: String) -> Bool {
    let symbols = Set("!#$%&'*+-.^_`|~".utf8)
    let token = name.utf8.allSatisfy { c in
      symbols.contains(c) || (0x30...0x39).contains(c) || (0x41...0x5a).contains(c)
        || (0x61...0x7a).contains(c)
    }
    let printable = value.utf8.allSatisfy { $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7f) }
    return !name.isEmpty && token && printable
  }

  /// A stdio server: newline-delimited JSON-RPC on the stdin and stdout of a child process.
  @ZeptosActor final class Stdio: Channel {
    private var pid: pid_t = 0
    private var stdin: Int32 = -1
    private var failure: ConnectError?
    // The responses each pending request waits for, by id.
    private var pending: [Int: CheckedContinuation<Message, Error>] = [:]
    private var buffered: [UInt8] = []
    // Writes run here in order, so a server that stops reading blocks this queue, not the actor.
    private let writes = DispatchQueue(label: "zeptos.mcp.stdin")
    // Bytes handed to `writes` and not yet written. A server that never reads its stdin fails
    // the channel at `maxQueuedBytes` instead of filling memory with replies.
    private var queued = 0
    private static let maxQueuedBytes = 2 * maxMessageBytes

    init(command: String, args: [String], env: [String: String]) {
      var environment = ProcessInfo.processInfo.environment
      for (key, value) in env { environment[key] = value }
      var inPipe: [Int32] = [-1, -1]
      var outPipe: [Int32] = [-1, -1]
      guard pipe(&inPipe) == 0, pipe(&outPipe) == 0 else {
        for fd in inPipe + outPipe where fd >= 0 { Darwin.close(fd) }
        failure = ConnectError("connect-failed")
        return
      }
      // The parent's ends stay out of every other child, and a write to a server that exited
      // fails with EPIPE instead of a signal.
      for fd in [inPipe[1], outPipe[0]] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
      _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
      var pid: pid_t = 0
      let spawned: Int32 = {
        #if !os(macOS)
          return ENOTSUP
        #else
          var actions: posix_spawn_file_actions_t?
          posix_spawn_file_actions_init(&actions)
          defer { posix_spawn_file_actions_destroy(&actions) }
          posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
          posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
          posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
          var attributes: posix_spawnattr_t?
          posix_spawnattr_init(&attributes)
          defer { posix_spawnattr_destroy(&attributes) }
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
          let argv: [UnsafeMutablePointer<CChar>?] = ([command] + args).map { strdup($0) } + [nil]
          let envp: [UnsafeMutablePointer<CChar>?] =
            environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
          defer { for p in argv + envp { free(p) } }
          let program = Stdio.resolve(command, path: environment["PATH"])
          return posix_spawn(&pid, program, &actions, &attributes, argv, envp)
        #endif
      }()
      Darwin.close(inPipe[0])
      Darwin.close(outPipe[1])
      if spawned != 0 {
        Darwin.close(inPipe[1])
        Darwin.close(outPipe[0])
        failure = ConnectError("connect-failed")
        return
      }
      self.pid = pid
      stdin = inPipe[1]

      let (stream, continuation) = AsyncStream<Event>.makeStream()
      let stdout = outPipe[0]
      // At most `chunksInFlight` chunks of 64 KiB wait for the actor, so a server that writes
      // faster than the actor reads blocks in its pipe instead of filling memory.
      let credits = DispatchSemaphore(value: Stdio.chunksInFlight)
      Thread.detachNewThread {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
          let n = buffer.withUnsafeMutableBytes { read(stdout, $0.baseAddress, $0.count) }
          if n < 0 && errno == EINTR { continue }
          if n <= 0 { break }
          credits.wait()
          continuation.yield(.chunk(Array(buffer[0..<n])))
        }
        Darwin.close(stdout)
        continuation.yield(.eof)
      }
      // The exit fails what waits, as TypeScript fails on the child's `exit`, even while a
      // descendant still holds stdout open.
      let started = pid
      Thread.detachNewThread {
        var status: Int32 = 0
        while waitpid(started, &status, 0) < 0 && errno == EINTR {}
        continuation.yield(.exit)
      }
      Task { @ZeptosActor [weak self] in
        var ended = 0
        for await event in stream {
          switch event {
          case let .chunk(chunk):
            self?.receive(chunk)
            credits.signal()
          case .eof:
            // The last line may lack its line break.
            self?.finish()
            ended += 1
          case .exit:
            // The process is reaped, so its pid may name another process now. The pipe may still
            // hold an answer. A descendant can keep it open for good, so the wait is short.
            self?.pid = 0
            ended += 1
            Task { @ZeptosActor in
              try? await Task.sleep(nanoseconds: UInt64(Mcp.exitSeconds * 1e9))
              self?.fail("connect-failed")
            }
          }
          if ended == 2 { continuation.finish() }
        }
      }
    }

    /// The chunks of stdout that the reader delivers before the actor takes them.
    private static let chunksInFlight = 16

    private enum Event: Sendable {
      case chunk([UInt8])
      case eof
      case exit
    }

    /// The executable `command` names, searched in the server's own `PATH`, as Node's `spawn`
    /// searches the environment it passes. A name that no directory holds stays as it is, so the
    /// spawn fails.
    nonisolated static func resolve(_ command: String, path: String?) -> String {
      if command.contains("/") { return command }
      for dir in (path ?? "/usr/bin:/bin").split(separator: ":") {
        let candidate = "\(dir)/\(command)"
        if access(candidate, X_OK) == 0 { return candidate }
      }
      return command
    }

    private func receive(_ chunk: [UInt8]) {
      // A failed channel keeps nothing more of what the server writes.
      if failure != nil {
        buffered = []
        return
      }
      buffered += chunk
      while let end = buffered.firstIndex(of: 0x0a) {
        var line = Array(buffered[..<end])
        buffered.removeSubrange(...end)
        if line.last == 0x0d { line.removeLast() }
        if !line.isEmpty { handle(line) }
      }
      if buffered.count > maxMessageBytes {
        buffered = []
        fail("invalid-message")
      }
    }

    /// The end of stdout, after which no answer comes.
    private func finish() {
      if failure == nil && !buffered.isEmpty { handle(buffered) }
      buffered = []
      fail("connect-failed")
    }

    private func handle(_ line: [UInt8]) {
      guard let message = Bridge.read(line) else { return }
      if message.method != nil {
        if let id = message.id {
          try? write(
            "{\"jsonrpc\":\"2.0\",\"id\":\(id),"
              + "\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}"
          )
        }
        return
      }
      guard let id = message.id, let waiting = pending.removeValue(forKey: id) else { return }
      waiting.resume(returning: message)
    }

    private func fail(_ reason: String) {
      let error = failure ?? ConnectError(reason)
      failure = error
      let waiting = pending
      pending = [:]
      for (_, continuation) in waiting { continuation.resume(throwing: error) }
    }

    private func write(_ line: String) throws {
      if let failure { throw failure }
      let bytes = Array((line + "\n").utf8)
      if queued + bytes.count > Stdio.maxQueuedBytes {
        fail("connect-failed")
        throw failure ?? ConnectError("connect-failed")
      }
      queued += bytes.count
      let fd = stdin
      writes.async { [weak self] in
        var offset = 0
        while offset < bytes.count {
          let n = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
          if n < 0 && errno == EINTR { continue }
          if n <= 0 { break }
          offset += n
        }
        let written = offset == bytes.count
        Task { @ZeptosActor in
          self?.queued -= bytes.count
          if !written { self?.fail("connect-failed") }
        }
      }
    }

    func close() {
      fail("connect-failed")
      // Closing stdin asks the server to exit, and the signal ends one that does not, which also
      // ends a write blocked on its pipe. The queue closes stdin after the writes before it.
      let fd = stdin
      if fd >= 0 { writes.async { _ = Darwin.close(fd) } }
      stdin = -1
      if pid == 0 { return }
      kill(pid, SIGTERM)
      // `pid` turns 0 once the process is reaped. This task holds the channel until then.
      Task { @ZeptosActor in
        try? await Task.sleep(nanoseconds: UInt64(Mcp.stopSeconds * 1e9))
        if pid > 0 { kill(pid, SIGKILL) }
      }
    }

    func notify(_ body: String, method: String, signal: AbortSignal) async throws {
      try write(body)
    }

    func request(body: String, call: Call?, id: Int, method: String, signal: AbortSignal?)
      async throws -> Message?
    {
      if let failure { throw failure }
      if signal?.aborted == true { throw ConnectError("cancelled") }
      return try await withCheckedThrowingContinuation { continuation in
        pending[id] = continuation
        signal?.onAbort { [weak self] in
          guard let waiting = self?.pending.removeValue(forKey: id) else { return }
          waiting.resume(throwing: ConnectError("cancelled"))
          if let call { try? self?.write(call.withdrawal) }
        }
        // A failed write fails every pending request, this one with it.
        try? write(body)
      }
    }
  }

  /// A Streamable HTTP server: one POST a message, answered with JSON or an event stream.
  @ZeptosActor final class Http: Channel {
    private let url: String
    private let headers: [String: String]
    // The legacy session the server named, which each later request names.
    private var session = ""
    private var era: Era = 0
    private let ids: RequestIds
    // The call that replaces a forgotten session.
    private var renewing: Task<String, Error>?

    init(url: String, headers: [String: String], ids: RequestIds) {
      self.url = url
      self.headers = headers
      self.ids = ids
    }

    private struct Posted {
      let contentType: String
      let session: String
      let status: Int
      let text: String
    }

    private func post(
      body: String, call: Call? = nil, method: String, session: String, signal: AbortSignal?
    ) async throws -> Posted {
      // The era follows the messages: an `initialize` and everything after it are the 2025 era's.
      if method == "initialize" { era = 1 }
      var sent = Headers([("content-type", "application/json")])
      let protocolHeaders = try Bridge.headers(
        era: era, method: method, session: session, call: call)
      for (name, value) in protocolHeaders { sent.set(name, value) }
      for (name, value) in headers.sorted(by: { $0.key < $1.key }) { sent.set(name, value) }
      let abort = signal ?? AbortSignal()
      let response: Transport.Response
      var bytes: [UInt8] = []
      do {
        response = try await HTTP.send(
          Transport.Request(
            body: Array(body.utf8), headers: sent, method: "POST", session: "", signal: abort,
            url: url))
        // The signal also cancels the body, which may arrive long after the head.
        let body = response.body
        let token = abort.onAbort { body?.cancel() }
        // A body left before its end is cancelled, so its connection closes.
        var read = false
        defer {
          abort.removeListener(token)
          if !read { body?.cancel() }
        }
        while let chunk = try await body?.read() {
          bytes += chunk
          if bytes.count > maxMessageBytes { throw ConnectError("invalid-message") }
        }
        read = true
        if abort.aborted { throw ConnectError("cancelled") }
      } catch let error as ConnectError {
        throw error
      } catch {
        throw ConnectError(abort.aborted ? "cancelled" : "connect-failed")
      }
      return Posted(
        contentType: response.headers.get("content-type") ?? "",
        session: response.headers.get("mcp-session-id") ?? "", status: response.status,
        text: String(decoding: bytes, as: UTF8.self))
    }

    func close() {}

    func notify(_ body: String, method: String, signal: AbortSignal) async throws {
      _ = try await post(body: body, method: method, session: session, signal: signal)
    }

    func request(body: String, call: Call?, id: Int, method: String, signal: AbortSignal?)
      async throws -> Message?
    {
      let named = session
      var answer = try await send(
        body: body, call: call, method: method, session: named, signal: signal)
      if answer.status == 404 && era == 1 && !named.isEmpty {
        let renewed = try await renew(named, signal)
        answer = try await send(
          body: body, call: call, method: method, session: renewed, signal: signal)
      }
      // `initialize` names the session. A late answer of a forgotten one would bring its name back.
      if named.isEmpty { session = answer.session }
      if let message = answerTo(id, answer) { return message }
      // A refusal without a JSON-RPC body, such as the legacy server's HTTP 400 to discovery.
      if answer.status >= 400 { return nil }
      throw ConnectError("invalid-message")
    }

    /// Sends a request, and tells the server when the caller gives a call up.
    private func send(
      body: String, call: Call?, method: String, session: String, signal: AbortSignal?
    ) async throws -> Posted {
      do {
        return try await post(
          body: body, call: call, method: method, session: session, signal: signal)
      } catch {
        // A 2026-07-28 server takes the closed response as the cancel. An older one works on.
        if let call, era == 1 { withdraw(call, session) }
        throw error
      }
    }

    /// Posts the notice of a given up call, beside the calls that go on.
    private func withdraw(_ call: Call, _ session: String) {
      Task { @ZeptosActor in
        try? await Mcp.within(Mcp.postNoticeSeconds) { signal in
          _ = try await self.post(
            body: call.withdrawal, method: Mcp.withdrawn, session: session, signal: signal)
        }
      }
    }

    private func answerTo(_ id: Int, _ answer: Posted) -> Message? {
      for bytes in Bridge.body(contentType: answer.contentType, body: answer.text) {
        if let message = Bridge.read(Array(bytes.utf8)), message.id == id { return message }
      }
      return nil
    }

    /// Opens a session in place of `forgotten` and returns its name. A call that waited for another
    /// one's renewal takes that session. The old name stays until the new session is open.
    private func renew(_ forgotten: String, _ signal: AbortSignal?) async throws -> String {
      while let running = renewing { try await wait(running, signal) }
      if session != forgotten { return session }
      let opening = Task { @ZeptosActor in
        defer { renewing = nil }
        let id = ids.take()
        let body = try Bridge.message(
          era: 1, id: Int64(id), method: "initialize", params: 1, a: "", b: "")
        let opened = try await post(
          body: body, method: "initialize", session: "", signal: signal)
        if answerTo(id, opened)?.result == nil || opened.session.isEmpty {
          throw ConnectError("server-refused")
        }
        let method = "notifications/initialized"
        let notice = try Bridge.message(era: 1, id: -1, method: method, params: 0, a: "", b: "")
        _ = try await post(body: notice, method: method, session: opened.session, signal: signal)
        session = opened.session
        return session
      }
      renewing = opening
      return try await opening.value
    }

    /// Waits for `running` to end, or throws once `signal` aborts.
    private func wait(_ running: Task<String, Error>, _ signal: AbortSignal?) async throws {
      if signal?.aborted == true { throw ConnectError("cancelled") }
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        var waiting: CheckedContinuation<Void, Error>? = continuation
        let token = signal?.onAbort {
          waiting?.resume(throwing: ConnectError("cancelled"))
          waiting = nil
        }
        Task { @ZeptosActor in
          _ = try? await running.value
          if let token { signal?.removeListener(token) }
          waiting?.resume()
          waiting = nil
        }
      }
    }
  }

  /// The calls into the library, each passing its strings in and copying its result out.
  enum Bridge {
    /// Runs `body` on the bytes of each of `texts` in order, as pointer and length pairs.
    private static func with<Value>(
      _ texts: [[UInt8]], _ body: ([(UnsafePointer<UInt8>?, UInt32)]) -> Value
    ) -> Value {
      // One buffer holds every text, so one pointer outlives them all.
      let joined = texts.flatMap { $0 }
      return joined.withUnsafeBufferPointer { buffer in
        var offset = 0
        let pairs = texts.map { text -> (UnsafePointer<UInt8>?, UInt32) in
          defer { offset += text.count }
          return (text.isEmpty ? nil : buffer.baseAddress.map { $0 + offset }, UInt32(text.count))
        }
        return body(pairs)
      }
    }

    /// The result's text, freed, or nil for a null result.
    private static func take(_ result: OpaquePointer?) -> String? {
      guard let result else { return nil }
      defer { zm_result_free(result) }
      let len = Int(zm_result_len(result))
      if len == 0 { return "" }
      let bytes = UnsafeBufferPointer(start: zm_result_ptr(result), count: len)
      return String(decoding: bytes, as: UTF8.self)
    }

    static func message(era: Era, id: Int64, method: String, params: UInt32, a: String, b: String)
      throws -> String
    {
      let text = with([Array(method.utf8), Array(a.utf8), Array(b.utf8)]) { p in
        take(zm_message(era, id, p[0].0, p[0].1, params, p[1].0, p[1].1, p[2].0, p[2].1))
      }
      guard let text else { throw ConnectError("out-of-memory") }
      return text
    }

    static func headers(era: Era, method: String, session: String, call: Call?) throws
      -> [(String, String)]
    {
      let texts = [method, session, call?.name ?? "", call?.arguments ?? "", call?.schema ?? ""]
      let text = with(texts.map { Array($0.utf8) }) { p in
        take(
          zm_headers(
            era, p[0].0, p[0].1, p[1].0, p[1].1, call == nil ? 0 : 1, p[2].0, p[2].1, p[3].0,
            p[3].1, p[4].0, p[4].1))
      }
      guard let text, let pairs = (try? JSON.parse(text))?.array else {
        throw ConnectError("out-of-memory")
      }
      return pairs.compactMap { pair in
        guard let name = pair[0]?.string, let value = pair[1]?.string else { return nil }
        return (name, value)
      }
    }

    static func instructions(_ result: String) throws -> String {
      guard let text = with([Array(result.utf8)], { p in take(zm_instructions(p[0].0, p[0].1)) })
      else { throw ConnectError("invalid-message") }
      return text
    }

    static func body(contentType: String, body: String) -> [String] {
      let text = with([Array(contentType.utf8), Array(body.utf8)]) { p in
        take(zm_body(p[0].0, p[0].1, p[1].0, p[1].1))
      }
      guard let text, let items = (try? JSON.parse(text))?.array else { return [] }
      return items.compactMap(\.string)
    }

    static func read(_ bytes: [UInt8]) -> Message? {
      guard let text = with([bytes], { p in take(zm_read(p[0].0, p[0].1)) }),
        let end = text.firstIndex(of: "\n"),
        let head = try? JSON.parse(String(text[..<end]))
      else { return nil }
      let error = head["error"].flatMap { e -> (code: Int, message: String)? in
        guard let code = exact(e["code"]), let message = e["message"]?.string else { return nil }
        return (code, message)
      }
      return Message(
        error: error, id: exact(head["id"]), method: head["method"]?.string,
        result: head["result"]?.bool == true ? String(text[text.index(after: end)...]) : nil)
    }

    /// The integer a server sent, or nil when it is no integer an `Int` holds, such as 2^63,
    /// which `Int(Double)` traps on.
    private static func exact(_ value: JSON?) -> Int? {
      value?.number.flatMap { Int(exactly: $0) }
    }

    static func tools(server: String, result: String) throws -> (next: String?, tools: [PageTool])
    {
      let text = with([Array(server.utf8), Array(result.utf8)]) { p in
        take(zm_tools(p[0].0, p[0].1, p[1].0, p[1].1))
      }
      guard let text, let page = try? JSON.parse(text), let listed = page["tools"]?.array else {
        throw ConnectError("invalid-message")
      }
      let tools = listed.map { tool in
        PageTool(
          description: tool["description"]?.string ?? "",
          inputSchema: tool["inputSchema"] ?? .object([]),
          invalidHeaders: tool["invalidHeaders"]?.bool == true,
          name: tool["name"]?.string ?? "", tool: tool["tool"]?.string ?? "")
      }
      return (page["next"]?.string, tools)
    }

    static func validServer(_ name: String) -> Bool {
      with([Array(name.utf8)]) { p in zm_valid_server(p[0].0, p[0].1) == 1 }
    }
  }
}

/// MCP servers, as `mcp()` in `zeptos/plugins`: a plugin that opens `options.servers` for each
/// session and offers their tools, each named `mcp__<server>__<tool>`, so the harness frames each
/// result as Claude Code or Codex CLI frames it. A server is a `command` to start over stdin and
/// stdout, or a Streamable HTTP `url`. The session tries the 2026-07-28 protocol and falls back to
/// the 2025 one. A stdio server needs a host that may start processes, such as macOS, and stops
/// when its session closes. A server that cannot open fails the session's creation with
/// `Mcp.ConnectError`.
public func mcp(_ options: Mcp.Options) -> Plugin {
  // Each open session's servers, by the session instance, since a session created twice with
  // one id closes the instance that lost while the other keeps its servers.
  final class Opened: @unchecked Sendable { var servers: [ObjectIdentifier: Mcp.Servers] = [:] }
  let opened = Opened()
  return Plugin.from(
    id: "mcp",
    config: { context in
      let servers = try await Mcp.connect(options.servers)
      // The listener holds the key, not the session, which holds the listener.
      let id = ObjectIdentifier(context.session)
      opened.servers[id] = servers
      context.session.on(.status) { status in
        guard status == .closed else { return }
        servers.close()
        opened.servers[id] = nil
      }
      return Plugin.Configuration(servers: servers.servers, tools: servers.entries.map(\.tool))
    },
    ops: Plugin.Ops(tool: { context, call in
      guard let servers = opened.servers[ObjectIdentifier(context.session)] else {
        throw BaseError("No MCP tool named \(call.name) is available.")
      }
      return .text(try await servers.call(name: call.name, input: call.input, signal: call.signal))
    }))
}
