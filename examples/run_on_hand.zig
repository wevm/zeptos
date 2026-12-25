//! Two hands in one session: the model edits and runs quick commands on this machine, and picks a
//! larger one for heavy work. Both directories are clones of one git repository. Prints each tool
//! call's status and the answer.
//!
//! run_on_hand PROMPT DIRECTORY COMMAND
//!
//! COMMAND starts the larger machine's hand. It reads `ZEPTOS_OPENAI_API_KEY` and
//! `ZEPTOS_OPENAI_BASE_URL`. `bindings/ts/examples/run-on-hand.ts` does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const prompt = if (args.len > 1) args[1] else "Fix the failing test, then run the whole suite.";
    const directory = if (args.len > 2) args[2] else ".";
    const env = init.environ_map;

    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{
            zeptos.plugins.hand(.{
                .command = try arena.print("zeptos hand --stdio -C {s}", .{directory}),
                .id = "laptop",
            }),
            // Starts with the first command the model runs there.
            zeptos.plugins.hand(.{
                .command = if (args.len > 3)
                    args[3]
                else
                    "ssh build-server zeptos hand --stdio -C /srv/app",
                .description = "A Linux server with 32 cores and Docker. " ++
                    "Use it for builds and full test runs.",
                .id = "build-server",
            }),
        },
        .environ_map = env,
    });
    defer client.deinit();

    const session = try client.session(.{
        .hand = "laptop",
        .harness = .codex,
        .model = "gpt-6.1-sol",
        .orchestration = .direct,
    });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const request = try session.send(.{ .prompt = prompt });
    while (try session.next()) |event| if (event.payload == .tool_result) {
        const result = event.payload.tool_result;
        try out.print("{s} {t}\n", .{ result.tool, result.status });
    };
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}
