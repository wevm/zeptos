/**
 * A tool the host runs: one function the model calls by name, or a namespace of actions that a
 * Code Mode cell calls as `tools.<name>.<action>(input)`, as Zembed's `tool()` shapes them.
 * @module
 */
import * as Errors from '../Errors.js'
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that offers one tool the host runs. With `actions`, a Code Mode cell calls each
 * action as `tools.<name>.<action>(input)`, and a direct call names it `<name>__<action>`, since
 * the model APIs allow no dot in a tool name. Without, the model calls the tool `name`. An
 * action's `input` is a Standard Schema with Standard JSON Schema, such as a Zod schema: the model
 * reads its JSON Schema, and each call validates against it before `run` sees the input. A call
 * whose input fails reaches the model as an error with the schema's issues. Calls go through the
 * session, so the journal, `permit`, and hooks see them. Throws {@link Plugin.InvalidToolError}
 * for a name that is not an identifier or a schema without Standard JSON Schema.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos/lite'
 * import { codeMode, tool } from 'zeptos/plugins'
 * import { openai } from 'zeptos/providers'
 * import { z } from 'zod'
 *
 * const client = Client.create({
 *   plugins: [
 *     codeMode(),
 *     tool({
 *       actions: {
 *         track: {
 *           description: "Returns a player's track.",
 *           input: z.object({ name: z.string(), player: z.string() }),
 *           run: (input) => `${input.player}/${input.name}`,
 *         },
 *       },
 *       name: 'music',
 *     }),
 *   ],
 *   providers: [openai()],
 * })
 * ```
 */
export function tool<const name extends string, const schemas>(
  options: tool.ActionsOptions<name, schemas>,
): Plugin.Plugin<name>
export function tool<const name extends string, const schema extends tool.Schema | undefined>(
  options: tool.Options<name, schema>,
): Plugin.Plugin<name>
export function tool(
  options:
    | tool.ActionsOptions<string, Record<string, tool.Schema | undefined>>
    | tool.Options<string, tool.Schema | undefined>,
): Plugin.Plugin<string> {
  if (!identifier.test(options.name)) throw new Plugin.InvalidToolError({ name: options.name })

  // Each action's name as the model calls it, and the action, in the order the host wrote them.
  const entries: readonly (readonly [string, Action])[] =
    'actions' in options
      ? Object.entries(options.actions).map(([key, value]) => {
          if (!identifier.test(key)) throw new Plugin.InvalidToolError({ name: key })
          const action = typeof value === 'function' ? { run: value } : value
          return [`${options.name}__${key}`, action as Action] as const
        })
      : [[options.name, options as Action]]
  const actions = new Map(entries)
  const definitions = entries.map(([name, action]) => ({
    description: action.description ?? '',
    ...(action.effect ? { effect: action.effect } : {}),
    inputSchema: jsonSchema(name, action.input),
    name,
    ...(action.waits ? { waits: true } : {}),
  }))

  return Plugin.from({
    config: () => ({ tools: definitions }),
    id: options.name,
    ops: {
      tool: async (context, call) => {
        const action = actions.get(call.name)!
        const input = action.input ? await parse(action.input, call.input) : call.input
        call.signal.throwIfAborted()
        return action.run(input, { ...call, session: context.session })
      },
    },
  })
}

/** Types of {@link tool}. */
export declare namespace tool {
  /** A namespace of actions, each called as `tools.<name>.<action>(input)` in a cell. */
  type ActionsOptions<name extends string, schemas> = {
    /**
     * The actions, by name, each an identifier. Each action's `input` types its `run`, as Zembed's
     * `tool.Actions` does.
     */
    actions: {
      [key in keyof schemas]:
        | { run(input: unknown, context: Context): unknown }['run']
        | {
            description?: string | undefined
            effect?: Plugin.Tool['effect']
            input?: schemas[key]
            run: (input: Input<schemas[key]>, context: Context) => unknown
            waits?: Plugin.Tool['waits']
          }
    }
    /** The tool's name, an identifier unique among the client's tools, such as `music`. */
    name: name
  }

  /** What `run` receives besides its input: the call and the session that made it. */
  type Context = Omit<Plugin.ToolCall, 'input'> & Plugin.Context

  /** What `run` receives: the schema's output, or the model's input as JSON without a schema. */
  type Input<schema> = schema extends Schema
    ? NonNullable<schema['~standard']['types']>['output']
    : unknown

  /** An action, or a tool without its name. */
  type Definition<schema extends Schema | undefined> = {
    /** What the tool does, for the model. @default '' */
    description?: string | undefined
    /** What running the tool does, as {@link Plugin.Tool}'s `effect`. @default 'external' */
    effect?: Plugin.Tool['effect']
    /**
     * The schema of the tool's input, a Standard Schema with Standard JSON Schema. Without it the
     * model may pass any object.
     */
    input?: schema
    /** Runs one call with its validated input. Its result reaches the model as `ops.tool`'s. */
    run: (input: Input<schema>, context: Context) => unknown
    /** Whether a call lasts until its work ends, as {@link Plugin.Tool}'s `waits`. @default false */
    waits?: Plugin.Tool['waits']
  }

  /** One tool, which the model calls `name`. */
  type Options<name extends string, schema extends Schema | undefined> = Definition<schema> & {
    /** The tool's name, an identifier unique among the client's tools, such as `weather`. */
    name: name
  }

  /**
   * A Standard Schema with Standard JSON Schema, such as a Zod 4 schema. See
   * https://standardschema.dev.
   */
  type Schema<output = unknown> = {
    /** The Standard Schema interface, version 1, with its JSON Schema. */
    readonly '~standard': {
      /** Returns the JSON Schema of the input the schema accepts. */
      readonly jsonSchema: {
        readonly input: (options: { readonly target: string }) => Record<string, unknown>
      }
      /** Inferred types. Only the type checker reads them. */
      readonly types?: { readonly input: unknown; readonly output: output } | undefined
      /** Validates a value and returns its output or its issues. */
      readonly validate: (value: unknown) => Result<output> | Promise<Result<output>>
      /** Library name. */
      readonly vendor: string
      /** Interface version. */
      readonly version: 1
    }
  }

  /** A parsed value, or the issues that rejected it. */
  type Result<output> =
    | { readonly issues?: undefined; readonly value: output }
    | {
        readonly issues: readonly {
          readonly message: string
          readonly path?: readonly (PropertyKey | { readonly key: PropertyKey })[] | undefined
        }[]
      }
}

/** An action as the plugin runs it. */
type Action = {
  description?: string | undefined
  effect?: Plugin.Tool['effect']
  input?: tool.Schema | undefined
  run: (input: unknown, context: tool.Context) => unknown
  waits?: Plugin.Tool['waits']
}

/** A name a cell can write after `tools.`, without the `__` that joins a name to its action. */
const identifier = /^(?!.*__)[A-Za-z_$][A-Za-z0-9_$]*$/

/** The JSON Schema the model reads for `input`, as Zembed's `declarations()` asks for it. */
function jsonSchema(name: string, input: tool.Schema | undefined): Record<string, unknown> {
  if (!input) return { type: 'object' }
  const standard = input['~standard']
  if (typeof standard?.validate !== 'function' || typeof standard.jsonSchema?.input !== 'function')
    throw new Plugin.InvalidToolError({ name, schema: true })
  return standard.jsonSchema.input({ target: 'draft-2020-12' })
}

/** Validates `value` with `schema`, and throws its issues, each after its path, for the model. */
async function parse(schema: tool.Schema, value: unknown): Promise<unknown> {
  const result = await schema['~standard'].validate(value)
  if (!result.issues) return result.value
  const issues = result.issues.map((issue) => {
    const path = (issue.path ?? [])
      .map((part) => String(typeof part === 'object' ? part.key : part))
      .join('.')
    return path ? `${path}: ${issue.message}` : issue.message
  })
  throw new Errors.BaseError(issues.join('\n'))
}
