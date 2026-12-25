# The hands core

A session's hands: the processes that answer the hand group of host operations (`file.read`, `file.write`, `file.remove`, `shell.run`, `tool`, `cell.run`, `cell.wait`) for the brain, which keeps the session's log. `src/core/hands.zig` is the pure `step` of the brain's ledger of hand requests, and `Hands.tla` its model. The wire is the hand protocol over WebSocket (`core/websocket.zig`) or newline-delimited JSON over stdio (D-7).

Status: approved by jxom on {{date:2026-11-19}}, with every decision below as written. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **The brain records a request before it sends it, and its reply before it acks it.** The ledger keys rows by session and call id, in the brain's memory. A sent request has a row with no reply, and its reply fills that row. A hand runtime's pending rows are those with no reply.
- **The session journal outlives the ledger.** The engine stores an intent before dispatch (`specs/006-journal`, J3). For a nested call, the brain waits for the result append before it acks the hand or answers Zembed. For a direct call the ledger still acks on receipt. An intent alone resumes interrupted (J4).
- **The brain runs Code Mode.** A hand receives individual workspace calls even when its catalog advertises cells. The hand still accepts `Execute` and `Wait` from older brains. The model checks the ledger boundary. The host tests also check the journal boundary.
- **The ledger answers a call whose outcome the brain lacks with one of four answers.** They are the stored reply, `NOT_RECORDED` when no row exists (`no request was recorded for this call, so it was never dispatched`), and `HAND_RESTARTED` when the hand came back as a new runtime. The fourth is `NOT_ANSWERED` once the reconnect grace or the operation deadline passes (`the hand did not answer the recorded request; its outcome is unknown`).
- **A hand keeps each reply until the brain acks it, and answers `resume` from what it keeps.** The hand keys a kept reply by the session its request names and the request id. It sends a retained reply again and lets a running request finish. An id the hand never saw receives `NOT_RECEIVED`, `the hand never received this operation before its connection dropped; it was not dispatched`.
- **The hand bounds what it keeps, and the model does not.** The model keeps every reply until its ack. The hand keeps at most 256 replies and 16 MiB in total, and drops the oldest past either. It answers a dropped request, repeated or resumed, with `not_kept`: an unknown outcome and no second run. TLC checks no hand that forgets, so H2 and H3 rest on that answer, which `src/hand/server.zig` states.
- **No id the hand may have run answers `NOT_RECEIVED`.** The hand remembers 4,096 dropped requests, and raises a high-water mark past the id of any request it ran and no longer remembers, such as one sent without `resumable`. A `resume` names ids only, so it answers `not_kept` for an id at or below the mark, and for an id that two sessions hold.
- **A repeated frame still names a session.** A live hand retains expired resumable keys in 4,096 ranges of session hashes and ids. Each attachment starts at a random id. At capacity, the hand closes the smallest gap, which can reject a fresh id but never permits a duplicate.
- **The brain refuses a catalog without `runtime_id`.** Without one a restarted hand reads as the same runtime, and its `NOT_RECEIVED` would commit a call that ran as `not dispatched`.
- **The engine never holds a credential.** The host adds keys to each `fetch` (`AGENTS.md`, Layers), so no frame the brain writes can carry one unless a host puts it there.

## The model

`Hands.tla` checks the ledger against a hand that dies, restarts, and drops frames. Calls `1..C` of one session go to one hand. The hand may restart as a new runtime and lose what it held, and the connection may drop frames.

The host attaches the hand before the first call and starts each brain with an empty ledger. So the model has no provisioning and no brain restart.

Each call's state is `fresh`, `recorded`, `sent`, `replied`, or `committed` with a value, `not dispatched`, or `unknown`. A marker in the brain's credential checks that no frame carries it.

The model's `step`, `row`, and `outcome` variables are the brain's ledger, which never loses a row, since the model has no brain restart. A brain that dies is the journal's case: `specs/006-journal` checks that its cut-off call ends interrupted and never runs again (J4).

## Configs

`hands.cfg` checks H1 to H8 with one session of two calls and two environment events (75,639 distinct states, about 5 s). `hands-routed.cfg` checks H9 with two sessions of one call each.

With one environment event, two sessions of two calls each did not finish in 3 minutes, which the CI budget cannot hold. So `hands-routed.cfg` checks H9 with one call per session. This departs from the decision below and waits on jxom's answer.

One call per session suffices for H9: a reply stored under the other session's row is one store away in either size. The three witness configs show that the design config reaches a reply resent on `resume`, a call committed `not dispatched`, and a call committed `unknown`.

## Laws

- **H1. No frame to a hand carries a credential.** Inv `NoCredential`. Mutation `spec:leak_key`, `code:leak_key`. Test `replay:the frames to the hand hold`.
- **H2. A call runs at most once on its hand, across reconnects and hand restarts.** Inv `Once`. Mutation `spec:resend_unknown`, `code:resend_unknown`. Test `zig:src/host/hand_server.zig#a brain whose connection drops mid-call dials again and resumes it, so the call runs once`.
- **H3. A committed outcome is what happened. It holds a value the hand ran, `not dispatched` only for a call the hand never ran, and `unknown` only after the hand restarted or the deadline passed.** Inv `Honest`. Mutation `spec:cross_replies`, `code:cross_replies`. Test `sim:hands`.
- **H4. A hand receives a request only after its step is durable and its request row is in the ledger.** Inv `Folded`. Mutation `spec:skip_record`, `code:skip_record`. Test `lab:hands`.
- **H5. The brain acks a reply only after the ledger holds it, and until then the hand keeps it and sends it again on `resume`.** Inv `AckAfterStore`. Mutation `spec:ack_before_store`, `code:ack_before_store`. Test `lab:hands`.
- **H6. Every call ends with a stored reply, a stored unknown outcome, or a cancel.** Property `Settles` under weak fairness of the brain and the hand. Mutation `spec:forget_pending`, `code:forget_pending`. Test `sim:hands`.
- **H9. A call goes to the hand its route names, and the brain stores a reply only for the session and call it answers.** Inv `Routed`. Mutation `spec:mangle_runtime`, `code:mangle_runtime`. Test `sim:hands`.

Status of H4 and H5 as restated on {{date:2026-12-06}}: approved by jxom on {{date:2026-12-07}}. They claim the ledger's order, which the lab checks, and no durability of their own. The durable half is J3 and J4 in `specs/006-journal`, whose integration checks cover it.

## Decisions (jxom, {{date:2026-11-19}})

- **The ledger was to be rows in the session's journal, not a table.** No host wrote those rows. Since {{date:2026-12-06}}, H4 and H5 name the ledger in memory (Decisions on the ledger, below).
- **A stale brain and a lazy start had their own laws, H7 and H8.** On {{date:2026-11-25}} jxom dropped both with the core's `fenced`, `restore`, and `provision`, which no host sent or acted on. `src/host/hand.zig` attaches the hand before the first call and starts each brain with an empty ledger.
- **The model checks one hand.** TLC checks H9 with two sessions on one hand and two calls each. More than one hand per session adds routing by name, which the host owns. Interop tests cover it, not TLC.

## Decisions on the ledger (jxom, {{date:2026-12-07}})

The audit of `229e17a` found that H4 and H5 named journal rows no host writes. Two fixes kept J4: journal the rows, or restate the laws to the ledger in memory.

- **The ledger stays in memory.** J4 already holds without the rows. The intent record precedes the call (J3), and a call with no outcome resumes interrupted (J4), so a brain that dies never runs a call twice.
- **Journal rows lost.** They would let a restarted brain resume a call and read the reply the hand kept, a value instead of `interrupted`. That needs a brain that restores its ledger and reuses its request ids, which jxom dropped with `restore` on {{date:2026-11-25}}, and two more synced appends per hand call.
- **What the restated laws lose.** A direct call still reads as interrupted if the brain dies after its ack but before the result append. H3 holds: the ledger commits nothing for that call, and the journal reports it interrupted.
