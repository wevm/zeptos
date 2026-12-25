# tree

A session's agent tree: every agent is a node with a fixed parent, and kinship decides who may message, manage, and hear from whom. `src/core/tree.zig` is the pure `step` over the node table, and `Tree.tla` its model. Messages travel through each node's inbox (`specs/008-inbox`). The word for a node's children is children, never subagents.

Status: approved by jxom on {{date:2026-11-19}}, with the three decisions below as written, and the amended E4 with the policy decisions on the same day.

jxom removed E7 (Wake) on {{date:2026-11-22}} with the decision that no agent waits on another (Decisions on waiting). A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **Ids come from one counter and a parent must exist.** A spawn refuses an unknown parent and takes the next id. A restore refuses id 0, a duplicate id, and an unknown parent. It keeps the counter at the largest id seen, so a restore never reuses one.
- **Only ancestors manage by default.** The default policy lets a node manage only its descendants. A list entry has `can_manage` for a non-closing node the caller may manage, and `can_message` for a started node that is not closing or closed.
- **Close goes leaves first.** A close lists a subtree children before parents and stops nodes in that order.
- **A completion reaches the parent once per revision.** The host claims each `(node, revision)` route before it delivers the completion to the parent, confirms it after, and routes it again after a failure.
- **A cap bounds concurrency.** A spawn past the limit, 16 resident nodes at one depth by default, fails with `sub-agent concurrency limit of N has been reached; try delegation again later`.
- **Completions go to the parent.** A completion that reaches a running parent turn joins it as a steer, and one that reaches an idle parent starts a turn.

## The model

Nodes `1..N`, where node 1 is the root, which the core numbers 0 and which runs for the whole behavior.

A running node spawns a child with a grant from `Grants`, as the host does for any started node (D-10), and the host starts the child. Running nodes send messages, read the oldest, finish once, spend, and close subtrees.

The host stops a closed subtree lowest first, among nodes whose children all reached closed.

The host carries a finished child's route in two steps. It delivers into the parent's journal under the key (node, revision), then confirms in the tree. A crash between them loses the confirmation.

A node is `absent`, `pending`, `running`, `completed`, `closing`, or `closed`. The model leaves out `interrupted` and `failed`, which the core treats as `completed`.

All features at once reached 2,205,362 states on three nodes when the model still had waits. So TLC checks the design on five configs:

| Config | Nodes | Depth | Unread | Budget | Grants | Spends | Messages | Crashes | States |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `tree` | 4 | 2 | 1 | 3 | 1 | 1 | 0 | 0 | 29,175 |
| `tree-crashy` | 3 | 2 | 1 | 2 | 1 | 1 | 1 | 1 | 34,156 |
| `tree-messages` | 3 | 2 | 2 | 2 | 1 | 0 | 2 | 0 | 19,709 |
| `tree-budget` | 3 | 2 | 1 | 3 | 1 or 2 | 2 | 0 | 0 | 5,848 |
| `tree-kin` | 4 | 2 | 1 | 3 | 1 | 1 | 0 | 0 | 54,023 |

`Kin` is the policy's `max_up` for closing: 0 in the first four configs, the default rule, and 2 in `tree-kin`, where siblings, uncles, and cousins close each other.

Three witnesses show the configs are not vacuous. A stop drops an unread message (`WitnessDropped`). The host carries a route again after a crash to a parent whose journal holds its key (`WitnessResent`). On `tree-kin` a node closes a node that is not its descendant (`WitnessSideClose`).

## Laws

- **E1. Structure, across restores: a node's parent and depth never change, and depth is the parent's plus one and at most `max_depth`. No cycle exists, and no id repeats.** Inv `Structure`. Mutation `spec:ignore_depth`, `code:ignore_depth`. Test `sim:tree`.
- **E2. Delivery: a target admits a message at most once, in its sender's order, and reads it, refuses it, or drops it on close. A refusal or drop notifies the sender, and a node holds at most `limits.unread` unread messages, refusing a send past it.** Inv `Delivery`. Mutation `spec:no_cap`, `code:no_cap`. Test `sim:tree`.
- **E3. Completion: each finished revision of a node reaches its parent exactly once, across restores of either.** Inv `CompletionOnce`, and Property `CompletionArrives` under weak fairness of delivering, confirming, recovering, and stopping. Mutation `spec:admit_again`, `code:admit_again`. Test `sim:tree`.
- **E4. Authority: only the host, or a node the policy allows per action at relation `(up, down)` to the target with `down >= 1`, interrupts, closes, delegates, or sets a budget. Every message goes to a started node that is not closing, and the default policy allows only `up = 0`, a strict ancestor.** Inv `Authority`. Mutation `spec:any_caller`, `code:any_caller`. Test `scenario:agents-list`.
- **E5. Close: closing a node closes its descendants first. A closed node holds no unread message and receives no child.** Inv `CloseOrder`. Mutation `spec:parent_first`, `code:parent_first`. Test `sim:tree`.
- **E6. Budget: a node's own spending plus the grants it holds for its open children never exceeds its own grant. A closed child's unspent grant returns to its parent.** Inv `Budgeted`. Mutation `spec:overspend`, `code:overspend`. Test `lab:tree`.

The other planted bugs in `check.tsv` and `mutations.json` are `reuse_id` (E1), `newest_first` (E2), `no_recover` and `recover_always` (E3), `message_closing` (E4), and `keep_unread` and `host_spawn_closed` (E5).

The tree sim (`src/sim/tree.zig`) catches `ignore_depth`, `no_cap`, `admit_again`, `message_closing`, `parent_first`, and `host_spawn_closed`, and the `agents-list` scenario catches `any_caller`. No host reaches three: `newest_first`, since each host lists one pending message per read, `recover_always`, since a restore rebuilds no routed count, and `overspend`, since no host meters spending. The lab catches all three.

E6 holds for no host today. `src/tree/tree.zig` refuses `budget_usd` and grants every child 0, so no host steps `spend` or `budget`, and the law stands for the core alone until a host meters spending.

## What the engine and the hosts do with it

The SDK extends D-9 outside the model. Status: pending jxom approval.

The root owns each child through `owner/<child>`. Its `log/<child>` counts committed events, including the first event at sequence zero. A live delta advances no cursor. Close stops writes but retains the log. Neither the cursor nor a request id grants access to a node.

Withdrawal removes only the named host prompt from the child's mail. After delivery the child's engine decides cancellation by request id. Neither operation closes the subtree. The SDK tests exercise this boundary. E2 and E3 still govern steers and parent delivery.

The host commits `create_id` under the parent before the first drive. A retry with another role or task conflicts. A model cannot close that node or its ancestors. An explicit host close stops the subtree and preserves the receipt.

An idle host task releases its place without changing its status or parent. New tasks and direct messages compete for resident places. Recovery reads the tree directory and checks parent journals for completions. Idle leaves defer replay until use. The lab models no eviction.

- **Kinship.** `State.relation(a, b)` returns the steps up to the common ancestor and down to `b`, and `State.isAncestor` the strict ancestor relation, both from `parent` alone. A test checks them against explicit ancestor chains on every pair of every tree of up to seven nodes (874 trees).
- **Named lists.** The named lists, such as `siblings` and `cousins`, land with the SDK.
- **Policy.** `State.policy` holds a `Rule` per management action (`delegate`, `interrupt`, `close`, `budget`), and the default rule allows messages between any two started nodes, management by strict ancestors, completions to the parent. The Zig SDK sets it with `Session.Options.policy`.
- **Tools.** In the engine wiring, the model's tools are `spawn_agent`, `send_agent_message`, `list_agents`, `interrupt_agent`, `close_agent`, and `submit_result`, offered only when `max_depth` is above 0. The engine offers no `wait_agent` tool (Decisions on waiting).
- **SDKs.** `child.create` assigns a task. `child.list` pages nodes by ID and optional depth. The full tree includes the root.

## Design choices

These are the spec's choices D-2 to D-10:

- **D-2.** The root is node 0 and takes messages from any agent (jxom, {{date:2026-11-22}}). jxom asked that any agent may message any other, for example a parent, grandparent, uncle, or cousin. The core admits any pair but a node and itself (E2, E4), so no law changes.
- **D-2 at the root.** The tree serves a message to the root as a completion: steered into its running turn or starting one. `list_agents` lists the root as agent 0.
- **D-3.** Every parent learns when a child completes, not only the root.
- **D-4.** Every event carries its node id.
- **D-5.** The core reserves each budget at creation.
- **D-6.** A list entry adds `depth` and `relation` to `parent_agent_id`, `can_message`, and `can_manage`.
- **D-7.** With `relative_addressing`, which is off by default, `send_agent_message` takes `"parent"` for the caller's parent and `list_agents` takes a `relation` filter of `up` and `down`. With the option off agents address each other by id only.
- **D-8.** No agent waits on another: the engine offers no `wait_agent`. A child's completion always goes to its parent, steered into a running turn or starting one of an idle parent.
- **D-9.** The host talks to a child alone (jxom, {{date:2026-11-22}}). A turn the host's prompt starts on a child is a conversation outside the core. It finishes no revision, so E3 routes nothing. `limits.unread` bounds its queued prompts as E2 bounds a node's unread messages.
- **D-9 steers.** A host steer into a turn the parent assigned is a host message the core admits and reads (E2). That turn's revision reaches the parent (E3).
- **D-10.** An agent spawns in a conversation with the host (jxom, {{date:2026-11-23}}). The core counts no conversation as a turn. So the host spawns the child for the agent, under any started parent (`HostSpawn` in the model). The same depth (E1), budget (E6), and id rules apply.
- **D-10 completions.** The child is the agent's own, and its completions go into the agent's conversations. A completion steers into a running one, or starts one of an idle agent, and waits out an assigned turn. E3 holds as before, since each revision still reaches its parent once.
- **D-10 closed nodes.** A closed node receives no child from the host either (E5, planted `host_spawn_closed`).

## Decisions (jxom, {{date:2026-11-19}})

- **`max_depth` defaults to 0**, so the tree tools appear only when a host asks for them, and the bound is what E1 needs to be model-checked.
- **`limits.unread` defaults to 64**, and a refused message notifies the sender.
- **Concurrency has a limit per depth** (`children.max_concurrent`), 16 by default. A spawn counts resident nodes at the child's depth in one scan of at most 100,000 children. A model-created child keeps its place under `maxAgents` even after close.

## Decisions on the policy (jxom, {{date:2026-11-19}})

A policy is data: for each management action (`delegate`, `wait`, `interrupt`, `close`, `budget`) a rule `{ max_up, max_down }`. The policy allows a caller at `relation(caller, target) = (up, down)` when `up <= max_up`, `down <= max_down`, and `down >= 1`.

The bound `down >= 1` holds for every policy, so no node manages itself or one of its ancestors. That keeps a close from stopping its own caller. The default is `{ max_up = 0, max_down = 255 }` for every action. A host that lets siblings wait on each other sets `wait = { max_up = 1 }`, which also admits a sibling's descendants.

Once a wait may target a node that is not a descendant, two nodes can wait on each other, and neither turn can end. The core refuses a wait whose target already waits on the caller, directly or through a chain of waits.

- **The rule shape is two bounds per action**, not an arbitrary function. So the model checks every policy of the shape by its bounds. A host cannot write a rule that lets a node close its own ancestor.
- **The core refuses a wait cycle** with a new refusal, `cycle`, worded `agent N already waits on you, directly or through other agents`.
- **jxom removed the `wait` rule and the `cycle` refusal on {{date:2026-11-22}}** with `wait_agent` (Decisions on waiting).
- **Only the host sets the override**: `Session.Options.policy` in the Zig SDK, and the same option in TypeScript (`policy` on `Session.create`). `zeptos` keeps the default and has no flag.

## Decisions on waiting (jxom, {{date:2026-11-22}})

"Agents in the tree should never wait for each other and instead they ping each other."

A parent blocked in `wait_agent` read nothing else until a child ended or the wait timed out. So a host's steer to a waiting root reached its model only then (kitchen-sink session `ca40f033`: two steers landed 48 s late).

- **No agent has `wait_agent`.** The core has no `wait` event, the `wait` rule leaves `Policy`, and the `cycle` refusal goes. E4 no longer lists waiting, and E7 leaves with its invariant, mutations, and witnesses. `Kin` now bounds closing only, and `WitnessSideClose` replaces `WitnessSideWait`.
- **A completion is a callback.** It goes to the parent as mail. The mail steers into a running turn, which reads it at its next model call, or starts a turn of an idle parent.
- **Unread steers return to the mail.** A steer the turn did not read when it failed or ended cancelled goes back to the mail with a new request id. The model checks delivery (E3) without timing, so the model stays unchanged.
- **Agents reach each other with `send_agent_message`, `interrupt_agent`, and `close_agent`,** as before.
