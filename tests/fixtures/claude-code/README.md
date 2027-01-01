# Claude Code sessions recorded over stream-json

`zeptos-mock claude FIXTURE ARGS...` replays these files as the `claude` program (`tools/mock/claude.zig`). Each file is a recording of Claude Code 2.1.337, the `claude-code` pin in `oracle.lock`, driven by the zeptos Claude Code provider (`bindings/zig/sdk/claude_code.zig`) and answering from `zeptos-mock script` with a stand-in API key, so no recording reached a model provider or cost anything. A proxy between the provider and `claude` wrote each line in the order it read it. No line was edited after the recording.

Each file holds a header line with the Claude Code version, then one `spawn` line per process with its arguments, then `{"from":"sdk"|"claude","message":...}` lines.

| File | Session | Model answers |
| --- | --- | --- |
| `turns.jsonl` | Four turns on `claude-opus-5-5`: a held Bash call (`echo hi`), a text turn, a Bash call (`sleep 5`) canceled while it runs, and a turn after the cancel, whose message starts with the interrupted note | A scripted `zeptos-mock script` fixture of five answers |
| `example.jsonl` | `examples/claude_code.zig ping`: a probe, then one turn on the session's default model | `anthropic/hello.json` |
| `background-hold.jsonl` | One turn on `claude-opus-5-5` that starts `sleep 30; echo late` in the background and answers `Waiting.`, so the request holds in the engine until a cancel through the inbox | `zeptos/bash-background-hold.json` with the tool named `mcp__zeptos__Bash` |
| `resume.jsonl` | Two text turns on `claude-opus-5-5` with the process stopped between them (`ClaudeCode.stop`), so the second starts with `--resume` | Two scripted text answers |
| `probe-ready.jsonl` | `claude_code.probe` with an API key in the environment, which Claude Code reports as signed in | None: the probe sends only `initialize` |
| `probe-signed-out.jsonl` | `claude_code.probe` with no login and no key | None |
| `api-error.jsonl` | One turn whose model call fails with HTTP 400 `invalid_request_error` | One 400 answer |
| `overloaded.jsonl` | One turn whose model call fails with HTTP 529 `overloaded_error`, recorded with `CLAUDE_CODE_MAX_RETRIES=0` so Claude Code reports it without its own retries | One 529 answer |

The replay maps the ids the host draws at random to the recording's: each control request's id, each message's uuid, the transcript id in `--session-id` and `--resume`, and a background task's id, which the workspace draws.

Paths such as `/tmp/run.oc1z/home/.claude/...` in `claude` lines are the recording machine's and replay as they are.
