------------------------------- MODULE Hooks -------------------------------
(***************************************************************************)
(* The hooks of one session: where src/engine.zig asks the host's hooks,   *)
(* what each answer does to the turn, and what a restart asks again.       *)
(* Laws K1 to K12 of the chapter are the invariants and properties at the  *)
(* end.                                                                    *)
(*                                                                         *)
(* An initial state picks the events the host has hooks for, the           *)
(* permission mode and whether calls overlap. Every call is one that asks  *)
(* for a permit in ask mode. The world answers each hook in every way its  *)
(* event accepts, and a hook that dies, times out or writes no JSON        *)
(* answers "fail". It also answers permits, runs calls, cancels, and       *)
(* crashes the process. It also sends prompts during a turn, which join it *)
(* at the next model call.                                                 *)
(*                                                                         *)
(* The journal (specs/006-journal) stores a record before its effect goes  *)
(* out, so here a record and its effect are one step. A crash therefore    *)
(* keeps the prompt once its call went out, each reply, the intent of each *)
(* call that ran, its result, and the denials of the calls before it. It   *)
(* keeps nothing a hook said about a call that no intent names yet.        *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Sets,        \* the sets of events the host may hook
    Modes,       \* permission modes: TRUE asks for permits, FALSE is bypass
    Overlaps,    \* whether the calls of a reply run side by side
    Pre, Post,   \* the PreToolUse and PostToolUse answers the world gives
    Turns,       \* prompts sent
    Rounds,      \* replies with calls in the session
    N,           \* calls in one reply
    Blocks,      \* stops the world blocks in one turn
    Cap,         \* the engine's cap on blocked stops
    Crashes,
    Steers,      \* prompts sent during a turn, in the session
    Bug

Bugs == {"none", "session_every_turn", "blocked_prompt_sent", "allow_skips_permit",
         "verdict_asked_again", "denial_reason_lost", "post_after_error", "stop_uncapped",
         "failed_hook_denies", "cancel_waits_for_hook", "cancel_loses_texts", "lost_stop_answer",
         "session_context_again", "blocked_steer_sent", "steer_unasked"}
Events == {"session", "prompt", "pre", "post", "stop"}
PreAnswers  == {"none", "fail", "context", "input", "allow", "ask", "deny"}
PostAnswers == {"none", "fail", "context", "output", "block"}

ASSUME /\ Sets \subseteq SUBSET Events /\ Modes \subseteq BOOLEAN /\ Overlaps \subseteq BOOLEAN
       /\ Pre \subseteq PreAnswers /\ Post \subseteq PostAnswers /\ Bug \in Bugs
       /\ {Turns, Rounds, N, Blocks, Cap, Crashes, Steers} \subseteq Nat /\ N >= 1

Calls == 1..N

VARIABLES
    on, ask, par,  \* the session's settings
    ph,            \* what the turn waits for: "idle" for a prompt, "session", "prompt" and "stop"
                   \* for those hooks, "call" for a reply, "tools" for its calls, "steer" for
                   \* the UserPromptSubmit hooks of a prompt sent during the turn, and "resume"
                   \* for the SessionStart hooks before those
    turn, rounds,  \* prompts sent, and replies with calls so far
    started,       \* this process has its SessionStart answer
    said,          \* the SessionStart answer added a context that no prompt holds yet
    st,            \* each call: "none" for no such call, "waiting", "pre" and "post" for those
                   \* hooks, "permit", "ready" for allowed but held back, "run", "stored" for a
                   \* resumed log's result that waits for its hooks, "done"
    out,           \* each call's result: "ok", "output" for a PostToolUse hook's, "error", "deny"
                   \* and "refuse" for a hook's and the user's denial, "cut" for a cancel,
                   \* "unknown" for a crash
    lead, tail,    \* each call's PreToolUse text, and its PostToolUse text
    blocks,        \* blocked stops in this turn
    hist,          \* the texts the model reads, in order
    crashes,
    unread,        \* prompts sent during the turn that no model call took, the one asked about first
    held,          \* the answers for those that passed and wait for the rest
    owed,          \* prompts asked about since the last model call, which a restart asks about again
    sent,          \* prompts sent during turns so far
    closed,        \* a hold ended the turn, or asked its Stop hooks, so it takes no more
    \* History variables, which only the laws read.
    sessions,      \* SessionStart answers in this process
    pass,          \* the UserPromptSubmit answer of this turn
    refused,       \* a prompt a hook blocked
    verdict,       \* each call's PreToolUse answer, or "" for none
    permit,        \* each call's permit answer, or "" for none
    again,         \* a hook or permit was asked about a call whose verdict the log holds
    cancelled,     \* a cancel came since the last prompt
    unasked        \* a prompt sent during a turn reached a model unasked or blocked

setup == <<on, ask, par>>
perCall == <<st, out, lead, tail>>
ghosts == <<sessions, pass, refused, verdict, permit, again>>
steers == <<unread, held, owed, sent, closed, unasked>>
vars == <<setup, steers, ph, turn, rounds, started, said, perCall, blocks, hist, crashes, ghosts, cancelled>>

All(x) == [i \in Calls |-> x]
NoCalls == /\ st' = All("none") /\ out' = All("") /\ lead' = All("") /\ tail' = All("")
           /\ verdict' = All("") /\ permit' = All("")

Init == /\ on \in Sets /\ ask \in Modes /\ par \in Overlaps
        /\ ph = "idle" /\ turn = 0 /\ rounds = 0 /\ started = FALSE /\ said = FALSE
        /\ st = All("none") /\ out = All("") /\ lead = All("") /\ tail = All("")
        /\ blocks = 0 /\ hist = <<>> /\ crashes = 0
        /\ sessions = 0 /\ pass = "" /\ refused = FALSE /\ verdict = All("") /\ permit = All("")
        /\ again = FALSE /\ cancelled = FALSE
        /\ unread = 0 /\ held = <<>> /\ owed = 0 /\ sent = 0 /\ closed = FALSE /\ unasked = FALSE

----------------------------------------------------------------------------
\* The hooks before the first call.

\* What the turn waits for once SessionStart needs no answer.
AfterSession == IF "prompt" \in on THEN "prompt" ELSE "call"

Has(t, x) == \E i \in DOMAIN t : t[i] = x

\* The prompt joins history with the contexts that hooks added. SessionStart says the same in each
\* process, and history takes it once. Planted session_context_again adds it from each process.
Begin(session, context) ==
    hist' = hist \o <<"prompt">>
                 \o (IF session /\ (~Has(hist, "session") \/ Bug = "session_context_again")
                     THEN <<"session">> ELSE <<>>)
                 \o (IF context THEN <<"context">> ELSE <<>>)

\* Planted session_every_turn asks SessionStart before every prompt.
Asks == "session" \in on /\ (~started \/ Bug = "session_every_turn")
Enter == /\ ph' = IF Asks THEN "session" ELSE AfterSession
         /\ IF ph' = "call" THEN Begin(said, FALSE) /\ said' = FALSE ELSE UNCHANGED <<hist, said>>
         /\ started' = (started \/ "session" \notin on)

Prompt == /\ ph = "idle" /\ turn < Turns
          /\ turn' = turn + 1 /\ blocks' = 0 /\ pass' = "" /\ refused' = FALSE
          /\ cancelled' = FALSE /\ closed' = FALSE
          /\ Enter
          /\ UNCHANGED <<unread, held, owed, sent, unasked>>
          /\ UNCHANGED <<setup, rounds, perCall, crashes, sessions, verdict, permit, again>>

\* K7: a failed hook answers as a hook with nothing to say.
Session(a) ==
    /\ ph = "session" /\ a \in {"none", "fail", "context"}
    /\ started' = TRUE /\ sessions' = sessions + 1 /\ ph' = AfterSession
    /\ IF ph' = "call" THEN Begin(a = "context", FALSE) /\ said' = FALSE
       ELSE said' = (a = "context") /\ UNCHANGED hist
    /\ UNCHANGED <<setup, turn, rounds, perCall, blocks, crashes, pass, refused, verdict, permit,
                   again, cancelled, steers>>

\* A block fails the turn, and the prompt joins no history. Planted blocked_prompt_sent sends it.
Submit(a) ==
    /\ ph = "prompt" /\ a \in {"none", "fail", "context", "block"}
    /\ pass' = a
    /\ IF a = "block" /\ Bug # "blocked_prompt_sent"
       THEN ph' = "idle" /\ unread' = 0 /\ UNCHANGED <<hist, said>>
       ELSE ph' = "call" /\ Begin(said, a = "context") /\ said' = FALSE /\ UNCHANGED unread
    /\ refused' = (a = "block")
    /\ UNCHANGED <<setup, turn, rounds, started, perCall, blocks, crashes, sessions, verdict,
                   permit, again, cancelled, held, owed, sent, closed, unasked>>

----------------------------------------------------------------------------
\* The hooks around a call.

\* What an admitted call waits for first.
First == IF "pre" \in on THEN "pre" ELSE IF ask THEN "permit" ELSE "ready"

\* Calls that may start, given each call's phase: with overlap all of them, else the next one once
\* the one before it is done.
Admit(s) == [i \in Calls |->
    IF s[i] = "waiting" /\ (par \/ \A j \in 1..(i - 1) : s[j] = "done") THEN First ELSE s[i]]
\* An allowed call runs once every call before it has its verdict, since intents land in call order.
Pump(s) == [i \in Calls |->
    IF s[i] = "ready" /\ \A j \in 1..(i - 1) : s[j] \notin {"waiting", "pre", "permit"}
    THEN "run" ELSE s[i]]

\* A resumed turn takes its log's results one at a time, so each waits for the hooks of the one
\* before it.
Take(s) == [i \in Calls |->
    IF s[i] = "stored" /\ \A j \in 1..(i - 1) : s[j] \notin {"stored", "post"} THEN "post" ELSE s[i]]

\* A result as the model reads it, and the hook texts of the round, in call order.
Seq1(x) == IF x = "" THEN <<>> ELSE <<x>>
RECURSIVE Outs(_, _), Texts(_, _, _)
Outs(o, i) == IF i > N THEN <<>> ELSE Seq1(o[i]) \o Outs(o, i + 1)
Texts(l, t, i) == IF i > N THEN <<>> ELSE Seq1(l[i]) \o Seq1(t[i]) \o Texts(l, t, i + 1)
Round(o, l, t) == hist \o Outs(o, 1) \o Texts(l, t, 1)

\* The prompts sent during the turn, with their hooks' answers h, as the model reads them.
RECURSIVE Joined(_)
Joined(h) == IF h = <<>> THEN <<>>
             ELSE <<"steer">> \o (IF h[1] = "context" THEN <<"context">> ELSE <<>>) \o Joined(Tail(h))

\* What the turn waits for before a call takes the prompts sent during it. Planted steer_unasked
\* asks no hook about them.
AsksSteers == "prompt" \in on /\ Bug # "steer_unasked"
Asking(fresh) == IF fresh THEN "steer" ELSE "resume"

\* The phases become s and the results o. Once every call is done the next model call goes out with
\* the n prompts sent during the round, whose hooks answer first. Fresh is whether
\* this process has its SessionStart answer.
MoveOn(s, o, l, t, v, p, n, fresh) ==
    LET next == Take(Pump(Admit(s))) IN
    IF (\A i \in Calls : s[i] \in {"none", "done"}) /\ (n = 0 \/ ~AsksSteers)
    THEN /\ ph' = "call" /\ hist' = Round(o, l, t) \o Joined([i \in 1..n |-> "none"]) /\ NoCalls
         /\ unread' = 0 /\ unasked' = (unasked \/ (n > 0 /\ "prompt" \in on))
    ELSE /\ st' = next /\ out' = o /\ lead' = l /\ tail' = t /\ verdict' = v /\ permit' = p
         /\ ph' = IF \A i \in Calls : s[i] \in {"none", "done"} THEN Asking(fresh) ELSE "tools"
         /\ unread' = n /\ UNCHANGED <<hist, unasked>>
Move(s, o, l, t, v, p) ==
    MoveOn(s, o, l, t, v, p, unread, started) /\ UNCHANGED <<held, owed, sent, closed>>

\* A turn with nothing left to do ends, unless Stop hooks answer first.
End == IF "stop" \in on THEN "stop" ELSE "idle"

\* A reply with n calls. One without holds: a prompt sent during the turn keeps it going, once its
\* hooks let it pass, and a turn without one ends.
Reply(n) ==
    /\ ph = "call" /\ n <= N /\ (n > 0 => rounds < Rounds)
    /\ IF n = 0
       THEN /\ IF unread > 0 /\ ~AsksSteers
               THEN /\ ph' = "call" /\ unread' = 0 /\ unasked' = (unasked \/ "prompt" \in on)
                    /\ hist' = Append(hist, "text") \o Joined([i \in 1..unread |-> "none"])
               ELSE /\ ph' = IF unread > 0 THEN Asking(started) ELSE End
                    /\ hist' = Append(hist, "text") /\ UNCHANGED <<unread, unasked>>
            /\ closed' = (closed \/ unread = 0)
            /\ UNCHANGED <<perCall, rounds, verdict, permit>>
       ELSE /\ ph' = "tools" /\ rounds' = rounds + 1 /\ out' = All("") /\ lead' = All("")
            /\ tail' = All("") /\ verdict' = All("") /\ permit' = All("") /\ UNCHANGED hist
            /\ st' = Pump(Admit([i \in Calls |-> IF i <= n THEN "waiting" ELSE "none"]))
            /\ UNCHANGED <<unread, unasked, closed>>
    /\ UNCHANGED <<setup, turn, started, said, blocks, crashes, sessions, pass, refused, again,
                   cancelled, held, owed, sent>>

\* The strictest answer of the hooks decides in the permit's place. A call left to the permit asks
\* for one only in ask mode, and a hook that asks in bypass mode denies, since nobody can answer.
\* Planted allow_skips_permit runs a call its hook asked about, and failed_hook_denies denies on a
\* failure.
PreHook(i, a) ==
    /\ ph = "tools" /\ st[i] = "pre" /\ a \in Pre
    /\ LET denies == \/ a = "deny" \/ (a = "ask" /\ ~ask /\ Bug # "allow_skips_permit")
                     \/ a = "fail" /\ Bug = "failed_hook_denies"
           asks == ask /\ a # "allow" /\ ~(a = "ask" /\ Bug = "allow_skips_permit")
           s == IF denies THEN "done" ELSE IF asks THEN "permit" ELSE "ready"
       IN Move([st EXCEPT ![i] = s],
               [out EXCEPT ![i] = IF denies THEN "deny" ELSE ""],
               [lead EXCEPT ![i] = IF a = "context" THEN "lead" ELSE ""], tail,
               [verdict EXCEPT ![i] = a], permit)
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, cancelled>>

Permit(i, yes) ==
    /\ ph = "tools" /\ st[i] = "permit"
    /\ Move([st EXCEPT ![i] = IF yes THEN "ready" ELSE "done"],
            [out EXCEPT ![i] = IF yes THEN "" ELSE "refuse"], lead, tail, verdict,
            [permit EXCEPT ![i] = IF yes THEN "yes" ELSE "no"])
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, cancelled>>

\* A call ran. Planted post_after_error asks PostToolUse about a call that failed.
Ran(i, ok) ==
    /\ ph = "tools" /\ st[i] = "run"
    /\ LET asks == "post" \in on /\ (ok \/ Bug = "post_after_error") IN
       Move([st EXCEPT ![i] = IF asks THEN "post" ELSE "done"],
            [out EXCEPT ![i] = IF ok THEN "ok" ELSE "error"], lead, tail, verdict, permit)
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, cancelled>>

\* A block leaves the result and adds its reason beside it.
PostHook(i, a) ==
    /\ ph = "tools" /\ st[i] = "post" /\ a \in Post
    /\ Move([st EXCEPT ![i] = "done"],
            [out EXCEPT ![i] = IF a = "output" THEN "output" ELSE @], lead,
            [tail EXCEPT ![i] = IF a = "context" THEN "tail" ELSE IF a = "block" THEN "again" ELSE ""],
            verdict, permit)
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, cancelled>>

----------------------------------------------------------------------------
\* The hooks at the turn's end. The block past the cap completes the turn. Planted stop_uncapped
\* has no cap, and lost_stop_answer drops the answer.
Stop(a) ==
    /\ ph = "stop" /\ a \in {"none", "fail", "block"} /\ (a = "block" => blocks < Blocks)
    /\ Bug # "lost_stop_answer"
    /\ IF a = "block" /\ (blocks < Cap \/ Bug = "stop_uncapped")
       THEN ph' = "call" /\ blocks' = blocks + 1 /\ hist' = Append(hist, "feedback")
       ELSE ph' = "idle" /\ UNCHANGED <<blocks, hist>>
    /\ owed' = 0
    /\ UNCHANGED <<setup, turn, rounds, started, said, perCall, crashes, sessions, pass, refused,
                   verdict, permit, again, cancelled, unread, held, sent, closed, unasked>>

----------------------------------------------------------------------------
\* Prompts sent during a turn.

\* A running turn takes one until a hold ends it.
InRound == \E i \in Calls : st[i] # "none"
Steer == /\ ph # "idle" /\ ~closed /\ sent < Steers
         /\ sent' = sent + 1 /\ unread' = unread + 1
         /\ UNCHANGED <<setup, ph, turn, rounds, started, said, perCall, blocks, hist, crashes,
                        ghosts, cancelled, held, owed, closed, unasked>>

\* A process that resumed the turn asks SessionStart first.
Resume(a) == /\ ph = "resume" /\ a \in {"none", "fail", "context"}
             /\ ph' = "steer" /\ started' = TRUE /\ said' = (a = "context")
             /\ sessions' = sessions + 1
             /\ UNCHANGED <<setup, turn, rounds, perCall, blocks, hist, crashes, pass, refused,
                            verdict, permit, again, cancelled, steers>>

\* The hooks answer for each prompt in turn, also for one sent during the wait. A blocked one goes
\* nowhere. Planted blocked_steer_sent sends it. After the last answer the next model call takes
\* those that passed. A hold that has none left holds again and ends the turn.
SteerHook(a) ==
    /\ ph = "steer" /\ a \in {"none", "fail", "context", "block"}
    /\ LET h == IF a = "block" /\ Bug # "blocked_steer_sent" THEN held ELSE Append(held, a) IN
       IF unread > 1 THEN held' = h /\ UNCHANGED <<ph, hist, perCall, verdict, permit, closed, unasked>>
       ELSE /\ held' = <<>> /\ unasked' = (unasked \/ Has(h, "block"))
            /\ IF InRound
               THEN ph' = "call" /\ hist' = Round(out, lead, tail) \o Joined(h) /\ NoCalls
                    /\ UNCHANGED closed
               ELSE /\ ph' = IF h = <<>> THEN End ELSE "call"
                    /\ closed' = (h = <<>>) /\ hist' = hist \o Joined(h)
                    /\ UNCHANGED <<perCall, verdict, permit>>
    /\ unread' = unread - 1 /\ owed' = IF ph' = "steer" \/ ph' = "stop" THEN owed + 1 ELSE 0
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, cancelled, sent>>

----------------------------------------------------------------------------
\* Cancel and crash.

\* A cancel ends the turn whatever it waits for. A call that ran keeps its result, and one still open
\* reads as interrupted. The hook texts of a call that has its result stay behind the results, and
\* those of a call still open go with it. Planted cancel_waits_for_hook waits for the answer, and
\* cancel_loses_texts drops every text of the round.
Open(i) == st[i] \notin {"none", "done", "stored", "post"}
Kept(i) == ~Open(i) /\ Bug # "cancel_loses_texts"
Cancel ==
    /\ ph # "idle" /\ ~cancelled /\ cancelled' = TRUE
    /\ IF Bug = "cancel_waits_for_hook" /\ ph \in {"session", "prompt", "stop"}
       THEN UNCHANGED <<ph, hist, perCall, verdict, permit, unread, held, owed>>
       ELSE /\ ph' = "idle" /\ unread' = 0 /\ held' = <<>> /\ owed' = 0
            /\ IF InRound
               THEN /\ hist' = Round([i \in Calls |-> IF Open(i) THEN "cut" ELSE out[i]],
                        [i \in Calls |-> IF Kept(i) THEN lead[i] ELSE ""],
                        [i \in Calls |-> IF Kept(i) THEN tail[i] ELSE ""])
                    /\ NoCalls
               ELSE UNCHANGED <<hist, perCall, verdict, permit>>
    /\ UNCHANGED <<setup, turn, rounds, started, said, blocks, crashes, sessions, pass, refused,
                   again, sent, closed, unasked>>

\* The log holds the intent of a call that ran.
Intent(i) == st[i] \in {"run", "post"} \/ out[i] \in {"ok", "output", "error", "unknown"}
\* The log answers for call i: it ran, or a later call's intent shows that it was denied.
Known(i) == Intent(i) \/ (st[i] = "done" /\ \E j \in (i + 1)..N : Intent(j))
\* A call that the log answers for keeps its verdict, and its intent holds the context that its
\* PreToolUse hook added. One that ran without a result reads as
\* unknown, and one with a result meets PostToolUse again, whose answer no log holds. The next
\* call's intent holds a denial with its reason and its context. Every other call asks again.
\* Planted denial_reason_lost keeps the denial alone.
Restart(i) == CASE st[i] = "none" -> "none"
                [] st[i] = "run" -> "done"
                [] Intent(i) /\ out[i] = "ok" /\ "post" \in on -> "stored"
                [] Intent(i) /\ out[i] = "output" -> "stored"
                [] Known(i) -> "done"
                [] OTHER -> "waiting"
Result(i) == CASE st[i] = "run" -> "unknown"
               [] out[i] = "output" -> "ok"
               [] Intent(i) -> out[i]
               [] Known(i) -> IF Bug = "denial_reason_lost" THEN "refuse" ELSE out[i]
               [] OTHER -> ""

\* The process dies, and a new one resumes the session. A turn whose first call never went out
\* starts over with its hooks. The log holds each prompt sent during the turn that no intent took, so
\* its hooks answer again. Planted verdict_asked_again asks about every call again.
Crash ==
    /\ crashes < Crashes /\ crashes' = crashes + 1
    /\ started' = ("session" \notin on) /\ said' = FALSE /\ sessions' = 0 /\ cancelled' = FALSE
    /\ held' = <<>> /\ owed' = 0 /\ closed' = (closed /\ owed = 0)
    /\ IF ph \in {"session", "prompt"}
       THEN /\ UNCHANGED <<unread, unasked>>
            /\ ph' = IF "session" \in on THEN "session" ELSE "prompt"
            /\ pass' = "" /\ UNCHANGED <<hist, perCall, verdict, permit, again>>
       ELSE /\ UNCHANGED pass
            /\ IF InRound
               THEN LET s == [i \in Calls |-> IF Bug = "verdict_asked_again" /\ st[i] = "done"
                                              THEN "waiting" ELSE Restart(i)]
                    IN /\ MoveOn(s, [i \in Calls |-> Result(i)],
                               [i \in Calls |-> IF Known(i) THEN lead[i] ELSE ""], All(""),
                               [i \in Calls |-> IF Known(i) THEN verdict[i] ELSE ""],
                               [i \in Calls |-> IF Known(i) THEN permit[i] ELSE ""],
                               unread + owed, started')
                       /\ again' = (again \/ \E i \in Calls : Known(i) /\ s[i] = "waiting")
               ELSE /\ ph' = IF ph \in {"steer", "resume"} \/ owed > 0 THEN Asking(started')
                              ELSE ph
                    /\ unread' = unread + owed
                    /\ UNCHANGED <<hist, perCall, verdict, permit, again, unasked>>
    /\ UNCHANGED <<setup, turn, rounds, blocks, refused, sent>>

Done == ph = "idle" /\ turn = Turns /\ UNCHANGED vars

Answers == \/ \E a \in {"none", "fail", "context"} : Session(a)
           \/ \E a \in {"none", "fail", "context", "block"} : Submit(a)
           \/ \E n \in 0..N : Reply(n)
           \/ \E i \in Calls : \/ \E a \in Pre : PreHook(i, a)
                               \/ \E yes \in BOOLEAN : Permit(i, yes)
                               \/ \E ok \in BOOLEAN : Ran(i, ok)
                               \/ \E a \in Post : PostHook(i, a)
           \/ \E a \in {"none", "fail", "block"} : Stop(a)
           \/ \E a \in {"none", "fail", "context"} : Resume(a)
           \/ \E a \in {"none", "fail", "context", "block"} : SteerHook(a)

Next == Prompt \/ Steer \/ Answers \/ Cancel \/ Crash \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Answers)

----------------------------------------------------------------------------
TypeOK == /\ on \subseteq Events /\ ask \in BOOLEAN /\ par \in BOOLEAN
          /\ ph \in {"idle", "session", "prompt", "call", "tools", "stop", "steer", "resume"}
          /\ unread \in 0..Steers /\ sent \in 0..Steers /\ closed \in BOOLEAN
          /\ Len(held) <= owed /\ owed + unread <= sent /\ (held # <<>> => ph \in {"steer", "resume"})
          /\ (ph \in {"steer", "resume"} => unread > 0) /\ (ph = "idle" => unread = 0)
          /\ st \in [Calls -> {"none", "waiting", "pre", "permit", "ready", "run", "stored", "post", "done"}]
          /\ (ph = "tools" => InRound) /\ (InRound => ph \in {"tools", "steer", "resume"})

\* K1. SessionStart answers at most once in a process, before the first new prompt goes on.
SessionOnce == sessions <= 1 /\ (ph \in {"prompt", "steer"} => started)
\* K2. UserPromptSubmit answers for a prompt before a model reads it, also for one sent during a turn,
\* and a blocked one reaches none.
PromptPasses == /\ ph \in {"call", "tools", "stop"} /\ "prompt" \in on => pass \notin {"", "block"}
                /\ ~unasked
\* K3. A call runs only when its hooks allowed it, or left it to a permit that allowed it or that
\* the mode does not ask for.
HookDecides ==
    \A i \in Calls : st[i] \in {"run", "post"} =>
        /\ "pre" \in on => verdict[i] \notin {"", "deny"}
        /\ verdict[i] = "ask" => permit[i] = "yes"
        /\ ask /\ verdict[i] # "allow" => permit[i] = "yes"
\* K4. No hook and no permit is asked again about a call whose verdict the log holds.
AskedOnce == ~again
\* K5. PostToolUse hooks run only on an ok result.
PostAfterOk == \A i \in Calls : st[i] = "post" => out[i] = "ok"
\* K6. Stop hooks keep a turn going at most Cap times.
StopsCapped == blocks <= Cap
\* K7. A failed hook denies nothing and adds nothing.
FailedIsSilent == \A i \in Calls : verdict[i] = "fail" => out[i] # "deny" /\ lead[i] = ""
\* K8. A cancel ends the turn, whichever hook it waits for.
CancelEnds == cancelled => ph = "idle"
\* K9. Every turn ends, when the host answers every hook, permit and call.
TurnEnds == (ph # "idle") ~> (ph = "idle")

\* K10. The model reads a SessionStart text once, however many processes add it.
SessionReadOnce ==
    \A i, j \in DOMAIN hist : hist[i] = "session" /\ hist[j] = "session" => i = j
\* K11. A denial that the log shows keeps its result and the context of its hooks: only a permit
\* that denied reads as the user's denial.
DenialKept ==
    \A i \in Calls :
        /\ out[i] = "refuse" => permit[i] = "no"
        /\ out[i] = "deny" => verdict[i] \in {"deny", "ask"}
        /\ verdict[i] = "context" => lead[i] = "lead"

\* K12. A cancel keeps the hook texts of the calls that have a result.
New == SubSeq(hist', Len(hist) + 1, Len(hist'))
TextsKept ==
    [][cancelled' /\ ~cancelled /\ InRound =>
        \A i \in Calls : ~Open(i) =>
            /\ (lead[i] # "" => Has(New, lead[i]))
            /\ (tail[i] # "" => Has(New, tail[i]))]_vars

\* Witnesses: each must be violated, which shows that the design configs reach the path.
WitnessDeniedAfterCrash ==
    ~(\E i \in 1..(Len(hist) - 1) : hist[i] = "deny" /\ hist[i + 1] = "unknown")
WitnessPostAgain == ~(crashes > 0 /\ \E i \in Calls : st[i] = "post" /\ verdict[i] = "context")
WitnessCapReached == blocks < Cap
WitnessHeldBack == ~(\E i \in Calls : st[i] = "ready")
\* A later process asked SessionStart again and history held its text already.
WitnessSaidAgain == ~(crashes > 0 /\ sessions > 0 /\ said /\ Has(hist, "session"))
\* Every prompt that ended a hold was blocked, and the turn ends.
WitnessAllBlocked == ~(sent > 0 /\ ph = "idle" /\ closed /\ ~cancelled /\ ~Has(hist, "steer"))
=============================================================================
