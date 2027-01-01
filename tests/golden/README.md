# Recorded requests of zeptos

Each directory holds the requests `zeptos` sent in one replay case, after the canonicalization in `tests/replay/replay.zig` (`canonical` for the claude harness, `canonicalCodex` for the codex, grok, and gemini harnesses, and `canonicalGeneric` for the generic harness). `zig build replay` runs each case again and requires the same requests, so a change to what `zeptos` sends shows up as a diff here.

The prompts and tool definitions inside these requests come from Claude Code and Codex CLI, and the generic harness sends Codex CLI's over Chat Completions, through the files `zig build capture` writes into `src/core/harness` (`src/core/harness/claude/README.md`, `src/core/harness/codex/README.md`). The rest of each request is zeptos's own shape for that harness. The `grok-*` requests hold zeptos's own texts (`src/core/harness/grok/README.md`), and the `gemini-*` ones too (`src/core/harness/gemini/README.md`).

## Record the goldens

The run writes every golden from the requests `zeptos` sends, then compares as usual.

```sh
# Record every golden from the current zeptos, then review the diff like code
ZEPTOS_REPLAY_UPDATE=1 zig build replay
git diff --stat tests/golden
```

Each file holds the request's method, path, and headers without `host` and `content-length`, with session and turn ids written `<session>`. Its body is the canonical form, with machine facts, ids, and paths named (`<workdir>`, `<machine>`, `<task>`, `<session>`, `<id-N>`).

A subscription request also keeps `raw`, its body byte for byte with only those facts named. An agent case holds every session's requests one session after another, each with `metadata.user_id` naming its session `s<K>`.

Record goldens only for an intended change to what `zeptos` sends. A golden that changes for no stated reason is a bug in `zeptos` or in the canonicalization.

## Exchanges of the hand protocol

The `hand-*` directories hold hand protocol exchanges, not model requests. `frames.jsonl` holds each frame in the order the brain and the hand sent it. A `<name>.steps.jsonl` file holds the frames a test sends to a hand, and `<name>.replies.jsonl` the replies it requires, after the normalizations `bindings/zig/host/hand_server.zig` names (`nameTasks`, `probe`).

The native hand server and the TypeScript one (`bindings/ts/src/hand/HandServer.test.ts`) must answer each step with its recorded reply. The catalog frames hold `src/hand/tools.json`.

`claude-direct-bash-limit/req-3.json` holds the notices of two background commands, one stopped at its time limit. Replay does not run that case, since a command that ends within milliseconds races the tool round. The host tests read its notices instead.
