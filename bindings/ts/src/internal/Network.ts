/**
 * Whether a request failed because the machine has no network, so the engine waits for one and
 * counts no attempt (`specs/003-retry` R13). `bindings/zig/host/dialer.zig` decides it for the Zig host.
 * @module
 */
import type * as os from 'node:os'

type Globals = {
  navigator?: { onLine?: boolean }
  process?: { getBuiltinModule?: (name: string) => unknown }
}

/**
 * Whether `error`, which `fetch` rejected with, says that the request never left the machine.
 * Node and Bun name the cause in `code`. A browser names none, and its `navigator.onLine` is
 * false. A runtime that reports neither, as Deno does, returns false.
 */
export function offline(error: Error): boolean {
  if (error.name === 'TimeoutError') return false
  if ((globalThis as Globals).navigator?.onLine === false) return true
  switch (codeOf(error)) {
    // The name server did not answer.
    case 'EAI_AGAIN':
      return true
    // macOS reports a wrong name and a machine without a network alike.
    case 'EHOSTUNREACH':
    case 'ENETDOWN':
    case 'ENETUNREACH':
    case 'ENOTFOUND':
      return !routed()
    default:
      return false
  }
}

/** The system's error code: Bun sets it on the error, and Node on its cause. */
function codeOf(error: Error & { code?: unknown }): unknown {
  const cause = error.cause as { code?: unknown } | null | undefined
  return cause?.code ?? error.code
}

/**
 * Whether an interface may reach past this machine. An idle tunnel on macOS keeps a link-local IPv6
 * address. An IPv4 one, `169.254.0.0/16`, routes on in some virtual machines, so it counts.
 */
function routed(): boolean {
  const builtin = (globalThis as Globals).process?.getBuiltinModule?.('node:os')
  if (!builtin) return true
  const interfaces = (builtin as typeof os).networkInterfaces()
  return Object.values(interfaces)
    .flatMap((addresses) => addresses ?? [])
    .some((address) => !address.internal && !/^fe[89ab]/i.test(address.address))
}
