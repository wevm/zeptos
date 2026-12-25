# Specs

Start with the [Kernel overview](000-overview/README.md). Each chapter defines observable behavior,
the laws that constrain it and the checks that hold those laws. Its research paper explains the
choices and reports the evidence.

## The engine

- [000 · Kernel overview](000-overview/README.md) separates decisions from effects and names the rules every chapter shares.
- [001 · Turns](001-turn/README.md) alternates model calls with tool rounds until a reply asks for nothing.
- [002 · Tool calls](002-tools/README.md) orders, permits, overlaps and interrupts the calls of one reply.
- [003 · Retries](003-retry/README.md) bounds the attempts, the waits and the deadlines of one model call.
- [004 · Prompt queue](004-queue/README.md) orders the requests of a session and steers the running one.
- [005 · Compaction](005-compaction/README.md) replaces old history with a summary before the context window fills.
- [006 · Journal](006-journal/README.md) records intents before effects so a restart repeats none of them.
- [007 · Code Mode cells](007-cells/README.md) lets a script outlive the tool call that started it.
- [015 · Hooks](015-hooks/README.md) asks the host's callbacks around a turn and reads their verdicts back from the log.

## Around the engine

- [008 · Session inbox](008-inbox/README.md) keeps one owner per session and delivers commands from every other process.
- [009 · Shared sessions](009-follow/README.md) shows input at once on each device while one remote log holds the truth.
- [010 · Agent tree](010-tree/README.md) derives authority, completion and budget from fixed kinship.
- [011 · Remote hands](011-hands/README.md) runs a tool call on another machine at most once across lost connections.
- [012 · Delegated commands](012-delegate/README.md) sends a sandbox command to a hand and lands its file changes whole.
- [013 · Shared login](013-login/README.md) lets processes rotate one refresh token without spending it twice.
- [014 · Providers](014-providers/README.md) sends each vendor its own key and its own reasoning, and nobody else's.
- [016 · Journal file](016-checkpoints/README.md) keeps the journal on a drive through torn writes, power losses and flipped bits.
- [017 · Commands on another hand](017-offload/README.md) runs a command on another clone of the repository and brings its changes back.
- [018 · Streams](018-streams/README.md) reads replies and hand frames the same way however the network splits them.
- [019 · MCP servers](019-mcp/README.md) opens a server in its era and keeps each call's answer its own.
- [020 · Session server](020-server/README.md) finishes the sessions that no device finishes, and carries the devices' streams.

---

[Spec template](template.md)
