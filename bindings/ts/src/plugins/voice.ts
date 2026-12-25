/**
 * Voice: a realtime voice in front of a session, created from the session.
 * @module
 */
import * as Plugin from '../Plugin.js'
import * as Voice from '../Voice.js'

/**
 * Returns a plugin that adds `session.voice.create`, which puts a voice in front of the session.
 * Same as `Voice.create(session, options)`, and the Zig SDK's `session.voice`. Its `provider`
 * is the voice vendor, and its `instructions` the voice model's instructions, of each voice that
 * names none.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { voice } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 * import { gptLive } from 'zeptos/voices'
 *
 * const client = Client.create({
 *   plugins: [voice({ provider: gptLive({ apiKey: process.env.OPENAI_API_KEY }) })],
 *   providers: [anthropic()],
 * })
 * const session = await client.session.create()
 * const live = await session.voice.create({ voice: 'marin' })
 * const answer = await live.connect({ sdp: offer })
 * ```
 */
export function voice<const provider extends Voice.Provider = Voice.Provider<'gpt-live'>>(
  options: voice.Options<provider> = {},
): Plugin.Plugin<'voice', voice.Actions<provider>> {
  return Plugin.from({
    actions: (context) => ({
      create: (create = {}) =>
        Voice.create(context.session, {
          ...create,
          instructions: create.instructions ?? options.instructions,
          provider: create.provider ?? options.provider,
        }),
    }),
    id: 'voice',
  }) as Plugin.Plugin<'voice', voice.Actions<provider>>
}

/** Types of {@link voice}. */
export declare namespace voice {
  type Actions<fallback extends Voice.Provider = Voice.Provider<'gpt-live'>> = {
    /** Creates a voice in front of the session. Same as `Voice.create`. */
    create<const provider extends Voice.Provider = fallback>(
      options?: Voice.create.Options<provider>,
    ): Promise<Voice.Voice<provider>>
  }
  type Options<provider extends Voice.Provider = Voice.Provider<'gpt-live'>> = {
    /**
     * The instructions of each voice that names none, in place of zeptos's coding-agent ones.
     * @default zeptos's coding-agent instructions
     */
    instructions?: string | undefined
    /** The voice vendor of each voice that names none, from `zeptos/voices`. @default gptLive() */
    provider?: provider | undefined
  }
}
