-------------------------------- MODULE Tree --------------------------------
(***************************************************************************)
(* A session's agent tree (the `tree` core). Node 1 is the root, which    *)
(* runs for the whole behavior, and the core numbers it 0. A running node *)
(* spawns a child with part of its budget, as the host does for a started *)
(* node in a conversation with it, the host starts it, and nodes          *)
(* message each other, read their messages oldest first, finish, spend,   *)
(* and close subtrees, which stop leaves first. No node waits on another: *)
(* a child's completion goes to its parent as mail. A finished child's    *)
(* completion travels to its parent as a route that the host carries: it  *)
(* delivers the completion into the parent's journal under the key (node, *)
(* revision), then confirms the route in the tree. A crash between the    *)
(* two loses the confirmation, the restored tree routes again, and the    *)
(* parent's journal answers the known key.                                *)
(*                                                                         *)
(* Host is the caller N + 1. Children                                     *)
(* get grants from Grants, at most MaxSpend units are spent and MaxMsgs   *)
(* messages sent in all. Kin is the host policy's max_up for closing: a   *)
(* caller manages a target at most Kin steps up from it to their common   *)
(* ancestor and at least one step down, and 0 is the default rule, a      *)
(* strict ancestor. A child that reads a message after it finished runs    *)
(* again and finishes up to MaxRev revisions, so a second revision can     *)
(* overtake the route of the first. Bug selects one planted defect, and check.tsv names   *)
(* the law that must catch it.                                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS N, MaxDepth, Cap, Budget, Grants, MaxSpend, MaxMsgs, MaxCrash, MaxRev, Kin, Bug

Bugs == {"none", "ignore_depth", "reuse_id", "no_cap", "newest_first", "admit_again",
         "no_recover", "any_caller", "message_closing", "parent_first", "keep_unread",
         "overspend", "host_spawn_closed", "confirm_latest"}

ASSUME /\ N \in 2..5 /\ MaxDepth \in 1..3 /\ Cap \in 1..3 /\ Budget \in 1..4
       /\ Grants \subseteq 1..Budget /\ MaxSpend \in 0..4 /\ MaxMsgs \in 0..3
       /\ MaxCrash \in 0..2 /\ MaxRev \in 1..3 /\ Kin \in 0..3 /\ Bug \in Bugs

Nodes == 1..N
None == 0
Host == N + 1
Msgs == 1..MaxMsgs
Statuses == {"absent", "pending", "running", "completed", "closing", "closed"}
\* The statuses a node is managed in, and messaged in.
Open == {"pending", "running", "completed"}
Started == {"running", "completed"}
MsgStates == {"unsent", "queued", "read", "refused", "dropped"}

VARIABLES
    st,       \* [Nodes -> Statuses]
    parent,   \* [Nodes -> 0..N] None for the root and for absent nodes
    depth,    \* [Nodes -> Nat]
    grant,    \* [Nodes -> Nat] each node's budget
    spent,    \* [Nodes -> Nat] its own spending, with its closed descendants'
    held,     \* [Nodes -> Nat] the grants of its children that are not closed
    rev,      \* [Nodes -> 0..MaxRev] finished revisions
    routed,   \* [Nodes -> 0..MaxRev] the last revision whose route the tree confirmed
    flight,   \* [Nodes -> {"none", "route", "delivered"}] the route the host carries
    known,    \* [Nodes -> 0..MaxRev] the last revision whose key the parent's journal holds
    admits,   \* [Nodes -> Nat] how often the parent admitted a completion (history)
    to,       \* [Msgs -> 0..N] each message's target, None before it is sent
    msg,      \* [Msgs -> MsgStates]
    lastRead, \* [Nodes -> 0..MaxMsgs] the newest message each node read
    clock,    \* the next message's number
    next,     \* the next node id
    made,     \* [Nodes -> Nat] how often each id was handed out (history)
    badAuth,  \* a management action came from a caller the policy does not allow (history)
    badMsg,   \* a message reached a node that had not started or was closing (history)
    sideClose, \* a node closed a node that is not its descendant (history)
    spends,   \* units spent in all, at most MaxSpend
    crashes

vars == <<st, parent, depth, grant, spent, held, rev, routed, flight, known, admits,
          to, msg, lastRead, clock, next, made, badAuth, badMsg, sideClose, spends, crashes>>

\* a is a strict ancestor of b.
RECURSIVE Anc(_, _)
Anc(a, b) == b \in Nodes /\ parent[b] # None /\ (parent[b] = a \/ Anc(a, parent[b]))

\* a is b or one of its ancestors.
AncOrSelf(a, b) == a = b \/ Anc(a, b)

\* The host policy (specs/010-tree/README.md, amended E4): c is at most Kin steps up from t's common
\* ancestor with it and at least one step down, so t is never c or one of c's ancestors.
Lca(c, t) == CHOOSE a \in Nodes : AncOrSelf(a, c) /\ AncOrSelf(a, t) /\
                 \A b \in Nodes : (AncOrSelf(b, c) /\ AncOrSelf(b, t)) => depth[b] <= depth[a]
Allowed(c, t) == ~AncOrSelf(t, c) /\ depth[c] - depth[Lca(c, t)] <= Kin

\* The unread messages of node t.
Queue(t) == {s \in Msgs : to[s] = t /\ msg[s] = "queued"}

\* The sum of the grants of a set of nodes.
RECURSIVE SumGrants(_)
SumGrants(S) == IF S = {} THEN 0 ELSE LET i == CHOOSE i \in S : TRUE IN grant[i] + SumGrants(S \ {i})
OpenChildren(p) == {i \in Nodes : parent[i] = p /\ st[i] \notin {"absent", "closed"}}

Init == /\ st = [i \in Nodes |-> IF i = 1 THEN "running" ELSE "absent"]
        /\ parent = [i \in Nodes |-> None] /\ depth = [i \in Nodes |-> 0]
        /\ grant = [i \in Nodes |-> IF i = 1 THEN Budget ELSE 0]
        /\ spent = [i \in Nodes |-> 0] /\ held = [i \in Nodes |-> 0]
        /\ rev = [i \in Nodes |-> 0] /\ routed = [i \in Nodes |-> 0]
        /\ flight = [i \in Nodes |-> "none"] /\ known = [i \in Nodes |-> 0]
        /\ admits = [i \in Nodes |-> 0]
        /\ to = [s \in Msgs |-> None] /\ msg = [s \in Msgs |-> "unsent"]
        /\ lastRead = [i \in Nodes |-> 0] /\ clock = 1 /\ next = 2
        /\ made = [i \in Nodes |-> IF i = 1 THEN 1 ELSE 0]
        /\ badAuth = FALSE /\ badMsg = FALSE /\ sideClose = FALSE /\ spends = 0 /\ crashes = 0

\* Node c gets a child with grant g, out of what it neither spent nor granted. The id is the
\* next one ever handed out. Planted ignore_depth skips the depth bound, and reuse_id hands out a
\* closed node's id.
Make(c, g) ==
    /\ depth[c] < MaxDepth \/ Bug = "ignore_depth"
    /\ spent[c] + held[c] + g <= grant[c]
    /\ LET closed == {i \in Nodes : st[i] = "closed"}
           id == IF Bug = "reuse_id" /\ closed # {} THEN CHOOSE i \in closed : TRUE ELSE next
       IN /\ id \in Nodes
          /\ st' = [st EXCEPT ![id] = "pending"] /\ parent' = [parent EXCEPT ![id] = c]
          /\ depth' = [depth EXCEPT ![id] = depth[c] + 1] /\ grant' = [grant EXCEPT ![id] = g]
          /\ spent' = [spent EXCEPT ![id] = 0]
          /\ held' = [held EXCEPT ![c] = held[c] + g, ![id] = 0]
          /\ made' = [made EXCEPT ![id] = made[id] + 1]
          /\ next' = IF id = next THEN next + 1 ELSE next
    /\ UNCHANGED <<rev, routed, flight, known, admits, to, msg, lastRead, clock, badAuth,
                   badMsg, spends, crashes, sideClose>>

\* A running node spawns a child in its turn.
Spawn(c, g) == st[c] = "running" /\ Make(c, g)

\* The host spawns a child for a started node in a conversation with it, a turn the tree does not
\* count (D-10). Planted host_spawn_closed lets it spawn under any node that exists.
HostSpawn(p, g) ==
    /\ st[p] \in Started \/ (Bug = "host_spawn_closed" /\ st[p] # "absent")
    /\ Make(p, g)

\* The host starts a spawned child's session.
Start(i) ==
    /\ st[i] = "pending"
    /\ st' = [st EXCEPT ![i] = "running"]
    /\ UNCHANGED <<parent, depth, grant, spent, held, rev, routed, flight, known, admits,
                   to, msg, lastRead, clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* A running node sends t a message. A started node that is not closing admits it below Cap
\* unread messages, and any other send is refused. Planted no_cap ignores Cap, and
\* message_closing admits into a closing node.
Send(f, t) ==
    /\ st[f] = "running" /\ f # t /\ clock <= MaxMsgs
    /\ LET live == st[t] \in Started \/ (Bug = "message_closing" /\ st[t] = "closing")
           room == Cardinality(Queue(t)) < Cap \/ Bug = "no_cap"
       IN /\ msg' = [msg EXCEPT ![clock] = IF live /\ room THEN "queued" ELSE "refused"]
          /\ badMsg' = (badMsg \/ (live /\ room /\ st[t] \notin Started))
    /\ to' = [to EXCEPT ![clock] = t] /\ clock' = clock + 1
    /\ UNCHANGED <<st, parent, depth, grant, spent, held, rev, routed, flight, known, admits,
                   lastRead, next, made, badAuth, spends, crashes, sideClose>>

\* A started node reads its oldest unread message, which starts a turn if it had finished.
\* Planted newest_first reads the newest.
Read(t) ==
    /\ st[t] \in Started /\ Queue(t) # {}
    /\ LET q == Queue(t)
           oldest == CHOOSE s \in q : \A k \in q : s <= k
           newest == CHOOSE s \in q : \A k \in q : s >= k
           m == IF Bug = "newest_first" THEN newest ELSE oldest
       IN /\ msg' = [msg EXCEPT ![m] = "read"] /\ lastRead' = [lastRead EXCEPT ![t] = m]
    /\ st' = [st EXCEPT ![t] = "running"]
    /\ UNCHANGED <<parent, depth, grant, spent, held, rev, routed, flight, known, admits,
                   to, clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* A running child finishes a revision, and the host carries its route to the parent,
\* which takes it as mail: steered into a running turn, or starting one. A route already delivered
\* is confirmed first.
Finish(i) ==
    /\ i # 1 /\ st[i] = "running" /\ rev[i] < MaxRev
    /\ st' = [st EXCEPT ![i] = "completed"] /\ rev' = [rev EXCEPT ![i] = rev[i] + 1]
    /\ flight' = [flight EXCEPT ![i] = IF flight[i] = "delivered" THEN "delivered" ELSE "route"]
    /\ UNCHANGED <<parent, depth, grant, spent, held, routed, known, admits, to, msg, lastRead,
                   clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* The host delivers the completion into a parent that is not closing. The parent's journal
\* answers a key it holds instead of admitting it again. Planted admit_again ignores the key.
Deliver(i) ==
    /\ flight[i] = "route" /\ st[parent[i]] \in Open
    /\ admits' = IF known[i] = rev[i] /\ Bug # "admit_again" THEN admits ELSE [admits EXCEPT ![i] = admits[i] + 1]
    /\ known' = [known EXCEPT ![i] = rev[i]] /\ flight' = [flight EXCEPT ![i] = "delivered"]
    /\ UNCHANGED <<st, parent, depth, grant, spent, held, rev, routed, to, msg, lastRead,
                   clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* The host confirms the revision it delivered. A newer one keeps its own route. Planted
\* confirm_latest confirms whatever the node finished since.
Confirm(i) ==
    /\ flight[i] = "delivered"
    /\ routed' = [routed EXCEPT ![i] = IF Bug = "confirm_latest" THEN rev[i] ELSE known[i]]
    /\ flight' = [flight EXCEPT ![i] = IF routed'[i] < rev[i] THEN "route" ELSE "none"]
    /\ UNCHANGED <<st, parent, depth, grant, spent, held, rev, known, admits, to, msg,
                   lastRead, clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* The engine crashes while the host carries a route: every route it carried is lost, and the
\* tree stays as its log has it.
Crash ==
    /\ crashes < MaxCrash /\ \E i \in Nodes : flight[i] # "none"
    /\ flight' = [i \in Nodes |-> "none"] /\ crashes' = crashes + 1
    /\ UNCHANGED <<st, parent, depth, grant, spent, held, rev, routed, known, admits, to,
                   msg, lastRead, clock, next, made, badAuth, badMsg, spends, sideClose>>

\* After a restore, the tree routes every revision it has not confirmed. Planted no_recover does
\* not.
Recover(i) ==
    /\ flight[i] = "none" /\ routed[i] < rev[i] /\ Bug # "no_recover"
    /\ flight' = [flight EXCEPT ![i] = "route"]
    /\ UNCHANGED <<st, parent, depth, grant, spent, held, rev, routed, known, admits, to,
                   msg, lastRead, clock, next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* The host or a running node the policy allows closes an open node and every open node below it.
\* Planted any_caller lets any other running node close it.
Close(c, t) ==
    /\ t # 1 /\ st[t] \in Open
    /\ c = Host \/ (c \in Nodes /\ st[c] = "running" /\ c # t /\ (Allowed(c, t) \/ Bug = "any_caller"))
    /\ st' = [i \in Nodes |-> IF (i = t \/ Anc(t, i)) /\ st[i] \in Open THEN "closing" ELSE st[i]]
    /\ badAuth' = (badAuth \/ (c # Host /\ ~Allowed(c, t)))
    /\ sideClose' = (sideClose \/ (c # Host /\ ~Anc(c, t)))
    /\ UNCHANGED <<parent, depth, grant, spent, held, rev, routed, flight, known, admits,
                   to, msg, lastRead, clock, next, made, badMsg, spends, crashes>>

\* The host stops the lowest closing node whose children are all closed: its unread messages
\* are dropped, and its spending returns to its parent with the rest of its grant. Planted parent_first stops the lowest
\* closing node, and keep_unread keeps its messages.
Stop(i) ==
    /\ LET ready == {j \in Nodes : st[j] = "closing" /\ (OpenChildren(j) = {} \/ Bug = "parent_first")}
       IN /\ ready # {} /\ i = CHOOSE j \in ready : \A k \in ready : j <= k
    /\ st' = [st EXCEPT ![i] = "closed"]
    /\ msg' = IF Bug = "keep_unread" THEN msg
              ELSE [s \in Msgs |-> IF to[s] = i /\ msg[s] = "queued" THEN "dropped" ELSE msg[s]]
    /\ held' = [held EXCEPT ![parent[i]] = held[parent[i]] - grant[i]]
    /\ spent' = [spent EXCEPT ![parent[i]] = spent[parent[i]] + spent[i]]
    /\ UNCHANGED <<parent, depth, grant, rev, routed, flight, known, admits, to, lastRead, clock,
                   next, made, badAuth, badMsg, spends, crashes, sideClose>>

\* A running node spends one unit of what it neither spent nor granted. Planted overspend
\* forgets the grants.
Spend(i) ==
    /\ st[i] = "running" /\ spends < MaxSpend
    /\ spent[i] + held[i] < grant[i] \/ (Bug = "overspend" /\ spent[i] < grant[i])
    /\ spent' = [spent EXCEPT ![i] = spent[i] + 1] /\ spends' = spends + 1
    /\ UNCHANGED <<st, parent, depth, grant, held, rev, routed, flight, known, admits, to,
                   msg, lastRead, clock, next, made, badAuth, badMsg, crashes, sideClose>>

Next == \/ \E c \in Nodes, g \in Grants : Spawn(c, g) \/ HostSpawn(c, g)
        \/ \E i \in Nodes : \/ Start(i) \/ Read(i) \/ Finish(i) \/ Deliver(i) \/ Confirm(i)
                            \/ Recover(i) \/ Stop(i) \/ Spend(i)
        \/ \E f, t \in Nodes : Send(f, t)
        \/ \E c \in Nodes \cup {Host}, t \in Nodes : Close(c, t)
        \/ Crash

\* The host keeps carrying routes and stopping closing nodes. A state with no action left ends
\* the behavior, so every config sets CHECK_DEADLOCK FALSE.
Fairness == \A i \in Nodes : /\ WF_vars(Deliver(i)) /\ WF_vars(Confirm(i))
                             /\ WF_vars(Recover(i)) /\ WF_vars(Stop(i))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ sideClose \in BOOLEAN
          /\ st \in [Nodes -> Statuses] /\ parent \in [Nodes -> 0..N] /\ depth \in [Nodes -> Nat]
          /\ grant \in [Nodes -> Nat] /\ spent \in [Nodes -> Nat] /\ held \in [Nodes -> Nat]
          /\ rev \in [Nodes -> 0..MaxRev] /\ routed \in [Nodes -> 0..MaxRev]
          /\ flight \in [Nodes -> {"none", "route", "delivered"}] /\ known \in [Nodes -> 0..MaxRev]
          /\ admits \in [Nodes -> Nat]
          /\ to \in [Msgs -> 0..N] /\ msg \in [Msgs -> MsgStates] /\ lastRead \in [Nodes -> 0..MaxMsgs]
          /\ clock \in 1..(MaxMsgs + 1) /\ next \in 2..(N + 1) /\ made \in [Nodes -> Nat]
          /\ badAuth \in BOOLEAN /\ badMsg \in BOOLEAN /\ spends \in 0..MaxSpend /\ crashes \in 0..MaxCrash

\* E1. Structure: a child's parent was made before it, its depth is its parent's plus one and at
\* most MaxDepth, and no id is handed out twice.
TreeShape == \A i \in Nodes \ {1} : st[i] # "absent" =>
    /\ parent[i] \in 1..(i - 1) /\ depth[i] = depth[parent[i]] + 1 /\ depth[i] <= MaxDepth
IdsFresh == \A i \in Nodes : made[i] <= 1
Structure == TreeShape /\ IdsFresh

\* E2. Delivery: a node holds at most Cap unread messages, and reads them in send order. An urgent
\* message, which a host reads at once, is not modeled.
UnreadBounded == \A t \in Nodes : Cardinality(Queue(t)) <= Cap
ReadInOrder == \A t \in Nodes : \A s \in Queue(t) : s > lastRead[t]
Delivery == UnreadBounded /\ ReadInOrder

\* E3. Completion: a finished revision is admitted by the parent at most once, is confirmed only
\* once the parent holds it, and reaches the parent unless the parent closes. A revision that a later
\* one replaced on its way arrives as the later one.
CompletionOnce == \A i \in Nodes : admits[i] <= known[i] /\ routed[i] <= known[i]
CompletionArrives == \A i \in Nodes \ {1} :
    (rev[i] > routed[i]) ~> (routed[i] = rev[i] \/ st[parent[i]] \in {"closing", "closed"})

\* E4. Authority: management comes from the host or a caller the policy allows, and messages
\* reach only started nodes that are not closing.
Authorized == ~badAuth
MessagesToLive == ~badMsg
Authority == Authorized /\ MessagesToLive

\* E5. Close: a closed node's children are closed, and it holds no unread message.
LeavesFirst == \A i \in Nodes : st[i] = "closed" => \A j \in Nodes : parent[j] = i => st[j] = "closed"
ClosedEmpty == \A i \in Nodes : st[i] = "closed" => Queue(i) = {}
CloseOrder == LeavesFirst /\ ClosedEmpty

\* E6. Budget: own spending plus open children's grants stays within the grant, and the grants
\* held are exactly those of the open children.
WithinBudget == \A i \in Nodes : spent[i] + held[i] <= grant[i]
HeldIsOpenGrants == \A i \in Nodes : held[i] = SumGrants(OpenChildren(i))
Budgeted == WithinBudget /\ HeldIsOpenGrants

\* Witnesses: each must be violated, which shows the design config reaches the path.
\* A stop drops an unread message.
WitnessDropped == ~\E s \in Msgs : msg[s] = "dropped"
\* A route is carried again after a crash, to a parent whose journal holds its key.
WitnessResent == ~\E i \in Nodes : rev[i] > 0 /\ known[i] = rev[i] /\ flight[i] = "route"
\* Under a policy past the default, a node closes a node that is not its descendant.
WitnessSideClose == ~sideClose
\* A node finishes again while the parent still holds only its earlier revision.
WitnessOvertaken == ~\E i \in Nodes : known[i] > 0 /\ known[i] < rev[i] /\ flight[i] = "route"
=============================================================================
