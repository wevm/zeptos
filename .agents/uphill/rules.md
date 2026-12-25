# Rules

Uphill writes these rules from each metric's `description`. Write code that meets them. `uphill` scores each metric against its target, and `uphill --compare HEAD --compact` lists what a change made worse.

## Speed

Time the harness spends outside the model. zeptos-mock answers at once, so every millisecond is the harness's own.

- Do no work at startup that a command does not need, so `--version` exits at once. At most 30 ms.
- Send a turn's first model request at once. Read and build only what that request needs. At most 20 ms.
- Write the reply's first word to stdout soon after spawn. Startup, the request, and the render all count. At most 30 ms.
- Write each streamed word to stdout as it arrives. Do not hold back the reply. At most 2 ms.
- Exit as soon as the reply ends. Do not wait on work the turn no longer needs. At most 10 ms.
- Run a tool call and send its result in the next request without delay. The time includes the tool. At most 20 ms.
- Spend little CPU on a turn. Load, build, and run only what the turn needs. At most 20 ms.
- Keep a later turn of an open session cheap. Reuse the session's state instead of rebuilding it. At most 5 ms.

## Footprint

Memory one turn holds, what an install puts on disk, the wasm a page downloads, and the prompt every turn sends.

- Keep the memory a turn holds small. Allocate up front and bound every buffer (AGENTS.md, Memory). A JavaScript harness has 41 MB more, what an empty Node script peaks at. At most 16 MB.
- Keep the binary and the installed package small. Add no dependency, and link only the code a feature uses. At most 10 MB.
- Keep the wasm a page loads small. Export only what `src/abi.zig` declares, and build with `wasm-opt -Oz`. At most 350 kB.

## Durability

A process killed with SIGKILL during a tool call resumes its session: how fast, and whether the cut call runs again.

- Resume a killed session fast. Read the journal and send the next request without redoing finished work. At most 50 ms.
- Never run a cut tool call again on resume. Carry the cut call into the resumed request and report its outcome.

## Robustness

Provider faults the harness meets mid-turn: a 429, a 500, and a stream cut before its end, each followed by a good answer, a fleet refused at once, and a full context.

- Retry a 429 after the provider's `retry-after-ms` and finish the turn.
- Retry a 500 with backoff and finish the turn.
- Retry a stream that closes before its end and finish the turn.
- Finish every turn of a fleet that a 429 refused at once.
- Spread a fleet's retries with jitter that differs between sessions, so they do not retry in lockstep.
- Compact once the context passes the threshold, and finish the turn on the summary.

## Scale

Long and large turns: 50 tool calls in a row, 64 calls in one reply, a history near the 32 MiB request limit, a compaction, and a session of five turns. The harness time each costs and the memory each peaks at.

- Keep each step of a long turn cheap. Append to the history instead of rewriting it for each request. At most 5 ms.
- Bound the memory a long turn holds. Keep one copy of the history, not one for each step. A JavaScript harness has a 65 MB target. At most 24 MB.
- Keep each step's CPU small. Do no work per step that the next request does not need. At most 5 ms.
- Run a reply's 64 tool calls side by side and send their results in one request without delay. At most 50 ms.
- Bound the memory of a wide batch. Hold each call's output once. A JavaScript harness has a 65 MB target. At most 24 MB.
- Keep a step cheap when the history nears the request limit. Serialize the history once per request. At most 100 ms.
- Hold a large history once, plus the one request it serializes to. A JavaScript harness has a 105 MB target. At most 64 MB.
- Keep a session's later turns as cheap as its first. Carry the session forward instead of rebuilding it each turn. At most 20 ms.
- Spend little CPU on each turn of a session. Do no work per turn that its requests do not need. At most 10 ms.
- Bound the memory a session holds across turns. Keep one copy of its history. A JavaScript harness has a 65 MB target. At most 16 MB.
- Commit a summary and send the next call at once. At most 5 ms.

## Correctness

- Keep each file parseable without syntax recovery.
- Do not write a function that calls itself. Use a loop with a bound that a reader can check.
- Use explicitly sized integers in Rust and Zig, such as `u32`, not `usize`.
- Assert preconditions, postconditions, and invariants, with at least two assertions per function on average. At least 2.
- Check one condition in each assertion: `assert(a); assert(b);`, not `assert(a and b)`.
- Avoid `any`. Use a precise type, validation, or narrowing (oxlint `typescript/no-explicit-any`).
- Fix every report of the project's linter with its own configuration.
- Use `crypto.getRandomValues()`, not `Math.random()` (oxlint `eslint/no-restricted-properties`).
- Do not log through `console` in files under `src/` (oxlint `eslint/no-console`).

## Style

- Keep each function to 70 physical lines or fewer, including its signature.
- Keep each line to 100 columns or fewer.
- Write each comment as a sentence that starts with a capital letter and ends with a full stop or a colon.
- Start each GitHub workflow with `name` and `on`, then list its other top-level keys in alphabetical order.
- Avoid enums. Use unions or `as const` objects.
- Declare shapes with `type`, not `interface` (oxlint `typescript/consistent-type-definitions`).
- Annotate arrays as `readonly T[]`. Keep an array mutable only where code mutates the binding or a function's result.
- Name the file extension in each import, so the source stays valid under NodeNext (oxlint `import/extensions`).
- Use `import type` and `export type` for type-only imports and exports.
- Name module constants in camelCase, not UPPER_CASE.
- Default option bags in the signature (`options: fn.Options = {}`), not with `options?`.
- Name option bags `options`, not `args`, `opts`, or `params`.
- Give each function at most two positional parameters, a receiver and then an options bag (oxlint `eslint/max-params`).
- Do not destructure parameters in the signature. Take each parameter whole and destructure it in the body.
- Avoid nested ternaries. Use an IIFE with early returns (oxlint `eslint/no-nested-ternary`).
- Do not annotate local variables with inline object types. Name the type above the use.
- Put a function's types in its namespace (`create.Options`), not beside it (`CreateOptions`).
- Return values directly. Do not bind a value only to return it on the next line.
- Derive a fallible value in an IIFE, not in a `let` assigned across `try` and `catch`.
- Do not write section-divider comments, such as `// ----`.

## Documentation

- Keep each sentence in a paragraph to 25 words or fewer.
- Keep each paragraph to about 40 words, and never more than 50.
- Keep each paragraph to six sentences or fewer.
- Use the active voice. Avoid passive phrases such as "is processed" (write-good `passive`).
- Use the short word instead of a wordy phrase, such as "to" for "in order to" (write-good `tooWordy`).
- Avoid weasel words such as "very" (write-good `weasel`).
- Write about the code, not the reader. Avoid "you", "your", and "yourself".
- Use precise verbs such as "returns" or "reports", not get, give, hand, know, say, see, or tell.
- Use the imperative, simple present, simple past, or simple future. Do not use a progressive or perfect form.
- Write "for example" and "that is" instead of "e.g.", "i.e.", and "etc.".
- Do not use semicolons in prose. Split the sentence, or use a comma, colon, or parenthesis.
- Do not use em dashes in prose. Split the sentence, or use a comma, colon, or parenthesis.
- Do not use emoji in prose.
- Start each TypeScript file with a TSDoc `@module` comment that describes its responsibility.
- Document every export with TSDoc. Overloads share the comment on the first signature.
- Document every property of an exported type with TSDoc.

## Testing

- Write no unit tests. Test through a host: a scenario, a replay case, a simulation, or `src/sdk/test.zig` (AGENTS.md, Testing).
- Land each user-facing feature in TypeScript and Zig together, with an example in `examples` and in `bindings/ts/examples` (AGENTS.md, Mirrored APIs).
- Test with real implementations. Do not use `vi.mock`, `vi.fn`, fake timers, stubbed globals, or mocking packages (oxlint restricted-method and restricted-import rules).
- Keep snapshots inline. Do not commit snapshot files.
- Wait for observable conditions in tests, not with `setTimeout` or `Bun.sleep` (oxlint restricted-global and restricted-property rules).
- Write one test file per module. Do not split it into `Module.context.test.ts` files.

## Configuration

- Declare no runtime dependencies in a manifest.
- Declare `sideEffects` as a boolean or a file-pattern list in each named, non-private package.
- Reference dependency versions with `catalog:` in each package.json of a pnpm workspace.
- Run TypeScript scripts directly, not through `tsx` or `ts-node`.
- Keep the dependencies and scripts of each package.json in alphabetical order.

## Commits

- Start each commit header with a conventional type, such as `feat:` or `fix:`, and a subject (commitlint `type-enum`, `type-case`, `type-empty`, and `subject-empty`).
- Start each subject in lowercase (commitlint `subject-case`).
- End each subject without a period (commitlint `subject-full-stop`).
- Keep each commit header to 100 characters or fewer (commitlint `header-max-length`).
- Put a blank line before the body and the footer, and wrap them at 100 characters (commitlint `body-leading-blank`, `body-max-line-length`, and the matching footer rules).
- State the change in the subject, not the reason. Leave out "because", "so that", and "in order to".
- Open each subject with a verb in its base form, such as "add", not "adds" or "added".
- Add or edit a test source file in each `fix:` commit.
- Write each changeset as one sentence that opens with a past-tense verb, such as "Added".

## Architecture

- Do not let sibling modules use each other in a circle.
- Do not let the types of two modules know each other in a circle. Keep each circle of types to seven types or fewer.
- Keep a type's fields private to its module. Code outside may read a value, but not write, index, or call a method on a field.
- Give each module a narrow interface. Show seven functions or fewer, or hide more than the module shows.
- Avoid import cycles. No module may import itself through other modules (oxlint `import/no-cycle`).
- Import module-shaped files, such as `./Store.js`, as namespaces (`import * as Store`). Types and components may use named imports.
- Import Node built-ins as namespaces (`import * as fs from 'node:fs'`).
- Re-export modules as namespaces (`export * as Store`). Do not flatten them into a barrel with `export *` or `export { … } from`.
- Use static imports. Use a dynamic import only at a real runtime or bundle boundary.
- Do not import modules for their side effects, such as `import './register.js'` (oxlint `import/no-unassigned-import`).
- Use functions and plain data. Limit classes to errors and framework entrypoints.
- Set a namespaced `name` on each error class, such as `'Config.InvalidError'`.
- Use `this` only in classes. Make factories close over their state.
- Keep only constants at module scope. Do not use a module-scope `let` or an empty `Map` or `Set` cache.
