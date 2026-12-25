---
'zeptos': patch
---

Added `attachments` to `session.send`: up to 20 PNG, JPEG, GIF, WebP, or PDF files as base64, which the model reads before the prompt's text. `input.accepted` names each file by its media type, name, and SHA-256.

```ts
await session.send({
  attachments: [{ data: png, mediaType: 'image/png' }],
  prompt: 'What is in this file?',
})
```
