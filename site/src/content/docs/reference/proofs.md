# Proofs

Each stateful core in `src/core` has a numbered chapter in [`specs`](https://github.com/wevm/zeptos/blob/main/specs/README.md). The chapter defines the design and its laws, and holds a TLA+ model that TLC checks. A lab walks the Zig code along every edge of the model's state graph, and each law names a planted bug that a check must catch.

The parts without a state machine have checks of their own:

| Module | Evidence |
| --- | --- |
| `src/core/sse.zig` | Exhaustively tested (every split point of every recorded fixture, and byte at a time) |
| `src/core/harness/claude.zig` | Conformance-tested: requests equal the reviewed `claude-direct-ping` and `claude-direct-bash` goldens in `tests/golden` after canonicalization |
| `src/engine.zig`, `src/abi.zig` | Tested at every read size from 1 byte, zero allocations per streamed token, ABI pinned by `src/abi.golden` and comptime asserts |
| Replay | [Recorded cases](https://github.com/wevm/zeptos/blob/main/tests/replay/cases.json) exercise the engine and CLI. [Shared scenarios](https://github.com/wevm/zeptos/blob/main/tests/scenarios/scenarios.json) compare SDK transcripts. |

## Check a packet

With Java and `tla2tools.jar`, run TLC, walk the graph and plant each recorded bug. For example, check the agent tree from the repository root:

```sh
# Set TLA2TOOLS_JAR to the local jar path first.
zig build spec lab mutate -Dpackets=tree -Dtla2tools="$TLA2TOOLS_JAR"
```
