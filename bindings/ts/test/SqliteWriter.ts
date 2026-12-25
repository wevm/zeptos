/**
 * One writer of a SQLite file shared with another process, for `src/Store.test.ts`: it appends
 * COUNT rows to SCOPE of FILE through `Store.sqlite`, one append each, and exits 1 with the error
 * on stderr when an append throws. It prints `open` before it opens the store.
 *
 * Usage: `SqliteWriter.ts FILE SCOPE COUNT`
 * @module
 */
import { DatabaseSync } from 'node:sqlite'
import { Store } from 'zeptos'

const [file, scope, count] = process.argv.slice(2) as [string, string, string]
console.log('open')
const store = Store.sqlite(new DatabaseSync(file))
for (let i = 0; i < Number(count); i++) await store.append(scope, i, [`row ${i}`])
