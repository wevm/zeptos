# Events

Read one request’s events with `session.events(request)`. The iterator starts with the stored events and follows the request until it completes or fails.

## Follow a turn

- **Input:** `input.accepted` records the prompt. `run.started` marks the start of work. `run.steered` records a steer that joined the turn, and `input.blocked` one that a hook blocked.
- **Output:** `assistant.delta` carries text as it arrives. `assistant.message` holds the message. `tool.call` and `tool.result` pair a tool request with its outcome.
- **Recovery:** `model.attempt.retrying` announces a retry. `run.yielded` marks a safe pause. [Resume](/docs/sessions/resume) continues the turn.
- **Compaction:** `model.compaction.started` precedes `model.compaction.completed` or `model.compaction.failed`.
- **End:** `run.completed` or `run.failed` ends the request.

## Watch live output

Use [streaming](/docs/sessions/streaming) for transient text and `tool.input.delta`. Use [history](/docs/sessions/history) for committed events.

In TypeScript, a listener that throws emits an `error` without stopping other listeners. Registering one listener with both `once` and `on` leaves the `on` subscription active after the first event.
