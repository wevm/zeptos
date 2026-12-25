import Foundation

// The eight filesystem primitives the workspace exports of the static library call
// (`src/workspace/wasm.zig`), which `zeptos-workspace.wasm` imports from `env` and
// `internal/Workspace.ts` answers with Node's synchronous `fs` calls. Each answers with POSIX
// calls in the same way: a status of `n >= 0` bytes written to `out` when they fit, -1 for
// ENOENT, or `-2 - n` with an `n` byte error text, the errno name Node reports as `error.code`.
// They are public only so the linker resolves the library's references to them.

/// A failed primitive, with the text Node's `error.code` holds.
struct FsFailure: Error {
  let code: String
}

/// The name Node gives `errno`, such as `EACCES`, or `E<n>` for one this table lacks.
func errnoName(_ code: Int32) -> String {
  let names: [Int32: String] = [
    EPERM: "EPERM", ENOENT: "ENOENT", ESRCH: "ESRCH", EINTR: "EINTR", EIO: "EIO", ENXIO: "ENXIO",
    E2BIG: "E2BIG", ENOEXEC: "ENOEXEC", EBADF: "EBADF", ECHILD: "ECHILD", EDEADLK: "EDEADLK",
    ENOMEM: "ENOMEM", EACCES: "EACCES", EFAULT: "EFAULT", EBUSY: "EBUSY", EEXIST: "EEXIST",
    EXDEV: "EXDEV", ENODEV: "ENODEV", ENOTDIR: "ENOTDIR", EISDIR: "EISDIR", EINVAL: "EINVAL",
    ENFILE: "ENFILE", EMFILE: "EMFILE", ENOTTY: "ENOTTY", ETXTBSY: "ETXTBSY", EFBIG: "EFBIG",
    ENOSPC: "ENOSPC", ESPIPE: "ESPIPE", EROFS: "EROFS", EMLINK: "EMLINK", EPIPE: "EPIPE",
    EAGAIN: "EAGAIN", ELOOP: "ELOOP", ENAMETOOLONG: "ENAMETOOLONG", ENOTEMPTY: "ENOTEMPTY",
    EDQUOT: "EDQUOT", ENOTSUP: "ENOTSUP", EOVERFLOW: "EOVERFLOW", ECANCELED: "ECANCELED",
    EADDRINUSE: "EADDRINUSE", EADDRNOTAVAIL: "EADDRNOTAVAIL", ECONNREFUSED: "ECONNREFUSED",
    ECONNRESET: "ECONNRESET", ENETUNREACH: "ENETUNREACH", ETIMEDOUT: "ETIMEDOUT",
  ]
  return names[code] ?? "E\(code)"
}

/// The failure of the call that just set `errno`, after `step` when there is one.
func posixFailure(_ step: String? = nil) -> FsFailure {
  let name = errnoName(errno)
  return FsFailure(code: step.map { "\($0): \(name)" } ?? name)
}

/// Writes an answer into `out` and returns the import's status.
private func answer(
  _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32, _ body: () throws -> [UInt8]
) -> Int32 {
  do {
    let bytes = try body()
    if bytes.count <= Int(cap) && !bytes.isEmpty {
      bytes.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: bytes.count) }
    }
    return Int32(bytes.count)
  } catch {
    return failed(out, cap, error)
  }
}

/// Writes a failure's text into `out` and returns its status, -1 for ENOENT.
private func failed(_ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32, _ error: Error) -> Int32 {
  let code = (error as? FsFailure)?.code ?? describe(error)
  if code == "ENOENT" { return -1 }
  let reason = Array(code.utf8.prefix(Int(cap)))
  if !reason.isEmpty {
    reason.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: reason.count) }
  }
  return -2 - Int32(reason.count)
}

/// The path the library passed.
private func path(_ ptr: UnsafePointer<UInt8>?, _ len: UInt32) -> String {
  guard let ptr, len > 0 else { return "" }
  return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(len)), as: UTF8.self)
}

/// Whether `path` names a directory, following links.
private func isDirectory(_ path: String) -> Bool {
  var info = stat()
  return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
}

/// `mkdir -p`, as Node's `mkdirSync` with `recursive`: an existing directory is no error, and
/// each directory it creates takes `mode`.
func makePath(_ path: String, mode: mode_t = 0o777) throws {
  var missing: [String] = []
  var at = path
  // Walks up to the first directory that exists or that this call creates.
  while true {
    if mkdir(at, mode) == 0 { break }
    if errno == EEXIST && isDirectory(at) { break }
    let parent = (at as NSString).deletingLastPathComponent
    guard errno == ENOENT, !parent.isEmpty, parent != at else { throw posixFailure() }
    missing.append(at)
    at = parent
  }
  for dir in missing.reversed() where mkdir(dir, mode) != 0 {
    if errno == EEXIST && isDirectory(dir) { continue }
    throw posixFailure()
  }
}

@_cdecl("zw_fs_real_path")
public func _zwFsRealPath(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    guard let resolved = realpath(path(ptr, len), nil) else { throw posixFailure() }
    defer { free(resolved) }
    return Array(String(cString: resolved).utf8)
  }
}

@_cdecl("zw_fs_stat")
public func _zwFsStat(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ follow: UInt32,
  _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    var info = stat()
    let p = path(ptr, len)
    if (follow == 1 ? stat(p, &info) : lstat(p, &info)) != 0 { throw posixFailure() }
    let kind: UInt32 = {
      switch info.st_mode & S_IFMT {
      case S_IFREG: return 0
      case S_IFDIR: return 1
      case S_IFLNK: return 2
      default: return 3
      }
    }()
    let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    var bytes = [UInt8](repeating: 0, count: 24)
    withUnsafeBytes(of: kind.littleEndian) { bytes.replaceSubrange(0..<4, with: $0) }
    withUnsafeBytes(of: UInt64(info.st_size).littleEndian) { bytes.replaceSubrange(8..<16, with: $0) }
    withUnsafeBytes(of: mtime.littleEndian) { bytes.replaceSubrange(16..<24, with: $0) }
    return bytes
  }
}

@_cdecl("zw_fs_read_link")
public func _zwFsReadLink(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) * 4)
    let n = readlink(path(ptr, len), &buffer, buffer.count)
    if n < 0 { throw posixFailure() }
    return buffer[0..<n].map { UInt8(bitPattern: $0) }
  }
}

@_cdecl("zw_fs_read")
public func _zwFsRead(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ offset: UInt64, _ max: UInt32,
  _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  // `max <= cap`, so the bytes go to `out` directly and the answer is only their count.
  precondition(max <= cap)
  let fd = open(path(ptr, len), O_RDONLY | O_CLOEXEC)
  if fd < 0 { return failed(out, cap, posixFailure()) }
  defer { close(fd) }
  let n = pread(fd, out, Int(max), off_t(offset))
  if n < 0 { return failed(out, cap, posixFailure()) }
  return Int32(n)
}

@_cdecl("zw_fs_list")
public func _zwFsList(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    guard let dir = opendir(path(ptr, len)) else { throw posixFailure() }
    defer { closedir(dir) }
    var names: [UInt8] = []
    while let entry = readdir(dir) {
      let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
        Array(raw.prefix(Int(entry.pointee.d_namlen)))
      }
      if name == [46] || name == [46, 46] { continue }
      names += name + [0]
    }
    return names
  }
}

@_cdecl("zw_fs_make_path")
public func _zwFsMakePath(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    try makePath(path(ptr, len))
    return []
  }
}

@_cdecl("zw_fs_remove")
public func _zwFsRemove(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    if unlink(path(ptr, len)) != 0 { throw posixFailure() }
    return []
  }
}

@_cdecl("zw_fs_write_atomic")
public func _zwFsWriteAtomic(
  _ ptr: UnsafePointer<UInt8>?, _ len: UInt32, _ data: UnsafePointer<UInt8>?, _ dataLen: UInt32,
  _ out: UnsafeMutablePointer<UInt8>, _ cap: UInt32
) -> Int32 {
  answer(out, cap) {
    try writeAtomic(path(ptr, len), UnsafeBufferPointer(start: data, count: Int(dataLen)))
    return []
  }
}

/// An atomic write, as `writeAtomic` in `internal/Workspace.ts`: a temporary file beside the path,
/// synced, given the existing file's mode, then renamed over it. A failure names its step.
private func writeAtomic(_ path: String, _ bytes: UnsafeBufferPointer<UInt8>) throws {
  var info = stat()
  let mode: mode_t? = stat(path, &info) == 0 ? info.st_mode & 0o7777 : nil
  let dir = (path as NSString).deletingLastPathComponent
  let temp = (dir as NSString).appendingPathComponent(
    ".\((path as NSString).lastPathComponent).\(randomUUID()).tmp")
  let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_TRUNC | O_CLOEXEC, 0o644)
  if fd < 0 { throw posixFailure("create temp file") }
  do {
    var at = 0
    while at < bytes.count {
      let n = write(fd, bytes.baseAddress! + at, bytes.count - at)
      if n < 0 { throw posixFailure("write") }
      at += n
    }
    if fsync(fd) != 0 { throw posixFailure("sync") }
  } catch {
    close(fd)
    unlink(temp)
    throw error
  }
  close(fd)
  do {
    if let mode, chmod(temp, mode) != 0 { throw posixFailure("permissions") }
    if rename(temp, path) != 0 { throw posixFailure("rename") }
  } catch {
    unlink(temp)
    throw error
  }
}
