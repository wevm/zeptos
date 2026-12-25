//! The tools of an MCP server, offered to the model after the harness's own. `Mcp.connect` starts
//! the server over its stdin and stdout and lists its tools, which the model calls as
//! `mcp__everything__<tool>`. The session runs direct calls, so the model calls them as tools.
//!
//! mcp PROMPT COMMAND [ARG...]
//!
//! For example, `mcp "Echo hi" npx -y @modelcontextprotocol/server-everything`. It reads
//! `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const env = init.environ_map;
    // The server starts now, and its tools join every session of the client.
    var mcp: zeptos.Mcp = try .connect(init.gpa, init.io, .{
        .servers = &.{.{ .name = "everything", .command = args[2], .args = args[3..] }},
        .environ = env,
    });
    defer mcp.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{mcp.plugin()},
        .defaults = &.{},
    });
    defer client.deinit();
    const session = try client.session(.{ .orchestration = .direct });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = args[1] });
    while (try session.next()) |event| switch (event.payload) {
        .tool_result => |result| try out.print("{s}: {s}\n", .{ result.tool, result.result }),
        else => {},
    };
    const finished = session.get(request.id).?;
    switch (finished.result.?) {
        .ok => |ok| try out.print("{s}\n", .{ok.message}),
        .err => |message| {
            std.debug.print("mcp: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try out.flush();
}
