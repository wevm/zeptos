# Playground

Run the playground locally to chat with agents, inspect tool calls and switch between conversations. The Node server saves sessions in SQLite.

## Start the server

Use Zig 0.17.1, Binaryen’s `wasm-opt`, Node and pnpm. From the [repository](https://github.com/wevm/zeptos) root:

```sh
# Build the native tools and WebAssembly modules, then serve the chat app.
zig build
cd bindings/ts && pnpm install && pnpm build:wasm
cd examples/playground && pnpm start
```

Open `http://127.0.0.1:4477`. Sign in to Claude or ChatGPT, or pick a model from Ollama. The server also reads provider keys from its environment at startup.

## Inspect a turn

Send a prompt and expand a tool row to inspect its input and output. Claude and GPT run [Code Mode](/docs/tools/code-mode). GPT runs tools on the [hand](/docs/tools/remote-hands) in the model menu. Send another prompt during a turn to steer it.

## Follow a child

1. In a Claude session, choose **New agent** to open a foreground conversation. Children share the root workspace and keep their initial model.
2. Ask Claude to delegate a background task. Choose **Show all** beside **Agents** to inspect its read-only transcript.
3. Choose **Bring to foreground** to send prompts directly. The child keeps its ID, parent, history and pending completion route.

Only roots support model changes and voice. The [playground source](https://github.com/wevm/zeptos/tree/main/bindings/ts/examples/playground) includes server settings and storage paths.
