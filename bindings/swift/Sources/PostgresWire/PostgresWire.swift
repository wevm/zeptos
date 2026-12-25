// A Postgres client for the examples and tests, which `Store.postgres` takes as its pool, as the
// TypeScript examples and tests take `pg`. The package ships no driver, and this target is no
// product, so the library still declares no dependency.
//
// It speaks protocol 3.0 over one blocking socket per client: the startup message, trust,
// cleartext, MD5, and SCRAM-SHA-256 sign-in, and the extended query flow with text parameters
// and text results (https://www.postgresql.org/docs/current/protocol-flow.html).
import CommonCrypto
import CryptoKit
import Foundation
import Zeptos

/// A pool of connections to one database, by a `postgresql://` URL.
public final class PostgresPool: Store.Postgres.Pool, @unchecked Sendable {
  private let config: Config
  private let lock = NSLock()
  private var idle: [PostgresClient] = []
  private var open: [PostgresClient] = []

  /// A pool for `url`, such as `postgresql://user:password@localhost:5432/name`.
  public init(_ url: String) throws {
    guard let parts = URLComponents(string: url), let host = parts.host,
      ["postgres", "postgresql"].contains(parts.scheme ?? "")
    else { throw PostgresError(message: "invalid Postgres URL") }
    let path = parts.path.hasPrefix("/") ? String(parts.path.dropFirst()) : parts.path
    let user = parts.user ?? "postgres"
    config = Config(
      database: path.isEmpty ? user : path, host: host, password: parts.password ?? "",
      port: UInt16(parts.port ?? 5432), user: user)
  }

  /// A client from the pool, connected now when none is idle.
  @ZeptosActor public func connect() async throws -> Store.Postgres.Client {
    if let reused = lock.withLock({ idle.popLast() }) { return reused }
    let client = try await PostgresClient.open(config) { [weak self] client in
      self?.lock.withLock { self?.idle.append(client) }
    }
    lock.withLock { open.append(client) }
    return client
  }

  /// Closes every connection the pool opened.
  public func end() {
    lock.lock()
    let all = open
    open = []
    idle = []
    lock.unlock()
    for client in all { client.close() }
  }

  struct Config: Sendable {
    let database: String
    let host: String
    let password: String
    let port: UInt16
    let user: String
  }
}

/// An error the server or the connection reported, with the server's message.
public struct PostgresError: Error, CustomStringConvertible {
  public let message: String
  public var description: String { message }
}

/// One connection, whose blocking reads and writes run on its own queue.
public final class PostgresClient: Store.Postgres.Client, @unchecked Sendable {
  private let fd: Int32
  private let queue = DispatchQueue(label: "zeptos.postgres")
  private let released: @Sendable (PostgresClient) -> Void
  private var buffer: [UInt8] = []

  private init(fd: Int32, released: @escaping @Sendable (PostgresClient) -> Void) {
    self.fd = fd
    self.released = released
  }

  static func open(
    _ config: PostgresPool.Config, released: @escaping @Sendable (PostgresClient) -> Void
  ) async throws -> PostgresClient {
    let fd = try connectSocket(config.host, config.port)
    let client = PostgresClient(fd: fd, released: released)
    do {
      try await client.run { try client.startup(config) }
    } catch {
      client.close()
      throw error
    }
    return client
  }

  /// Runs `text` with `values` and returns each row's columns as text.
  @ZeptosActor public func query(_ text: String, _ values: [Store.Postgres.Value]) async throws
    -> [[String: String]]
  {
    let parameters = values.map { value in
      switch value {
      case let .int(number): return String(number)
      case let .text(string): return string
      }
    }
    return try await run { try self.extended(text, parameters) }
  }

  /// Returns the client to the pool.
  @ZeptosActor public func release() { released(self) }

  func close() {
    queue.sync {
      _ = try? write(message("X", []))
      Darwin.close(fd)
    }
  }

  private func run<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws
    -> Value
  {
    try await withCheckedThrowingContinuation { done in
      queue.async { done.resume(with: Result { try body() }) }
    }
  }

  private func startup(_ config: PostgresPool.Config) throws {
    var body = int32(196_608)
    for (key, value) in [("user", config.user), ("database", config.database)] {
      body += cString(key) + cString(value)
    }
    body.append(0)
    try write(int32(Int32(body.count + 4)) + body)
    while true {
      let (type, payload) = try readMessage()
      switch type {
      case UInt8(ascii: "R"): try authenticate(payload, config)
      case UInt8(ascii: "E"): throw PostgresError(message: errorText(payload))
      case UInt8(ascii: "Z"): return
      default: continue
      }
    }
  }

  private func authenticate(_ payload: [UInt8], _ config: PostgresPool.Config) throws {
    switch readInt32(payload, 0) {
    case 0: return
    case 3: try write(message("p", cString(config.password)))
    case 5:
      let salt = Array(payload[4..<8])
      let inner = hex(Insecure.MD5.hash(data: Data((config.password + config.user).utf8)))
      let outer = hex(Insecure.MD5.hash(data: Data(inner.utf8) + Data(salt)))
      try write(message("p", cString("md5" + outer)))
    case 10: try scram(config.password)
    // The server's signature, which a test client against its own server need not check.
    case 12: return
    default: throw PostgresError(message: "unsupported sign-in method")
    }
  }

  /// SCRAM-SHA-256 without channel binding (RFC 5802, RFC 7677).
  private func scram(_ password: String) throws {
    var nonceBytes = [UInt8](repeating: 0, count: 18)
    _ = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)
    let nonce = Data(nonceBytes).base64EncodedString()
    let first = "n=,r=\(nonce)"
    let mechanism = cString("SCRAM-SHA-256")
    let response = Array(("n,," + first).utf8)
    try write(message("p", mechanism + int32(Int32(response.count)) + response))
    let (_, continued) = try readMessage()
    guard readInt32(continued, 0) == 11 else { throw PostgresError(message: "no SCRAM challenge") }
    let server = String(decoding: continued[4...], as: UTF8.self)
    var fields: [Character: String] = [:]
    for part in server.split(separator: ",") where part.count > 2 {
      fields[part.first!] = String(part.dropFirst(2))
    }
    guard let combined = fields["r"], combined.hasPrefix(nonce), let saltText = fields["s"],
      let salt = Data(base64Encoded: saltText), let rounds = UInt32(fields["i"] ?? "")
    else { throw PostgresError(message: "invalid SCRAM challenge") }
    var salted = [UInt8](repeating: 0, count: 32)
    let derived = salt.withUnsafeBytes { saltBytes in
      CCKeyDerivationPBKDF(
        CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &salted, salted.count)
    }
    guard derived == kCCSuccess else { throw PostgresError(message: "PBKDF2 failed") }
    let key = SymmetricKey(data: salted)
    let clientKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: key))
    let stored = SymmetricKey(data: Data(SHA256.hash(data: clientKey)))
    let final = "c=biws,r=\(combined)"
    let auth = "\(first),\(server),\(final)"
    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(auth.utf8), using: stored))
    let proof = Data(zip(clientKey, signature).map { $0 ^ $1 }).base64EncodedString()
    try write(message("p", Array("\(final),p=\(proof)".utf8)))
  }

  private func extended(_ text: String, _ parameters: [String]) throws -> [[String: String]] {
    var bind = cString("") + cString("") + int16(0) + int16(Int16(parameters.count))
    for parameter in parameters {
      let bytes = Array(parameter.utf8)
      bind += int32(Int32(bytes.count)) + bytes
    }
    bind += int16(0)
    try write(
      message("P", cString("") + cString(text) + int16(0)) + message("B", bind)
        + message("D", [UInt8(ascii: "P")] + cString("")) + message("E", cString("") + int32(0))
        + message("S", []))
    var names: [String] = []
    var rows: [[String: String]] = []
    var failure: String?
    while true {
      let (type, payload) = try readMessage()
      switch type {
      case UInt8(ascii: "T"): names = fieldNames(payload)
      case UInt8(ascii: "D"): rows.append(dataRow(payload, names))
      case UInt8(ascii: "E"): failure = errorText(payload)
      case UInt8(ascii: "Z"):
        if let failure { throw PostgresError(message: failure) }
        return rows
      default: continue
      }
    }
  }

  private func fieldNames(_ payload: [UInt8]) -> [String] {
    var names: [String] = []
    var at = 2
    for _ in 0..<Int(readInt16(payload, 0)) {
      let end = payload[at...].firstIndex(of: 0) ?? payload.count
      names.append(String(decoding: payload[at..<end], as: UTF8.self))
      at = end + 1 + 18
    }
    return names
  }

  private func dataRow(_ payload: [UInt8], _ names: [String]) -> [String: String] {
    var row: [String: String] = [:]
    var at = 2
    for index in 0..<Int(readInt16(payload, 0)) {
      let length = Int(readInt32(payload, at))
      at += 4
      guard length >= 0 else { continue }
      if index < names.count {
        row[names[index]] = String(decoding: payload[at..<(at + length)], as: UTF8.self)
      }
      at += length
    }
    return row
  }

  private func errorText(_ payload: [UInt8]) -> String {
    var at = 0
    while at < payload.count, payload[at] != 0 {
      let code = payload[at]
      let end = payload[(at + 1)...].firstIndex(of: 0) ?? payload.count
      if code == UInt8(ascii: "M") {
        return String(decoding: payload[(at + 1)..<end], as: UTF8.self)
      }
      at = end + 1
    }
    return "Postgres error"
  }

  private func readMessage() throws -> (UInt8, [UInt8]) {
    try fill(5)
    let type = buffer[0]
    let length = Int(readInt32(buffer, 1))
    try fill(1 + length)
    let payload = Array(buffer[5..<(1 + length)])
    buffer.removeFirst(1 + length)
    return (type, payload)
  }

  private func fill(_ count: Int) throws {
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while buffer.count < count {
      let n = read(fd, &chunk, chunk.count)
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw PostgresError(message: "the server closed the connection") }
      buffer += chunk[0..<n]
    }
  }

  private func write(_ bytes: [UInt8]) throws {
    var at = 0
    while at < bytes.count {
      let n = bytes[at...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw PostgresError(message: "the connection dropped") }
      at += n
    }
  }
}

private func connectSocket(_ host: String, _ port: UInt16) throws -> Int32 {
  var hints = addrinfo()
  hints.ai_socktype = SOCK_STREAM
  var found: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo(host, String(port), &hints, &found) == 0, let first = found else {
    throw PostgresError(message: "cannot resolve \(host)")
  }
  defer { freeaddrinfo(found) }
  var entry: UnsafeMutablePointer<addrinfo>? = first
  while let info = entry {
    let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
    if fd >= 0 {
      var yes: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
      if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { return fd }
      Darwin.close(fd)
    }
    entry = info.pointee.ai_next
  }
  throw PostgresError(message: "cannot connect to \(host):\(port)")
}

private func message(_ type: Character, _ body: [UInt8]) -> [UInt8] {
  [type.asciiValue!] + int32(Int32(body.count + 4)) + body
}

private func cString(_ text: String) -> [UInt8] { Array(text.utf8) + [0] }

private func int32(_ value: Int32) -> [UInt8] {
  withUnsafeBytes(of: value.bigEndian) { Array($0) }
}

private func int16(_ value: Int16) -> [UInt8] {
  withUnsafeBytes(of: value.bigEndian) { Array($0) }
}

private func readInt32(_ bytes: [UInt8], _ at: Int) -> Int32 {
  bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int32($1) }
}

private func readInt16(_ bytes: [UInt8], _ at: Int) -> Int16 {
  Int16(bytes[at]) << 8 | Int16(bytes[at + 1])
}

private func hex<Digest: Sequence>(_ digest: Digest) -> String where Digest.Element == UInt8 {
  digest.map { String(format: "%02x", $0) }.joined()
}
