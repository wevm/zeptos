# Overview

zeptos runs coding agents from TypeScript, Zig, Swift or the command line. One session holds a conversation, its tool calls and the work that survives a restart.

## Start here

- [Install zeptos](/docs/introduction/install) for an app or the terminal.
- [Run a first turn](/docs/introduction/usage) and stream the answer.
- [Open the playground](/docs/introduction/playground) to watch an agent work.
- [Use the command line](/docs/reference/command-line) to run a task in a project.

## Build an agent

- **Sessions:** [Queue a request](/docs/sessions/requests), [save the log](/docs/sessions/session-logs) and [resume after a restart](/docs/sessions/resume).
- **Models:** [Choose a provider](/docs/models/providers) or [run a local model](/docs/models/local-models).
- **Tools:** [Open a workspace](/docs/tools/workspaces), [add a tool](/docs/tools/host-tools-and-permissions) or [run tools remotely](/docs/tools/remote-hands).
- **Agents:** [Delegate a task](/docs/agents/agent-tree), [keep the conversation](/docs/agents/child-sessions) and [route the result](/docs/agents/completion-routing).

## Read the source

The SDKs share one engine, written in Blood. Each host handles its own network, files and processes. For exact signatures and defaults, open the [TypeScript](https://github.com/wevm/zeptos/tree/main/bindings/ts/src), [Zig](https://github.com/wevm/zeptos/tree/main/bindings/zig/sdk) or [Swift](https://github.com/wevm/zeptos/tree/main/bindings/swift/Sources/Zeptos) source on GitHub.
