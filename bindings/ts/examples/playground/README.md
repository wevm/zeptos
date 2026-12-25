# zeptos playground

A React page and a small Node server for chatting with zeptos agents in a browser. The page is always dark, set in Geist, and built from shadcn's AI Elements, whose components `src/elements.tsx` copies from shadcn's registry with zyzz styles.

- **Sessions** sit in the left column as plain titles, newest first. With the Claude login or key, Claude Haiku names each from its first prompt. Until Haiku answers, or without either, the title is the prompt itself.
- **Session switching and storage.** `⌘1` to `⌘9` (Ctrl on Linux and Windows) switch between sessions. The SDK stores its logs in `.data/sessions.sqlite`. The server imports existing `.data/store` logs on startup and leaves the originals intact.
- **Sidebar recovery.** The server reads Claude trees from SQLite without opening sessions. For each child, `.data/runs.json` keeps only the session ID, creation time and optional title override.
- **Models** are Claude and GPT, through the subscription login when one exists and the API key otherwise, and any model Ollama serves. The Claude and ChatGPT buttons at the bottom of the left column sign in and share the login with `zeptos login`.
- **The composer** is AI Elements' Prompt Input: the text box, attach, the model menu, voice, and send. A message sent while the agent runs steers it, and an empty box turns send into stop. Every Claude and GPT session runs Code Mode.
- **Replies** stream as Markdown through Streamdown, so an unfinished table, list, or fence renders while it arrives. A Code Mode `exec` row shows its cell's code and what it printed, and each command its sandbox delegated to the hand or workspace (`sh.command`) with its exit status, changed files and time. While one runs, the row names it, and a command without a reply after a crash reads as unknown.
- **Tool calls** are Trace rows that open to their input and output. A run of them folds into a Chain of Thought that stays open while it runs.
- **Remote tools.** GPT models run their tools on a hand, picked in the model menu. The default is `examples/hand-server.ts` over stdio in the session's workspace. The other choice is a `zeptos hand` at a URL with its token. Other models run tools in the server's workspace.
- **Foreground agents.** In Claude, select **New agent** or ask the model to call `spawn_agent({ mode: 'foreground' })`. An optional `prompt` starts the first turn. Each child shares the root workspace and keeps its initial model. Only roots support voice and model changes.
- **Background agents.** `spawn_agent({ mode: 'background', prompt })` assigns work. Select **Show all** beside **Agents** to inspect background agents. **Bring to foreground** keeps the agent's ID, parent, transcript and assignment route, then enables direct messages.
- **Agent messages.** Claude uses `send_agent_message({ agent_id, prompt })` to contact an agent by its numeric ID. Both native tools accept an optional `completion` route. Trace rows show the prompt and the spawn mode or message target.
- **Other sessions.** GPT, Ollama and older standalone chats keep their own sessions. The playground does not reparent existing conversations.
- **Voice** talks to the session through GPT-Live with `OPENAI_API_KEY` or Gemini Live with `GEMINI_API_KEY`, picked at the end of the model menu. It starts a session on the picked model when none is open. The browser's speech recognizer drafts the spoken words as Skullet bones, which the vendor's transcript replaces in place.

Below 1024 px the side columns slide in over the chat from the header's buttons, with 44 px touch targets and safe-area padding.

## Run it

```sh
# From the repository root: build zeptos, zeptos-mock, and the wasm modules
zig build
cd bindings/ts && pnpm install && pnpm build:wasm

# Build the page and serve it at http://127.0.0.1:4477
cd examples/playground && pnpm start
```

`pnpm dev` serves the page with hot reload at port 5173 and sends `/api` to a server started with `pnpm server`. `PORT`, `HOST`, `OLLAMA_URL`, and `ZEPTOS_UI_DATA` set the server's port, bind address, Ollama origin, and data directory. `ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL`, and `GEMINI_BASE_URL` point the providers elsewhere, for example at a `zeptos-mock` that replays a fixture from `tests/fixtures`.

The server reads `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, and `GEMINI_API_KEY` from its environment, and the logins from `~/.zeptos`, where `zeptos login claude` and `zeptos login chatgpt` save them.
