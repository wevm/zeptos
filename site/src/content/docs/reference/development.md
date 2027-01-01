# Development

Build the native host first. The SDK examples use `zeptos-mock` to replay recorded model responses without a provider key.

## Build the tools

Use Zig 0.17.1, Binaryen’s `wasm-opt`, LLVM 22, and the Blood compiler that builds the kernel. The [CI installer](https://github.com/wevm/zeptos/blob/main/tools/ci/install.sh) lists the pinned tools, and [`tools/toolchain.sh`](https://github.com/wevm/zeptos/blob/main/tools/toolchain.sh) installs Blood. From the repository root:

```sh
# Run native examples, then the checks that cover the engine and hosts.
zig build
zig build examples
zig build verify -j8
```

## Check the bindings

Set `ZEPTOS_POSTGRES_URL` to a test server where the suites can create databases. The Swift commands require Xcode on macOS.

```sh
# Test TypeScript against the WebAssembly build.
pnpm -C bindings/ts install
pnpm -C bindings/ts build:wasm
pnpm -C bindings/ts check:types
pnpm -C bindings/ts test --run
```

```sh
# Link a fresh static engine and test Swift.
zig build swift
swift package --package-path bindings/swift clean
swift test --package-path bindings/swift
```

## Edit a guide

Edit the [Markdown pages](https://github.com/wevm/zeptos/tree/main/site/src/content/docs) directly. Add each new page to [Nav.ts](https://github.com/wevm/zeptos/blob/main/site/src/Nav.ts). The build checks the sidebar against the files and builds search, pagination and Markdown downloads from the same guides.

```sh
# Preview the guides after the WebAssembly build.
pnpm -C site install
pnpm -C site dev
```

For the state machines behind the SDK, continue to [proofs](/docs/reference/proofs).
