# Chat Completions goldens

These files hold outputs of the reference Chat Completions implementation at the revision `THIRD_PARTY_NOTICES.md` names. `tests/openai_chat.zig` compares zeptos's reducer and writer with them.

- **`reducer/<name>.txt`** is the reference reply for `tests/fixtures/openai-chat/<name>.sse`. Each body goes through the reference SSE framing and Chat Completions reducer. Every data event goes to `accept`, the loop stops at `[DONE]` and calls `finish`, and input that ends first is `error IncompleteStream at end`.
  - Event numbers start at 1 and count `[DONE]`. A text or reasoning delta is a line with its event number.
  - `finish` adds the calls, the finish reason, the usage, the generation id, and the reasoning replay state.
  - The request that the reducer starts from is model `gpt-4.1-mini`, one user message, and tool choice `auto`.
- **`writer/<name>.json`** is the reference request body for one conversation. The conversations and options are those in `conversations` in `tests/openai_chat.zig`. Tool schemas contain no numbers, since the reference writer writes a parsed `std.json.Value` back out.

## Record

A Zig harness outside the tree imports the reference source at the pin, runs each stream and conversation, and writes these files. The orb that recorded them kept the harness in `.amp/in/orb-backup/`.

## Normalizations

`tests/openai_chat.zig` lists the mapping it applies before comparing. The golden files are the reference bytes and are never edited.
