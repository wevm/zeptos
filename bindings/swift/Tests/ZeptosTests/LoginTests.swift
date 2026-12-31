import Foundation
import Testing
import Zeptos

/// The cross-process cases of `bindings/ts/src/login/Login.test.ts`: `zeptos` and this binding share
/// one lock file and one saved login, and an issuer in this process acts at the moment a refresh
/// reaches it. The in-process cases run on every binding as the `login-*` differential cases.
@Suite struct LoginProcesses {
  /// A login past its access token's acceptance, which `zeptos` refreshes after its 401.
  static let rejected =
    #"{"version":1,"access_token":"access-0","refresh_token":"refresh-1","#
    + #""expires_at_ms":9999999999999,"account_id":null}"#

  /// A fresh home and record directory, and a remover for both.
  static func directories() throws -> (home: String, record: String, remove: () -> Void) {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("zeptos-login-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: base.appendingPathComponent("record"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: base.appendingPathComponent("home"), withIntermediateDirectories: true)
    return (
      base.appendingPathComponent("home").path, base.appendingPathComponent("record").path,
      { try? FileManager.default.removeItem(at: base) }
    )
  }

  /// The token requests the issuer received, in order: each one's body.
  static func tokenRequests(_ record: String) throws -> [String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: record)
      .filter { $0.range(of: #"^req-\d+\.json$"#, options: .regularExpression) != nil }
      .sorted { Int($0.dropFirst(4).dropLast(5))! < Int($1.dropFirst(4).dropLast(5))! }
    return try names.map { name in
      let data = FileManager.default.contents(atPath: "\(record)/\(name)") ?? Data()
      return try JSON.parse([UInt8](data))["body"]?.string ?? ""
    }.filter { $0.range(of: #"grant_type|"token""#, options: .regularExpression) != nil }
  }

  /// `zeptos exec ping` on `home` against `mock`, with Claude's token endpoint at `tokenUrl`: its exit
  /// status and stdout. It runs in a child process, so an issuer in this process keeps serving.
  static func zeptos(home: String, mock: Scenario.Mock, tokenUrl: String) async throws -> (
    Int32, String
  ) {
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent("zig-out/bin/zeptos")
    process.arguments = ["exec", "--orchestration", "direct", "--ephemeral", "--home", home, "ping"]
    var environment = ProcessInfo.processInfo.environment
    environment["ANTHROPIC_API_KEY"] = nil
    environment["ZEPTOS_ANTHROPIC_API_KEY"] = nil
    environment["ZEPTOS_ANTHROPIC_BASE_URL"] = mock.url
    environment["ZEPTOS_CLAUDE_TOKEN_URL"] = tokenUrl
    process.environment = environment
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    // Foundation reaps the child, so its status comes from the termination handler, and a signal
    // reads as -1.
    let (exits, exited) = AsyncStream<Int32>.makeStream()
    process.terminationHandler = { child in
      exited.yield(child.terminationReason == .exit ? child.terminationStatus : -1)
      exited.finish()
    }
    try process.run()
    // A child still running after 20 s is killed, which ends its stdout and the read.
    let pid = process.processIdentifier
    let deadline = Task {
      try? await Task.sleep(nanoseconds: 20_000_000_000)
      if !Task.isCancelled { kill(pid, SIGKILL) }
    }
    defer { deadline.cancel() }
    let output = try await HandServers.detached {
      stdout.fileHandleForReading.readDataToEndOfFile()
    }
    let text = String(decoding: output, as: UTF8.self)
    var status: Int32 = -1
    for await code in exits { status = code }
    return (status, text)
  }

  /// Polls `condition` every 20 ms for up to 10 s.
  static func until(_ condition: () throws -> Bool) async throws -> Bool {
    for _ in 0..<500 {
      if try condition() { return true }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    return false
  }

  @Test(.timeLimit(.minutes(1)))
  func zcWaitsForTheBindingsLockAndUsesTheLoginItSaved() async throws {
    let (home, record, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: record, issuer: true)
    defer { mock.close() }
    try Self.rejected.write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    // This process holds the lock, as `Login` takes it: `claude.node-lock`, created exclusively.
    let lock = "\(home)/claude.node-lock"
    let fd = open(lock, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    try #require(fd >= 0)
    close(fd)
    let zeptos = Task {
      try await Self.zeptos(home: home, mock: mock, tokenUrl: "\(mock.url)/v1/oauth/token")
    }

    // After its first model request meets the 401, `zeptos` reaches the lock and waits while this
    // process redeems, saves, and lets go.
    #expect(
      try await Self.until { try !FileManager.default.contentsOfDirectory(atPath: record).isEmpty })
    let answer = try await Self.post(
      "\(mock.url)/v1/oauth/token", #"{"grant_type":"refresh_token","refresh_token":"refresh-1"}"#)
    #expect(answer.status == 200)
    try (#"{"version":1,"access_token":"access-2","refresh_token":"refresh-2","#
      + #""expires_at_ms":9999999999999,"account_id":null}"#)
      .write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    unlink(lock)

    let (status, stdout) = try await zeptos.value
    #expect(status == 0)
    #expect(stdout == "Hello from zeptos.\n")
    // Only this process redeemed, and zeptos released the lock file it took.
    #expect(try Self.tokenRequests(record).count == 1)
    #expect(!FileManager.default.fileExists(atPath: lock))
    #expect(mock.refused.contains { $0.contains("access token") })
  }

  @Test(.timeLimit(.minutes(1)))
  func zcRemovesALockOlderThan25sWhichAProcessThatDiedLeft() async throws {
    let (home, record, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: record, issuer: true)
    defer { mock.close() }
    try Self.rejected.write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    let lock = "\(home)/claude.node-lock"
    FileManager.default.createFile(atPath: lock, contents: Data())
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: lock)

    let (status, stdout) = try await Self.zeptos(
      home: home, mock: mock, tokenUrl: "\(mock.url)/v1/oauth/token")

    #expect(status == 0)
    #expect(stdout == "Hello from zeptos.\n")
    #expect(try Self.tokenRequests(record).count == 1)
    #expect(mock.refused.contains { $0.contains("access token") })
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func zcAndTheBindingKeepALockFileAnotherProcessTookDuringTheirRefresh()
    async throws
  {
    let (home, record, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: record, issuer: true)
    defer { mock.close() }
    let lock = "\(home)/claude.node-lock"
    // What the lock file held when each refresh reached the issuer: its holder's token. Then a
    // waiter takes the lock while the refresh is at the issuer.
    final class Held: @unchecked Sendable { var tokens: [String] = [] }
    let held = Held()
    let issuer = try Issuer(target: "\(mock.url)/v1/oauth/token") {
      held.tokens.append((try? String(contentsOfFile: lock, encoding: .utf8)) ?? "no lock")
      try? "another-owner".write(toFile: lock, atomically: false, encoding: .utf8)
    }
    defer { issuer.close() }
    try Self.rejected.write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)

    let (status, stdout) = try await Self.zeptos(home: home, mock: mock, tokenUrl: issuer.url)

    #expect(status == 0)
    #expect(stdout == "Hello from zeptos.\n")
    #expect(try String(contentsOfFile: lock, encoding: .utf8) == "another-owner")
    #expect(try String(contentsOfFile: "\(home)/claude.json", encoding: .utf8)
      .contains(#""access_token":"access-2""#))

    // This binding, on a login past its deadline, once the other owner let go.
    unlink(lock)
    try (#"{"version":1,"access_token":"access-2","refresh_token":"refresh-2","expires_at_ms":0,"#
      + #""account_id":null}"#)
      .write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    let login = Login.create(.init(home: home, issuer: .claude, tokenUrl: issuer.url))

    #expect(try await login.plan() == "access-3")
    #expect(try String(contentsOfFile: lock, encoding: .utf8) == "another-owner")
    // zeptos and this binding each held the one lock file both take, under a token of their own.
    let hex = #"^[0-9a-f]{32}$"#
    #expect(held.tokens.count == 2)
    #expect(held.tokens.allSatisfy { $0.range(of: hex, options: .regularExpression) != nil })
    #expect(Set(held.tokens).count == 2)
    #expect(mock.refused.contains { $0.contains("access token") })
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aRefreshThatSleepsPastItsLeaseKeepsASignOut() async throws {
    let (home, _, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: nil, issuer: true)
    defer { mock.close() }
    try (#"{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,"#
      + #""account_id":null}"#)
      .write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    // The issuer redeems the token, and the refresh sleeps until its lock is stale. The user signs
    // out meanwhile, and the refresh wakes with an answer that is older than the sign-out.
    let newer = Login.create(
      .init(home: home, issuer: .claude, tokenUrl: "\(mock.url)/v1/oauth/token"))
    let issuer = try Issuer(
      target: "\(mock.url)/v1/oauth/token",
      after: {
        try? FileManager.default.setAttributes(
          [.modificationDate: Date(timeIntervalSinceNow: -26)],
          ofItemAtPath: "\(home)/claude.node-lock")
        let done = DispatchSemaphore(value: 0)
        Task {
          _ = try? await newer.signOut()
          done.signal()
        }
        done.wait()
      })
    defer { issuer.close() }
    let login = Login.create(.init(home: home, issuer: .claude, tokenUrl: issuer.url))

    #expect(try await login.plan() == "access-2")
    #expect(try FileManager.default.contentsOfDirectory(atPath: home) == [])
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aSaveThatFailsAfterTheIssuerAnsweredReturnsTheNewLoginOnce() async throws {
    let (home, _, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: nil, issuer: true)
    defer { mock.close() }
    let saved =
      #"{"version":1,"access_token":"access-1","refresh_token":"refresh-1","expires_at_ms":0,"#
      + #""account_id":null}"#
    try saved.write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    // The disk loses the temporary file the reply's save goes into.
    let issuer = try Issuer(target: "\(mock.url)/v1/oauth/token") {
      let token = try? String(contentsOfFile: "\(home)/claude.node-lock", encoding: .utf8)
      unlink("\(home)/claude.json.\(token ?? "").tmp")
    }
    defer { issuer.close() }
    let login = Login.create(.init(home: home, issuer: .claude, tokenUrl: issuer.url))

    #expect(try await login.plan() == "access-2")
    #expect(try String(contentsOfFile: "\(home)/claude.json", encoding: .utf8) == saved)
    #expect(try FileManager.default.contentsOfDirectory(atPath: home) == ["claude.json"])
    // No process holds refresh-2, so the next refresh redeems the spent refresh-1, which no
    // client can recover from (specs/013-login, G3).
    #expect(await Self.code { try await login.plan() } == "signed-out")
    #expect(try login.read() == nil)
    #expect(mock.refused.contains { $0.contains("the refresh token is not the newest") })
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aRefusedRefreshTokenSignsOutAndNoLoginIsSignedOutOnTheClient() async throws {
    let (home, _, remove) = try Self.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: nil, issuer: true)
    defer { mock.close() }
    try (#"{"version":1,"access_token":"access-0","refresh_token":"refresh-0","expires_at_ms":0,"#
      + #""account_id":null}"#)
      .write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)
    let plugin = Zeptos.login(
      .init(home: home, issuer: .claude, tokenUrl: "\(mock.url)/v1/oauth/token"))
    let client = try await Client.create(
      .init(plugins: [plugin.plugin], providers: [anthropic(.init(plan: plugin.plan))]))
    defer { Task { await client.dispose() } }
    let login = try #require(client.actions("login", as: Login.self))

    #expect(await Self.code { try await plugin.plan() } == "signed-out")
    #expect(await Self.code { try await login.plan() } == "signed-out")
    #expect(try login.read() == nil)
    #expect(await Self.code { try await login.plan() } == "signed-out")
    #expect(mock.refused.contains { $0.contains("the refresh token is not the newest") })
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aRefreshTheIssuerNeverAnswersEndsWithin20sKeepsTheLoginAndUnlocks()
    async throws
  {
    let (home, _, remove) = try Self.directories()
    defer { remove() }
    // An issuer that takes the request and never answers it.
    let issuer = try Issuer(target: nil) {}
    defer { issuer.close() }
    let saved =
      #"{"version":1,"access_token":"access-0","refresh_token":"refresh-0","expires_at_ms":0,"#
      + #""account_id":null}"#
    try saved.write(toFile: "\(home)/claude.json", atomically: false, encoding: .utf8)

    // The refresh runs in a process whose other work holds the package's actor for 5 s once the
    // request is on its way. The 20 s count from the request all the same.
    let child = Process()
    child.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/LoginRefresh")
    child.arguments = [home, issuer.url]
    let output = Pipe()
    child.standardOutput = output
    try child.run()
    defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
    let line = String(decoding: try await HandServers.finish(child, output), as: UTF8.self)
    let ended = line.split(whereSeparator: \.isWhitespace)
    try #require(ended.count == 2)
    let elapsed = try #require(Int(ended[1]))

    #expect(ended[0] == "issuer-unreachable")
    #expect(elapsed >= 19_000)
    #expect(elapsed < 24_000)
    #expect(issuer.requests == ["POST /v1/oauth/token"])
    #expect(try String(contentsOfFile: "\(home)/claude.json", encoding: .utf8) == saved)
    #expect(try FileManager.default.contentsOfDirectory(atPath: home) == ["claude.json"])
  }

  /// The code of the `Login.LoginError` that `body` throws, or nil.
  @ZeptosActor static func code(_ body: @ZeptosActor () async throws -> Void) async -> String? {
    do {
      try await body()
      return nil
    } catch {
      return (error as? Login.LoginError)?.code
    }
  }

  /// A POST of a JSON `body` to `url`: its status.
  static func post(_ url: String, _ body: String) async throws -> (status: Int, body: String) {
    var request = URLRequest(url: URL(string: url)!)
    request.httpMethod = "POST"
    request.httpBody = Data(body.utf8)
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    let (data, response) = try await URLSession.shared.data(for: request)
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
  }
}

/// An HTTP issuer on a loopback port that runs `before` on each request, then forwards it to
/// `target` and returns its answer, so a test acts at the moment a refresh reaches the issuer.
/// Without a target it takes each request and never answers. TypeScript's is `forwardingIssuer`.
final class Issuer: @unchecked Sendable {
  let url: String
  private let fd: Int32
  private let lock = NSLock()
  private var taken: [String] = []
  private var open: [Int32] = []

  init(
    target: String?, after: @escaping @Sendable () -> Void = {},
    before: @escaping @Sendable () -> Void = {}
  ) throws {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    fd = listener
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, length) == 0 && listen(listener, 8) == 0
          && getsockname(listener, $0, &length) == 0
      }
    }
    guard bound else { throw BaseError("issuer bind failed") }
    url = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/v1/oauth/token"
    Thread.detachNewThread { [self] in
      while true {
        let connection = accept(listener, nil, nil)
        if connection < 0 { return }
        let (line, body) = Issuer.read(connection)
        lock.lock()
        taken.append(line)
        open.append(connection)
        lock.unlock()
        guard let target else { continue }
        before()
        let answer = Issuer.forward(target, body)
        after()
        let head =
          "HTTP/1.1 \(answer.status) OK\r\ncontent-type: application/json\r\n"
          + "content-length: \(answer.body.count)\r\nconnection: close\r\n\r\n"
        let bytes = Array(head.utf8) + answer.body
        _ = bytes.withUnsafeBufferPointer { write(connection, $0.baseAddress, $0.count) }
      }
    }
  }

  /// Each request's method and path, in order.
  var requests: [String] {
    lock.lock()
    defer { lock.unlock() }
    return taken
  }

  /// Stops listening and closes every connection.
  func close() {
    shutdown(fd, SHUT_RDWR)
    Darwin.close(fd)
    lock.lock()
    for connection in open { Darwin.close(connection) }
    lock.unlock()
  }

  /// A request's method and path, and its body by its `content-length`.
  static func read(_ connection: Int32) -> (String, [UInt8]) {
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    let end = Array("\r\n\r\n".utf8)
    while true {
      if let at = (0..<max(0, bytes.count - 3)).first(where: { Array(bytes[$0..<$0 + 4]) == end }) {
        let head = String(decoding: bytes[0..<at], as: UTF8.self)
        let length =
          head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
          .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        while bytes.count < at + 4 + length {
          let n = Darwin.read(connection, &chunk, chunk.count)
          if n <= 0 { break }
          bytes += chunk[0..<n]
        }
        let line = head.split(separator: "\r\n").first?.split(separator: " ").prefix(2)
          .joined(separator: " ") ?? ""
        return (line, Array(bytes[(at + 4)...]))
      }
      let n = Darwin.read(connection, &chunk, chunk.count)
      if n <= 0 { return ("", []) }
      bytes += chunk[0..<n]
    }
  }

  /// `body` posted to `target` as JSON: the answer's status and body.
  static func forward(_ target: String, _ body: [UInt8]) -> (status: Int, body: [UInt8]) {
    var request = URLRequest(url: URL(string: target)!)
    request.httpMethod = "POST"
    request.httpBody = Data(body)
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    final class Answer: @unchecked Sendable { var status = 0, body: [UInt8] = [] }
    let answer = Answer()
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, response, _ in
      answer.status = (response as? HTTPURLResponse)?.statusCode ?? 502
      answer.body = data.map { [UInt8]($0) } ?? []
      done.signal()
    }.resume()
    done.wait()
    return (answer.status, answer.body)
  }
}

/// The ChatGPT sign-ins `bindings/ts/src/login/Login.test.ts` also runs: a device code sign-in
/// against `zeptos-mock --issuer`, with Codex CLI's requests written out.
@Suite struct LoginDevice {
  @Test(.timeLimit(.minutes(1)))
  func signsInToChatGptByDeviceCodeWithCodexCLIsRequests() async throws {
    let (home, record, remove) = try LoginProcesses.directories()
    defer { remove() }
    let mock = try Scenario.Mock(
      fixture: "zeptos/codex-ping.json", mode: "script", record: record, issuer: true)
    defer { mock.close() }
    let login = Login.create(
      .init(
        deviceUrl: mock.url, home: home, issuer: .chatgpt, tokenUrl: "\(mock.url)/v1/oauth/token"))

    final class Shown: @unchecked Sendable { var code: Login.DeviceCode? }
    let shown = Shown()
    try await login.signIn(
      .init(
        device: { shown.code = $0 },
        open: { _ in Issue.record("a device code sign-in opens no authorization URL") }))
    let names = try FileManager.default.contentsOfDirectory(atPath: record)
      .filter { $0.range(of: #"^req-\d+\.json$"#, options: .regularExpression) != nil }
      .sorted { Int($0.dropFirst(4).dropLast(5))! < Int($1.dropFirst(4).dropLast(5))! }
    let requests = try names.map { name -> [String] in
      let value = try JSON.parse(
        [UInt8](FileManager.default.contents(atPath: "\(record)/\(name)") ?? Data()))
      return [value["path"]?.string ?? "", value["body"]?.string ?? ""]
    }
    let callback =
      "\(mock.url)/deviceauth/callback".addingPercentEncoding(
        withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._*"))) ?? ""
    let poll = #"{"device_auth_id":"dev-1","user_code":"CODE-1"}"#

    #expect(shown.code?.userCode == "CODE-1")
    #expect(shown.code?.verificationUrl == "\(mock.url)/codex/device")
    #expect(
      requests == [
        ["/api/accounts/deviceauth/usercode", #"{"client_id":"app_EMoamEEZ73f0CkXaXp7hrann"}"#],
        ["/api/accounts/deviceauth/token", poll],
        ["/api/accounts/deviceauth/token", poll],
        [
          "/v1/oauth/token",
          "grant_type=authorization_code&code=code-2&redirect_uri=\(callback)"
            + "&client_id=app_EMoamEEZ73f0CkXaXp7hrann&code_verifier=device-verifier-0123456789"
            + "abcdefghijklmnopqrstuvwxyz",
        ],
      ])
    let credentials = try await login.credentials()
    #expect(credentials.accessToken == "access-2")
    #expect(credentials.accountId == "acct-1")
  }
}
