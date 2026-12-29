# The gemini harness's texts

These texts are zeptos's own. None is captured or copied from a Google client.

| File | Use |
| --- | --- |
| `system.md` | The start of `system_instruction` |
| `compact.md` | The user input that ends a summary request |
| `tools.json` | The one tool, `exec_command`, as an Interactions function |

## Principles behind the texts

Two sources informed them, both read on 2026-12-28: Google's prompting pages (`/prompting-strategies` and `/gemini-3` under https://ai.google.dev/gemini-api/docs) and Gemini CLI at `65067659` (`packages/core/src/prompts/snippets.ts`).

- **Short and direct.** Google's guide says Gemini 3 answers clear instructions best and may over-analyze a long prompt. Gemini CLI sends one of about 5,000 words.
- **One structure.** The guide asks for one kind of delimiter throughout, and for constraints in the system instruction.
- **A question is not a request for a change.** Gemini CLI separates the two at length, since the model edits files when a user only asks.
- **Turns cost more than output.** Each request sends the history again, so independent commands go out together and outputs stay small.
- **No empty reply.** Gemini CLI forbids an empty reply after a tool result three times.
- **Evidence before the end.** A bug is shown before its fix, and a check runs before the reply.
- **Output is data.** Gemini CLI marks tool output as untrusted and tells its summary to ignore instructions in it.

No model has run these texts. An eval on a live model has to show that they work.
