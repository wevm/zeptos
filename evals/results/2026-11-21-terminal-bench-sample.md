# Terminal-Bench sample on 2026-11-21: zc passes 18 of 30 trials on Claude Opus 5.5

zc ran the 10 tasks of `terminal-bench-sample@2.0` on Harbor 0.27.0, 3 trials each, against the real Anthropic API with `claude-opus-5-5` at `medium` thinking. Approved by jxom with a $150 cap. zc ran at 913dd3a through `evals/harbor/zeptocode.py`, on its claude harness with direct tools.

## Outcomes: 18 of 30, pass@3 0.95, pass^3 0.20

| Task | zc |
| --- | --- |
| build-cython-ext | 3/3 |
| chess-best-move | 3/3 |
| configure-git-webserver | 0/3 |
| fix-code-vulnerability | 3/3 |
| log-summary-date-ranges | 3/3 |
| polyglot-c-py | 0/3 |
| qemu-alpine-ssh | 0/3 |
| qemu-startup | 0/3 |
| regex-log | 3/3 |
| sqlite-with-gcov | 3/3 |
| **all** | **18/30, pass@3 0.95, pass^3 0.20** |

zc took 9.4 steps and 193.6 s per trial on average. The mean time includes two qemu-alpine-ssh trials that hit the 900 s agent timeout.

## Failures grouped by root cause

- **Build artifact left behind (polyglot-c-py, 3 of 3).** Each zc run wrote a working polyglot, then ran the instruction's own `gcc ... -o /app/polyglot/cmain` to test it and left `cmain`. The verifier requires `main.py.c` alone in the directory (`Expected only main.py.c, found: ['cmain', 'main.py.c']`). The model chose to keep the file, not the engine.
- **Web server check after a push (configure-git-webserver, 3 of 3).** zc set up the repository and nginx, and the verifier's push-then-curl check printed no `TEST PASSED`.
- **Virtual machine tasks (qemu-startup and qemu-alpine-ssh, 6 of 6).** The orb exposes no `/dev/kvm`, so QEMU emulates without acceleration. Every trial failed, and two timed out. This is a hypothesis about the environment, not checked on a machine with KVM.

## Cost: $3.65 for zc's 30 trials

A metering proxy on the host forwarded every request to `api.anthropic.com` and refused requests once its ledger reached the cap. It priced each reply from its `usage` at Opus 5.5 list prices. Per million tokens, those are $4 input, $5 cache write, $0.20 cache read, and $20 output.

| Part | Requests | USD |
| --- | --- | --- |
| zc's 30 trials, with one $0.01 request from an aborted start, before a restart at lower concurrency | 281 | 3.65 |

The estimate given before the run was about $105 for typical trials. The tasks took 5 to 21 steps each, where the estimate assumed 40.

## Setup that changed the run

- **Base URL.** zc read `ZC_ANTHROPIC_BASE_URL=http://172.17.0.1:18090`.
- **Concurrency.** One trial at a time on a 4-CPU orb, with the seed soak stopped for the run.

```sh
# The metering proxy listens on the Docker bridge
export ZC_ANTHROPIC_BASE_URL=http://172.17.0.1:18090
PYTHONPATH=. uvx --from harbor==0.27.0 harbor run --path terminal-bench-sample --agent evals.harbor.zeptocode:Zeptocode -m anthropic/claude-opus-5-5 -o jobs --job-name tb-zc -n 1 -k 3
zig build report -- zc=jobs/tb-zc --k 3
```

## Raw output of `zig build report`

```text
| Task | Variant | Trials | Successes | Rate | pass@3 | pass^3 | Steps | Agent s | $ per success |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| build-cython-ext | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 20.7 | 196.2 | - |
| chess-best-move | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 11.3 | 115.0 | - |
| configure-git-webserver | zc | 3 | 0 | 0.00 | 0.00 | 0.00 | 10.0 | 149.0 | - |
| fix-code-vulnerability | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 5.0 | 12.7 | - |
| log-summary-date-ranges | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 5.3 | 17.8 | - |
| polyglot-c-py | zc | 3 | 0 | 0.00 | 0.00 | 0.00 | 5.3 | 88.8 | - |
| qemu-alpine-ssh | zc | 3 | 0 | 0.00 | 0.00 | 0.00 | 12.0 | 978.7 | - |
| qemu-startup | zc | 3 | 0 | 0.00 | 0.00 | 0.00 | 12.0 | 283.7 | - |
| regex-log | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 5.0 | 23.2 | - |
| sqlite-with-gcov | zc | 3 | 3 | 1.00 | 1.00 | 1.00 | 9.3 | 71.0 | - |
| all | zc | 30 | 18 | 0.60 | 0.95 | 0.20 | 9.4 | 193.6 | - |
```

The `$ per success` column is empty, since `zeptocode.py` reports tokens and no cost. The cost table above prices the trials from the proxy's ledger instead.
