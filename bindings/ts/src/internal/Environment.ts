/**
 * The environment facts for a directory, as `zeptos` gathers them in
 * `bindings/zig/host/environment.zig`. Node only, except {@link timezone}, which runs in every runtime.
 * @module
 */
import type * as Plugin from '../Plugin.js'

/** Returns the facts the harness tells the model about `root`, an absolute, resolved directory. */
export function gather(root: string): Plugin.Workspace['environment'] {
  const fs = process.getBuiltinModule('node:fs')
  const os = process.getBuiltinModule('node:os')
  const path = process.getBuiltinModule('node:path')

  return {
    arch: process.arch,
    isGit: (() => {
      for (let dir = root; ; dir = path.dirname(dir)) {
        if (fs.existsSync(path.join(dir, '.git'))) return true
        if (path.dirname(dir) === dir) return false
      }
    })(),
    osVersion: `${os.type()} ${os.release()}`,
    platform: process.platform,
    shell: path.basename(process.env.SHELL ?? 'bash'),
    workdir: root,
  }
}

/**
 * The IANA time zone the codex harness tells the model, read as `bindings/zig/host/environment.zig` reads
 * it: `TZ` without a leading colon, else the name after `zoneinfo/` in the `/etc/localtime` link.
 * `Intl` answers where neither exists, such as in a browser. It is not the first source, since
 * ICU renames zones, as `Etc/UTC` to `UTC`.
 */
export function timezone(): string {
  const tz = globalThis.process?.env?.TZ?.replace(/^:/, '')
  if (tz) return tz
  const link = (() => {
    try {
      return globalThis.process?.getBuiltinModule?.('node:fs')?.readlinkSync('/etc/localtime')
    } catch {
      return undefined
    }
  })()
  const at = link?.lastIndexOf('zoneinfo/') ?? -1
  if (link && at >= 0) return link.slice(at + 'zoneinfo/'.length)
  return Intl.DateTimeFormat().resolvedOptions().timeZone
}
