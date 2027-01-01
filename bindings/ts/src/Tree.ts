/**
 * A session's agent tree at one moment, with kinship (`specs/010-tree`): every node and its parent,
 * and the queries derived from `parent` alone. `session.tree()` returns one. Mirrors the Zig
 * SDK's `Tree` (`bindings/zig/sdk/tree.zig`), where `relation` and `relatives` are methods.
 * @module
 */

import type * as Provider from './Provider.js'

/** The seven agent statuses. */
export type Status =
  | 'closed'
  | 'closing'
  | 'completed'
  | 'failed'
  | 'interrupted'
  | 'pending'
  | 'running'

/** A child result can reach the host, the parent or a node in the same tree. */
export type Recipient = 'host' | 'parent' | number

/** One recipient or a list of one to sixteen recipients. */
export type Completion = Recipient | readonly Recipient[]

/** One node of the tree. */
export type Node = {
  /** The root's depth is 0, and a child's is its parent's plus one. */
  depth: number
  /** The harness that runs the node's model. */
  harness: Provider.Harness
  /** The node's id. The root is 0, and an id is never handed out twice. */
  id: number
  /**
   * Which of the session's `agentLabels` the agent that started the node gave it, or `undefined`
   * without one.
   */
  label?: string | undefined
  /** The root and retained agents run in the foreground. */
  mode: 'background' | 'foreground'
  /** The model the node runs. */
  model: string
  /** The node's parent, or `undefined` for the root. */
  parentId: number | undefined
  /** The agent's initial prompt, empty for the root. */
  prompt: string
  /** The id of the provider that the node runs on. */
  provider: string
  /** The stable id of this node's session and event log. */
  sessionId: string
  /** The node's status. */
  status: Status
}

/** Every node in id order, the root first. */
export type Tree = {
  /** Every node in id order, the root first. */
  nodes: readonly Node[]
}

/**
 * How `to` is related to `from`: the steps up from `from` to their lowest common ancestor, then
 * down to `to`. A parent is `{ up: 1, down: 0 }`, a child `{ up: 0, down: 1 }`, a sibling
 * `{ up: 1, down: 1 }`, an uncle `{ up: 2, down: 1 }`, and a cousin `{ up: 2, down: 2 }`.
 */
export type Relation = {
  /** The steps down from the common ancestor to `to`. */
  down: number
  /** The steps up from `from` to the common ancestor. */
  up: number
}

/**
 * Callers at most `maxUp` steps up to the common ancestor and between 1 and `maxDown` steps down
 * from it to the target.
 */
export type Rule = {
  /** @default 255 */
  maxDown?: number | undefined
  /** @default 0 */
  maxUp?: number | undefined
}

/** The host's policy over kinship: a {@link Rule} per management action. */
export type Policy = {
  /** Who may set a node's budget. */
  budget?: Rule | undefined
  /** Who may close a node and every open node below it. */
  close?: Rule | undefined
  /** Who may send a node a delegate message, which replaces its task. */
  delegate?: Rule | undefined
  /** Who may interrupt a node's turn. */
  interrupt?: Rule | undefined
}

/**
 * How node `to` is related to node `from`, or `undefined` when either id is not in the tree.
 *
 * @example
 * ```ts
 * import { Tree } from 'zeptos'
 *
 * const relation = Tree.relation(session.tree(), { from: 2, to: 0 })
 * ```
 */
export function relation(tree: Tree, options: relation.Options): Relation | undefined {
  const from = ancestry(tree, options.from)
  const to = ancestry(tree, options.to)
  if (!from || !to) return undefined
  // The lowest common ancestor is the deepest node both chains hold.
  const common = from.find((id) => to.includes(id))
  if (common === undefined) return undefined
  return { down: to.indexOf(common), up: from.indexOf(common) }
}

/** Types of {@link relation}. */
export declare namespace relation {
  type Options = { from: number; to: number }
}

/**
 * The ids of the nodes at `{ up, down }` from node `of`, in id order. Siblings are `{ up: 1,
 * down: 1 }`, uncles `{ up: 2, down: 1 }`, and cousins `{ up: 2, down: 2 }`.
 *
 * @example
 * ```ts
 * import { Tree } from 'zeptos'
 *
 * const siblings = Tree.relatives(session.tree(), { down: 1, of: 2, up: 1 })
 * ```
 */
export function relatives(tree: Tree, options: relatives.Options): number[] {
  return tree.nodes
    .filter((node) => {
      const r = relation(tree, { from: options.of, to: node.id })
      return r?.up === options.up && r.down === options.down
    })
    .map((node) => node.id)
}

/** Types of {@link relatives}. */
export declare namespace relatives {
  type Options = { down: number; of: number; up: number }
}

/** The node's id, then each ancestor's up to the root, or `undefined` for an unknown id. */
function ancestry(tree: Tree, id: number): readonly number[] | undefined {
  const chain: number[] = []
  for (let node = tree.nodes[id]; node; node = tree.nodes[node.parentId ?? -1]) chain.push(node.id)
  return chain.length > 0 ? chain : undefined
}
