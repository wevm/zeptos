---
'zeptos': patch
---

Sent a session's first request about 12 ms sooner on Bun: only codex sessions read the time zone through `Intl`, the workspace module compiled while the first request went out, so a failure to open it surfaced at the first tool call, the engine compiled while the session read its store and configured its plugins, journal records encoded with `Uint8Array.prototype.toBase64` where the runtime has it, and every wasm module grew its memory in large steps over a 256 KB stack, so JavaScriptCore no longer collected garbage during a first turn.
