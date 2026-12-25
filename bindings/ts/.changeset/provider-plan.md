---
'zeptos': patch
---

`anthropic()` and `openai()` took `plan`, a function that returned a subscription's credentials, so a session ran on a Claude subscription in Claude Code's request shape, or on a ChatGPT login against ChatGPT's Codex backend with the account named and the body as a zstd frame, as `zeptos` sends on a saved login. A workspace's `environment` took `arch`, which `workspace()` set to `process.arch`, so a Claude plan's `x-stainless-arch` named the machine instead of `x64`.
