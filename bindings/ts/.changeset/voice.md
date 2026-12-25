---
'zeptos': patch
---

Added `Voice.create(session, { provider, voice })`, the `voice({ provider })` plugin's `session.voice.create`, and `gptLive()` and `gemini()` in `zeptos/voices`, which put a GPT-Live or Gemini Live voice in front of a session: it opened the vendor's session with `connect` (an SDP answer for GPT-Live, a one-use ephemeral token and socket URL for Gemini) through the voice provider's key or the client's provider of the vendor, relayed the server events through `receive`, `disconnected`, and `send`, handed each spoken request to the agent with `steer`, resolved each answer with `wait`, spoke it under its delegation, and resolved `close` once the voice ended.
