//! The static library the Swift binding links (`bindings/swift`, `zig build swift`): the engine's
//! six boundary functions (`abi.zig`) and the exports of each module the TypeScript package loads
//! as wasm, built natively for macOS and iOS. Swift hosts the engine as TypeScript hosts
//! `zeptos.wasm`: it passes `zeptos_open` two C callbacks where wasm imports `zeptos_host_op` and
//! `zeptos_host_emit`, and it answers each module's `env` imports with `@_cdecl` functions of the
//! same names. Each module keeps its own export prefix. Lengths stay u32 and pointers, including
//! tree handles, take the native width.
comptime {
    _ = @import("abi");
    _ = @import("hand");
    _ = @import("hand_server");
    _ = @import("inbox");
    _ = @import("mcp");
    _ = @import("remote");
    _ = @import("tree");
    _ = @import("voice");
    _ = @import("workspace");
}
