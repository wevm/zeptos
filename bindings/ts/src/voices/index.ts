/**
 * zeptos/voices: the realtime voice vendors a voice speaks through, each passed as `provider` to
 * the `voice()` plugin or to `session.voice.create`.
 * @module
 */
/** Gemini Live, with its own Gemini key or the client's `google` provider. */
export { gemini } from './gemini.js'
/** GPT-Live, with its own OpenAI key or the client's `openai` provider. */
export { gptLive } from './gptLive.js'
