//! `zeptos serve`: the store that a user's devices share, and the brain that runs their sessions while
//! no device does (`bindings/zig/sdk/server.zig`). Rows live in `<home>/store` (`files.zig`). One bearer
//! token admits every device. A plaintext listener is loopback only, as `zeptos hand`'s is, and a TLS
//! proxy or a tunnel serves the rest.
//!
//! The brain runs the workspace's tools in the directory of `-C`, without asking, as `zeptos exec`
//! does. So whoever holds the token may run commands there, unless `--no-brain` is set.
const std = @import("std");
const zeptos = @import("zeptos");
const Files = @import("files.zig").Files;

const Provider = zeptos.providers.Provider;

pub const Options = struct {
    listen: ?[]const u8 = null,
    token: []const u8 = "",
    home: ?[]const u8 = null,
    /// Where the brain's tools run.
    dir: []const u8 = ".",
    harness: zeptos.Session.Harness = .claude,
    model: ?[]const u8 = null,
    orchestration: ?zeptos.Session.Orchestration = null,
    brain: bool = true,
    rules: bool = true,
    max_connections: ?u32 = null,

    /// Reads the command line, or null for one that needs the usage text.
    pub fn parse(args: []const []const u8, env: *const std.process.Environ.Map) ?Options {
        var options: Options = .{ .token = env.get("ZEPTOS_SERVE_TOKEN") orelse "" };
        var i: u32 = 0;
        while (i < args.len) : (i += 1) {
            const Flag = enum {
                @"--listen",
                @"--token",
                @"--home",
                @"-C",
                @"--harness",
                @"-m",
                @"--model",
                @"--orchestration",
                @"--max-connections",
                @"--no-brain",
                @"--no-rules",
            };
            const flag = std.meta.stringToEnum(Flag, args[i]) orelse return null;
            if (flag == .@"--no-brain") {
                options.brain = false;
                continue;
            }
            if (flag == .@"--no-rules") {
                options.rules = false;
                continue;
            }
            i += 1;
            if (i == args.len) return null;
            const value = args[i];
            switch (flag) {
                .@"--listen" => options.listen = value,
                .@"--token" => options.token = value,
                .@"--home" => options.home = value,
                .@"-C" => options.dir = value,
                .@"--harness" => options.harness =
                    std.meta.stringToEnum(zeptos.Session.Harness, value) orelse return null,
                .@"-m", .@"--model" => options.model = value,
                .@"--orchestration" => options.orchestration =
                    if (std.mem.eql(u8, value, "code-mode"))
                        .code_mode
                    else if (std.mem.eql(u8, value, "direct")) .direct else return null,
                .@"--max-connections" => {
                    const most = std.fmt.parseInt(u32, value, 10) catch return null;
                    if (most == 0) return null;
                    options.max_connections = most;
                },
                .@"--no-brain", .@"--no-rules" => unreachable,
            }
        }
        return if (options.listen == null) null else options;
    }
};

/// The state that the server's callbacks read.
const Host = struct {
    options: Options,

    /// Admits a request that carries the token, in a time that its bytes do not change.
    fn authorize(
        ctx: ?*anyopaque,
        headers: []const std.http.Header,
        _: zeptos.server.Touched,
        _: std.mem.Allocator,
    ) zeptos.server.Grant {
        const host: *const Host = @ptrCast(@alignCast(ctx.?));
        const scheme = "Bearer ";
        for (headers) |header| {
            if (!std.mem.eql(u8, header.name, "authorization")) continue;
            if (!std.ascii.startsWithIgnoreCase(header.value, scheme)) continue;
            const Sha256 = std.crypto.hash.sha2.Sha256;
            var given: [32]u8 = undefined;
            var wanted: [32]u8 = undefined;
            Sha256.hash(header.value[scheme.len..], &given, .{});
            Sha256.hash(host.options.token, &wanted, .{});
            if (std.crypto.timing_safe.eql([32]u8, given, wanted))
                return .{ .allowed = .{ .caller = "device", .namespace = "" } };
        }
        return .unauthorized;
    }

    fn open(
        ctx: ?*anyopaque,
        _: zeptos.server.Run,
        _: std.mem.Allocator,
    ) ?zeptos.server.Host.Opened {
        const host: *const Host = @ptrCast(@alignCast(ctx.?));
        return .{ .options = .{
            .harness = host.options.harness,
            .model = host.options.model,
            .orchestration = host.options.orchestration,
        } };
    }

    fn fail(err: zeptos.server.Failure) void {
        std.debug.print("zeptos: {t}\n", .{err});
    }
};

/// Names a file of the store whose rows went bad. Its scope answers no request.
fn damaged(file: []const u8, at: u64) void {
    std.debug.print("zeptos: store/{s} is damaged at byte {d}\n", .{ file, at });
}

/// Serves until the process ends. False after printing why it cannot. `home` is the directory
/// that holds the store and the logins.
pub fn run(
    init: std.process.Init,
    options: Options,
    home: []const u8,
) !bool {
    std.debug.assert(home.len > 0);
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    if (options.token.len == 0) return refuse("zeptos serve needs --token or ZEPTOS_SERVE_TOKEN", .{});
    const address = loopback(options.listen.?) orelse return refuse(
        "{s} is not a loopback IP:PORT; use a TLS proxy or a tunnel for remote access",
        .{options.listen.?},
    );
    // Each connection holds a descriptor, and a file or a model call of its turn another.
    std.process.raiseFileDescriptorLimit();
    if (options.max_connections) |most| if (std.posix.getrlimit(.NOFILE)) |limit| {
        if (limit.cur < 2 * @as(u64, most)) return refuse(
            "the system allows {d} open files, too few for --max-connections {d}",
            .{ limit.cur, most },
        );
    } else |_| {};
    const path = try std.fs.path.join(arena, &.{ home, "store" });
    @import("host").journal.makePath(io, path) catch return refuse("cannot create {s}", .{path});
    var files = Files.open(gpa, io, path) catch |err| return switch (err) {
        error.InUse => refuse("another zeptos serve uses {s}", .{path}),
        error.Unavailable => refuse("cannot open {s}", .{path}),
    };
    defer files.deinit();
    files.report = damaged;
    const provider = brainProvider(init.environ_map, options, .{ .io = io, .home = home });
    if (options.brain and provider == null) std.debug.print(
        "zeptos: no API key or login, so sessions run only on devices that have one\n",
        .{},
    );
    if (options.harness != .claude and options.model == null and options.brain)
        return refuse("the {t} harness needs --model", .{options.harness});
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, options.dir, arena) catch
        return refuse("cannot open {s}", .{options.dir});
    const plugins = [_]zeptos.Plugin{
        zeptos.plugins.workspace(.{ .root = root, .rules = options.rules }),
    };
    var client: zeptos.Client = try .init(gpa, io, .{
        .providers = if (provider) |*p| @as(*const [1]Provider, p) else &.{},
        .plugins = &plugins,
        .environ_map = init.environ_map,
        .store = files.store(),
    });
    defer client.deinit();
    var host: Host = .{ .options = options };
    var server: zeptos.Server = try .init(&client, .{
        .authorize = .{ .ctx = &host, .call = Host.authorize },
        .brain = options.brain and provider != null,
        .host = .{ .ctx = &host, .open = Host.open },
        .max_connections = options.max_connections orelse 1024,
        .namespaces = &.{""},
        .fail = Host.fail,
    });
    defer server.deinit();
    var listener = address.listen(io, .{ .reuse_address = true }) catch |err|
        return refuse("cannot listen on {s}: {t}", .{ options.listen.?, err });
    defer listener.deinit(io);
    // One line names the port, so a caller that asked for port 0 finds the server.
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{{\"port\":{d}}}\n", .{listener.socket.address.getPort()});
    try stdout.interface.flush();
    server.serve(&listener) catch |err| return refuse("the server stopped: {t}", .{err});
    return true;
}

fn refuse(comptime format: []const u8, args: anytype) bool {
    std.debug.print("zeptos: " ++ format ++ "\n", args);
    return false;
}

fn loopback(at: []const u8) ?std.Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, at, ':') orelse return null;
    const port = std.fmt.parseInt(u16, at[colon + 1 ..], 10) catch return null;
    const address = std.Io.net.IpAddress.parse(std.mem.trim(u8, at[0..colon], "[]"), port) catch
        return null;
    const local = switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})),
    };
    return if (local) address else null;
}

/// The provider of the brain's harness from the environment, as `zeptos exec` reads it, or null when
/// nothing authorizes a model call.
fn brainProvider(
    env: *const std.process.Environ.Map,
    options: Options,
    at: struct { io: std.Io, home: []const u8 },
) ?Provider {
    const anthropic = options.harness == .claude or options.harness == .plain;
    const names: [4][]const u8 = if (anthropic) .{
        "ZEPTOS_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", "ZEPTOS_ANTHROPIC_BASE_URL", "ANTHROPIC_BASE_URL",
    } else if (options.harness == .codex) .{
        "ZEPTOS_OPENAI_API_KEY", "OPENAI_API_KEY", "ZEPTOS_OPENAI_BASE_URL", "OPENAI_BASE_URL",
    } else if (options.harness == .grok) .{
        "ZEPTOS_XAI_API_KEY", "XAI_API_KEY", "ZEPTOS_XAI_BASE_URL", "ZEPTOS_XAI_BASE_URL",
    } else .{
        "ZEPTOS_CHAT_API_KEY", "OPENAI_API_KEY", "ZEPTOS_CHAT_BASE_URL", "OPENAI_BASE_URL",
    };
    const key = env.get(names[0]) orelse env.get(names[1]);
    const url = env.get(names[2]) orelse env.get(names[3]);
    var plan: ?zeptos.providers.Plan = null;
    if (key == null and options.harness != .generic and options.harness != .grok) {
        const file = if (anthropic) "claude.json" else "chatgpt.json";
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ at.home, file }) catch return null;
        if (std.Io.Dir.cwd().access(at.io, path, .{})) |_| plan = .{ .home = at.home } else |_| {}
    }
    if (key == null and url == null and plan == null) return null;
    if (anthropic) {
        var provider = zeptos.providers.anthropic(.{ .api_key = key, .plan = plan });
        if (url) |base| provider.base_url = base;
        return provider;
    }
    if (options.harness == .codex) {
        var provider = zeptos.providers.openai(.{ .api_key = key, .plan = plan });
        if (url) |base| provider.base_url = base;
        return provider;
    }
    if (options.harness == .grok) {
        return zeptos.providers.xai(.{ .api_key = key, .base_url = url });
    }
    return zeptos.providers.openaiCompatible(.{
        .api_key = key,
        .base_url = url orelse "https://api.openai.com/v1",
        .id = "chat",
    });
}
