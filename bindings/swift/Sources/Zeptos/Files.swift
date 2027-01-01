import CZeptos

/// The files of a shared session's prompts in a store (`src/remote/files.blood`, `specs/009-follow`
/// F10), as `internal/Files.ts`. A device writes a prompt's files into its own store, its sync
/// copies them to the remote one, and the process that runs the session joins them for the engine.
/// A file's rows are its base64, cut every `pieceLength` characters.
@ZeptosActor struct Files {
  /// The characters of every row but a file's last, `piece_chars`.
  private static let pieceLength = 512 << 10
  /// The most decoded bytes the files of one prompt hold, `max_bytes`.
  private static let maxBytes = 22 << 20
  /// The most rows one file fills.
  private static let maxRows = ((maxBytes + 2) / 3 * 4 + pieceLength - 1) / pieceLength
  /// Rows read at a time.
  private static let page = 8
  /// The most a journal record holds besides its prompt and its files, `framing`.
  private static let framing = 4096

  /// The session whose files these are.
  let id: String
  let store: Store

  private func scope(_ sha256: String) -> String { "file/\(id)/\(sha256)" }

  /// The digest and the size of a file from its base64, or nil for other text.
  private static func read(_ data: [UInt8]) throws -> (bytes: Int, sha256: String)? {
    let result = data.withUnsafeBufferPointer { zr_file($0.baseAddress, UInt32($0.count)) }
    guard let result else { throw BaseError("The remote module is out of memory.") }
    defer { zr_result_free(result) }
    if zr_result_kind(result) != 0 { return nil }
    let digest = UnsafeBufferPointer(
      start: zr_result_ptr(result), count: Int(zr_result_len(result)))
    return (Int(zr_result_value(result)), String(decoding: digest, as: UTF8.self))
  }

  private static func isDigest(_ text: String) -> Bool {
    text.utf8.count == 64
      && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  /// Writes the files of a prompt, and returns how the command names them. Throws `CommandError`
  /// for one that is not base64, or for too many bytes.
  func keep(_ list: [Session.Attachment]) async throws -> [JSON] {
    var named: [(file: JSON, scope: String, data: [UInt8])] = []
    var total = 0
    for attachment in list {
      let data = Array(attachment.data.utf8)
      guard let read = try Self.read(data) else {
        throw Session.CommandError(code: "invalid-command")
      }
      total += read.bytes
      if total > Self.maxBytes { throw Session.CommandError(code: "too-large") }
      let file = JSON.object([
        ("media_type", .string(attachment.mediaType)), ("name", .string(attachment.name ?? "")),
        ("sha256", .string(read.sha256)), ("bytes", .number(Double(read.bytes))),
      ])
      named.append((file, scope(read.sha256), data))
    }
    for (_, scope, data) in named {
      for (at, from) in stride(from: 0, to: data.count, by: Self.pieceLength).enumerated() {
        let piece = data[from..<min(data.count, from + Self.pieceLength)]
        try await append(scope, at, [String(decoding: piece, as: UTF8.self)])
      }
    }
    return named.map(\.file)
  }

  /// Appends rows of a file. Rows that stand there already are the same ones.
  private func append(_ scope: String, _ at: Int, _ rows: [String]) async throws {
    do { try await store.append(scope, at, rows) } catch is Store.ConflictError {}
  }

  /// How many of a file's `rows` rows `store` holds. The rows are too long to read them all, and
  /// most scopes are empty, so it probes the first one and then halves the rest.
  static func held(_ store: Store, scope: String, rows: Int) async throws -> Int {
    var low = 0
    var high = rows
    while low < high {
      let middle = low == 0 && high == rows ? 0 : low + (high - low) / 2
      if try await store.read(scope, middle, 1).isEmpty { high = middle } else { low = middle + 1 }
    }
    return low
  }

  /// The file `sha256` as base64, or nil when the store does not hold all of it.
  func load(_ sha256: String) async throws -> String? {
    guard Self.isDigest(sha256) else { return nil }
    var data: [UInt8] = []
    var count = 0
    while count <= Self.maxRows {
      let next = try await store.read(scope(sha256), count, Self.page)
      for row in next { data += Array(row.utf8) }
      count += next.count
      if next.count < Self.page { break }
    }
    guard try Self.read(data)?.sha256 == sha256 else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// The file `sha256` from the device's own store, copied there from `remote` first when it lacks
  /// rows. A copy that was cut goes on where it stopped.
  func fetch(_ sha256: String, from remote: Store) async throws -> String? {
    let mine = try await load(sha256)
    if mine != nil || !Self.isDigest(sha256) { return mine }
    let scope = scope(sha256)
    var at = try await Self.held(store, scope: scope, rows: Self.maxRows)
    while at < Self.maxRows {
      let rows = try await remote.read(scope, at, Self.page)
      if rows.isEmpty { break }
      try await append(scope, at, rows)
      at += rows.count
    }
    return try await load(sha256)
  }

  /// The files of a command with their data, as `send` takes them. Throws `CommandError` for a file
  /// that is missing or that does not match its digest or its size, and for a prompt past what one
  /// request or one row of the store holds.
  func fill(_ command: JSON) async throws -> [Session.Attachment] {
    let list = command["attachments"]?.array ?? []
    let total = list.reduce(0) { $0 + ($1["data"] == nil ? $1["bytes"]?.int ?? 0 : 0) }
    if total > Self.maxBytes { throw Session.CommandError(code: "too-large") }
    if let most = store.maxRowBytes {
      // A journal record holds the prompt and the files in base64, and a store keeps the record in
      // base64 too. A prompt's text in JSON is never shorter than in the record.
      let record = command.text.utf8.count + total * 4 / 3 + Self.framing
      if record * 4 / 3 > most { throw Session.CommandError(code: "too-large") }
    }
    var filled: [Session.Attachment] = []
    for file in list {
      var data = file["data"]?.string
      if data == nil {
        data = try await load(file["sha256"]?.string ?? "")
        // The checks above counted the size that the command claims.
        let padding = data?.suffix(2).filter { $0 == "=" }.count ?? 0
        let bytes = data.map { $0.utf8.count / 4 * 3 - padding }
        if bytes != file["bytes"]?.int { data = nil }
      }
      guard let data else { throw Session.CommandError(code: "invalid-command") }
      // The files go on as sent, and the engine refuses any that are not valid.
      filled.append(
        .init(
          data: data, mediaType: file["media_type"]?.string ?? "", name: file["name"]?.string))
    }
    return filled
  }
}

extension Session {
  /// Where the files of the session's prompts sit in its own store.
  var files: Files { Files(id: id, store: client.store) }

  /// Returns a file that a prompt of a shared session named, as base64, by the `sha256` of an
  /// `inputAccepted` event's attachment. The first call copies it from the client's `remote` to
  /// this device, and a copy that was cut goes on where it stopped. Nil when neither store holds
  /// the whole file, such as for a prompt that no shared session sent. Throws `Store.RemoteError`
  /// when the file is not on this device and the server does not answer.
  public static func file(_ session: Session, sha256: String) async throws -> String? {
    guard let base = session.client.options.remote else {
      return try await session.files.load(sha256)
    }
    return try await session.files.fetch(sha256, from: base.session?(session.id) ?? base)
  }

  /// Reads a file that a prompt of a shared session named. Same as `Session.file`.
  public func file(sha256: String) async throws -> String? {
    try await Session.file(self, sha256: sha256)
  }
}
