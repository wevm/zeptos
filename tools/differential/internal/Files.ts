/**
 * A filesystem in memory behind the `zw_fs_*` imports of the workspace module. Two hosts that start
 * equal and serve the same calls stay equal, so a report names each call, its answer and the files that
 * it left.
 * @module
 */
import * as Crypto from 'node:crypto'

/** What stands at a path. A link holds its target in `bytes`. */
type Node = { bytes: Uint8Array; kind: 'directory' | 'file' | 'link' | 'other'; modified: bigint }

/** A way in which a host answers a call out of the ordinary. */
export type Fault =
  | { kind: 'code'; text: string }
  /** An answer that does not fit, as of a directory that grows. Three in a row end a call. */
  | { kind: 'growing' }
  /** A read that returns more than it was asked for, or a `stat` of 20 bytes. */
  | { kind: 'wrong' }

/** One filesystem. Times count writes, so equal calls give equal times. */
export type Files = {
  /** Answers the call after the next `after` calls with `fault`. */
  fail: (after: number, fault: Fault) => void
  folder: (path: string) => void
  /** The functions that the module imports, for the memory it exports. */
  imports: (memory: () => WebAssembly.Memory) => WebAssembly.Imports
  link: (path: string, target: string) => void
  /** Returns at most this many bytes for each read from here on. */
  most: (bytes: number) => void
  /** Makes a path that is neither a file, a folder nor a link, such as a socket. */
  other: (path: string) => void
  /** Creates or replaces a file, as another program would, with the folders above it. */
  put: (path: string, bytes: Uint8Array | string) => void
  /** Removes a path and everything below it. */
  remove: (path: string) => void
  /** Empties the disk, its faults and its clock. */
  reset: () => void
  /** What the module asked since the last report, and the files when a call may have changed them. */
  take: () => string
}

class Refusal extends Error {
  code: string
  constructor(code: string) {
    super(code)
    this.code = code
  }
}

const decoder = new TextDecoder('latin1')
const empty = new Uint8Array(0)
/** An edit may replace each letter of a file, so a disk without a limit would grow past the memory. */
const maxFile = 16 << 20
const maxLinks = 40

/** Bytes as latin1, so that every path has one text. */
export function bytesOf(text: string): Uint8Array {
  return Uint8Array.from(Buffer.from(text, 'latin1'))
}

/** An empty disk. */
export function create(): Files {
  const nodes = new Map<string, Node>()
  const log: string[] = []
  const faults: { after: number; fault: Fault }[] = []
  let clock = 1_000n
  let most = Number.MAX_SAFE_INTEGER
  let changed = false

  const parts = (path: string) => path.split('/').filter((name) => name !== '' && name !== '.')

  /** Resolves each link of `path`. The last name may be missing, and is followed only on demand. */
  const walk = (path: string, follow: boolean): { node: Node | undefined; path: string } => {
    if (!path.startsWith('/')) throw new Refusal('ENOENT')
    const left = parts(path)
    let at = ''
    let links = 0
    while (left.length > 0) {
      const name = left.shift()!
      if (name === '..') {
        at = at.slice(0, Math.max(at.lastIndexOf('/'), 0))
        continue
      }
      if (name.length > 255) throw new Refusal('ENAMETOOLONG')
      const next = `${at}/${name}`
      const node = nodes.get(next)
      if (!node) {
        if (left.length > 0) throw new Refusal('ENOENT')
        return { node: undefined, path: next }
      }
      if (node.kind === 'link' && (follow || left.length > 0)) {
        if (++links > maxLinks) throw new Refusal('ELOOP')
        const target = decoder.decode(node.bytes)
        if (target.startsWith('/')) at = ''
        left.unshift(...parts(target))
        continue
      }
      if (node.kind !== 'directory' && left.length > 0) throw new Refusal('ENOTDIR')
      at = next
    }
    return { node: nodes.get(at), path: at === '' ? '/' : at }
  }

  const found = (path: string, follow = true) => {
    const at = walk(path, follow)
    if (!at.node) throw new Refusal('ENOENT')
    return { node: at.node, path: at.path }
  }

  const set = (path: string, kind: Node['kind'], bytes: Uint8Array = empty) => {
    changed = true
    nodes.set(path, { bytes, kind, modified: (clock += 1_000n) })
  }

  const makePath = (path: string) => {
    let at = ''
    for (const name of parts(path)) {
      const next = walk(`${at}/${name}`, true)
      if (next.node && next.node.kind !== 'directory') throw new Refusal('EEXIST')
      if (!next.node) set(next.path, 'directory')
      at = next.path === '/' ? '' : next.path
    }
  }

  const reset = () => {
    nodes.clear()
    nodes.set('', { bytes: empty, kind: 'directory', modified: 1_000n })
    nodes.set('/', nodes.get('')!)
    log.length = 0
    faults.length = 0
    clock = 1_000n
    most = Number.MAX_SAFE_INTEGER
    changed = true
  }
  reset()

  /** Makes a change of another program, which changes nothing where the disk refuses it. */
  const attempt = (make: () => void) => {
    try {
      make()
    } catch (error) {
      if (!(error instanceof Refusal)) throw error
    }
  }

  const folderOf = (path: string) => path.slice(0, path.lastIndexOf('/')) || '/'

  return {
    fail: (after, fault) => void faults.push({ after, fault }),
    folder: (path) => attempt(() => makePath(path)),
    imports(memory) {
      const view = () => new Uint8Array(memory().buffer)
      const text = (ptr: number, len: number) => decoder.decode(view().subarray(ptr >>> 0, (ptr >>> 0) + len))

      const serve = (name: string, path: string, more: string, out: number, cap: number, make: () => Uint8Array) => {
        const fault = faults.find((entry) => entry.after === 0)?.fault
        for (const entry of faults.splice(0)) if (entry.after > 0) faults.push({ ...entry, after: entry.after - 1 })

        const status = (() => {
          try {
            if (fault?.kind === 'code') throw new Refusal(fault.text)
            if (fault?.kind === 'growing') return cap + 1
            const bytes = make()
            if (fault?.kind === 'wrong' && name === 'stat') return 20
            if (fault?.kind === 'wrong' && name === 'read') return cap + 1
            if (bytes.length <= cap) view().set(bytes, out >>> 0)
            return bytes.length
          } catch (error) {
            if (!(error instanceof Refusal)) throw error
            if (error.code === 'ENOENT') return -1
            const reason = bytesOf(error.code).subarray(0, cap)
            view().set(reason, out >>> 0)
            return -2 - reason.length
          }
        })()
        log.push(`${name} ${path}${more} -> ${status}`)
        return status
      }

      type Call = (ptr: number, len: number, out: number, cap: number) => number
      const plain = (name: string, make: (path: string) => Uint8Array): Call => (ptr, len, out, cap) =>
        serve(name, text(ptr, len), '', out, cap, () => make(text(ptr, len)))

      return {
        env: {
          zw_fs_list: plain('list', (path) => {
            const at = found(path)
            if (at.node.kind !== 'directory') throw new Refusal('ENOTDIR')
            const names = [...nodes.keys()].filter((key) => key !== '' && key !== '/' && folderOf(key) === at.path)
            // A disk lists names in no order, and this one in the order they were made.
            return bytesOf(names.map((key) => `${key.slice(key.lastIndexOf('/') + 1)}\0`).join(''))
          }),
          zw_fs_make_path: plain('make_path', (path) => {
            makePath(path)
            return empty
          }),
          zw_fs_read: (ptr: number, len: number, offset: bigint, max: number, out: number, cap: number) =>
            serve('read', text(ptr, len), ` ${offset} ${max} ${cap}`, out, cap, () => {
              const { node } = found(text(ptr, len))
              if (node.kind === 'directory') throw new Refusal('EISDIR')
              const from = Number(offset)
              // A large file takes at most 64 more reads.
              return node.bytes.subarray(from, from + Math.min(max, Math.max(most, node.bytes.length >> 6)))
            }),
          zw_fs_read_link: plain('read_link', (path) => {
            const { node } = found(path, false)
            if (node.kind !== 'link') throw new Refusal('EINVAL')
            return node.bytes
          }),
          zw_fs_real_path: plain('real_path', (path) => bytesOf(found(path).path)),
          zw_fs_remove: plain('remove', (path) => {
            const at = found(path, false)
            if (at.node.kind === 'directory') throw new Refusal('EPERM')
            nodes.delete(at.path)
            changed = true
            return empty
          }),
          zw_fs_stat: (ptr: number, len: number, follow: number, out: number, cap: number) =>
            serve('stat', text(ptr, len), ` ${follow}`, out, cap, () => {
              const { node } = found(text(ptr, len), follow === 1)
              const bytes = new Uint8Array(24)
              const fields = new DataView(bytes.buffer)
              fields.setUint32(0, ['file', 'directory', 'link', 'other'].indexOf(node.kind), true)
              fields.setBigUint64(8, BigInt(node.bytes.length), true)
              fields.setBigInt64(16, node.modified, true)
              return bytes
            }),
          zw_fs_write_atomic: (ptr: number, len: number, data: number, dataLen: number, out: number, cap: number) =>
            serve('write_atomic', text(ptr, len), ` ${dataLen}`, out, cap, () => {
              const path = walk(text(ptr, len), false)
              const parent = nodes.get(folderOf(path.path))
              if (parent?.kind !== 'directory') throw new Refusal('create temp file: ENOTDIR')
              if (path.node?.kind === 'directory') throw new Refusal('rename: EISDIR')
              if (dataLen > maxFile) throw new Refusal('write: ENOSPC')
              set(path.path, 'file', view().slice(data >>> 0, (data >>> 0) + dataLen))
              return empty
            }),
        },
      }
    },
    link(path, target) {
      attempt(() => {
        makePath(folderOf(path))
        set(walk(path, false).path, 'link', bytesOf(target))
      })
    },
    most: (bytes) => void (most = bytes),
    other(path) {
      attempt(() => {
        makePath(folderOf(path))
        set(walk(path, false).path, 'other')
      })
    },
    put(path, bytes) {
      attempt(() => {
        makePath(folderOf(path))
        const at = walk(path, true)
        if (at.node?.kind === 'directory') return
        set(at.path, 'file', typeof bytes === 'string' ? new TextEncoder().encode(bytes) : bytes)
      })
    },
    remove(path) {
      changed = true
      for (const key of [...nodes.keys()]) if (key === path || key.startsWith(`${path}/`)) nodes.delete(key)
    },
    reset,
    take() {
      const asked = log.splice(0)
      if (!changed) return asked.join('\n')
      changed = false
      const files = [...nodes].map(([path, node]) => {
        const sum = Crypto.createHash('sha1').update(node.bytes).digest('hex')
        return `${path} ${node.kind} ${node.modified} ${node.bytes.length} ${sum}`
      })
      return [...asked, ...files].join('\n')
    },
  }
}
