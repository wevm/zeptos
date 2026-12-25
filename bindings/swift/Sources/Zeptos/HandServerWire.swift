import CryptoKit
import Foundation
import Network

/// Where a brain's frames travel: a WebSocket after its upgrade, or stdin and stdout.
@ZeptosActor final class ServerWire {
  /// Ends the connection now.
  let end: @ZeptosActor () -> Void
  /// The next text frame, or nil once the brain closed its end. Throws once it drops.
  let next: @ZeptosActor () async throws -> String?
  /// Sends one text frame.
  let send: @ZeptosActor (String) -> Void
  /// True once the heartbeat dropped a brain that answered nothing for a whole period.
  let unresponsive: @ZeptosActor () -> Bool

  init(
    end: @escaping @ZeptosActor () -> Void,
    next: @escaping @ZeptosActor () async throws -> String?,
    send: @escaping @ZeptosActor (String) -> Void,
    unresponsive: @escaping @ZeptosActor () -> Bool
  ) {
    self.end = end
    self.next = next
    self.send = send
    self.unresponsive = unresponsive
  }

  /// The frame buffer, which bounds a brain's message, the `max_frame_bytes` the catalog names.
  static let maxFrameBytes = 1 << 20

  /// One frame a line on stdin and stdout, as `zeptos hand --stdio`. JSON escapes every newline.
  static func lines() -> ServerWire {
    let input = StdinReader()
    let output = FileHandle.standardOutput
    return ServerWire(
      end: { input.end() },
      next: {
        while true {
          if let end = input.bytes.firstIndex(of: 10) {
            let line = String(decoding: input.bytes[..<end], as: UTF8.self)
            input.bytes.removeFirst(end + 1)
            return line
          }
          if input.bytes.count > maxFrameBytes { throw BaseError("line too long") }
          if !(await input.more()) { return nil }
        }
      },
      send: { text in try? output.write(contentsOf: Data((text + "\n").utf8)) },
      unresponsive: { false })
  }
}

/// Bytes from stdin in arrival order, read on a thread of their own.
@ZeptosActor final class StdinReader {
  var bytes: [UInt8] = []
  private var ended = false

  func end() {
    ended = true
    close(0)
  }

  /// Waits for more bytes. False once stdin ended.
  func more() async -> Bool {
    if ended { return false }
    let chunk: [UInt8] = await withCheckedContinuation { done in
      DispatchQueue.global().async {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        let capacity = buffer.count
        var n: Int
        repeat { n = read(0, &buffer, capacity) } while n < 0 && errno == EINTR
        done.resume(returning: Array(buffer.prefix(max(0, n))))
      }
    }
    if chunk.isEmpty {
      ended = true
      return false
    }
    bytes += chunk
    return true
  }
}

/// One TCP connection: its bytes in arrival order, its writes, and its end.
@ZeptosActor final class Peer {
  let connection: NWConnection
  /// The bytes received, of which those before `start` are read.
  private var input: [UInt8] = []
  private var start = 0
  private(set) var ended = false
  private(set) var destroyed = false
  private var waiter: CheckedContinuation<Void, Never>?
  private var receiving = false
  private var unsent = 0
  private static let queue = DispatchQueue(label: "zeptos.hand.server")
  /// The most unread bytes a peer may hold before it stops receiving: one whole frame and its
  /// header. A brain that waits behind another, or for a call slot, reads nothing, so its
  /// bytes stop at this bound until the reader asks for more.
  static let maxBuffered = ServerWire.maxFrameBytes + 14
  /// The most written bytes a peer may leave unsent, four whole frames. A brain that keeps
  /// asking but reads no reply drops at this bound, so its replies cannot pile up.
  static let maxUnsent = 4 * maxBuffered

  init(_ connection: NWConnection) {
    self.connection = connection
    connection.start(queue: Self.queue)
    pump()
  }

  private func pump() {
    if receiving || ended || input.count - start >= Self.maxBuffered { return }
    receiving = true
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) {
      data, _, complete, error in
      let bytes = data.map { [UInt8]($0) } ?? []
      Task { @ZeptosActor in
        self.receiving = false
        self.input += bytes
        if complete || error != nil { self.ended = true } else { self.pump() }
        self.wake()
      }
    }
  }

  private func wake() {
    let waiting = waiter
    waiter = nil
    waiting?.resume()
  }

  /// The bytes not read yet.
  var unread: ArraySlice<UInt8> { input[start...] }

  /// Marks the first `count` unread bytes read. The buffer moves its rest down only once the
  /// read bytes outweigh it, so a run of small frames costs time linear in its bytes.
  func consume(_ count: Int) {
    start += count
    if start > input.count / 2 {
      input.removeFirst(start)
      start = 0
    }
  }

  /// Waits for more bytes. False once the connection ended.
  func more() async -> Bool {
    if ended { return false }
    // The reader consumed bytes since the bound stopped receiving, or needs more past it.
    if !receiving && input.count - start >= Self.maxBuffered { return true }
    pump()
    await withCheckedContinuation { waiter = $0 }
    return true
  }

  /// Writes `bytes`, one write a frame, since two small writes wait on the peer's delayed ACK.
  func write(_ bytes: [UInt8]) {
    if destroyed { return }
    if unsent + bytes.count > Self.maxUnsent { return destroy() }
    unsent += bytes.count
    let count = bytes.count
    connection.send(
      content: Data(bytes),
      completion: .contentProcessed { _ in Task { @ZeptosActor in self.unsent -= count } })
  }

  /// Writes `bytes` and then closes the connection.
  func end(_ bytes: [UInt8] = []) {
    if destroyed { return }
    destroyed = true
    connection.send(
      content: Data(bytes), contentContext: .finalMessage, isComplete: true,
      completion: .contentProcessed { [connection] _ in connection.cancel() })
  }

  /// Closes the connection now.
  func destroy() {
    destroyed = true
    ended = true
    connection.forceCancel()
    wake()
  }
}

extension HandServer {
  /// The most bytes of an upgrade request, `zeptos hand`'s head buffer.
  static let maxHeadBytes = 8192
  /// Upgrades that may wait on their request head at once, as `zeptos hand`'s `max_upgrades`.
  static let maxUpgrades = 8
  /// How long a connection may take to send its whole upgrade request, as `zeptos hand`'s.
  static let upgradeMs: Double = 10_000

  /// Listens on `address` and serves one upgraded brain at a time, as `zeptos hand` serves the next
  /// upgraded brain after the last one ends. Each connection upgrades at once within
  /// `upgradeMs`, at most `maxUpgrades` together, so a socket that never finishes its request
  /// head holds no brain back. A connection that arrives while `maxUpgrades` upgraded brains wait
  /// is closed.
  func listen(
    _ address: (host: String, port: UInt16), heartbeatMs: Double, token: String,
    context: HandSession.Context, finish: @escaping @ZeptosActor () -> Void
  ) async throws {
    let parameters = NWParameters.tcp
    (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
    parameters.requiredLocalEndpoint = .hostPort(
      host: NWEndpoint.Host(address.host), port: NWEndpoint.Port(rawValue: address.port) ?? .any)
    parameters.allowLocalEndpointReuse = false
    let listener: NWListener
    do {
      listener = try NWListener(using: parameters)
    } catch {
      throw ListenError(code: HandServer.code(error))
    }
    // The handlers run on the listener's queue and reach the state through the actor.
    let state = ListenState()
    listener.newConnectionHandler = { connection in
      Task { @ZeptosActor in
        if state.closing || state.upgrading.count >= Self.maxUpgrades
          || state.waiting >= Self.maxUpgrades
        {
          return connection.forceCancel()
        }
        let peer = Peer(connection)
        state.upgrading[ObjectIdentifier(peer)] = peer
        let timer = Timer(ms: Self.upgradeMs) { peer.destroy() }
        let upgraded = await Self.upgrade(peer, heartbeatMs: heartbeatMs, token: token)
        timer.cancel()
        state.upgrading[ObjectIdentifier(peer)] = nil
        guard case let .wire(wire) = upgraded else {
          if case let .ended(outcome) = upgraded { self.emit(.session, Ended(outcome: outcome)) }
          return
        }
        let previous = state.chain
        state.waiting += 1
        state.chain = Task { @ZeptosActor in
          await previous?.value
          state.waiting -= 1
          if state.closing { return wire.end() }
          state.current = wire
          self.emit(.session, Ended(outcome: await HandSession.serve(wire, context)))
          state.current = nil
        }
      }
    }
    self.address = try await Self.ready(listener, host: address.host)
    stop = {
      if state.closing { return await self.closed }
      state.closing = true
      // The handlers hold the server, so they go with the listener.
      listener.newConnectionHandler = nil
      listener.stateUpdateHandler = nil
      listener.cancel()
      for peer in state.upgrading.values { peer.destroy() }
      state.current?.end()
      await state.chain?.value
      finish()
    }
  }

  /// What a listening server's handlers share: whether it closes, the brains that upgrade, the
  /// upgraded brains that wait, and the one served.
  @ZeptosActor final class ListenState {
    var closing = false
    var chain: Task<Void, Never>?
    var current: ServerWire?
    var upgrading: [ObjectIdentifier: Peer] = [:]
    /// Upgraded brains that wait for the one served to end, at most `maxUpgrades`, as `zeptos hand`
    /// bounds its queue.
    var waiting = 0
  }

  /// Starts `listener` and returns its address once it listens.
  private static func ready(_ listener: NWListener, host: String) async throws -> Address {
    let port: UInt16 = try await withCheckedThrowingContinuation { done in
      final class Once: @unchecked Sendable { var done = false }
      let once = Once()
      listener.stateUpdateHandler = { state in
        if once.done { return }
        switch state {
        case .ready:
          once.done = true
          done.resume(returning: listener.port?.rawValue ?? 0)
        case let .failed(error):
          once.done = true
          done.resume(throwing: ListenError(code: code(error)))
        case let .waiting(error):
          once.done = true
          listener.cancel()
          done.resume(throwing: ListenError(code: code(error)))
        default: break
        }
      }
      listener.start(queue: DispatchQueue(label: "zeptos.hand.listener"))
    }
    return Address(host: host, port: Int(port))
  }

  /// The POSIX name of a listener's error, such as `EADDRINUSE`.
  nonisolated private static func code(_ error: Error) -> String {
    if case let .posix(code) = error as? NWError { return errnoName(code.rawValue) }
    return "unknown"
  }

  /// What an upgrade led to: a brain's wire, or an end with its outcome.
  enum Upgraded {
    case wire(ServerWire)
    case ended(HandServer.Outcome)
  }

  /// Reads the upgrade request on `peer` and answers it as `zeptos hand` does:
  /// `Authorization: Bearer` or `Sec-WebSocket-Protocol: bearer, <token>`, a wrong subprotocol
  /// token refused after the upgrade with close code 1008, and any other wrong credential with
  /// a 401.
  static func upgrade(_ peer: Peer, heartbeatMs: Double, token: String) async -> Upgraded {
    let marker: [UInt8] = [13, 10, 13, 10]
    var end: Int?
    while true {
      end = peer.unread.firstRange(of: marker)?.lowerBound
      if end != nil { break }
      let more = peer.unread.count < maxHeadBytes ? await peer.more() : false
      if !more {
        peer.destroy()
        return .ended(.dropped)
      }
    }
    let unread = peer.unread
    let head = String(decoding: unread[..<end!], as: UTF8.self)
    peer.consume(end! - unread.startIndex + 4)
    let fields = headers(head)
    let offered = fields.bearer ?? fields.protocol
    let refused = offered == nil || offered != token
    guard let key = fields.key, !refused || (fields.bearer == nil && fields.protocol != nil)
    else {
      let refusal = "HTTP/1.1 401 Unauthorized\r\ncontent-length: 25\r\n\r\n"
      peer.end(Array((refusal + "invalid runner credential").utf8))
      return .ended(.refused)
    }
    let accept = Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    // A brain that sent the token as a subprotocol gets `bearer` back.
    let response =
      "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
      + "Sec-WebSocket-Accept: \(accept)\r\n"
      + (fields.protocol != nil ? "Sec-WebSocket-Protocol: bearer\r\n" : "") + "\r\n"
    if refused {
      let reason: [UInt8] = [0x03, 0xf0] + Array("invalid runner credential".utf8)
      peer.end(Array(response.utf8) + frame(0x8, reason))
      return .ended(.refused)
    }
    peer.write(Array(response.utf8))
    return .wire(socketWire(peer, heartbeatMs: heartbeatMs))
  }

  private static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  /// The key, token, and subprotocol token of an upgrade request's head. The hand's own header
  /// wins over `authorization`, which a proxy in front of the hand may read and pass on.
  private static func headers(_ head: String) -> (key: String?, bearer: String?, protocol: String?)
  {
    var key: String?
    var bearer: String?
    var own: String?
    var offered: String?
    for line in head.components(separatedBy: "\r\n").dropFirst() {
      guard let sep = line.firstIndex(of: ":") else { continue }
      let name = line[..<sep].lowercased()
      let value = line[line.index(after: sep)...].trimmingCharacters(
        in: CharacterSet(charactersIn: " \t"))
      if name == "sec-websocket-key" { key = value }
      if name == "authorization", value.hasPrefix("Bearer ") { bearer = String(value.dropFirst(7)) }
      if name == HandWire.tokenHeader { own = value }
      if name == "sec-websocket-protocol" {
        let parts = value.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "bearer" {
          offered = parts[1].trimmingCharacters(in: .whitespaces)
        }
      }
    }
    return (key, own ?? bearer, offered)
  }

  /// A server's unmasked frame.
  static func frame(_ opcode: UInt8, _ payload: [UInt8]) -> [UInt8] {
    let length = payload.count
    if length < 126 { return [0x80 | opcode, UInt8(length)] + payload }
    if length < 65536 {
      return [0x80 | opcode, 126, UInt8(length >> 8), UInt8(length & 0xff)] + payload
    }
    var head: [UInt8] = [0x80 | opcode, 127]
    for shift in stride(from: 56, through: 0, by: -8) {
      head.append(UInt8((length >> shift) & 0xff))
    }
    return head + payload
  }
}

extension HandServer {
  /// The WebSocket after the upgrade: masked frames from the brain, pings answered, and a
  /// heartbeat that pings each period and drops a brain that sent nothing for a whole period,
  /// as `zeptos hand`'s.
  static func socketWire(_ peer: Peer, heartbeatMs: Double) -> ServerWire {
    final class State {
      var heard = true
      var unresponsive = false
      var closeSent = false
      // The pieces of the message in progress, while `fragmented`.
      var fragments: [UInt8] = []
      var fragmented = false
      var fragmentType: UInt8 = 0
    }
    let state = State()
    let beat = Task { @ZeptosActor in
      while !Task.isCancelled {
        await sleep(ms: heartbeatMs)
        if Task.isCancelled || peer.destroyed { return }
        if !state.heard {
          state.unresponsive = true
          peer.destroy()
          return
        }
        state.heard = false
        peer.write(frame(0x9, []))
      }
    }
    return ServerWire(
      end: {
        beat.cancel()
        peer.destroy()
      },
      next: {
        while true {
          guard let got = try take(peer) else {
            if !(await peer.more()) {
              beat.cancel()
              throw BaseError("dropped")
            }
            continue
          }
          state.heard = true
          switch got.opcode {
          case 0x9: peer.write(frame(0xa, got.payload))
          case 0x8:
            beat.cancel()
            if !state.closeSent {
              state.closeSent = true
              peer.end(frame(0x8, Array(got.payload.prefix(2))))
            }
            return nil
          case 0x0, 0x1, 0x2:
            if got.opcode != 0x0 {
              state.fragments = []
              state.fragmented = true
              state.fragmentType = got.opcode
            }
            if !state.fragmented { throw BaseError("bad continuation") }
            state.fragments += got.payload
            if state.fragments.count > ServerWire.maxFrameBytes {
              throw BaseError("message too long")
            }
            if got.fin {
              let message = state.fragments
              state.fragments = []
              state.fragmented = false
              if state.fragmentType == 0x1 { return String(decoding: message, as: UTF8.self) }
            }
          default: break
          }
        }
      },
      send: { text in peer.write(frame(0x1, Array(text.utf8))) },
      unresponsive: { state.unresponsive })
  }

  /// The next whole frame in the peer's input, or nil for more bytes. Throws past the limit.
  private static func take(_ peer: Peer) throws -> (fin: Bool, opcode: UInt8, payload: [UInt8])? {
    // Offsets count from the first unread byte.
    let unread = peer.unread
    let base = unread.startIndex
    let input = { (i: Int) in unread[base + i] }
    if unread.count < 2 { return nil }
    let fin = input(0) & 0x80 != 0
    let opcode = input(0) & 0x0f
    let masked = input(1) & 0x80 != 0
    var length = Int(input(1) & 0x7f)
    var at = 2
    if length == 126 {
      if unread.count < 4 { return nil }
      length = Int(input(2)) << 8 | Int(input(3))
      at = 4
    } else if length == 127 {
      if unread.count < 10 { return nil }
      var long: UInt64 = 0
      for i in 2..<10 { long = long << 8 | UInt64(input(i)) }
      if long > UInt64(ServerWire.maxFrameBytes) { throw BaseError("frame too long") }
      length = Int(long)
      at = 10
    }
    if length > ServerWire.maxFrameBytes { throw BaseError("frame too long") }
    let maskAt = at
    if masked { at += 4 }
    if unread.count < at + length { return nil }
    var payload = Array(unread[base + at..<base + at + length])
    if masked { for i in 0..<length { payload[i] ^= input(maskAt + i % 4) } }
    peer.consume(at + length)
    return (fin, opcode, payload)
  }
}
