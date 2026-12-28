# Workspace cases shared by the TypeScript and Swift suites

Each case in `cases.json` names a prompt, the files of a fresh directory, and a fixture of model answers. `bindings/ts/src/plugins/workspace.test.ts` and `bindings/swift/Tests/ZeptosTests/WorkspaceTests.swift` run each case on their own host and on native `zeptos exec`. Both runs must send the same requests and leave the same files.

The fixtures are hand-written scripts in the envelope of `tests/fixtures/anthropic`, not provider recordings. The answers of a `control-` case are wrong on purpose, such as an edit of the wrong file. Both hosts must still treat them alike.
