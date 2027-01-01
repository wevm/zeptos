# Merging the file changes of a remote command

A script can send a command, such as a build, to another machine together with a copy of the files
that it edited. Both sides may then change the same files. When the command ends, its files must
return without overwriting newer edits of the script.

This paper describes the merge. It needs the files as they were when the command started, and it
applies either all changes of the command or none. The paper also describes how the merge survives
a crash.

## Introduction

A **cell** is a script that runs in a sandbox with its own files. The sandbox cannot run a real
compiler, so such a command goes to a **hand**, a process on a real machine.

The hand copies the
cell's edited files into an empty directory, runs the command there, and returns the resulting
files.

Three versions of each file take part. The **base** is the file when the command started. The
**command's version** is the file when it ended. The **current version** is the file in the sandbox
when the result arrives. Consider a build that reads `keep` and writes `out`:

```text
file     base    command's version    current version    merged

a merge without the base
  keep   ?       v0                   v1                 v0, edit is lost
  out    ?       built                none               built

a merge with the base
  keep   v0      v0                   v1                 v1, edit is kept
  out    none    built                none               built

a merge with the base, after both sides wrote keep
  keep   v0      v2                   v1                 conflict
  out    none    built                none               nothing is applied
```

## The merge

Without the base, the first two rows cannot be decided. Suppose that the command returns `v0` and
the sandbox holds `v1`. The command may have ignored the file, or it may have restored the old
content on purpose. The two cases need different results.

For a file $p$, let $b_p$ be its base, $h_p$ the command's version, and $c_p$ the current version.
A missing file counts as a version. The merged file is

$$
m_p = \begin{cases}
c_p & \text{if } h_p = b_p \\
h_p & \text{if } c_p = b_p \text{ or } c_p = h_p \\
\text{conflict} & \text{otherwise.}
\end{cases}
$$

This is the three-way merge of version control, applied to whole files.

**Proposition 1.** If no file conflicts, then the merged files contain every change of the command
and every change that the cell made after the base.

*Proof.* The command changed $p$ if $h_p \ne b_p$, and the cell changed it if $c_p \ne b_p$. If the
command did not change $p$, the result is $c_p$, which holds the cell's change if there is one.

If only the command changed $p$, then $c_p = b_p$, and the result is $h_p$. If both changed it
without a conflict, then $c_p = h_p$, and the result holds both changes. ∎

## All files or none

A conflict in one file refuses the changes to all files. A partial merge could apply `out` and
refuse `keep`. The sandbox would then hold a build of a source file that it does not contain.

After a refusal, the cell receives an error that lists the conflicting files, and its own files are
unchanged. It can run the command again. A cell that edits files during its commands risks a lost
run, and a cell that waits for each command does not.

## Crashes

The brain, which runs the sandbox, can crash after the command ends and before the merge. The new
brain restores the sandbox from a **checkpoint**, a stored copy of the cell with its files. The
checkpoint shows the current files, and not which of them the command received.

The hand therefore returns the base together with its changes, and the
[journal](../../006-journal/README.md) stores both in one record. The merge then needs no other
record.

Consider the second case of the diagram. The cell writes `v1` to `keep` after the command starts,
and a later call stores a checkpoint with that edit. The brain then stores the result and crashes.

The new brain restores `v1`. The record holds `v0` as the base and as the command's version, so the
merge keeps `v1`.

The restart also compares the restored call with the stored one, to confirm that they belong
together. The restored call contains the files of the checkpoint, and so a newer base than the
stored call. The comparison therefore leaves the base out. The command, its input, and its ID must
still agree.

## Alternatives

**Direct work on the hand's files.** Nothing would be copied. The cell would not see the command's
changes, and it would need a second way to read them.

**A merge within text files.** Two edits to different lines of one file could then succeed. The
merged file would combine lines that neither the cell nor the command had tested together.

**Trees named by a hash.** Each unchanged file now travels three times: with the call, as the base,
and inside the changes. A hand that stores trees by hash could receive a name in place of the
files. It would need a rule for when it may forget a tree.

## Limits

**Size.** A result from a remote hand must fit one message of 1 MiB. The base and the changes both
travel in it, so at most 393,216 bytes of unchanged files fit.

**Unedited files.** A sandbox can start with files of its own. A command does not receive those
that the cell never edited.

**Several commands.** The model and the simulation cover one command at a time. Two commands that
start from one base and write the same file are not covered.

**Other hosts.** The simulation runs the native host. TypeScript and Swift use the same merge, and
no test crashes them between the result and the merge.

## Evidence

### A wrong base

The planted fault `rebase` merges against the current files in the model, and TLC finds a lost
edit. The fault `rebase_at_land` does the same in the native host, and the simulation reports
`NewerEditLost`. Both checks date from 2026-12-22.

### Crashes in the simulation

The [simulation](../../../bindings/zig/sim/delegate.zig) stops the brain at one of seven points and restarts
it. It found that a restart stalled when a newer checkpoint existed, because the engine compared
the base as well.

After the repair, 256 seeds passed on 2026-12-22: four schedules for each of 64 combinations. The
planted fault `compare_base` restores the stall and fails.

```sh
# Reject the wrong base in the model. The build fails if TLC finds no violation.
zig build spec -Drows=delegate-mutation-rebase -Dtla2tools="$TLA2TOOLS_JAR"

# Run all 256 seeds, then plant each bug that a host reaches.
zig build sim -Dsim=delegate -Dfull
zig build mutants -Dpackets=delegate
```
