---------------------------- MODULE Checkpoints ----------------------------
(***************************************************************************)
(* The native host's journal file (bindings/zig/host/journal.zig): appends,         *)
(* checkpoints that start the file again, and a host that dies or loses    *)
(* its power at any write, sync or rename. A file has two contents: `c`,   *)
(* what the page cache shows to every process, and `d`, what the drive     *)
(* holds. A sync copies the first to the second. A sync that fails marks   *)
(* the pages clean, so a later sync skips them (`skip`).                   *)
(*                                                                         *)
(* An append writes one frame at the end of the file and syncs it. A       *)
(* checkpoint writes a new file with one frame, which holds the effect of  *)
(* every record so far, syncs it, renames it over the journal and syncs    *)
(* the directory. Until that last sync the drive may still name the old    *)
(* file (`prev`). An open reads the page cache, cuts a torn frame off,     *)
(* writes the last frame again, and syncs the file and the directory       *)
(* before the host acts on what it read.                                   *)
(*                                                                         *)
(* A seal ends the file: a last slot that the host writes once the frames  *)
(* before it are on the drive, and does not sync. The next append takes    *)
(* its place. A bad frame before a seal is damage. The seal's own write    *)
(* may fail, as on a full disk, which fails nothing.                       *)
(*                                                                         *)
(* A power loss leaves each frame that the drive does not hold whole,      *)
(* torn or absent. Once, a bit flips in a frame at rest.                   *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS MaxAppends, MaxFaults, Bug

Bugs == {"none", "no_sync", "no_dir_sync", "no_tmp_sync", "no_open_sync", "no_open_dir_sync",
         "no_tail_rewrite", "torn_returned", "torn_as_corrupt", "damage_as_torn",
         "checkpoint_as_torn", "no_copy", "copy_unsynced", "stuck_open", "seal_ignored",
         "seal_early"}

ASSUME MaxAppends \in 1..6 /\ MaxFaults \in 0..4 /\ Bug \in Bugs

Ids == 1..MaxAppends

VARIABLES
    pc,       \* what the host does next, "closed" with no process and "refused" after such an open
    main,     \* the file that the journal's name shows
    prev,     \* the file that the drive's directory may still name after a rename, or NoFile
    tmp,      \* the checkpoint's new file before its rename
    next,     \* the id of the next append, new for each try
    flight,   \* the append no answer came for, or 0
    log,      \* the appends the host may act on: acknowledged, or read by an open (history)
    seen,     \* the appends the last open returned
    faults,
    flipped,  \* a bit flipped
    hurt,     \* the flip is in a frame that no crash can have cut, and no salvage dropped it yet
    copy,     \* the damaged file's copy: "none", "cache" or "drive"
    dropped   \* a salvage cut the damaged frame off (history)

vars == <<pc, main, prev, tmp, next, flight, log, seen, faults, flipped, hurt, copy, dropped>>

\* A frame holds the appends `has`: one, or for a checkpoint every one so far.
Frame(has, ck, ok) == [has |-> has, ck |-> ck, ok |-> ok]
Empty  == [c |-> <<>>, d |-> <<>>, skip |-> {}]
NoFile == [c |-> <<Frame(<<>>, FALSE, "none")>>, d |-> <<>>, skip |-> {}]

\* The slot of a seal, and the frames of `c` with one after them.
Seal == [has |-> <<>>, ck |-> FALSE, ok |-> "seal"]
Frames(c) == IF c # <<>> /\ c[Len(c)].ok = "seal" THEN SubSeq(c, 1, Len(c) - 1) ELSE c

Torn(f) == [f EXCEPT !.ok = "torn"]
IsPrefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a

\* The length of the frames before the first bad one. Planted torn_returned takes a torn one too.
Good(c) == LET ok(i) == c[i].ok = "good" \/ (Bug = "torn_returned" /\ c[i].ok = "torn")
           IN  CHOOSE n \in 0..Len(c) : (\A i \in 1..n : ok(i)) /\ (n = Len(c) \/ ~ok(n + 1))
Whole(c) == SubSeq(c, 1, Good(c))
\* The appends that frames hold. Only the first frame can be a checkpoint.
RECURSIVE Read(_)
Read(c) == IF c = <<>> THEN <<>> ELSE Head(c).has \o Read(Tail(c))

\* Whether an open refuses the file: a valid frame follows a bad one, or a checkpoint that starts the
\* file is bad.
Refuses(c) ==
    LET n == Good(c) IN
    \* What follows a seal is an append that a crash cut.
    /\ n < Len(c) /\ c[n + 1].ok # "seal"
    /\ \/ \E i \in (n + 2)..Len(c) : \/ c[i].ok = "good" /\ Bug # "damage_as_torn"
                                     \/ c[i].ok = "seal" /\ Bug \notin {"damage_as_torn", "seal_ignored"}
       \/ n = 0 /\ c[1].ck /\ Bug # "checkpoint_as_torn"
       \/ Bug = "torn_as_corrupt"

\* The frames of `f` that the next sync writes.
Same(f, i) == i <= Len(f.d) /\ f.d[i] = f.c[i]
Dirty(f) == {i \in DOMAIN f.c : ~Same(f, i)} \ f.skip
Synced(f) == [f EXCEPT !.d = [i \in DOMAIN f.c |-> IF Same(f, i) \/ i \in Dirty(f)
                                                   THEN f.c[i] ELSE Torn(f.c[i])]]
Failed(f) == [f EXCEPT !.skip = @ \cup Dirty(f)]
\* `f` after the write of a seal it lacks, or after that write failed.
Sealed(f) == IF Frames(f.c) # f.c THEN {f} ELSE {f, [f EXCEPT !.c = Append(@, Seal), !.skip = @ \ {Len(f.c) + 1}]}

\* What a power loss leaves of `f`: either length, and each frame the drive did not hold as the
\* cache had it, as the drive had it, or torn.
Slot(f, i) == IF i \in DOMAIN f.c /\ Same(f, i) THEN {f.c[i]}
              ELSE (IF i <= Len(f.c) THEN {Torn(f.c[i])} \cup (IF i \in f.skip THEN {} ELSE {f.c[i]})
                                     ELSE {})
                   \cup (IF i <= Len(f.d) THEN {f.d[i], Torn(f.d[i])} ELSE {})
RECURSIVE Contents(_, _)
Contents(f, n) == IF n = 0 THEN {<<>>}
                  ELSE {Append(s, x) : s \in Contents(f, n - 1), x \in Slot(f, n)}
After(f) == {[c |-> s, d |-> s, skip |-> {}] :
                s \in Contents(f, Len(f.c)) \cup Contents(f, Len(f.d))}

Init == /\ pc = "ready" /\ main = Empty /\ prev = NoFile /\ tmp = Empty /\ next = 1
        /\ flight = 0 /\ log = <<>> /\ seen = <<>> /\ faults = 0 /\ flipped = FALSE
        /\ hurt = FALSE /\ copy = "none" /\ dropped = FALSE

\* One write at the end of the file, over the seal. Planted seal_early writes the new seal with it.
Write == /\ pc = "ready" /\ next \in Ids
         /\ LET c == Append(Frames(main.c), Frame(<<next>>, FALSE, "good"))
            IN  main' = [main EXCEPT !.c = IF Bug = "seal_early" THEN Append(c, Seal) ELSE c,
                                     !.skip = @ \ {Len(c)}]
         /\ flight' = next /\ next' = next + 1 /\ pc' = "sync"
         /\ UNCHANGED <<prev, tmp, log, seen, faults, flipped, hurt, copy, dropped>>

\* The sync that acknowledges the append, and the seal after it.
Sync == /\ pc = "sync" /\ pc' = "ready"
        /\ main' \in Sealed(IF Bug = "no_sync" THEN main ELSE Synced(main))
        /\ log' = Append(log, flight) /\ flight' = 0
        /\ UNCHANGED <<prev, tmp, next, seen, faults, flipped, hurt, copy, dropped>>

\* An append that ends in a checkpoint writes a new file, over any an earlier try left.
Fresh == /\ pc = "ready" /\ next \in Ids
         /\ tmp' = [tmp EXCEPT !.c = <<Frame(Append(log, next), TRUE, "good"), Seal>>, !.skip = {}]
         /\ flight' = next /\ next' = next + 1 /\ pc' = "tmp_sync"
         /\ UNCHANGED <<main, prev, log, seen, faults, flipped, hurt, copy, dropped>>

TmpSync == /\ pc = "tmp_sync" /\ pc' = "rename"
           /\ tmp' = IF Bug = "no_tmp_sync" THEN tmp ELSE Synced(tmp)
           /\ UNCHANGED <<main, prev, next, flight, log, seen, faults, flipped, hurt, copy, dropped>>

\* The drive names the old file until the directory is synced. A second rename before that leaves
\* the oldest one.
Rename == /\ pc = "rename" /\ pc' = "dir_sync"
          /\ main' = tmp /\ tmp' = Empty /\ prev' = IF prev = NoFile THEN main ELSE prev
          /\ UNCHANGED <<next, flight, log, seen, faults, flipped, hurt, copy, dropped>>

DirSync == /\ pc = "dir_sync" /\ pc' = "ready"
           /\ prev' = IF Bug = "no_dir_sync" THEN prev ELSE NoFile
           /\ log' = Append(log, flight) /\ flight' = 0
           /\ UNCHANGED <<main, tmp, next, seen, faults, flipped, hurt, copy, dropped>>

\* An open cuts the torn frame off and writes the last whole one again, unless it is a checkpoint
\* that started the file, which was synced before its rename.
Kept == LET c == Whole(main.c)
            n == Len(c)
            again == n > 1 \/ (n = 1 /\ ~c[1].ck)
            \* A whole file keeps its seal.
            sealed == IF Len(main.c) = n + 1 /\ main.c[n + 1].ok = "seal" THEN <<Seal>> ELSE <<>>
        IN  [c |-> c \o sealed, d |-> main.d,
             skip |-> {i \in main.skip : i <= Len(c \o sealed)
                                         /\ (i # n \/ ~again \/ Bug = "no_tail_rewrite")}]

\* Planted stuck_open waits for a torn frame to become whole.
Open == /\ pc = "closed"
        /\ ~(Bug = "stuck_open" /\ \E i \in DOMAIN main.c : main.c[i].ok = "torn")
        /\ IF Refuses(main.c)
           THEN pc' = "refused" /\ UNCHANGED <<main, seen>>
           ELSE pc' = "open_sync" /\ main' = Kept /\ seen' = Read(Whole(main.c))
        /\ UNCHANGED <<prev, tmp, next, flight, log, faults, flipped, hurt, copy, dropped>>

OpenSync == /\ pc = "open_sync" /\ pc' = "open_dir"
            /\ main' = IF Bug = "no_open_sync" THEN main ELSE Synced(main)
            /\ UNCHANGED <<prev, tmp, next, flight, log, seen, faults, flipped, hurt, copy, dropped>>

\* The host acts on what it read from here on.
OpenDir == /\ pc = "open_dir" /\ pc' = "ready"
           /\ prev' = IF Bug = "no_open_dir_sync" THEN prev ELSE NoFile
           /\ log' = seen /\ flight' = 0
           /\ main' \in Sealed(main)
           /\ UNCHANGED <<tmp, next, seen, faults, flipped, hurt, copy, dropped>>

\* A salvage copies the file, syncs the copy, and cuts the file before the damage.
Copy == /\ pc = "refused" /\ copy # "drive"
        /\ copy' = "cache" /\ pc' = "copy_sync"
        /\ UNCHANGED <<main, prev, tmp, next, flight, log, seen, faults, flipped, hurt, dropped>>

CopySync == /\ pc = "copy_sync" /\ pc' = "refused"
            /\ copy' = "drive"
            /\ UNCHANGED <<main, prev, tmp, next, flight, log, seen, faults, flipped, hurt, dropped>>

Common(a, b) == IF IsPrefix(a, b) THEN a ELSE b
Salvage == /\ \/ pc = "refused" /\ (copy = "drive" \/ Bug = "no_copy")
              \/ pc = "copy_sync" /\ Bug = "copy_unsynced"
           /\ main' = Kept /\ seen' = Read(Whole(main.c)) /\ pc' = "open_sync"
           \* The salvage gives up what the damage reached, and what came after it.
           /\ log' = Common(log, Read(Whole(main.c)))
           /\ hurt' = FALSE /\ dropped' = TRUE
           /\ UNCHANGED <<prev, tmp, next, flight, faults, flipped, copy>>

Alive == pc \notin {"closed", "refused"}
Fault == faults < MaxFaults /\ faults' = faults + 1

\* The process dies, and the page cache lives.
Crash == /\ Fault /\ Alive /\ pc' = "closed" /\ tmp' = tmp
         /\ UNCHANGED <<main, prev, next, flight, log, seen, flipped, hurt, copy, dropped>>

\* A sync fails, and the host stops.
SyncFails == /\ Fault /\ pc \in {"sync", "tmp_sync", "dir_sync", "open_sync", "open_dir"}
             /\ pc' = "closed"
             /\ main' = IF pc \in {"sync", "open_sync"} THEN Failed(main) ELSE main
             /\ tmp' = IF pc = "tmp_sync" THEN Failed(tmp) ELSE tmp
             /\ UNCHANGED <<prev, next, flight, log, seen, flipped, hurt, copy, dropped>>

\* The page cache is gone, and the drive names either file.
Power == /\ Fault /\ pc' = "closed" /\ tmp' = Empty /\ prev' = NoFile
         /\ main' \in After(main) \cup (IF prev = NoFile THEN {} ELSE After(prev))
         /\ copy' = IF copy = "drive" THEN copy ELSE "none"
         /\ UNCHANGED <<next, flight, log, seen, flipped, hurt, dropped>>

\* A bit flips in a whole frame or in the seal of a file that rests on the drive. In the last frame of
\* a file without a seal it reads as a cut append, except in a checkpoint that starts the file. In the
\* seal it changes nothing.
Flip == /\ pc = "closed" /\ ~flipped /\ prev = NoFile
        /\ \E i \in DOMAIN main.c :
             /\ main.c[i].ok \in {"good", "seal"} /\ main.c = main.d
             /\ LET bad == [main.c EXCEPT ![i].ok = "flipped"]
                    rest == Read(SubSeq(main.c, 1, i - 1))
                    \* A frame cut after the damage follows it with no whole frame.
                    alone == ~\E j \in (i + 1)..Len(main.c) : main.c[j].ok \in {"good", "seal"}
                    last == alone /\ ~(i = 1 /\ main.c[1].ck)
                    seal == main.c[i].ok = "seal"
                IN  /\ main' = [c |-> bad, d |-> bad, skip |-> {}]
                    /\ hurt' = (~seal /\ ~last)
                    /\ log' = IF last /\ ~seal THEN Common(log, rest) ELSE log
        /\ flipped' = TRUE
        /\ UNCHANGED <<pc, prev, tmp, next, flight, seen, faults, copy, dropped>>

Done == /\ \/ pc = "ready" /\ next \notin Ids
           \/ pc = "closed" /\ Bug = "stuck_open"
        /\ UNCHANGED vars

Next == Write \/ Sync \/ Fresh \/ TmpSync \/ Rename \/ DirSync \/ Open \/ OpenSync \/ OpenDir
        \/ Copy \/ CopySync \/ Salvage \/ Crash \/ SyncFails \/ Power \/ Flip \/ Done

Fairness == WF_vars(Open) /\ WF_vars(OpenSync) /\ WF_vars(OpenDir) /\ WF_vars(Copy)
            /\ WF_vars(CopySync) /\ WF_vars(Salvage)

Spec == Init /\ [][Next]_vars /\ Fairness

Files == [c : Seq([has : Seq(Ids), ck : BOOLEAN, ok : {"good", "torn", "flipped", "seal", "none"}]),
          d : Seq([has : Seq(Ids), ck : BOOLEAN, ok : {"good", "torn", "flipped", "seal", "none"}]),
          skip : SUBSET (1..(MaxAppends + 2))]
TypeOK == /\ pc \in {"ready", "sync", "tmp_sync", "rename", "dir_sync", "closed", "refused",
                     "open_sync", "open_dir", "copy_sync"}
          /\ main \in Files /\ prev \in Files /\ tmp \in Files
          /\ next \in 1..(MaxAppends + 1) /\ flight \in 0..MaxAppends
          /\ log \in Seq(Ids) /\ seen \in Seq(Ids) /\ faults \in 0..MaxFaults
          /\ flipped \in BOOLEAN /\ hurt \in BOOLEAN /\ dropped \in BOOLEAN
          /\ copy \in {"none", "cache", "drive"}
          /\ \A i \in 2..Len(main.c) : ~main.c[i].ck

Opened == pc \in {"open_sync", "open_dir"}
\* P1.
Durable == Opened => IsPrefix(log, seen)
\* P2.
WholeAppends == Opened => seen \in {log, Append(log, flight)}
\* P3.
\* The damaged file can come back with a power loss that takes a salvage.
TornOpens == pc = "refused" => hurt \/ dropped
\* P4.
DamageRefused == hurt => pc \in {"closed", "refused", "copy_sync"}
\* P5.
CopyKept == dropped => copy = "drive"
\* P3 too.
OpensAgain == pc = "closed" ~> pc \in {"ready", "refused"}

WitnessCheckpointAfterPower == ~(Opened /\ faults > 0 /\ main.c # <<>> /\ main.c[1].ck)
WitnessOldFileAfterRename == ~(Opened /\ flight # 0 /\ Len(log) > 1 /\ seen = log /\ faults = 1)
WitnessTornTail == ~(pc = "closed" /\ main.c # <<>> /\ main.c[Len(main.c)].ok = "torn"
                     /\ main.c[Len(main.c)].has # <<>> /\ ~flipped)
WitnessUnansweredKept == ~(Opened /\ flight # 0 /\ seen = Append(log, flight))
WitnessSalvaged == ~(pc = "ready" /\ dropped /\ Len(log) > 0)
WitnessSealRefuses == ~(pc = "refused" /\ \E i \in 1..(Len(main.c) - 1) :
                          i > 1 /\ main.c[i].ok = "flipped" /\ main.c[i + 1].ok = "seal")
WitnessLostSeal == ~(pc = "closed" /\ flipped /\ ~hurt /\ Len(main.c) > 1
                     /\ main.c[Len(main.c)].ok = "flipped" /\ main.c[Len(main.c)].has # <<>>)
WitnessSkipped == ~(pc = "closed" /\ main.skip # {})
=============================================================================
