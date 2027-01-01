# Examples run against zeptos-mock in every build

Each example is a Zig program on the `zeptos` module (`bindings/zig/sdk`), imported by the name a dependent package uses.

`zig build examples` builds them into `zig-out/bin` and runs each against `zeptos-mock` replaying a recorded exchange (`tools/examples.zig`), and `zig build verify` does too. The TypeScript examples in [`bindings/ts/examples`](../bindings/ts/examples) run the same fixtures in `pnpm test`. Each `zig` block of the root README is lines of one of these programs, which `zig build tidy` checks.

| Example | What it shows | TypeScript |
| --- | --- | --- |
| [ping.zig](./ping.zig) | One session and one prompt, with the answer streamed to stdout: the README's Zig usage | [ping.ts](../bindings/ts/examples/ping.ts) |
| [basic.zig](./basic.zig) | A coding agent with the workspace plugin. It takes `-m MODEL PROMPT` and prints the answer, as `zeptos exec` does | [basic.ts](../bindings/ts/examples/basic.ts) |
| [providers.zig](./providers.zig) | `anthropic`, `openai`, `openaiCompatible`, `ollama`, `xai`, `google`, and `from`, each with its harness, and the `plain` harness | [providers.ts](../bindings/ts/examples/providers.ts) |
| [vendors.zig](./vendors.zig) | A vendor of `zeptos.providers`, and one `Provider.define` adds as data | [vendors.ts](../bindings/ts/examples/vendors.ts) |
| [tools.zig](./tools.zig) | A host tool, and a permit in `ask` mode | [tools.ts](../bindings/ts/examples/tools.ts) |
| [plugin.zig](./plugin.zig) | A plugin of the host's own, with a tool and state behind its `run` context | [plugin.ts](../bindings/ts/examples/plugin.ts) |
| [stream.zig](./stream.zig) | Deltas live with seq 0, with the stream plugin and its tool input | [stream.ts](../bindings/ts/examples/stream.ts) |
| [background.zig](./background.zig) | Bash commands in the background and their notices | [background.ts](../bindings/ts/examples/background.ts) |
| [rules.zig](./rules.zig) | A session that reads a repository's `AGENTS.md`, `CLAUDE.md`, and skills | [rules.ts](../bindings/ts/examples/rules.ts) |
| [parallel.zig](./parallel.zig) | A reply's tool calls run together with `parallel_tools` | [parallel.ts](../bindings/ts/examples/parallel.ts) |
| [cost.zig](./cost.zig) | What a request cost at list price | [cost.ts](../bindings/ts/examples/cost.ts) |
| [event_times.zig](./event_times.zig) | How long a turn took, from the time on its stored events | [event-times.ts](../bindings/ts/examples/event-times.ts) |
| [retries.zig](./retries.zig) | A failed model call sent again after a wait | [retries.ts](../bindings/ts/examples/retries.ts) |
| [attachments.zig](./attachments.zig) | A PNG or a PDF sent with a prompt, and its digest in `input.accepted` | [attachments.ts](../bindings/ts/examples/attachments.ts) |
| [queue.zig](./queue.zig) | A prompt queued behind the running request, or steered into it | [queue.ts](../bindings/ts/examples/queue.ts) |
| [resume.zig](./resume.zig) | A session reopened on its store after a crash, with the cut tool call interrupted | [resume.ts](../bindings/ts/examples/resume.ts) |
| [sqlite.zig](./sqlite.zig) | A session in a SQLite file with `store.Sqlite`, resumed by a new connection and client | [sqlite.ts](../bindings/ts/examples/sqlite.ts) |
| [trajectory.zig](./trajectory.zig) | A session written as a Harbor ATIF trajectory with `plugins.trajectory`, as `zeptos exec --trajectory` writes one | [trajectory.ts](../bindings/ts/examples/trajectory.ts) |
| [compact.zig](./compact.zig) | Compaction on demand, `busy` while a request runs | [compact.ts](../bindings/ts/examples/compact.ts) |
| [effort.zig](./effort.zig) | A session's reasoning effort in place of the model's default | [effort.ts](../bindings/ts/examples/effort.ts) |
| [structured_output.zig](./structured_output.zig) | Answers that follow a JSON Schema, read as `output` | [structured-output.ts](../bindings/ts/examples/structured-output.ts) |
| [switch.zig](./switch.zig) | A model switched while a request runs, which the queued request starts on | [switch.ts](../bindings/ts/examples/switch.ts) |
| [agents.zig](./agents.zig) | An agent tree: the model starts a child, and the host lists it | [agents.ts](../bindings/ts/examples/agents.ts) |
| [mixed_agents.zig](./mixed_agents.zig) | A Claude session with an agent on GPT, each on its own provider and key | [mixed-agents.ts](../bindings/ts/examples/mixed-agents.ts) |
| [labels.zig](./labels.zig) | Agents that the model labels as it starts them, and their labels in the tree | [labels.ts](../bindings/ts/examples/labels.ts) |
| [relatives.zig](./relatives.zig) | Relative addressing: `"parent"` and kinship filters in an agent tree | [relatives.ts](../bindings/ts/examples/relatives.ts) |
| [messages.zig](./messages.zig) | The host sends one agent a prompt, and reads each agent's events | [messages.ts](../bindings/ts/examples/messages.ts) |
| [drives.zig](./drives.zig) | `max_drives`: one agent runs at a time, the next in arrival order | [drives.ts](../bindings/ts/examples/drives.ts) |
| [inbox.zig](./inbox.zig) | A session's inbox and lease in a shared store through `client.inbox()`, as `zeptos send` reaches `zeptos exec` | [inbox.ts](../bindings/ts/examples/inbox.ts) |
| [server.zig](./server.zig) | The server of a user's devices, with their sessions in Postgres | [shared-server.ts](../bindings/ts/examples/shared-server.ts) |
| [mount.zig](./mount.zig) | A program that serves sessions beside its own routes, and names the client of each | [mount.ts](../bindings/ts/examples/mount.ts) |
| [shared_files.zig](./shared_files.zig) | A file sent from one device and read on another | [shared-files.ts](../bindings/ts/examples/shared-files.ts) |
| [shared_agents.zig](./shared_agents.zig) | A model switched and an agent prompted from a device, which follows the agent | [shared-agents.ts](../bindings/ts/examples/shared-agents.ts) |
| [stop.zig](./stop.zig) | A turn that the host ends itself, without a note to the model | [stop.ts](../bindings/ts/examples/stop.ts) |
| [take_back.zig](./take_back.zig) | A prompt taken back offline, before the device sent it | [take-back.ts](../bindings/ts/examples/take-back.ts) |
| [code_mode.zig](./code_mode.zig) | Code Mode: the model calls its tools, the host's `weather` among them, from a JavaScript cell, which runs in a Zembed sandbox | [code-mode.ts](../bindings/ts/examples/code-mode.ts) |
| [sandbox.zig](./sandbox.zig) | The brain's sandbox: a cell's files, shell, and Python, with `perl build.pl` delegated to the workspace over a scratch copy | [sandbox.ts](../bindings/ts/examples/sandbox.ts) |
| [hand.zig](./hand.zig) | The codex harness's tool calls on a hand over stdio, as `zeptos exec --hand` | [hand.ts](../bindings/ts/examples/hand.ts) |
| [run_on_hand.zig](./run_on_hand.zig) | Two hands in one session, with heavy commands sent to the larger one | [run-on-hand.ts](../bindings/ts/examples/run-on-hand.ts) |
| [hand.zig](./hand.zig) `--switch` | A session that overrides its default hand for one turn | [hand-switch.ts](../bindings/ts/examples/hand-switch.ts) |
| [hand.zig](./hand.zig) `--agents` | A hand for each agent, named by the agent's session | [hand-agents.ts](../bindings/ts/examples/hand-agents.ts) |
| [plan.zig](./plan.zig) | A Claude subscription login in place of an API key | [plan.ts](../bindings/ts/examples/plan.ts) |
| [local.zig](./local.zig) | A session on a local model through `zeptos-sim`, with a 429 queued at `/zeptos-sim/queue` first | [local.ts](../bindings/ts/examples/local.ts) |

```sh
# one turn against a recorded exchange
zig build examples
sleep 600 | zig-out/bin/zeptos-mock replay tests/fixtures/anthropic/tool.json &   # prints {"port":N}
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N zig-out/bin/tools "What is the weather in Paris?"
```
