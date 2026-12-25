//! The brain's sandbox: a Code Mode cell writes files with `tools.fs`, runs Python with
//! `tools.py`, and runs a shell with `tools.sh`, all in one Zembed sandbox. A command the sandbox
//! cannot run, such as `perl build.pl`, goes to the workspace with the sandbox's files, runs
//! over a scratch copy, and its changes land back in the sandbox before the cell reads its
//! result. The workspace's own files never change. Prints each tool call's status and the answer.
//!
//! sandbox PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/sandbox.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{
            // The workspace runs each command the sandbox delegates, over a scratch copy.
            zeptos.plugins.workspace(.{ .root = "." }),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .harness = .codex, .model = "custom-gpt" });
    defer session.deinit();

    const prompt = if (args.len > 1) args[1] else "Build out.txt from in.txt with build.pl.";
    const request = try session.send(.{ .prompt = prompt });
    // The cell's delegated command is a nested call of its `exec`, not an event of its own.
    while (try session.next()) |event| if (event.payload == .tool_result)
        try out.print(
            "{s} {t}\n",
            .{ event.payload.tool_result.tool, event.payload.tool_result.status },
        );
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}
