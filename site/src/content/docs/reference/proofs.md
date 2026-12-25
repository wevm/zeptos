# Proofs

Every stateful core in `src/core` has a proof packet under `spec/<module>/`. A packet holds numbered laws, a TLA+ spec that TLC checks, and a lab. The lab walks the Zig code along every edge of TLC's state graph. The packet also holds planted bugs that a check must catch:

| Module | Evidence |
| --- | --- |
| `src/core/turn.zig` | Model-checked (`spec/turn`), conformance-tested (28 states, 51 edges, 300 random walks), 5 of 5 code mutations caught, exhaustively tested over its reachable domain |
| `src/core/tools.zig` | Model-checked (`spec/tools`), conformance-tested (11,112 states, 50,012 edges), 7 of 7 code mutations caught |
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
