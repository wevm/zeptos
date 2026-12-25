------------------------------- MODULE Stream -------------------------------
(***************************************************************************)
(* One stream that follows one scope through the store server, from the    *)
(* request to its end, beside a writer, an app that revokes the caller,    *)
(* and a server that stops.                                                *)
(*                                                                         *)
(* The stream asks `authorize`, joins the listeners, and asks again if     *)
(* the app closed anyone meanwhile. Then it repeats: forget the news, read *)
(* the scope, check whether it must end, send, and wait. A step of the     *)
(* writer or the app falls between any two of these. A writer that appends *)
(* past this server brings no news, so a wait also ends after a second.    *)
(*                                                                         *)
(* Bug selects one planted defect, and check.tsv names the law that must   *)
(* catch it.                                                               *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Rows,    \* rows that land
    Closes,  \* times the app closes a caller, this one or another
    Outside, \* the writer may append past this server
    Bug

Bugs == {"none", "ask_once", "check_first", "late_forget", "skip_unread", "no_poll", "deaf_wait"}
ASSUME Rows \in Nat /\ Closes \in Nat /\ Outside \in BOOLEAN /\ Bug \in Bugs

VARIABLES
    scope,   \* rows in the scope
    granted, \* the app admits the caller
    closes,  \* how often the app closed a caller
    cutoff,  \* the rows that stood when the app closed this caller, Rows + 1 before
    phase,   \* "asking", "joining", "checking", "open", "reading", "ready", "waiting", "over"
    seen,    \* `closes` before the stream asked
    ended,   \* the app closed this stream, or the server stops
    news,    \* a row landed since the stream looked
    next,    \* rows the stream took
    batch,   \* the end of the rows it read and has not sent
    got,     \* rows the caller received, in order
    stops    \* the server stops
vars == <<scope, granted, closes, cutoff, phase, seen, ended, news, next, batch, got, stops>>

Init == /\ scope = 0 /\ granted = TRUE /\ closes = 0 /\ cutoff = Rows + 1 /\ phase = "asking"
        /\ seen = 0 /\ ended = FALSE /\ news = FALSE /\ next = 0 /\ batch = 0 /\ got = <<>>
        /\ stops = FALSE

Joined == phase \in {"checking", "open", "reading", "ready", "waiting"}

\* A row lands. The server tells the listeners of the scope if the append passed through it.
Append1(told) ==
    /\ scope < Rows /\ scope' = scope + 1 /\ news' = (news \/ (told /\ Joined))
    /\ UNCHANGED <<granted, closes, cutoff, phase, seen, ended, next, batch, got, stops>>

\* The app removes the grant, and only then closes the caller's streams. `close` counts every
\* call, also one for another caller.
Revoke ==
    /\ granted /\ granted' = FALSE
    /\ UNCHANGED <<scope, closes, cutoff, phase, seen, ended, news, next, batch, got, stops>>
CloseCaller ==
    /\ ~granted /\ closes < Closes /\ closes' = closes + 1
    /\ cutoff' = IF cutoff > Rows THEN scope ELSE cutoff
    /\ ended' = (ended \/ Joined)
    /\ UNCHANGED <<scope, granted, phase, seen, news, next, batch, got, stops>>
CloseOther ==
    /\ closes < Closes /\ closes' = closes + 1
    /\ UNCHANGED <<scope, granted, cutoff, phase, seen, ended, news, next, batch, got, stops>>
Stop ==
    /\ ~stops /\ stops' = TRUE
    /\ UNCHANGED <<scope, granted, closes, cutoff, phase, seen, ended, news, next, batch, got>>

Go(p) == phase' = p
Ask ==
    /\ phase = "asking" /\ seen' = closes /\ Go(IF granted THEN "joining" ELSE "over")
    /\ UNCHANGED <<scope, granted, closes, cutoff, ended, news, next, batch, got, stops>>
Join ==
    /\ phase = "joining" /\ Go("checking")
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, news, next, batch, got, stops>>
\* A close before the stream joined did not find it. Planted ask_once opens it all the same.
Check ==
    /\ phase = "checking"
    /\ Go(IF closes = seen \/ granted \/ Bug = "ask_once" THEN "open" ELSE "over")
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, news, next, batch, got, stops>>

Over == ended \/ stops
\* The stream forgets its news before it reads, so a row that lands after the read is news.
\* Planted late_forget forgets it when it waits.
Fresh ==
    /\ phase = "open" /\ Go(IF Over THEN "over" ELSE "reading")
    /\ news' = IF Bug = "late_forget" THEN news ELSE FALSE
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, next, batch, got, stops>>
Read ==
    /\ phase = "reading" /\ batch' = scope /\ Go("ready")
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, news, next, got, stops>>
\* The stream sends what it read, unless it ended since. Planted check_first trusts the check
\* before the read. Planted skip_unread moves on to the end of the scope.
Send ==
    /\ phase = "ready"
    /\ IF Over /\ Bug # "check_first" THEN Go("over") /\ UNCHANGED <<next, got>>
       ELSE IF batch = next THEN Go("waiting") /\ UNCHANGED <<next, got>>
       ELSE /\ got' = got \o [i \in 1..(batch - next) |-> next + i]
            /\ next' = (IF Bug = "skip_unread" THEN scope ELSE batch) /\ Go("open")
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, news, batch, stops>>
\* A wait ends with news, with the stream, or after a second. Planted no_poll waits for news only,
\* and deaf_wait does not hear the end.
Wait ==
    /\ phase = "waiting"
    /\ \/ news \/ (Over /\ Bug # "deaf_wait")
       \/ scope > next /\ Bug \notin {"no_poll", "late_forget"}
    /\ Go("open") /\ news' = (IF Bug = "late_forget" THEN FALSE ELSE news)
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, next, batch, got, stops>>
\* Planted late_forget: the news that came between the read and the wait is lost.
Forget ==
    /\ Bug = "late_forget" /\ phase = "ready" /\ batch = next /\ ~Over /\ Go("waiting")
    /\ news' = FALSE
    /\ UNCHANGED <<scope, granted, closes, cutoff, seen, ended, next, batch, got, stops>>

Stream == Ask \/ Join \/ Check \/ Fresh \/ Read \/ Send \/ Wait \/ Forget
Next == Append1(TRUE) \/ (Outside /\ Append1(FALSE)) \/ Revoke \/ CloseCaller \/ CloseOther
        \/ Stop \/ Stream
Spec == Init /\ [][Next]_vars /\ WF_vars(Stream)

-----------------------------------------------------------------------------
TypeOK == /\ scope \in 0..Rows /\ next \in 0..Rows /\ batch \in 0..Rows /\ closes \in 0..Closes
          /\ phase \in {"asking", "joining", "checking", "open", "reading", "ready", "waiting",
                        "over"}

\* B6.
RowsInOrder == \A i \in 1..Len(got) : got[i] = i
\* B7.
NoRowAfterClose == \A i \in 1..Len(got) : got[i] <= cutoff
\* B8.
RowsArrive == \A r \in 1..Rows : (scope >= r) ~> (Len(got) >= r \/ phase = "over")
\* B9.
StreamsEnd == (stops \/ cutoff <= Rows) ~> (phase = "over")

\* Witness: a stream joined after the app closed its caller, and the check found it.
WitnessLateJoin == ~(phase = "over" /\ seen # closes /\ cutoff <= Rows /\ ~ended /\ ~stops)
=============================================================================
