/**
 * Trajectories: a session's events folded into one Harbor ATIF-v1.8 trajectory
 * (harbor-framework/harbor `rfcs/0001-trajectory-format.md`, Harbor 0.27.0), the document `zeptos exec
 * --trajectory` writes. The steps follow `bindings/zig/host/trajectory.zig`, which `zeptos` and the Zig SDK's
 * `Trajectory` share and which states the step rules and their differences from Harbor's
 * adapter. The `trajectory()` plugin of `zeptos/plugins` builds one with
 * `session.trajectory.get`: a prompt is a user step, a steered prompt one with `extra.steering`,
 * each assistant message opens an agent step that its model call's tool calls join, a result goes
 * to the step that holds its call, and a compaction is a system step. Each agent of the tree is
 * embedded as `agent-N`, which the result of the `spawn_agent` call that started it refers to.
 *
 * The trajectory keeps ATIF's snake_case keys, since it is an external format.
 * @module
 */

/** An ATIF-v1.8 trajectory, with the fields zeptos fills. */
export type Trajectory = {
  /** The agent that made the trajectory. */
  agent: {
    /** The model of the session's first request. */
    model_name?: string | undefined
    name: 'zeptos'
    /** The host's version, which `session.trajectory.get` takes. */
    version: string
  }
  /** Totals over the whole session. */
  final_metrics: {
    /** Output tokens of every completed request, the agents' included. */
    total_completion_tokens: number
    /** Input tokens of every completed request, the agents' included. */
    total_prompt_tokens: number
    total_steps: number
  }
  /** The ATIF version. */
  schema_version: 'ATIF-v1.8'
  /** The session's id. */
  session_id: string
  /** The steps in order. */
  steps: readonly Step[]
  /** Each agent of the tree that published events, in id order. */
  subagent_trajectories?: readonly Trajectory[] | undefined
  /** `agent-N` for agent N's embedded trajectory. */
  trajectory_id?: string | undefined
}

/** One step: a prompt, a model reply with its tool calls and results, or a compaction. */
export type Step = {
  /** `steering` for a prompt steered into a running request. */
  extra?: { steering: true } | undefined
  /** The prompt's or the reply's text. */
  message: string
  /** The trajectory's model, on agent steps. */
  model_name?: string | undefined
  /** The results of the step's tool calls, on agent steps. */
  observation?: { results: readonly Result[] } | undefined
  /** Who wrote the step: the model, the host, or the user. */
  source: 'agent' | 'system' | 'user'
  /** The step's position, from 1. */
  step_id: number
  /** The tool calls of the reply, on agent steps. */
  tool_calls?: readonly ToolCall[] | undefined
}

/** A tool call of an agent step. */
export type ToolCall = {
  /** The call's input object, or a non-object input as `{ value }`. */
  arguments: Readonly<Record<string, unknown>>
  /** The tool's name. */
  function_name: string
  /** The model's id for the call. */
  tool_call_id: string
}

/** A tool call's result. */
export type Result = {
  /** The text the model read. */
  content: string
  /** How the call ended, such as `completed` or `failed`. */
  extra?: { status: string } | undefined
  /** The `tool_call_id` of the call the result answers. */
  source_call_id: string
  /** The agent a `spawn_agent` call started. */
  subagent_trajectory_ref?: readonly { session_id: string; trajectory_id: string }[] | undefined
}
