# Command line

`zeptos` is the native host. It reads `ZEPTOS_ANTHROPIC_API_KEY` or `ANTHROPIC_API_KEY`, and `ZEPTOS_ANTHROPIC_BASE_URL` or `ANTHROPIC_BASE_URL`. The command was `zc` before 0.0.7, and each `ZC_` variable still applies when its `ZEPTOS_` name is unset:

```sh
# Choose a model, permission policy and output format.
zeptos exec \
  --model claude-haiku-5-5 \
  --max-tokens 8192 \
  --effort high \
  --harness plain --system 'Answer in one paragraph.' \
  --permission-mode ask \
  --parallel-tools \
  --json \
  'Why is the header broken?'
```

`--trajectory FILE` writes the session as an ATIF trajectory, `--provider NAME` routes `-m` through the providers, and `--resume ID` continues a saved session:

```sh
# Keep a trajectory, run a local model, then follow up in the same session
zeptos exec --trajectory trajectory.json 'Fix the failing test'
zeptos exec --provider ollama -m qwen2.5:0.5b 'Which files are here?'
zeptos exec --resume SESSION 'Now fix the first one'
```

Without an API key, `zeptos` sends requests on a subscription that `zeptos login` saves in `~/.zeptos`. Every `zeptos` of one user and the `login()` plugin share it, and one process refreshes it at a time:

```sh
# Sign in to Claude and run a turn, then sign in to ChatGPT and run one on the codex harness
zeptos login claude
zeptos exec 'Fix the failing test'
zeptos login chatgpt
zeptos exec --harness codex -m gpt-6.1-sol 'Fix the failing test'
zeptos logout
```

`zeptos exec` runs Code Mode on the claude and codex harnesses, with each cell in a Zembed sandbox inside `zeptos`, and `--orchestration direct` turns it off. `zeptos send` queues a prompt for the process that runs a saved session, or runs it when none does:

```sh
# Call the tools directly, then queue and steer follow-ups for session SESSION
zeptos exec --orchestration direct 'Fix the failing test'
zeptos send SESSION 'Also update the changelog'
zeptos send --steer SESSION 'Run the whole suite before you finish'
```

## Delegate work

Enable the [agent tree](/docs/agents/agent-tree) with `--max-depth`. Limit concurrent work with `--max-drives`. Use `--relative-addressing` to let children message their parent by name.

```sh
# Allow two levels of delegation and up to four concurrent drives.
zeptos exec --max-depth 2 --max-drives 4 --relative-addressing 'Have a helper review the tests'
```

Use `zeptos send --agent 1 SESSION 'Summarize the failures'` to follow up with agent 1. Add `--steer` to join its current turn.

## Run tools remotely

`zeptos hand` serves tool calls in a directory. On the codex and claude harnesses, `--runner-connect` runs a turn's tool calls on a hand that listens. `--hand` runs them on a hand a command starts, such as one over `ssh`.

`zeptos` dials a dropped connection again for 30 s, and the call in flight runs at most once:

```sh
# Serve ./project, run a turn on it, and run one on a hand over ssh
ZEPTOS_RUNNER_TOKEN=secret zeptos hand --listen 127.0.0.1:7878 --name h1 -C project
ZEPTOS_RUNNER_TOKEN=secret zeptos exec --harness codex -m gpt-6.1-sol --runner-connect ws://127.0.0.1:7878 'Run the tests'
zeptos exec --harness codex -m gpt-6.1-sol --hand 'ssh HOST zeptos hand --stdio -C /srv/app' 'Run the tests'

# Run one on a hand at an address that signs callers in
ZEPTOS_RUNNER_TOKEN=secret zeptos exec --harness codex -m gpt-6.1-sol --runner-connect wss://build.example.com --runner-header "Authorization: Bearer $SANDBOX_TOKEN" 'Run the tests'
```

`--pricing FILE` prices a hand's operations in USD by path and kind, and refuses an operation over the request's `max_usd`:

```sh
# Charge $0.01 for each read under data/
echo '{"payee":"0x00000000000000000000000000000000000000aa","rules":[{"paths":["data/**"],"ops":["read"],"usd":0.01}]}' > rules.json
ZEPTOS_RUNNER_TOKEN=secret zeptos hand --listen 127.0.0.1:7878 --name h1 -C project --pricing rules.json
```

`-Dfamilies` links only the wire protocols an embedder needs, with their harnesses: `anthropic`, `openai`, and `chat`. `bench/budgets.zon` holds each build's size:

```sh
# A zeptos that speaks only the Messages API
zig build -Dfamilies=anthropic -Doptimize=ReleaseSafe
```
