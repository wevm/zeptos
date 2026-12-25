# A remote command's changes need the base they started from

A cell sends a build to a hand and goes on. It edits `keep` while the build runs. The build returns a
tree that still holds the old `keep`, since it started from a copy. The brain must now decide whether
that old file is news.

The tree alone cannot answer. An unchanged old file and a deliberate return to the old content hold
the same bytes. The brain needs the files as the command found them.

```text
 path     base    command's tree    cell now    result
 --------------------------------------------------------------------------
 merge against the cell's current files
   keep   v1      v0                v1          v0      the edit is lost
   out    -       built             -           built

 merge against the base the command started from
   keep   v0      v0                v1          v1      the edit stays
   out    -       built             -           built

 the same base, and the command also wrote keep
   keep   v0      v2                v1          conflict
   out    -       built             -           -       nothing lands
```

## The base must travel with the result

A crash separates the two. The brain dies after the journal stores the result, and a new brain
restores the cell from a checkpoint. It has the changes. The sandbox in the checkpoint shows files,
and nothing in it states which of them the command saw.

The hand therefore returns the base with the changes. The journal stores both as one result, and the
landing needs no other record.

Trace the first example through a crash. The intent holds a checkpoint with `keep` at v0. The cell
writes v1, and a later nested call stores a second checkpoint with v1. The result arrives, and the
brain dies before the landing.

The new brain restores v1. The saved result states a base of v0 and a tree with v0, so the command left
`keep` alone. v1 stays, and `out` appears.

## The restored call no longer matches its intent

The same trace hides a second fault. The restored cell waits on the command, and the sandbox writes
the call again for the new brain. The base in that call now shows v1, while the intent shows v0.

A journal must refuse a restored call that differs from its record, since a different call has no
result to read. With the base included, that check rejects a correct cell.

The engine removes the base and the mount before it compares. The command, its input and its
operation ID must still match.

## All paths or none

A merge by path could land `out` and report `keep`. The cell would then hold an output of a source
file that it no longer has. The whole refusal leaves the cell's own files, and the paths in the error
let it start again.

The price is a whole run lost to one busy file. A cell that edits files while its commands run pays
it often. A cell that waits for each command never does.

## What would change the design

The base travels out with the call and back with the reply. Each unchanged file travels a third time
inside the changes. A hand that kept trees by their hash could take a tree's name in place of its
bytes.

That is worthwhile once sandboxes outgrow one 1 MiB frame. It needs a rule for when a hand may forget
a tree.

A merge inside a text file would turn some conflicts into successes. It would also combine lines that
no command and no cell had seen together.

## Evidence

### A wrong base fails in the model and in the code

The fault `rebase` in the model merges against the current files, and TLC reports a violation of G4.
The fault `rebase_at_land` replaces the echoed base with the sandbox's files in the native host. The
simulation then ends with `NewerEditLost`. Both checks date from 2026-12-22.

### The simulation found the mismatch

The [simulation](../../../src/sim/delegate.zig) kills the brain at one of seven places and restarts it.
Its cell makes a nested call after its own edit, which stores the newer checkpoint. A restart from
that checkpoint stalled, because the engine compared the whole input.

The fix compares the input without the base. The planted fault `compare_base` restores the stall. After
the fix, 256 seeds passed on 2026-12-22, four schedules for each of 64 combinations.

```sh
# Reject the wrong base in the model. The build fails if TLC finds no violation.
zig build spec -Drows=delegate-mutation-rebase -Dtla2tools="$TLA2TOOLS_JAR"

# Run all 256 seeds, then plant each bug that a host reaches.
zig build sim -Dsim=delegate -Dfull
zig build mutants -Dpackets=delegate
```

### What this does not establish

Each seed runs one command and at most one crash. The model adds a second crash and still has one
command. Neither covers two commands of one pass that write the same file, where the first landing is
the newer edit for the second.

The simulation runs the native host. TypeScript and Swift merge through the same Zembed call, and
their scenarios contain no crash between the result and the landing.
