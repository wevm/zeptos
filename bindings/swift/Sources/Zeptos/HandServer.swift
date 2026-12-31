import CZeptos
import CryptoKit
import Foundation
import Network

/// A hand: serves tool calls from a brain, as `zeptos hand` does (`src/host/hand_server.zig`) and as
/// `HandServer` in `zeptos/hand` does. It listens for one brain at a time on a loopback
/// WebSocket, with the bearer in the upgrade, or serves one brain one JSON frame a line on stdin
/// and stdout. Each `Call` runs on the workspace's tools in `root`, the codex tools
/// (`exec_command`, `apply_patch`) as the codex harness runs them and the rest as the claude
/// harness does. What each frame asks, the retained replies, selected tools, the frame limit,
/// the reply forms, and pricing are decided by the static library's hand server exports
/// (`src/hand/server_wasm.zig`), the Zig code `zeptos hand` runs. The brain runs Code Mode and sends
/// individual workspace calls. The listener runs on macOS and iOS, and the tools need a host
/// that may start processes, such as macOS.
///
/// Differences from `zeptos hand`, as TypeScript's: a canceled codex command's process group gets
/// SIGKILL, and each brain's end is a `session` event with a typed outcome. Differences the
/// language forces: `closed` is an async property where TypeScript holds a promise.
@ZeptosActor public final class HandServer: Emitter<HandServer.EventMap> {
  /// The events of a hand server.
  public enum EventMap {}

  /// How a brain's connection ended, as `zeptos hand` names it: the brain closed it, lacked the
  /// token, dropped, or answered no heartbeat ping.
  public enum Outcome: String, Sendable { case closed, dropped, refused, unresponsive }

  /// A brain's connection ended, with why.
  public struct Ended: Sendable, Equatable {
    public let outcome: Outcome
  }

  /// The address a listener bound.
  public struct Address: Sendable, Equatable {
    public let host: String
    public let port: Int
  }

  /// The options of `create`.
  public struct CreateOptions: Sendable {
    /// Accept `Execute` and `Wait` from older brains. If false, the catalog advertises
    /// `tools_only`. Current brains run their own cells, and the scripts of `cells: .hand` need
    /// `zeptos hand`. @default true
    public var cells: Bool?
    /// The heartbeat period: a ping each period, and a brain silent for a whole period drops.
    /// @default 20_000
    public var heartbeatMs: Double?
    /// `IP:PORT` to listen on, loopback only, as a plaintext listener must be. Port 0 picks a
    /// free one, which `address` names. Set exactly one of `listen` and `stdio`.
    public var listen: String?
    /// The hand's name, which its catalog advertises and its background tasks' directory takes.
    /// @default 'zeptos'
    public var name: String?
    /// A pricing rules file's text, which charges for the operations it prices, as
    /// `zeptos hand --pricing FILE` does.
    public var pricing: String?
    /// The directory the tools run in. @default the working directory
    public var root: String?
    /// Serve one brain on stdin and stdout, one frame a line, until it closes its end.
    public var stdio: Bool?
    /// The bearer a brain sends in the upgrade. Required with `listen`.
    public var token: String?

    /// Creates the options.
    public init(
      cells: Bool? = nil, heartbeatMs: Double? = nil, listen: String? = nil, name: String? = nil,
      pricing: String? = nil, root: String? = nil, stdio: Bool? = nil, token: String? = nil
    ) {
      self.cells = cells
      self.heartbeatMs = heartbeatMs
      self.listen = listen
      self.name = name
      self.pricing = pricing
      self.root = root
      self.stdio = stdio
      self.token = token
    }
  }

  /// The address the listener bound, so a `listen` port of 0 names a free one. Nil on stdio.
  public internal(set) var address: Address?
  private let ended = Future<Void>()
  var stop: @ZeptosActor () async -> Void = {}

  private override init() { super.init() }

  /// Returns once the server ends: after `close`, or on stdio once the brain closes its end.
  public var closed: Void {
    get async { await ended.value }
  }

  /// Stops listening, ends the brain's connection and its calls, and stops background tasks.
  public func close() async { await stop() }

  /// Starts a hand that serves brains, such as a session with the `hand()` plugin or
  /// `zeptos exec --runner-connect`, as `zeptos hand --listen` or `zeptos hand --stdio` does. Throws
  /// `InvalidOptionError` for options `zeptos hand` refuses, and `ListenError` when the address
  /// cannot be bound.
  public static func create(_ options: CreateOptions) async throws -> HandServer {
    let stdio = options.stdio == true
    if stdio == (options.listen != nil) { throw InvalidOptionError(reason: .listenOrStdio) }
    let address = try options.listen.map(parseAddress)
    if address != nil && (options.token ?? "").isEmpty { throw InvalidOptionError(reason: .token) }
    guard let resolved = realpath(options.root ?? FileManager.default.currentDirectoryPath, nil)
    else { throw Workspace.RootError(shortMessage: "\(errnoName(errno)): \(options.root ?? ".")") }
    let root = String(cString: resolved)
    free(resolved)
    let name = options.name ?? "zeptos"
    // Cells run with `zeptos-cell`'s default limits, unless turned off.
    let cells: Engine.Cells? =
      try options.cells == false
      ? nil : CellModule.open(.init(interruptChecks: 1_000_000, memoryBytes: 64 << 20))
    let core = try HandServerCore.open(
      cells: cells != nil, facts: Workspace.environment(root), name: name,
      pricing: options.pricing, root: root)
    let workspace: WorkspaceHost
    do {
      workspace = try WorkspaceHost(root: root)
    } catch {
      cells?.close()
      core.close()
      throw error
    }
    let server = HandServer()
    // Once the server ends, `stop` no longer holds it or its workspace, so both free.
    let finish: @ZeptosActor @Sendable () -> Void = { [weak server] in
      cells?.close()
      workspace.reap(name)
      core.close()
      server?.ended.resolve(())
      server?.stop = { [weak server] in await server?.ended.value }
    }
    let context = HandSession.Context(cells: cells, core: core, name: name, workspace: workspace)
    if stdio {
      let wire = ServerWire.lines()
      server.stop = {
        wire.end()
        await server.ended.value
      }
      Task { @ZeptosActor in
        server.emit(.session, Ended(outcome: await HandSession.serve(wire, context)))
        finish()
      }
      return server
    }
    do {
      try await server.listen(
        address!, heartbeatMs: options.heartbeatMs ?? 20_000, token: options.token ?? "",
        context: context, finish: finish)
    } catch {
      // No brain ran, so the server frees its core, cells, and workspace now.
      finish()
      throw error
    }
    return server
  }

  /// Reads `listen` as an IP address and port, loopback only.
  private static func parseAddress(_ listen: String) throws -> (host: String, port: UInt16) {
    guard let colon = listen.lastIndex(of: ":") else { throw InvalidOptionError(reason: .address) }
    var host = String(listen[..<colon])
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    let digits = listen[listen.index(after: colon)...]
    guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
      let port = UInt16(digits)
    else { throw InvalidOptionError(reason: .address) }
    // A plaintext listener is loopback only, and a TLS proxy serves the rest.
    if let v4 = IPv4Address(host), !host.contains("%") {
      if !v4.isLoopback { throw InvalidOptionError(reason: .notLoopback) }
      return (host, port)
    }
    if let v6 = IPv6Address(host), !host.contains("%") {
      if !v6.isLoopback { throw InvalidOptionError(reason: .notLoopback) }
      return (host, port)
    }
    throw InvalidOptionError(reason: .address)
  }

  /// Thrown by `create` for an option `zeptos hand` refuses, with which as `reason`.
  public struct InvalidOptionError: ZeptosError {
    /// `address`: `listen` is not an IP address and port. `listen-or-stdio`: not exactly one of
    /// them. `not-loopback`: a plaintext listener must be loopback. `pricing`: the rules do not
    /// read. `token`: `listen` without one.
    public enum Reason: String, Sendable {
      case address
      case listenOrStdio = "listen-or-stdio"
      case notLoopback = "not-loopback"
      case pricing, token
    }

    public let name = "HandServer.InvalidOptionError"
    /// Which option `zeptos hand` refuses.
    public let reason: Reason
    public let details: String
    public let shortMessage = "The hand server cannot start with these options."

    init(reason: Reason, details: String? = nil) {
      self.reason = reason
      self.details = details ?? reason.rawValue
    }
  }

  /// Thrown by `create` when the listener cannot bind its address, with the POSIX error's name.
  public struct ListenError: ZeptosError {
    public let name = "HandServer.ListenError"
    /// The error's name, such as `EADDRINUSE`.
    public let code: String
    public var details: String { code }
    public let shortMessage = "The hand server cannot listen on the address."
  }
}

extension EventKey where Map == HandServer.EventMap, Value == HandServer.Ended {
  /// A brain's connection ended.
  public static var session: Self { .init("session") }
}
