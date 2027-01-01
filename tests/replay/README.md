# Replay runs recorded exchanges through the real host on both engines

`cases.json` lists each fixture from `tests/fixtures` with the outcome of every prompt. The same table drives two runners:

- `zig build replay` runs `replay.zig`, which starts `zeptos-mock replay` per case and drives the native engine through the native shell (`bindings/zig/host`). It also runs the built `zeptos exec` against the `hello` fixture and compares stdout.
- `node --test bindings/ts/test` runs the same cases on the wasm module through the TypeScript package.

Prompts are `ping`, then `again`, and so on. The fixtures record no request bodies, so `zeptos-mock` checks method and path and applies the provider contract rules to the bytes each engine sends. A rule violation is a 400 that fails the case.
