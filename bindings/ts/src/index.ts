/**
 * zeptos for TypeScript: durable coding agents on the zeptos engine, compiled to WebAssembly,
 * with the host capabilities it needs supplied from TypeScript. A client gives each session the
 * default plugins of `zeptos/plugins`' `defaults()`, so the harness's tools run in the working
 * directory on a host that reads files. `zeptos/lite` is the same API without them.
 * @module
 */
/** Messages between a session's devices that no store keeps. */
export * as Channel from './Channel.js'
/** Clients: the providers, store, and plugins that sessions share. */
export * as Client from './internal/Client.js'
/** The base error every zeptos error extends. */
export * as Errors from './Errors.js'
/** Agent events and their wire format. */
export * as Event from './Event.js'
export * as Hook from './Hook.js'
/** A session's inbox across processes that share a store. */
export * as Inbox from './Inbox.js'
/** The contract of a plugin, which adds a capability to a client and its sessions. */
export * as Plugin from './Plugin.js'
/** Providers: the model vendors a session sends model requests to. */
export * as Provider from './Provider.js'
/** Sessions: one agent conversation on one engine, and its log in the store. */
export * as Session from './Session.js'
/** Where sessions keep their logs, and the adapters that ship. */
export * as Store from './Store.js'
/** A session's events folded into one Harbor ATIF trajectory. */
export * as Trajectory from './Trajectory.js'
/** Transports: how a provider's requests reach its vendor. */
export * as Transport from './Transport.js'
/** A session's agent tree at one moment, with kinship queries. */
export * as Tree from './Tree.js'
/** A GPT-Live voice in front of a session. */
export * as Voice from './Voice.js'
