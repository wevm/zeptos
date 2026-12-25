/**
 * zeptos/plugins: the features a client and its sessions can have, each added with
 * `Client.create`'s `plugins`.
 * @module
 */
/** Code Mode: the model calls its tools from JavaScript cells. */
export { codeMode } from './codeMode.js'
/** The default plugins a client from `zeptos` gives each session. */
export { defaults } from './defaults.js'
/** Runs the harness's tool calls on a `zeptos hand` process. */
export { hand } from './hand.js'
/** Subscription logins on the client, shared with `zeptos login`. */
export { login } from './login.js'
/** MCP servers whose tools each session offers after the harness's own. */
export { mcp } from './mcp.js'
/** The session's Zembed sandbox, which runs its Code Mode cells. */
export { sandbox } from './sandbox.js'
/** Serves the client's store over HTTP, with a fallback brain for its sessions. */
export { server } from './server.js'
/** Sends the session's deltas to the host live instead of the log. */
export { stream } from './stream.js'
/** A tool the host runs, or a namespace of actions a Code Mode cell calls. */
export { tool } from './tool.js'
/** A session's events as a Harbor ATIF trajectory. */
export { trajectory } from './trajectory.js'
/** A GPT-Live voice in front of a session, created from the session. */
export { voice } from './voice.js'
/** The harness's own tools in one directory. */
export { workspace } from './workspace.js'
