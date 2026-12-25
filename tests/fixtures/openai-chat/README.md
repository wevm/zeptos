# Chat Completions streams

The shared corpus for `src/core/protocol/openai_chat.zig` and fx's Chat Completions reducer. Each file is one SSE response body. `tests/openai_chat.zig` reduces every file and compares the result with fx's in `tests/oracle/fx/openai-chat/reducer`.

`tests/fixtures/openai` holds Responses API exchanges (`/v1/responses`), not Chat Completions, so this corpus holds none of them.

## Recorded

| File | Source |
| --- | --- |
| `chat-text.sse`, `chat-tool-call.sse`, `chat-length.sse`, `chat-json-schema.sse`, `chat-max-completion-tokens-ignored.sse` | vercel-labs/fx at `1ed36dddc3dd25ccc94058116834dd34a07baee6`, `tests/e2e/fixtures/custom-endpoint-captures/` (Apache-2.0). Recorded from Ollama 0.33.3 with `qwen2.5`, copied unedited. That directory's README lists each request. |
| `workers-ai-hello.sse` | Written for zeptos: a Workers AI stream of `Hello` and ` from zeptos.`, with usage on the finish chunk, as Cloudflare sends it. |

## Written for this corpus

Each stream below covers one edge case, written by hand rather than recorded. The chunk shapes follow the recorded files and the shapes fx's own tests use (`src/gateway/chat_completions_protocol.zig` at `1ed36ddd`).

| File | Case |
| --- | --- |
| `tool-arguments-split.sse` | One call whose arguments arrive in 5-byte deltas, plus an empty one |
| `tool-calls-interleaved.sse` | Three calls interleaved by index, two in one delta, names split across deltas |
| `usage-final-chunk.sse` | Usage only in a last chunk with no choices, with cached and reasoning details |
| `usage-every-chunk.sse` | Running usage on every chunk, then a final usage chunk |
| `usage-total-mismatch.sse` | `total_tokens` that is not the sum |
| `finish-length-partial-call.sse` | `finish_reason` `length` in the middle of a call's arguments |
| `finish-content-filter.sse` | `finish_reason` `content_filter` after some text |
| `finish-stop-with-call.sse`, `finish-tool-calls-without-call.sse` | Finish reasons that contradict the calls |
| `finish-unknown-reason.sse` | The legacy `function_call` finish reason |
| `finish-repeated-with-usage.sse` | A repeated finish chunk that carries the usage |
| `content-after-finish.sse` | Text in a chunk after the finish |
| `error-mid-stream.sse` | OpenAI's `error` object in place of a chunk |
| `error-with-choices.sse` | OpenRouter's `error` with a numeric code beside a choice |
| `empty-choices-before-finish.sse` | `choices: []` with no usage before the finish |
| `azure-prompt-filter-first.sse` | Azure OpenAI's first chunk, with `prompt_filter_results` and empty identities |
| `done-before-finish.sse` | `[DONE]` with no finish reason |
| `done-then-more.sse` | A chunk and bytes that are not JSON after `[DONE]` |
| `cut-before-done.sse`, `cut-mid-call.sse` | The body ends before `[DONE]` |
| `refusal.sse` | OpenAI's `refusal` field in pieces |
| `reasoning-fields.sse` | DeepSeek's `reasoning_content` and OpenRouter's `reasoning`, with nulls and empty strings |
| `reasoning-details.sse` | OpenRouter's `reasoning_details` with an opaque signature |
| `tool-id-changes.sse`, `tool-index-gap.sse`, `chunk-id-changes.sse` | Identities that change or never arrive |
| `malformed-json.sse` | A payload that is not JSON |
| `text-escapes.sse` | Escapes, multibyte UTF-8, and a surrogate pair in text |
| `sse-framing.sse` | CRLF line ends, comments, an event name, and a data field split over two lines |
