//! A lead that picks the provider of its agents: with two providers on the client, `spawn_agent`
//! lists both with their models, and the Claude lead starts an agent on GPT, which spends on
//! OpenAI's key. Prints the lead's answer, and where the agent runs.
//!
//! lead_providers
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY`, `ZEPTOS_OPENAI_API_KEY`, and each provider's `_BASE_URL`.
//! `bindings/ts/examples/lead-providers.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{
                .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
                .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
            }),
            zeptos.providers.openai(.{
                .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
                .base_url = env.get("ZEPTOS_OPENAI_BASE_URL") orelse "https://api.openai.com/v1",
            }),
        },
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .max_depth = 1 });
    defer session.deinit();
    // The model reads the providers and their models from its `spawn_agent` tool.
    _ = try session.send(.{ .prompt = "Have GPT say hello" });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    while (try session.next()) |event| if (event.payload == .run_completed)
        try out.print("{s}\n", .{session.get(event.request_id).?.result.?.ok.message});
    for (try session.child().list(init.arena.allocator(), .{})) |child| try out.print(
        "agent {d}: {s} from {s} on {t}\n",
        .{ child.id, child.model, child.provider, child.harness },
    );
    try out.flush();
}
