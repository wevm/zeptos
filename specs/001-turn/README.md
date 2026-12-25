# turn

One request's agent loop: send a model call, read the reply, run its tool calls, send again, and finish. The module decides and the engine acts. `src/core/turn.zig` is the pure `step`, and `Turn.tla` is its model.

Status: approved by jxom on {{date:2026-11-18}}, L9, L10, and L11 on {{date:2026-12-06}}, L5's test `scenario:structured-output` and the wider ASSUMEs on {{date:2026-12-07}}. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## What a turn does

- A turn starts `queued`. `start` sends the first model call.
- A reply with no tool calls holds the turn. The host answers the hold. An answer with nothing to report finishes the turn as `completed`. An answer with notices sends the next model call, which carries them to the model.
- A reply with tool calls waits for every call to report. When the last one reports, the turn sends the next model call.
- A turn sends at most `max_calls` model calls, `Limits.model_calls`, 500 by default. The call past the cap finishes the turn as `failed` with reason `model_calls`.
- A reply cut off by the output limit, or a stream failure, finishes the turn as `failed`. Retries belong to the `recovery` core, which reports `model_failed` only when it stops retrying.
- `cancel` finishes the turn as `cancelled` from any active state, `holding` included.
- A turn may ask for structured output: `start` carries a flag. The engine reports `output` when a pending tool call is a valid structured output, before that call's result. Once the last tool call reports, a turn with its output holds instead of sending a call.
- An empty hold answer can reach a turn that asks for structured output and has none. That answer sends one enforcement message, and the turn completes at the next empty answer, with or without the output.
- A turn may have Stop hooks: `start` carries a second flag. Where the turn would complete, it enters `stopping` and asks them. An answer that does not block completes the turn. A block sends the next model call, which carries the reason, up to `max_continues` times a turn.

## Laws

- **L1. A turn reaches exactly one terminal state, and stays there.** Inv `TerminalAbsorbing`. Mutation `spec:reopen`, `code:reopen_after_finish`. Test `lab:turn`.
- **L2. A turn sends no model call after cancel.** Inv `NoSendAfterCancel`. Mutation `spec:send_after_cancel`, `code:send_after_cancel`. Test `sim:engine`.
- **L3. A turn sends a model call only when no call is in flight and no tool call is pending.** Inv `OneCallAtATime`. Mutation `spec:send_with_pending_tools`, `code:send_on_first_tool_result`. Test `scenario:bash-parallel-order`.
- **L4. A turn sends at most `MaxCalls` model calls, and the call past the cap fails the turn.** Inv `BoundedCalls`. Mutation `spec:unbounded_calls`, `code:model_calls_ignored`. Test `scenario:turn-model-calls`.
- **L5. Every active turn can still finish, though the model calls tools in every reply.** Property `CanFinish` under weak fairness of the world's replies, tool results, and hold answers. Mutation `spec:lost_tool_result`, `code:drop_pending_count`. Test `scenario:structured-output`.
- **L6. A turn completes only after the host answers its hold with nothing to report, and a notice sends the next call.** Inv `CompletesAfterHold`. Mutation `spec:complete_without_hold`, `code:complete_without_hold`. Test `scenario:hello`.

- **L7. Once a tool call reported a valid structured output, its tool round sends no model call. The turn holds, and only a hold answer with notices or steers sends another.** Inv `NoCallAfterOutput`. Mutation `spec:call_after_output`, `code:call_after_output`. Test `scenario:structured-output`.
- **L8. A turn sends at most one enforcement message, only when it asks for structured output and has none.** Inv `OneEnforcement`. Mutation `spec:enforce_forever`, `code:enforce_forever`. Test `scenario:structured-output-enforce`.
- **L9. A turn whose host has Stop hooks completes only after they answer.** Inv `CompletesAfterStop`. Mutation `spec:complete_without_stop`, `code:complete_without_stop`. Test `scenario:hook-stop`.
- **L10. Stop hooks that block keep a turn going at most `MaxContinues` times, and the block past the cap completes it.** Inv `BoundedContinues`. Mutation `spec:continue_forever`, `code:continue_forever`. Test `scenario:hook-stop-cap`.

## Yield

Status: approved by jxom on {{date:2026-12-06}}.

- A host may ask the turn to yield. The journal (`specs/006-journal` J11) decides when a model call is a safe point, and `yield` then stops the turn before that call goes out. The turn stays open, sends nothing more in this process, and reports no end, so a restart continues it from the journal.
- **L11. A turn yields only at a planned model call after its first, with no call in flight and no tool call pending, and a yielded turn stays yielded and sends nothing.** Inv `YieldedQuiet`, and Property `YieldedStays`. Mutation `spec:yield_with_tools`, `code:yield_ignored`. Test `scenario:yield-resume`.
- **The code mutation.** The journal's own guard (J13) masks a turn that yields at its first call in every host, so `code:yield_ignored` plants the other wrong turn, one that never takes the yield.

## Turn cap (pending)

Status: approved by jxom on {{date:2026-12-07}}.

- **Why L4 returned.** On {{date:2026-11-25}} jxom dropped L4, the step limit, since no host set one, and `Turn.tla` bounded the world instead. The audit of {{date:2026-12-06}} showed that L5 then could not fail: a copy whose model called tools forever still passed `CanFinish`, because `CONSTRAINT StateBound` cut the endless loop.
- **The model.** The world now calls tools in every reply and has notices at every hold. `sent`, `continues`, and `enforcements` saturate one past their caps, so the state space stays finite with no constraint. `turn-mutation-unbounded-calls-live` drops the cap and checks only `CanFinish`, which TLC must reject.
- **The cap.** `Limits.model_calls` sets `max_calls`, 500 by default, pinned in `src/abi.golden`. The engine fails the turn with `run.failed` whose `error.code` is `model_calls`. Claude Code and Codex CLI set no cap by default, and Claude Code's `--max-turns` is the closest option.
- **Resume.** `sent` lives in the turn's state, which the journal does not store, so a resumed turn may send up to `max_calls` more calls, as the Stop hook cap restarts.

## Structured output (jxom, {{date:2026-12-05}})

- **The oracle.** Runs of the pinned Claude Code 2.1.325 against `zeptos-mock` show the following. With `--json-schema` it offers a `StructuredOutput` tool whose `input_schema` is the schema. A valid call ends the turn with no further model call. An invalid call receives an error result, and the turn goes on.
- **The oracle's enforcement.** A turn that ends without the call sends one `[structured-output-enforce]` message, and then ends.
- **Holding on the output keeps L6.** A valid output holds the turn, so the hold still decides. An empty answer completes the turn without another call, as Claude Code does.
- **A notice or a steer after the output sends the next call.** `specs/004-queue` Q5 forbids completing with a pending steer, and Claude Code shows no behavior for that case.
- **The enforcement call follows the closed queue.** The enforcement call follows a hold whose answer closed steer acceptance, so a steer sent during it stays queued for its own turn.

## Stop hooks (jxom, {{date:2026-12-06}})

- **The oracle.** Claude Code 2.1.337 runs Stop hooks where a turn would end. A hook that blocks sends its reason to the model as a `Stop hook feedback` reminder and the turn goes on. A hook that always blocked produced 9 Stop hook calls and 9 model calls in a run of the pinned binary over its SDK control protocol, then the turn ended. `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` sets that cap, 8 by default.
- **Asking after the hold keeps L6.** The Stop hooks run after the host answered the hold with nothing to report and after L8's enforcement, so a notice or a steer still sends the next call first.
- **The cap restarts on resume.** `continues` lives in the turn's state and the journal does not store it, so a turn resumed after a crash may continue up to eight more times. `Turn.tla` models one process.
- **The model bounds the cap.** `MaxContinues` is 2 in every config, so TLC explores the cap and the block past it. The lab sets `max_continues` to the same bound.

