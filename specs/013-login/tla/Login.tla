-------------------------------- MODULE Login --------------------------------
(***************************************************************************)
(* zeptos and Node processes that share one saved subscription login (the     *)
(* `login` core), after the provider answers a request with 401. Derived  *)
(* from fx at 1ed36ddd, tests/tla/auth/SharedLoginRefresh.tla, Copyright  *)
(* the fx authors, Licensed under the Apache License, Version 2.0: the    *)
(* variables, the actions, and the five rules are fx's, renamed after the *)
(* laws of specs/013-login/README.md (G1 to G6), with the planted defects      *)
(* selected by one Bug constant as the other packets do, and more defects *)
(* and environment events of zeptos's own: a lost reply, a failed save, a *)
(* paused holder, and a broken stale lock.                                *)
(*                                                                         *)
(* Each process holds the access token it last loaded. The saved login    *)
(* sits behind one lock file that names its owner. The issuer rotates the *)
(* refresh token on every refresh, and the gateway then takes only the    *)
(* newest access token, so one process's refresh leaves every other       *)
(* process holding a token the gateway rejects. Tokens are numbered by    *)
(* the issuer's generation, and a redeemed refresh token is spent. A      *)
(* spent token reaching the issuer revokes the whole login.               *)
(*                                                                         *)
(* After a 401 a process takes the lock and reads the saved login. It     *)
(* rotates only when the saved token is the one the gateway rejected or   *)
(* is past its refresh deadline, and otherwise adopts the saved login.    *)
(* Before it redeems it checks that the lock still names it. Either way   *)
(* it sends the request once more. A redemption the issuer cannot be      *)
(* reached for fails the request and keeps the login. A refusal reads the *)
(* login again and deletes it only when it still holds the refused token. *)
(* A process lets go of the lock only while the lock names it.           *)
(*                                                                         *)
(* The environment revokes or expires the newest token, signs the login   *)
(* out, makes the issuer unreachable, loses the reply to a redemption the *)
(* issuer committed, fails a save, pauses a holder past its lease, and    *)
(* kills a process at any step. A dead or paused holder's lock stays      *)
(* until a waiter breaks it, as a stale lock file does.                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS P, MaxEnv, Bug

Bugs == {"none", "always_rotate", "adopt_expired", "decide_outside_lock", "delete_on_failure",
         "resend_forever", "no_verify", "release_any", "delete_unchecked"}

ASSUME /\ P \in 1..4 /\ MaxEnv \in 0..3 /\ Bug \in Bugs

Procs == 1..P
NoLogin == 99
\* Every rotation the design makes replaces a token that died or a reply that was lost, and at
\* most MaxEnv such events happen, so this bound never stops it. A defect that rotates more is
\* caught before it reaches the bound.
MaxGen == MaxEnv + 1
Gens == 0..MaxGen
Pcs == {"new", "idle", "waitlock", "locked", "redeeming", "posting", "saving", "recheck",
        "replay", "done", "failed", "dead"}
Terminal == {"done", "failed", "dead"}

VARIABLES
    gen,            \* the issuer's newest generation
    spent,          \* generations whose refresh token the issuer redeemed
    loginRevoked,   \* the issuer saw a spent refresh token and revoked the login
    revoked,        \* generations the gateway stopped taking
    expired,        \* generations past their refresh deadline
    unreachable,    \* the issuer answers no redemption
    saved,          \* the saved login's generation, or NoLogin
    lock,           \* the process the lock file names, or 0
    pc,             \* each process's step
    held,           \* the generation each process sends
    rejected,       \* the generation each process's 401 rejected
    peek,           \* the saved generation a process read at its 401 (decide_outside_lock only)
    read,           \* the generation whose refresh token each process sends to the issuer
    got,            \* the generation the issuer handed a process
    resends,        \* how many times each process sent its request again
    paused,         \* holders paused past their lease, whose lock a waiter may break
    stale,          \* processes whose lock a waiter broke after they checked it
    excused,        \* generations spent whose successor no process saved: a lost reply, a
                    \* failed save, a death or pause between redeeming and saving, or a
                    \* redemption by a stale holder
    envUsed,        \* environment events so far
    redundant,      \* a rotation replaced a token the gateway still took
    staleAdopt,     \* an adoption took a token past its refresh deadline
    badReuse,       \* the issuer saw a spent refresh token with no excuse
    refusedOwn,     \* a process deleted the login whose refresh token the issuer refused
    broke,          \* a waiter broke a stale lock
    signedOut       \* the environment signed the login out

vars == <<gen, spent, loginRevoked, revoked, expired, unreachable, saved, lock, pc, held,
          rejected, peek, read, got, resends, paused, stale, excused, envUsed, redundant,
          staleAdopt, badReuse, refusedOwn, broke, signedOut>>

Accepts(t) == ~loginRevoked /\ t = gen /\ t \notin revoked /\ t \notin expired

\* Release on match: a process deletes the lock file only when it names the process. Planted
\* release_any deletes it whoever it names.
Release(p) == IF lock = p \/ Bug = "release_any" THEN 0 ELSE lock

TypeOK ==
    /\ gen \in Gens /\ spent \subseteq Gens /\ revoked \subseteq Gens /\ expired \subseteq Gens
    /\ unreachable \in BOOLEAN /\ saved \in Gens \cup {NoLogin} /\ lock \in 0..P
    /\ pc \in [Procs -> Pcs] /\ held \in [Procs -> Gens \cup {NoLogin}]
    /\ rejected \in [Procs -> Gens \cup {NoLogin}] /\ peek \in [Procs -> Gens \cup {NoLogin}]
    /\ read \in [Procs -> Gens \cup {NoLogin}] /\ got \in [Procs -> Gens \cup {NoLogin}]
    /\ resends \in [Procs -> Nat] /\ paused \subseteq Procs /\ stale \subseteq Procs
    /\ excused \subseteq Gens

Init ==
    /\ gen = 0 /\ spent = {} /\ loginRevoked = FALSE /\ revoked = {} /\ expired = {}
    /\ unreachable = FALSE /\ saved = 0 /\ lock = 0 /\ pc = [p \in Procs |-> "new"]
    /\ held = [p \in Procs |-> NoLogin] /\ rejected = [p \in Procs |-> NoLogin]
    /\ peek = [p \in Procs |-> NoLogin] /\ read = [p \in Procs |-> NoLogin]
    /\ got = [p \in Procs |-> NoLogin] /\ resends = [p \in Procs |-> 0] /\ paused = {}
    /\ stale = {} /\ excused = {} /\ envUsed = 0 /\ redundant = FALSE /\ staleAdopt = FALSE
    /\ badReuse = FALSE /\ refusedOwn = FALSE /\ broke = FALSE /\ signedOut = FALSE

Env == <<gen, spent, loginRevoked, revoked, expired, unreachable, envUsed, signedOut>>
Marks == <<redundant, staleAdopt, badReuse, refusedOwn, broke>>

\* The process starts and loads the saved login.
Start(p) ==
    /\ pc[p] = "new"
    /\ IF saved = NoLogin
         THEN pc' = [pc EXCEPT ![p] = "failed"] /\ UNCHANGED held
         ELSE pc' = [pc EXCEPT ![p] = "idle"] /\ held' = [held EXCEPT ![p] = saved]
    /\ UNCHANGED <<Env, Marks, saved, lock, rejected, peek, read, got, resends, paused, stale,
                   excused>>

\* The request goes out, and a 401 sends the process for the lock.
Send(p) ==
    /\ pc[p] = "idle"
    /\ IF Accepts(held[p])
         THEN pc' = [pc EXCEPT ![p] = "done"] /\ UNCHANGED <<rejected, peek>>
         ELSE /\ pc' = [pc EXCEPT ![p] = "waitlock"]
              /\ rejected' = [rejected EXCEPT ![p] = held[p]]
              /\ peek' = [peek EXCEPT ![p] = saved]
    /\ UNCHANGED <<Env, Marks, saved, lock, held, read, got, resends, paused, stale, excused>>

TakeLock(p) ==
    /\ pc[p] = "waitlock" /\ lock = 0
    /\ lock' = p /\ pc' = [pc EXCEPT ![p] = "locked"]
    /\ UNCHANGED <<Env, Marks, saved, held, rejected, peek, read, got, resends, paused, stale,
                   excused>>

\* A waiter breaks the lock of a holder that died or is paused past its lease, and takes it. A
\* holder broken between redeeming and saving leaves its redemption unsaved, as a death there
\* does, and a holder broken after it checked the lock may still reach the issuer: it is stale.
Break(p) ==
    /\ pc[p] = "waitlock" /\ lock # 0
    /\ pc[lock] = "dead" \/ lock \in paused
    /\ excused' = IF pc[lock] = "saving" THEN excused \cup {read[lock]} ELSE excused
    /\ stale' = IF pc[lock] = "posting" THEN stale \cup {lock} ELSE stale
    /\ lock' = p /\ pc' = [pc EXCEPT ![p] = "locked"] /\ broke' = TRUE
    /\ UNCHANGED <<Env, redundant, staleAdopt, badReuse, refusedOwn, saved, held, rejected, peek,
                   read, got, resends, paused>>

\* Under the lock: no saved login means sign in, otherwise rotate or adopt. Planted
\* decide_outside_lock compares with the login read at the 401, always_rotate rotates on every
\* 401, and adopt_expired leaves out the refresh deadline.
Decide(p) ==
    /\ pc[p] = "locked"
    /\ IF saved = NoLogin
         THEN /\ pc' = [pc EXCEPT ![p] = "failed"] /\ lock' = Release(p)
              /\ UNCHANGED <<held, read, staleAdopt>>
         ELSE LET seen == IF Bug = "decide_outside_lock" THEN peek[p] ELSE saved
                  rotate == \/ Bug = "always_rotate"
                            \/ seen = rejected[p]
                            \/ (Bug # "adopt_expired" /\ saved \in expired)
              IN IF rotate
                   THEN /\ pc' = [pc EXCEPT ![p] = "redeeming"]
                        /\ read' = [read EXCEPT ![p] = seen]
                        /\ UNCHANGED <<lock, held, staleAdopt>>
                   ELSE /\ held' = [held EXCEPT ![p] = saved]
                        /\ staleAdopt' = (staleAdopt \/ saved \in expired)
                        /\ pc' = [pc EXCEPT ![p] = "replay"] /\ lock' = Release(p)
                        /\ UNCHANGED read
    /\ UNCHANGED <<Env, saved, rejected, peek, got, resends, paused, stale, excused, redundant,
                   badReuse, refusedOwn, broke>>

\* Before it redeems, the process checks that the lock file still names it, and stamps it. A
\* process that lost its lock ends without reaching the issuer, and lets go of the lock as every
\* ending does, which deletes nothing it does not own. Planted no_verify goes on.
Verify(p) ==
    /\ pc[p] = "redeeming"
    /\ IF lock = p \/ Bug = "no_verify"
         THEN pc' = [pc EXCEPT ![p] = "posting"] /\ UNCHANGED lock
         ELSE pc' = [pc EXCEPT ![p] = "failed"] /\ lock' = Release(p)
    /\ UNCHANGED <<Env, Marks, saved, held, rejected, peek, read, got, resends, paused, stale,
                   excused>>

\* The issuer redeems the refresh token the process read. A spent one revokes the login, and the
\* process reads the login again. An unreachable issuer fails the request and keeps the login,
\* unless planted delete_on_failure deletes it too. A spent token is excused when its successor
\* was never saved, or when this process lost its lock after it checked it.
Redeem(p) ==
    /\ pc[p] = "posting" /\ gen < MaxGen
    /\ LET r == read[p] IN
       /\ redundant' = (redundant \/ Accepts(r))
       /\ CASE unreachable ->
                 /\ saved' = IF Bug = "delete_on_failure" THEN NoLogin ELSE saved
                 /\ pc' = [pc EXCEPT ![p] = "failed"] /\ lock' = Release(p)
                 /\ UNCHANGED <<gen, spent, got, badReuse, loginRevoked, excused>>
            [] loginRevoked \/ r \in spent ->
                 /\ badReuse' = (badReuse \/ (r \in spent /\ r \notin excused /\ p \notin stale))
                 /\ loginRevoked' = TRUE /\ pc' = [pc EXCEPT ![p] = "recheck"]
                 /\ UNCHANGED <<gen, spent, got, saved, lock, excused>>
            [] OTHER ->
                 /\ gen' = gen + 1 /\ spent' = spent \cup {r}
                 /\ excused' = IF p \in stale THEN excused \cup {r} ELSE excused
                 /\ got' = [got EXCEPT ![p] = gen + 1] /\ pc' = [pc EXCEPT ![p] = "saving"]
                 /\ UNCHANGED <<badReuse, loginRevoked, saved, lock>>
    /\ UNCHANGED <<revoked, expired, unreachable, held, rejected, peek, read, resends, envUsed,
                   staleAdopt, refusedOwn, broke, signedOut, paused, stale>>

\* After a refusal the process reads the login again. It deletes the login only when it still
\* holds the refused refresh token, adopts a live login another process saved, and otherwise
\* fails and keeps it. Planted delete_unchecked deletes whatever is saved.
Recheck(p) ==
    /\ pc[p] = "recheck"
    /\ lock' = Release(p)
    /\ CASE saved = NoLogin ->
              /\ pc' = [pc EXCEPT ![p] = "failed"] /\ UNCHANGED <<saved, held, refusedOwn>>
         [] saved = read[p] \/ Bug = "delete_unchecked" ->
              /\ refusedOwn' = (refusedOwn \/ saved = read[p])
              /\ saved' = NoLogin /\ pc' = [pc EXCEPT ![p] = "failed"] /\ UNCHANGED held
         [] saved \notin expired ->
              /\ held' = [held EXCEPT ![p] = saved] /\ pc' = [pc EXCEPT ![p] = "replay"]
              /\ UNCHANGED <<saved, refusedOwn>>
         [] OTHER ->
              /\ pc' = [pc EXCEPT ![p] = "failed"] /\ UNCHANGED <<saved, held, refusedOwn>>
    /\ UNCHANGED <<Env, redundant, staleAdopt, badReuse, broke, rejected, peek, read, got,
                   resends, paused, stale, excused>>

\* The process saves what the issuer handed it, whether or not it still holds the lock, since
\* only it holds that login, and lets the lock go.
Save(p) ==
    /\ pc[p] = "saving"
    /\ saved' = got[p] /\ held' = [held EXCEPT ![p] = got[p]]
    /\ pc' = [pc EXCEPT ![p] = "replay"] /\ lock' = Release(p)
    /\ UNCHANGED <<Env, Marks, rejected, peek, read, got, resends, paused, stale, excused>>

\* The one resend after a 401, and a second 401 ends the request. Planted resend_forever takes
\* the lock again instead.
Replay(p) ==
    /\ pc[p] = "replay"
    /\ resends' = [resends EXCEPT ![p] = resends[p] + 1]
    /\ IF Accepts(held[p])
         THEN pc' = [pc EXCEPT ![p] = "done"] /\ UNCHANGED <<rejected, peek>>
         ELSE IF Bug = "resend_forever"
           THEN /\ pc' = [pc EXCEPT ![p] = "waitlock"]
                /\ rejected' = [rejected EXCEPT ![p] = held[p]]
                /\ peek' = [peek EXCEPT ![p] = saved]
           ELSE pc' = [pc EXCEPT ![p] = "failed"] /\ UNCHANGED <<rejected, peek>>
    /\ UNCHANGED <<Env, Marks, saved, lock, held, read, got, paused, stale, excused>>

ProcStep(p) ==
    \/ Start(p) \/ Send(p) \/ TakeLock(p) \/ Break(p) \/ Decide(p) \/ Verify(p) \/ Redeem(p)
    \/ Recheck(p) \/ Save(p) \/ Replay(p)

EnvOk == envUsed < MaxEnv

\* The gateway stops taking the newest token.
RevokeNewest ==
    /\ EnvOk /\ gen \notin revoked
    /\ revoked' = revoked \cup {gen} /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, expired, unreachable, saved, lock, pc, held, rejected,
                   peek, read, got, resends, paused, stale, excused, Marks, signedOut>>

\* The newest token passes its refresh deadline.
ExpireNewest ==
    /\ EnvOk /\ gen \notin expired
    /\ expired' = expired \cup {gen} /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, revoked, unreachable, saved, lock, pc, held, rejected,
                   peek, read, got, resends, paused, stale, excused, Marks, signedOut>>

\* The issuer stops answering, as a network failure or timeout before it commits does.
Unreach ==
    /\ EnvOk /\ ~unreachable
    /\ unreachable' = TRUE /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, revoked, expired, saved, lock, pc, held, rejected,
                   peek, read, got, resends, paused, stale, excused, Marks, signedOut>>

\* The issuer commits a redemption and its reply never arrives: the connection drops, the laptop
\* sleeps, or the deadline passes. The process sees an unreachable issuer and keeps the login,
\* whose refresh token is now spent, and no process can learn its successor.
LostReply(p) ==
    /\ EnvOk /\ pc[p] = "posting" /\ gen < MaxGen
    /\ ~unreachable /\ ~loginRevoked /\ read[p] \notin spent
    /\ gen' = gen + 1 /\ spent' = spent \cup {read[p]} /\ excused' = excused \cup {read[p]}
    /\ redundant' = (redundant \/ Accepts(read[p]))
    /\ pc' = [pc EXCEPT ![p] = "failed"] /\ lock' = Release(p) /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<loginRevoked, revoked, expired, unreachable, saved, held, rejected, peek, read,
                   got, resends, paused, stale, staleAdopt, badReuse, refusedOwn, broke,
                   signedOut>>

\* The save of a redeemed login fails, as a full or failing disk does. The process sends the
\* request once more with what it got, and the saved login keeps the spent refresh token.
SaveFail(p) ==
    /\ EnvOk /\ pc[p] = "saving"
    /\ held' = [held EXCEPT ![p] = got[p]] /\ excused' = excused \cup {read[p]}
    /\ pc' = [pc EXCEPT ![p] = "replay"] /\ lock' = Release(p) /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, revoked, expired, unreachable, saved, rejected, peek,
                   read, got, resends, paused, stale, Marks, signedOut>>

\* The user signs out somewhere else, which takes the lock to delete the login.
SignOut ==
    /\ EnvOk /\ lock = 0 /\ saved # NoLogin
    /\ saved' = NoLogin /\ signedOut' = TRUE /\ revoked' = revoked \cup {gen}
    /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, expired, unreachable, lock, pc, held, rejected, peek,
                   read, got, resends, paused, stale, excused, Marks>>

\* The holder stops for longer than its lease, as a stopped process or a sleeping laptop does,
\* and its lock file goes stale while it lives.
Pause(p) ==
    /\ EnvOk /\ lock = p /\ pc[p] \notin Terminal /\ p \notin paused
    /\ paused' = paused \cup {p} /\ envUsed' = envUsed + 1
    /\ UNCHANGED <<gen, spent, loginRevoked, revoked, expired, unreachable, saved, lock, pc, held,
                   rejected, peek, read, got, resends, stale, excused, Marks, signedOut>>

\* A process dies at any step. Its lock file stays until a waiter breaks it. A death between
\* redeeming and saving leaves the redemption unsaved.
Kill(p) ==
    /\ EnvOk /\ pc[p] \notin Terminal
    /\ pc' = [pc EXCEPT ![p] = "dead"] /\ envUsed' = envUsed + 1
    /\ excused' = IF pc[p] = "saving" THEN excused \cup {read[p]} ELSE excused
    /\ UNCHANGED <<gen, spent, loginRevoked, revoked, expired, unreachable, saved, lock, held,
                   rejected, peek, read, got, resends, paused, stale, Marks, signedOut>>

Settled == \A p \in Procs : pc[p] \in Terminal

\* Nothing left to do. Without this TLC reports the end of every behavior as a deadlock.
Idle == Settled /\ UNCHANGED vars

Next ==
    \/ \E p \in Procs : ProcStep(p) \/ Kill(p) \/ Pause(p) \/ LostReply(p) \/ SaveFail(p)
    \/ RevokeNewest \/ ExpireNewest \/ Unreach \/ SignOut
    \/ Idle

Spec == Init /\ [][Next]_vars /\ \A p \in Procs : WF_vars(ProcStep(p))

\* G1. A process rotates the saved login only when the gateway rejected that access token or it
\* is past its refresh deadline: no rotation replaces a token the gateway still takes.
NoRedundantRotation == ~redundant

\* G2. A process adopts a saved login only when it is not past its refresh deadline.
AdoptOnlyLive == ~staleAdopt

\* G3. The issuer sees a spent refresh token only when no process saved its successor, after a
\* lost reply, a failed save, or a death or pause between redeeming and saving, or from a holder
\* paused past its lease after it checked the lock.
NoSpentRefresh == ~badReuse

\* G4. The saved login is gone only after a sign-out, or after the issuer refused that login's
\* own refresh token.
SignInOnlyWithCause == saved = NoLogin => (signedOut \/ refusedOwn)

\* G5. Every process that is not killed ends with its request answered or failed, after at most
\* one resend.
OneResend == \A p \in Procs : resends[p] <= 1
Settles == []OneResend /\ <>Settled

\* G6. Two processes are at the issuer at once only when one of them lost its lock to a waiter
\* after it checked the lock.
ExclusiveRedeem ==
    \A p, q \in Procs :
        (p # q /\ pc[p] = "posting" /\ pc[q] = "posting") => (p \in stale \/ q \in stale)

\* Witnesses: each must be violated, which shows the design config reaches the path. Two
\* processes share one rotation, and one adopts a login another saved.
WitnessSharedRotation == ~(P > 1 /\ gen = 1 /\ \A p \in Procs : pc[p] = "done" /\ held[p] = 1)
WitnessAdoption == \A p \in Procs : ~(pc[p] = "done" /\ held[p] # rejected[p] /\ rejected[p] # NoLogin /\ got[p] = NoLogin)
\* A process fails on an unreachable issuer and the login stays.
WitnessKept == ~(unreachable /\ saved # NoLogin /\ \E p \in Procs : pc[p] = "failed" /\ rejected[p] # NoLogin)
\* A lost reply or a failed save signs the login out without a sign-out or a death.
WitnessLost == ~(saved = NoLogin /\ ~signedOut /\ \A p \in Procs : pc[p] # "dead")
\* A waiter breaks a stale lock and a request through it is answered.
WitnessBreak == ~(broke /\ \E p \in Procs : pc[p] = "done" /\ resends[p] = 1)
=============================================================================
