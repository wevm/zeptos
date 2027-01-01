/**
 * The files of a shared session's prompts in a store (`src/remote/files.blood`, `specs/009-follow`
 * F10), as the Zig SDK's `bindings/zig/sdk/files.zig`. A device writes a prompt's files into its own store,
 * its sync copies them to the remote one, and the process that runs the session joins them for the
 * engine. A file's rows are its base64, cut every {@link pieceLength} characters.
 * @module
 */
import * as Store from '../Store.js'
import * as Remote from './Remote.js'

/** The characters of every row but a file's last, `piece_chars`. */
const pieceLength = 512 << 10
const pieces = new RegExp(`.{1,${pieceLength}}`, 'g')

/** The most decoded bytes the files of one prompt hold, `max_bytes`. */
const maxBytes = 22 << 20

/** The most rows one file fills. */
const maxRows = Math.ceil((4 * Math.ceil(maxBytes / 3)) / pieceLength)

/** Rows read at a time. */
const page = 8

/** The most a journal record holds besides its prompt and its files, `framing`. */
const framing = 4096

/** A file as a command names it, or with its data, as `client.inbox.send` sends it. */
export type Attachment = {
  bytes?: number | undefined
  data?: string | undefined
  media_type: string
  name?: string | undefined
  sha256?: string | undefined
}

/** Where the files of one session sit, and the module that reads a digest. */
export type Place = { id: string; module: Remote.Module; store: Store.Store }

const scopeOf = (place: Place, sha256: string) => `file/${place.id}/${sha256}`

/** Writes the files of a prompt, and returns how the command names them, or why it cannot. */
export async function keep(
  place: Place,
  list: readonly { data: string; mediaType: string; name?: string | undefined }[],
): Promise<readonly Attachment[] | 'invalid-command' | 'too-large'> {
  const named: { file: Attachment; rows: readonly string[]; scope: string }[] = []
  let total = 0
  for (const { data, mediaType, name = '' } of list) {
    const read = Remote.file(place.module, data)
    if (!read) return 'invalid-command'
    total += read.bytes
    if (total > maxBytes) return 'too-large'
    named.push({
      file: { bytes: read.bytes, media_type: mediaType, name, sha256: read.sha256 },
      rows: data.match(pieces) ?? [],
      scope: scopeOf(place, read.sha256),
    })
  }
  for (const { rows, scope } of named)
    for (const [at, row] of rows.entries()) await append(place.store, { at, rows: [row], scope })
  return named.map(({ file }) => file)
}

/** Appends rows of a file. Rows that stand there already are the same ones. */
async function append(
  store: Store.Store,
  options: { at: number; rows: readonly string[]; scope: string },
) {
  try {
    await store.append(options.scope, options.at, options.rows)
  } catch (error) {
    if (!(error instanceof Store.ConflictError)) throw error
  }
}

/**
 * How many of a file's `rows` rows `store` holds. The rows are too long to read them all, and most
 * scopes are empty, so it probes the first one and then halves the rest.
 */
export async function held(
  store: Store.Store,
  options: { rows: number; scope: string },
): Promise<number> {
  const { rows, scope } = options
  let low = 0
  let high = rows
  while (low < high) {
    const middle = low === 0 && high === rows ? 0 : low + Math.floor((high - low) / 2)
    const found = await store.read(scope, middle, 1)
    if (found.length > 0) low = middle + 1
    else high = middle
  }
  return low
}

/** The file `sha256` as base64, or `undefined` when the store does not hold all of it. */
export async function load(place: Place, sha256: string): Promise<string | undefined> {
  if (!/^[0-9a-f]{64}$/.test(sha256)) return undefined
  const rows: string[] = []
  while (rows.length <= maxRows) {
    const next = await place.store.read(scopeOf(place, sha256), rows.length, page)
    rows.push(...next)
    if (next.length < page) break
  }
  const data = rows.join('')
  return Remote.file(place.module, data)?.sha256 === sha256 ? data : undefined
}

/**
 * The file `sha256` from the device's own store, copied there from `remote` first when it lacks
 * rows. A copy that was cut goes on where it stopped.
 */
export async function fetch(
  place: Place,
  options: { remote: Store.Store; sha256: string },
): Promise<string | undefined> {
  const { remote, sha256 } = options
  const mine = await load(place, sha256)
  if (mine !== undefined || !/^[0-9a-f]{64}$/.test(sha256)) return mine
  const scope = scopeOf(place, sha256)
  for (let at = await held(place.store, { rows: maxRows, scope }); at < maxRows;) {
    const rows = await remote.read(scope, at, page)
    if (rows.length === 0) break
    await append(place.store, { at, rows, scope })
    at += rows.length
  }
  return load(place, sha256)
}

/**
 * The files of a command with their data, as the engine reads them. Refuses a file that is missing
 * or that does not match its digest or its size, and a prompt past what one request or one row of the store
 * holds.
 */
export async function fill(
  place: Place,
  command: { attachments?: readonly Attachment[] | undefined },
): Promise<readonly (Attachment & { data: string })[] | 'invalid-command' | 'too-large'> {
  const list = command.attachments ?? []
  const total = list.reduce(
    (sum, file) => sum + (file.data === undefined ? (file.bytes ?? 0) : 0),
    0,
  )
  if (total > maxBytes) return 'too-large'
  const { maxRowBytes } = place.store
  if (maxRowBytes !== undefined) {
    // A journal record holds the prompt and the files in base64, and a store keeps the record in
    // base64 too. A prompt's text in JSON is never shorter than in the record.
    const { length } = new TextEncoder().encode(JSON.stringify(command))
    if (((length + (total * 4) / 3 + framing) * 4) / 3 > maxRowBytes) return 'too-large'
  }
  const filled: (Attachment & { data: string })[] = []
  for (const file of list) {
    const data = file.data ?? (await load(place, file.sha256 ?? ''))
    if (data === undefined) return 'invalid-command'
    // The checks above counted the size that the command claims.
    if (file.data === undefined && Remote.sizeOf(data) !== file.bytes) return 'invalid-command'
    filled.push({ ...file, data })
  }
  return filled
}
