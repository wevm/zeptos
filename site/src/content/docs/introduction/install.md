# Install

Choose a host for the Zig engine. The same session can run from a Node program, a native app or the terminal.

## TypeScript

Install `zeptos` with one package manager:

```bash
npm i zeptos
```

```bash
pnpm i zeptos
```

```bash
bun i zeptos
```

## Zig and the CLI

Use Zig 0.17.1. From the [repository](https://github.com/wevm/zeptos) root, build the native tools and put `zeptos` on the path:

```sh
# Build the CLI, which runs JavaScript cells in process.
zig build
export PATH="$PWD/zig-out/bin:$PATH"
zeptos --version
```

For an embedded host, use the `zeptos` module from [build.zig](https://github.com/wevm/zeptos/blob/main/build.zig). The [Zig examples](https://github.com/wevm/zeptos/tree/main/examples) use that module directly.

## Swift

On macOS with Xcode, run `zig build swift` from the repository root. Add [bindings/swift](https://github.com/wevm/zeptos/tree/main/bindings/swift) as a local Swift package and link `Zeptos`. The package links `Zeptos.xcframework` for macOS 14+ and iOS 17+.

Next, [stream a first answer](/docs/introduction/usage).
