# 016. Journal file

**The journal file holds one session's records on a drive.
An open returns every append the file acknowledged, and refuses a file whose damage no crash explains.**

## Motivation

The [journal](../006-journal/README.md) decides from its records what a restart may do. Those laws
assume a store that keeps what it acknowledged. The native host builds that store from one file.

A drive offers less than a store. A crash can cut a write at any byte, write its pages in any order, or
keep a rename without the bytes behind it. A failed sync can leave pages that no later sync writes.

A torn write and a flipped bit look alike, and they need opposite answers. The host must drop the first,
since nothing acted on it. It must refuse the second, since a tool call may have run on it.

A log also grows without end, and every resume reads it. The file therefore needs a way to start again
without a moment in which a crash loses the session.

## Design

### Frames

The [native host](../../bindings/zig/host/journal.zig) keeps one file per session,
`<home>/sessions/<id>.journal`. The home is `--home` or `$HOME/.zeptos`. Each append writes one
**frame**:

```text
 +-------------------+------------------+------------------+----
 | "zeptosJ" 0x01    | frame, append 1  | frame, append 2  | ... seal
 | 8 bytes           |                  |                  |
 +-------------------+------------------+------------------+----
                      |
                      v
   0            4              8               12
   +------------+--------------+---------------+------------------------+
   | payload    | CRC-32 of    | CRC-32 of     | entries: u32 length,   |
   | length u32 | payload      | bytes 0 to 8  | then one record, again |
   +------------+--------------+---------------+------------------------+
```

A frame with entries of lengths $e_1, \dots, e_k$ takes $12 + \sum_i (4 + e_i)$ bytes. The intent of one
tool call takes $12 + 4 + 16 = 32$.

An append is one write and one sync, so the file holds it whole or an open drops it whole. On macOS the
sync adds `F_FULLFSYNC`, since `fsync` alone leaves data in the drive's cache. The file has no lock,
since the [inbox](../008-inbox/README.md) decides which process owns a session.

A **seal** of 12 bytes ends the file: `0xffffffff`, its own offset as a u32, and the CRC-32 of those 8
bytes. The host writes it after the sync of the frame before it, without another sync, and the next
append overwrites it. A seal has the form of a frame's head with a length no file holds. A host from
before the seal therefore drops it as a torn tail, and the version stays 1.

A file without the 8-byte header is version 0, which framed each record alone. The host rewrites it at
open. A later version is refused with `Unsupported`.

### Torn tails and damage

Every append syncs before the next one starts, so a crash can damage only the last frame. The drive may
keep any subset of its pages. The host therefore reads a bad frame by what follows it:

- **No valid frame follows.** The frame is a **torn tail**, an append without an acknowledgement. The
  host drops it, truncates the file and syncs.
- **A valid frame or the seal follows.** An acknowledged append is damaged. The host refuses the file
  with `Corrupt`.
- **The frame starts the file and holds a checkpoint.** The host refuses the file too. A
  [checkpoint](#checkpoints) reaches the drive before the file has its name, so no crash cuts one. Most
  sessions rest as one checkpoint, and dropping it would drop the whole session.

If the head of the bad frame survives, the host trusts its length and searches only after the payload. A
record can hold the bytes of a frame, as a tool result that printed a journal does.

`zeptos exec --resume ID --salvage` keeps the frames before the damage. It first copies the whole file
to `<name>.corrupt` and syncs the copy. When an earlier salvage left other bytes there, the copy goes to
`<name>.corrupt.1`, and so on. Each copy gets its name by a rename, so a name never holds a part of one.

The seal carries its offset, since a tool result can also hold the seal of the file that a tool printed.
Damage in the seal itself loses nothing.

The rule has two blind spots. A power loss can take the seal, which no sync covers. Damage in the last
append before the next open then looks like a torn tail, and the host drops that append without a word.
An open writes the seal again. A torn append that lost its head and whose payload holds a whole frame
looks like damage, and the host refuses the file. A salvage then loses no acknowledged record.

### Directories

A new file needs a name that survives a power loss, and so does each directory above it. The host makes
`<home>/sessions` one directory at a time and syncs each into its parent before it makes the next one in
it. A directory that holds another therefore has its name on the drive. Only the deepest one that a start
finds may lack it, after a process that died in between, so the host syncs that one first.

### Open

An open must not return a record that a power loss can still take. A process that died before its sync
left the last frame in the page cache alone. A failed sync is worse, since the kernel marks the pages
clean and a later sync skips them.

The host therefore writes the last frame again. It then syncs the file and its directory before `open`
returns. A checkpoint alone in its file needs no second write, since it was synced before its rename.
Last, the open writes the seal if the file lacks one.

### Checkpoints

Between turns the engine may store a **checkpoint**: the history, the request table, the cell values and
the compaction state. A resume reads the last checkpoint and the records after it.

```mermaid
stateDiagram-v2
    [*] --> Old
    Old --> Written: write name.tmp
    Written --> Synced: sync name.tmp
    Synced --> Renamed: rename over the journal
    Renamed --> New: sync the directory
    New --> [*]
    Written --> Old: crash
    Synced --> Old: crash
    Renamed --> Old: power loss
    Renamed --> New: power loss
```

The next append of any kind waits for the directory's sync. A crash before it leaves the old file or the
new one, and both hold every acknowledged record.

The engine waits until the records since the last checkpoint outweigh the state. Let $s_i$ be
the size of checkpoint $i$ and $b_i$ the bytes appended before it since the previous one. The rule is
$b_i \ge \max(s_i, 16\thinspace\text{KiB})$, so over a session

$$
\sum_i s_i \le \sum_i b_i ,
$$

and all writes together stay within about twice the records. A resume reads one checkpoint and fewer than
$\max(s, 16\thinspace\text{KiB})$ bytes of records after it, for a state of size $s$.

One case checkpoints early: a request that leaves the window of 1,024 remembered ids.

The checkpoint carries its own format version. The engine writes the oldest version that can hold the
state, up to 5, and refuses a later one with `unsupported`. Version 5 says that the last turn before the
checkpoint was cancelled, so an older zeptos cannot open a store that ends in one.

## Laws and invariants

`P` names the laws of the journal file. All are invariants over the file, the drive and the host's own
steps. P3 also promises that an open ends, under weak fairness of the host.

- **P1. An open returns every record the host may act on: each acknowledged append, and each record that an earlier open returned, whatever crashes, power losses and failed syncs came between.** Inv `Durable`. Mutation `spec:no_sync`, `code:no_sync`, and `spec:no_dir_sync`, `code:no_dir_sync`, and `spec:no_open_sync`, `code:no_open_sync`, and `spec:no_open_dir_sync`, `code:no_open_dir_sync`, and `spec:no_tail_rewrite`, `code:no_tail_rewrite`, and `code:path_unsynced`, and `code:found_path_unsynced`. Test `sim:store`.
- **P2. An append without an acknowledgement comes back whole or not at all, and nothing else follows the acknowledged ones.** Inv `WholeAppends`. Mutation `spec:torn_returned`, `code:entries_apart`. Test `sim:store`.
- **P3. A file that only crashes, power losses and failed syncs touched opens, and every open ends.** The torn append that holds a whole frame is the one exception. Inv `TornOpens`. Property `OpensAgain`. Mutation `spec:torn_as_corrupt`, `code:torn_as_corrupt`, and `spec:stuck_open`, and `code:keep_torn_tail`, and `spec:no_tmp_sync`, `code:no_tmp_sync`, and `spec:seal_early`, `code:seal_early`, and `code:seal_anywhere`. Test `sim:store`.
- **P4. An open refuses a file with damage in any append that a frame or a seal follows, and in a checkpoint that starts the file, and leaves its bytes as they are.** Inv `DamageRefused`. Mutation `spec:damage_as_torn`, `code:no_head_crc`, and `spec:seal_ignored`, `code:seal_ignored`, and `code:open_unsealed`, and `spec:checkpoint_as_torn`, `code:checkpoint_as_torn`. Test `sim:store`.
- **P5. A salvage cuts a file only once a copy of it is on the drive, and leaves the copies that earlier salvages kept.** Inv `CopyKept`. Mutation `spec:no_copy`, `code:torn_tail_kept_by_salvage`, and `spec:copy_unsynced`, `code:copy_unsynced`, and `code:one_copy`. Test `sim:store`.

P1 assumes a drive that keeps what a sync confirmed. No software recovers from one that does not.

## Alternatives

**A sync of the seal.** It would close the first blind spot. It also doubles the syncs of a serial tool
call, to detect damage in one frame after a power loss.

**The seal in the same write as its append.** It saves one write. A power loss can then keep the seal and
lose a page of the append, and the host would refuse a file that no damage touched.

**A checkpoint appended to the file.** The log then never shrinks, and an open reads bytes it does not
use. The rename costs one directory sync and keeps the file near twice the state.

**A truncation after an appended checkpoint.** It saves the second file. A crash between the two leaves
both, which is safe, but file systems offer no call that drops the start of a file.

**A database.** It brings its own log, recovery and lock, and more code than the rest of the host.

## Verification

[Checkpoints.tla](tla/Checkpoints.tla) models the file, the page cache, the drive and the directory. The
host may die before any write, sync or rename. A power loss keeps each unsynced frame whole, torn or not
at all, and either name after a rename. The seal is a last slot that a power loss may lose, and its write
may fail. One bit may flip in a file at rest.

The config `checkpoints` allows 5 appends and 4 faults, and has 349,675 distinct states. The verdict table
has 24 rows: that config, 15 planted faults and 8 witnesses. A witness is a state
that TLC must reach, such as an old file under the name after a rename.

### Proof

[Checkpoints.lean](lean/Checkpoints.lean) proves what the bytes decide, for every file and any checksum:

- `whole_file` and `keeps_acknowledged`: whatever bytes follow the acknowledged appends, an open that succeeds returns them first, and a salvage always succeeds.
- `torn_append` and `torn_over_seal`: an append cut at any byte is dropped whole, and the file opens.
- `short_tail`: a file without its seal, or with a damaged one, opens and keeps every append.
- `earlier_damage_refused`, `last_damage_refused` and `checkpoint_refused`: a bad frame before a valid one or before the seal refuses the file, and so does a bad checkpoint at its start.
- `checkpoints_outweighed` and `tail_bounded`: the two bounds under [Checkpoints](#checkpoints).

The first two assume that a head whose checksum holds names the frame's real length. A flipped bit in
the head breaks that checksum, since a CRC detects every single-bit error.

The [differential lab](../../tests/labs/checkpoints_model_lab.zig) writes and reads 3,200 files with the
real `append` and `open`: whole, without a seal, cut, zeroed, extended and with flipped bits. The Lean
copy must agree on every byte and record. The ten planted bugs that change what the bytes mean fail it.
The other 15 change syncs, copies or versions. Eighteen planted faults in the proof each break it.

### Simulation

The [store simulation](../../bindings/zig/sim/store.zig) runs the real file code on a model of a drive. A power loss
keeps or drops each 32-byte page of an unsynced write on its own. Each seed runs up to 120 actions with
power losses, crashes, failed syncs, full disks, checkpoints and flipped bits. A quarter of the files
lose their seal before a bit flips.

The gate runs 200 seeds and the full run 2,000. All 25 [planted bugs](dst/store.mutations.json)
fail it.

### What the checks leave out

- **Reordered pages of one frame.** The model tears a frame as a whole. The simulation orders its pages.
- **The frame that a torn append can hold.** The simulation reaches that refusal, and the model does not.
- **Version 0.** The simulation starts some seeds from it. The proof covers version 1 alone.
- **A second damaged file.** The model keeps one copy. The simulation damages a file up to three times.
- **Directories.** The model starts with the directory in place. The simulation makes the path.

```sh
# Model-check the chapter.
zig build spec trace -Dpackets=checkpoints -Dtla2tools="$TLA2TOOLS_JAR"

# Check the Lean proof, compare its model with the file code and plant bugs in both.
zig build proofs -Dpackets=checkpoints -Dlean="$LEAN"

# Simulate the file, then plant its bugs.
zig build sim -Dsim=store
zig build mutate -Dpackets=sim-store -Dtla2tools="$TLA2TOOLS_JAR"
```

## References

- [Native file](../../bindings/zig/host/journal.zig): `Journal.open`, `Journal.append`, `Store`
- [Engine](../../src/engine): `checkpoint`, `write_checkpoint`, `restore_checkpoint`
- [Journal](../006-journal/README.md) and [session inbox](../008-inbox/README.md)
- [Model verdicts](tla/check.tsv), planted bugs [in the file](dst/store.mutations.json) and [in the proof](lean/mutations.json)

jxom approved P1 to P5 on 2026-12-25, and the seal in P4 on 2026-12-26. A change to a law reopens its
model, its code and its planted bugs.

### Prior art

- [Pillai et al., All File Systems Are Not Created Equal](https://www.usenix.org/conference/osdi14/technical-sessions/presentation/pillai) shows which writes a crash may reorder. The rename after a sync, and the directory's own sync, follow its findings.
- [Rebello et al., Can Applications Recover from fsync Failures?](https://www.usenix.org/conference/atc20/presentation/rebello) shows that a failed sync marks pages clean. The open writes the last frame again for that reason.
- [SQLite, Atomic Commit](https://www.sqlite.org/atomiccommit.html) syncs a file before the step that makes it count. A checkpoint does the same before its rename.
- [TigerBeetle, Tiger Style](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md) bounds every resource. The checkpoint rule bounds the file by the state.

### Research

- [Crash recovery of a journal file](research/README.md)

[Specs](../README.md)
