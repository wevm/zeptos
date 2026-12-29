//! One prompt on any provider the SDK ships, each with the harness its protocol runs: `anthropic`
//! with the Claude Code harness, `plain` on Anthropic with a system prompt and no tools,
//! `openai` with the Codex harness over Responses, `compatible` with the generic harness, Codex's
//! prompt and tools over Chat Completions, `ollama` with the same harness on a local server,
//! `xai` with the grok harness, `google` with the gemini harness over Interactions, and `gateway`, a
//! provider built from parts with `providers.from`.
//!
//! providers PROVIDER MODEL PROMPT
//!
//! Each provider reads its key and base URL from `ZEPTOS_<PROVIDER>_API_KEY` and
//! `ZEPTOS_<PROVIDER>_BASE_URL`, as `zeptos exec --provider` does, so a test server can stand in.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.debug.print(
            "usage: providers anthropic|plain|openai|compatible|ollama|xai|google|gateway MODEL " ++
                "PROMPT\n",
            .{},
        );
        std.process.exit(2);
    }
    const env = init.environ_map;
    const name = args[1];
    const provider: zeptos.Provider, const harness: zeptos.Session.Harness = if (std.mem.eql(
        u8,
        name,
        "anthropic",
    ) or std.mem.eql(u8, name, "plain"))
        .{ zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        }), if (std.mem.eql(u8, name, "plain")) .plain else .claude }
    else if (std.mem.eql(u8, name, "openai"))
        .{ zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL") orelse "https://api.openai.com/v1",
        }), .codex }
    else if (std.mem.eql(u8, name, "compatible"))
        // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
        .{ zeptos.providers.openaiCompatible(.{
            .api_key = env.get("ZEPTOS_COMPATIBLE_API_KEY"),
            .base_url = env.get("ZEPTOS_COMPATIBLE_BASE_URL") orelse "http://localhost:8080/v1",
        }), .generic }
    else if (std.mem.eql(u8, name, "ollama"))
        .{
            zeptos.providers.ollama(
                .{ .base_url = env.get("ZEPTOS_OLLAMA_BASE_URL") orelse "http://localhost:11434/v1" },
            ),
            .generic,
        }
    else if (std.mem.eql(u8, name, "xai"))
        .{ zeptos.providers.xai(.{
            .api_key = env.get("ZEPTOS_XAI_API_KEY"),
            .base_url = env.get("ZEPTOS_XAI_BASE_URL"),
        }), .grok }
    else if (std.mem.eql(u8, name, "google"))
        .{ zeptos.providers.google(.{
            .api_key = env.get("ZEPTOS_GOOGLE_API_KEY"),
            .base_url = env.get("ZEPTOS_GOOGLE_BASE_URL"),
        }), .gemini }
    else if (std.mem.eql(u8, name, "gateway"))
        // A gateway in front of Anthropic: Messages takes the key as `x-api-key`.
        .{ zeptos.providers.from(.{
            .id = "gateway",
            .base_url = env.get("ZEPTOS_GATEWAY_BASE_URL") orelse "https://gateway.example",
            .api_key = env.get("ZEPTOS_GATEWAY_API_KEY"),
            .protocol = .@"anthropic-messages",
        }), .claude }
    else {
        std.debug.print("providers: unknown provider {s}\n", .{name});
        std.process.exit(2);
    };

    var client: zeptos.Client = try .init(init.gpa, init.io, .{ .providers = &.{provider} });
    defer client.deinit();
    const session = try client.session(
        .{
            .model = args[2],
            .harness = harness,
            .system = if (harness == .plain) "Answer in one line." else null,
        },
    );
    defer session.deinit();

    const request = try session.send(.{ .prompt = args[3] });
    const finished = try session.wait(request.id);
    switch (finished.result.?) {
        .ok => |ok| try std.Io.File.stdout().writeStreamingAll(init.io, ok.message),
        .err => |message| {
            std.debug.print("providers: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
