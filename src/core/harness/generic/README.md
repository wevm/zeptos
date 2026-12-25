# fx's system prompt and tool definitions

These files are bytes fx sends to a model served over Chat Completions, from vercel-labs/fx at `1ed36dddc3dd25ccc94058116834dd34a07baee6` (the pin in `oracle.lock`). fx carries the Apache License 2.0, Copyright 2025 Vercel, Inc. This directory holds the files unmodified. The `generic` harness (`../generic.zig`) embeds them and changes them before it sends them: each pair of its `renamed` list puts zeptos's name in place of fx's. A test checks each sha256 below.

| File here | Source at `1ed36ddd` | sha256 |
| --- | --- | --- |
| `system_prompt.md` | `src/builtins/system_prompt.md`, fx's `gateway_system_prompt` (`src/builtins/context.zig:33`) | `354f1ec33e5f6af1821a789d9d386f5e5507dd98a209c12fd71d11142c4171ea` |
| `tools.json` | the `tools` array of `tests/oracle/fx/generic-ping/req-0.json` without `toolbox`, `ask_user_question`, `web_fetch`, and `read_tool_result` | `214dd8ba27f9d8c942ad706724dddcec38887a36861a3de6657007db10bbfd15` |

fx builds its tool definitions in code (`src/builtins/tools.zig`) and writes their schemas with `model_tool_schema.writeObjectSchema`, so `tools.json` holds them as fx serialized them on the wire, in its order: `read_file`, `glob_files`, `grep_files`, `edit_file`, `write_file`, `shell`.

The harness splits the array at compile time into the name, description, and parameters of each tool. It checks that no description needs an escape, so the writer sends the same bytes.
