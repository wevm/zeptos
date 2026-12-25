//! Sandbox files: `plugins.sandbox(.{ .files })` starts the session's sandbox with a song and its
//! bass part under `/workspace`. A Code Mode cell reads and edits the song with `tools.fs`, counts
//! its chords in Python, and prints the files with the shell. The edits stay in this session's
//! sandbox. Prints each tool call's status and the answer.
//!
//! sandbox_files PROMPT
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`.
//! `bindings/ts/examples/sandbox-files.ts` does the same in TypeScript.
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
            zeptos.plugins.codeMode(),
            // Each path sits under `/workspace`, and the bytes outlive the client.
            zeptos.plugins.sandbox(.{ .files = &.{
                .{ .path = "/workspace/parts/bass.txt", .data = "x..x\n" },
                .{ .path = "/workspace/song.txt", .data = "Dm9 Bbmaj7" },
            } }),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .harness = .codex, .model = "custom-gpt" });
    defer session.deinit();

    const prompt = if (args.len > 1) args[1] else "add an F chord to the song";
    const request = try session.send(.{ .prompt = prompt });
    // A cell that reads a file the sandbox lacks fails its `exec`.
    while (try session.next()) |event| if (event.payload == .tool_result)
        try out.print(
            "{s} {t}\n",
            .{ event.payload.tool_result.tool, event.payload.tool_result.status },
        );
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}
