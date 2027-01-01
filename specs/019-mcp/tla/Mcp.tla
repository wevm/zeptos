---- MODULE Mcp ----
(***************************************************************************)
(* One MCP server on a pipe pair and the calls of the sessions that share  *)
(* it, as bindings/zig/host/mcp.zig drives them. The client opens the server in the *)
(* modern era or, after a refusal, an exit or silence, in the 2025 era. It *)
(* then takes one call at a time: it writes one line and reads lines until *)
(* the answer. A cancel or a deadline ends a call at any point, also       *)
(* inside a line.                                                          *)
(*                                                                         *)
(* The server answers a call now, later, twice or never. It may write      *)
(* useless lines and requests of its own, and end at any message.          *)
(*                                                                         *)
(* An HTTP server has a connection of its own for each request, so only    *)
(* the opening applies to it.                                              *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Calls,      \* The calls, as numbers from 1.
    MaxNoise,   \* The useless lines and requests that the server may write at once.
    Bug         \* The planted bug, or "none".

VARIABLES
    mode,       \* How the server treats discovery.
    phase,      \* The client's opening, then "open", "failed", "closing" or "closed".
    procs,      \* The server processes that run.
    starts,     \* The processes started.
    stage,      \* What the running server has read of its opening.
    disorder,   \* The server read a message its stage does not allow.
    up,         \* The lines on the way to the server.
    down,       \* The lines on the way to the client.
    garbage,    \* The server read part of a line joined to another line.
    owed,       \* The calls the server has read and will answer later, or never.
    noise,      \* The useless lines and requests written so far, up to MaxNoise.
    got,        \* How often the server read each call.
    told,       \* How often the server read that each call was given up.
    holders,    \* The calls that read the server's lines.
    result,     \* Each call's end: "none", "own", "other" or "failed".
    lost,       \* A reader skipped the answer of a call that still waits.
    broken,     \* The client gave the server up.
    cut,        \* A write ended inside a line.
    asked,      \* The server's requests that the client read.
    refused     \* The refusals that the client wrote.

vars == <<mode, phase, procs, starts, stage, disorder, up, down, garbage, owed, noise, got, told,
          holders, result, lost, broken, cut, asked, refused>>
opening == <<mode, starts, stage, disorder>>
calling == <<holders, result, lost, broken, cut, asked, refused>>

Modes == {"modern", "refuses", "exits", "silent"}
Line(kind, call) == [kind |-> kind, call |-> call]
None == 0

Init ==
    /\ mode \in Modes
    /\ phase = "discover"
    /\ procs = 1 /\ starts = 1
    /\ stage = "fresh" /\ disorder = FALSE
    /\ up = <<>> /\ down = <<>> /\ garbage = FALSE
    /\ owed = {} /\ noise = 0
    /\ got = [c \in Calls |-> 0]
    /\ told = [c \in Calls |-> 0]
    /\ holders = {}
    /\ result = [c \in Calls |-> "none"]
    /\ lost = FALSE /\ broken = FALSE /\ cut = FALSE
    /\ asked = 0 /\ refused = 0

------------------------------------------------------------------------------
\* The client's opening. Each request waits for its answer in the next phase.

Send(kind, next) ==
    /\ up' = Append(up, Line(kind, None))
    /\ phase' = next
    /\ UNCHANGED <<opening, procs, down, garbage, owed, noise, got, told, calling>>

Discover == phase = "discover" /\ Send("discover", "discovering")
Initialize == phase = "initialize" /\ Send("initialize", "initializing")
Initialized ==
    /\ phase = "initialized"
    /\ Send(IF Bug = "no_notification" THEN "list" ELSE "initialized", "list")
List == phase = "list" /\ Send("list", "listing")

\* The client reads the answer to its opening request.
Opened ==
    /\ down # <<>>
    /\ \/ phase = "discovering" /\ Head(down).kind = "discovered" /\ phase' = "list"
       \/ phase = "discovering" /\ Head(down).kind = "refusal" /\ phase' = "initialize"
       \/ phase = "initializing" /\ Head(down).kind = "initialized" /\ phase' = "initialized"
       \/ phase = "listing" /\ Head(down).kind = "listed" /\ phase' = "open"
    /\ down' = Tail(down)
    /\ UNCHANGED <<opening, procs, up, garbage, owed, noise, got, told, calling>>

\* A server that ended on discovery is started again. One that ended later did not open.
Ended ==
    /\ phase \in {"discovering", "initializing", "listing"}
    /\ procs = 0 /\ down = <<>>
    /\ IF phase = "discovering"
       THEN /\ phase' = "initialize" /\ procs' = 1 /\ starts' = starts + 1
            /\ stage' = "fresh" /\ up' = <<>>
       ELSE /\ phase' = "failed" /\ UNCHANGED <<procs, starts, stage, up>>
    /\ UNCHANGED <<mode, disorder, down, garbage, owed, noise, got, told, calling>>

\* A server silent past the deadline of discovery keeps its process.
Silent ==
    /\ mode = "silent" /\ phase = "discovering" /\ up = <<>> /\ down = <<>> /\ procs = 1
    /\ phase' = "initialize"
    /\ UNCHANGED <<opening, procs, up, down, garbage, owed, noise, got, told, calling>>

------------------------------------------------------------------------------
\* The calls. A call holds the server from its write to its end.

Begin(c) ==
    /\ phase = "open" /\ result[c] = "none" /\ c \notin holders
    /\ holders = {} \/ Bug = "unlocked"
    /\ IF broken
       THEN /\ result' = [result EXCEPT ![c] = "failed"]
            /\ UNCHANGED <<holders, up>>
       ELSE /\ holders' = holders \union {c}
            /\ up' = Append(up, Line("call", c))
            /\ UNCHANGED result
    /\ UNCHANGED <<opening, phase, procs, down, garbage, owed, noise, got, told, lost, broken, cut,
                   asked, refused>>

\* A cancel or a deadline ends the write, before the line's first byte or inside the line.
CutOff(c) ==
    /\ phase = "open" /\ result[c] = "none" /\ holders = {} /\ ~broken
    /\ result' = [result EXCEPT ![c] = "failed"]
    /\ \E inside \in BOOLEAN :
        /\ up' = IF inside THEN Append(up, Line("part", c)) ELSE up
        /\ cut' = (cut \/ inside)
        /\ broken' = CASE Bug = "write_after_part" -> FALSE
                       [] Bug = "give_up_early" -> TRUE
                       [] OTHER -> inside
    /\ UNCHANGED <<opening, phase, procs, down, garbage, owed, noise, got, told, holders, lost, asked,
                   refused>>

\* A caller reads the next line: its answer ends the call, a request is refused, and any other line
\* is skipped.
Read(c) ==
    /\ c \in holders /\ down # <<>>
    /\ LET line == Head(down)
           mine == line.kind = "answer" /\ (line.call = c \/ Bug = "any_answer")
       IN /\ down' = Tail(down)
          /\ IF mine
             THEN /\ result' = [result EXCEPT ![c] = IF line.call = c THEN "own" ELSE "other"]
                  /\ holders' = holders \ {c}
             ELSE UNCHANGED <<result, holders>>
          /\ lost' = (lost \/ (~mine /\ line.kind = "answer" /\ result[line.call] = "none"))
          /\ asked' = asked + (IF line.kind = "ask" THEN 1 ELSE 0)
          /\ IF line.kind = "ask" /\ Bug # "no_refusal"
             THEN /\ up' = Append(up, Line("refuse", None)) /\ refused' = refused + 1
             ELSE /\ up' = IF mine /\ Bug = "notice_after_answer"
                           THEN Append(up, Line("cancel", c)) ELSE up
                  /\ UNCHANGED refused
    /\ UNCHANGED <<opening, phase, procs, garbage, owed, noise, got, told, broken, cut>>

\* The deadline of the call, which no line moves, a cancel, or the end of the server's output ends the
\* call. The client tells the server, which may still answer.
GiveUp(c) ==
    /\ c \in holders
    /\ Bug # "no_deadline" \/ (procs = 0 /\ down = <<>>)
    /\ Bug # "deadline_per_line" \/ down = <<>>
    /\ IF Bug = "resend" /\ got[c] = 1
       THEN /\ up' = Append(up, Line("call", c)) /\ UNCHANGED <<holders, result>>
       ELSE /\ holders' = holders \ {c}
            /\ result' = [result EXCEPT ![c] = "failed"]
            /\ up' = IF Bug = "no_notice" THEN up ELSE Append(up, Line("cancel", c))
    /\ UNCHANGED <<opening, phase, procs, down, garbage, owed, noise, got, told, lost, broken, cut,
                   asked, refused>>

\* Once every call ended, the client closes the server and then kills it if it stays.
Close ==
    /\ \/ phase = "open" /\ \A c \in Calls : result[c] # "none"
       \/ phase = "failed"
    /\ phase' = IF Bug = "leave_running" THEN "closed" ELSE "closing"
    /\ UNCHANGED <<opening, procs, up, down, garbage, owed, noise, got, told, calling>>
Reap ==
    /\ phase = "closing"
    /\ phase' = "closed" /\ procs' = 0
    /\ UNCHANGED <<opening, up, down, garbage, owed, noise, got, told, calling>>

------------------------------------------------------------------------------
\* The server.

\* The stages in which each message may arrive, and the stage after it.
Allowed(kind) ==
    CASE kind = "discover" -> {"fresh"}
      [] kind = "initialize" -> IF starts = 2 THEN {"fresh"} ELSE {"refused"}
      [] kind = "initialized" -> {"initialized"}
      [] OTHER -> {"open"}

ServerReads ==
    /\ procs = 1 /\ up # <<>>
    /\ LET line == Head(up)
       IN /\ IF line.kind = "part"
             THEN /\ Len(up) > 1 /\ garbage' = TRUE /\ up' = Tail(Tail(up))
                  /\ UNCHANGED <<stage, disorder, down, procs, owed, got, told>>
             ELSE /\ UNCHANGED garbage /\ up' = Tail(up)
                  /\ told' = IF line.kind = "cancel" THEN [told EXCEPT ![line.call] = @ + 1]
                             ELSE told
                  /\ disorder' = (disorder \/ stage \notin Allowed(line.kind))
                  /\ \/ line.kind = "discover" /\ mode = "modern"
                        /\ stage' = "open" /\ down' = Append(down, Line("discovered", None))
                        /\ UNCHANGED <<procs, owed, got>>
                     \/ line.kind = "discover" /\ mode = "refuses"
                        /\ stage' = "refused" /\ down' = Append(down, Line("refusal", None))
                        /\ UNCHANGED <<procs, owed, got>>
                     \/ line.kind = "discover" /\ mode = "silent"
                        /\ stage' = "refused" /\ UNCHANGED <<down, procs, owed, got>>
                     \/ line.kind = "discover" /\ mode = "exits"
                        /\ procs' = 0 /\ UNCHANGED <<stage, down, owed, got>>
                     \/ line.kind = "initialize"
                        /\ stage' = "initialized"
                        /\ down' = Append(down, Line("initialized", None))
                        /\ UNCHANGED <<procs, owed, got>>
                     \/ line.kind = "initialized"
                        /\ stage' = "open" /\ UNCHANGED <<down, procs, owed, got>>
                     \/ line.kind = "list"
                        /\ down' = Append(down, Line("listed", None))
                        /\ UNCHANGED <<stage, procs, owed, got>>
                     \/ line.kind = "call"
                        /\ got' = [got EXCEPT ![line.call] = @ + 1]
                        /\ owed' = owed \union {line.call}
                        /\ UNCHANGED <<stage, down, procs>>
                     \/ line.kind \in {"refuse", "cancel"}
                        /\ UNCHANGED <<stage, down, procs, owed, got>>
    /\ UNCHANGED <<mode, phase, starts, noise, calling>>

\* An answer to a call the server read, once or twice, at any later time.
Answers(c) ==
    /\ procs = 1 /\ c \in owed
    /\ \E twice \in BOOLEAN :
        down' = IF twice THEN down \o <<Line("answer", c), Line("answer", c)>>
                ELSE Append(down, Line("answer", c))
    /\ owed' = owed \ {c}
    /\ UNCHANGED <<opening, phase, procs, up, garbage, noise, got, told, calling>>

\* A line that answers nothing: noise, or a request of the server's own. The server may write noise
\* without end, whose lines past the count each wait for the pipe to be empty.
Writes ==
    /\ procs = 1 /\ stage = "open" /\ phase = "open"
    /\ noise < MaxNoise \/ down = <<>>
    /\ noise' = IF noise < MaxNoise THEN noise + 1 ELSE noise
    /\ \E kind \in IF noise < MaxNoise THEN {"noise", "ask"} ELSE {"noise"} : down' = Append(down, Line(kind, None))
    /\ UNCHANGED <<opening, phase, procs, up, garbage, owed, got, told, calling>>

Exits ==
    /\ procs = 1 /\ phase \notin {"discover", "discovering", "initialize"}
    /\ procs' = 0
    /\ UNCHANGED <<opening, phase, up, down, garbage, owed, noise, got, told, calling>>

------------------------------------------------------------------------------
Client ==
    \/ Discover \/ Initialize \/ Initialized \/ List \/ Opened \/ Ended \/ Silent
    \/ \E c \in Calls : Begin(c) \/ Read(c) \/ GiveUp(c)
    \/ Close \/ Reap
Server == ServerReads \/ (\E c \in Calls : Answers(c)) \/ Writes \/ Exits
Next == Client \/ Server \/ \E c \in Calls : CutOff(c)

\* The client takes each step it can, and its deadlines pass. The server reads its opening, and owes
\* nothing after it.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Discover \/ Initialize \/ Initialized \/ List \/ Opened \/ Ended \/ Silent)
    /\ \A c \in Calls : WF_vars(Begin(c)) /\ WF_vars(GiveUp(c))
    /\ WF_vars(Close) /\ WF_vars(Reap)
    /\ WF_vars(ServerReads /\ phase # "open")

------------------------------------------------------------------------------
TypeOK ==
    /\ mode \in Modes
    /\ procs \in 0..1 /\ starts \in 1..2
    /\ stage \in {"fresh", "refused", "initialized", "open"}
    /\ phase \in {"discover", "discovering", "initialize", "initializing", "initialized", "list",
                  "listing", "open", "failed", "closing", "closed"}
    /\ holders \subseteq Calls /\ owed \subseteq Calls
    /\ \A c \in Calls : result[c] \in {"none", "own", "other", "failed"}

\* M1.
OwnAnswer == \A c \in Calls : result[c] # "other"
\* M2.
AtMostOnce == \A c \in Calls : got[c] <= 1
\* M3.
WholeLines == ~garbage
\* M4.
InOrder == ~disorder
\* M5.
CallsEnd == <>(phase = "closed")
\* M6.
Usable == ~lost /\ (broken => cut)
\* M7.
Refused == refused = asked
\* M8.
NoneLeft == phase = "closed" => procs = 0
\* M9.
Withdrawn ==
    LET Sent(kind, c) == Cardinality({i \in DOMAIN up : up[i] = Line(kind, c)})
    IN \A c \in Calls :
        told[c] + Sent("cancel", c) =
            IF result[c] = "failed" /\ got[c] + Sent("call", c) > 0 THEN 1 ELSE 0

\* Reachable states that the laws would hide if they never came up.
WitnessLate == ~(\E c, d \in Calls : result[c] = "failed" /\ got[c] = 1 /\ result[d] = "own")
WitnessSecondStart == ~(starts = 2 /\ \E c \in Calls : result[c] = "own")
WitnessBroken == ~(broken /\ \A c \in Calls : result[c] # "none")
====
