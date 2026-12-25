# Crash recovery of a journal file

An agent's journal records each model call and each tool call, so a session can continue after a crash.
The journal helps only if the file itself survives. A crash can cut the last write, a power loss can
undo one that looked complete, and a drive can return a changed bit.

This paper describes how zeptos stores the journal in one file. It shows that the file keeps every
record the host has acted on, that a crash leaves a file the next process can open, and that replacing
the file costs no more than the records it replaces.

## Introduction

A program writes to a file in two steps. `write` copies the bytes into the **page cache**, memory that
the operating system keeps for the drive. `fsync` waits until the drive holds them. This paper calls the
second step a **sync**.

A **crash** ends the process and keeps the page cache. A **power loss** also discards the page cache,
after the drive has stored any part of it in any order. A name in a directory works the same way: after a
`rename`, the drive holds the new name only once the directory was synced.

An **append** adds the records of one step to the journal. The host **acknowledges** an append once its
sync returned, and only then acts on it, as when it runs a tool. Three requirements follow:

1. An open returns every acknowledged record, and every record that an earlier open returned.
2. An open succeeds after any crash or power loss.
3. An open refuses a file in which a bit changed, rather than resume from a history with a gap.

The second and the third conflict. Both a cut append and a changed bit leave bytes that make no sense,
and the host must drop the first and refuse the second.

## The append log

Each append becomes one **frame**: a length, a checksum of the records, a checksum of the frame's head,
and the records. The host writes a frame, syncs the file, and starts the next append only after that.

A frame is **valid** if both checksums hold. The open reads valid frames from the start and stops at the
first frame that is not. What follows that frame decides:

```text
| A | B | C cut                 nothing valid follows: drop C, keep A and B

| A | B changed | C |           a valid frame follows: refuse the file

| A | B changed | seal          the seal follows: refuse the file
```

The **seal** covers the last frame. After the sync of a frame, the host writes 12 more bytes: a mark, their
own offset in the file, and a checksum of both. It does not sync them, and the next append overwrites
them. A seal that an open finds proves that every frame before it was synced.

**Proposition 1.** If only crashes and power losses touched the file, and no record contains the bytes of
a frame, then an open drops at most an append that was never acknowledged.

*Proof.* The host starts an append only after the sync of the one before it. At any moment the drive
therefore holds every earlier frame whole, and only the last frame can be incomplete. If a frame is not
valid, it is the last one, so no valid frame follows and the open drops it. Its sync never returned, so
the host never acknowledged it. ∎

**Proposition 2.** If a bit changed in an acknowledged frame and another frame or the seal follows it, the
open refuses the file.

*Proof.* The checksums are CRC-32, which detects every change of one bit, so the frame is not valid. The
frame or the seal after it was written whole and is valid. The open finds it and refuses the file. ∎

## Reading a file after a crash

A process may die between the write and the sync of a frame. The next process finds the frame whole in
the page cache. It may act on those records, and a power loss could then still remove them. The open must
sync the file before it returns.

One sync is not enough after an error. When a sync fails, Linux marks the pages as written although the
drive does not hold them, as [Rebello et al.][rebello] measured. A later sync finds nothing to do and
succeeds. The open therefore writes the last frame again, which marks its pages as changed, and then
syncs the file and its directory.

## Replacing the file

The journal would grow for the whole life of a session. Between turns, the host may replace it with a
**checkpoint**: one frame that holds the state of every finished turn. The order of the steps matters:

```text
step                      after a power loss, the name leads to

write a temporary file    the old file
sync the temporary file   the old file
rename it                 the old file or the new one
sync the directory        the new file
```

**Proposition 3.** A power loss at any step leaves a file with every acknowledged record.

*Proof.* The drive holds the checkpoint whole before the rename, so either file is complete when the name
can change. The host acknowledges no append between the rename and the sync of the directory. The old
file therefore lacks nothing until the drive has the new name for good. ∎

Both syncs are necessary. Without the first, the drive may store the new name before the new bytes, and
the name leads to an empty file. Without the second, an append may be acknowledged in the new file while a
power loss can still bring the old file back.

A file that begins with a checkpoint is an exception to the rule for the last frame. The checkpoint may be
the only frame, so the rule would drop a changed one as if a crash had cut it, and with it the whole
session. No crash can cut a checkpoint, since its bytes were synced before it had the name. The open
refuses such a file.

## The cost of checkpoints

A checkpoint costs as much as the state it holds. Let $s_i$ be the size of checkpoint $i$, and let $b_i$
be the bytes of the records written since the one before it. The host writes a checkpoint only when

$$b_i \ge \max(s_i, 16\thinspace\text{KiB}).$$

**Proposition 4.** All checkpoints of a session together are at most as large as all of its records.

*Proof.* Each record counts toward exactly one $b_i$. Summing $s_i \le b_i$ over the checkpoints gives
the claim. ∎

The rule also bounds the work of an open. Once a turn has ended, fewer than $\max(s, 16\thinspace\text{KiB})$
bytes of records follow the last checkpoint, where $s$ is the size of the state.

The host makes one exception, for a request that leaves the window of ids it remembers. Such a
checkpoint can come early, and the proposition then holds for the others.

## Alternatives

**A synced seal.** A sync of the seal would keep it through every power loss. It doubles the syncs of each
step.

**A seal in the write of its append.** This saves a write. A power loss can keep the seal and lose a part of
the append, and the open would then refuse a file that only a power loss touched.

**Checkpoints at a fixed interval.** This rule is simpler. With a checkpoint after every turn, a session of
$n$ turns of equal size writes on the order of $n^2$ bytes. With a longer interval, an open may have to
read the output of many turns.

**A database.** [SQLite][sqlite] solves the same problem with a journal of its own, and also gives
transactions and queries. zeptos needs neither here, and the library is larger than the code it would
replace.

## Limits

**A lost seal.** A power loss can take the seal of the last append. If a bit in that append then changes
before the next open, the append looks like a cut one. The open drops it without a message.

**Records that contain a frame.** A tool may print a journal file, so a record can hold a frame's bytes. If
a power loss removes the head of that append and keeps the rest, the open refuses the file. The
salvage option then recovers every acknowledged record.

**The drive.** Everything here assumes that a drive keeps what a sync confirmed. A drive that does not
can lose acknowledged records, and the file shows no sign of it.

## Evidence

Four checks cover the propositions:

- **Proof.** [Checkpoints.lean](../lean/Checkpoints.lean) proves how the open reads cut and changed files,
  and Proposition 4. It holds for a file of any size, and takes from the checksum only that it marks a
  changed frame as not valid.
- **Comparison.** The proof speaks about a copy of the file code. A test gives 3,200 files to the copy and
  to the code, and both must return the same records.
- **Model.** [Checkpoints.tla](../tla/Checkpoints.tla) checks the order of writes, syncs, and renames over
  349,675 states, with up to five appends and four faults. Fifteen variants, such as one that leaves out
  a sync, must each fail, and they do.
- **Simulation.** The real file code runs on a model of a drive that keeps or loses each 32-byte page of
  an unsynced write. The full run covers 2,000 random schedules.

No check runs on a real drive with a real power loss.

```sh
# Check the proof, the model, and the simulation.
zig build proofs -Dpackets=checkpoints -Dlean="$LEAN"
zig build spec -Dpackets=checkpoints -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim -Dsim=store -Dfull
```

[rebello]: https://www.usenix.org/conference/atc20/presentation/rebello
[sqlite]: https://www.sqlite.org/atomiccommit.html
