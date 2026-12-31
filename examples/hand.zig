//! A hand: the codex harness's tool calls run on a hand, such as `zeptos hand`, in place of a local
//! workspace, as `zeptos exec --hand` runs them. Here the hand is the process COMMAND starts, which
//! speaks one JSON frame a line on its stdin and stdout. With `.cells = .hand`, each Code Mode
//! script runs there too, and its call to the session's `weather` tool comes back here, where the
//! session runs it. Prints each `weather` call, each tool call's status, and the answer.
//!
//! hand COMMAND PROMPT
//! hand --switch
//! hand --url URL PROMPT
//! hand --agents
//!
//! `--switch` uses two fresh directories, `cloud` and `local`, as separate hands. It runs one
//! turn on `local` between two on `cloud`, as `bindings/ts/examples/hand-switch.ts` does.
//!
//! `--url` attaches to a hand at an address that signs callers in, such as a cloud sandbox's:
//! `SANDBOX_TOKEN` signs in there, and `HAND_TOKEN` is the hand's own.
//!
//! `--agents` runs two agents of a Claude session, each on a hand of its own, and prints how many
//! hands each started, as `bindings/ts/examples/hand-agents.ts` does. It reads the
//! `ZEPTOS_ANTHROPIC` variables in place of the `ZEPTOS_OPENAI` ones.
//!
//! It reads `ZEPTOS_OPENAI_API_KEY` and `ZEPTOS_OPENAI_BASE_URL`. `bindings/ts/examples/hand.ts` does the
//! same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

/// Runs each call of `weather` on the brain, though the cell that makes it runs on the hand. A
/// real host would look the city up.
fn run(
    ctx: ?*anyopaque,
    call: zeptos.plugin.ToolCall,
) anyerror!zeptos.plugin.Result { // tidy: vtable
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const input = try std.json.parseFromSliceLeaky(
        struct { city: []const u8 },
        call.arena,
        call.input,
        .{ .ignore_unknown_fields = true },
    );
    try out.print("weather {s}\n", .{input.city});
    return .{ .text = "Sunny, 21 °C" };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--switch")) return switchHands(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--agents")) return handEach(init);
    if (args.len == 4 and std.mem.eql(u8, args[1], "--url"))
        return remote(init, .{ .url = args[2], .prompt = args[3] });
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
            zeptos.plugins.hand(
                .{ .cells = .hand, .command = if (args.len > 1) args[1] else "zeptos hand --stdio" },
            ),
            zeptos.plugins.tool(.{
                .name = "weather",
                .description = "Returns the weather in a city.",
                .input_schema = "{\"type\":\"object\",\"properties\":" ++
                    "{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
                .effect = .none,
                .run = .{ .ctx = out, .call = run },
            }),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .harness = .codex, .model = "custom-gpt" });
    defer session.deinit();

    const request = try session.send(
        .{ .prompt = if (args.len > 2) args[2] else "What is the weather in Paris?" },
    );
    while (try session.next()) |event| if (event.payload == .tool_result)
        try out.print(
            "{s} {t}\n",
            .{ event.payload.tool_result.tool, event.payload.tool_result.status },
        );
    try out.print("{s}\n", .{session.get(request.id).?.result.?.ok.message});
    try out.flush();
}

fn remote(init: std.process.Init, options: struct { url: []const u8, prompt: []const u8 }) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{zeptos.plugins.hand(.{
            // The address checks this header, and the hand its own token.
            .headers = &.{.{
                .name = "authorization",
                .value = try init.arena.allocator().print(
                    "Bearer {s}",
                    .{env.get("SANDBOX_TOKEN") orelse return error.NoSandboxToken},
                ),
            }},
            .token = env.get("HAND_TOKEN") orelse return error.NoHandToken,
            // For example wss://build.example.com, in front of `zeptos hand --listen 0.0.0.0:8080`.
            .url = options.url,
        })},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{
        .harness = .codex,
        .model = "custom-gpt",
        .orchestration = .direct,
    });
    defer session.deinit();

    const request = try session.wait((try session.send(.{ .prompt = options.prompt })).id);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.print("{s}\n", .{request.result.?.ok.message});
    try stdout.interface.flush();
}

fn handEach(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(init.io, "agents", .default_dir);
    defer cwd.deleteTree(init.io, "agents") catch {};

    const env = init.environ_map;
    const arena = init.arena.allocator();
    const workspace = try cwd.realPathFileAlloc(init.io, "agents", arena);
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{
            // Each hand is a process here. The command could start a container instead.
            zeptos.plugins.hand(.{
                .command = "cd agents && echo \"${ZEPTOS_AGENT_SESSION-root}\" >> hands && " ++
                    "exec zeptos hand --stdio",
                .scope = .isolate,
                .workspace = workspace,
            }),
            zeptos.plugins.codeMode(),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .max_depth = 1, .model = "custom-claude" });
    defer session.deinit();
    _ = try session.send(.{ .prompt = "Have two agents work side by side" });
    while (try session.next()) |_| {}

    const hands = try cwd.readFileAlloc(init.io, "agents/hands", arena, .limited(4096));
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    var tree = try session.tree(init.gpa);
    defer tree.deinit();
    for (tree.nodes[1..]) |node| try stdout.interface.print(
        "agent {d}: {d}\n",
        .{ node.id, std.mem.count(u8, hands, node.session_id) },
    );
    // The root ran no command, so its hand never started.
    try stdout.interface.print("root: {d}\n", .{std.mem.count(u8, hands, "root")});
    try stdout.interface.flush();
}

fn switchHands(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(init.io, "cloud", .default_dir);
    defer cwd.deleteTree(init.io, "cloud") catch {};
    try cwd.createDir(init.io, "local", .default_dir);
    defer cwd.deleteTree(init.io, "local") catch {};

    const env = init.environ_map;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const cloud = path[0..try cwd.realPathFile(init.io, "cloud", &path)];
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.openai(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        })},
        .plugins = &.{
            // Starts with the first tool call, and ends a minute after a turn that used it.
            zeptos.plugins.hand(.{
                .allowed_tools = &.{"exec_command"},
                .id = "cloud",
                .command = "zeptos hand --stdio -C cloud",
                .idle_ms = 60_000,
                .workspace = cloud,
            }),
            zeptos.plugins.hand(.{ .id = "local", .command = "zeptos hand --stdio -C local" }),
        },
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{
        .hand = "cloud",
        .harness = .codex,
        .model = "custom-gpt",
        .orchestration = .direct,
    });
    defer session.deinit();

    const prompt = "Run `echo visit >> visits && pwd && cat visits` once.";
    _ = try session.wait((try session.send(.{ .prompt = prompt })).id);
    _ = try session.wait((try session.send(.{ .hand = "local", .prompt = prompt })).id);
    _ = try session.wait((try session.send(.{ .prompt = prompt })).id);

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    var visits: [256]u8 = undefined;
    inline for (.{ "cloud", "local" }) |id| {
        const log = try cwd.readFile(init.io, id ++ "/visits", &visits);
        try stdout.interface.print("{s}:\n{s}", .{ id, log });
    }
    try stdout.interface.flush();
}
