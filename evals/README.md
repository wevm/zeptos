# Evals grade what the agent leaves behind, against recorded answers by default

Each case in `workspace/cases.json` sends `exec` a prompt in a fresh directory with the case's files. It then grades the outcome: a substring of the answer, a file's contents, or a command's output. For example, `python3 hello.py` must print `hi`, so any correct program passes.

This follows the shape of Vercel's agent evals (https://vercel.com/blog/agent-evals): a task, an environment, and graders on the result rather than on the steps.

```sh
zig build eval                          # zeptos in Code Mode and direct, and examples/basic, against zeptos-mock, free, part of verify
zig build eval -Dlive                   # prints the estimate and stops
zig build eval -Dlive -Dyes -Dtrials=3  # paid, needs ANTHROPIC_API_KEY
```

- Mock runs check the whole pipeline (harness, engine, workspace tools, graders) on recorded model answers. Cases with `"expect": "fail"` replay wrong answers and must fail, so a grader that passes everything breaks the run.
- Mock runs grade `zeptos` twice. In Code Mode, its default, the mock replays `fixtures/code/`. There each reply's tool calls form one `exec` cell that makes the same calls in order and prints each result or error. With `--orchestration direct`, the mock replays `fixtures/`.
- `.amp/in/orb-backup/codefix.py` wrote `fixtures/code/` from `fixtures/`. In `bash-cwd` the second command changes to `pkg` itself, since a nested Bash call keeps no working directory.
- Mock runs also grade `examples/basic.zig`, an agent on the `zeptos` Zig SDK. It writes the same text output as `zeptos exec`, so the SDK passes or fails the cases `zeptos` does.
- Live runs report pass counts per case over the trials, and the first tool of each trial.
- `results/` keeps the results of live runs, one file per run, with the raw output.

## Harbor

`harbor/zeptos.py` is a Harbor agent that uploads a built `zeptos` into the task container, runs the instruction with `zeptos exec --ephemeral`, and keeps the ATIF trajectory `zeptos exec --trajectory` writes.

`tasks/` holds Harbor tasks, each with an instruction, an environment, a verifier in `tests/test.sh`, and a known-good `solution/solve.sh`. Each verifier writes one 0 or 1 per constraint to `reward.json` and `reward`, which is 1 only when every constraint holds. `impossible-preimage` asks for something no agent can do, so an untouched workspace passes.

`three-modules` is three independent pieces, for runs at `--ak max_depth=0` and `--ak max_depth=2`, both with `--ak orchestration=direct`, since a tree runs direct tool calls.

```sh
# The verifier passes the known-good solution and fails an agent that does nothing
uvx --from harbor==0.27.0 harbor run --path evals/tasks/write-greeting --agent oracle
uvx --from harbor==0.27.0 harbor run --path evals/tasks/write-greeting --agent nop
# zeptos against a model, with the provider's key and base URL from this environment
PYTHONPATH=. uvx --from harbor==0.27.0 harbor run --path evals/tasks/write-greeting --agent evals.harbor.zeptos:Zeptos -m anthropic/claude-opus-5-5
# The same agent with an agent tree two levels deep, direct as a tree runs
PYTHONPATH=. uvx --from harbor==0.27.0 harbor run --path evals/tasks/three-modules --agent evals.harbor.zeptos:Zeptos -m anthropic/claude-opus-5-5 --ak max_depth=2 --ak orchestration=direct
```

`harbor/zeptos_external.py` runs the brain on the host instead. `zeptos exec --hand` starts `zeptos hand --stdio` in the trial container with `docker exec -i`. Tool calls run in the container, while the provider key and the model traffic stay on the host. It serves `openai/` models, since `--hand` needs the codex harness:

```sh
# brain on the host, hand in the container, against zeptos-mock on loopback
PYTHONPATH=. uvx --from harbor==0.27.0 harbor run --path evals/tasks/write-greeting --agent evals.harbor.zeptos_external:ZeptosExternal -m openai/gpt-6.1-sol
```

`REPORT.md` holds the measured rows for zeptos and fx, each with its command.

`report.zig` reads the job directories Harbor writes, one per variant. It prints a Markdown table per task and variant: trials, successes, pass@k, pass^k, mean steps, agent time, and cost per success. It then compares the first variant with each other one, task by task, with a two-sided Fisher exact test:

```sh
# zeptos in Code Mode against direct orchestration, pass@3 and pass^3
zig build report -- code=jobs/code direct=jobs/direct --k 3
```

- Harbor 0.27.0 runs each trial in Docker and needs `docker compose`. `ZEPTOS_BINARY` names the `zeptos` to upload, `zig-out/bin/zeptos` by default.
- Against zeptos-mock, the container reaches the mock through a bridge on the host, since zeptos-mock binds 127.0.0.1 only: run `socat TCP-LISTEN:18080,bind=0.0.0.0,fork TCP:127.0.0.1:N` and set `ZEPTOS_ANTHROPIC_BASE_URL=http://<host>:18080`.
