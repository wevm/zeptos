# Authority in a tree of agents

An agent can start other agents and later close them. The model chooses which agent to close, and
it can choose wrongly. A close that reaches the caller itself, or an agent that the caller depends
on, destroys work that somebody still needs.

This paper describes a rule based on kinship in the tree. No setting of the rule allows an agent to
stop itself or an ancestor. The paper also explains why agents never wait for each other's results.

## Introduction

The agents of a session form a tree. The **root** is the session that the user opened. An agent
that starts another one becomes its **parent**, and this relation never changes. The **ancestors**
of an agent are its parent, the parent of that parent, and so on up to the root.

To **close** an agent stops it and all its descendants, since their results would have no reader.
The diagram shows a tree in which agent 4 wants to close another agent:

```text
          0
         / \              agent 4 calls close(1)
        1   2               stops 1, 3, 4, and 6, so 4 stops itself
       / \
      3   4               agent 4 calls close(6)
          |                 stops 6 only
          6
                          agent 4 calls close(3)
                            stops 3, a sibling
```

The first call must fail. The second is always reasonable. Whether the third is allowed depends on
the application.

## Kinship

Any two agents have a deepest common ancestor. The **relation** of a caller to a target consists of
two numbers. They are the steps **up** from the caller to that ancestor and the steps **down** from
there to the target.

In the tree above, agent 4 has the relation (1, 0) to agent 1, (0, 1) to agent 6, and (1, 1) to
agent 3. An agent has the relation (0, 0) to itself.

A **policy** sets two limits for each action, $U$ and $W$. The action is allowed if

$$
\mathit{up} \le U
\qquad\text{and}\qquad
1 \le \mathit{down} \le W .
$$

By default $U$ is 0, so an agent manages only its own descendants. An application can raise $U$ to
let siblings manage each other. The lower limit of 1 is fixed in the code, and no application can
change it.

**Proposition 1.** Under every policy, an allowed close stops neither the caller nor any of its
ancestors.

*Proof.* Suppose that the close stops an agent $a$ that is the caller or one of its ancestors. A
close stops the target and its descendants, so the target is $a$ or an ancestor of $a$. The target
therefore also lies on the path from the caller to the root.

The deepest common ancestor of the caller and the target is then the target itself. Hence
$\mathit{down} = 0$, and no policy allows the call. ∎

The converse also holds. If $\mathit{down} = 0$, the target is the caller or an ancestor. The fixed
limit therefore excludes exactly the harmful targets.

## Results without waiting

A parent needs the results of its children. A tool that waits for a result would be simple, but it
has two problems. While a parent waits, it reads neither the user's messages nor the results of its
other children. Two agents that wait for each other also never continue.

In zeptos, no agent tool waits for a result. When a child finishes, its result arrives as a message
to the parent. If the parent is working, the result joins its next model call. If it is idle, the
result starts a new turn.

Without a wait for results, no cycle of such waits can form. The cost falls on the model, which
must accept results in any order. Each message therefore names the agent and carries its whole
result.

## Alternatives

**A function supplied by the application.** A function could express finer rules, for example by
task. No checker could treat it as anything but arbitrary. An arbitrary function can allow an agent
to close its own parent. Two numbers have few values, and one proof covers all of them.

**A list of permitted agents.** Each agent could hold explicit rights to others. This can name a
single sibling, which the two limits cannot. It adds state that must survive restarts, and the
lower limit on
$\mathit{down}$ would still be necessary.

**Waits with a check for cycles.** An earlier version offered a tool that waited, and refused a
wait that would close a cycle. This removed the endless wait and kept the delay for the user's
messages.

## Limits

**Siblings.** Under a wide policy, one agent can still close a sibling whose work is needed.
Proposition 1 protects only the path to the root.

**Interrupts.** One tool blocks: an interrupt returns when the target's turn has stopped. The host
can force that end, so it does not depend on the target's cooperation.

**Use by real models.** No check covers whether a model divides work well, or whether several
agents share a workspace without conflict.

## Evidence

### The policy

The planted fault `any_caller` removes the policy. TLC rejects it in the model, and the same fault
in the code fails the lab and a scenario. Another config confirms that a wide policy lets an agent
close one outside its descendants.

Tests compare the relation with lists of ancestors on all 874
trees of up to seven agents.

```sh
# The planted fault must fail, and the wide policy must allow a sideways close.
zig build spec -Drows=tree-mutation-any-caller,tree-witness-side-close \
  -Dtla2tools="$TLA2TOOLS_JAR"

# The core's planted bugs, against the host checks their laws name.
zig build mutants -Dpackets=tree
```

### Delay from waiting

In one recorded session on 2026-11-22, the root waited for a child. Two messages from the user
reached the model 48 seconds late. The waiting tool was removed that day. One session shows that
the delay occurs, not how often.

### Delivery of results

On 2026-11-21, the first simulation found a child listed once for each time it had finished. It
also found a close and an interrupt that waited for each other under a wide policy. Both faults are
repaired.

A planted fault that lost an unread message survived 5,000 simulated runs. Most runs closed the
agent before their final check. The simulation now checks after every action and catches the fault
at seed 10.

```sh
# The gate seeds, then the bugs planted in the mail code.
zig build sim -Dsim=tree
zig build mutate -Dpackets=sim-tree
```
