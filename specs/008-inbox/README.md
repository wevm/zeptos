# inbox

A session's inbox. Any process may send a session a message, such as a `send`, `steer`, `cancel`, or `replace`. Only the process that owns the session acts on it.

`zeptos send <session>` from a second process is the first writer, and the agent tree's delivery (M6) uses the same path. `src/core/inbox.zig` is the pure `step` of the owner and the sender, and `Inbox.tla` its model.

Status: approved by jxom on {{date:2026-11-19}}, with every recommendation below as written. A machine checks each law, and a change to a law reopens its spec, code, and mutations. The lease expiry, the takeover, and the fenced append below change X1, X5, and X6, approved by jxom on {{date:2026-12-07}}.

## The design

- **One owner per root, through a lease.** One process at a time owns a root session through a lease. The owner renews a lease that needs renewal every third of its term, and a failed renewal stops the owner.
- **Other processes forward through an inbox.** A non-owner queues a request it receives as a message with a fresh id, and the sender waits for its answer.
- **The owner claims in order and answers each message once.** The owner claims unclaimed messages and answers them in `seq` order. The owner writes the answer beside the message, and the sender reads it.
- **A successful queue answer follows the journal append.** A blocked tool does not delay the append. If the owner dies after publication, the sender can remove the claim along with the answer. A lost answer alone cannot rule out a committed command.
- **A sender serves itself when the lease frees first.** A sender whose message is still unclaimed when it takes the lease withdraws the message and runs it as the new owner. A message claimed by an owner that stopped without answering reads as lost.
- **An owner stops only when quiet.** It releases the lease only when no message is active and no request is pending. It checks again before it stops, so no request slips in.

## The model

Processes `1..P` each have one request, numbered as the process. A process takes the free lease and serves its request, or queues its message while another process holds the lease.

A message is `absent`, `queued`, `claimed`, `handled` (admitted, not yet answered), `answered`, `served` by its own sender, `lost`, or `refused`. Any owning or waiting process may crash. A lease ends by release, by crash, or with `MaxExpire` above 0 by its deadline while its holder still runs (`Expire`).

A holder whose lease ended stops once it reads so (`Notice`), and another process may take the lease meanwhile (`Acquire`), which is the takeover. A holder runs a claimed message in two steps: it reads the journal and decides (`Handle`), and its append lands later (`Persist`). The append lands only on the journal version the holder read, as the store's compare-and-set allows, and a refused append stops the holder.

`inbox.cfg` checks four processes, two unclaimed messages, and one crash. The lab also walks `inbox-tight.cfg` (three processes, one message, one crash, one expiry) and `inbox-crashy.cfg` (three processes, two messages, two crashes, one expiry). `inbox-expiry.cfg` adds one expiry to the design config, a `deep` row of 1,309,304 states.

Four witnesses show the configs are not vacuous: a message read as lost (`WitnessLost`), a withdrawal (`WitnessWithdraw`), a refusal (`WitnessFull`), and a takeover whose old holder's late append is refused (`WitnessTakeover`). The planted `release_queued` also violates `QuietRelease`. Without the compare-and-set (`unfenced_persist`), `AdmittedOnce` fails, and a holder that acts after its lease ended (`act_after_expiry`) fails `OneOwner`.

## Laws

- **X1. At most one process holds the lease, and only the holder claims or answers. A holder whose lease ended acts on nothing more once it reads so.** Inv `OneOwner`. Mutation `spec:ignore_lease`, `code:ignore_lease`. Test `sim:inbox`.
- **X2. Each message has at most one answer: one owner claims it or its sender withdraws it, never both.** Inv `TakenOnce`. Mutation `spec:withdraw_claimed`, `code:withdraw_claimed`. Test `sim:inbox`.
- **X3. Owners claim messages in the order senders queued them.** Inv `ClaimsInOrder`. Mutation `spec:newest_first`, `code:newest_first`. Test `sim:inbox`.
- **X4. An owner releases the lease only with no claimed message unanswered and no queued message unclaimed.** Inv `QuietRelease`. Mutation `spec:release_busy`, `code:release_busy`. Test `lab:inbox`.
- **X5. Every message ends: answered by an owner, served by its own sender after a withdrawal, or `lost` because the owner that claimed it crashed or lost its lease before answering.** Property `EveryMessageEnds` under weak fairness of taking a free lease, claiming, and answering, and Inv `LostOnlyByStop`. Mutation `spec:never_acquire`, `code:never_acquire`. Test `lab:inbox`.
- **X6. The engine admits a `send` resent after `lost` under the same request id only once, even when the old holder's append lands after the takeover.** The journal holds the request's id, so a resend finds it (`specs/004-queue` Q3), and the store's compare-and-set refuses an append made on a journal that changed since its holder read it. Inv `AdmittedOnce`. Mutation `spec:admit_again`, `code:admit_again`. Test `scenario:inbox-existing`.
- **X7. The inbox holds at most `limits.inbox` unclaimed messages, and a send past it fails with `inbox-full`.** Inv `InboxBounded`. Mutation `spec:no_cap`, `code:no_cap`. Test `sim:inbox`.

## What the host and the engine do with it

The SDK extends X6 to addressed agent mail outside the model. Status: pending jxom approval.

An `agent` command with `request_id` takes the same path as `child.submit`. The owner records the prompt and steer flag under `child/<child>` before delivery. A retry with different input conflicts. Without an id, agent mail keeps the untracked `child.send` behavior.

The inbox answer confirms admission only. A crash can separate admission, a journal write and a result in the event log. On recovery the SDK reports an uncertain outcome until the engine confirms a surviving request. It never dispatches from an admission alone.

- **Native host.** The lease is an exclusive `flock` on `<home>/sessions/<id>.owner`, so a crashed owner releases it. A `flock` fences nothing on NFS or SMB, where a client can lose it silently, so the session home must be on local storage.
- **Native limits and cleanup.** A message holds at most 16 MiB, and `queue` refuses a larger one with `TooLarge`. A claim the owner cannot read answers `unreadable` and frees its slot, and a failed rename or answer frees it too, so one bad message never pins the lease. A new owner deletes `.claimed` and `.withdrawn` files, temporary files older than 60 s, and answers older than 600 s. The owner lists the directory once per batch, not once per message.
- **Native messages.** The sender writes each message to a temporary name and renames it into `<home>/sessions/<id>.inbox/`. Its name is a sequence number the sender takes under a short lock. Claim, withdraw, and answer are renames, which are atomic.
- **Native polling.** At most every 100 ms, the owner lists the directory before each operation of its drive loop. It lists again when the loop runs out of operations, and every 100 ms while it waits for a tool call.
- **Native latency.** A message waits at most one network operation, such as one read of a streamed reply.
- **zeptos.** `zeptos exec -r ID` and `zeptos send ID PROMPT [--steer]` both try the lease first. Without it, `zeptos send` queues its message and prints the answer, such as `queued` or `not-running`. With it, `zeptos send` runs the prompt as `zeptos exec -r` does.
- **Engine.** No change: the owner turns each message into a command. The engine's statuses become answers (`queue-full`, `conflict`, `not-queued`, `not-running`).
- **TypeScript and the Zig SDK.** Each session's inbox is one compare-and-swap log at the store scope `inbox/<id>`. `src/inbox/log.zig` reads it in both SDKs (`zeptos-inbox.wasm` in TypeScript).
- **SDK lease.** A lease row `{"lease":OWNER,"until":MS,"host":H,"pid":N,"open":[...]}` holds the lease until `MS`, and the owner appends a new one every third of `leaseMs` (default 30,000 ms). An `until` of 0 releases it (X4). A session takes the lease before it resumes its journal whenever its client has a durable store, or fails with `LeaseHeld`. `inbox: false` opts out.
- **SDK lease end.** A later lease row from another process ends the hold, and so does the owner's own clock once 3/4 of the term passed without a renewal, which leaves a quarter of the term as the margin for clock skew between hosts. The owner times its term on the monotonic clock with saturating arithmetic, so a wall clock step moves no deadline. It checks the lease before and after each journal append, and on loss it closes the session before its next operation. A process on the same machine (`host`, the Linux boot id and pid namespace) whose holder pid is dead takes the lease at once.
- **SDK residual window.** A paused owner (SIGSTOP, a suspended laptop, or a hidden browser tab, whose timers Chrome throttles to about one per minute) may hold a tool call past its lease. The next append fails the compare-and-set, so the late result never enters the journal, but the call's side effects may happen twice.
- **SDK log size.** The latest lease row lists the messages that wait, so a reader starts at it and never reads older rows. The owner drops settled messages from memory every 64. The rows stay in the store: one lease row per 10 s, about 8,640 per day of ownership.
- **SDK messages.** A message is a `{"msg":COMMAND}` row, numbered by its position. `{"claim":N}` and `{"withdraw":N}` rows race through the log's compare-and-swap, and the first row for `N` wins (X2). An `{"answer":N,"text":WORD}` row answers it.
- **SDK sender.** `Inbox.send` appends a message and waits for its answer. A sender never takes the lease. With the lease free it answers `unowned`, `withdrawn`, or `lost`, and its caller opens the session itself.

## Differences from the oracles

- **Files and `flock` in the native host, a renewed lease in the SDKs.** A local lock ends with its process, so it needs no renewal or expiry. The SDK inbox is a store log, so the owner renews its lease, and the lease expires.
- **An SDK sender does not serve its own message.** It answers `unowned`, `withdrawn`, or `lost`, since a sender holds only a `Client`, and opening a session needs the caller's options.
- **A cap on unclaimed messages.** Every engine buffer has a bound (AGENTS.md, Memory).

## Decisions (jxom, {{date:2026-11-19}})

- **A sender that finds no owner serves its message itself.** So `zeptos send` works whether another `zeptos` runs the session or none does.
- **`limits.inbox` defaults to 64**, the same as the tree's `limits.unread`.
- **`zeptos send` prints the answer and exits,** and does not stream the request's events. Streaming another process's events needs the event log that M6 adds.
