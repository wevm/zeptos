# 012. Delegated commands

**A delegated command is one that the brain's sandbox cannot run.
A hand runs it once over a copy of the sandbox's files, and its changes land whole or not at all.**

## Motivation

A [cell](../007-cells/README.md) keeps its files in a sandbox inside the brain. The sandbox has a
shell and Python, and it cannot run a real compiler or test runner. Such a command must run on another
machine and still act on the cell's files.

The cell runs on while the command works, so both sides can edit the same file. The brain can also die
between the command's effect and the moment the cell reads it. A repeated command, a half-copied
build or a lost edit would each corrupt the work without an error.

## Design

### Terms

The **sandbox** is a [Zembed](https://github.com/wevm/zembed) instance that runs the cell's JavaScript,
shell and Python. Its files live under the **mount**, `/workspace`. The mount is read-only, and the
sandbox keeps every edit in a private layer above it.

The **base** is the set of edits in that layer when the cell stops on the command. The **changes** are
the files that the command leaves behind. To **land** them is to merge them into the sandbox with
Zembed's `fs.apply`.

### One command

```text
 cell in the brain            journal              hand
 --------------------------------------------------------------------------
 write keep = v0
 sh.command ----------------> intent, checkpoint
   base: keep = v0               |
 write keep = v1                 +--- argv, base ---> tree := base
                                                      run once
                              result <--------------- status, output,
                                 |                    base, changes
 apply(changes, base) <----------+
 read the status: keep = v1, and every file the command wrote
```

The cell's shell reaches a program that it lacks and stops with a call named `sh.command`. The call
holds the arguments, the working directory, the environment and the standard input. The brain adds
the base and the mount's path. All delegated calls of one pass share one base.

The [journal](../006-journal/README.md) stores the call's intent with a checkpoint of the cell before
the call goes out (J3, J10). The call then runs in the local workspace, or travels as one request to a
[remote hand](../011-hands/README.md).

### The core

The [core](../../src/core/delegate/delegate.blood) holds the phase of one call, what the cell read and what the
journal stores.

```mermaid
stateDiagram-v2
    [*] --> based: cell stops on the call
    based --> sent: intent stored
    sent --> ran: reply arrives
    ran --> saved: result stored
    saved --> landed: apply commits, or conflicts
    based --> [*]: crash, start again
    sent --> unknown: crash
    ran --> unknown: crash
    saved --> saved: crash, land again
```

The engine and the journal core carry out every step up to `saved`. The native sandbox starts this
core at `saved`, and the core decides how the call settles. TypeScript and Swift follow the same rule
in their own code.

### The scratch tree

The hand writes the base into `{temp}/zeptos/{session}/sh-{random}/tree` and runs the command there as a
`bash` script. It reads the tree back, replies and deletes the directory. The files of its own
workspace stay as they were.

- The working directory must lie inside the mount.
- The command takes the shell's variables except `PWD`, `OLDPWD`, `SHLVL`, `PATH` and `HOME`, which name sandbox paths.
- Output and errors share one pipe, and the exit code is 128 plus the signal for a killed command.
- The tree may hold 4,096 paths, 16 MiB of file bytes and 64 levels of directories. Past a limit the call fails and nothing lands.
- A file keeps the mode it had in the base, and a new file has mode 0644. A mode that the command changes is not reported.

A sandbox made with `sandbox({ files })` starts with files of its own under the mount. The base holds
edits only, so these seeds stay out of the tree until the cell edits them. The hand turns the tree
back into changes against files that it never saw, by these rules:

| Path in the base | Left by the command | In the changes |
| --- | --- | --- |
| A deletion | Nothing | The same deletion |
| A seeded directory that the cell moved, as an empty directory | A directory | The same move |
| A directory's new mode | The directory | The same mode |
| A file or a link | Nothing, or another kind | A deletion, with any new entry over it |
| A seeded directory above an edit | A directory | Nothing |

Without the first four, the merge reads the path as the seed's and shows an old file again.

The tree is no security boundary, since the command holds every right of the hand's process.

### Landing

The reply carries the base back unchanged. For each path $p$, let $b_p$ be its content in the base,
$h_p$ in the command's tree and $c_p$ in the sandbox now. An absent file counts as a content. The
merged content is

$$
m_p = \begin{cases}
c_p & h_p = b_p \\
h_p & c_p = b_p \ \text{or}\ c_p = h_p \\
\text{conflict} & \text{otherwise.}
\end{cases}
$$

A path that the command left alone keeps the cell's newer edit. One conflict refuses every path, and
so does a changed revision of the mount. The cell's call then rejects with an error that names the
paths or the revision and states that `none of its changes applied`.

When all paths merge, `fs.apply` commits them together, and only then does the cell read the exit
code and the output. The changes of a command that exits with an error also land, as they would in a
local shell.

### Restart

The records in the journal and the restored checkpoint decide what a new brain does.

| Journal | Checkpoint | The cell |
| --- | --- | --- |
| No intent | Before the call | Stops on the call again |
| Intent only | Waits on the call | Reads an unknown outcome, once the interrupted record is stored |
| Result | Waits on the call | The saved result lands again |
| Result | Holds the landing | Goes on |

The third row repeats a landing over older files, which is safe because the crash discarded the first
one. The command itself never goes out again.

A later nested call stores a newer checkpoint, which may hold an edit made after the base. The
restored call then carries another base than its intent. The engine therefore compares the two inputs
without `base` and `mount`. The landing uses the base from the saved reply.

### Rules it takes from Zembed

| Law | What this chapter needs from it |
| --- | --- |
| [D1](https://github.com/wevm/zembed/blob/87067b87eef2d11e01eb5e77684a213333a32296/specs/core/009-durability/README.md) | An operation keeps its ID across restarts, so a restored call finds its record |
| D2 | A restored checkpoint resumes over the files it was taken with |
| D3 | A crash during `fs.apply` leaves the old files or the new ones |
| D4 | An apply keeps the cell's edit after the base, and every edit of the command |
| [B1, B2](https://github.com/wevm/zembed/blob/87067b87eef2d11e01eb5e77684a213333a32296/specs/core/011-budget/README.md) | A cell and the scripts it starts share one budget and at most 16 levels |

Zembed checks D1 to D4 with its own model and simulation. This chapter checks only the composition.

### Limits

Contents travel in base64, which turns 3 bytes into 4. The reply holds the base and the changes, so
$s$ bytes of unchanged files cost at least $2 \cdot \tfrac{4}{3} s$. A frame to a remote hand holds at
most $2^{20}$ bytes, which gives

$$
s \le \tfrac{3}{8} \cdot 2^{20} = 393{,}216 \ \text{bytes} .
$$

Larger trees need the local workspace, where only the limits of the scratch tree apply. The
[hands chapter](../011-hands/README.md#verification) states what happens to a longer reply.

A command does not see a seeded file that the cell never edited, and a seeded directory that the cell
moved stands empty. A command that removes a directory of the mount removes the edits in it and leaves
the seeds.

When the cell and the command both delete one file that the cell made, the landing conflicts. The hand
cannot tell such a file from an edited seed, whose deletion it must report.

## Laws and invariants

`G` is this chapter's prefix, and the [login chapter](../013-login/README.md) uses the same letter for
its own laws. G1 to G4 and G6 are state invariants. G5 promises progress.

- **G1. A delegated command runs at most once on its hand, across every crash of the brain.** Inv `Once`. Mutation `spec:resend`, `code:resend_thawed`. Test `sim:delegate`.
- **G2. The cell reads an outcome only once the journal holds it: the result, or the interrupted record a restart stores first.** Inv `SavedFirst`. Mutation `spec:ack_unsaved`, `code:unknown_as_success`. Test `sim:delegate`.
- **G3. The hand's changes are in the sandbox exactly when the cell read success, and a conflict leaves none of them.** Inv `Whole`. Mutation `spec:partial`, `code:settle_conflict_ok`. Test `sim:delegate`.
- **G4. The cell's edit after the base survives every landing.** Inv `NewerKept`. Mutation `spec:rebase`, `code:rebase_at_land`. Test `sim:delegate`.
- **G5. Every delegated call ends: the cell reads its outcome, whichever checkpoint a restart thaws.** Property `Settles` under weak fairness of the brain and the hand. Mutation `spec:stall_thaw`, `code:compare_base`. Test `sim:delegate`.
- **G6. A path that the command left alone reads after the landing as it did in the base, and one that the command removed never shows the mount's file again.** Inv `BaseKept`. Mutation `spec:show_seed`, `code:forget_deletions`. Test `scenario:codex-cell-seeded`.

In G3, success means that the changes landed, whatever the exit code.

G5 assumes that the brain and the hand each take the steps they can, and that crashes stop. It also
assumes that the command ends. Nothing bounds its run time, and a cancel of the turn stops it.

## Alternatives

**Run the command in the hand's workspace.** No copy would travel. The command would then change files
that the cell never saw, and the cell would need a second way to read its results.

**Merge against the sandbox's current files.** The reply would not need the base. A file that the
command never touched then looks like an edit of the command, and its old content overwrites the
cell's newer one.

**Read the base from the intent.** The journal holds it, and the reply would be half as long. The
landing would then need two records. With the base in the result, one record is enough on every host.

**Land each path on its own.** A conflict on one path would leave the others in place. The cell would
read an error over half of a build.

**Send the command again after a crash.** The brain cannot learn whether it ran. An unknown outcome
costs a check by the model, and a second run can repeat an effect outside the tree.

## Verification

[Delegate.tla](tla/Delegate.tla) models one call, the journal, the hand, the sandbox's files and a brain
that dies at any point. The hand outlives the brain. The cell may edit one file of the base, and a
later call may store a newer checkpoint.

| Config | Bounds | Result |
| --- | --- | --- |
| `delegate` | 2 crashes, the command leaves the cell's file alone | 63 states, no violation |
| `delegate-touch` | 2 crashes, the command writes the cell's file | 69 states, no violation |

Six planted faults in the model each violate their law. Three witnesses reach a conflict, a saved
result that lands again and an unknown outcome for a command that ran.

The [lab](../../tests/labs/delegate/walk.blood) walks the core along every edge of both graphs and 1,000
random walks of each. It compares the phase, the outcome and the journal's record.

Two Lean files prove the laws without those bounds:

- [Delegate.lean](lean/Delegate.lean) takes any files, any edits of the cell, any number of checkpoints and any number of crashes. `runs_once`, `saved_first`, `whole` and `newer_edit_stays` are G1 to G4. For G5, `owed_progresses` and `rank_falls` give the call at most five steps after the last crash. `merge_again` shows that a landing may repeat.
- [Record.lean](lean/Record.lean) takes any base and any tree. `untouched`, `removed`, `written` and `replaced` are G6 at every path. The merge that reads the record is Zembed's, transcribed from its source.

Each file holds an executable copy of the code. One [lab](../../tests/labs/delegate/model.blood)
runs every sequence of four events and 2,000 longer runs through `step`. The
[other](../../tests/labs/delegate/record.blood) compares the record of 4,000 random trees over 14 paths.
Seventeen planted faults in the copies each break a proof, and 19 in the code each fail a lab.

The [simulation](../../bindings/zig/sim/delegate.zig) runs the real engine, journal, sandbox and hand server, and
the commands are real Perl processes. A seed picks one of 8 crash settings, one of 4 cells and whether
the checkpoint still loads. The first $8 \cdot 4 \cdot 2 = 64$ seeds cover each combination once.

| Part of the seed | Values |
| --- | --- |
| Crash | None, before or after the intent, after the send, before or after the result, before or after `fs.apply` |
| Cell | A JavaScript call, a command that conflicts, a shell script that goes on after the answer, a file from Python |

A pull request runs those 64 seeds, and the main branch runs 256.

Eleven planted faults sit in the core, the engine, the record and the sandbox, all in one
[table](tla/mutations.json). The simulation catches six, and a scenario catches two. No host reaches
the other three, `resend`, `answer_unsaved` and `skip_interrupt`, and the lab catches them.

The [scenarios](../../tests/scenarios/scenarios.json) `codex-cell-sandbox` and `hand-cell-sandbox` run a
delegated command on the native, TypeScript and Swift hosts. `codex-cell-seeded` and `hand-cell-seeded`
add seeds that the cell deletes, edits and moves, and a command that deletes and replaces some of them.

These gaps remain:

- **Zembed's merge.** The proofs state what `fs.apply` does with a path and do not run it. The simulation and the scenarios run it.
- **An early answer.** If the engine answered a cell before the result was stored, no later effect would show it, since each one needs a later store. Only the lab catches that fault.
- **A checkpoint that does not load.** The cell runs again from its recorded answers, which hold no files. A cell that used files can end with `the cell did not replay` and read no outcome. G1 still holds. A checkpoint over 8 MiB is never stored and takes the same path.
- **Order after a restart.** A saved result can land before the cell repeats its own edit, so a conflict before the crash can become a success after it. The edit survives either way.
- **Python.** Zembed raises `py.command` only for scripts that a cell cannot start, so Python delegates through the shell.

```sh
# Model-check the chapter, walk its lab and plant the bugs that the lab sees.
zig build spec lab trace mutate -Dpackets=delegate -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proofs, compare their models with the Zig code and plant bugs in both.
zig build proofs -Dpackets=delegate -Dlean="$LEAN"

# Run each planted bug that a host reaches against the simulation.
zig build mutants -Dpackets=delegate

# Run the simulation over its seeds, then replay one seed with its trace.
zig build sim -Dsim=delegate
zig build sim -Dsim=delegate -Dseed=14
```

## References

- [Core](../../src/core/delegate/delegate.blood): `State`, `Event`, `Plan`, `LANDING`, `step`
- [Scratch tree](../../src/workspace/delegate/delegate.blood): `prepare`, `finish`
- [Record](../../src/workspace/delegate/record.blood): `record`
- Sandbox in [Zig](../../bindings/zig/sdk/sandbox.zig) (`writeBase`, `land`), [TypeScript](../../bindings/ts/src/internal/Cell.ts) and [Swift](../../bindings/swift/Sources/Zeptos/Cell.swift)
- Engine, in [nested calls](../../src/engine/nest.blood) and [restarts](../../src/engine/thaw.blood): `without_base`, `stored_nest`
- [Journal](../006-journal/README.md), [cells](../007-cells/README.md) and [remote hands](../011-hands/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the code](tla/mutations.json) and [in the proofs](lean/mutations.json)

jxom approved G1 to G5 on 2026-12-22, and G6 on 2026-12-25.
A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [Khanna, Kunal and Pierce, A Formal Investigation of Diff3](https://www.cis.upenn.edu/~bcpierce/papers/diff3-short.pdf) merges two replicas against their last common state, the role of the base here. The merge above compares whole files.
- [Kung and Robinson, On Optimistic Methods for Concurrency Control](https://www.eecs.harvard.edu/~htk/publication/1981-tods-kung-robinson.pdf) writes to private copies, validates and then publishes. The scratch tree, the merge and the apply are those phases.
- [Bazel's Remote Execution API](https://github.com/bazelbuild/remote-apis/blob/main/build/bazel/remote/execution/v2/remote_execution.proto) places a declared input tree on the worker before a command runs. The base is that input tree.
- [Zembed's durable handoff](https://github.com/wevm/zembed/blob/87067b87eef2d11e01eb5e77684a213333a32296/specs/core/009-durability/README.md) defines the apply and its laws D1 to D4.

### Research

[Merging the file changes of a remote command](research/README.md)

[Specs](../README.md)
