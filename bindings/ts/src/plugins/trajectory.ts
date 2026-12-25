/**
 * Trajectories: a session's work as one Harbor ATIF-v1.8 trajectory, the document
 * `zeptos exec --trajectory` writes.
 * @module
 */
import * as Event from '../Event.js'
import * as Fold from '../internal/Trajectory.js'
import * as Plugin from '../Plugin.js'
import type * as Trajectory from '../Trajectory.js'

/**
 * Returns a plugin that adds `session.trajectory.get`, which folds the session's log in the
 * client's store into one ATIF trajectory, with each agent the session started since it opened
 * embedded as `agent-N`. Read it after `wait` or `settle`, once the store holds the events. The Zig
 * SDK's `plugins.trajectory` and `session.trajectory()`.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { trajectory } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const client = Client.create({
 *   plugins: [trajectory()],
 *   providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
 * })
 * const session = await client.session.create()
 * await session.wait(await session.send({ prompt: 'Fix the failing test' }))
 * const document = await session.trajectory.get({ version: '1.0.0' })
 * ```
 */
export function trajectory(): Plugin.Plugin<'trajectory', trajectory.Actions> {
  return Plugin.from({
    actions: (context) => {
      const session = context.session
      // The tree publishes agents' events only to listeners, so they are kept from here on.
      const agents = new Map<number, readonly Event.Event[]>()
      session.on('child', (child) =>
        agents.set(child.id, [...(agents.get(child.id) ?? []), ...child.events]),
      )
      return {
        async get(options) {
          const events: Event.Event[] = []
          for (;;) {
            const rows = await session.client.store.read(`log/${session.id}`, events.length, 256)
            for (const row of rows) events.push(Event.fromWire(JSON.parse(row) as Event.Wire))
            if (rows.length < 256) break
          }
          return Fold.from({ agents, events, sessionId: session.id, version: options.version })
        },
      }
    },
    id: 'trajectory',
  })
}

/** Types of {@link trajectory}. */
export declare namespace trajectory {
  type Actions = {
    /** Returns the session's trajectory so far. */
    get(options: get.Options): Promise<Trajectory.Trajectory>
  }

  namespace get {
    type Options = {
      /** The host's version, written as the agent's. */
      version: string
    }
  }
}
