# AGENTS.md

Follow the [Uphill rules](.agents/uphill/rules.md), which `uphill rules --write` rewrites from each metric's description: @.agents/uphill/rules.md

zeptos is an agent kernel in Blood: one engine that does no I/O, runs durable coding-agent sessions against any model provider, and is driven from Zig, C, Swift, WebAssembly, and TypeScript. This file holds the principles, the conventions, and how to prove a change works. Each commit body records what its change established and how.

> **Keep lessons with their subject.** Update this file for workflow corrections and conventions in the same change. Put hard-won tool and environment facts in **Learned facts**.

## Commands

```sh
blood check && blood test         # the kernel in src, the fastest loop
zig build                         # zig-out/bin/zeptos and zig-out/bin/zeptos-mock, over the kernel's C library
zig build check                   # compile everything, run nothing
zig build test                    # the SDK integration tests, the unit tests not yet moved, and tool and bench tests
zig build scenarios -Dscenario=hello   # one shared scenario on the Zig SDK, the fastest loop
zig build tidy                    # layering, banned and deprecated APIs, zig fmt, prose rules
zig build spec  -Dtla2tools=$JAR -Djava=$(which java)   # TLC verdict tables in specs/*/tla/check.tsv, one step per row
zig build lab   -Dtla2tools=$JAR  # walk each pure core along its model's state graph
zig build mutate -Dtla2tools=$JAR # plant each recorded bug, one step per bug, and require a check to catch it
zig build spec lab mutate -Dpackets=turn,sim-tree -Dtla2tools=$JAR   # the packets and simulations a change touches
zig build proofs -Dlean=$LEAN     # check the Lean proofs, compare their models with the cores, plant bugs in both
zig build mutants -Dpackets=turn  # plant a packet's bugs in one build of the library against their integration checks
zig build trace                   # every law has an invariant, a mutation, and a test
zig build traces -Dlibrary=$LIB -Dtla2tools=$JAR # scenarios and engine sim seeds on a traced engine, checked against TLA+
zig build sim                     # each deterministic simulation in bindings/zig/sim over its gate seeds, Debug
zig build sim spec lab -Dfull -Dtla2tools=$JAR   # full seeds, ReleaseSafe, and the deep rows and walks, as main runs
zig build sim -Dsim=inbox -Dseed=N   # replay one seed of one simulation with its trace
zig build kernel engine-tests     # the tests and models of src with Blood, and the engine through the C library
zig build wasm                    # the wasm modules of the TypeScript package, by tools/wasm/build.sh, in zig-out/bin
zig build recordings              # replies recorded from real providers, tests/fixtures/providers, through the Zig SDK
zig build replay                  # recorded exchanges through the native engine and zeptos exec, against tests/golden
zig build scenarios               # tests/scenarios through the Zig SDK, against the goldens the TypeScript suite also checks
ZEPTOS_SCENARIO_UPDATE=1 zig build scenarios   # record tests/scenarios/golden from the Zig SDK, then review the diff
zig build sweep -Dsweep=0/50      # crash each scenario at every 50th end of a store append, and compare the resumed session
zig build coverage -Dkcov=kcov    # line coverage of bindings/zig under kcov, in zig-out/coverage/summary.md
ZEPTOS_REPLAY_UPDATE=1 zig build replay   # record tests/golden from the current zeptos, then review the diff
zig build providers               # write each binding's provider index from bindings/zig/core/providers.zig
zig build providers -Dmodels=LIST # import bindings/zig/core/providers.zig first, from tools/providers/list.ts
zig build providers-check         # the weekly update's tools on inputs with a known outcome
zig build addresses               # post an empty request without a key to each listed provider
zig build capture                 # capture Claude Code's and Codex CLI's prompts and tools into src/core/harness
zig build record-mcp              # record the reference MCP servers into tests/fixtures/mcp for zeptos-mock mcp
zig build examples                # build examples/ into zig-out/bin and run each against zeptos-mock
zig build bench -Drounds=10       # size, startup, one turn, checked against bench/budgets.zon
uphill                            # zig build metrics 5 times and the packs, scored on .agents/uphill/uphill.yaml, report in .uphill
uphill rules --write              # rewrite .agents/uphill/rules.md after an edit to a metric's description or target
zig build conventions             # the unit-test and parity checks Uphill scores in testing
zig build release                 # zeptos for four targets, zeptos.wasm, and SHA256SUMS in zig-out/release
zig build docs                    # the Zig SDK reference in zig-out/docs/zig
zig build fuzz --fuzz=200K        # search the host's parser of untrusted bytes, beyond its corpus
blood test src/core/sse -k fuzz: --release --seeds 0:200000   # search one parser of src
tools/differential/suites.sh calls DIR 5000 1 mcp   # one suite against the Zig engine, whose modules `oracle DIR` builds
tools/differential/suites.sh plants DIR 0/1 mcp     # plant a suite's bugs, and require its calls to find each
node tests/package/package.ts v0.0.0 ARCHIVES       # a consumer of the Zig package on the archives of tools/pack.sh
zig build verify -j8              # check, kernel, test, tidy, trace, sim, the wasm builds, replay, scenarios, examples
cd bindings/ts && pnpm build:wasm && pnpm check && pnpm check:types && pnpm test --run   # the TypeScript package
cd bindings/ts && pnpm build:docs   # the TypeScript reference in bindings/ts/docs/out, from TSDoc
zig build swift && cd bindings/swift && swift test   # the Swift package on macOS: scenarios, differential, example
```

- `verify -j8` takes 173 s after an edit to the engine on a 4-core orb. Without `-j`, the runner runs one step fewer than the machine has cores, and the same run took 343 s. `verify` leaves out `spec`, `lab`, and `mutate`, which take longer than the rest together.
- `verify` fails, never skips, when `wasm-opt` is missing, `spec`, `lab`, and `mutate` when Java or `tla2tools.jar` is, and `proofs` without `-Dlean=`. `tools/ci/install.sh <dir>` installs the pinned Zig and Binaryen with their sha256 checks, the jar with `--tla`, Lean 4 with `--lean`, and LLVM 22 with `--llvm`. `tools/toolchain.sh` installs the Blood compiler. `-Dwasm-opt=` names `wasm-opt`, which otherwise comes from `WASM_OPT` or `PATH`.
- `-Dfull` runs each simulation over its full `seeds` in ReleaseSafe, and adds the `check.tsv` rows and lab walks marked `deep`. `-Dpackets=` limits `spec`, `lab`, `mutate`, `mutants`, and `trace` to some packets, with `sim-NAME` for a simulation's planted bugs. `-Drows=` limits `spec` and `lab` to some configs, and `-Dsim=` takes a list.
- `zig build` caches its configuration without the environment, so pass `-Dtla2tools=` and `-Dwasm-opt=` on the command line, as CI does.
- CI runs on 2-vCPU Linux runners and 3-vCPU macOS runners. Time a job on 2 cores (`taskset -c 0,1`) before adding work to it, since a 4-core orb runs it about twice as fast.
- **Run only the tests relevant to the change, then open a pull request and merge it.** A thread never runs the whole suite, such as `zig build verify`. CI runs it on the pull request and on `main`. Run `zig build spec lab mutate -Dpackets=...` for each packet or simulation the change touches.
- **Write the tests.** Every behavior change adds or edits a test, and every new check plants a bug that it catches.

## CI

Three workflows split the checks, a fourth deploys the site, and a fifth updates the provider index.

| Workflow | Trigger | Runs |
| --- | --- | --- |
| Verify (`verify.yml`) | each push to `main` or `blood`, and each pull request | the kernel's gate and tests, the differential suites, `bench`, `verify` in nine parts on Linux and four on macOS, `spec lab` and `mutate` in packet shards, `traces`, metrics, Swift, a consumer of the Zig package, and the TypeScript suites, checks, and packed tarball |
| Main (`main.yml`) | each push to `main`, daily at 02:41 UTC, and dispatch | the deep rows, the simulations' full seeds, `mutants` per packet shard, the differential suites over new seeds and their planted bugs, each simulation over up to 50 times its seeds, the crash sweep, the container check, `fuzz`, the Claude Code tests on the latest `claude`, the shipped ReleaseSafe `zeptos`, and coverage |
| Release (`release.yml`) | each push to `main`, and dispatch | the C libraries, `zeptos`, the npm tarball, the xcframework, and a consumer of the Zig package, then the tag, npm, and the GitHub release |
| Providers (`providers.yml`) | Mondays at 05:23 UTC, and dispatch | the import of the newest provider list, `addresses`, and a pull request when the index changed |
| Site (`site.yml`) | a push to `main` that touches the site's inputs, and dispatch | the site's build and its deploy to zeptos.sh |

Verify runs on each push and pull request, and each of its jobs stays under 5 minutes on its runner. A job that outgrows its budget splits into shards, named `Area · part` with one-based shard numbers. CI splits work with `-Dmutate-shard=I/N` (`mutate` and `mutants`), `-Dsim-shard=I/N` (each simulation's seeds), and `-Dcheck-shard=I/N` (the programs `check` compiles).

- **One job builds each library.** The `Libraries` jobs build every C library and wasm module with the Blood compiler on Linux, also those for Apple systems (`.github/actions/build`). The other jobs restore them (`.github/actions/outputs`) into `blood-out` and `~/.cache/zeptos`, where `tools/built.sh` and `tools/zembed.sh` look first. Those jobs need no compiler, unless they test or change the sources of `src`. A job that links a new library adds it to the matrix of its workflow, or fails with its name.
- **Outputs come from the cache until a source of theirs changes.** Zembed's libraries depend on the commit in `build.zig.zon` alone. A new pin builds them once per target, in about 10 minutes.
- **A release pins its C libraries in `build.zig.zon`.** A consumer of the Zig package has no Blood compiler. So each release holds `libzeptos` and, until Zembed's pin is a release, `zembedcore` as an archive per target (`tools/pack.sh`), and its commit names them as lazy dependencies with their hashes (`tools/zigpins.zig`). `main` pins none, so a consumer depends on a tag.
- **Release publishes each push to `main`, and waits for no tests.** Commits of type `docs`, `test`, and `ci` alone start no release. If Verify fails on a released commit, the fix releases the next version. Pushes close together release once, with every commit since the last tag.
- **Finish an unfinished release with a new dispatch on the tag's parent commit.** A rerun of failed jobs reuses the old plan, so its publish step builds a second release commit and fails on the existing tag. `gh workflow run release.yml -R wevm/zeptos -f ref=$(git rev-parse vX.Y.Z^)` resumes from the tag.
- **npm's trusted publisher names `release.yml`.** npm checks the file name of the top-level workflow. A move of `npm publish` to another workflow needs the same change on npmjs.com, or the publish fails with `ENEEDAUTH`.
- **Whoever merges a pull request watches Verify and Main on `main`.** If one fails, they report it, and a separate thread fixes `main`. A newer push cancels the Verify and Main runs before it, even ones in progress, so a failure in the newest run can come from any commit since the last finished run.
- **Replay a failed Seed search on the previous commit first.** Each Main run searches new seeds, so a failure can predate the merge. If the seed also fails there, report it as an older bug. Otherwise the merge caused it.
- **A pull request runs no macOS job.** The organization runs five macOS jobs at a time, and Release waits for one. Verify runs the macOS suites on `main`, where both platforms must pass. Before merging a change to platform code, run its checks on a Mac.
- **Main searches new seeds on macOS only in its daily run and on dispatch.** The search needs over 90 minutes of macOS jobs.

```sh
# Check the latest Main, and dispatch a release or a dry run of one.
gh run list -R wevm/zeptos -w Main -L 1
gh workflow run release.yml -R wevm/zeptos -f ref=main
gh workflow run release.yml -R wevm/zeptos -f ref=main -f dry-run=true
```

A dry run builds every asset without tagging or publishing.

## Declaring work ready

Do not say the work is ready, done, or complete until every item holds:

1. The change adds or edits the tests that cover it, `zig build spec lab mutate -Dpackets=...` passes for every packet or simulation it touches, and Verify and Main pass, which they may do after the merge.
2. You ran the freshly built `./zig-out/bin/zeptos`, or the packed tarball through `pnpm test:pack`, on the changed path, and its output is in the commit body.
3. Every new check has a planted bug that it catches, and you saw it fail.
4. The commit body records what the change establishes, the commands, the numbers, and answers to the review questions below.
5. Any difference from an oracle is stated in the code that makes it and in the commit body.
6. Size and speed still meet `bench/budgets.zon`, or the commit body explains why a budget moved.
7. Every user-facing feature has an example and a README section. The example is a program in `examples/` and a script in `bindings/ts/examples/` wherever both interfaces offer the feature, each with a case that runs it against `zeptos-mock` (`tools/examples.zig`, `bindings/ts/examples/_test/examples.test.ts`). The README section is one or two sentences and a short snippet that links to the examples. Each `ts` and `zig` block in the README is lines copied whole from one of those programs and creates a client, which `zig build tidy` checks. It reaches the feature from the client or a session, never through a module function that takes the instance first, and a feature that adds a namespace there is a plugin. A command line feature shows its command in the README, and replay runs it.

"The tests pass" is not a substitute for running the binary. Tests drive the engine in process, so they miss argument parsing, the real `std.http` client, process groups, stdout framing, and exit codes.

**Use the binary from this checkout.** Run `./zig-out/bin/zeptos`, never a `zeptos` from `PATH`. Run `zeptos` against `zeptos-mock` unless jxom approved a paid call:

```sh
zig build
sleep 600 | ./zig-out/bin/zeptos-mock replay tests/fixtures/anthropic/hello.json &   # prints {"port":N}
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N ./zig-out/bin/zeptos exec ping
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N ./zig-out/bin/zeptos exec --json ping       # the event wire format
```

Check the exit code and stderr as well as stdout. If you cannot run the binary, say so plainly and do not call the work ready.

## Review questions

Answer these questions in the commit body in one line each:

- **Best practice.** Which rule in **Zig rules**, **TypeScript**, or **Prose** below, or which pattern in Claude Code or Codex CLI, does this follow? Where it departs, why.
- **Best approach.** Which alternative was considered and why it lost.
- **Scales.** What grows with sessions, turns, nodes, or bytes, and what bounds it.

## Verification

Pick every row the change touches. The checks in a row are the minimum, not the whole proof.

| Change | Checks that must pass | Evidence to record |
| --- | --- | --- |
| A pure core in `src/core` with a packet | the scenarios its mutations name, and `spec`, `lab`, `mutate`, `mutants`, and `trace` with `-Dpackets=<packet>`, plus `-Dfull` for a change to a deep row | TLC rows, states and edges walked, mutations caught and by which check |
| A pure core without a packet (parsers, writers) | replay or scenarios on recorded bytes, `zeptos-mock --jitter` for every split point of streamed input, and its fuzz target | the oracle or reader used, the domain covered |
| A provider protocol or harness | `replay` against `tests/golden`, and `capture` with no diff when the change touches captured texts | which goldens changed and why, every normalization named |
| `src/engine` or `src/capi` | `test`, `src/abi.golden`, `wasm`, `replay`, and `traces` for a change to how the engine steps a traced core | allocations per streamed token, ABI diff if any, traces and records checked |
| `bindings/zig/host` or `bindings/zig/cli` | `replay`, a run of `./zig-out/bin/zeptos` | the command and its output, exit code, stderr |
| `bindings/zig/sdk` or `examples/` | `test` (the SDK against `zeptos-mock`), `examples`, a run of the built example | the command and its output, exit code, stderr |
| `bindings/ts` | `pnpm check`, `pnpm check:types`, `pnpm test:coverage` after `pnpm build:wasm`, `pnpm test:pack` for a packaging change | the cases that ran on wasm, the coverage table |
| `bindings/swift` | `zig build swift` and `swift test` from `bindings/swift` on macOS after the build | the shared cases and differential results |
| `src/tree`, `src/engine`, the host's journal, inbox, login, or hand server, or the store inbox (`src/inbox`, `bindings/zig/sdk/inbox.zig`) | `sim`, `sim -Dfull`, and `mutate -Dpackets=sim-<name>` for each simulation it touches | seeds run, failures, mutations caught |
| Anything that can change size or speed | `bench` on Linux | the bench table and the budget row |
| Markdown | `tidy` | none |

**Design each test to fail on a plausible wrong implementation.** Name the likely mistake first, then pick an input where the right and wrong answers differ: both sides of a bound, a split in the middle of a UTF-8 sequence or an SSE field, a cancel between two tool results. A test that a wrong implementation also passes is deleted, not kept.

**Derive expected values from outside the code under test.** Expected bytes come from a capture of Claude Code or Codex CLI, an upstream golden in `tests/oracle`, a recorded fixture, `std.json` as an independent reader, or a hand computation written in the test. Never run our code to produce the expectation it is then checked against. The goldens in `tests/golden` are the one exception: they record zeptos's own requests to catch regressions, and each change to one is reviewed as part of the change that causes it.

**Plant the bug before trusting the check.** For a law, the planted bug lives in `specs/<chapter>/tla/mutations.json` and `zig build mutate` keeps it caught. For a simulation, it lives in the chapter's `dst/`, or in `bindings/zig/sim` when several chapters share the table. For other checks, apply the bug by hand, watch the check fail, revert, and record the bug in the commit body.

**A bug fix lands with one regression test that fails without the fix.** Prefer extending an existing exhaustive or replay case over a new one-off test.

## Adding a feature

Answer these in order before writing code. If one has no answer yet, write the contract first.

1. **Which layer owns it?** Decisions go in a pure core, composition in the engine, I/O in a host. See **Layers**.
2. **Which oracle owns the behavior?** Read that code at the pinned revision in `oracle.lock` and cite path and revision in the module's `//!` comment.
3. **Is it stateful?** A stateful core needs a proof packet before it is wired into the engine.
4. **What bounds it?** Name the buffer, the cap, or the loop maximum, and the typed error when it is reached.
5. **Does it cross a boundary?** A new operation, status, or limit changes `src/abi.golden`, the wasm host in `bindings/ts/src/internal/Engine.ts`, and the native host together.
6. **Does it differ from the oracle?** State the difference and its reason in the module's `//!` comment first.
7. **How will it be proved?** Pick the rows of the verification table and the bug you will plant.

## Oracles

Each upstream is pinned in `oracle.lock` and has one job:

- **Claude Code** (`@anthropic-ai/claude-code`): the `claude` harness's system prompt, tool definitions, bash-first steers, summary prompt, and the Messages request shape.
- **Codex CLI** (`@openai/codex`, openai/codex at the same tag): the `codex` harness's base prompts, tool definitions, Code Mode's `exec` and `wait`, permission texts, and the Responses request shape. The `generic` harness sends its unknown-model prompt, permission texts, environment, and `exec_command` over Chat Completions.
- **Grok Build** (`xai-org/grok-build`, the public source): the `grok` harness's tool names, message shape, and compaction threshold. The harness's texts are zeptos's own.

Code that zeptos ported before the rewrite rule names its origin and license in `THIRD_PARTY_NOTICES.md`.

Claude Code's source is not public. `zig build capture` (`tools/capture.zig`) runs both clients headless against `zeptos-mock` and writes the texts they send into `src/core/harness`, with each file's sha256 in an `upstream.json`.

- **Read before writing.** Before writing a module, read the upstream code or capture that owns the same behavior and cite it in the module's doc comment or its commit body. `src/core/harness/codex` shows the form.
- **Research first principles, then rewrite instead of copying.** Study an upstream for its breakthroughs and innovations and the first principles behind them. Then write zeptos's own code from those principles. Never copy another project's code, structure, or texts. The one exception is a captured prompt or tool text that a harness reproduces through `capture`.
- **Take texts from the upstream.** A prompt, tool definition, or result text the model reads comes from Claude Code or Codex CLI through `capture`, or is zeptos's own and says so where it is defined. Never paste another project's text.
- **Record goldens from zeptos and review them.** `ZEPTOS_REPLAY_UPDATE=1 zig build replay` writes `tests/golden/<case>/` from the requests zeptos sends (`tests/golden/README.md`). Record them only for an intended change, and name every normalization a comparison applies (machine facts, ids) and the reason it is safe.
- **Never edit a golden or fixture to get past a failure.** A failing golden means our code or the normalization is wrong, or the change was intended and its goldens need recording. Find which.
- **A user report of upstream behavior is a claim.** Capture the pinned client or read the pinned source before treating it as fact, and say which you did.
- **Bumping a pin is its own change.** It updates `oracle.lock`, runs `capture`, records goldens, and lists every drift in the commit body.

## Mirrored APIs

The TypeScript package (`bindings/ts`), the Zig SDK (`bindings/zig/sdk`), the Swift package (`bindings/swift`), and every later binding expose one API. The TypeScript package decides its shape.

- **Mirror concepts, names, and behavior.** Every binding has the same modules, actions, options, defaults, statuses, error codes, and event payloads, in its own language's casing: `session.send({ requestId })` in TypeScript is `session.send(.{ .request_id })` in Zig.
- **Keep every language in sync.** Change public behavior in TypeScript, Zig, Swift, and every other binding together, including features from the engine, hosts, and `zeptos`. Run each binding's integration checks before declaring the change ready. A missing binding blocks the change. Do not defer it to a backfill.
- **State each difference the language forces** in the module comment on both sides and in the commit body. Zig pulls events with `next` because it has no event loop, where TypeScript pushes them to listeners.
- **Test the bindings against each other.** One shared scenario file drives every binding on the same `zeptos-mock` fixtures. The requests each binding sends and the events and results it returns must be equal after named normalizations (ids, dates, machine facts). Record it as differential (N bindings).
- **A disagreement is a bug in one binding.** Find which one against the oracle. Never normalize it away.

- **The differential corpus is `tests/differential/cases.json`.** It drives the public API's errors, results, and values. `bindings/ts/test/Differential.ts` is the reference and writes `tests/differential/golden.json` with `ZEPTOS_DIFFERENTIAL_UPDATE=1`, and `bindings/swift/Tests/ZeptosTests/Differential.swift` compares with it, as wevm/incur's ports compare with its `run.ts`.
- **The shared corpus is `tests/scenarios/scenarios.json`.** `tests/scenarios/scenarios.zig` runs each scenario on the Zig SDK, and `describe('scenarios')` in `bindings/ts/src/Session.test.ts` runs it on the wasm engine. Both write one transcript per scenario (requests, results, store rows, and journal records) and compare it with `tests/scenarios/golden/<name>.json`. A failing side writes its transcript to `/tmp/zeptos-scenarios/<zig|ts>/<name>.json`, so the diff shows which side moved. The `//!` comment of `tests/scenarios/scenarios.zig` lists the normalizations.

## Layers

```text
src/core/        the pure cores, the harnesses and the protocols, in Blood
src/engine/      composes the cores behind command, complete, and poll
src/reply/       assembles a reply and its tool results for the engine
src/schema/      the JSON Schema checks of structured output
src/cells/       the Code Mode cells of the claude and codex harnesses
src/workspace/   tool semantics over a host filesystem interface
src/tree/        the agent tree's semantics over core.tree
src/hand/        a hand's frames, calls, and server
src/mcp/         the MCP client
src/inbox/       a session's inbox and lease rows
src/remote/      a shared session's device, and the store server's routes and scope rules
src/voice/       voice sessions
src/claude_code/ the bridge that drives Claude Code
src/capi/        the C and Wasm boundary of every package above, with the layout that src/abi.golden pins
bindings/zig/*.zig   the Zig binding over the C library, one file per kernel package
bindings/zig/core/   what the host needs on its own side: JSON, providers, login, and prices
bindings/zig/host/   native shell on std.Io: net, the workspace filesystem and Bash runner, environment, the drive loop
bindings/zig/sdk/    the `zeptos` Zig module: clients, sessions, events, and plugins, shaped as the TypeScript package
bindings/zig/cli/    zeptos
bindings/zig/sim/    seeded simulations of the real code, and the deterministic std.Io they run on
tools/           zeptos-mock, tidy, tlc, graph, plant, mutate, trace, the CI bootstrap (Zig)
bench/           size and speed measurements and their budgets
specs/           numbered chapters with their models, planted bugs, and research
tests/           replay, oracle goldens, labs, recorded fixtures
bindings/ts/     the TypeScript package over the wasm engine
examples/        Zig programs on the SDK
```

- **`zig build tidy` enforces the import rules.** Each package under `src` declares `caps: []`, so the compiler refuses a file, a socket, a clock, entropy, or a process there. `layers` in `tools/tidy.zig` names the packages that each may depend on, and `src/capi` alone has an `ffi` surface.
- **The engine reaches the outside only through its `Sink`.** It emits operations (`fetch`, `read`, `close`, `tool`, `permit`, `cancel`, `hold`, `wait`, listed in `OpKind`) and the host completes them. The engine never opens a socket, a file, or a process, so the same code runs in `zeptos`, the C library, and wasm.
- **The host owns credentials and base URLs.** The engine names a request path. Never move a token into the engine.
- **Decisions live in a `step`, and the engine carries out the plan.** A pure core takes a state and an event and returns a plan. It does not call back into the engine. This is what lets a lab rebuild state from plans alone.
- **The ABI is frozen by `src/abi.golden`.** `src/capi/engine.c` asserts each offset at compile time, and `tests/engine/abi.zig` compares the Zig binding. Change the golden only for an intended ABI change recorded in its commit body, never to get past a failure. Unused parameters are not added "for later", since they cannot be removed.

## Proof packets

Every stateful core in `src/core` has a chapter, `specs/<number>-<packet>/`. `specs/001-turn` is the model to copy. [`specs/README.md`](specs/README.md) is the index.

- **Number chapters from `000`, the overview, and never reuse a number.** Link each chapter from the index, which `zig build tidy` checks. Keep the index a list, without plans.
- **Keep each packet with its chapter.** Law IDs and `-Dpackets` names do not depend on chapter numbers, so `journal` selects `specs/006-journal/`.
- **Keep the chapter in `README.md`,** the model, its configs, and the core's planted bugs in `tla/`, its Lean proof in `lean/`, the planted bugs of its simulations in `dst/`, and its paper in `research/`. Link shared runners under `tests/labs` and `bindings/zig/sim`.

Each packet holds:

1. **`README.md` with numbered laws.** One law per line in the form `- **L1. Statement.** Inv `Name`. Mutation `spec:x`, `code:y`. Test `scenario:name`.`, which `tools/trace.zig` parses. The test is an integration test: `scenario:NAME`, `replay:TEXT`, or `sim:NAME`. A law whose bug no host can reach names `lab:NAME`. jxom approves the laws. A law that is not yet approved is marked `Status: pending jxom approval`.
2. **A TLA+ spec** (`tla/<Packet>.tla`) whose invariants are named after the laws, with configs and expected TLC verdicts in `check.tsv`. A `-` verdict must pass. An invariant name must be the one violated. A row at large bounds ends in `deep`, so only `-Dfull` checks it, and a lab config with a row dumps its graph in the same TLC run. A witness config asserts that a hard state is unreachable and must fail, so a vacuous spec fails.
3. **Spec mutations.** For each law, a `<module>-mutation-<name>.cfg` that TLC must reject by that law's invariant.
4. **The pure `step`** in `src/core/<module>/<module>.blood`, with each rule commented by the law it serves.
5. **A lab** (`tests/labs/<packet>/walk.blood`) that walks the real module along every edge of the TLC state graph and compares states. `tests/labs/graph` reads the graph, and `tests/labs/main` runs every lab. The package, its `deps` line and its two `match` arms in `main.blood` register a lab. `tests/labs/turn` is the model to copy. A core of the Zig host keeps a Zig lab, which its packet's `.zig` names.
6. **Code mutations.** For each law, a find and replace in `tla/mutations.json`. `find` must match exactly once. Its `check` holds the `zig build` arguments of the integration test that must catch it, such as `["scenarios", "-Dscenario=codex-cells"]`. A mutation that no host can reach holds the reason in `unreachable`, and the lab must catch it. `tools/plant.zig` builds the labs once, and the library once, with every bug of the Blood sources. A number in `ZEPTOS_PLANT` picks one, so a bug costs a run and not a build. `zig build mutants` runs each one's `check`, which CI does per packet on main and daily. `tools/mutate.zig` plants the bugs of the Zig host in a copy of the tree, one build for each.
7. **Traceability.** `zig build trace` fails when a law lacks an invariant, a mutation, or a test, or when its mutation's `check` does not run that test.
8. **A Lean proof, where a law speaks about every input.** TLC checks the model within bounds. `lean/<Packet>.lean` restates the core's `step` in core Lean, without a library, and proves the law with no bound. Its `main` answers generated cases, and `tests/labs/<packet>/model.blood` requires the core to answer the same. `lean/mutations.json` plants bugs in the Lean model that must break a proof, and the bugs of `tla/mutations.json` must fail the comparison. A bug that the model cannot show holds the reason in `unmodeled`. Register the proof in `lean_proofs` in `build.zig`.

Two kinds of chapter have no pure core of their own:

- **A proof chapter** covers functions over a byte stream, such as `specs/018-streams`. Each law names `Theorem `x`` in place of an invariant and `proof:x` in place of `spec:x`, and `trace --proof` checks it. It is in the `lean_proofs` and `proved` tables in `build.zig`.
- **A model chapter** covers a protocol that a host speaks, such as `specs/019-mcp`. TLC checks the model, a simulation runs the real host code against the same laws, and `trace --model` ties each law to a planted bug of that simulation. It is in the `models` table in `build.zig`.

Register a new packet with its `dir` in the `packets` table in `build.zig`, with `.integration = true` once its mutations name their checks. A rejected law reopens its spec, its code, and its mutations together. When a change alters behavior a spec models, update the spec in the same change and rerun `spec`, `lab`, and `mutate`.

Use these evidence words and no others: proved, model-checked (bounds), compile-time checked, exhaustively tested (domain), conformance-tested, simulated, fuzzed, differential (N). Give the bound or domain every time.

## Blood rules

jxom's decision: Blood replaces the Zig engine, and Zig stays as a binding over the C library, like TypeScript and Swift. The kernel is Blood in `src/`, and the Zig host, SDK, and CLI are in `bindings/zig/`. The rules come from [Zembed's `AGENTS.md` at `37d54187`](https://github.com/wevm/zembed/blob/37d54187162409b25bc8021559e36c2f76a725a4/AGENTS.md), which read Blood's docs, skill, standard library and larger packages, and from this port. An entry marked **probed** also ran on the pinned compiler. Explain any departure in the commit body.

Citation keys, all under [`anomalyco/blood`](https://github.com/anomalyco/blood/tree/v0.0.28):

- **BA**: `AGENTS.md`. **ST**: `docs/style.md`. **TGT**: `docs/targets.md`.
- **LANG / TRAP / ERR**: `skills/blood/references/language.md`, `traps.md` and `errors.md`.
- **G:name**: `docs/guide/name.md`, which `blood guide name` prints.
- **#N**: an issue in that repository.

```sh
sh tools/toolchain.sh                 # install the pinned compiler
blood check && blood lint             # the gate, over every package
blood test                            # the inner loop, which runs only what a change reached
tools/reference.sh                    # build the Zig engine that is the oracle, and print its folder
tools/wasm/build.sh mcp /tmp/mcp.wasm # one Wasm module of the JavaScript package
node tools/differential/main.ts mcp ZIG.wasm /tmp/mcp.wasm   # the same calls on both engines
tools/library.sh x86_64-linux-gnu /tmp/libzeptos.a   # the C library, for `zig build ... -Dlibrary=/tmp/libzeptos.a`
node tools/harness/main.ts --check    # the texts of the harnesses against their captured files
```

### Blood toolchain

- **Pin the fork, on the commit Zembed pins.** Both build with [`wevm/blood`](https://github.com/wevm/blood/tree/dev-wevm), branch `dev-wevm`: release 0.0.30 plus the fixes upstream has not shipped. `tools/toolchain.sh` names the commit, which adds the growing table of Wasm handles on the fork's branch `wasm-slots`. Keep the pin before 9e410645a until Blood releases 0.0.31: that commit changes `std.Gen`, and the `verify` package of 0.0.30 no longer compiles. Check that `blood --version` prints `wevm/blood` before a measurement.
- **A bump is its own change.** Blood is a pre-alpha without backward compatibility before 1.0 (BA). A bump runs every suite, the differential calls and the benchmarks, and moves Zembed too.
- **Compiler fixes go to the fork.** Upstream takes issues and no outside pull request. Draft the issue, and jxom approves it before it is filed.
- **Install Clang 22 and `wasm-ld`.** Set `BLOOD_CC` and `BLOOD_WASM_LD`.
- **Read signatures with `blood map --sig 'std.*word*'`.** Do not guess a `std` name.
- **Name the CPU of a benchmark and a release.** Blood defaults to `x86-64-v3` (G:perf), and `BLOOD_CPU=generic` builds for every processor. In Zembed, text search was at par on `x86-64-v3` and 2.4 times slower as shipped.

### Blood layout

- **One package per layer,** with the import rules of [Layers](#layers). A package root is flat, without `src/` (ST 2). `core`, `mcp` and the other pure packages declare `caps: []`.
- **Folder is the namespace.** A module with its own API is a folder, such as `src/core/json/` in `namespace core.json`. Split a large module into files of one concept each inside that folder.
- **`src/capi` is the only package with exports.** `NAME.c` defines a library's C symbols, checks each pointer and owns each result, and `NAME.blood` exports `zeptos_blood_NAME_*` for it. A Blood export returns 0 for no result and fills a result through `Shim`. The symbols, their arguments and the bytes they return are those of the Zig library, so the TypeScript and Swift suites run on either.
- **Name one module's files `NAME.blood` and `NAME_part.blood`.** `tools/wasm/build.sh` compiles only those. A file belongs to the longest module that its name starts with.
- **Put test-only exports in `tools/differential/probes`,** never in `src/capi`. `tools/wasm/build.sh probe_NAME` builds one, and `tools/differential/oracle/build.sh probe_NAME` builds the Zig side.
- **Begin each entry point of a family's package with `assert core.families.NAME`.** An engine of one family, such as `tools/wasm/build.sh engine-chat`, then drops the code behind it. A function that two families call asserts that one of them is linked. Compare such an engine with `node tools/differential/engine.ts ORACLE PORT 800 1 generic`, where ORACLE links every family.
- **Open each file with a comment above `namespace`.** It states the module's responsibility, its laws if it has a packet, and what it departs from. A ported file names its `.zig` counterpart at `1ae7751b` there once.
- **Write Blood, not Zig in Blood's syntax.** Port the contract: read the Zig module, its packet and its tests, then design owned structs, `Vec`, enums with payloads and typed indices. A script may generate data tables, not function bodies. Zig's caller buffers, out pointers, arenas and `bool` success results have no place here.
- **Tests live in `foo_tests.blood`** beside `foo.blood`.

### Blood naming

- **`UpperCamel` types and variants, `snake_case` functions and fields, `SCREAMING_SNAKE_CASE` constants** (ST 2).
- **The path is the first word.** Write `sse.Framer`, never `sse.SseFramer` (ST 1).
- **The verb predicts ownership.** `as_*` borrows, `to_*` copies, `into_*` consumes and `from_*` constructs (ST 4).
- **Write `pub` on what another package or namespace uses, and nothing else.**
- **Fixed argument order.** Put a `mut` output last in `*_into` functions and first in `push_*` and `write_*` functions (ST 6).
- **No `get_` prefix, no `_opt` suffix and no 2-letter file prefixes** (ST 4, ST 2).

### Blood memory

- **No `std.Unsafe` outside `capi` and the host.** Blood's repository allows none (BA, Zero `unsafe`).
- **Pure packages reach the outside through a service.** A library cannot `provide` an extern service, so the program's layer provides it.
- **Pass state down as `mut e: Engine`.** There are no mutable globals (G:ffi, Exports). A handle that lives between C calls is a `std.hot.try_box_new_shared` box behind an opaque `u64`. Claim it with a `BoxKey` constant and `try_box_lease`: `try_box_take` hashes the type, about 150 ns a call. Hold a large struct in a `Box`, since a lease moves the value, which copies and clears each field twice. A `Vec` of one adds the code that copies a list before its first write, 4 kB for the engine. The table of handles holds 65,533 boxes of one native process or one Wasm instance, whose table grows as they open. The next open fails as out of memory does.
- **Copy scalars out before a mutation.** A live view blocks writes to its place (G:ownership, rule 4). Keep an index or a span, end the view, then write.
- **Borrow first, move second, clone last** (G:ownership, Clone ladder). `v.get(i)`, `Map.get`, `Vec.slice` and `Vec.filter` clone. Use `v[i]`, `get_view`, range slices and `retain`.
- **Never pass a field of a returned view to a call.** `f(vars.at(i).items)` copies the whole field. Pass the place, or bind the view with `let` first. A copy per step of a long history is the likeliest slowdown here.
- **Hold the history once.** The history, the journal frame and the request each have one buffer, which `clear()` empties for the next use. A streamed token allocates nothing after warm-up, which `@budget(max_heap_allocs: 0)` checks on a test wrapper.
- **Take `[u8]` parameters for text**, not `Vec<u8>` (ST 1). Model text, paths and JSON are bytes: a `str` slice traps on a split UTF-8 scalar (TRAP).
- **Annotate string slices** as `let tail: view str = s[a..b]`. Without the annotation Blood builds an owned `str` (TRAP).
- **Bound every loop, queue and buffer,** and turn a reached bound into a typed error.
- **Link a large file with `#embed`.** A Blood byte string costs about 170 bytes of compiler memory for each byte. Name such a file `*.inc`, since Blood's cache of compiled C watches it like a header.

### Blood types and arithmetic

- **Refine with one-field structs,** so a request id and a segment index never mix.
- **`+`, `-`, `*` and shifts trap in every build mode** (LANG, Numbers). Write `wrapping_add`, or put `@overflow(wrap)` on a function whose every operation wraps, such as a hash.
- **`x.to_u32()` truncates without a trap** (LANG, Numbers). Assert the range first, or truncate on purpose.
- **Write `@derive(Copy)` on enums and small structs**, up to 64 bytes (ST 1).
- **Match closed enums without `_ =>`** (ST 1), so a new event or operation fails to compile until each site handles it.
- **An unannotated `[...]` is a fixed array.** Write `let xs: Vec<T> = [...]`. **Probed.**
- **Compare byte slices with `b"..."`.** `"..."` is a `str`. **Probed.**
- **`copy_within(at, from, count)` takes the destination first.** **Probed.**

### Blood errors

- **Declare `fails { Error }` with variants that name the condition** (ST 3). Use `fails` for errors, `Option` for absence, and `Result` only for stored outcomes (ST 1).
- **Never assert on bytes from outside the process.** An assert traps in every build, and a trap in the native library ends the host's process.
- **Assert invariants densely**, one condition for each assertion.
- **Name each error in a `catch`.** End with `_ => ?` to pass on the rest (LANG, Failures).

### Known compiler bugs

Most of these pass `blood check`. Write the safe form always. Remove an entry when its issue closes and the pin moves.

| Issue | Never write | Write |
| --- | --- | --- |
| #917 | `f(v, g(mut v))` | bind `g(mut v)` to a `let` first |
| #1215 | `x += f(mut x)` | bind the call first |
| #3996 | `v[i] + f()?` | bind `v[i]` first, since a failure skips its bounds check |
| #5452 (now a false refusal) | `r?` on a `Result` in `try` or in a function that returns `Result` | `match` on the `Result` |
| #5652 | `?` in a closure with an inferred return type | a named function |
| #8228 | a write through `let .Some(v) = x else` | assign the field on the owner |
| #9078 | `fail` in a closure passed to an `@inline` function | return an `Option` |
| #9382 | a function with a package function's name | a distinct name |
| #9392 | mixed-width operands with the hinted `.to_u8()` | widen the narrow side |
| #2119 | a loop body that ends in a value | end the body with a statement |
| #4424 | `(x << a) >> b` on `u16` in wasm | widen to `u32` first |
| #717 | a local buffer whose address C keeps | `defer keep(v)` |
| #5180 | an operator on a refined type with its own `Eq` | call the named function |

- **Report a new miscompile with a minimal case.** Add it to this table with its workaround in the same commit, and to the [slowdown log](https://ampcode.com/artifacts/blood-slowdown-log-fdfd6865-1728-4ea9-9393-ecfbefada322).

### Blood traps met in this port

Each one cost a run. None is a compiler bug.

- **`while true` has type `()`.** A function that returns from inside an endless loop needs `loop`.
- **Array lengths are written-out numbers.** `[x; n]` takes no constant. Use `Vec.filled(n, x)`.
- **An `is` binding is a copy.** Write through the owner, not through the name that `is .Some(x)` bound.
- **Write `(try f()) is .Ok(x)` with its parentheses,** and bind a trailing closure with `let` before an `if` or `match` header.
- **A `try` over two kinds of failure needs an annotation:** `let x: Option<T> = try f()`.
- **Two calls of a `mut` method that each return a view cannot both live.** Copy the first text.
- **`std.bytes.find` returns `to` when it finds nothing,** and `std.bytes.of_str` returns an owned `Vec`. A `str` passes as `[u8]` without a copy, and one `of_str` in a loop over the command members cost 200,000 instructions a turn.
- **Write `$` in a string as `$$`.** `"$value"` prints an error as `Error.Name`.
- **JavaScriptCore takes about 1 ms to return `memory.buffer` after a Wasm memory grew.** Blood's allocator grows it by a page at a time, which put a growth into the first request and a compaction. Each module now links with a heap of 1.5 MB (`tools/wasm/link.zig`), and untouched pages take no memory.
- **Bun charges the calling thread for each Wasm function that gets hot,** 25 to 45 us to queue its compile. Blood ran 1 million operations of a turn where Zig ran 12.7 million, and was still slower after a compaction, since more small functions got hot. `tools/wasm/build.sh` inlines them in the engine. `BUN_JSC_verboseOSR=1` prints each one, and `BUN_JSC_useBBQJIT=0` shows the work without the compiler.
- **Small helpers of std are large in Wasm.** `std.bytes.find_byte` costs 1.7 kB, `==` on bytes 0.9 kB (`core.text.same` compares short texts), and `try_box_take` 2.5 kB, and `core.digest` is 5 kB smaller than `std.crypto.Sha256`.
- **`verify` has no implicit stuttering.** Add a `Rest` action that is always enabled, or liveness misses a system that stops.
- **Plain `blood test` runs 8 cases of a fuzz test.** Pass `--fuzz 4s` for more.
- **Rare states need tens of thousands of cases.** Three defects of the engine first showed after 1,500 to 11,700 cases. Run `blood test src/engine -k 'fuzz:' --release --seeds START:COUNT` with 40,000 after a change to a resume or a record.
- **A Mac looks up each function that a program names before it starts, at 1.8 us each.** Blood's runtime names 38 that Zig's code does not, which took 7% of a start. `tools/link/late.S` finds the rare ones at their first call, also for Zembed's library. After a compiler or Zembed bump, compare `dyld_info -fixups` with the last release.
- **Apple's linker loses a shared C string whose name starts with `l`.** It merges strings by content, so another object finds no such symbol. Zig's linker accepts it. `tools/library.sh` leaves the 22 of `__TEXT,__cstring` out. Run `swift test` on a Mac after a change to it.
- **A Debug build on a Mac can hang at a cancel.** The stack trace of an allocation swallows it. Under load, `shared_files` hung in 87 of 400 runs, and in none with a `SafeAllocator` of `stack_trace_frames = 0` for both the program and its `std.Io.Threaded`. `tests/scenarios/scenarios.zig` has both, since `journal-fails-cell-two-4` hung in CI, and in 1 of 300 runs of the Zig engine.
- **Zig's linker for macOS misreads `segment$start$__TEXT`.** The program links, and no Mac starts it. `tools/library.sh` renames the symbol, as Zembed does. Start a program on a Mac after a compiler bump.

### Blood performance

- **Count instructions of a whole turn.** `valgrind --tool=callgrind` on an unstripped static `zeptos` (`-Dstrip=false`) names each function of both languages. CPU time can still differ: a resumed turn ran 13% fewer instructions than Zig's and took 3% longer, since the program woke and joined idle threads at its end.
- **Profile first.** Use `blood profile ENTRY --lines`, then `--prove` for the bounds checks left (G:perf).
- **Split a hot path from its slow path.** Mark the small one `@inline` and the other `@cold`, never both on one function (G:perf).
- **Keep `u64` indexes in loops.** `u32` indexes ran 15% to 33% slower in two of three loops.
- **Write SIMD with `std.simd` and a scalar tail,** over byte lanes. A baseline build has SSE2 without a byte shuffle, and a `simd<bool, 32>` that crosses a branch spreads over registers. `core.json.find_escape` shows the form.
- **Mark a tuned function `@inline(never)` when its caller is not tuned.** A function built for speed loses that mark once a function built for size inlines it.
- **Measure copies on musl.** Its `memcpy` ran 2.6 to 6.7 times slower than Zig's, and it frees blocks of about 8 KB and up slowly (#9187). Reuse large buffers.
- **Build Linux programs for `x86_64-unknown-linux-musl`.** An empty static program started in 0.11 ms with 155 KB resident, against 0.59 ms and 1,564 KB with glibc.
- **Order the functions of a shipped binary.** Linux maps text in windows of 64 KB, so the order decides memory and startup (`tools/order` of Zembed).
- **Keep stack frames small.** Threads of a Mac have 512 KB, and an iPhone's fewer to spare. Put a large buffer in a `Vec`.
- **Give a service one pair of layers.** A service compiles its callers again for each pair that `provide` nests.
- **Run the whole benchmark before a change to a hot path lands.** Tests compare results, not time.

### Blood tests and verification

Blood's own tests are an exception to **No unit tests**, by jxom's choice for the port. A module without its row below does not land.

| Module kind | Needs |
| --- | --- |
| Library behind a C or Wasm ABI | `tools/differential/NAME.ts` with equal calls on three seeds or more, and the TypeScript suite unchanged |
| Parser or codec | a differential run or `verify.property` for its laws, and a fuzz test |
| Core with a packet in `specs/` | the packet as a `verify` `Model`, explored to `.Proved`, with `conform` on the shipped `step`, and the scenarios its mutations name |
| Host | the replay cases, the scenarios and the simulations, unchanged |

- **Zig at `d8207ed6` is the oracle, bug for bug.** `tools/reference.sh` builds it. A difference is a decision: state it in the code that makes it and in the commit body, with the oracle that shows Zig wrong. Report a bug of released zeptos to jxom, who decides what `main` releases.
- **Never change a suite, golden, limit or budget to make Blood pass.**
- **A differential call passes what a host can pass.** Where Zig accepts damage that no host sends, narrow the calls and say so in the suite.
- **Plant a bug in each check** and watch it fail. In a Blood test, `verify.breaks(..).assert_caught()` requires it.
- **Only `.Proved` counts as model-checked.** `.Bounded` and `.Sampled` are evidence, not proofs (`pkg/verify/README.md`). State the bounds.
- **Drive the shipped `step`, not a copy.** `conform` replays each edge of the model on the real code.
- **Pin a found failure.** Pass its `bt1_` token through `regress:`.
- **Keep `verify` out of the product.** It is a `test_deps` entry.
- **Queue heavy builds.** One Wasm build takes 1 to 2 GB, and an 8 GB orb runs two at most. `blood check` is cheap.

## Zig rules

These rules come from TigerBeetle, Ghostty, zempo, Bun, libxev, ZLS, the Zig standard library, and the 0.15 to 0.17 release notes. They were collated on 17 Nov 2026 by reading source and notes, not by compiling, so a claim marked unverified needs a check before code depends on it. Explain any departure from these rules in the commit body. The current stable Zig is **0.17.1**, released 2026-11-02 ([download page](https://ziglang.org/download/), `index.json`).

Citation keys:

- **RN15 / RN16 / RN17**: release notes for [0.15.1](https://ziglang.org/download/0.15.1/release-notes.html), [0.16.0](https://ziglang.org/download/0.16.0/release-notes.html), and [0.17.0](https://ziglang.org/download/0.17.0/release-notes.html), cited by section name.
- **TS**: TigerBeetle [TIGER_STYLE.md](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md). zempo vendors it unmodified (diff-checked).
- **TB / GH**: paths in TigerBeetle at `a2a3c706` and Ghostty at `5ebe501a`.
- **zempo**: paths in zempo at `9b5e9a56`.
- **std**: the Zig 0.17.1 tarball, `lib/std` and `doc/langref.html`.

### Version

- **Pin 0.17.1 and check `zig version` first.** `build.zig` does this at comptime. Neither 0.16 nor 0.17 enforces `minimum_zig_version`, so a wrong compiler fails late and with misleading errors. Ghostty also pins 0.17.1. TigerBeetle and zempo pin 0.16.0 (TB `build.zig#L53-L57`), so their idioms need translating.
- **`zig build tidy` rejects the removed and deprecated APIs it can match by text** (the `deprecated` table in `tools/tidy.zig`). The rest of this list needs review. Add an entry to the table when a new one bites.
- **No `usingnamespace`, no `async` or `await` keywords.** Concurrency lives in `std.Io`: "there will not be async/await keywords in the language" (RN15).
- **Use the concrete `std.Io.Reader` and `Writer` with a caller-supplied buffer, and flush.** "the buffer is in the interface, not the implementation" and "don't forget to flush!" (RN15 Writergate). `GenericReader`, `AnyReader`, and `FixedBufferStream` are deleted. Use `.fixed(buf)` (RN16).
- **Format methods need `{f}`.** A bare `{}` on a type with `format` is a compile error (RN15).
- **`std.ArrayList` is unmanaged and `BoundedArray` is gone.** Initialize with `.empty`, pass the allocator per call, and use `initBuffer` plus `appendSliceBounded` for fixed buffers (RN15). `Thread.Pool`, `heap.ThreadSafeAllocator`, and the managed hash maps are removed (RN16).
- **All I/O takes an `Io`.** "anything that potentially blocks control flow or introduces nondeterminism" is owned by it, including clock and entropy (RN16). `main(init: std.process.Init)` supplies `gpa`, `io`, `arena`, and `environ_map`. Environment and args are no longer global (RN16).
- **`std.time.Timer` and `Instant` became `std.Io.Timestamp`** (RN16 Time).
- **Removed in 0.17:** `a ** b` (use `@splat`), `errdefer |err|`, `void{}`, `i0`, `@cImport` (use the translate-c package), and comparing against old optimize tags (now `.debug`, `.safe`, `.fast`, `.small`) (RN17).
- **Deprecated in 0.17:** `@intFromEnum` and `@enumFromInt` become `@backingInt` and `@fromBackingInt`, `std.fmt.allocPrint` becomes `gpa.print`, `DebugAllocator` becomes `SafeAllocator`, `std.builtin` becomes `std.lang`, and `StackFallbackAllocator` becomes `BufferFirstAllocator` (RN17).
- **Three 0.17 changes compile but change behavior.** `@hasDecl` sees only `pub` declarations, `containsAtLeastScalar` swapped its last two parameters, and `@bitCast` on arrays and vectors was redefined (RN17).
- **Build system:** `build.zig` runs in a separate configurer process. Avoid "cache poisoning" (`findProgram`) and prefer `dependOnFileContents` (RN17). `zig build -fincremental --watch` works for "most projects targeting x86_64-linux" (RN17). Loop vectorization is still disabled in LLVM 22 (RN17).
- **Fuzzer:** tests take `*std.testing.Smith` since 0.16, and multiprocess mode and crash dumps were added (RN16). 0.17 made "no changes … to the fuzzer itself" (RN17).

### Memory

- **Every API that allocates takes an `Allocator`, and a library never picks one.** "best to accept an Allocator as a parameter" (std langref, Choosing an Allocator). Never use a global allocator.
- **Allocate up front and bound everything.** Buffers are sized at open, loops have a stated maximum, queues have a cap, and reaching a bound is a typed error. Limits a host can set live in `Limits` in `src/engine` and are pinned by `src/abi.golden`. "No memory may be dynamically allocated (or freed and reallocated) after initialization" ([TS L151-L156](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md#L151-L156)), and "static allocation is a forcing function to ensure that everything has a limit" (TB `docs/ARCHITECTURE.md#L189-L230`). TB enforces it with an allocator that can be switched off after init ([static_allocator.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/static_allocator.zig#L1-L3)). libxev advertises "Zero runtime allocations" (README L39).
- **The hot path allocates nothing.** A streamed token allocates zero times after warm-up, and `src/engine/stream_tests.blood` holds that. Keep it so.
- **Use an arena per request or turn** when a full static design is too strict (langref). The arena is lock-free and thread-safe since 0.16 (RN16).
- **Take caller buffers instead of guessing limits.** "Don't guess. Don't make that choice for the calling code. Accept a buffer as a slice" (RN15, Removal of BoundedArray).
- **Reserve first, then mutate infallibly.** `ensureUnusedCapacity`, then `errdefer comptime unreachable`, gives strong error safety, so a failure leaves state unchanged ([matklad, Reserve First](https://matklad.github.io/2025/08/16/reserve-first.html)).
- **Document ownership and lifetime on every returned pointer or slice** (langref, Lifetime and Ownership). Put `defer` and `errdefer` directly after the acquisition and group them visually (TS L440-L441).
- **Lay data out for the cache.** Use `MultiArrayList` ("memory savings if the struct … has padding", std `multi_array_list.zig:9-19`), 32-bit indices instead of pointers ([matklad, Newtype Index](https://matklad.github.io/2025/12/23/zig-newtype-index-pattern.html)), and comptime size asserts (TS L128-L134). Ghostty stores typed offsets into one contiguous page ([size.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/size.zig#L40-L46)). Kelley's talk adds out-of-band booleans and "encodings instead of polymorphism" ([Vimeo](https://vimeo.com/649009599), read through a third-party transcript).
- **Construct large structs in place through an out pointer** to avoid copies and stack growth (TS L381-L387).

### Errors

- **Separate three failure kinds.** Programmer bugs get `assert` or `unreachable`, expected operating errors get error unions, and unrecoverable environment errors get a fatal exit only in `main`. "Assertions detect programmer errors. Unlike operating errors, which are expected and which must be handled" (TS L104-L107). `fatal` is for when "stopping is the intended end response" ([vsr.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/vsr.zig#L715-L731)). A library returns the third kind to its host rather than exiting.
- **Never assert on bytes from outside the process.** `std.debug.assert` is optimized away in fast and small modes (std `debug.zig:427-440`). Code must not depend on a safe-mode panic to validate data that production accepts.
- **Assert densely.** Average two per function, split compound asserts, and assert both positive and negative space (TS L109-L113, L123, L136). TB keeps assertions on in production (TB `docs/internals/vopr.md`).
- **Use named error sets at public boundaries, never `anyerror`.** `anyerror` is allowed only in a vtable, marked `// tidy: vtable` on the same line. Error sets are codes for control flow, and detail goes through a diagnostics sink ([matklad, Error Codes for Control Flow](https://matklad.github.io/2025/11/06/error-codes-for-control-flow.html), [Diagnostics Factory](https://matklad.github.io/2026/02/16/diagnostics-factory.html)).
- **Propagate OOM in libraries.** Converting it to a crash is an application decision. Bun does this with `bun.handleOom` (`src/CLAUDE.md` at tag bun-v1.3.14).
- **Ship ReleaseSafe where failure cost is high.** zempo ships ReleaseSafe (`docs/COMPILE-TIMES.md`). `zeptos` benchmarks and ships ReleaseSafe.

### Comptime

- **Prefer concrete types and vtables at boundaries.** The old generic writer was "poisoning structs that contain them and forcing all functions to be generic" (RN15). The `Io` vtable has "the upside of reducing code bloat" ([Loris Cro](https://kristoff.it/blog/zig-new-async-io)).
- **Count instantiations.** Each distinct instantiation can increase compile time and binary size. Share one JSON parser, writer, or sort routine across types instead of generating one per type. TB's copyhound lists functions by monomorphized size ([copyhound.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/copyhound.zig#L1-L28)).
- **Use comptime for design checks.** Assert sizes, alignment, and constant relationships (TS L128-L134, GH `src/terminal/page.zig#L163-L171`), and reject wrong build configurations with `@compileError`.
- **Keep metaprogramming simple.** Zig has no declaration-site checking of comptime code ([matklad, Things Zig comptime Won't Do](https://matklad.github.io/2025/04/19/things-zig-comptime-wont-do.html)). Do not force `inline` without a measurement.

### I/O

- **Every API that blocks takes a `std.Io`,** as with `Allocator` (RN16, Loris Cro). Use `std.testing.io` in tests (std `testing.zig:24`).
- **Inject clock and randomness. Pure cores read neither.** zempo's tidy bans `std.Io.Clock`, `std.Io.Dir`, and `std.time.*` in simulated files (`src/tidy.zig:181-195`). Blood's `caps: []` enforces the same for `src`.
- **Propagate `error.Canceled`.** Only the requester may swallow it. Any other code calls `io.recancel()` (RN16 Cancelation).
- **Use `std.Io.Threaded`.** `Evented` is "work-in-progress, experimental" (RN16), and it does not compile on 0.17.x (unverified).
- **Single-threaded builds have no task concurrency or cancelation** (RN16). `io.async` may call the function inline, so wasm code must be correct under that (RN16 Future).
- **Prefer one control thread with bounded queues.** Functions run to completion so preconditions stay true (TS L431-L433). A native addon runs one native thread per runtime, and that thread never touches JS values.

### Performance

- **Sketch first, then measure.** Do back-of-envelope sums over network, disk, memory, and CPU (TS L241-L243).
- **Batch, and push `for`s down and `if`s up** ([matklad](https://matklad.github.io/2023/11/15/push-ifs-up-and-fors-down.html), TS L254-L257).
- **Extract hot loops into standalone functions with primitive arguments** (TS L259-L262).
- **Use `@branchHint` sparingly on proven paths.** It must be the first statement in a branch (langref). Examples: GH `src/terminal/sgr.zig#L196`, TB `src/lsm/binary_search.zig#L110`.
- **Write SIMD as `@Vector` sized by `std.simd.suggestVectorLength`, with a scalar tail** ([GH stream.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/stream.zig#L1302-L1312)). Do not rely on auto-vectorization in 0.17 (RN17).
- **Benchmark release binaries on identical pre-generated inputs,** never in parallel (GH `src/benchmark/AGENTS.md`). Gate pull requests on a startup budget. zempo climbs cheap tiers before a full run and logs every result (`AGENTS.md:113`).

### Binary size

- **Treat ReleaseSmall as its own mode.** It disables safety and is not simply a smaller ReleaseSafe.
- **Set module flags deliberately.** A size-first wasm build uses `.optimize = .small, .single_threaded = true, .unwind_tables = .none, .error_tracing = false, .strip = true, .omit_frame_pointer = true`. These are fields of `std.Build.Module` (std `Build/Module.zig:28-41`), and `link_gc_sections` is on `Step.Compile`. Our wasm step in `build.zig` follows them.
- **Run `wasm-opt -Oz --strip-debug --strip-producers` on shipped wasm.**
- **Rely on lazy analysis and keep exports minimal.** "Zig will only include function calls and features that you actually use" (libxev README L62-L68). Ghostty exports only through explicit `@export` in one file (GH `src/terminal/c/AGENTS.md`). Ours is `src/capi`.
- **Commit byte budgets and fail CI on growth.** Ours are in `bench/budgets.zon`. Raise one only for a change that has to grow the package.
- **Rank by section and symbol before editing source** (TB copyhound).
- **Lower the wasm stack.** Ghostty uses 128 KB because it is "preallocated up front in Wasm linear memory" ([GhosttyLibVt.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/build/GhosttyLibVt.zig#L59-L73)).

### Build

- **GitHub Actions.** Separate YAML sections, jobs and steps with blank lines. Capitalize workflow, action and job display names. Give every step a one- to three-word label, such as `Clone repository` or `Check types`.
- **Pin zembed by commit and hash in `build.zig.zon`.** Use the same revision for the Zig SDK, the npm `zembed` dependency, and Swift. Keep VM tests and proofs in zembed and host scenarios in zeptos.
- **List every file a consumer's build reads in `.paths` of `build.zig.zon`.** The repository's own builds never notice a missing one. A package has no `tools/built.sh`, where `build.zig` stops after the modules and programs that a consumer uses. Verify's `Package · Zig` job fetches an archive of the tree into a fresh project without the Blood compiler, links the C libraries that it pins, and runs `examples/basic.zig`.
- **Tooling is Zig.** Write tools as `tools/*.zig` run by the build, not system tools (TS L476-L493, build system docs, Generating Files). A shell script is allowed only as a bootstrap before a Zig binary exists or as a thin wrapper with no logic.
- **Expose `standardTargetOptions` and `standardOptimizeOption`, and pass config through `b.addOptions()`** ([build system docs](https://ziglang.org/learn/build-system/)). A library does not dictate the consumer's optimization mode.
- **Give each concern a named step.** TB has `check`, `test:unit`, `fuzz`, `vopr`, `ci`, and `test:fmt` (TB `build.zig#L152-L185`). ZLS has `check`. zempo has `tidy`. Ours are listed under **Commands**.
- **Split a large `build.zig` into `src/build/*.zig` structs** when it grows. Ghostty has about 40.
- **Keep the Debug build LLVM-free and libc-free** so incremental rebuilds take about 1 s (zempo `AGENTS.md:76`, `docs/COMPILE-TIMES.md`).

### Tests

- **Write no unit tests** (**Testing**). The Zig integration tests are the scenarios, replay, the simulations, and `bindings/zig/sdk/test.zig`. A test block that no test root reaches is silently absent, so check that a new SDK test ran with `zig build test --summary all`.
- **Use `std.testing.allocator`.** It is a `SafeAllocator` and fails on leaks (std `testing.zig:20-21`).
- **Sweep allocation failure through a host,** such as the Zig SDK on a failing allocator, with `checkAllAllocationFailures`. 0.17.1 fails every resize (`.resize_fail_index = 0`, std `testing.zig:1145-1163`), and 0.17.0 does not.
- **Fuzz every parser of untrusted bytes with `std.testing.fuzz` and a committed corpus.** Keep a registry of fuzz targets and a run of each on main. On 0.17, `--fuzz` prints failures but exits 0 (**Learned facts**).
- **Make determinism the basis of simulation testing.** "all non-deterministic parts of the system are stubbed out", and failures replay from seed plus commit (TB `docs/internals/vopr.md`). A new check needs "a mutation that it catches" (zempo `AGENTS.md:17`).
- **Use self-updating snapshot tests** through `SNAP_UPDATE=1` ([TB snaptest.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/stdx/testing/snaptest.zig#L1-L40)). Review every update. A snapshot is not an oracle.
- **Run TSAN nightly** (`-Dsanitize-thread`) and Valgrind when C is linked (GH `HACKING.md`, Checking for Memory Leaks).
- **Use `--test-timeout`** to catch hung tests (RN16).

### C ABI

- **Use opaque handles for long-lived objects and `extern struct` with a leading `size` field for growable structs** (GH `src/terminal/c/AGENTS.md`). TB exports `tb_client_t` as an opaque `[4]u64` with comptime size asserts (TB `src/clients/c/tb_client_exports.zig#L11-L17`).
- **Return an integer result enum from every export,** with 0 for success and negatives for errors ([GH result.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/c/result.zig)). `_get` and `_set` return it even when currently infallible.
- **Validate enums from C in every build mode.** "Never guard the check with `std.debug.runtime_safety`" (GH `src/terminal/c/AGENTS.md`).
- **Let the embedder supply the allocator** through a C vtable with reserved slots, where a null argument selects the default ([GH allocator.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/lib/allocator.zig#L47-L70)).
- **Freeze the ABI with committed goldens.** "Never update the goldens to get past a failure" (GH `src/terminal/c/AGENTS.md`). Ours is `src/abi.golden`.
- **For wasm with no OS needs, build `wasm32-freestanding`.** Use `entry = .disabled` and `rdynamic = true`, and export alloc and free helpers for JS (GH `GhosttyLibVt.zig`, `include/ghostty/vt/wasm.h`). A full agent that needs an OS uses `wasm32-wasi` with libc. WASI libc is replaced by zig libc in 0.18 (RN17).
- **For N-API, keep one small versioned surface.** Register through `napi_register_module_v1`, type-tag handles, use finalizers, bound every value before allocation, and return numeric outcomes. Do not replace the tagged wrapped object with a numeric pointer.

### Style

- **Naming.** `camelCase` functions, `snake_case` variables, fields, and files, `PascalCase` types.
- **Keep `pub` minimal.** Mark a declaration `pub` only when another file uses it. Remember that `@hasDecl` sees only `pub` declarations.
- **Every module starts with a `//!` comment** that states its responsibility, its model and laws if it has a packet, and the oracle path and revision it was checked against.
- **Comments state invariants and reasons,** not mechanics, and never mention plans, task ids, or earlier versions of the code.

### Sources

- **Confirmed from release notes or std source:** every item under Version, the 0.17.1 date, the `checkAllAllocationFailures` resize behavior, `testing.allocator` being a `SafeAllocator`, the `fuzz` signature, and the `Module` flag names.
- **Not in the release notes read, so unverified:** the 0.17.0 to 0.17.1 differences (the download page links only the 0.17.0 notes), `std.mem.print`, all of `std.fs` being deprecated, and `@memmove` replacing `copyForwards`.
- **Docs disagree:** the 0.17.1 langref still recommends `DebugAllocator`, while RN17 deprecates it.
- **Bun:** `main` is now Rust with zero `.zig` files. Its Zig rules are cited from tag `bun-v1.3.14` (`0d9b296a`). Its `#` private fields belong to Bun's Zig fork, not upstream.
- **Not sourced:** bloaty and tracy appear in none of the files read, and poop appears only as benchmark output in the release notes. zig.guide, Mach, River, http.zig, zap, zig-gamedev, and zig-clap were not consulted.
- **Revisions read:** tigerbeetle/tigerbeetle `a2a3c706`, ghostty-org/ghostty `5ebe501a`, oven-sh/bun `67d1f55f` plus tag `bun-v1.3.14`, mitchellh/libxev `451a2bc0`, zigtools/zls `37521c98`, zempo `9b5e9a56`, and the Zig 0.17.1 tarball.

## Testing

- **Test every observable behavior change.** Add or extend a test that fails on the old behavior and passes on the new. Prefer an end-to-end test through a real host.
- **Record the evidence.** For changes other than bug fixes, an existing test suffices if the commit names it and records the failure it caught. If behavior stays the same, explain why in the commit instead of adding a test.
- **No unit tests.** jxom's rule: every test is an integration test. A test drives a real host end to end: `zeptos` or `zeptos hand` against `zeptos-mock`, the Zig SDK client (`tests/scenarios`, `bindings/zig/sdk/test.zig`), the TypeScript package on the wasm engine, or a seeded simulation of real host code (`bindings/zig/sim`). A test that calls one module in process, such as a core's `step`, a parser, the engine's `command`, `complete`, and `poll`, or a workspace tool's `run`, is a unit test and is not written.
- **Put each behavior in the corpus that reaches it.** A behavior both bindings share is a scenario in `tests/scenarios/scenarios.json`. A `zeptos` command line, its output, and its exit code are a replay case. A race or a crash is a simulation. Prefer extending one of these to a new kind of test.
- **Labs and fuzz targets stay.** jxom keeps the TLA+ labs (`tests/labs`) as model conformance and the fuzz targets of `zig build fuzz` as fuzzing. Every planted bug must still fail an integration test.
- **Unit tests leave as their behavior moves.** Until each module's tests have moved, its remaining unit tests run, and a change does not add new ones.
- **List what no integration test reaches.** If a property cannot be reached through a host, it is named in the commit body for jxom, not checked in a unit test.
- **No fakes of our own code.** Tests drive the real engine, the real host, and real child processes. `zeptos-mock` is the one stand-in, and only at the network boundary: for the model provider, where it checks every request against the provider contract, and with `zeptos-mock mcp` for an MCP server, where it replays the reference server and checks every message against the MCP specification.
- **Every streamed parser is tested at split points** through a host: `zeptos-mock --jitter SEED` splits each recorded reply at seeded points.
- **Fixtures keep their provenance.** Each fixture directory has a `README.md` naming where its bytes come from: a recording, an upstream repository with revision, path, and license, or a hand-written script. Never rewrite a recorded fixture by hand.
- **Replay cases are shared.** `tests/replay/cases.json` drives the native runner and the wasm runner. Add a case there, not in one runner.
- **Waits are bounded and observable.** Wait for a line, an exit, or a file, with a timeout. Never hide a flake behind a sleep or a retry.

## TypeScript

The package in `bindings/ts`, published as `zeptos`, hosts the engine from TypeScript. Some of its rules come from wevm/zyzz (`41fba31`), wevm/ondine (`51ba8db`), and tempoxyz/accounts2 (`8f1edc2`). Engine code follows **Zig rules**.

### Principles

- **zeptos hosts the zeptos engine.** `zig build wasm` compiles it into `zeptos.wasm`. TypeScript owns the public API, WebAssembly loading, and every host capability: storage, model requests, and tools.
- **The public API exposes only what the engine serves.** Record a gap in the commit body. Never fake a capability in TypeScript.
- **Generic agent, durability, turn, and event logic belongs in the engine.** Host-agnostic glue belongs in the root modules. An application's own tools, models, authorization policy, pages, and commands belong in the host repository. Do not reimplement engine behavior in TypeScript (**Layers**).
- **Send models only the engine's native prompts and tool text.** zeptos defines no system instructions, workspace instructions, or tool description overrides. `system` stays an option for hosts.
- **Host-agnostic modules use only standard web platform types.** No Node APIs, no `@cloudflare/workers-types`. Hosts supply platform capabilities through narrow structural contracts such as `Store`, `Provider`, and `Transport`.
- **Every runtime is its own package subpath,** and `package.json` marks no module as a side effect. A page that imports `zeptos/lite` bundles no Node code. `zeptos` adds the default plugins of `defaults()`, a workspace that only a host that reads files opens, and loads in every runtime.
- **Limits come from host policy passed in,** never from constants in this package. A limit cites a protocol, a measurement, or an option.
- **Never silently replay dispatched work.** Report uncertain outcomes instead.
- **Make invalid states unrepresentable.** Model a lifecycle as one discriminated union whose variants carry only what that phase has.
- **The UI is out of scope.** The library emits no English for people: notices and errors carry typed codes, and the UI words them.
- **Zero runtime dependencies.** `src/internal/Emitter.ts` has the surface of eventemitter3 without the package, and there are no Zod schemas.

### Instances, module functions, plugins, and events

- **Every action is a function in the module that owns its concept,** and takes the instance as its first argument, as in ox and viem v3: `Session.cancel(session)`, `Session.send(session, options)`.
- **An instance comes from one `Module.create(options)` call,** or from a parent instance, as a session comes from `Session.create(client, options)`. Something a session holds with its own id, such as a request, is plain data, not a handle. The session's actions take its id in their options (`session.wait({ requestId })` is `Session.wait(session, { requestId })`), and `get` reads its current data.
- **Core actions are also built into each instance** as members bound to the module functions: `session.send(options)` is `Session.send(session, options)`. Each member is a one-line binding, as each member of viem's `tempoActions()` decorator is. Operations that only adapters call stay module functions only.
- **Features are plugins,** as in tempoxyz/accounts2's `Accounts.create({ plugins: [email()] })`. A plugin owns a slice of what the module asks of its host: the configuration it sets (`config`), the host calls it answers (`ops`), and an optional namespace of bound actions injected under its `id` (`actions`). Build plugins with `Plugin.from`. A plugin may also add bound actions to the client under its `id` (`clientActions`).
- **The instance type is `Session<providers, plugins>`,** which merges each plugin's namespace, so `session.clock.now()` does not compile without the plugin whose `id` is `clock`.
- **Two plugins never share an `id` or a tool name,** and a namespace never takes the name of a built-in member or an emitter method. `Client.create` throws `Plugin.ConflictError` or `Plugin.ReservedError`.
- **Providers are model vendors** (`anthropic`). A provider holds its credentials and base URL, and sends its requests through a transport from `zeptos/transports` (`http()`), which is separate from the vendor. The engine names the request path and the provider adds the base URL. The harness (`claude` or `plain`) is a session option the engine runs, not part of the provider.
- **Notifications go to typed event listeners** (`on`, `once`, `off`, `addListener`, `removeListener`, `removeAllListeners`, `listenerCount`), behind a typed event map such as `Session.EventMap`. Callbacks remain only where the library needs a value back: `permit`, plugin `ops`, and host contracts.
- **TypeScript names are camelCase.** snake\_case exists only in wire formats, and the host converts at the boundary, as `Event.fromWire` does.

### WebAssembly boundary

- **`src/internal/Engine.ts` is a thin bridge.** It copies input into linear memory, calls the exports of `src/capi`, and returns output and statuses. Agent logic in it belongs in the engine.
- **Imports never call back into the engine synchronously.** `zeptos_host_op` and `zeptos_host_emit` only queue work. The host answers an operation later with `zeptos_complete`, calls `zeptos_poll`, and delivers queued events after `zeptos_poll` returns.
- **One module instance serves every engine of a client,** and each import takes the engine handle first.
- **Every operation names one `OpKind`.** The host routes each to exactly one plugin or core capability: a `tool` to the plugin that declared the tool, a `permit` to the client's `permit`.
- **The engine returns a status for each command.** The host throws a namespaced error that carries it as a kebab-case `code`, such as `Session.CommandError` with `code: 'busy'`. Error codes are public contract.

### Conventions

- **Treat `exactOptionalPropertyTypes` and `noUncheckedIndexedAccess` as design constraints.** Include `| undefined` when an optional property can explicitly receive `undefined`, and narrow indexed reads before use.
- **Use `readonly T[]` for array types.** Keep mutable arrays only when mutation is part of the contract.
- **Use `type` for project-owned shapes.** Use `interface` only when declaration merging or an external ambient contract requires it.
- **Include `.js` extensions on relative imports and exports** so source stays valid under NodeNext ESM. `tsconfig.json` sets `erasableSyntaxOnly`, so no enums, no namespaces with values, and no parameter properties.
- **Author every source file and script in TypeScript.** `.js` files are banned. Node runs TypeScript natively, so scripts need no build step: `node script.ts`, or `node --import ./scripts/internal/resolve.ts` for a script that imports the source.
- **Import module-shaped internal files as namespaces** (`import * as Store from './Store.ts'`) and access members through the module name. Named imports are fine for types, leaf helpers, and third-party APIs that are not module namespaces.
- **Import Node built-ins as namespaces** unless the neighboring code or API is clearer with a named import.
- **Re-export public module files as namespaces** (`export * as Store from './Store.ts'`). Avoid flattening sibling-module symbols into a barrel. A subpath entry, such as `src/plugins/index.ts`, exports its factories by name.
- **Use static imports.** Reserve dynamic imports for a real runtime or bundle boundary, not dependency-cycle workarounds.
- **Use `import type` and `export type`** where an import or export is type-only.
- **Use functions and plain data for normal APIs.** Classes are limited to errors.
- **Keep error classes in the module that throws them,** ordered alphabetically after its other exports. Extend `Errors.BaseError`, and set `name` to the namespaced form, such as `Session.ClosedError`.
- **Use unions or `as const` objects instead of enums.**
- **Spell string enum values in kebab-case:** `'not-queued'`, not `'notQueued'`. A literal that names an identifier, such as a property, a plugin or provider id, or an op, keeps the identifier's camelCase. A wire format or external protocol keeps its own casing.
- **Prefer `camelCase` constants.** Keep uppercase names only when they mirror an external protocol or established neighboring code.
- **Use `const` generic parameters** when callers should keep literal or tuple types.
- **Default optional option bags in the signature** (`options: fn.Options = {}`), not with `options?: fn.Options` and fallback logic downstream.
- **Name typed option bags `options`.** Use a domain noun only when the value is not an options bag.
- **A function takes at most two positional parameters:** an optional leading instance or inspected value, then one options object. Signatures that a library, framework, or wire contract dictates are exempt, such as WebAssembly host imports and `Store.append(scope, expected, rows)`.
- **Put a function's parameter, return, and error types in a matching `declare namespace`** (`send.Options`, `send.ReturnType`, `send.ErrorType`). Keep a sibling exported type only when several functions share the domain type.
- **Give each module that owns a public contract a `from` instantiator,** read as `Module.from({ ... })`, such as `Plugin.from` and `Store.from`.
- **Avoid inline object types on local variables.** When an explicit local object type improves clarity, name it directly above the use.
- **Do not extract a named type** until it is reused or makes a difficult shape much easier to read.
- **Keep shared domain types beside the module that owns the concept.**
- **Let declared return types constrain intermediate expressions.** Avoid redundant local annotations.
- **Return values directly** unless a binding is reused or gives a complex expression a useful name.
- **Prefer IIFEs with explicit branches and early returns** over nested or complex ternaries. Keep simple two-way ternaries when both branches are easy to scan. For a fallible local derivation, prefer an IIFE over a mutable variable assigned across `try` and `catch`.
- **Never destructure parameters in function definitions,** including arrow functions, callbacks, and methods. Accept a named parameter and destructure inside the body. When normalizing one field, read `options.field` directly instead of creating a second name.
- **Prefer short names whose meaning is clear from local context,** such as `options`, `session`, `entry`, and `fn`.
- **Keep wire formats, ordered tuples, and protocol fields explicit.** Do not alphabetize data whose order has meaning. Request, command, and event JSON keep the engine's field order, since replay compares request bodies with the goldens byte for byte.
- **Avoid new `any`.** Use a precise boundary type, validation, narrowing, or the smallest justified assertion.
- **Separate logical steps with one blank line** in every maintained module, including tests and helpers. Group setup, guard clauses, derivation, mutation or emission, and final returns. Keep a lookup with its guard, related declarations, and consecutive assertions together. Avoid both dense logic and a blank line after every statement.
- **Do not use section-divider comments.** Use exports, TSDoc, and whitespace to show structure.
- **Comment invariants and reasons, not mechanics.** Keep comments independent of plans, task ids, and prior versions.

### Runtime

- **Module scope holds only constants and immutable data.** Module-level caches are banned, since several clients share an isolate. Read `Date.now()` inside the call.
- **Use `crypto.getRandomValues()` and `crypto.randomUUID()`.** `Math.random()` is banned.
- **Await or return every promise.** Mark `void` only with a reason, and run independent calls in `Promise.all`.
- **API keys and tokens never appear in errors, events, or logs.** `console` is banned in `src/`.
- **Validate bytes from outside the process** and throw typed errors.

### Ordering

- **Alphabetize** imports, named specifiers, public exports, type properties, object properties, union members, unordered lists, configuration maps, scripts, and dependencies. Use case-insensitive order.
- **Keep attached documentation with its declaration.** Keep function overloads and their namespace together. Order local declarations alphabetically within dependency-compatible groups. Never cause use before initialization or reorder execution.
- **Keep order that has meaning:** tuples, wire fields, plugin order, middleware order, package file inclusions followed by exclusions, and the fixtures that test those orders. Mark an exception in a nearby comment.
- **In GitHub workflows, keep `name` and `on` first,** then alphabetize. Do not alphabetize prose sections or sequential steps.

### Modules and instances

- **Organize each module file as one namespace** of its public types, constants, functions, and errors. Consumers read calls as `Module.operation(...)`.
- **Prefer stateless module functions for pure behavior.** Do not create an instance when inputs fully describe the operation.
- **When behavior needs dependencies or lifecycle state, expose `Module.create(options)`.** It returns the instance: its data, its emitter, its bound members, and its plugins' namespaces.
- **Construct instances at the application boundary and pass them down.** Do not hide construction in imports or module-scope singletons.
- **Scope an instance to the lifecycle that owns its state,** such as one session, request pipeline, or test.
- **Inject environment-specific capabilities** through factory options, plugins, or narrow structural types. Keep filesystem, network, clock, and platform bindings out of domain modules.
- **Type dependencies by the smallest capability the module consumes,** not by a concrete client.
- **Let bound members close over the instance.** Never return methods that depend on `this`.
- **Keep one authoritative instance value,** and derive related helpers and views from it.
- **Keep mutable caches and registries private to the instance.**
- **Avoid side-effect registration.** With `sideEffects: false`, an import used only for global behavior can disappear from a bundle.
- **Keep transport-independent planning, parsing, and normalization pure.** Put storage and network behavior in thin adapters around it.
- **Keep internal helpers under `internal/`,** and export them only when another module has a real contract with them.
- **Add public modules through the owning entrypoint** as documented namespace exports. Keep the public surface lean.
- **Read a shipped file with `new URL('…', import.meta.url)`** and a Node built-in through `process.getBuiltinModule`, so page and Worker bundles import no `node:` module.

### Type inference

- **Preserve literal inputs through public helpers** when they affect the output type, such as provider ids and plugin namespaces.
- **Keep generic types flowing** from inputs through callbacks and return values. Do not erase them to `any` at an internal seam.
- **Never leak `any`** from public callbacks, options, or return values.
- **Add a `Module.test-d.ts` fixture beside its module** with `expectTypeOf` and expected compiler errors when public inference or narrowing changes. It imports the public entrypoints, and `pnpm check:types` checks it.
- **Revisit inference after changing an API.** Prefer a narrower useful contract over a broad type that merely compiles.

### Documentation

- **Start every module with a `@module` TSDoc comment** before the imports, including entrypoints, internal modules, tests, helpers, and examples. Describe the responsibility, not the filename.
- **Add TSDoc to every public export and every public type property.** Write it with the implementation.
- **Document caller-visible purpose, inputs, output, defaults, errors, and side effects.** State a default with `@default`. Keep low-level wiring in nearby implementation comments.
- **Give each exported function one `ts` example** that imports from a package entry, such as `zeptos` or `zeptos/providers`.
- **No Markdown page repeats TSDoc.** State each fact once, on the declaration it describes. Update the owning entrypoint's comment when a public module changes.

### Tests

- **Runtime coverage is integration-only.** No unit tests, private-helper tests, or per-function suites disguised as integration tests.
- **No mocking, stubbing, fake implementations, module replacements, fake timers, or stubbed globals.** Use the real wasm module, real child processes, and real HTTP. Fixture data is allowed, and so is a host capability that forwards to the real one, such as a recording `fetch`.
- **Model traffic comes from recorded provider exchanges** in `tests/fixtures/`, which `zeptos-mock` replays at the provider's `baseUrl`. `test/Replay.ts` starts it and reads what it recorded.
- **Replay is strict.** `zeptos-mock` checks each request's method, path, and provider contract, and `test/setup.ts` fails a test after it ends when its mock refused a request. Add a contract rule when a live provider rejects a request shape that replay accepted.
- **Keep one runtime test file per module** (`Module.test.ts`) and one type-test file (`Module.test-d.ts`), beside the module in `src/`. Express contexts with named `describe` blocks. `vp test` runs them with Vitest globals, and `vi` is banned.
- **Group tests in a `describe` named after the public function under test,** such as `describe('create')`. The groups run complete flows through public entrypoints.
- **Import public modules from `'zeptos'` and its subpaths,** not relative paths. Test helpers under `test/` are the exception.
- **Each plugin's suite runs a session with and without the plugin.**
- **Test durability by restarts** once sessions resume from the store: dispose a session, create a new one on the same store, and assert the recovered state.
- **Assert observable results** with `toStrictEqual` on the whole result, or with inline snapshots (`toMatchInlineSnapshot`, `toThrowErrorMatchingInlineSnapshot`) reviewed on every update. Leave out or normalize only nondeterministic fields. Never derive expected output from the implementation under test.
- **Test behavior, not call tracking.** Make a hook or listener produce a distinguishable result instead of counting calls.
- **Add an integration regression scenario for every bug fix.**
- **Use bounded waits for observable conditions,** isolate real resources, and clean them up after success or failure. Never hide flakes with sleeps or retries.
- **Exclude colocated tests and type fixtures** from published files.

### Workflow

- **Build the engine before the suites.** `zig build` writes `zeptos-mock`, `zeptos`, and `zeptos-counted` (counted task ids, for the background cases of `src/plugins/workspace.test.ts`), and `pnpm build:wasm` writes `zeptos.wasm` and `zeptos-workspace.wasm` to `src/internal/`, which the client and the tests load.
- **Run the smallest check that covers the change,** such as `pnpm test --run src/Session.test.ts`. The `Store.postgres` cases and `examples/postgres.ts` need `ZEPTOS_POSTGRES_URL`, a Postgres server the suite may create databases on, and fail without it. Run `pnpm check:types` after TypeScript changes.
- **`pnpm check` runs formatting and syntax-only lint with fixes.** Inspect and keep only task-related changes. CI runs `vp check` without fixes.
- **`pnpm test:coverage` fails below the thresholds in `vite.config.ts`.** Raise them as coverage grows.
- **`pnpm test:pack <tarball> --runtimes bun,deno,workerd,browser` lints a packed tarball with `publint --strict` and `attw --profile esm-only`, installs it** into a temporary project, and runs a turn through its published entrypoints on Node, then on Bun, Deno, workerd under `wrangler dev`, and headless Chrome from `CHROME`. CI packs it with `zile publish:prepare` and `pnpm pack`.
- **Run `git diff --check`** and inspect the final diff before reporting completion.

### Layout

- **`src/`:** flat PascalCase modules with colocated `*.test.ts` and `*.test-d.ts`. `src/index.ts` is `zeptos`, and `src/lite/index.ts` is the same API without default plugins. `src/plugins/`, `src/providers/`, and `src/transports/` are its subpaths, each with an `index.ts`.
- **`src/internal/`:** unexported helpers and the engine bridge.
- **`test/`:** helpers the suites share, such as `test/Replay.ts`.
- **`examples/`:** scripts written as a consumer writes them, run with `pnpm example <file>`, which loads `.env` (see `.env.example`). They name no test origin. `examples/_test/examples.test.ts` runs each one in its own process against `zeptos-mock`, and `examples/_test/setup.ts`, loaded with `--import`, sends its Anthropic requests to the mock.
- **`scripts/`:** build scripts in TypeScript, such as `scripts/wasm.ts`.

### Tooling

- **Declare package dependencies with `catalog:` references.** Keep versions in `pnpm-workspace.yaml`, never inline in `package.json`.
- **Prettier is banned.** Vite Plus formats with oxfmt and lints with oxlint, configured in `vite.config.ts`.
- **zile builds the package, and TypeScript 7 checks it.** `zile` rewrites `package.json` to point at `dist`, so it runs only to pack, on a manifest restored afterwards.
- **Put scripts, devDependencies, and packageManager before `[!start-pkg]` in `package.json`.** Package metadata and runtime dependencies follow it, and only they are published.

## Abstractions

- **Start concrete, extract later.** Wait for three concrete uses before a general helper unless a hard boundary already exists.
- **Inline arguments.** In code and examples, inline single-use values and write options directly at every call site. Share the resource, not a `config` object. Write `Client.create({ providers: [anthropic({ apiKey })] })`, not a `providers` constant used once.
- **Prefer duplication over the wrong abstraction.** An abstraction that needs a flag or a mode per call site is the wrong one. Inline it.
- **One authoritative copy.** Limits, texts, schemas, and constants live in one place and everything else derives from them.
- **No wrapper that only renames.** A new layer must narrow a capability or add a contract.
- **Optimize for change, not DRYness.**

## Size and speed

- `bench/budgets.zon` holds the binary, wasm, startup, and one-turn budgets. They are Linux measurements, so CI checks them on Linux only.
- Raise a budget only for a change that has to grow, with the bench table and the cause (a per-function profile for wasm) in the commit body.
- Benchmarks measure ReleaseSafe stripped builds, as shipped. Run baseline and candidate on the same machine, in alternating runs, with nothing else running. Orb timings vary by 20% or more.
- Never claim a size or speed advantage over another harness without a matched bench row for both.

## Paid model calls

- No paid model call without jxom's approval, for each run.
- Never print, write, or commit a key. `ANTHROPIC_API_KEY` stays in the environment of the process that needs it.

## Prose

These rules govern Markdown, code comments, TSDoc and Zig doc comments, error messages, `zeptos` output, commits, and pull requests. Beyond this repository's own, they come from the same three repositories as the TypeScript rules.

### Voice

- No semicolons and no em dashes in prose. `zig build tidy` checks `AGENTS.md`, `README.md`, and `specs/`. Inline code and code blocks are exempt.
- Plain technical words. Do not use emoji.
- Write about the code, not the reader. No second person outside interface copy, such as `zeptos` output.
- Describe behavior in technical terms, not by the experience it produces. Prefer precise verbs (returns, sends, rejects, emits, throws) over conversational ones (hands, gets, gives, tells, knows).
- State invariants and reasons the code cannot show. Leave out justification the code already makes plain.
- Write numbers with their units and their source: "184,948 bytes, `zig build bench -Drounds=10`".
- Do not document planned behavior as if it exists. Say "lands in M<n>".

### Sentences

Apply its writing rules, not its dictionary.

- Use the short, common word: "use", "start", "before", "about", not "utilize", "commence", "prior to", "approximately". Technical names are always valid.
- Use one word for one thing, and give each word one meaning. Do not switch synonyms for variety. The terms here are core, engine, host, harness, session, turn, packet, law, and oracle.
- Keep an instruction to 20 words or fewer and a description to 25. Give one instruction per sentence.
- Put a condition before the instruction it controls: "If Java is missing, run `tools/ci/install.sh` first."
- Use the active voice. Use the passive only when the agent is unknown or not important.
- Use simple tenses. No progressive or perfect form as the main verb.
- Stack at most three nouns, except in a technical name. Keep "the", "a", and "this".
- Vary how sentences start, but keep each one simple.

### Documents

- Headings use sentence case. Headings in `AGENTS.md` are short labels. A step heading is an imperative. No questions, and no gerunds outside papers.
- **Specs.** Follow [`specs/template.md`](specs/template.md), whose section order `zig build tidy` checks. Write a specification that a technical reader who is new to the project can learn from. Define each term before its use. State behavior independently of test cases, and keep scenarios and sample programs out of Motivation. State what an application needs as a contract, without the application's name.
- **Spec math and diagrams.** Write formulas in GitHub's Markdown math, `$...$` and `$$...$$`, and derive a bound from its terms. Write `\thinspace` for a space, since GitHub strips the backslash of `\,` and `\;` and does not define `\medspace`. Use ASCII for layouts and timelines, and Mermaid for state machines and flows. Draw no other graphics.
- **Spec verification.** Give each config its bounds and its distinct states. Then state what the model leaves out and which gaps no check covers.
- **Prior art.** Cite standards clauses, original papers, and code of established systems under `### Prior art`. Open each source first, and state in one sentence which design choice it informs.
- **Research.** Link the chapter's `research/README.md` under `### Research` in its references, by the paper's title. Titles and headings name a topic, and counts and findings stay in the text. Write "Reasoning formats across providers", not "Fifteen of 21 hosts return something beyond text, in five shapes". Follow the shape of [the providers paper](specs/014-providers/research/README.md).
- **Paper structure.** Open with a short abstract that states the problem and the result. An introduction defines each term before its use. Present the design, and state what it guarantees with the reason it holds, as a numbered proposition and a proof where the argument is short. Close with `## Alternatives`, `## Limits`, and `## Evidence`. Connect the sentences into an argument that a reader new to the project can follow, without slogans. The chapter's laws remain the contract.
- **Research diagrams.** Show a concrete ASCII diagram in the introduction of each paper and supporting study. In a paper, trace one example through the design before `## Evidence`. In a study, show the experiment and its control. Label the decision, what changes, and the observable result. Distinguish proposals and rejected paths from current behavior.
- **Diagram review.** Use a `text` fence, spaces, and at most 76 columns. Read the diagram without the surrounding prose. Check arrow alignment, values, and outcomes against the code.
- **Evidence.** Put experiments and measurements under `## Evidence` at the end of the paper. Link longer studies in `research/evidence/` from that section. Include the workload, control, result, limits, and reproduction steps.
- `README.md` has this shape: Features, Quickprompt, Install, Usage, a Walkthrough with one feature label per heading, and Development. It lists only what ships today, has no callouts, and never mentions plans, milestones, or what is not served. Install shows `npm i zeptos`, `pnpm i zeptos`, and `bun i zeptos`. Each example shows its usage in context, from the imports through `Client.create` to the call, and runs against `zeptos-mock`. Commands name `zeptos`, not a path into `zig-out`.
- Keep a paragraph to one topic. In a record, at most six sentences. In a guide or README, two or three sentences and at most 50 words. At most three paragraphs per section.
- Use bullets for enumerable content, tables for comparisons and mappings, and a numbered list for steps. Start each item of a list of topics with a bold label.
- Use a diagram, not prose, for a flow. Keep it to about 12 nodes or 15 arrows.
- Mark a planned API with a `> [!NOTE]` callout scoped to what it affects. Use a warning callout only for a security caveat or an environment pitfall.
- Write for a reader who knows coding agents and model provider APIs, but not zeptos. Explain a mechanism through the oracle it follows, cited by path and revision.
- Define a term once and link it at its first use. Link at the point of use, and only to pages that exist.
- Check facts against the code. Update docs and TSDoc in the same change as the behavior, and run each example.
- Give every code block at least one comment above the code it describes. JSON is exempt. Each snippet runs as copied, from the repository root, and stays under about 60 lines. When setup differs by host (Zig, C, WebAssembly, TypeScript), show each one.
- A guide holds Overview, Walkthrough, Use cases, and Next steps, in that order. The API reference is TSDoc.

## Commits

- **Subject lines are conventional commits** in the form `type(scope): summary`, as the history does: `feat(engine): run tool calls with Claude Code's prompt and tools`.
- **The type is one of** `feat`, `fix`, `refactor`, `perf`, `test`, `docs`, `build`, `ci`, or `chore`.
- **The scope is optional and names the area:** `core`, `engine`, `host`, `workspace`, `cli`, `sdk`, `ts`, `spec`, or `agents`. Leave it out when a change spans several.
- **The summary is an imperative in lowercase,** with no trailing period: `add`, `fix`, `move`, not `adds` or `added`.
- **A breaking change adds `!` before the colon** and a `BREAKING CHANGE:` footer that states the migration.
- **A `fix:` commit adds or edits a test source:** a scenario, a replay case, a simulation seed or property, or a planted bug.
- **The body says what changed and the evidence,** in a few wrapped lines, and stands alone for a reader who has not seen the thread.
- **State the change, not the reason.** Name what changed in the codebase's identifiers, and leave "because", "so that", and "in order to" out of the subject.
- **Keep a pull request title conventional and accurate as the branch grows,** since a squash merge makes it the commit on `main`. Keep the body short: the problem, the resulting behavior, one small example, and one validation line.
- **A pull request that changes the public API has an API changes section:** each change in its own `ts` fence as used, followed by one sentence. Mark a breaking change with **Breaking**, the old shape, and the migration.
- **Open a pull request for each change, and merge it without waiting for CI.** First run the checks in **Verification** for what the change touches. Keep each pull request to one logical change, not a record of iterations.
- **Address every open automated review comment before merging, for up to five rounds.** Codex comments on a pull request's lines. A lower Uphill score or a Socket alert counts as a comment too. Fix each problem, or reply with the reason it stays. A round is one push and the reviews it brings. After the fifth round, merge and list what remains open in a comment.
- **Merge without waiting for a review that has not arrived.** Whoever merged the pull request still handles its late comments, in a follow-up pull request. A follow-up continues the same count of rounds.
- **Push every commit.** jxom's rule: no work stays unpushed.
- **Preserve work you did not make.** Never revert, clean, or overwrite changes in the tree unless asked.
- **Never commit generated output:** `zig-out/`, `.zig-cache/`, `node_modules/`, or `/tmp` graphs.

### Release notes

Release writes the changelog and the GitHub release from the commits since the last tag, as wevm/zembed does. `feat` and `perf` commits list under Features, `fix` under Fixes, and `!` under Breaking changes. `refactor`, `build`, and `chore` appear only in a release that has none of these. `docs`, `test`, and `ci` commits start no release and never appear, so use them only for a change that ships nothing.

- **Version.** A breaking change bumps the minor version and resets the patch. Any other release bumps the patch. Only the tag carries the version commit.
- **Subject.** Write an imperative subject that a user of the package understands, since its past tense becomes the release note. A squash merge takes the pull request's title. Use `test` or `ci`, not `fix`, for a repair to a simulation, a check, or a tool, so it stays out of the notes.
- **Commit body.** Put `Release example:` on its own line before each triple-backtick block. The planner copies only marked blocks. Keep them in the final commit when squashing.
- **New features.** Show each feature with a minimal call in the language of the example. Copy it from a working example.
- **Breaking changes.** For each `!` change, show the migration in a `diff` block.
- **Preview.** Run `pnpm --dir bindings/ts release:plan` after committing, and check each bullet.

````text
feat(sdk): add sandbox files

Release example:
```ts
sandbox({ files: { 'notes.md': '# Notes' } })
```

refactor(sdk)!: rename run to send

Release example:
```diff
-await session.run('Fix the test')
+await session.send('Fix the test')
```
````

## Host safety

- Fix a red Verify or Main run on `main` in a separate thread (**CI**).
- No paid model call without jxom's approval.
- Never kill processes by pattern. Kill the pid you started, or close the stdin pipe of `zeptos-mock`.
- Keep scratch files and TLC metadata in `/tmp`, never in the tree.

## Learned facts

- **kcov reads only LLVM's line tables.** The self-hosted backend's DWARF gives kcov no lines, so `zig build coverage` builds an LLVM twin of each program. A process under kcov cannot run another under kcov, and kcov does not follow `exec`, so a test that spawns `zeptos` runs twice: once under kcov, once with `zeptos` behind a stand-in that runs it under kcov.
- **A SIGKILL to kcov leaves the program it traces running.** The coverage stand-in becomes kcov, so a test that crashed `zeptos serve` left it alive with its store locked. `watch` in `tools/coverage.zig` kills the program once kcov is gone.
- **`Dir.readFileAlloc` returns nothing for a file under `/proc`.** Such a file has size 0. Read it through `readerStreaming`.
- **`std.Io.Threaded` panics on a connect with a timeout.** Zig 0.17.1's `netConnectIpPosix` stops with `TODO implement netConnectIpPosix with timeout`, so `cancelLogin` in `bindings/zig/host/login.zig` connects without one and bounds the call with `within`.
- **Two Bash calls with equal sleeps finish in either order.** A scenario that records the order of parallel results gives each call a different sleep.

- **`flock` locks belong to an open file, not a process.** Two `Inbox.open` calls in one test process conflict as two `zeptos` processes do, so the inbox tests need no child process.
- **`zeptos-mock` exits when stdin closes.** A background job started with stdin from `/dev/null` exits at once. Start it as `sleep 600 | zeptos-mock ...` or behind a fifo, and read one `{"port":N}` line from stdout.
- **Recorded fixtures have no request bodies.** `request.body` is null in the recorded fixtures, so replay checks method and path, and `zeptos-mock` checks the body against the contract rules instead. Byte equality of bodies comes from `tests/golden` goldens.
- **The lab and mutate steps read TLC graphs from `/tmp/zeptos-graph-<config>.dot`.** They depend on the dump step in `build.zig`, so run them through `zig build`, not by hand, unless you pass the same graph.
- **`tidy` skips any path containing `fixtures`.** Prose and Zig rules do not apply to recorded bytes.
- **`std.process.run` fails on long output instead of capping it,** and waits on pipes held by background children. The workspace Bash tool uses its own reaper that kills the process group.
- **`pnpm pack` after `zile publish:prepare` prunes `node_modules/.bin`,** since the prepared manifest has no devDependencies. Restore `package.json`, delete `package.tmp.json`, and run `pnpm install` before using the tools again.
- **`tools/mutate.zig` patches a copy and sets `ZEPTOS_MUTANT`.** The `tests/labs/*_check.sh` wrappers check that copy, so a mutation that does not apply exactly once is an error, not a pass.
- **`tools/plant.zig` clones each function that a bug changes, and its callers up to an entry.** Blood has no cheap global for a pure function to read. The entry compares the number of the bug, which the engine holds in its limits and an export reads from the C half. A bug in a constant, or in a whole function, works. A `find` that spans two functions does not, and a bug may not change a signature or a struct.
- **A line `not seen by this check` from `mutate` can hide a call that the tool missed.** The row passes, since its integration check must catch the bug. Eight bugs of the queue and compaction labs read so until `tools/plant.zig` followed calls on locals. A lab that should catch such a bug is a reason to look for its `walk_planted_<number>` in `/tmp/zeptos-planted-*-labs`.
- **Blood reads the `package.blood` of every workspace member.** A script that builds a copy of the tree copies `tests/labs` too, or Blood refuses the workspace.
- **`/tmp` is a link to `/private/tmp` on macOS.** The workspace reports resolved paths, so a test that expects a path it created under `/tmp` must resolve it first (`realPathFile`). Linux CI never shows this, which is one reason CI runs on macOS too.
- **Claude Code tells Opus 5.5 to work through Bash.** In bypass permissions mode it steers `claude-opus-5-5` to read and edit with `cat` and `sed` (`src/core/harness/claude/bash-first.json`), and zeptos sends that steer.
- **`zig build` caches its configuration without the environment.** A changed `WASM_OPT` or `TLA2TOOLS_JAR` has no effect until the command line changes, so CI passes `-Dwasm-opt=` and `-Dtla2tools=`. `ZEPTOS_SCENARIO_UPDATE=1` wrote no golden until the command line changed. A command line that once ran with `ZEPTOS_SCENARIO_UPDATE=1` keeps updating until it changes again. `--cache-poison=poisoned` configures from the current environment every time.
- **TypeScript sessions always journal.** `Session.create` sends `journal: true`, so whether their tool calls overlap is decided by the engine's journal path, and a change to batching shows in the TypeScript host only when journaled batches run together.
- **std zeroes a 256 KiB thread-local signal stack in every thread.** `std.options.signal_stack_size` reserves it for the segfault handler, and TLS setup clears the whole area, so each thread costs 256 KB of RSS unless the root sets it to null, as `zeptos` does.
- **workerd answers like Node.** With a 2026 compatibility date it reports `process.versions.node`, returns a `node:fs` over its bundle from `process.getBuiltinModule`, with `cwd()` at `/bundle`, and throws `ERR_METHOD_NOT_IMPLEMENTED` from `child_process`. Its `import.meta.url` is undefined, so `defaults()` checks for a `file:` URL besides `node:fs`.
- **`git checkout -- package.json` after packing drops uncommitted manifest edits.** CI restores the manifest that way after `zile publish:prepare`. A local pack run with an edited manifest copies it aside first and restores the copy.
- **`pnpm build:wasm` does not rebuild `zeptos`.** `src/plugins/workspace.test.ts` compares the wasm host with `zig-out/bin/zeptos`, and `verify` does not reinstall it either, so after an engine change run `zig build` before `pnpm test`, or the test compares a stale native binary with a fresh wasm engine.
- **A background command that ends within milliseconds races the tool round.** zeptos finds `echo bye; kill -TERM $$` ended before it answers the next call, so its notice follows the round's results, and the timing differs between runs. Host tests check that case, not replay.
- **`std.process.Child.kill` sends SIGTERM, and `File.writer` writes at positions.** A test that crashes a host sends `std.posix.kill(child.id.?, .KILL)`, since `kill` lets it clean up. A writer from `File.writer` overwrites from offset 0 when its file is shared with an earlier writer, as `(zeptos ...; zeptos ...) > log` shares stdout, so `zeptos` writes stdout and stderr through `writerStreaming`.
- **Bash does not see a variable with a `TOKEN` name part.** The workspace drops it from the command's environment, so `ZEPTOS_CLAUDE_TOKEN_URL` never reaches a fixture's command. The login replay check writes the issuer URL to a file instead.
- **A child's completion lands where its turn ends.** zeptos routes it then and steers it into a running parent turn, so a scenario without a sleep records a race. Each agent script orders the sessions with a Bash `sleep` or a file one session touches and another polls for. A parent that must read a second completion in the same turn runs Bash `sleep 2` on the first.
- **Independent replays need fresh workspaces.** A stale `root-read` from the resident run let the parked child finish early in `agents-nested`. Keep files between runs only for a resume.
- **Mail for a node in Bash kicks its workspace.** The drive loop serves mail only between operations, and a tool's answer sends the next model call at once, so `hookPost` in `bindings/zig/host/tree.zig` ends the `waitAny` and the loop serves the mail first. Without the kick a completion that arrived during Bash missed the next call.
- **`std.http.Client.fetch` links std's flate and zstd decoders, and `std.base64.url_safe_no_pad` links two decoders.** They added 80 KB and 4.9 KB to `zeptos`, in that order. The host sends requests with `request`, `receiveHead`, and the plain body reader, and builds a `Base64Encoder` from the alphabet.
- **`@min` with a comptime bound narrows its result type.** `@min(n, 128 << 10)` is a `u18`, so a later `size << 3` drops the top bits without a safety check. Give the result an explicit width (`const size: usize = @min(...)`) before shifting it, as `writeZstd` in `bindings/zig/host/net.zig` does.
- **BSD `wc` pads its counts with spaces, and GNU `wc` does not.** A probe or golden whose command output comes from `wc` differs between the macOS and Linux CI runs, so recorded commands print with `head` or `cat` instead (`tests/golden/hand-pricing`).
- **macOS `openat` with `O_CREAT` can return `ENOENT` while another process renames a file in the same directory.** Four `zeptos` processes on one login saw it in 6 of 240 rounds, so `takeLock` in `bindings/zig/host/login.zig` repeats the open within its wait.
- **A simulation finds a race only where the clock can stop.** File calls on the sim's `std.Io` take no virtual time, so two processes overlap only when a call waits. `stall_ms` makes file calls wait a seeded time, and without it the login sim missed a login saved in place.
- **A file's `mtime` in a sim is virtual time.** The sim's clock starts at its own epoch, so a real `mtime` reads as hours in the future and a stale lock never ages. `bindings/zig/sim/io.zig` stamps each file it creates or writes with the virtual time.
- **The sim's futex words live outside any growing list.** A task waits on an address, and a list that grows moves its items, so the wake went to a new address and the waiter hung. Listener and channel words live in heap objects (`bindings/zig/sim/io.zig`).
- **Host code may call `std.posix` on an `Io` handle directly.** `hand.zig` sets `TCP_NODELAY` with `std.posix.setsockopt`, which reaches `unreachable` on a bad descriptor, so each sim socket holds a real socket that is never connected.
- **On macOS a command can inherit another command's pipe.** macOS has no `pipe2`, so std marks a pipe close-on-exec after it opens it, and a process that another thread starts in between holds it. A short command then answers only when a long one ends, which fails `generic-agents-reprompt` at requests 7 and 8. Start processes through `bindings/zig/host/spawn.zig`, which starts one at a time there.
- **A count of messages fills no topic's socket.** A topic keeps 1 MiB for a slow reader and drops the oldest, so a slow stream sent 3 of 48 long messages, which the sockets held. A test that needs the server to end such a stream publishes until it does (`bindings/zig/sdk/test.zig`).
- **macOS refuses `SOCK_CLOEXEC` in a socket's type** with EPROTONOSUPPORT, where Linux accepts it. `bindings/zig/sim/io.zig` sets `FD_CLOEXEC` with `fcntl` after the socket opens.
- **A fiber's first frame needs a zero return address.** Debug `SafeAllocator` unwinds the stack on each free, and on macOS the unwinder followed a stale link register past the fiber's stack, faulted, and deadlocked in the fault handler.
- **A mutant that does not compile fails its check like a caught one.** The check scripts of `tests/labs` exit 3 when the build fails, and `tools/mutate.zig` counts that as missed.
- **`zig build --fuzz` exits 0 when a fuzz test fails.** It prints `failed with error.X` and saves the input to `.zig-cache/f/crash`, so a script that runs it checks the output, not the exit code. A planted bug in the SSE parser was found in 1,090 runs and the command still exited 0.
- **The fuzzer searches only the first fuzz test in a test binary.** A binary with three fuzz tests ran 958,507 inputs on the first and none on the others, so `zig build fuzz` builds one binary per test with a name filter.
- **A comptime-built slice returned from a function reads as undefined at runtime.** Return a pointer to a `comptime` array instead.
- **A fresh fiber on x86_64 starts with its stack 8 bytes below a 16-byte boundary,** as if a call pushed its return address, as `std.Io.Uring` starts one. Debug builds ran without it and ReleaseSafe crashed.
- **`std.json` writes an empty `[]const u8` as `""` and an empty tuple `.{}` as `[]`.** zeptos parsed the metrics run's first replies, and Codex and another harness refused them, so fixtures built in Zig write an empty array as `&[_]u32{}` and an empty object as `@as(struct {}, .{})`.
- **Some harnesses take their directory from `PWD`, not the process's cwd.** A run spawned with another cwd but the inherited `PWD` ran its tool calls in the repository root, so `bench/metrics.zig` sets `PWD` for every run.
- **macOS runners run workflow steps in bash 3.2, which cannot parse a `case` inside `$(...)`.** It reads the first pattern's `)` as the end of the substitution and fails with `syntax error near unexpected token ';;'`. Every nightly macOS sim failed at that step, so a step's `case` assigns a variable instead.
- **`readSliceShort` waits for a full buffer or the end of the stream.** The metrics runner read stdout with it, so every harness's marker was stamped at exit and render equaled tail for all ten. A reader that stamps arrival reads with `fillMore` and drains `buffered()`.
- **Node strips types file by file when it runs TypeScript source.** Importing zeptos from `src/` took 140 ms and 30 MB more than the same files built with tsc, so a measurement of the package runs the built files, as npm ships them.
- **Bun's first wasm compile costs about 10 MB, whatever the module.** Compiling `zeptos.wasm` alone peaked at 25.3 MB against 12.3 MB for an empty script, and the tree and workspace modules each cost as much alone. JSC's compiler options changed none of it. V8 compiles lazily and added 0.7 MB.
- **npm hard-links a platform binary into two packages.** Claude Code's 381 MB binary sits in `claude-code/bin` and `claude-code-linux-x64` with one inode, so an install size counts each inode once.
- **Codex CLI 0.171 offers tools only to model ids it knows,** such as `gpt-5-codex`.
- **TypeScript `Session.create` emits a resumed turn's events before it returns.** A listener attached after `create` misses an interrupted tool result, so a host that reports a resume reads `log/<id>` from the length it had before `create` (`test/StoreSession.ts`).
- **Claude Code's prompt differs between runs unless it stays offline.** Without `DISABLE_TELEMETRY=1` and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` it fetches feature gates, and three captures in a row sent three system prompts. `ENABLE_TOOL_SEARCH=false` keeps every tool's definition in the request instead of behind tool search (`tools/capture.zig`).
- **Claude Code asks for a summary twice when the reply is no summary.** The second request adds a paragraph, so `capture` takes the first `/compact` request.
- **Codex CLI retries a refused request five times, and Claude Code first sends `HEAD /api/hello`.** `capture` sets `request_max_retries=0` on Codex's provider and reads only the POST requests.
- **Bun's `node:child_process` is slow to start.** It costs 1.5 to 2.4 ms to load and 5.7 to 8.9 ms for its first spawn, where `Bun.spawn` takes 1.8 to 3.5 ms. The workspace uses `Bun.spawn` on Bun, which vitest covers only through `pnpm test:bun`.
- **JavaScriptCore compiles a whole wasm module up front.** `zeptos.wasm` adds 6.5 MB of RSS at compile on Bun, before any call, so the engine's code size, not its data, sets the TypeScript row's memory.
- **A steer preempts a Code Mode cell.** An urgent message or a completion that reaches a node during a cell makes its `exec` yield with `Script running with cell ID N`, where a direct Bash call held the turn until it ended. A tree fixture converted from direct calls answers that yield with a `wait`, or the parent acts on the steer before the event it waited for (`tests/fixtures/zeptos/cell-agents-relative.json`).
- **The sim's `spawning` names only the task just made.** `concurrent` yields after it makes a task, and a socket or task another fiber made in that window used to join the new process, so killing that process killed the proxy's pumps in the hands sim. `concurrent` clears `spawning` across the yield.
- **A hand keeps an unacked reply by request id for its whole life.** A brain that starts its ids at 1 on each attach reads a reply kept for an earlier brain's call as its own, so each attach draws its first id at random below 2^52 (`firstId` in `bindings/zig/host/hand.zig`).
- **A hand answers no frame it cannot decode.** An `Execute` input is raw JSON in the frame, so a cell's code goes in as a JSON string. A bare script made the frame unreadable, and the brain waited for a reply that never came.
- **`std.Io.Select` runs its tasks as a group.** `within`, the timer race in `bindings/zig/host/login.zig`, starts the call and its timer as group tasks, so a sim process killed during a refresh holds group tasks. `killProcess` in `bindings/zig/sim/io.zig` used to assert it held none, and aborted the login sim.
- **Node's `'pipe'` stdio is a socketpair, not a FIFO.** A child's `[ -p /dev/stdin ]` is false under Node and true under `std.process.spawn`, so `group_guard` in `bindings/zig/host/workspace.zig` tests `-S` too. `Child.wait` and `Child.kill` close a piped stdin, which ends the guard's sentinel.
- **A late cancel signal breaks `connect` on macOS.** `std.Io.Threaded` calls an interrupted `connect` again, macOS answers `EISCONN`, and a Debug build panics. 2 of 200 rounds of 16 sessions on `examples/server.zig` crashed. Host code connects through `over` in `bindings/zig/host/dialer.zig`.
- **A Debug `SafeAllocator` on macOS can swallow a cancelation.** Its stack capture takes a cancelable lock in `std/debug/SelfInfo/MachO.zig` and drops the error, so an alloc or free during a pending cancel acknowledges it and later waits ignore it. Code that must not be canceled blocks cancel protection, and a test that cancels a task gives it a `SafeAllocator` with `stack_trace_frames = 0` (`Turn` in `bindings/zig/host/drive.zig`). `std.testing.io` allocates from the test allocator too, so a test that ends a stream calls `keepCancels` first (`bindings/zig/sdk/test.zig`). Without it, 4 of 33 loaded runs of the SDK suite hung.
- **A run step that inherits stdio holds the build runner's stderr lock until it exits.** A `has_side_effects` run with default stdio inherits it (`lib/compiler/Maker/Step/Run.zig`), so every check in `verify` ran one at a time, and Linux CI took 66 minutes. `parallel` in `build.zig` pipes stderr instead, which the runner prints when the step ends after a `failed command:` line, even on success.
- **`zig build`'s `-j` slots hold run steps that wait.** Replay, the scenarios, and the SDK tests sleep on fixtures and child processes, and each holds a slot, so compiles queue behind them. Zig 0.17.1 runs at most one step fewer than the machine has cores by default (`std.Io.Threaded`), and `verify -j8` took 173 s where the default took 343 s on 4 cores.
- **Parallel lab walks can exhaust an 8 GB orb.** Two journal mutants walking `journal-cells-lab` at once got the build killed by the kernel's OOM killer. A lab's `rss` in `build.zig` sets `max_rss` on its walks and mutants, which the build runner reserves before it starts them. Zig 0.17.1 reads a run step's peak RSS before it waits on the child, so it never checks the claim, and the claim only schedules.
- **Parallel Lean runs can exhaust an 8 GB orb too.** Each `lean` process of `zig build proofs` takes about 550 MB, so beside other work pass `-j2`. The kernel's OOM killer otherwise ends every job of the cgroup, and a killed job writes no exit line.
- **`-Dfull` leaves 12 GB of lab graphs in `/tmp`.** Each lab config dumps its state graph and a liveness graph, up to 1.1 GB each, and `compaction-wide` alone holds 1.6 GB. The full job on `ubuntu-24.04` ran out of disk at `6ace39d`, so it frees the runner's unused toolchains first, as the mutants job does.
- **TLC writes a `_TTrace_` spec beside the module for every violation.** Rows of one spec that run at once share its directory and a file name made of the second, so `tools/tlc.zig` passes `-noGenerateSpecTE`.
- **The trace build runs without assertions.** The engine's length assert ends a process before `Session.close` writes its trace. `zig build traces` therefore builds its own library: `tests/traces/library.sh` adds the recorder to a copy of `blood` and drops the asserts of `src/engine`. TLC accepts a definition override in a cfg, as `Shrinks <- TraceShrinks` in `specs/005-compaction/tla/trace.cfg`, which lets a trace spec take a token-based choice from the records.
- **`comptime` binds the whole expression after it.** `return comptime serves(.claude) and self.hook_set.has(e)` failed with `unable to resolve comptime value`, so a comptime gate in a runtime condition is written `(comptime serves(.claude)) and ...`. A gate that is false removes the code behind it, which kept the openai and chat builds within 3.4 KB of their size without hooks.
- **`performance.now()` returns fractional milliseconds.** `BigInt(performance.now())` throws a `RangeError`, so the TypeScript owner floors each lease deadline before it writes the row (`src/internal/Inbox.ts`).
- **`mutate` passes where `mutants` fails.** `zig build mutate` requires each code mutation to fail the lab, and `zig build mutants` requires its integration `check`. A change that moved a scenario off the mutated line passed `mutate` and failed `mutants (queue)` on main, so a change to a packet runs both.
- **A lease timed on the wall clock breaks on an NTP step.** The Zig owner subtracted `u64` wall clock times, which panics in ReleaseSafe when the clock steps back, so it times its term on `Clock.boot`, which counts suspended time, with saturating arithmetic (`bindings/zig/sdk/inbox.zig`).
- **A day of builds fills an orb's 64 GB disk.** The main checkout's `.zig-cache` reached 31 GB, and the compiler then failed with `DWARF TODO: 'NoSpaceLeft'`, which reads like a compiler bug. Check `df -h /` when a build fails that way, and delete the whole `.zig-cache` while no build runs. Zig does not rebuild an entry deleted from `.zig-cache/o` alone, and a later step fails with `FileNotFound`.
- **URLSession reports a cut chunked body as a clean end.** A stream that `zeptos-mock` closed mid-chunk ended without an error, so the `retry-cut` scenario never retried. The Swift transport (`bindings/swift/Sources/Zeptos/HTTP.swift`) speaks HTTP/1.1 over Network.framework and reports `HttpChunkTruncated`.
- **A `FileHandle.readabilityHandler` fires without end at end of file.** It returns empty data until it is cleared, so each finished `zeptos-mock` left a spinning thread in the Swift tests, and `Process.waitUntilExit` on a blocked cooperative thread then never returned. `Scenario.Mock` clears the handler on empty data and polls `waitpid`.
- **Foundation's `resolvingSymlinksInPath` drops `/private`.** `/tmp/x` resolves to `/tmp/x` there and to `/private/tmp/x` under `realpath`, so the Swift scenario runner's `<root>` missed the workspace's root in every prompt. Swift code that must match the workspace resolves with `realpath`.
- **Swift 6.1's `SendNonSendable` pass crashes on some local closures in an async actor method.** `WorkspaceHost.bash` with a local `enum` and closures over a C pointer aborted `swift-frontend` with signal 6 on Xcode 16.4, as CI's `macos-15` runner selects. Members in place of the local closures compiled.
- **Run `mutants` and `verify` separately on one machine.** Both delete `/tmp/zeptos-scenarios-zig/<name>` before and after each scenario. Concurrent runs lost requests from the `journal-fails-cell-resume-6` transcript in both checks.
- **SwiftPM can reuse old binaries when only `libzeptos.a` changes.** After `zig build swift`, run `swift package clean` in `bindings/swift` before `swift test`. Deleting only the test bundle leaves examples and helper processes on the old engine.
- **`zig fetch` of a local tarball can leave a package the build refuses.** After fetching zembed's tarball, `~/.cache/zig/p` held `zembed-<version>-<hash>.tar.gz`, and `zig build` reported `hash mismatch` with an `N-V-` hash. Moving that entry aside let the build fetch the URL and pass, for v0.5.0 and v0.18.0 alike.
- **A `Killed` line in the TypeScript suite's output comes from a test.** `src/Store.test.ts` sends SIGKILL to its child processes, and a shell prints `Killed` on the shared stderr while vitest runs on. Check for a vitest process and the final `exit` before calling the suite dead.
- **An asynchronous cell answer races the journal in TypeScript.** The Zig host runs a cell to its end and appends each store as the engine emits it. `src/internal/Engine.ts` orders by each operation's `seq`: the serial loop waits for earlier cells, and a cell, hook, or tool call answers only after earlier stores land. Without it, a refused append let a later `tool.result` reach the log in `journal-fails-cell-sandbox-3`.
- **Zembed caps cells at the sandbox grant.** Set fuel at sandbox creation in every binding. Each check costs 10,000 fuel after the first 10,000. Zero and 1,000,000 checks take the ceiling of 10 billion fuel. Omitting the grant on 0.34.0 cut `codex-cell-loop` short at 100 million fuel.
- **A failed `xcodebuild -create-xcframework` leaves its output in the Zig cache.** The next `zig build swift` with the same inputs fails with `an item with the same name already exists`. Delete `.zig-cache/o/*/Zeptos.xcframework` and build again.
- **A replay without answers emits the first wait's output again.** Restore unread output from the journal and ignore the first thaw report's output. Test both an empty answer list and a later wait.
- **A sibling can hold the hand's request lock for a whole tool call.** Send a committed reply's ack under the frame writer lock alone. Otherwise the sibling can stall the cell that must wake it.
- **Swift's actor does not preserve task order across a suspension.** Order VM passes by the engine's `seq`, up to the next yield. Independent tasks swapped two journal intents in `journal-fails-cell-batch-4`.
- **The queue can outlive its event log.** Reopen only the journal prefix at each successful queue command's return. A clean disposal drains stores and can hide a missing append. Check the request's result and the next provider request. A steer can settle its own id yet lose its text across a summary.
- **A Debug program that links the SDK carries Zembed's Python and shell.** Each example is 250 to 310 MB, and `zig build examples` keeps a copy in the cache and one in `zig-out`, about 20 GB, so the Ubuntu examples job frees the runner's unused toolchains first.
- **A planted bug can outlive its check.** An `if (false)` around the truncate in `bindings/zig/cli/files.zig` stayed after a hand-planted run, and only the next `replay` caught it. After planting by hand, run the check again on the restored file and search the diff for `if (false)`.
- **`performance.now()` starts at 0 with the process.** An inbox that took 0 as its last read skipped the first read for 5 s in a young process, so `readAt` in `src/internal/Inbox.ts` starts at `-Infinity`.
- **`std.http`'s chunked writer holds a chunk until its own flush.** A streamed row reached no reader until `bindings/zig/sdk/server.zig` flushed the body writer and then the connection.
- **`fsync` refuses a directory opened only to name files.** Open it with `.iterate = true` to sync a new file's name, as `bindings/zig/cli/files.zig` does.
- **CI runs the TypeScript suites on Node 24.** The orb has Node 26, whose faster start hid a lost message in `examples/hand-connect.ts` that Node 24 lost every time. Before a push, run the suite with `npx -y node@24` first on `PATH`.
- **A hand sends its catalog as soon as it is connected.** A WebSocket that a machine opened and a brain adopts later has lost it, so the machine connects to its hand on the brain's first message (`examples/hand-connect.ts`).
- **A test of live text stalls the reply.** A finished message can overtake its deltas, which travel on another connection, and a channel loses what came before its subscription. `showsLive` in `src/internal/Follow.test.ts` probes the subscription and reads the text while `anthropic/stall.json` holds the reply open.
- **A canceled `std.Io.Group` takes no new task.** A server task that starts another after the cancel gets an error, so `bindings/zig/sdk/server.zig` marks itself `stopping` first.
- **Zig 0.17.1's general allocators spin when threads outnumber processors.** `smp_allocator` has a slot for each processor, and `SafeAllocator`, the `init.gpa` of a ReleaseSafe program, spins too. With 100 sessions on 4 cores, 85% of the time of `zeptos serve` went there, also below `init.io`, which allocates each task. `zeptos.Heap` in `bindings/zig/host/heap.zig` sleeps instead.
- **A refused append must undo what its row stood for.** `Session.retire` moved the inbox core to done before the release row landed, and a prompt that landed first left the lease held for 30 s, in about 1 of 1,000 turns under load. `Owner.quit` decides after the append.
- **A hand runs `sh.command` calls one at a time.** `serial` in `bindings/zig/host/hand_server.zig` holds every call but `exec_command` and `apply_patch`, so two `run_on_hand` calls of one session never meet at the lock in `src/core/offload.sh`. Two sessions on one workspace do.
- **A simulation's mutation needs enough seeds after a timing change.** A faster `inbox.send` moved the seeds that catch `down_store_holds` past the first 200, and the check on the unchanged seeds 200 to 599 still caught it.
- **A record read back is not yet durable.** After a process dies between a write and its sync, the next `open` reads the frame from the page cache, and a power loss still takes it. After a failed `fsync`, Linux counts the pages as clean, so the next `fsync` succeeds without them. `Journal.settle` writes the last frame again and syncs the file and its directory.
- **`Io.async` runs its call on the caller's thread when many tasks are busy.** Zig 0.17.1's `std.Io.Threaded` does so once the process has as many busy tasks as processors less one, and a server that hosts sessions always has. `Remote.start` in `bindings/zig/host/drive.zig` then blocked a session's loop for a hand's whole call. Start a call that the loop must not wait for with `concurrent`. A test reproduces a busy server with `.async_limit = .nothing`.
- **`std.testing.FailingAllocator` fails every allocation from its index on.** Code that goes on after one failure never runs under it. `FailsOnce` in `bindings/zig/sdk/test.zig` fails one allocation and lets the rest succeed, which found faults that the other sweep passed.
- **Two runs of one session can name different dates.** A session tells the model today's date in UTC, so tests that compare two runs failed when midnight fell between them (Main 52640725314). A comparison masks the date with `midnight.undated` (`tests/midnight.zig`), `Replay.undated` (`bindings/ts/test/Replay.ts`), or `Scenario.undated` (`bindings/swift/Tests/ZeptosTests/Scenario.swift`), which leave any other date in place. The crash sweep and the failed-allocation test put midnight between their runs with `midnight.before` and `midnight.pass`.
