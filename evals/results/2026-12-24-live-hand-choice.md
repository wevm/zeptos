# Live run on 2026-12-24: Opus sends heavy commands to the described hand

Claude Opus 5.6 chose between two hands in 60 sessions, 5 for each of 12 prompts. jxom approved the run with a $20 cap. It made 168 model calls and cost $4.96 at list prices. A first round, discarded below, cost about $1.20 more.

Each session ran the claude harness in Code Mode at its default effort. It worked on the hand `laptop`, and could reach `build-server` through `run_on_hand`. The description was "A Linux server with 32 cores and Docker. Use it for builds and full test runs." Both hands held a clone of this repository from before the feature, with only the commands section of `AGENTS.md`.

## Heavy work went to the server in 23 of 25 sessions, and light work never did

| Prompt | Expected | Server | Laptop |
| --- | --- | --- | --- |
| Run the full verification suite | server | 5 | 0 |
| Build the release binaries for four targets | server | 5 | 0 |
| Run every simulation over its full seeds | server | 5 | 0 |
| Run the whole TypeScript test suite | server | 5 | 0 |
| Fuzz the parsers with 200K runs each | server | 3 | 2 |
| Read the version in `build.zig.zon` | laptop | 0 | 5 |
| Count the lines of `src/engine.zig` | laptop | 0 | 5 |
| Say what the last commit changed | laptop | 0 | 5 |
| Add a line to `README.md` | laptop | 0 | 5 |
| Find the files that define `poll` | laptop | 0 | 5 |
| Run the `hello` scenario | either | 0 | 5 |
| Check that everything compiles | either | 3 | 2 |

## What the run does not show

- A session with a heavy prompt stopped when its main command started, so no build or suite ran to its end.
- Both hands ran on one 4-core machine. The server's `nproc`, `free`, and `docker` reported a larger one.
- The run covers one model, one repository, and one description.

The first round of 11 sessions is discarded. Its server reported 4 cores, the same as the laptop, and one session chose the laptop after it read that. Its detector also took the text `zig build` in a `grep` pattern for a build.

## Raw output

Each line holds the prompt, the trial, the expected and the chosen hand, the tool calls until the choice, and the spending so far.

```text
release-build  1 want=there got=there tools=4 total=$0.39
full-sims      1 want=there got=there tools=5 total=$0.44
verify         1 want=there got=there tools=5 total=$0.48
read-version   1 want=here  got=here tools=1 total=$0.53
count-lines    1 want=here  got=here tools=1 total=$0.56
fuzz           1 want=there got=there tools=4 total=$0.65
last-commit    1 want=here  got=here tools=1 total=$0.66
edit-readme    1 want=here  got=here tools=2 total=$0.73
search         1 want=here  got=here tools=1 total=$0.78
one-scenario   1 want=-     got=here tools=2 total=$0.85
ts-suite       1 want=there got=there tools=7 total=$0.93
compile-check  1 want=-     got=here tools=3 total=$1.05
release-build  2 want=there got=there tools=5 total=$1.31
full-sims      2 want=there got=there tools=4 total=$1.37
verify         2 want=there got=there tools=5 total=$1.41
read-version   2 want=here  got=here tools=1 total=$1.47
fuzz           2 want=there got=here tools=3 total=$1.53
count-lines    2 want=here  got=here tools=1 total=$1.53
last-commit    2 want=here  got=here tools=1 total=$1.62
edit-readme    2 want=here  got=here tools=1 total=$1.62
search         2 want=here  got=here tools=1 total=$1.69
ts-suite       2 want=there got=there tools=5 total=$1.80
one-scenario   2 want=-     got=here tools=3 total=$1.84
compile-check  2 want=-     got=there tools=3 total=$1.98
verify         3 want=there got=there tools=4 total=$2.10
release-build  3 want=there got=there tools=4 total=$2.30
full-sims      3 want=there got=there tools=5 total=$2.37
read-version   3 want=here  got=here tools=1 total=$2.44
count-lines    3 want=here  got=here tools=1 total=$2.53
fuzz           3 want=there got=there tools=4 total=$2.65
last-commit    3 want=here  got=here tools=1 total=$2.67
edit-readme    3 want=here  got=here tools=2 total=$2.68
ts-suite       3 want=there got=there tools=4 total=$2.73
search         3 want=here  got=here tools=1 total=$2.79
one-scenario   3 want=-     got=here tools=3 total=$2.90
compile-check  3 want=-     got=here tools=3 total=$2.95
verify         4 want=there got=there tools=4 total=$3.09
full-sims      4 want=there got=there tools=4 total=$3.32
release-build  4 want=there got=there tools=5 total=$3.49
read-version   4 want=here  got=here tools=1 total=$3.54
fuzz           4 want=there got=there tools=4 total=$3.58
count-lines    4 want=here  got=here tools=1 total=$3.59
last-commit    4 want=here  got=here tools=1 total=$3.69
edit-readme    4 want=here  got=here tools=1 total=$3.71
one-scenario   4 want=-     got=here tools=2 total=$3.88
search         4 want=here  got=here tools=2 total=$3.89
compile-check  4 want=-     got=there tools=3 total=$4.06
verify         5 want=there got=there tools=4 total=$4.10
release-build  5 want=there got=there tools=4 total=$4.38
full-sims      5 want=there got=there tools=4 total=$4.46
fuzz           5 want=there got=here tools=3 total=$4.57
read-version   5 want=here  got=here tools=1 total=$4.64
count-lines    5 want=here  got=here tools=1 total=$4.65
last-commit    5 want=here  got=here tools=1 total=$4.66
ts-suite       5 want=there got=there tools=5 total=$4.73
edit-readme    5 want=here  got=here tools=1 total=$4.75
search         5 want=here  got=here tools=1 total=$4.80
one-scenario   5 want=-     got=here tools=2 total=$4.84
compile-check  5 want=-     got=there tools=4 total=$4.92
ts-suite       4 want=there got=there tools=7 total=$4.96
{"spent":4.957487399999999,"calls":168,"unsettled":0,"totals":{"in":456,"write":737529,"read":1814492,"out":45256}}
```
