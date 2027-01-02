# 010. Agent tree

**The agent tree records which agent started which.
It derives authority, completion, close order and budget from that one fixed relation.**

## Motivation

An agent can start other agents, and each one runs as a session of its own. The model writes the
calls that message, interrupt and close them. A wrong call can stop an agent whose work someone
still needs, including the caller's own ancestor.

The sessions also finish, fail and crash in any order. A parent must learn each result once,
although the process may die between the child's end and the parent's next model call.

Agents that wait for each other add a third hazard. A blocked agent reads neither the user nor its
other children, and two agents that wait on each other never end.

## Design

### Nodes

A **node** is one agent. Node 0 is the **root**, the session that the host opened. Every other node
has a parent that never changes. IDs come from one counter, so no ID returns after a close or a
restart. The [core](../../src/core/tree.zig) holds the table of nodes.

```mermaid
stateDiagram-v2
    [*] --> pending: spawn
    pending --> running: host starts the session
    running --> finished: turn ends
    finished --> running: mail
    pending --> closing: close
    running --> closing: close
    finished --> closing: close
    closing --> closed: stopped, every child closed
    closed --> [*]
```

`finished` stands for three statuses: `completed`, `interrupted` and `failed`. Each finish raises the
node's **revision** by one. A node is **open** until it is `closing`, and **started** once it is open
and past `pending`.

A node spawns only its own children, only during its turn. A node at depth $D$, the host's
`max_depth`, spawns none. $D$ is 0 by default, so a session has no agent tools unless its host asks.

### Kinship

Write $a \preceq b$ when $a$ is $b$ or an ancestor of $b$. Let $d(a)$ be the depth of $a$, with
$d(0) = 0$. Any two nodes share the root, so they have a deepest common ancestor $m$, the greatest
depth with $m \preceq a$ and $m \preceq b$. **Kinship** is the pair of distances through $m$:

$$
\mathit{relation}(a, b) = (\mathit{up}, \mathit{down})
  = \bigl(d(a) - d(m), d(b) - d(m)\bigr) .
$$

```text
              0                 relation(4, x), as (up, down)
            /   \
           1     2              x = 1   (1, 0)   parent
          / \     \             x = 0   (2, 0)   grandparent
         3   4     5            x = 6   (0, 1)   child
             |                  x = 3   (1, 1)   sibling
             6                  x = 2   (2, 1)   uncle
                                x = 5   (2, 2)   cousin
```

The core computes the pair from `parent` alone, in at most $2D$ steps up the tree. It stores no
other relation that could disagree with the parents.

### Policy

A node **manages** another when it delegates to it, interrupts it, closes it or sets its budget. The
host's **policy** holds one rule per action, and each rule is two numbers, $U$ (`max_up`) and $W$
(`max_down`). Let $(\mathit{up}, \mathit{down}) = \mathit{relation}(c, t)$. Caller $c$ may act on
target $t$ exactly when

$$
\mathit{up} \le U
\quad\text{and}\quad
1 \le \mathit{down} \le W .
$$

The defaults are $U = 0$ and $W = 255$: only strict ancestors manage. The host itself is exempt. The
amended E4 states this policy. The SDKs take it as the session option `policy`, and the command line
always uses the default.

The lower bound on $\mathit{down}$ belongs to the core, and no host can remove it. It protects the
caller and all its ancestors:

1. $\mathit{down} = 0$ means $d(t) = d(m)$. Since $m \preceq t$, that holds exactly when $m = t$,
   and so exactly when $t \preceq c$.
2. An allowed close therefore has $t \not\preceq c$.
3. A close of $t$ stops the set $\lbrace x : t \preceq x \rbrace$ and nothing else.
4. Suppose that set held some $a \preceq c$, the caller or an ancestor. Then
   $t \preceq a \preceq c$, which contradicts step 2.

A wide policy can still let siblings or cousins close each other. The proof covers the caller's own
line, on which it depends to finish its turn and report.

### Messages

Any running agent may message any started node except itself, whatever their kinship. Only a
`delegate` message replaces a task, and it needs the `delegate` rule. No agent can delegate to the
root.

Each node holds at most `limits.unread` messages that it has not read, 64 by default. The send past
that returns a refusal to its sender. A **deferred** message starts a turn of its own once the node
is idle. An **urgent** one steers into the running turn.

A read moves a finished node back to `running`. The next finish then makes a new revision.

### Completions

A **completion** reports a child's finish to its parent. The host carries it as a **route** with two
steps: deliver it into the parent's mail, then confirm it in the tree. The parent's
[journal](../006-journal/README.md) keeps the key $(\mathit{node}, \mathit{revision})$ as part of
the request ID.

```mermaid
sequenceDiagram
    participant C as Child 4
    participant T as Tree
    participant P as Parent 1
    C->>T: finish, revision 3
    T->>T: save the row
    T->>P: mail, completion of 4
    Note over P: idle: starts a turn<br/>running: steers into it
    P->>P: journal request agent-completion-4.3
    Note over T,P: crash and restart
    T->>P: revision 3 in the journal?
    P-->>T: yes, so no second delivery
```

Completions that wait together share one prompt, such as `agent-completion-4.3+5.1`. A child that
finished twice before the parent read either appears once, at its latest revision.

A turn can fail or be cancelled before it reads a completion steered into it. The tree puts that
completion back in the mail, and the next attempt adds `~N` to the request ID.

### No agent waits

The agent tools are `spawn_agent`, `send_agent_message`, `list_agents`, `interrupt_agent`,
`close_agent` and `submit_result`. None of them waits for a result. A parent ends its turn or goes
on with other work, free to read a steer from the user, and the completion comes to it.

`interrupt_agent` is the one call that blocks. It returns once the target's turn has stopped, which the
host can force. If the caller itself closes meanwhile, the call ends at once.

### Providers

An agent runs on its parent's provider unless `spawn_agent` names another one of the client. The
tool offers `provider` only when the client has two or more that can run agents. It lists each
provider's models, up to 32, and otherwise says that the provider runs any model it serves.

The host places the child, since the tree knows no models. The tree then starts it at its model's
own effort, or refuses the call and starts nothing:

| The call names | The tree |
| --- | --- |
| No provider, and a model that only another provider lists | Names that provider, and never guesses who pays |
| A provider that the tool does not list | Refuses it |
| Another provider and no model | Asks for a model |
| Another provider, and a model that agents cannot run there | Refuses it |

The two agents exchange prompts and results as text. No request holds the private reasoning of an
agent on another provider.

### Labels

A host can list labels, at most 16. `spawn_agent` then takes one of them as `label`, and the tree
keeps it with the agent across restarts. The tree refuses a label that the host did not list, and
starts nothing. An agent without a label has none, also one from before the host listed any.

The tree reads no meaning into a label. It changes no authority, completion or limit, and the host's
instructions tell the model what each one stands for. A label stays after the host stops listing it.

### Close

A close marks the target and every open node below it `closing` in one step. From then on none of
them admits a message or a child. The host then stops, repeatedly, the lowest `closing` ID whose
children are all closed.

```text
close(1), where 1 has children 3 and 4, and 4 has child 6

step        0         1          3          4          6
mark     running   closing    closing    closing    closing
stop 3      .         .       closed        .          .
stop 6      .         .          .          .       closed
stop 4      .         .          .       closed        .
stop 1      .      closed        .          .          .
```

No agent outlives its parent, since a node with an open child is never the next to stop. Each pass
closes one node, so the table's size bounds the passes. A stopped node drops its unread mail, and no
host tells the senders.

### Budgets

For node $v$, let $g_v$ be its **grant**, $s_v$ what it **spent** and $h_v$ what it **holds** for
its open children $O(v)$. The core keeps this invariant for every node, by law E6:

$$
h_v = \sum_{c \in O(v)} g_c
\qquad\text{and}\qquad
s_v + h_v \le g_v .
$$

| Event | Condition | Effect |
| --- | --- | --- |
| $v$ spawns $c$ with grant $g$ | $g \le g_v - s_v - h_v$ | $g_c = g$, and $h_v$ rises by $g$ |
| $v$ spends $u$ | $u \le g_v - s_v - h_v$ | $s_v$ rises by $u$ |
| $v$'s child $c$ gets the new grant $g$ | $g \ge s_c + h_c$ and $s_v + h_v - g_c + g \le g_v$ | $h_v$ rises by $g - g_c$, then $g_c = g$ |
| $v$'s child $c$ closes | every child of $c$ is closed | $h_v$ falls by $g_c$, and $s_v$ rises by $s_c$ |

The first three conditions restate the bound after the change. At a close $h_c = 0$, so
$s_c \le g_c$ and the sum $s_v + h_v$ cannot grow. The unspent $g_c - s_c$ returns to the parent.

The local rule bounds the whole tree. Let $S(v)$ be all that $v$ and its descendants, open and
closed, have spent. Since $s_v$ contains what closed children spent, induction from the leaves up
yields

$$
S(v) = s_v + \sum_{c \in O(v)} S(c) \le s_v + \sum_{c \in O(v)} g_c = s_v + h_v \le g_v .
$$

**No host meters spending today**, so none uses this part of the core. The hosts refuse `budget_usd`
before the child exists and grant every child 0.

### Capacity

| Limit | Default | At the limit |
| --- | --- | --- |
| `max_depth` | 0 | `too_deep`, and no agent tools at 0 |
| Unread messages per node | 64 | `unread_full` |
| Resident nodes per depth | 16 | `capacity`, worded `too many agents run at this depth; wait for one to finish` |
| `max_agents`, from 1 to 100,000 | 255 | `full` |
| `max_drives`, children that run at once | 64 | The child waits in arrival order |
| Open engines, native host | 64 | An idle child closes its engine and resumes from its records |

A **resident** node is open and not parked. The host **parks** an idle child that it created itself,
and the child then frees its place. A spawn and a prompt to a parked child compete for the same
places.

The resident limits refuse new work, not a completion, which must arrive (E3). A completion wakes
its parked parent even when the tree or the depth is full, so a tree can hold more residents than
its limit. At or past the limit, the tree refuses each spawn and each prompt to a parked child.

No host exposes the limit per depth. A child that a background spawn created keeps its place under
`max_agents` even after a close.

On the native host a **drive** is a thread, and a child blocked in `interrupt_agent` does not count.
In TypeScript a drive is a slot on the event loop.

### Restart

The tree saves a row for each change of a node before the change reaches another node. A session on
files keeps them in `<root>.tree` beside each child's `<session>.journal`. A session on a store uses
the scopes `tree/<id>` and `journal/<session>`.

A restart rebuilds the table from the latest row of each node. It treats a node that was `closing`
as closed. For every other finished revision it looks for the key in the parent's journal and
delivers only what is missing. It keeps every node when the log holds more residents than
`max_agents`, after such a wake or when the host reopens the session with a lower limit.

The row of a node on another provider than the root's holds `agent`, with its session, provider and
harness, in place of `session`. The node resumes on that provider. If the host no longer has it, the
node's requests fail and no other provider reads its history. A version that knows one provider for
each tree finds no `session` in such a row and refuses the tree.

The row of a message's target keeps the message until the turn that read it ends. The root has no row, so the
sender's row keeps a message to the root. A restart posts each message that the target's journal does
not hold, in the order they were sent.

A running turn can hold a message or a completion as a steer that it has not read. The engine takes
that steer up again from its journal. If the turn then fails, the tree sends the prompt again under a
new request ID. A version that knows no unread messages ignores them in a row.

### Children the host creates

The host can create children itself, through `child.create`, and talk to them directly. This extends
D-9 outside the model.

- **Receipt.** `create_id` names a creation, and the tree saves it before the child's first drive. A repeat with the same ID and prompt returns the same child, and a repeat with another prompt or other options conflicts.
- **Provider.** A creation can name another provider of the client, with a model. The child then runs the harness that the provider names for the model, at the model's own effort, and the agents it starts inherit all three. Without one, the child keeps its parent's provider and harness.
- **Ownership.** The root owns the child through `owner/<child>`, and `log/<child>` keeps its committed events, also after a close. A restart logs the end of a turn that the log lost ([J17](../006-journal/README.md)). The log ends a turn before the row in `tree/<root>` does.
- **Recipients.** A prompt can name 1 to 16 recipients for its result: the host, the parent or other agents.
- **Withdrawal.** A withdrawal removes the named prompt from the child's mail. After delivery, the child's engine decides a cancel by request ID.
- **Close.** No agent can close such a child or an ancestor of it. The same holds for a child that an agent spawned in the foreground.

### Decisions

Code cites these choices by ID.

- **D-2.** The root is node 0 and takes messages from every agent. A message steers into its running turn or starts one, under the request ID `agent-message-N`. `list_agents` lists it as agent 0.
- **D-3.** Every parent receives its children's completions, not only the root.
- **D-4.** Every event carries its node's ID.
- **D-5.** A spawn reserves the child's budget. The parent cannot spend it meanwhile.
- **D-6.** A `list_agents` entry holds `depth` and `relation` beside `parent_agent_id`, `can_message` and `can_manage`. `can_manage` is true when the policy allows any action.
- **D-7.** The option `relative_addressing`, off by default, lets `send_agent_message` address `"parent"` and `list_agents` filter by `up` and `down`. Without it, agents use IDs only. The SDKs offer named lists, such as siblings, through `Tree.relatives`.
- **D-8.** No agent waits on another. The engine offers no `wait_agent`.
- **D-9.** A host prompt to a child starts a **conversation**, under the request ID `host-message-N`. It finishes no revision, so the parent hears nothing. A host steer into a turn that the parent assigned joins that turn, and its result goes to the parent.
- **D-10.** An agent may spawn during a conversation. The host then spawns for it, so a started parent suffices, under the same depth, budget and ID rules. The child's completions return to the agent's conversations as `host-message-agent-completion-N.R` and wait out an assigned turn.

## Laws and invariants

`E` names the laws of the agent tree. E1, E2, E5 and E6 are state invariants. E4 constrains each
transition that manages or messages a node. E3 joins an invariant, at most one delivery, with progress.

- **E1. Structure, across restores: a node's parent and depth never change, and depth is the parent's plus one and at most `max_depth`. No cycle exists, and no id repeats.** Inv `Structure`. Mutation `spec:ignore_depth`, `code:ignore_depth`. Test `sim:tree`.
- **E2. Delivery: a target admits a message at most once and reads its deferred messages in the order they were sent. An urgent message to a running node joins the turn ahead of them. A refusal reaches the sender, and a message that a close drops is dropped without a notice. An open target reads each other message exactly once, across restores. A node holds at most `limits.unread` unread messages, refusing a send past it.** Inv `Delivery`. Mutation `spec:no_cap`, `code:no_cap`. Test `sim:tree`.
- **E3. Completion: each finished revision of a node reaches its parent exactly once, across restores of either.** Inv `CompletionOnce`, and Property `CompletionArrives` under weak fairness of delivering, confirming, recovering, and stopping. Mutation `spec:admit_again`, `code:admit_again`. Test `sim:tree`.
- **E4. Authority: only the host, or a node the policy allows per action at relation `(up, down)` to the target with `down >= 1`, interrupts, closes, delegates, or sets a budget. Every message goes to a started node that is not closing, and the default policy allows only `up = 0`, a strict ancestor.** Inv `Authority`. Mutation `spec:any_caller`, `code:any_caller`. Test `scenario:agents-list`.
- **E5. Close: closing a node closes its descendants first. A closed node holds no unread message and receives no child.** Inv `CloseOrder`. Mutation `spec:parent_first`, `code:parent_first`. Test `sim:tree`.
- **E6. Budget: a node's own spending plus the grants it holds for its open children never exceeds its own grant. A closed child's unspent grant returns to its parent. The law binds the core alone: every host grants a child 0 and meters no spending.** Inv `Budgeted`. Mutation `spec:overspend`, `code:overspend`. Test `lab:tree`.

`CompletionArrives` assumes that the host keeps delivering, confirming, recovering and stopping. It
excuses a parent that closes. E3 counts admissions into the parent's journal. A revision that a later
one replaced in the mail arrives as the later one.

## Alternatives

**Let a parent wait for its child.** An earlier version offered `wait_agent`. The waiting parent
read nothing until the child ended, including steers from the user. Under a policy that reaches
siblings, the core also had to refuse cycles of waits. Completions as mail removed both.

**Accept a host function as the policy.** A callback could express any rule, including one that lets
a node close its own ancestor. No model can check an unknown function. Two bounds per action have
few values, and one proof covers them all.

**Let agents message only relatives.** Two agents that edit one file must then relay through an
ancestor. A message grants no control, so kinship need not limit it.

**Stop parents first.** A stopped parent starts no more children. Its children then run without a
reader for their results until the walk reaches them. Marking the whole subtree first prevents new
children without that gap.

**Check a budget against a running total.** Parallel children can each pass the check and overspend
together. A reservation refuses at the spawn, at the cost of units that a child holds and never
uses.

## Verification

[Tree.tla](tla/Tree.tla) models up to 4 nodes and a crash that loses every route in flight. All
features at once exceed what a lab can walk, so each config turns on a part.

| Config | Nodes | Unread cap | Budget | Grants | Spends | Messages | Crashes | Finishes | Distinct states |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `tree` | 4 | 1 | 3 | 1 | 1 | 0 | 0 | 1 | 29,175 |
| `tree-crashy` | 3 | 1 | 2 | 1 | 1 | 1 | 1 | 1 | 34,156 |
| `tree-messages` | 3 | 2 | 2 | 1 | 0 | 2 | 0 | 1 | 19,709 |
| `tree-budget` | 3 | 1 | 3 | 1 or 2 | 2 | 0 | 0 | 1 | 5,848 |
| `tree-again` | 3 | 1 | 2 | 1 | 0 | 1 | 1 | 2 | 14,355 |
| `tree-kin` | 4 | 1 | 3 | 1 | 1 | 0 | 0 | 1 | 54,023 |

Every config has depth 2. The first five use the default policy. `tree-kin` lets a node close others
up to two steps up, so siblings, uncles and cousins close each other. It runs only under `-Dfull`.

Thirteen planted faults in the model each violate their law. Four witnesses reach a dropped message,
a route repeated after a crash, a finish that overtakes a delivery and a close outside the caller's
descendants.

The [lab](../../tests/labs/tree_lab.zig) walks the core along every edge of the six graphs. After
each walk it also tries each close, message, spawn and spend. The core must accept exactly what the
model enables.

[Tree.lean](lean/Tree.lean) proves the laws for every shape, depth, cap, budget and policy, and for
any run. `tree_keeps_laws` holds E1, E2's cap, E5 and E6 after each event. `completions_arrive_once`
is E3, however often a node finishes and the parent restarts.

`close_spares_line` shows that no policy lets an agent close itself or an ancestor.
`subtree_within_grant` derives from E6 that a whole subtree spends within the grant of its top. A
closing subtree always has a next leaf to stop (`closing_moves`), and each stop leaves one node
fewer (`stop_ends_one`), so a close ends.

The proof speaks about a Lean copy of `step`. The
[differential lab](../../tests/labs/tree_model_lab.zig) gives 2,000 random runs to the copy and to
the core, and requires equal plans and states. Fifteen planted faults in the copy each break a proof.

Eleven planted bugs in the core fail both labs, and seven of them also fail a check through a host. No
host reaches the other four. Hosts pass one message per read (`newest_first`), rebuild no confirmed
routes (`recover_always`), confirm a route in the step that delivers it (`confirm_latest`) and never
meter (`overspend`).

The [simulation](../../src/sim/tree.zig) runs the real [mail and tool code](../../src/tree/tree.zig)
on trees of up to 24 nodes, with turns, closes, host prompts and crashes in seeded order. A full run
takes 2,000 seeds and the gate 300.

One seed in five is wide: its agents favor spawns, so all 16 places at a depth fill. The simulation
finds each caller's authority by walking the parents and compares it with every close, interrupt and
delegate message. In one seed in three the host creates an agent, which completions wake past the
limits. It catches [fourteen planted bugs](dst/tree.mutations.json) in that code.

Unit tests compare `relation` with explicit ancestor lists on all 874 trees of up to seven nodes.

The model and the hosts differ in these places:

- **Urgent messages.** The model reads every message in the order it was sent. A host reads an urgent one at once.
- **Absent from the model.** It has no interrupt, delegate, budget change, capacity per depth, parking or named recipient. The Lean proof has all of them but the named recipient.
- **Conversations.** An agent in a conversation cannot call `close_agent`, since the core counts it as not running.

```sh
# Model-check the chapter, walk its lab and plant its bugs. -Dfull adds tree-kin.
zig build spec lab trace mutate -Dpackets=tree -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the core and plant bugs in both.
zig build proofs -Dpackets=tree -Dlean="$LEAN"

# Run each planted bug against the scenario or simulation its law names.
zig build mutants -Dpackets=tree

# Run the simulation, then plant its bugs.
zig build sim -Dsim=tree
zig build mutate -Dpackets=sim-tree
```

## References

- [Core](../../src/core/tree.zig): `Node`, `Policy`, `State`, `relation`, `allows`, `step`
- [Mail, tools and restore](../../src/tree/tree.zig): `Table`, `Hooks`, `serve`, `closeSubtree`
- [Native host](../../src/host/tree.zig) and [SDK snapshot](../../src/sdk/tree.zig)
- [Journal](../006-journal/README.md), [prompt queue](../004-queue/README.md), [session inbox](../008-inbox/README.md) and [shared sessions](../009-follow/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the core](tla/mutations.json), [in the proof](lean/mutations.json) and [in the mail code](dst/tree.mutations.json)

jxom approved the laws, the policy and the amended E4 on 2026-11-19, D-2, D-8 and D-9 on 2026-11-22,
D-10 on 2026-11-23, the narrower E2 and E6 on 2026-12-25, and the children that a host creates on
2026-12-26. A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Erlang/OTP supervisors](https://www.erlang.org/doc/system/sup_princ.html) terminate children in reverse start order before the supervisor itself ends, the discipline that E5 applies to a subtree.
- [Linux cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html) distributes a resource top-down, so a child can use only what its parent has. E6 applies the same constraint to grants.
- [Helland, Life beyond Distributed Transactions](https://queue.acm.org/doi/10.1145/3012426.3025012) makes the recipient remember the messages it processed. The key in the parent's journal is that memory.

### Research

[Authority in a tree of agents](research/README.md)

[Specs](../README.md)
