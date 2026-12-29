# The grok harness's texts

These texts are zeptos's own. They were written after a study of Grok Build, xAI's coding agent, and copy none of its text. The harness (`../grok.zig`) embeds them.

| File | Use |
| --- | --- |
| `system-prompt.md` | The system message of every request |
| `tools.json` | The function tools, which the workspace serves as `Bash`, `Read`, and `Edit` |
| `compact-prompt.md` | The user message that ends a summary call |
| `summary-prefix.md` | The text before the summary in the message that replaces the summarized turns |

With `maxDepth` above 0, zeptos's agent tools (`../claude/agents.json`) follow `tools.json`. xAI refuses a tool with a property whose schema is `false`, so they go without the `if`, `then`, and `else` rules that hold some, and the tree checks those rules on each call. xAI also turns a string such as `1.10` into a number where a schema allows both, so `submit_result` offers it no number, boolean, or null, and the tree decodes a string that holds one.

The system message ends with the instructions of the session's MCP servers, then the rules and skills the host read, which are the files the `generic` harness reads (`src/workspace/rules.zig`).

## The reference

The source studied is [xai-org/grok-build](https://github.com/xai-org/grok-build) at `2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8`, synced on 2026-09-29, whose crates name version 1.0.45. The files read were the system prompt template, the terminal, read, and replace tools, the default toolset, the default models, the retry rules, and the compaction prompt.

The public source is older than the shipped client. On 2026-12-28 npm served `@xai-official/grok` 1.0.121, a later version than the source names. The harness here follows the public source and makes no claim to match the shipped client.

## The request

The request shape comes from xAI's documentation and its OpenAPI document (`https://docs.x.ai/openapi.json`, read on 2026-12-29). On 2026-12-29 the harness ran live turns, tools, resumes, and agent trees on `grok-4.7`, and `tests/fixtures/xai` holds a reply recorded then.
