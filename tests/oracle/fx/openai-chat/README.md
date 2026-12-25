# fx Chat Completions goldens

Outputs of fx's own Chat Completions code at vercel-labs/fx `1ed36dddc3dd25ccc94058116834dd34a07baee6`, the pin in `oracle.lock`. `tests/openai_chat.zig` compares zeptos's reducer and writer with them.

- **`reducer/<name>.txt`** is fx's reply for `tests/fixtures/openai-chat/<name>.sse`. Each body goes through fx's SSE framing (`src/gateway/sse.zig` `Reader`) and `chat_completions_protocol.Reducer` in the loop of `consume_stream` (`src/gateway/chat_completions_protocol.zig:999-1031`). Every data event goes to `accept`, the loop stops at `[DONE]` and calls `finish`, and input that ends first is `error IncompleteStream at end`.
  - Event numbers start at 1 and count `[DONE]`. A text or reasoning delta is a line with its event number.
  - `finish` adds the calls, the finish reason, the usage, the generation id, and the reasoning replay state.
  - The request that `Reducer.init` takes is model `gpt-4.1-mini`, one user message, and tool choice `auto`.
- **`writer/<name>.json`** is `build_request` for one conversation. The conversations and options are those in `conversations` in `tests/openai_chat.zig`, which names fx's options beside each. Tool schemas go through `tools.selected_dynamic` and contain no numbers, since fx writes a parsed `std.json.Value` back out.

## Record

The harness is one Zig file that imports fx's source. A Zig module imports only files under its root's directory, so the script copies it into fx's `src/`, runs it, and removes it. The harness lives outside the tree, at `.amp/in/orb-backup/fx-harness/` in the orb that recorded these files.

```sh
# From a checkout of fx at the pin, with Zig 0.17.1
git -C /tmp/research/fx rev-parse HEAD   # 1ed36dddc3dd25ccc94058116834dd34a07baee6
sh .amp/in/orb-backup/fx-harness/run.sh /tmp/research/fx "$PWD"
```

## Normalizations

`tests/openai_chat.zig` lists the mapping it applies before comparing. The golden files are fx's bytes and are never edited.
