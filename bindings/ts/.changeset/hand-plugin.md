---
'zeptos': patch
---

Added the Node-only `hand({ url, token } | { command })` plugin, which ran a codex session's tool calls on a hand such as `zeptos hand` over a WebSocket or a command's stdio.

Fixed `hand()` failing every tool call after a session's first turn: the reply to the turn's `CancelTurn` broke the connection. A dropped hand connection was dialed again for 30 s and its call resumed there, so the call ran at most once, and each reply was acked so the hand freed it.

A Code Mode cell on a hand called the session's plugin tools back through the brain, which ran them, so a session with plugin tools ran its cells on the hand. A workspace's `run` received those tools as `tools` on a cell call.

Fixed a hand connection that dropped after its session was disposed, such as when the host then stopped its `HandServer`, being dialed again for 30 s and holding the process open.

`hand()` ran a claude session too: its Read, Edit, Write, Bash, and TaskStop calls and its Code Mode cells ran on the hand. A claude session with `maxDepth` ran its cells beside the brain, which served the agent tools, and every agent's tool calls on the hand.

Fixed a session reading, as its own tool call's output, a reply the hand had kept for an earlier session's call whose ack was lost: each hand connection started its request ids at 1, and now starts them at a random id.

`HandServer` kept every unacked reply for its whole life, and now keeps at most 256 replies and 16 MiB of them, answering a dropped one's id with an error that its outcome is unknown.

Added named `hand()` plugins, a session default via `session.create({ hand })`, and a one-turn override via `session.send({ hand })`.

Added hand inheritance for Claude subagents for the lifetime of each child.
