import CryptoKit
import Foundation
import Network

/// Subscription logins: signs in to a Claude or ChatGPT subscription, saves the login where
/// native `zeptos` keeps it, and returns its credentials for each request, as `Login` in
/// `zeptos/login`. The flows are native `zeptos`'s (`src/host/login.zig`), and the file is one login
/// record, so `zeptos`, TypeScript, and Swift read the same `claude.json` and `chatgpt.json`.
///
/// Refresh follows `specs/013-login` (G1 to G6) as TypeScript does: `plan` refreshes a login past
/// its deadline, and the lock is the `<name>.node-lock` file created exclusively, which `zeptos`
/// takes after its own `flock` and TypeScript takes too, so every host excludes the others. A
/// refresh checks it still owns the lock before it redeems, and writes the temporary file the reply
/// goes into first. A refresh the issuer refuses reads the login again, deletes it only when it still
/// holds the refused token, and adopts a live login another process saved meanwhile.
///
/// TypeScript's `Login<issuer>` types `plan` by its issuer. Swift has one type, so `plan` returns
/// a Claude login's token and `credentials` a ChatGPT login's token and account.
@ZeptosActor public final class Login: Sendable {
  /// Whose subscription: Claude's or ChatGPT's.
  public enum Issuer: String, Sendable { case chatgpt, claude }

  /// The directory that holds the login file.
  public nonisolated let home: String
  /// Whose subscription.
  public nonisolated let issuer: Issuer
  let authorizeUrl: String
  let deviceUrl: String
  let tokenUrl: String

  /// The options of `create`.
  public struct CreateOptions: Sendable {
    /// The issuer's authorization endpoint, such as a test issuer's. @default the issuer's own
    public var authorizeUrl: String?
    /// The issuer's origin for a device code sign-in, such as a test issuer's. ChatGPT only.
    /// @default 'https://auth.openai.com'
    public var deviceUrl: String?
    /// The directory that holds `claude.json` or `chatgpt.json`. @default '$HOME/.zeptos'
    public var home: String?
    /// Whose subscription.
    public var issuer: Issuer
    /// The issuer's token endpoint, which redeems codes and refresh tokens.
    /// @default the issuer's own
    public var tokenUrl: String?

    /// Creates the options.
    public init(
      authorizeUrl: String? = nil, deviceUrl: String? = nil, home: String? = nil, issuer: Issuer,
      tokenUrl: String? = nil
    ) {
      self.authorizeUrl = authorizeUrl
      self.deviceUrl = deviceUrl
      self.home = home
      self.issuer = issuer
      self.tokenUrl = tokenUrl
    }
  }

  /// A device code sign-in under way: the page to open and the code to enter there.
  public struct DeviceCode: Sendable, Equatable {
    /// The code to enter, such as `K7QX-4M2D`.
    public let userCode: String
    /// `<deviceUrl>/codex/device`, the page that takes the code.
    public let verificationUrl: String
  }

  /// A saved login, without its refresh token.
  public struct Saved: Sendable, Equatable {
    /// The access token.
    public let accessToken: String
    /// The ChatGPT account the token acts for. Nil for Claude.
    public let accountId: String?
    /// When the access token expires, in milliseconds since the epoch.
    public let expiresAt: Double
  }

  /// The options of `signIn`.
  public struct SignInOptions: Sendable {
    /// Returns the `code#state` text the issuer's page shows, for a sign-in on a machine whose
    /// browser cannot reach the loopback listener. Claude only.
    public var code: (@ZeptosActor @Sendable () async throws -> String)?
    /// Shows the device code page and the code to enter there, and signs in without a loopback
    /// listener, in place of `open`. ChatGPT only.
    public var device: (@ZeptosActor @Sendable (DeviceCode) async throws -> Void)?
    /// Shows the authorization URL to the user, such as by printing it or opening a browser.
    public var open: @ZeptosActor @Sendable (String) async throws -> Void

    /// Creates the options.
    public init(
      code: (@ZeptosActor @Sendable () async throws -> String)? = nil,
      device: (@ZeptosActor @Sendable (DeviceCode) async throws -> Void)? = nil,
      open: @escaping @ZeptosActor @Sendable (String) async throws -> Void
    ) {
      self.code = code
      self.device = device
      self.open = open
    }
  }

  /// A login's failure, with a typed `code`: `signed-out` when no login is saved or the issuer
  /// refused its refresh token, `issuer-unreachable` when the issuer could not be reached, did not
  /// answer within 20 s, or answered something else, `lock-timeout` when another process held the
  /// lock for 30 s or broke it before the refresh, `invalid-login` when the file is not a login
  /// record, `invalid-callback` when the redirect or pasted text carried no code for this
  /// sign-in, `refused` when the issuer refused the code, and `callback-unavailable` when no
  /// callback port was free.
  public struct LoginError: ZeptosError {
    public let name = "Login.LoginError"
    /// The failure's code.
    public let code: String
    public var shortMessage: String { "The login failed: \(code)." }

    init(_ code: String) { self.code = code }
  }

  nonisolated init(options: CreateOptions) {
    let defaults = Login.issuers[options.issuer]!
    // `HOME` first, as Node's `os.homedir()` and `zeptos` read it.
    let user = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    home = options.home ?? (user as NSString).appendingPathComponent(".zeptos")
    issuer = options.issuer
    authorizeUrl = options.authorizeUrl ?? defaults.authorizeUrl
    deviceUrl = options.deviceUrl ?? defaults.deviceUrl
    tokenUrl = options.tokenUrl ?? defaults.tokenUrl
  }

  /// A login for the subscription `options.issuer` names, saved in `options.home`. Reads nothing
  /// until a member runs.
  public nonisolated static func create(_ options: CreateOptions) -> Login {
    Login(options: options)
  }

  /// A Claude login's access token for one request, which `anthropic`'s `plan` takes. A login
  /// past its deadline is refreshed first, under the login's lock. Throws `LoginError` with
  /// `signed-out` when no login is saved or the issuer refused its refresh token.
  public func plan() async throws -> String { try await credentials().accessToken }

  /// A ChatGPT login's token and account for one request, which `openai`'s `plan` takes,
  /// refreshed as `plan` refreshes. A Claude login's account is empty.
  public func credentials() async throws -> OpenAI.Credentials {
    guard let saved = try load() else { throw LoginError("signed-out") }
    let record = saved.expiresAt > wallMs() ? saved : try await refresh(held: saved.accessToken)
    return OpenAI.Credentials(accessToken: record.accessToken, accountId: record.accountId ?? "")
  }

  /// The saved login, or nil when none is saved. Throws `LoginError` with `invalid-login` when the
  /// file is not a login record.
  public func read() throws -> Saved? {
    guard let saved = try load() else { return nil }
    return Saved(
      accessToken: saved.accessToken, accountId: saved.accountId, expiresAt: saved.expiresAt)
  }

  /// Deletes the saved login under its lock, then revokes a Claude login's refresh token at
  /// `<tokenUrl>/revoke` and ignores the answer. A ChatGPT login is only deleted. Returns whether
  /// a login was saved.
  public func signOut() async throws -> Bool {
    let (existed, saved) = try await locked { owner in
      let saved = try? self.load()
      // A refresh that slept past its lease then has nothing to save. The next owner may be about
      // to save one, which would undo a sign-out that lost the lock itself.
      if !self.deleteOthers(owner) { throw LoginError("lock-timeout") }
      let existed = unlink(self.file) == 0
      Login.settle(self.home)
      return (existed, saved)
    }
    if let refresh = saved?.refreshToken, !refresh.isEmpty, issuer == .claude {
      // The revoke body, in a fixed field order.
      let body = JSON.object([
        ("token", .string(refresh)), ("token_type_hint", .string("refresh_token")),
        ("client_id", .string(Login.issuers[.claude]!.clientId)),
      ]).text
      var base = tokenUrl
      while base.hasSuffix("/") { base.removeLast() }
      _ = try? await Login.post("\(base)/revoke", body: body, contentType: "application/json")
    }
    return existed
  }

  /// Signs in with PKCE and saves the login with mode 0600. `open` receives the authorization
  /// URL. The code then arrives at a loopback listener, on any free port for Claude and on port
  /// 1455, else 1457, for ChatGPT, or for Claude from `code`, which returns the `code#state` text
  /// the issuer's page shows. When another sign-in holds port 1455, it receives Codex CLI's
  /// `GET /cancel` and the port is tried 10 times, 200 ms apart, before 1457. With `device`, a
  /// ChatGPT sign-in takes a device code instead and needs no port, as
  /// `codex login --device-auth` does.
  public func signIn(_ options: SignInOptions) async throws {
    let config = Login.issuers[issuer]!
    if options.code != nil && issuer == .chatgpt { throw LoginError("invalid-callback") }
    if options.device != nil && issuer != .chatgpt { throw LoginError("invalid-callback") }
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    if let device = options.device { return try await signInDevice(device) }
    let verifier = Login.secret()
    let state = Login.secret()
    let challenge = Login.base64url(Array(SHA256.hash(data: Data(verifier.utf8))))

    if let code = options.code {
      let redirect = config.manualRedirect
      try await options.open(authorization(challenge: challenge, redirect: redirect, state: state))
      let found = try Login.parseCallback(try await code(), redirect: redirect, state: state)
      return try await finish(code: found, redirect: redirect, state: state, verifier: verifier)
    }

    let server = try await Callback.listen(ports: config.ports)
    defer { server.close() }
    let origin = "http://localhost:\(server.port)"
    let redirect = origin + config.callbackPath
    let signedIn = Future<Error?>()
    server.onRequest = { method, target, respond in
      if method != "GET" || target.split(separator: "?", maxSplits: 1).first.map(String.init)
        != config.callbackPath
      {
        respond(404, "text/html", "")
        return
      }
      Task { @ZeptosActor in
        do {
          if target.utf8.count > Login.maxCallbackBytes { throw LoginError("invalid-callback") }
          let code = try Login.parseCallback(origin + target, redirect: redirect, state: state)
          try await self.finish(code: code, redirect: redirect, state: state, verifier: verifier)
          self.answer(respond, ok: true)
          signedIn.resolve(nil)
        } catch {
          self.answer(respond, ok: false)
          signedIn.resolve(error)
        }
      }
    }
    try await options.open(authorization(challenge: challenge, redirect: redirect, state: state))
    if let error = await signedIn.value { throw error }
  }

  /// A device code sign-in, as Codex CLI's `device_code_auth`: posts the client id to
  /// `deviceauth/usercode`, polls `deviceauth/token` every interval while the issuer answers 403
  /// or 404, for at most 15 minutes, and exchanges the code it grants with the verifier it grants.
  private func signInDevice(
    _ show: @ZeptosActor @Sendable (DeviceCode) async throws -> Void
  ) async throws {
    var base = deviceUrl
    while base.hasSuffix("/") { base.removeLast() }
    let issued = try await Login.post(
      "\(base)/api/accounts/deviceauth/usercode",
      body: JSON.object([("client_id", .string(Login.issuers[.chatgpt]!.clientId))]).text,
      contentType: "application/json")
    if issued.status < 200 || issued.status > 299 { throw LoginError("issuer-unreachable") }
    // Codex CLI reads `user_code` or `usercode`, and the interval as a string of seconds.
    let device = try Login.parse(issued.body)
    guard let userCode = device["user_code"]?.string ?? device["usercode"]?.string,
      !userCode.isEmpty, let id = device["device_auth_id"]?.string, !id.isEmpty
    else { throw LoginError("issuer-unreachable") }
    let seconds = Int(device["interval"]?.string?.trimmingCharacters(in: .whitespaces) ?? "") ?? 5
    let interval = Double(min(max(seconds, 1), 60)) * 1000
    try await show(DeviceCode(userCode: userCode, verificationUrl: "\(base)/codex/device"))

    let body = JSON.object([("device_auth_id", .string(id)), ("user_code", .string(userCode))])
      .text
    let deadline = wallMs() + Login.deviceWait
    while wallMs() <= deadline {
      let answer = try await Login.post(
        "\(base)/api/accounts/deviceauth/token", body: body, contentType: "application/json")
      if answer.status >= 200 && answer.status <= 299 {
        let granted = try Login.parse(answer.body)
        guard let code = granted["authorization_code"]?.string,
          let verifier = granted["code_verifier"]?.string
        else { throw LoginError("issuer-unreachable") }
        return try await finishChatGpt(
          code: code, redirect: "\(base)/deviceauth/callback", verifier: verifier)
      }
      // 403 and 404 mean the user has not entered the code yet. Anything else ends it.
      if answer.status != 403 && answer.status != 404 { throw LoginError("refused") }
      await sleep(ms: interval)
    }
    throw LoginError("refused")
  }

  /// Writes the callback answer: HTML for Claude, plain text with 400 on failure for ChatGPT.
  private func answer(_ respond: (Int, String, String) -> Void, ok: Bool) {
    let page = Login.pages[issuer]!
    let chatgpt = issuer == .chatgpt
    respond(
      chatgpt && !ok ? 400 : 200, chatgpt ? "text/plain" : "text/html",
      ok ? page.signedIn : page.failed)
  }
}

extension Login {
  /// The longest wait for another process's refresh, in ms, as `zeptos`'s `lock_wait_ms`.
  nonisolated static let lockWait = 30_000.0
  /// The age of a lock file's stamp past which a waiter breaks the lock, in ms, as `zeptos`'s
  /// `stale_ms`.
  nonisolated static let staleAge = 25_000.0
  /// A lock waiter's first and longest poll interval, in ms.
  nonisolated static let pollFirst = 20.0
  nonisolated static let pollMax = 640.0
  /// The bytes a saved login takes at most, as `zeptos`'s `record_bytes`.
  nonisolated static let recordBytes = 8192
  /// The age past which a temporary file belongs to no live holder, in ms.
  nonisolated static let leftoverAge = 10 * 60_000.0
  /// The longest an issuer call takes, in ms, as `zeptos`'s `issuer_wait_ms`.
  nonisolated static let issuerWait = 20_000.0
  /// A token must outlive the refresh margin, 5 minutes, when a sign-in returns it.
  nonisolated static let refreshMargin = 5 * 60_000.0
  /// The deadline of a ChatGPT token that names none, the largest the record holds exactly.
  nonisolated static let noDeadline = 9_007_199_254_740_991.0
  /// The longest callback request target or pasted text.
  nonisolated static let maxCallbackBytes = 16 << 10
  /// How often a busy callback port is tried, and how long apart in ms, as Codex CLI's
  /// `bind_server`.
  nonisolated static let bindAttempts = 10
  nonisolated static let bindRetry = 200.0
  /// The longest a device code sign-in waits for the user, in ms, as Codex CLI's
  /// `poll_for_token`.
  nonisolated static let deviceWait = 15 * 60_000.0

  struct IssuerConfig: Sendable {
    let authorizeUrl: String
    let callbackPath: String
    let clientId: String
    let deviceUrl: String
    let file: String
    let loginScope: String
    let manualRedirect: String
    let ports: [UInt16]
    let scope: String
    let tokenUrl: String
  }

  nonisolated static let issuers: [Issuer: IssuerConfig] = [
    .chatgpt: IssuerConfig(
      authorizeUrl: "https://auth.openai.com/oauth/authorize", callbackPath: "/auth/callback",
      clientId: "app_EMoamEEZ73f0CkXaXp7hrann", deviceUrl: "https://auth.openai.com",
      file: "chatgpt.json",
      loginScope: "openid profile email offline_access api.connectors.read api.connectors.invoke",
      manualRedirect: "", ports: [1455, 1457], scope: "",
      tokenUrl: "https://auth.openai.com/oauth/token"),
    .claude: IssuerConfig(
      authorizeUrl: "https://claude.com/cai/oauth/authorize", callbackPath: "/callback",
      clientId: "9d1c250a-e61b-44d9-88ed-5944d1962f5e", deviceUrl: "", file: "claude.json",
      loginScope:
        "org:create_api_key user:profile user:inference user:sessions:claude_code "
        + "user:mcp_servers user:file_upload user:plugins",
      manualRedirect: "https://platform.claude.com/oauth/code/callback", ports: [0],
      scope:
        "user:profile user:inference user:sessions:claude_code user:mcp_servers "
        + "user:file_upload user:plugins",
      tokenUrl: "https://platform.claude.com/v1/oauth/token"),
  ]

  /// The callback pages, naming no application.
  nonisolated static let pages: [Issuer: (failed: String, signedIn: String)] = [
    .chatgpt: (
      "ChatGPT login failed. Return to the terminal for details.",
      "ChatGPT login completed. You can close this window."
    ),
    .claude: (
      "<!doctype html><title>Claude</title><p>Claude sign-in failed. Return to the application "
        + "for details.</p>",
      "<!doctype html><title>Claude</title><p>Signed in to Claude. You can close this tab and "
        + "return to the application.</p>"
    ),
  ]

  /// The login record, as `zeptos` saves it.
  struct Record: Sendable {
    var accessToken: String
    var accountId: String?
    var expiresAt: Double
    var refreshToken: String
  }

  var file: String { (home as NSString).appendingPathComponent(Login.issuers[issuer]!.file) }

  /// The saved login, or nil. A file that is not a login record throws `invalid-login`.
  func load() throws -> Record? {
    let fd = open(file, O_RDONLY)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw LoginError("invalid-login")
    }
    defer { close(fd) }
    var bytes: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if n < 0 && errno == EINTR { continue }
      if n < 0 { throw LoginError("invalid-login") }
      if n == 0 { break }
      bytes += buffer[0..<n]
    }
    guard let value = try? JSON.parse(bytes), value["version"]?.number == 1,
      let access = value["access_token"]?.string, !access.isEmpty
    else { throw LoginError("invalid-login") }
    return Record(
      accessToken: access, accountId: value["account_id"]?.string,
      expiresAt: value["expires_at_ms"]?.number ?? 0,
      refreshToken: value["refresh_token"]?.string ?? "")
  }

  /// A temporary file, `<name>.<token>.tmp`. A holder that slept past its lease may still write
  /// one while the lock's next holder writes another, so no two holders share a file.
  struct Reserved: Sendable {
    let fd: Int32
    let path: String
  }

  /// Creates a file with mode 0600, filled with `recordBytes` spaces and synced, so a later
  /// `commit` overwrites blocks the file already holds. Deletes what holders that died left
  /// behind.
  func reserve(_ owner: Owner) throws -> Reserved {
    sweep()
    let path = "\(file).\(owner.token).tmp"
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if fd < 0 { throw LoginError("issuer-unreachable") }
    let reserved = Reserved(fd: fd, path: path)
    let spaces = [UInt8](repeating: 0x20, count: Login.recordBytes)
    let written = spaces.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    if written != spaces.count || fsync(fd) != 0 {
      discard(reserved)
      throw LoginError("issuer-unreachable")
    }
    return reserved
  }

  /// Deletes the login's temporary files that are older than `leftoverAge`.
  func sweep() {
    for path in temporaries() {
      if let stamp = Login.mtime(path), wallMs() - stamp > Login.leftoverAge { unlink(path) }
    }
  }

  /// Deletes every temporary file of the login but `mine`, for the lock's `owner`. Returns whether
  /// it still holds the lock then. The files are listed before the check of the lock. The next
  /// owner creates its file after it took the lock, so a holder that sleeps anywhere in here never
  /// deletes that file.
  func deleteOthers(_ owner: Owner, but mine: String? = nil) -> Bool {
    let paths = temporaries()
    if !Login.owns(owner, stamp: true) { return false }
    for path in paths where path != mine { unlink(path) }
    return Login.owns(owner, stamp: true)
  }

  /// The paths of the login's temporary files.
  func temporaries() -> [String] {
    let name = Login.issuers[issuer]!.file
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
    return entries.filter { $0.hasPrefix(name) && $0.hasSuffix(".tmp") }
      .map { (home as NSString).appendingPathComponent($0) }
  }

  /// Saves a sign-in's `record`. One that slept past its lease leaves the login to the lock's next
  /// owner.
  func save(_ owner: Owner, _ record: Record) throws {
    try commit(owner, try reserve(owner), record, lost: .fail)
    // A first sign-in made the home itself.
    Login.settle((home as NSString).deletingLastPathComponent)
  }

  /// What `commit` does once its holder lost the lock.
  enum Lost { case fail, save }

  /// Writes `record` into the reserved file with fields in the order `version`, `access_token`,
  /// `refresh_token`, `expires_at_ms`, `account_id`, syncs it, and renames it over the login. An
  /// earlier holder that wakes later finds its own temporary file gone, so it cannot rename an
  /// older login over this one. A holder that lost the lock itself fails with `.fail`, as for a
  /// sign-in, and leaves the login to the lock's next owner. With `.save` it still renames its
  /// file, since no other process can learn the login it redeemed.
  @discardableResult
  func commit(_ owner: Owner, _ reserved: Reserved, _ record: Record, lost: Lost) throws -> Record {
    let fd = reserved.fd
    let bytes = Array(
      JSON.object([
        ("version", .number(1)), ("access_token", .string(record.accessToken)),
        ("refresh_token", .string(record.refreshToken)),
        ("expires_at_ms", .number(record.expiresAt)),
        ("account_id", record.accountId.map { .string($0) } ?? .null),
      ]).text.utf8)
    let written = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    if written != bytes.count || ftruncate(fd, off_t(bytes.count)) != 0 || fsync(fd) != 0 {
      discard(reserved)
      throw LoginError("issuer-unreachable")
    }
    if !deleteOthers(owner, but: reserved.path) && lost == .fail {
      discard(reserved)
      throw LoginError("lock-timeout")
    }
    if rename(reserved.path, file) != 0 {
      discard(reserved)
      throw LoginError("issuer-unreachable")
    }
    close(fd)
    Login.settle(home)
    return record
  }

  /// Syncs a directory, so a power loss takes back no rename or deletion in it. Every process
  /// already sees the change, so a system that refuses the sync fails nothing.
  static func settle(_ directory: String) {
    let fd = open(directory, O_RDONLY)
    if fd < 0 { return }
    fsync(fd)
    close(fd)
  }

  /// Closes a reserved file and deletes it.
  func discard(_ reserved: Reserved) {
    close(reserved.fd)
    unlink(reserved.path)
  }

  /// The holder of a login's lock: the lock file's path and the token it wrote there.
  struct Owner: Sendable {
    let path: String
    let token: String
  }

  /// Runs `body` holding the login's lock, a `<name>.node-lock` file created exclusively and
  /// holding the owner's random token. A waiter polls with jittered backoff for at most 30 s, and
  /// breaks a lock whose stamp is older than 25 s. The lock file goes at the end only while it
  /// still holds the owner's token.
  func locked<Value: Sendable>(
    _ body: @ZeptosActor (Owner) async throws -> Value
  ) async throws -> Value {
    let name = String(Login.issuers[issuer]!.file.dropLast(5))
    let owner = Owner(
      path: (home as NSString).appendingPathComponent("\(name).node-lock"),
      token: Login.randomBytes(16).map { String(format: "%02x", $0) }.joined())
    let start = wallMs()
    var interval = Login.pollFirst
    while true {
      let fd = open(owner.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      if fd >= 0 {
        let token = Array(owner.token.utf8)
        _ = token.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        close(fd)
        break
      }
      if errno != EEXIST { throw LoginError("lock-timeout") }
      Login.breakStale(owner)
      if wallMs() - start >= Login.lockWait { throw LoginError("lock-timeout") }
      let half = interval / 2
      let wait = half + Double(UInt32.random(in: 0...UInt32(half)))
      await sleep(ms: wait)
      interval = min(interval * 2, Login.pollMax)
    }
    defer { if Login.owns(owner, stamp: false) { Login.remove(owner, .mine) } }
    return try await body(owner)
  }

  /// The `mtime` of `path` in ms, or nil.
  static func mtime(_ path: String) -> Double? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return Double(info.st_mtimespec.tv_sec) * 1000 + Double(info.st_mtimespec.tv_nsec) / 1e6
  }

  /// Removes the lock file when its stamp is older than `staleAge`.
  static func breakStale(_ owner: Owner) {
    guard let stamp = mtime(owner.path), wallMs() - stamp > staleAge else { return }
    remove(owner, .stale)
  }

  /// Which lock file `remove` takes away: the owner's own, or a stale one.
  enum Removed { case mine, stale }

  /// Removes the lock file while it is `which`. Another process may have replaced the file since
  /// the caller looked, so it is renamed to a name of the caller's own and looked at again. A lock
  /// that is not `which` is linked back, and its holder finds it gone or another's when it checks
  /// before redeeming.
  static func remove(_ owner: Owner, _ which: Removed) {
    let aside = "\(owner.path).\(owner.token)"
    guard rename(owner.path, aside) == 0 else { return }
    let back =
      switch which {
      case .mine: (try? String(contentsOfFile: aside, encoding: .utf8)) != owner.token
      case .stale: mtime(aside).map { wallMs() - $0 <= staleAge } ?? false
      }
    if back { link(aside, owner.path) }
    unlink(aside)
  }

  /// Whether the lock file still holds the owner's token. With `stamp` it writes the token
  /// again, which moves the file's `mtime`, so no waiter finds a live holder stale. A holder back
  /// from a sleep of `issuerWait` or more has lost the lock even with its token there, since a
  /// waiter may have found it stale and be about to move it.
  static func owns(_ owner: Owner, stamp: Bool) -> Bool {
    let fd = open(owner.path, O_RDWR)
    if fd < 0 { return false }
    defer { close(fd) }
    let token = Array(owner.token.utf8)
    var buffer = [UInt8](repeating: 0, count: token.count + 1)
    let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
    guard n == token.count, Array(buffer[0..<n]) == token else { return false }
    if stamp {
      guard let stamped = mtime(owner.path), wallMs() - stamped < issuerWait else { return false }
      _ = token.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }
    return true
  }

  /// Refreshes a login whose token `held` is past its deadline, under the lock (G1 to G6).
  func refresh(held: String) async throws -> Record {
    try await locked { owner in
      guard let saved = try self.load() else { throw LoginError("signed-out") }
      if saved.accessToken != held && saved.expiresAt > wallMs() { return saved }
      // The file comes before the check, so a sign-out during a sleep between the two either
      // deletes the file or fails the check.
      let reserved: Reserved
      do { reserved = try self.reserve(owner) } catch { throw LoginError("issuer-unreachable") }
      // G6: a holder whose lock a waiter broke never reaches the issuer.
      if !Login.owns(owner, stamp: true) {
        self.discard(reserved)
        throw LoginError("lock-timeout")
      }
      let redeemed: Record?
      do {
        redeemed = try await self.redeem(saved)
      } catch {
        self.discard(reserved)
        throw error
      }
      if let redeemed {
        // A save that fails after the issuer answered, or that a sign-in, a sign-out, or another
        // refresh overtook, still returns the new login.
        return (try? self.commit(owner, reserved, redeemed, lost: .save)) ?? redeemed
      }
      self.discard(reserved)
      guard let now = try? self.load() else { throw LoginError("signed-out") }
      if now.accessToken == saved.accessToken {
        // G4: a holder whose lock a waiter broke leaves the login to the lock's owner, which may
        // be about to save the token's successor.
        if Login.owns(owner, stamp: false) { unlink(self.file) }
        throw LoginError("signed-out")
      }
      if now.expiresAt > wallMs() { return now }
      throw LoginError("signed-out")
    }
  }

  /// Redeems the refresh token of `saved`, or returns nil when the issuer refused it.
  func redeem(_ saved: Record) async throws -> Record? {
    if issuer == .chatgpt {
      let answer = try await Login.post(
        tokenUrl,
        body: JSON.object([
          ("client_id", .string(Login.issuers[.chatgpt]!.clientId)),
          ("grant_type", .string("refresh_token")), ("refresh_token", .string(saved.refreshToken)),
        ]).text, contentType: "application/json")
      if answer.status < 200 || answer.status > 299 {
        if answer.status == 401 { return nil }
        let codes = [
          "refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated",
          "invalid_grant",
        ]
        if codes.contains(where: { answer.body.contains("\"\($0)\"") }) { return nil }
        throw LoginError("issuer-unreachable")
      }
      let tokens = try Login.parse(answer.body)
      guard let access = tokens["access_token"]?.string, !access.isEmpty else {
        throw LoginError("issuer-unreachable")
      }
      if let id = tokens["id_token"]?.string, let account = Login.accountOf(id),
        account != saved.accountId
      {
        throw LoginError("issuer-unreachable")
      }
      return Record(
        accessToken: access, accountId: saved.accountId,
        expiresAt: Login.chatGptDeadline(tokens["expires_in"], access),
        refreshToken: tokens["refresh_token"]?.string ?? saved.refreshToken)
    }
    let answer = try await Login.post(
      tokenUrl,
      body: JSON.object([
        ("grant_type", .string("refresh_token")), ("refresh_token", .string(saved.refreshToken)),
        ("client_id", .string(Login.issuers[.claude]!.clientId)),
        ("scope", .string(Login.issuers[.claude]!.scope)),
      ]).text, contentType: "application/json")
    if answer.status == 400 || answer.status == 401 { return nil }
    if answer.status != 200 { throw LoginError("issuer-unreachable") }
    let tokens = try Login.parse(answer.body)
    guard let access = tokens["access_token"]?.string, !access.isEmpty,
      let refresh = tokens["refresh_token"]?.string, let expiresIn = tokens["expires_in"]?.number,
      expiresIn > 0
    else { throw LoginError("issuer-unreachable") }
    return Record(
      accessToken: access, accountId: nil, expiresAt: wallMs() + expiresIn * 1000,
      refreshToken: refresh)
  }

  /// Redeems a sign-in's code and saves the login under its lock.
  func finish(code: String, redirect: String, state: String, verifier: String) async throws {
    if issuer == .chatgpt {
      return try await finishChatGpt(code: code, redirect: redirect, verifier: verifier)
    }
    // The code exchange body, in a fixed field order.
    let answer = try await Login.post(
      tokenUrl,
      body: JSON.object([
        ("grant_type", .string("authorization_code")), ("code", .string(code)),
        ("redirect_uri", .string(redirect)),
        ("client_id", .string(Login.issuers[.claude]!.clientId)),
        ("code_verifier", .string(verifier)), ("state", .string(state)),
      ]).text, contentType: "application/json")
    if answer.status == 400 || answer.status == 401 { throw LoginError("refused") }
    if answer.status != 200 { throw LoginError("issuer-unreachable") }
    let tokens = try Login.parse(answer.body)
    // The checks on a token answer.
    let lifetime = (tokens["expires_in"]?.number ?? 0) * 1000
    let scopes = (tokens["scope"]?.string ?? "").split(separator: " ").map(String.init)
    let typeOk: Bool = {
      guard let type = tokens["token_type"] else { return true }
      return type.string?.lowercased() == "bearer"
    }()
    guard let access = tokens["access_token"]?.string, !access.isEmpty,
      let refresh = tokens["refresh_token"]?.string, !refresh.isEmpty,
      lifetime > Login.refreshMargin, typeOk, scopes.contains("user:profile"),
      scopes.contains("user:inference")
    else { throw LoginError("issuer-unreachable") }
    let record = Record(
      accessToken: access, accountId: nil, expiresAt: wallMs() + lifetime, refreshToken: refresh)
    try await locked { try self.save($0, record) }
  }

  /// The ChatGPT code exchange, a form body in Codex CLI's field order, and an answer whose
  /// `id_token` names the account. A browser and a device code sign-in share it.
  func finishChatGpt(code: String, redirect: String, verifier: String) async throws {
    // The form body, in a fixed field order.
    let form = Login.formEncode([
      ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect),
      ("client_id", Login.issuers[.chatgpt]!.clientId), ("code_verifier", verifier),
    ])
    let answer = try await Login.post(
      tokenUrl, body: form, contentType: "application/x-www-form-urlencoded")
    if answer.status == 400 || answer.status == 401 { throw LoginError("refused") }
    if answer.status < 200 || answer.status > 299 { throw LoginError("issuer-unreachable") }
    let tokens = try Login.parse(answer.body)
    guard let access = tokens["access_token"]?.string, !access.isEmpty,
      let refresh = tokens["refresh_token"]?.string,
      let account = tokens["id_token"]?.string.flatMap(Login.accountOf)
    else { throw LoginError("issuer-unreachable") }
    let record = Record(
      accessToken: access, accountId: account,
      expiresAt: Login.chatGptDeadline(tokens["expires_in"], access), refreshToken: refresh)
    try await locked { try self.save($0, record) }
  }

  /// POSTs `body` and reads the answer within `issuerWait`. A network failure or a missed
  /// deadline throws `issuer-unreachable`, so a refresh that stalls under the lock releases it.
  static func post(_ url: String, body: String, contentType: String) async throws
    -> (status: Int, body: String)
  {
    let controller = AbortController()
    // The deadline counts from here. The timer's task first waits for its turn on the actor, and a
    // wait counted from that turn could outlast the lock's `staleAge`.
    let deadline = SuspendingClock.now.advanced(by: .milliseconds(issuerWait))
    let timer = Task { @ZeptosActor in
      try? await Task.sleep(until: deadline, clock: .suspending)
      controller.abort()
    }
    defer { timer.cancel() }
    do {
      let response = try await HTTP.send(
        Transport.Request(
          body: Array(body.utf8), headers: Headers([("content-type", contentType)]),
          method: "POST", session: "", signal: controller.signal, url: url))
      let token = controller.signal.onAbort { response.body?.cancel() }
      defer { controller.signal.removeListener(token) }
      var bytes: [UInt8] = []
      while let chunk = try await response.body?.read() { bytes += chunk }
      if controller.signal.aborted { throw LoginError("issuer-unreachable") }
      return (response.status, String(decoding: bytes, as: UTF8.self))
    } catch {
      throw LoginError("issuer-unreachable")
    }
  }

  /// `text` parsed as a JSON object, or an `issuer-unreachable` failure.
  static func parse(_ text: String) throws -> JSON {
    guard let value = try? JSON.parse(text) else { throw LoginError("issuer-unreachable") }
    switch value {
    case .object, .array: return value
    default: throw LoginError("issuer-unreachable")
    }
  }

  /// When a ChatGPT token expires: `expires_in` from now, else its JWT `exp`, else never.
  static func chatGptDeadline(_ expiresIn: JSON?, _ access: String) -> Double {
    if let seconds = expiresIn?.number { return wallMs() + seconds * 1000 }
    if let exp = claims(access)?["exp"]?.number { return exp * 1000 }
    return noDeadline
  }

  /// The ChatGPT account an ID token names under `https://api.openai.com/auth`, or nil.
  static func accountOf(_ token: String) -> String? {
    claims(token)?["https://api.openai.com/auth"]?["chatgpt_account_id"]?.string
  }

  /// The claims of a JWT whose payload is unpadded base64url JSON.
  static func claims(_ token: String) -> JSON? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count > 1 else { return nil }
    let payload = String(parts[1])
    let allowed = payload.unicodeScalars.allSatisfy {
      CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_"
    }
    guard !payload.isEmpty, allowed, payload.count % 4 != 1 else { return nil }
    var base64 = payload.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    while base64.count % 4 != 0 { base64 += "=" }
    guard let data = Data(base64Encoded: base64), let value = try? JSON.parse([UInt8](data)),
      case .object = value
    else { return nil }
    return value
  }

  static func randomBytes(_ count: Int) -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
  }

  /// 32 random bytes in unpadded base64url.
  static func secret() -> String { base64url(randomBytes(32)) }

  static func base64url(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  /// The authorization URL: its query pairs in a fixed order.
  func authorization(challenge: String, redirect: String, state: String) -> String {
    let config = Login.issuers[issuer]!
    let pairs: [(String, String)] =
      issuer == .chatgpt
      ? [
        ("response_type", "code"), ("client_id", config.clientId), ("redirect_uri", redirect),
        ("scope", config.loginScope), ("code_challenge", challenge),
        ("code_challenge_method", "S256"), ("id_token_add_organizations", "true"),
        ("codex_cli_simplified_flow", "true"), ("state", state), ("originator", "codex_cli_rs"),
      ]
      : [
        ("code", "true"), ("client_id", config.clientId), ("response_type", "code"),
        ("redirect_uri", redirect), ("scope", config.loginScope), ("code_challenge", challenge),
        ("code_challenge_method", "S256"), ("state", state),
      ]
    let separator = authorizeUrl.contains("?") ? "&" : "?"
    return authorizeUrl + separator + Login.formEncode(pairs)
  }

  /// `pairs` as `URLSearchParams.toString()` writes them: `application/x-www-form-urlencoded`
  /// with `*-._` and alphanumerics kept and a space as `+`.
  static func formEncode(_ pairs: [(String, String)]) -> String {
    func encode(_ text: String) -> String {
      var out = ""
      for byte in text.utf8 {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
          UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "*"), UInt8(ascii: "-"),
          UInt8(ascii: "."), UInt8(ascii: "_"):
          out.append(Character(UnicodeScalar(byte)))
        case UInt8(ascii: " "): out += "+"
        default: out += String(format: "%%%02X", byte)
        }
      }
      return out
    }
    return pairs.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
  }

  /// A query's pairs as `URLSearchParams` reads them: `+` as a space, then percent-decoded.
  static func queryPairs(_ query: String) -> [(String, String)] {
    query.split(separator: "&").map { part in
      let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let decode = { (text: Substring) in
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
      }
      return (decode(pieces[0]), pieces.count > 1 ? decode(pieces[1]) : "")
    }
  }

  /// The code in `input`, a redirect to `redirect` or a pasted `code#state`, when it carries
  /// `state`.
  static func parseCallback(_ input: String, redirect: String, state: String) throws -> String {
    let invalid = LoginError("invalid-callback")
    if input.utf8.count > maxCallbackBytes { throw invalid }
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let found: (code: String?, state: String?)
    if !text.contains("://") {
      guard let hash = text.firstIndex(of: "#") else { throw invalid }
      found = (String(text[..<hash]), String(text[text.index(after: hash)...]))
    } else {
      guard let url = URLComponents(string: text), let want = URLComponents(string: redirect),
        url.scheme?.lowercased() == want.scheme?.lowercased(),
        url.host?.lowercased() == want.host?.lowercased(), url.port == want.port,
        (url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath)
          == (want.percentEncodedPath.isEmpty ? "/" : want.percentEncodedPath),
        url.fragment == nil, url.user == nil, url.password == nil,
        let query = url.percentEncodedQuery, !query.isEmpty
      else { throw invalid }
      let pairs = queryPairs(query)
      if pairs.contains(where: { $0.0 == "error" }) || pairs.filter({ $0.0 == "code" }).count > 1
        || pairs.filter({ $0.0 == "state" }).count > 1
      {
        throw invalid
      }
      found = (pairs.first { $0.0 == "code" }?.1, pairs.first { $0.0 == "state" }?.1)
    }
    guard let code = found.code, found.state == state, !code.isEmpty, code.utf8.count <= 8192
    else { throw invalid }
    if code.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
      throw invalid
    }
    return code
  }

  /// The loopback listener a sign-in's redirect reaches: one GET per connection, answered and
  /// closed, on Network.framework.
  final class Callback: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "zeptos.login.callback")
    /// The port the listener took.
    private(set) var port: UInt16 = 0
    /// Runs on the actor for each request: its method, its target, and how to answer it.
    var onRequest:
      (@ZeptosActor @Sendable (String, String, @escaping @Sendable (Int, String, String) -> Void)
        -> Void)?

    private init(listener: NWListener) { self.listener = listener }

    /// Listens on 127.0.0.1 at the first free port of `ports`, 0 for any. A fixed port that does
    /// not bind is tried `bindAttempts` times, `bindRetry` apart, and the first is asked once to
    /// cancel the sign-in that holds it, as Codex CLI's `bind_server` asks a waiting
    /// `codex login`. NWListener reports no errno for a failed bind, so every failure of a fixed
    /// port counts as one in use.
    static func listen(ports: [UInt16]) async throws -> Callback {
      for (index, port) in ports.enumerated() {
        let attempts = port == 0 ? 1 : Login.bindAttempts
        for attempt in 0..<attempts {
          let parameters = NWParameters.tcp
          parameters.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
          if let listener = try? NWListener(using: parameters) {
            let callback = Callback(listener: listener)
            if let bound = await callback.start() {
              callback.port = bound
              return callback
            }
          }
          if attempt == 0 && index == 0 && port != 0 { await cancelLogin(port: port) }
          if attempt + 1 < attempts { await sleep(ms: Login.bindRetry) }
        }
      }
      throw LoginError("callback-unavailable")
    }

    /// Sends Codex CLI's `GET /cancel` to the sign-in on `port`, within 2 s, and ignores the
    /// answer, since the bind that follows decides whether the port came free.
    @ZeptosActor static func cancelLogin(port: UInt16) async {
      let controller = AbortController()
      let timer = Task { @ZeptosActor in
        await sleep(ms: 2_000)
        controller.abort()
      }
      defer { timer.cancel() }
      guard
        let response = try? await HTTP.send(
          Transport.Request(
            body: [], headers: Headers([]), method: "GET", session: "",
            signal: controller.signal, url: "http://127.0.0.1:\(port)/cancel"))
      else { return }
      _ = try? await response.body?.read()
    }

    /// Starts the listener and returns its port, or nil when it could not bind.
    private func start() async -> UInt16? {
      await withCheckedContinuation { (done: CheckedContinuation<UInt16?, Never>) in
        let once = Once()
        listener.stateUpdateHandler = { [weak self] state in
          switch state {
          case .ready: once.run { done.resume(returning: self?.listener.port?.rawValue) }
          case .failed, .cancelled:
            once.run { done.resume(returning: nil) }
            self?.listener.cancel()
          default: break
          }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
      }
    }

    func close() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
      connection.start(queue: queue)
      read(connection, [])
    }

    private func read(_ connection: NWConnection, _ head: [UInt8]) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
        [weak self] data, _, complete, error in
        guard let self else { return connection.cancel() }
        let bytes = head + (data.map { [UInt8]($0) } ?? [])
        let text = String(decoding: bytes, as: UTF8.self)
        if text.contains("\r\n\r\n") {
          let line = text.prefix { $0 != "\r" }.split(separator: " ")
          let method = line.first.map(String.init) ?? ""
          let target = line.count > 1 ? String(line[1]) : ""
          let respond: @Sendable (Int, String, String) -> Void = { status, type, body in
            let reason = status == 200 ? "OK" : status == 404 ? "Not Found" : "Bad Request"
            let payload = Array(body.utf8)
            let head =
              "HTTP/1.1 \(status) \(reason)\r\nconnection: close\r\n"
              + "content-type: \(type); charset=utf-8\r\ncontent-length: \(payload.count)\r\n\r\n"
            connection.send(
              content: Data(Array(head.utf8) + payload),
              completion: .contentProcessed { _ in connection.cancel() })
          }
          let handler = self.onRequest
          Task { @ZeptosActor in handler?(method, target, respond) }
          return
        }
        if complete || error != nil || bytes.count > Login.maxCallbackBytes + 4096 {
          return connection.cancel()
        }
        self.read(connection, bytes)
      }
    }
  }

  /// Runs a closure once across threads.
  final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var ran = false
    func run(_ body: () -> Void) {
      lock.lock()
      let first = !ran
      ran = true
      lock.unlock()
      if first { body() }
    }
  }
}

/// Types of `login`.
public enum LoginPlugin {
  /// The plugin `login` returns, with the login's credentials for a provider's `plan`.
  public struct ReturnType: Sendable {
    /// The plugin, which adds the login as `client.actions("login", as: Login.self)`.
    public let plugin: Plugin
    /// The login.
    public let login: Login
    /// A Claude login's token for one request, for `anthropic`'s `plan`.
    public var plan: @ZeptosActor @Sendable () async throws -> String {
      let login = self.login
      return { try await login.plan() }
    }
    /// A ChatGPT login's credentials for one request, for `openai`'s `plan`.
    public var credentials: @ZeptosActor @Sendable () async throws -> OpenAI.Credentials {
      let login = self.login
      return { try await login.credentials() }
    }
  }
}

/// Subscription logins on the client, as `login()` in `zeptos/plugins`: the returned `plugin`
/// adds the login for `options.issuer` as `client.actions("login", as: Login.self)`, saved where
/// `zeptos login` saves it. Pass `plan` (Claude) or `credentials` (ChatGPT) as the provider's `plan`,
/// so requests send the login's token, refreshed past its deadline. TypeScript returns the
/// plugin with `plan` on it, which a Swift `Plugin` cannot carry.
public func login(_ options: Login.CreateOptions) -> LoginPlugin.ReturnType {
  let instance = Login.create(options)
  return LoginPlugin.ReturnType(
    plugin: Plugin.from(id: "login", clientActions: { _ in instance }), login: instance)
}
