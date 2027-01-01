/**
 * The fold behind the `trajectory()` plugin: a session's events into one ATIF trajectory, with the
 * step rules of `bindings/zig/host/trajectory.zig` that `src/Trajectory.ts` names.
 * @module
 */
import type * as Event from '../Event.js'
import type { Result, Step, ToolCall, Trajectory } from '../Trajectory.js'

/** A step while events fold into it. */
type Fold = {
  completion: number
  model: string | undefined
  /** The agent step of the latest model call, which that call's tool calls join. */
  open: number | undefined
  prompt: number
  steps: {
    calls: ToolCall[]
    message: string
    modelCall: number | undefined
    results: (Result & { agent?: number | undefined })[]
    source: Step['source']
    steering: boolean
  }[]
}

/**
 * Returns the trajectory of a session's events, with each agent's events embedded as `agent-N`.
 * Events of other types, such as deltas, are skipped.
 *
 * @example
 * ```ts
 * import { Client, Event, Trajectory } from 'zeptos'
 *
 * const client = Client.create({ providers })
 * const session = await client.session.create({ id: 'main' })
 * const events: Event.Event[] = []
 * session.on('events', (batch) => events.push(...batch))
 * await session.wait(await session.send({ prompt: 'Fix the build' }))
 * const trajectory = Trajectory.from({ events, sessionId: session.id, version: '1.0.0' })
 * ```
 */
export function from(options: from.Options): Trajectory {
  const root = fold(options.events)
  const agents = [...(options.agents ?? new Map<number, readonly Event.Event[]>())]
    .filter((entry) => entry[1].length > 0)
    .sort((a, b) => a[0] - b[0])
    .map((entry) => [entry[0], fold(entry[1])] as const)
  return object(root, { agent: undefined, agents, options })
}

/** Types of {@link from}. */
export declare namespace from {
  type Options = {
    /** Each agent's events by its id, from the session's `child` listeners. */
    agents?: ReadonlyMap<number, readonly Event.Event[]> | undefined
    /** The session's events in the order it published them. */
    events: readonly Event.Event[]
    sessionId: string
    /** The host's version, written as the agent's. */
    version: string
  }
}

/** Folds `events` into steps, as `Trajectory.add` in `bindings/zig/host/trajectory.zig` does. */
function fold(events: readonly Event.Event[]): Fold {
  const state: Fold = { completion: 0, model: undefined, open: undefined, prompt: 0, steps: [] }
  const step = (
    source: Step['source'],
    options: { message: string; modelCall?: number | undefined; steering?: boolean | undefined },
  ) => {
    state.steps.push({
      calls: [],
      message: options.message,
      modelCall: options.modelCall,
      results: [],
      source,
      steering: options.steering ?? false,
    })
    return state.steps.length - 1
  }

  for (const event of events) {
    if (event.type === 'input.accepted') {
      state.open = undefined
      step('user', { message: event.payload.input, steering: event.payload.kind === 'steer' })
    } else if (event.type === 'run.started') state.model ??= event.payload.model
    else if (event.type === 'assistant.message')
      state.open = step('agent', {
        message: event.payload.text,
        modelCall: event.payload.modelCallIndex,
      })
    else if (event.type === 'tool.call') {
      // ATIF lists the calls the model made, and a cell's own calls are its `exec`'s.
      if (event.payload.parentCallId !== undefined) continue
      const call = event.payload.modelCallIndex
      const index =
        state.open !== undefined && state.steps[state.open]!.modelCall === call
          ? state.open
          : step('agent', { message: '', modelCall: call })
      state.open = index
      const input = event.payload.arguments
      // ATIF's field order, as `zeptos` writes it.
      state.steps[index]!.calls.push({
        tool_call_id: event.payload.callId,
        function_name: event.payload.tool,
        arguments:
          typeof input === 'object' && input !== null && !Array.isArray(input)
            ? (input as Record<string, unknown>)
            : { value: input ?? null },
      })
    } else if (event.type === 'tool.result') {
      const id = event.payload.callId
      // A result whose call no step holds is skipped.
      const holder = state.steps.find((entry) => entry.calls.some((c) => c.tool_call_id === id))
      if (!holder) continue
      // `spawn_agent` answers with the new agent's id (`agent_id`).
      const spawned =
        event.payload.tool === 'spawn_agent'
          ? /"agent_id":(\d+)/.exec(event.payload.result)?.[1]
          : undefined
      holder.results.push({
        agent: spawned === undefined ? undefined : Number(spawned),
        content: event.payload.result,
        extra: { status: event.payload.status },
        source_call_id: id,
      })
    } else if (event.type === 'model.compaction.completed') {
      state.open = undefined
      step('system', { message: 'Context compacted.' })
    } else if (event.type === 'run.completed') {
      state.prompt += event.payload.usage.inputTokens
      state.completion += event.payload.usage.outputTokens
    }
  }
  return state
}

/** The ATIF object of `state`, in the field order `zeptos` writes. */
function object(
  state: Fold,
  context: {
    /** The agent's id, or `undefined` for the root. */
    agent: number | undefined
    /** Each agent's fold by its id, embedded in the root's trajectory. */
    agents: readonly (readonly [number, Fold])[]
    options: from.Options
  },
): Trajectory {
  const { agent, agents, options } = context
  const steps = state.steps.map((entry, index): Step => ({
    step_id: index + 1,
    source: entry.source,
    ...(entry.source === 'agent' && state.model !== undefined ? { model_name: state.model } : {}),
    message: entry.message,
    ...(entry.calls.length > 0 ? { tool_calls: entry.calls } : {}),
    ...(entry.results.length > 0
      ? {
          observation: {
            results: entry.results.map((result): Result => ({
              source_call_id: result.source_call_id,
              content: result.content,
              ...(result.agent === undefined
                ? {}
                : {
                    subagent_trajectory_ref: [
                      { trajectory_id: `agent-${result.agent}`, session_id: options.sessionId },
                    ],
                  }),
              ...(result.extra ? { extra: result.extra } : {}),
            })),
          },
        }
      : {}),
    ...(entry.steering ? { extra: { steering: true } } : {}),
  }))
  // The root's totals include its agents' totals.
  const prompt = agents.reduce((sum, entry) => sum + entry[1].prompt, state.prompt)
  const completion = agents.reduce((sum, entry) => sum + entry[1].completion, state.completion)
  return {
    schema_version: 'ATIF-v1.8',
    session_id: options.sessionId,
    ...(agent === undefined ? {} : { trajectory_id: `agent-${agent}` }),
    agent: {
      name: 'zeptos',
      version: options.version,
      ...(state.model === undefined ? {} : { model_name: state.model }),
    },
    steps,
    final_metrics: {
      total_prompt_tokens: prompt,
      total_completion_tokens: completion,
      total_steps: steps.length,
    },
    ...(agents.length > 0
      ? {
          subagent_trajectories: agents.map((entry) =>
            object(entry[1], { agent: entry[0], agents: [], options }),
          ),
        }
      : {}),
  }
}
