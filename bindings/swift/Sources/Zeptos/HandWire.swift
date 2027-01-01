import CryptoKit
import Foundation
import Network

/// One hand connection, as `internal/Hand.ts` frames stdio lines and WebSocket messages.
/// A single reader takes frames in order. The writer also serves concurrent cell callbacks.
@ZeptosActor final class HandWire {
  /// Carries the hand's token when the address in front of it takes `authorization`.
  nonisolated static let tokenHeader = "x-zeptos-hand-token"
  private static let limit = 1 << 20
  private let socket: HandSocket?
  private let connect: (@ZeptosActor () async throws -> any Hand.Socket)?
  private var opened: (any Hand.Socket)?
  #if os(macOS)
    private var child: Process?
    private var channel: FileHandle?
    private let writes = DispatchQueue(label: "zeptos.hand.write")
    private var pending: [UInt8] = []
  #endif
  private var ended = false
  private var timedOut = false
  private var expired: Future<Result<any Hand.Socket, Error>?>?

  init(_ endpoint: Hand.Endpoint, session: String) throws {
    switch endpoint {
    case let .connect(open):
      socket = nil
      connect = { try await open(session) }
    case let .socket(address):
      let secure = address.url.hasPrefix("wss://")
      guard secure || address.url.hasPrefix("ws://"), let url = URL(string: address.url),
        !address.url.contains(where: \.isWhitespace), let host = url.host(), !host.isEmpty,
        url.user == nil, url.password == nil,
        url.fragment == nil, let lines = address.lines
      else { throw Hand.AttachError(reason: "invalid-url") }
      let port = url.port ?? (secure ? 443 : 80)
      guard (1...65535).contains(port) else { throw Hand.AttachError(reason: "invalid-url") }
      connect = nil
      var path = url.path(percentEncoded: true)
      if path.isEmpty { path = "/" }
      if let query = url.query(percentEncoded: true) { path += "?\(query)" }
      let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      let authority =
        (bare.contains(":") ? "[\(bare)]" : bare) + (url.port.map { ":\($0)" } ?? "")
      socket = HandSocket(
        host: bare, port: UInt16(port), tls: secure ? try Self.tls(address.caFile) : nil,
        request: "GET \(path) HTTP/1.1\r\nHost: \(authority)\r\n\(lines)")
    case let .command(command):
      socket = nil
      connect = nil
      #if os(macOS)
        try launch(command)
      #else
        throw Hand.AttachError(reason: "connect-failed")
      #endif
    }
  }

  /// TLS that trusts the certificates in the PEM file at `caFile`, or the system's.
  nonisolated private static func tls(_ caFile: String?) throws -> NWProtocolTLS.Options {
    let options = NWProtocolTLS.Options()
    guard let caFile else { return options }
    guard let pem = try? String(contentsOfFile: caFile, encoding: .utf8) else {
      throw Hand.AttachError(reason: "connect-failed")
    }
    let anchors = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
      .compactMap { $0.components(separatedBy: "-----END CERTIFICATE-----").first }
      .compactMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
    let queue = DispatchQueue(label: "zeptos.hand.trust")
    sec_protocol_options_set_verify_block(
      options.securityProtocolOptions,
      // The network's queue runs this, not the actor.
      { @Sendable _, trust, done in
        let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        // The trust holds the server's name already, which the evaluation checks.
        let trust = sec_trust_copy_ref(trust).takeRetainedValue()
        SecTrustSetAnchorCertificates(trust, certificates as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        done(SecTrustEvaluateWithError(trust, nil))
      }, queue)
    return options
  }

  func greet(timeout: Double) async throws -> HandCodec.Catalog {
    let timer = Timer(ms: timeout) {
      self.timedOut = true
      self.close(abort: true)
    }
    defer { timer.cancel() }
    do {
      try await open()
      try await socket?.upgrade()
      try await send(#"{"type":"ack","ids":[]}"#)
      let text = try await next()
      return try HandCodec.catalog(text)
    } catch {
      close(abort: true)
      if timedOut { throw Hand.AttachError(reason: "timed-out") }
      if let error = error as? Hand.AttachError { throw error }
      throw Hand.AttachError(reason: "dropped")
    }
  }

  /// Takes the connection the host opens. The greeting's deadline leaves it behind, so one that
  /// comes later is closed.
  private func open() async throws {
    guard let connect else { return }
    let opening = Future<Result<any Hand.Socket, Error>?>()
    expired = opening
    Task { @ZeptosActor in
      do {
        let socket = try await connect()
        if ended { return socket.close() }
        opened = socket
        opening.resolve(.success(socket))
      } catch { opening.resolve(.failure(Hand.AttachError(reason: "connect-failed"))) }
    }
    guard let result = await opening.value else { throw Hand.AttachError(reason: "dropped") }
    _ = try result.get()
  }

  func close(abort: Bool) {
    if ended { return }
    ended = true
    expired?.resolve(nil)
    opened?.close()
    socket?.close(abort: abort)
    #if os(macOS)
      // Signal first. Otherwise the hand can report EOF on the host's stderr before it exits.
      if let child, child.isRunning {
        let pid = child.processIdentifier
        // Only signal a group when the shell leads it, never the host's own group.
        kill(getpgid(pid) == pid ? -pid : pid, abort ? SIGKILL : SIGTERM)
      }
      if let channel { shutdown(channel.fileDescriptor, SHUT_RDWR) }
      channel = nil
      child = nil
    #endif
  }

  func send(_ text: String) async throws {
    if ended { throw Hand.AttachError(reason: "dropped") }
    if let socket { return socket.send(text) }
    if let opened { return try await opened.send(text) }
    #if os(macOS)
      guard let channel else { throw Hand.AttachError(reason: "dropped") }
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        writes.async {
          do {
            try channel.write(contentsOf: Data((text + "\n").utf8))
            done.resume()
          } catch { done.resume(throwing: error) }
        }
      }
    #else
      throw Hand.AttachError(reason: "dropped")
    #endif
  }

  func next() async throws -> String {
    if let socket {
      if !ended { return try await socket.next() }
    }
    if let opened, !ended { return try await opened.receive() }
    #if os(macOS)
      var start = 0
      while let channel {
        if let end = pending[start...].firstIndex(of: 10) {
          guard end <= Self.limit else { break }
          let line = String(decoding: pending[..<end], as: UTF8.self)
          pending.removeFirst(end + 1)
          return line
        }
        guard pending.count <= Self.limit else { break }
        start = pending.count
        let chunk: [UInt8] = await withCheckedContinuation { done in
          DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            let capacity = buffer.count
            var n: Int
            repeat { n = read(channel.fileDescriptor, &buffer, capacity) }
            while n < 0 && errno == EINTR
            done.resume(returning: Array(buffer.prefix(max(0, n))))
          }
        }
        if chunk.isEmpty { break }
        pending += chunk
      }
    #endif
    throw Hand.AttachError(reason: "dropped")
  }

  #if os(macOS)
    /// A socket pair carries both standard streams, as Node's pipes do. Shutdown interrupts
    /// either a blocked read or a blocked write, even when the shell leaves descendants.
    private func launch(_ command: String) throws {
      var pair: [Int32] = [-1, -1]
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
        throw Hand.AttachError(reason: "connect-failed")
      }
      let local = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
      let remote = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
      defer { try? remote.close() }
      var yes: Int32 = 1
      let size = socklen_t(MemoryLayout<Int32>.size)
      guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0,
        fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0,
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, size) == 0
      else { throw Hand.AttachError(reason: "connect-failed") }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", command]
      process.standardInput = remote
      process.standardOutput = remote
      do { try process.run() } catch { throw Hand.AttachError(reason: "connect-failed") }
      child = process
      channel = local
    }
  #endif
}

/// A WebSocket to a hand that listens, as `dial` in `internal/Hand.ts` and `Hand.dial` in
/// `bindings/zig/host/hand.zig`: the bearer in the upgrade, masked frames out, and pings and closes
/// answered. It runs on Network.framework, since URLSession's WebSocket never reported a link
/// cut halfway through a frame, and waited until the attach deadline instead of redialing.
@ZeptosActor final class HandSocket {
  private static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  private static let limit = 1 << 20
  private let peer: Peer
  private let request: [UInt8]
  private let accept: String
  private let refused: Refused
  private var closeSent = false
  // The pieces of the message in progress, while `fragmented`.
  private var fragments: [UInt8] = []
  private var fragmented = false
  private var fragmentType: UInt8 = 0
  // Text messages the reader took, which `next` returns in order.
  private var messages: [String] = []
  private var finished = false
  private var waiter: CheckedContinuation<Void, Never>?

  /// Why the connection never opened, which the network's queue reports.
  final class Refused: @unchecked Sendable {
    var reason: String?
  }

  /// `request` is the upgrade's head without the fields of the WebSocket itself.
  init(host: String, port: UInt16, tls: NWProtocolTLS.Options?, request: String) {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let connection = NWConnection(
      host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
      using: NWParameters(tls: tls, tcp: tcp))
    let refused = Refused()
    // A refused connection waits to retry, so it is cancelled, which ends the peer's read.
    connection.stateUpdateHandler = { [weak connection] state in
      switch state {
      case let .waiting(error), let .failed(error):
        if case .tls = error { refused.reason = "refused" } else {
          refused.reason = "connect-failed"
        }
        connection?.forceCancel()
      default: break
      }
    }
    self.refused = refused
    let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    self.request = Array(
      (request + "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
        + "Sec-WebSocket-Key: \(key)\r\n\r\n").utf8)
    accept = Data(Insecure.SHA1.hash(data: Data((key + Self.guid).utf8))).base64EncodedString()
    peer = Peer(connection)
  }

  /// Sends the upgrade request and reads the response head, which must accept the key.
  func upgrade() async throws {
    peer.write(request)
    let end: Int = try await {
      while true {
        let unread = peer.unread
        if let at = Self.headEnd(unread) { return at }
        if unread.count > 4096 { throw Hand.AttachError(reason: "refused") }
        if !(await peer.more()) {
          throw Hand.AttachError(reason: refused.reason ?? "dropped")
        }
      }
    }()
    let head = String(decoding: peer.unread.prefix(end), as: UTF8.self)
    peer.consume(end + 4)
    let accepted =
      head.hasPrefix("HTTP/1.1 101")
      && head.split(separator: "\r\n").contains { line in
        line.lowercased().hasPrefix("sec-websocket-accept:")
          && line.dropFirst(21).trimmingCharacters(in: .whitespaces) == accept
      }
    if !accepted { throw Hand.AttachError(reason: "refused") }
    // The reader runs for the link's life, so pings get their pong between requests too, as the
    // parser in `internal/Hand.ts` answers them on every chunk.
    Task { await self.read() }
  }

  /// The offset of the blank line that ends the head.
  private static func headEnd(_ bytes: ArraySlice<UInt8>) -> Int? {
    guard bytes.count >= 4 else { return nil }
    let base = bytes.startIndex
    for at in 0...(bytes.count - 4)
    where bytes[base + at] == 13 && bytes[base + at + 1] == 10 && bytes[base + at + 2] == 13
      && bytes[base + at + 3] == 10
    {
      return at
    }
    return nil
  }

  /// One masked frame, one write, since two small writes wait on the peer's delayed ACK.
  private func frame(_ opcode: UInt8, _ payload: [UInt8]) {
    let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
    let length = payload.count
    var bytes: [UInt8] = [0x80 | opcode]
    if length < 126 {
      bytes.append(0x80 | UInt8(length))
    } else if length < 65536 {
      bytes += [UInt8(0x80 | 126), UInt8(length >> 8), UInt8(length & 0xff)]
    } else {
      bytes.append(0x80 | 127)
      for shift in stride(from: 56, through: 0, by: -8) {
        bytes.append(UInt8((length >> shift) & 0xff))
      }
    }
    bytes += mask
    bytes.reserveCapacity(bytes.count + length)
    for (i, byte) in payload.enumerated() { bytes.append(byte ^ mask[i % 4]) }
    peer.write(bytes)
  }

  func send(_ text: String) { frame(0x1, Array(text.utf8)) }

  /// The next text message. Throws once the hand closed or the link dropped.
  func next() async throws -> String {
    while true {
      if !messages.isEmpty { return messages.removeFirst() }
      if finished { throw Hand.AttachError(reason: "dropped") }
      await withCheckedContinuation { waiter = $0 }
    }
  }

  private func wake() {
    let waiting = waiter
    waiter = nil
    waiting?.resume()
  }

  /// Takes every frame until the link ends: pings answered, closes answered, and text queued.
  private func read() async {
    defer {
      finished = true
      wake()
    }
    while true {
      // A frame past the limit ends the link. `try?` would flatten it into "more bytes".
      let taken: (fin: Bool, opcode: UInt8, payload: [UInt8])?
      do { taken = try take() } catch { return }
      guard let got = taken else {
        if !(await peer.more()) { return }
        continue
      }
      switch got.opcode {
      case 0x9: frame(0xa, got.payload)
      case 0x8:
        if !closeSent {
          closeSent = true
          frame(0x8, Array(got.payload.prefix(2)))
        }
        return
      case 0x0, 0x1, 0x2:
        if got.opcode != 0x0 {
          fragments = []
          fragmented = true
          fragmentType = got.opcode
        }
        guard fragmented else { return }
        fragments += got.payload
        if fragments.count > Self.limit { return }
        if got.fin {
          let message = fragments
          fragments = []
          fragmented = false
          if fragmentType == 0x1 {
            messages.append(String(decoding: message, as: UTF8.self))
            wake()
          }
        }
      default: break
      }
    }
  }

  /// The next whole frame in the input, or nil for more bytes. Throws past the limit.
  private func take() throws -> (fin: Bool, opcode: UInt8, payload: [UInt8])? {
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
      if long > UInt64(Self.limit) { throw Hand.AttachError(reason: "dropped") }
      length = Int(long)
      at = 10
    }
    if length > Self.limit { throw Hand.AttachError(reason: "dropped") }
    let maskAt = at
    if masked { at += 4 }
    if unread.count < at + length { return nil }
    var payload = Array(unread[base + at..<base + at + length])
    if masked { for i in 0..<length { payload[i] ^= input(maskAt + i % 4) } }
    peer.consume(at + length)
    return (fin, opcode, payload)
  }

  /// Ends the link: at once on `abort`, else after a close frame with no payload.
  func close(abort: Bool) {
    if abort { return peer.destroy() }
    if !closeSent {
      closeSent = true
      frame(0x8, [])
    }
    peer.end()
  }
}
