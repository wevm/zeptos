# follow

A session that several devices share. Each device keeps a local copy and shows the user's input at once, and one remote store holds the truth.

`src/core/follow.zig` is the pure `step` of one device, and `Follow.tla` models it with the brain, the store, and the server around it. The lease, the claims, and the answers stay `specs/008-inbox`'s.

Status: approved by jxom on 23 December 2026. Every host drives this core through `src/remote/device.zig`: TypeScript in `internal/Follow.ts`, Zig in `src/sdk/follow.zig`, and Swift in `Follow.swift`.

## The design

- **One brain at a time.** The brain is the process that holds the session's lease: a device with providers, or a fallback the server runs. Every other device follows.
- **An input shows at once.** The device writes the input to its own pending list, shows it, and then sends it to the inbox.
- **Three remote logs.** Devices append to the inbox. Only the brain appends to the journal and the event log, and each append names its lease as a fence.
- **The copy grows from the log alone.** A device reads the event log into its copy, also when the device is the brain.
- **An input leaves the pending list with two facts.** The brain answered it, so the journal holds it. The copy names it, so the user still sees it.
- **One input is on its way at a time.** The next one leaves once the brain answered the one before, which takes a journal append and not a whole turn.
- **A lost input is sent again under its request id.** The journal answers a request it holds with `existing`, so a resend never runs twice.
- **A device that is the brain skips the inbox.** It admits its own input into the journal, unless an earlier input of its own is still on its way.

## The model

Devices `1..D` send inputs `1..N`. An input is `none`, `pending`, `done`, `refused`, or `full`. `at` is the message that carries it, and `ack` means the device knows the journal holds it. Both live in memory, so a crash forgets them.

The remote store is the inbox, the journal, the log, and one lease with a term. `clean` holds when the last holder released the lease. `ran` counts the turns that ended. The fallback starts only after a wake, from a new message or from a device that asks.

A slow network, an offline device, and a paused process are a delay between two steps, so they need no action. `Expire` ends a lease while its holder runs.

| Config | Bounds | Checks |
| --- | --- | --- |
| `follow` | 1 device that may be the brain, 2 inputs, 1 crash, 1 expiry | safety |
| `follow-server` | 1 device, fallback only, 2 inputs, 2 crashes | every law |
| `follow-lab`, `follow-tight`, `follow-pair` | small graphs with a refusal, an expiry, or 2 devices | every law, and the lab walks each edge |
| `follow-brains` | 2 devices that may both be the brain, 1 crash | safety |
| `follow-single` | 1 device, 1 input, 1 crash, 1 expiry, 1 refusal | every law |
| `follow-faults` (deep) | `follow` with a refusal | safety |
| `follow-pair-crash` (deep) | `follow-pair` with a crash | every law |
| `follow-wide` (deep) | 2 devices, 3 inputs, 1 crash | safety |

Four witnesses show that the design reaches its hard paths: a resend answered `existing`, a log row whose request the journal lacks, a brain that moves with an input open, and a direct admit.

## Laws

- **F1. Every input a device keeps ends: its copy shows it admitted, or it is refused.** Property `EveryInputEnds` under weak fairness of each step but a fault. Mutation `spec:never_resend`, `code:never_resend`. Test `sim:follow`.
- **F2. The journal admits an input at most once, whatever is sent again and whoever is the brain.** Inv `AdmittedOnce`. Mutation `spec:admit_again`, `code:admit_again`. Test `sim:follow`.
- **F3. The journal admits one device's inputs in the order the user sent them.** Inv `InOrder`. Mutation `spec:send_ahead`, `code:send_ahead`. Test `sim:follow`.
- **F4. An input leaves the pending list only once the device's copy shows it, so it never disappears.** Inv `NoGap`. Mutation `spec:drop_on_answer`, `code:drop_on_answer`. Test `sim:follow`.
- **F5. An input leaves the pending list as done only once the journal holds it, so no crash loses it.** Inv `NothingLost`. Mutation `spec:drop_on_row`, `code:drop_on_row`. Test `sim:follow`.
- **F6. A device's copy is a prefix of the remote log.** Inv `CopyIsPrefix`. Mutation `spec:copy_first`, `code:copy_past_gap`. Test `sim:follow`.
- **F7. An input reported as refused never runs.** Inv `RefusedNeverRuns`. Mutation `spec:trust_old`, `code:old_message`. Test `sim:follow`.
- **F8. A device keeps at most `limits.pending` inputs, and refuses the next one with `pending-full`.** Inv `PendingBounded`. Mutation `spec:no_cap`, `code:no_cap`. Test `lab:follow`.
- **F9. Every turn the journal admits ends, also when its brain stops after every device saw the request.** Property `TurnsEnd` under the fairness of F1. Mutation `spec:never_rescue`, `code:never_rescue`. Test `sim:follow`.

F1 and F9 assume that some device opens again. With every device closed, only the server can notice that a lease ended.

## What the laws ask of a host

- **Report `sent` from the inbox, not from the append.** An append may land after its reply is lost, so the device takes a message as sent once it reads the row back. The core ignores a message that an earlier process of the device sent, since the input may have run after that message was refused. The simulation found that case first (seed 7,196), and the planted `trust_old` keeps it in the model.
- **Ask for `next` only after a read to the inbox's end.** Otherwise the device sends an input again that a row it has not read already carries.
- **Read the answer and the claim's lease together.** A claim is lost once the lease that wrote it ended, which the device reads from the lease rows.
- **Release the lease only once every turn ended.** A lease that ended without a release tells the devices that a turn may be open (F9).
- **Check the term before each claim.** `Owner.poll` does. A holder that skips it can claim each resend forever.
- **Take a request as known from the journal, not from the log.** The engine emits `input.accepted` before the journal record lands, so after a crash the log may name a request that never ran. The planted `existing_from_log` loses that input.
- **Wake the fallback on a message, on request, and on a timer.** A server that sets a timer for the lease's deadline finishes a turn with every device closed.

## Limits

- **Wall clocks.** Lease deadlines compare the clocks of different machines. The owner's margin covers a skew of a quarter of the term. Past it two brains may run at once, and the fence still keeps F2 to F8.
- **Side effects.** A brain that sleeps past its lease may leave a tool call running while another brain resumes the turn. The late result never enters the journal, but the call's side effects may happen twice (`specs/008-inbox`, SDK residual window).
- **A store without a fence.** A store with only `append` and `read` fences each log alone. F2 needs `append_fenced`, or a store that offers the same check in one transaction.
- **Shown is not admitted.** A copy may name a request that the brain then refuses, or that a crash lost before the journal held it.

## The simulation

`src/sim/follow.zig` runs 1 to 3 devices and the fallback on the shipped `Follower`, core, `Owner`, inbox rows, and `Store.Memory`. Each device has its own disk, some run two processes on one disk, and each restart is a new process. Its `//!` comment lists the faults and the checks.

It goes past the model in these ways:

- Appends that land late, also after their writer crashed, and pushed rows that arrive twice, out of order, or never.
- Clocks that are off by up to an hour.
- Crashes between any two store calls, where the model crashes between its own steps.
- Two processes that share one device's pending list and copy, one of which holds the device's lease.
- Commands the server queues for a device, and attempts that arrive after their retry.

A turn in it is a wait and two rows. The HTTP server, the channels, and a real engine run in the host tests: `src/sdk/test.zig` (`shared session`), `bindings/ts/src/internal/Follow.test.ts` and `src/plugins/server.test.ts`, and `SharedTests.swift`. They kill a brain in the middle of a tool call and drop a device's network. `tests/replay/serve.zig` kills `zeptos serve` in the middle of a write.
