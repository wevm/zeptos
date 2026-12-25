//! Structured output: each request's answer follows a JSON Schema, as Claude Code's
//! `--json-schema` and Codex CLI's `--output-schema` ask for one, and arrives as `output`.
//!
//! structured_output PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
    });
    defer client.deinit();

    // The model answers with a StructuredOutput call that the engine checks against the schema.
    const session = try client.session(.{
        .model = "claude-opus-5-5",
        .output_schema =
        \\{"type":"object","properties":{"city":{"type":"string"},"population":{"type":"integer"}},
        \\"required":["city","population"],"additionalProperties":false}
        ,
    });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(
        .{ .prompt = if (args.len > 1) args[1] else "Capital of France?" },
    );
    const finished = try session.wait(request.id);
    try out.print("{s}\n", .{finished.result.?.ok.output orelse "no output"});
    try out.flush();
}
