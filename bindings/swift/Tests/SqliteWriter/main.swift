// One writer of a SQLite file shared with other processes, for `SqliteTests.swift`, as
// `bindings/ts/test/SqliteWriter.ts` does: it appends COUNT rows to SCOPE of FILE through
// `Store.sqlite`, one append each, and exits 1 with the error on stderr when an append throws.
//
// Usage: `SqliteWriter FILE SCOPE COUNT`
import Foundation
import SQLite3
import Zeptos

let arguments = CommandLine.arguments
var database: OpaquePointer?
guard sqlite3_open(arguments[1], &database) == SQLITE_OK, let database else { exit(1) }
do {
  let store = try await Store.sqlite(database)
  for i in 0..<(Int(arguments[3]) ?? 0) { try await store.append(arguments[2], i, ["row \(i)"]) }
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(1)
}
