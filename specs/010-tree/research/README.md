# A close can never reach its own caller

An agent decides that a branch of the work is finished and closes it. The model picks the target from
a list of IDs, and one of them is the agent that started the caller. That close would stop the
parent, everything below the parent and so the caller itself.

The caller's turn would end inside its own tool call, and its result would have no reader.

```text
Tree: 0 -> 1 -> {3, 4},  4 -> 6        node 4 calls close(1)

Target chosen from a list, no kinship rule
  close(1) marks 1, 3, 4, 6     4 waits for its own stop
                      ^
                      +-- the caller is in the set

Rule over (up, down), with down >= 1 in the core
  relation(4, 1) = (1, 0)       refused under every policy
  relation(4, 6) = (0, 1)       allowed by default,  marks 6
  relation(4, 3) = (1, 1)       allowed if max_up >= 1,  marks 3
```

## One number separates the safe targets

The set that a close stops is the target and its descendants. The caller is in that set exactly when
the target is the caller or one of its ancestors. The path from the caller to such a target goes only
up, so its last leg has length 0.

`down >= 1` therefore excludes the harmful targets and no others. The
[chapter](../README.md#policy) proves this in four steps. The proof uses neither the size of the tree
nor the values a host picked.

This placement matters more than the default. A host may want siblings to manage each other, and it
raises `max_up`. The part that keeps a caller alive stays in the core, where no configuration reaches
it.

## Data instead of a function

A host function could decide each case. It would allow finer rules, such as authority over agents with
a certain task. A checker would have to treat its answer as arbitrary, and the arbitrary answer
includes the one above.

Two bounds describe a rectangle in the plane of `(up, down)`. The model checks the rectangle's `up`
side through one constant, `Kin`. At 0 it is the default. At 2, on a tree of depth 2, it admits every
target that `down >= 1` admits.

The rectangle cannot name a single sibling. A host that needs such a rule must close the node itself.

## Mail instead of a wait

Sideways authority once had a second hazard. Agents could wait for each other's results, and two
siblings could each wait for the other. The core followed the chain of waits and refused a cycle.

Take a parent that starts two children and has more work. With a wait, it blocks on the first child. A
steer from the user stays unread until that child ends. With mail, the parent continues, and the first
completion joins its next model call.

The price is a model that must accept results in any order. A completion can arrive during unrelated
work, so its prompt names the agent and carries the whole result. A parent without other work ends
its turn, and the completion starts a new one.

## What would change the design

A host that needs the rule "only this agent" would justify an explicit grant between two nodes. The
grant would need the same check, `down >= 1`, and a model with grants as state.

A host that meters spending would turn the [budget](../README.md#budgets) from a checked core into a
working limit. It must then decide what a running model call may still cost once the grant is gone.

## Evidence

### The bound on kinship

The model of 2026-11-19 carried `any_caller`, a planted fault that skips the policy. TLC rejects it
through `Authority`. The same bug in the core fails the lab and the scenario `agents-list`.

`tree-witness-side-close` starts from `Kin` at 2 and finds a node that closes a node outside its
descendants. The config therefore exercises sideways closes. Unit tests compare the core's `relation`
with ancestor lists on all 874 trees of up to seven nodes.

```sh
# The planted fault must fail, and the witness must be found.
zig build spec -Drows=tree-mutation-any-caller,tree-witness-side-close \
  -Dtla2tools="$TLA2TOOLS_JAR"

# The core's planted bugs, against the host checks their laws name.
zig build mutants -Dpackets=tree
```

### The cost of a wait

In one recorded session on 2026-11-22, the root sat in a wait with a limit of 600 seconds. Two steers
from the user reached its model 48 seconds late, when the first child finished. The tool left every
host that day. One session shows that the delay occurs, not how often.

### Repeated and lost completions

On 2026-11-21 the first simulation found a child listed once per finish, as
`agent-completion-4.3+4.3+4.3`. It also found a close and an interrupt that waited on each other under a
wide policy. Both are fixed.

A planted bug that loses an unread steer survived 5,000 seeds, since a run closed most such nodes
before its final check. The check now runs after each action, and `unread_steer_lost` fails at seed 10.

```sh
# The gate seeds, then the bugs planted in the mail code.
zig build sim -Dsim=tree
zig build mutate -Dpackets=sim-tree
```

The simulation holds at most 12 nodes and models each engine. It does not establish that a real model
uses the tree well, or that 16 agents at one depth share a workspace without conflict.
