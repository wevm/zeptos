# fx golden: a 500, a 429, and an error chunk on the generic harness

Recorded on 2026-11-18 from fx (vercel-labs/fx, Apache-2.0) built at `1ed36dddc3dd25ccc94058116834dd34a07baee6` (pinned in `oracle.lock`), in an empty working directory, with a provider over the OpenAI Chat Completions protocol:

```sh
zeptos-mock script tests/fixtures/zeptos/generic-errors.json --record DIR
# HOME is an empty directory holding only .fx/settings.json:
# {"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:<port>/v1",
#   "auth":{"type":"bearer","env":"ZEPTOS_TEST_KEY"},"model_metadata":{"custom-chat":{"supports_tool_use":true}}}}}
HOME=<home> ZEPTOS_TEST_KEY=test-key fx ask --no-save --full-access --provider local --model custom-chat -- "ping"
```

fx sent the 500 and the 429 again, each after about 1 s, and printed `Partial`. On the error chunk it printed `fx: provider error` on stderr and exited 1, without a fourth request. Its stderr: `[notice] Gateway error · next try in 1s · attempt 1`, `[notice] Rate limited · next try in 1s · attempt 2`, then `⚠ Rate limited · provider error · stopped after 3 attempts`.

Each `req-N.json` holds the request body as fx sent it, keys in fx's order, the request's `content-type` and `accept` headers, its method, and its path, `/v1/chat/completions`. Each file writes the working directory as `<workdir>` and the home directory as `<home>`. Files: req-0 to req-2.

`tests/replay/replay.zig` (`canonicalGeneric`) compares zeptos's requests with these after naming machine facts on both sides. It names the turn context's `operating_system`, `shell_path`, `date_utc`, and `home_directory`, which belong to the machine and the day. zeptos writes the shell's basename and has no home directory to write.

It removes fx's web search, toolbox, and project instructions system messages, and its `toolbox`, `ask_user_question`, `web_fetch`, and `read_tool_result` tools. zeptos does not serve them. It also removes `full_output_handle` from each `shell` result, since zeptos does not write it, and the measured `duration_ms`.
