/**
 * Claude Code: Claude models on the login of the installed, signed-in `claude`.
 * @module
 */
import * as ClaudeCode from '../internal/ClaudeCode.js'
import type * as Provider from '../Provider.js'

/**
 * Returns a provider whose Claude requests run in the installed `claude` over stream-json, on the
 * login Claude Code holds, as `providers.claudeCode` does in the Zig SDK. Claude Code's own tools
 * stay off: each tool call it asks for runs in the session. Needs Node and Claude Code 2.1.302 or
 * later. {@link claudeCode.probe} reports whether `claude` is installed and signed in.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { claudeCode } from 'zeptos/providers'
 *
 * const client = Client.create({ providers: [claudeCode()] })
 * ```
 */
export function claudeCode(options: claudeCode.Options = {}): Provider.Provider<'claudeCode'> {
  const host = ClaudeCode.create(options)
  return {
    // The transport answers every request, so the URL only names the endpoint.
    baseUrl: 'claude-code://local',
    id: 'claudeCode',
    transport: {
      request: (request) => host.send(request.session, request.body, request.signal),
      type: 'http',
    },
  }
}

export declare namespace claudeCode {
  /** How to start `claude`. */
  type Options = ClaudeCode.Options
  /** What {@link claudeCode.probe} found. */
  type Status = ClaudeCode.Status
}

/**
 * Starts `claude`, sends only `initialize`, and returns its version and login. Calls no model.
 *
 * @example
 * ```ts
 * import { claudeCode } from 'zeptos/providers'
 *
 * const status = await claudeCode.probe()
 * if (status.state !== 'ready') console.log(status.state, status.message)
 * ```
 */
claudeCode.probe = (options: claudeCode.Options = {}): Promise<claudeCode.Status> =>
  ClaudeCode.probe(options)
