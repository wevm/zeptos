# 017. Commands on another hand

**`run_on_hand` runs one command on another machine over a copy of the turn's files.
The copy travels through git, and only the paths that the command changed come back.**

## Motivation

A turn runs where its workspace is, and that machine can be too small for a full build. Another hand
may hold a clone of the same repository. Its files differ from the turn's, since most edits are not
committed.

Two or more sessions can send commands to one such clone, and each brings files of its own. A step can die
at any point, and it then leaves a lock and half of a tree. A person may also work in either clone.
None of these may mix two trees, block later calls or destroy work.

## Design

### Terms

**Here** is the workspace of the turn, and **there** is the clone on the other hand. A **step** is one
run of [`offload.sh`](../../src/core/offload.sh) in one of them, sent as an `sh.command` call
([delegated commands](../012-delegate/README.md)). The **key** is a random 64-bit number that names
one call.

A workspace that is no repository but holds exactly one in a directory stands for that one, and the command
runs there. `git clone` in an empty workspace leaves it so. With two, the call refuses. A
hidden directory does not count, since tools such as nvm keep clones of their own there.

A **tree** is git's record of the files that it tracks or does not ignore. Ignored files never travel,
so each machine keeps its own installed packages.

### One call

```text
 here                                there
 --------------------------------------------------------------------------
 snapshot   tree T of the files
                                     have      a commit C that both hold
 pack       T on top of C  -------->  put      the pack, in pieces
                                     run       lock
                                               refuse changes of its own
                                               mark, write T, run, take tree R
                                               clear the mark, unlock
 put        the pack      <--------  get       R on top of T
 land       the paths of R - T
```

[`offload.blood`](../../src/core/offload/offload.blood) picks each step from the reply to the last one. It does no
I/O, and every binding uses it. A piece holds 393,216 bytes, since a hand reads frames up to 1 MiB. A
pack may hold 64 MiB in either direction.

### The user's git state

Each step works on an index of its own in the git directory's `zeptos`. Its commits hang on refs below
`refs/worktree/zeptos`. The user's index, HEAD, branches and stash stay as they were on both machines.

### The lock

One call at a time runs there. A call writes its process ID, key and start time to a file and links
that file as `lock`. A link fails when the name exists, so one call wins.

A killed step leaves its lock. A process ID alone cannot show that, since the system uses the number
again. The lock is dead when no process with that ID started at that time.

A dead lock passes to one **heir**. Of the calls that find it, the first to link `KEY.heir` for the
dead key is the heir. It reads the lock again and renames its own file over it only if the lock still
names the dead call.

```mermaid
stateDiagram-v2
    [*] --> waiting
    waiting --> holds: links lock
    waiting --> heir: lock is dead, links KEY.heir
    heir --> holds: lock unchanged, renames over it
    heir --> waiting: lock changed, removes KEY.heir
    holds --> [*]: removes lock
```

An heir can die too. Its file then names a dead call that has an heir of its own, so a waiting call
follows the files to the last one.

### A half-written workspace

The holder creates the file `running` before its first write and removes it after it stores the
command's result. The ref `synced` names the last tree that a call left.

| `running` | Files there | The next call |
| --- | --- | --- |
| Absent | Equal `synced` | Writes its own files |
| Absent | Differ | Refuses, and nothing runs |
| Present | Any | Writes its own files over them |

The second row protects a person's edits. The third row clears what a cut call left, so it cannot
protect an edit made after the cut.

Git holds `REF.lock` while it writes a ref, and a killed git leaves it. The holder of the workspace
removes that file for `synced`, which nothing else writes. The clone here keeps one ref per hand, and
two calls can write it at once, so its lock file goes only after a minute.

### Landing

For each path $p$, let $t_p$ be its content in the snapshot, $r_p$ in the command's result and $h_p$
here now. The path becomes

$$
h'_p = \begin{cases}
h_p & r_p = t_p \ \text{or}\ h_p \ne t_p \\
r_p & \text{otherwise.}
\end{cases}
$$

A path that also changed here keeps its version, and the model reads its name. The other paths still
land. A delegated command of a cell refuses them all instead, since a cell reads an error at once and
can run the command again.

Git checks every path before it writes the first one. When a file changes between the two, the step
starts again, up to 5 times.

## Laws and invariants

`O` is this chapter's prefix. O1 and O3 to O6 are state invariants, and O2 promises progress.

- **O1. One call at a time holds the workspace there.** Inv `OneHolder`. Mutation `spec:take_away`, `code:skip_recheck`. Test `sim:offload`.
- **O2. Every call that lives gets the workspace and ends, whichever calls died before it.** Property `Served`. Mutation `spec:stop_at_heir`, `code:wait_for_dead`. Test `sim:offload`.
- **O3. A workspace that a dead call left half written takes the next call.** Inv `NotBlocked`. Mutation `spec:skip_mark`, `code:skip_mark`. Test `sim:offload`.
- **O4. A command runs at most once, on exactly the files that its call copied.** Inv `RightFiles`. Mutation `spec:skip_write`, `code:skip_write`. Test `sim:offload`.
- **O5. A call refuses a workspace with changes of its own and keeps them.** Inv `OwnKept`. Mutation `spec:skip_check`, `code:skip_check`. Test `sim:offload`.
- **O6. A path that changed here while the command ran keeps its version, and every other change of the command lands.** Inv `Landed`. Mutation `spec:land_over`, `code:land_over`. Test `sim:offload`.

O2 assumes that the host runs each waiting call and that kills stop. It also assumes that each command
ends, since nothing here bounds its run time.

O5 covers a workspace that no cut call marked.

## Alternatives

**Send a tar of the files.** It needs no clone there. Every call would then copy the whole
workspace, where a pack holds only the changed files.

**Commit and push a branch.** Git's own transport would move the files. Both machines would need a
shared remote and its credentials, and the branch would appear in the user's repository.

**Lock with `flock`.** The kernel frees such a lock when its process ends, and no heir is needed. macOS
ships no `flock` command, and the script must run there.

**Rename the dead lock away.** One command fewer than the heir. A slow caller can rename a live lock
that replaced the dead one, and the [research paper](research/README.md) traces that race.

**Give each call a worktree.** Calls would run side by side. Each worktree lacks the ignored files, so
each call would install every package again.

## Verification

[Lock.tla](tla/Lock.tla) models each command of the lock, with a kill between any two.
[Offload.tla](tla/Offload.tla) models the steps that change files, with the lock as one action. It has
two paths, a person who edits either clone, and a command that writes one path or both.

| Config | Bounds | Result |
| --- | --- | --- |
| `lock` | 3 calls, 2 kills | 4,583 states, no violation |
| `lock-wide` | 4 calls, 3 kills | 545,822 states, no violation |
| `offload` | 2 calls, 1 kill | 18,882 states, no violation |
| `offload-wide` | 3 calls, 2 kills, invariants only | 1,782,262 states, no violation |

Ten planted faults each violate their law, and five witnesses show that the bounds reach each case.

The [simulation](../../bindings/zig/sim/offload.zig) runs the real script over real clones. Each seed starts 2 to
5 calls at once and kills half of the `run` steps at a random time. It then sends one call without
faults, which must succeed, and one to a workspace with an edit of its own, which must refuse it.

`ln`, `mv`, `cat` and `rm` wait up to 30 ms there, and one `ln` in four 150 ms, which widens the
races. The machine sets the timing, so a seed repeats the choices and not the interleaving. A pull request runs 24 seeds and the main
branch 1,200.

Thirteen [planted faults](dst/offload.mutations.json) in the script each fail the simulation. The scenarios
`hand-offload` and `hand-offload-cell` run whole calls on the native, TypeScript and Swift hosts.

These gaps remain:

- **A command that outlives its step.** A kill of the step's shell alone leaves the command running, and the next call starts beside it. The hand kills the whole process group.
- **An edit there during a call.** The holder checks for a person's edits once, before it writes. An edit after that check can end up in the command's result or disappear.
- **A kill during the landing.** Git writes the paths one by one, so a killed `land` can leave some of them. The model then reads that the files did not arrive.
- **A `reftable` repository.** Git then holds one lock for every ref. A call cannot tell whether a dead call left it, so a person must remove it.
- **A wait of more than two days.** Each call removes files that old from its directory, so such a call loses its own lock file and never gets the workspace.
- **Two process namespaces.** Two containers that share one clone cannot see each other's processes, so each takes the other's lock for a dead one.

```sh
# Model-check the chapter.
zig build spec trace -Dpackets=offload -Dtla2tools="$TLA2TOOLS_JAR"

# Run the simulation, then plant each bug in the script.
zig build sim -Dsim=offload
zig build mutate -Dpackets=sim-offload -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Decisions](../../src/core/offload/offload.blood): `Call`, `Step`, `Input`
- [Steps](../../src/core/offload.sh): `lock`, `dead`, `snapshot`, `run`, `land`
- [Delegated commands](../012-delegate/README.md) and [remote hands](../011-hands/README.md) carry each step
- [Model verdicts](tla/check.tsv) and [planted bugs](dst/offload.mutations.json)

jxom approved O1 to O6 on 2026-12-25. A change to a law reopens its model, its code and its planted
bugs.

### Prior art

- [git-commit-tree](https://git-scm.com/docs/git-commit-tree) and [git-read-tree](https://git-scm.com/docs/git-read-tree) store and restore a tree through a private index, so the user's index stays out of it. `read-tree -m -u` refuses to write over a file that its index does not match.
- [POSIX `link`](https://pubs.opengroup.org/onlinepubs/9799919799/functions/link.html) fails when the new name exists, and [`rename`](https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html) replaces a name in one step. The lock and its heir rest on those two rules.
- [proc_pid_stat(5)](https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html) defines the start time in clock ticks since the boot, which no clock change moves.

### Research

[Crash recovery for a workspace lock](research/README.md)

[Specs](../README.md)
