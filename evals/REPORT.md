# zeptos benchmark report

Measured rows for zeptos (`zeptos`) and fx on one machine, with the command behind each table. Every row is reproducible from a clean checkout with the tools that `tools/ci/install.sh` installs and the fx build that `oracle.lock` pins.

## Machine and builds

- **Machine.** Amp orb, Linux 6.1 x86_64, 4 vCPU. Measured on 2026-11-21 with no other benchmark running.
- **zeptos.** `main` at `ee47937`, ReleaseSafe, stripped, baseline CPU, as `zig build bench` builds it.
- **fx.** fx at `1ed36ddd`, `zig build -Doptimize=ReleaseSafe` with Zig 0.17.1.

## Size

| Binary | Bytes | Source |
| --- | --- | --- |
| `zeptos`, all three protocol families | 2,239,184 | `zig build bench` |
| `zeptos`, Anthropic only | 1,781,712 | `zig build bench` |
| `zeptos`, OpenAI Responses only | 1,707,984 | `zig build bench` |
| `zeptos`, Chat Completions only | 1,494,224 | `zig build bench` |
| `zeptos.wasm` | 287,161 | `zig build bench` |
| `fx` | 14,459,872, or 14,459,856 after `strip` | `ls -l` |

## Speed and memory

Median of 10 interleaved rounds after one warm-up each, with a 95% bootstrap interval. A turn is one `exec ping` against `zeptos-mock` replaying `tests/fixtures/anthropic/hello.json`. RSS is the peak resident set.

| Subject | Row | Median | 95% interval | RSS |
| --- | --- | --- | --- | --- |
| zeptos | startup (`--version`) | 0.54 ms | 0.48 to 0.70 ms | 928 KB |
| fx | startup (`--version`) | 1.77 ms | 1.70 to 2.00 ms | 3,020 KB |
| zeptos | one turn | 2.27 ms | 2.08 to 2.65 ms | 2,208 KB |
| zeptos | 500-step turn | 1,968.79 ms | 1,790.82 to 2,034.50 ms | 6,064 KB |
| zeptos | Codex turn with one `exec_command` | 6.47 ms | 6.17 to 7.11 ms | 3,268 KB |
| zeptos | turn on a cold `zeptos hand` | 11.20 ms | 10.43 to 13.43 ms | 3,432 KB |
| zeptos | turn on a warm `zeptos hand` | 7.55 ms | 7.18 to 8.71 ms | 3,536 KB |

fx has no turn row: its generic harness speaks Chat Completions, and the bench's turn fixture is a Messages reply.

```sh
# Size, startup, and one turn for zeptos and fx, after building fx at its pin
zig build bench -Drounds=10 -Dfx=/path/to/fx
```

## Agent outcomes

Each eval grades the answer, the files left behind, or a command's output, never the steps taken.

| Suite | Agent | Result | Source |
| --- | --- | --- | --- |
| `evals/workspace`, 17 cases and 7 controls, replayed | zeptos | 17 of 17 pass, 7 controls fail as planted | `zig build eval` |
| `evals/workspace`, replayed | `examples/basic` | 17 of 17 pass, 7 controls fail as planted | `zig build eval` |
| `evals/workspace`, live, qwen2.5:3b on Ollama | zeptos, fx's generic harness | 3 of 17 | `evals/results/2026-11-18-ollama-ab.md` |
| `evals/workspace`, live, qwen2.5:3b on Ollama | zeptos, codex harness | 4 of 17, Fisher p = 1.0 against the row above | `evals/results/2026-11-18-ollama-ab.md` |
| `terminal-bench-sample@2.0`, 10 tasks, 3 trials, live, Claude Opus 5.5 | zeptos, claude harness | 18 of 30, pass@3 0.95, pass^3 0.20 | `evals/results/2026-11-21-terminal-bench-sample.md` |
| `evals/tasks`, 6 Harbor tasks | oracle solutions | 6 of 6 | `harbor run --agent oracle` |
| `evals/tasks`, 6 Harbor tasks | no-op agent | 1 of 6, the impossible task, by design | `harbor run --agent nop` |

The replayed rows check the whole pipeline, not a model. The Terminal-Bench row is the one live frontier-model run. fx has no row there, since its generic harness speaks Chat Completions. `evals/README.md` lists the Harbor commands, and `zig build report` turns job directories into pass@k, pass^k, and a Fisher test per task.

```sh
# The replayed evals, free
zig build eval
# Harbor's oracle and no-op agents on one task
uvx --from harbor==0.27.0 harbor run --path evals/tasks/write-greeting --agent oracle
```
