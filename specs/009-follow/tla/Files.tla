------------------------------- MODULE Files --------------------------------
(***************************************************************************)
(* One input of a device with a file, whose rows go up ahead of it. The    *)
(* server's scope holds the rows in order and takes an append only at the  *)
(* length that it names. Two processes of the device may both upload, as   *)
(* after a clock step, any append may lose its answer or land late, and a  *)
(* process may crash at any time. A process starts by probing how many     *)
(* rows the server holds, marks the input in the device's store once it    *)
(* found them all, and sends only a marked input.                          *)
(*                                                                         *)
(* Follow.tla, Successor.tla and Unanswered.tla cover what becomes of the  *)
(* message. Bug selects one planted defect, and check.tsv names the law    *)
(* that must catch it.                                                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Rows,    \* the rows of the file
    Procs,   \* the processes of the device
    Appends, \* the attempts to append a row, by all processes
    Crashes,
    Bug

Bugs == {"none", "mark_first", "count_unread", "unplaced"}
ASSUME Rows \in Nat \ {0} /\ Appends \in Nat /\ Crashes \in Nat /\ Bug \in Bugs

VARIABLES
    server,  \* the rows the server holds, each named by its place in the file
    known,   \* how many rows each process knows there, or Unknown before it probed
    air,     \* the appends on their way, each a row's place
    marked,  \* the device's store says that an attempt may begin
    sent,    \* a message or an admission left
    appends, crashes
vars == <<server, known, air, marked, sent, appends, crashes>>

Unknown == Rows + 1

Init == /\ server = <<>> /\ known = [p \in Procs |-> Unknown] /\ air = {} /\ marked = FALSE
        /\ sent = FALSE /\ appends = 0 /\ crashes = 0

\* A process finds the length, by halves over the rows' places.
Probe(p) ==
    /\ known[p] = Unknown /\ known' = [known EXCEPT ![p] = Len(server)]
    /\ UNCHANGED <<server, air, marked, sent, appends, crashes>>

\* A process sends the next row, which may land at once, later or never. Planted count_unread
\* takes a row without an answer for one that arrived.
Upload(p) ==
    /\ known[p] < Rows /\ appends < Appends /\ appends' = appends + 1
    /\ air' = air \cup {known[p]}
    /\ known' = IF Bug = "count_unread" THEN [known EXCEPT ![p] = @ + 1] ELSE known
    /\ UNCHANGED <<server, marked, sent, crashes>>

\* A row lands where it belongs, or conflicts. Planted unplaced takes it at any length.
Land(row) ==
    /\ row \in air /\ air' = air \ {row}
    /\ server' = IF Len(server) = row \/ Bug = "unplaced" THEN Append(server, row) ELSE server
    /\ UNCHANGED <<known, marked, sent, appends, crashes>>

\* A process hears that its row landed, or that another one stands there and probes again.
Heard(p) ==
    /\ known[p] < Rows /\ Len(server) > known[p]
    /\ \/ known' = [known EXCEPT ![p] = @ + 1]
       \/ known' = [known EXCEPT ![p] = Unknown]
    /\ UNCHANGED <<server, air, marked, sent, appends, crashes>>

\* The first attempt marks the input in the device's store. Planted mark_first does so before the
\* file arrived.
Mark(p) ==
    /\ ~marked /\ (known[p] = Rows \/ Bug = "mark_first") /\ marked' = TRUE
    /\ UNCHANGED <<server, known, air, sent, appends, crashes>>

\* Any process of the device sends a marked input, and trusts the mark.
Send == /\ marked /\ sent' = TRUE
        /\ UNCHANGED <<server, known, air, marked, appends, crashes>>

\* A process stops, and the next one starts from the device's store.
Crash(p) == /\ crashes < Crashes /\ crashes' = crashes + 1
            /\ known' = [known EXCEPT ![p] = Unknown]
            /\ UNCHANGED <<server, air, marked, sent, appends>>

Next == \/ Send \/ \E row \in air : Land(row)
        \/ \E p \in Procs : Probe(p) \/ Upload(p) \/ Heard(p) \/ Mark(p) \/ Crash(p)
Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK == /\ Len(server) <= Appends /\ air \subseteq 0..(Rows - 1)
          /\ known \in [Procs -> 0..Unknown] /\ appends \in 0..Appends /\ crashes \in 0..Crashes

\* F10.
FilesFirst == sent => server = [i \in 1..Rows |-> i - 1]

\* Witness: a process went on with a file that another one, or an earlier one, began.
WitnessResumed == ~(sent /\ crashes = Crashes /\ appends > Rows)
=============================================================================
