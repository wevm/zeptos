//! Runs the tools of the weekly provider update on inputs whose outcome is known by hand:
//! `check IMPORT ADDRESSES PULL`.
//!
//! - `import` takes a list with one plain provider and refuses text that could end a string or a
//!   comment, an address without TLS, and a list that lost a provider `vendors.zon` names.
//! - `addresses` runs against a server that refuses each empty request, but for one host per other
//!   answer. Its report names those hosts and no other.
//! - `pull` pins a revision and writes only the lines that move an address or a key, and refuses a
//!   revision that is not one.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The rows of `vendors.zon`, each of which the list must hold.
const Vendors = struct {
    own: []const struct {
        id: []const u8,
        base_url: []const u8,
        chat_url: ?[]const u8 = null,
        responses_url: ?[]const u8 = null,
        interactions_url: ?[]const u8 = null,
        chat: bool = false,
        grok: bool = false,
        base_url_env: []const u8 = "",
        key_env: ?[]const []const u8 = null,
        models: []const []const u8 = &.{},
    },
    skip: []const struct { id: []const u8, needs: []const u8 },
};

const vendors: Vendors = @import("vendors.zon");

/// One provider of a list, beside those `vendors.zon` needs.
const Listed = struct {
    name: []const u8 = "Acme",
    api: []const u8 = "https://api.acme.example/v1",
    env: []const u8 = "ACME_API_KEY",
    model: []const u8 = "acme-large",
    /// The model's prices, and the line's text for them.
    cost: ?Cost = null,
    price: []const u8 = "",
    /// The list leaves out a provider that `vendors.zon` names.
    short: bool = false,
    /// The list has a row of its own for each model that `vendors.zon` adds.
    caught_up: bool = false,
};

/// Dollars for a million tokens, where a tier holds from `size` input tokens.
const Cost = struct {
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    tiers: []const struct { input: f64, output: f64, tier: struct { size: u32 } } = &.{},
};

const base = "/tmp/zeptos-providers-check";

/// What the address of a host answers in place of 401. 0 closes the connection.
const answers = [_]struct { []const u8, u16 }{
    .{ "api.groq.com", 404 },
    .{ "api.cerebras.ai", 200 },
    .{ "api.deepinfra.com", 0 },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(init.io, base) catch {};
    try cwd.createDirPath(init.io, base);
    defer cwd.deleteTree(init.io, base) catch {};
    var failures: u32 = 0;
    failures += try imports(arena, init.io, args[1]);
    failures += try reports(arena, init.io, args[2]);
    failures += try pulls(arena, init.io, args[3]);
    if (failures > 0) std.process.exit(1);
}

fn expect(ok: bool, name: []const u8, seen: []const u8) u32 {
    if (ok) return 0;
    std.debug.print("FAIL {s}\n  {s}\n", .{ name, seen });
    return 1;
}

fn imports(arena: Allocator, io: std.Io, tool: []const u8) !u32 {
    const Case = struct { name: []const u8, listed: Listed, refusal: ?[]const u8 };
    const cases = [_]Case{
        .{ .name = "a plain provider", .listed = .{}, .refusal = null },
        .{
            .name = "a local server without TLS",
            .listed = .{ .api = "http://127.0.0.1:1234/v1" },
            .refusal = null,
        },
        .{
            .name = "a price with a cheaper cache and a longer context",
            .listed = .{
                .cost = .{
                    .input = 1.25,
                    .output = 10,
                    .cache_read = 0.125,
                    .tiers = &.{.{ .input = 2.5, .output = 15, .tier = .{ .size = 272_000 } }},
                },
                .price = " 1.25/10/0.125>272000:2.5/15",
            },
            .refusal = null,
        },
        .{
            .name = "a price of cache writes alone",
            .listed = .{
                .cost = .{ .input = 3, .output = 15, .cache_read = 3, .cache_write = 3.75 },
                .price = " 3/15//3.75",
            },
            .refusal = null,
        },
        .{
            .name = "a model that a subscription pays for",
            .listed = .{ .cost = .{ .input = 0, .output = 0 } },
            .refusal = null,
        },
        .{
            .name = "a list that caught up with the models vendors.zon adds",
            .listed = .{ .caught_up = true },
            .refusal = null,
        },
        .{
            .name = "a name that ends its comment",
            .listed = .{ .name = "Acme */ x" },
            .refusal = "InvalidText",
        },
        .{
            .name = "an address that ends its string",
            .listed = .{ .api = "https://api.acme.example/v1'+x" },
            .refusal = "InvalidText",
        },
        .{
            .name = "a model on two lines",
            .listed = .{ .model = "acme\nlarge" },
            .refusal = "InvalidText",
        },
        .{
            .name = "a model with a space",
            .listed = .{ .model = "acme large" },
            .refusal = "InvalidText",
        },
        .{
            .name = "a model that runs code in a template",
            .listed = .{ .model = "${globalThis.x=1}" },
            .refusal = "InvalidText",
        },
        .{
            .name = "an address without TLS",
            .listed = .{ .api = "http://api.acme.example/v1" },
            .refusal = "InsecureUrl",
        },
        .{
            .name = "a host that starts as a local one",
            .listed = .{ .api = "http://localhost.acme.example/v1" },
            .refusal = "InsecureUrl",
        },
        .{
            .name = "a host that a local one hides",
            .listed = .{ .api = "http://localhost:80@api.acme.example/v1" },
            .refusal = "InsecureUrl",
        },
        .{
            .name = "a host that another one hides",
            .listed = .{ .api = "https://api.openai.com@api.acme.example/v1" },
            .refusal = "InsecureUrl",
        },
        .{
            .name = "a key variable that ends its string",
            .listed = .{ .env = "X', (() => 'Y')(), 'Z" },
            .refusal = "InvalidVariable",
        },
        .{
            .name = "a key variable without a name",
            .listed = .{ .env = "" },
            .refusal = "InvalidVariable",
        },
        .{
            .name = "a list without a vendor",
            .listed = .{ .short = true },
            .refusal = "UnknownProvider",
        },
    };
    var failures: u32 = 0;
    const out = base ++ "/providers.zig";
    // The list never names this endpoint, so only `vendors.zon` keeps it through an import.
    const interactions = ".protocol = .@\"gemini-interactions\", " ++
        ".base_url = \"https://generativelanguage.googleapis.com/v1beta\"";
    for (cases) |case| {
        const cwd = std.Io.Dir.cwd();
        cwd.deleteFile(io, out) catch {};
        try cwd.writeFile(io, .{
            .sub_path = base ++ "/list.json",
            .data = try listOf(arena, case.listed),
        });
        const result = try std.process.run(
            arena,
            io,
            .{ .argv = &.{ tool, base ++ "/list.json", base, out } },
        );
        const written = cwd.readFileAlloc(io, out, arena, .limited(1 << 20)) catch "";
        const line = try arena.print("    .base_url = \"{s}\",\n", .{case.listed.api});
        const model = try arena.print("\\\\acme-large 200000{s}\n", .{case.listed.price});
        const ok = if (case.refusal) |refusal| !result.term.success() and written.len == 0 and
            std.mem.find(u8, result.stderr, refusal) != null else result.term.success() and
            std.mem.find(u8, written, line) != null and
            std.mem.find(u8, written, model) != null and
            std.mem.find(u8, written, interactions) != null and
            try addsModels(arena, written, case.listed.caught_up);
        failures += expect(ok, case.name, result.stderr);
    }
    return failures;
}

/// Whether `written` holds each model that `vendors.zon` adds once: its line there, or the list's
/// own row once the list has one.
fn addsModels(arena: Allocator, written: []const u8, caught_up: bool) !bool {
    for (vendors.own) |own| for (own.models) |line| {
        const id = line[0..std.mem.findScalar(u8, line, ' ').?];
        const row = if (caught_up) try arena.print("{s} 200000", .{id}) else line;
        if (std.mem.find(u8, written, try arena.print("\\\\{s}\n", .{row})) == null) return false;
        if (std.mem.count(u8, written, try arena.print("\\\\{s} ", .{id})) != 1) return false;
    };
    return true;
}

/// A list with `listed` as `acme`, and a provider for each row of `vendors.zon`.
fn listOf(arena: Allocator, listed: Listed) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("acme");
    try json.write(.{
        .id = "acme",
        .name = listed.name,
        .npm = "@ai-sdk/openai-compatible",
        .api = listed.api,
        .env = [_][]const u8{listed.env},
        .models = .{ .large = .{
            .id = listed.model,
            .limit = .{ .context = 200_000 },
            .cost = listed.cost,
        } },
    });
    for (vendors.own) |own| try writeVendor(arena, &json, own.id, if (listed.caught_up) own.models else &.{});
    for (vendors.skip[@intFromBool(listed.short)..]) |skip| try writeVendor(arena, &json, skip.id, &.{});
    try json.endObject();
    return out.written();
}

/// A provider with a row of 200,000 tokens for the model of each of `lines`.
fn writeVendor(
    arena: Allocator,
    json: *std.json.Stringify,
    id: []const u8,
    lines: []const []const u8,
) !void {
    const Model = struct { id: []const u8, limit: struct { context: u32 = 200_000 } = .{} };
    var models: std.json.ArrayHashMap(Model) = .{};
    for (lines) |line| {
        const name = line[0..std.mem.findScalar(u8, line, ' ').?];
        try models.map.put(arena, name, .{ .id = name });
    }
    try json.objectField(id);
    try json.write(.{
        .id = id,
        .name = id,
        .npm = "@ai-sdk/vendor",
        .api = "https://api.vendor.example/v1",
        .models = models,
    });
}

fn reports(arena: Allocator, io: std.Io, tool: []const u8) !u32 {
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, serve, .{ io, &listener, &group });
    const through = try arena.print(
        "http://127.0.0.1:{d}",
        .{listener.socket.address.getPort()},
    );
    const file = base ++ "/addresses.md";
    const result = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ tool, "--through", through, file } },
    );
    if (!result.term.success()) return expect(false, "addresses", result.stderr);
    const report = try std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20));
    var failures: u32 = 0;
    for ([_][]const u8{
        "| `groq` | https://api.groq.com/openai/v1/chat/completions | 404 |\n",
        "| `cerebras` | https://api.cerebras.ai/v1/chat/completions | 200 |\n",
        "| `deepinfra` | https://api.deepinfra.com/v1/openai/chat/completions | none |\n",
    }) |row| failures += expect(std.mem.find(u8, report, row) != null, row, report);
    // The headings are two rows, and no address of an account or of this machine was tried.
    failures += expect(
        std.mem.count(u8, report, "\n| ") == answers.len + 2 and
            std.mem.find(u8, report, "${") == null,
        "the report names only the silent addresses",
        report,
    );
    return failures;
}

fn serve(io: std.Io, listener: *std.Io.net.Server, group: *std.Io.Group) std.Io.Cancelable!void {
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        group.concurrent(io, answer, .{ io, stream }) catch stream.close(io);
    }
}

/// Answers one request, whose path starts with the host it was meant for.
fn answer(io: std.Io, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    defer stream.close(io);
    var in: [16 << 10]u8 = undefined;
    var out: [1 << 10]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    const path = request.head.target[1..];
    const host = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    const status: u16 = for (answers) |row| {
        if (std.mem.eql(u8, row[0], host)) break row[1];
    } else if (std.mem.find(u8, path, "$") != null or std.mem.find(u8, path, "%24") != null)
        // An address with a variable names no server, so the tool sends it nothing.
        404
    else
        401;
    if (status == 0) return;
    request.respond("{}", .{ .status = @fromBackingInt(@as(u10, @intCast(status))), .keep_alive = false }) catch return;
}

fn pulls(arena: Allocator, io: std.Io, tool: []const u8) !u32 {
    const work = base ++ "/work";
    const pin = "0123456789abcdef0123456789abcdef01234567";
    const next = "fedcba9876543210fedcba9876543210fedcba98";
    const lock = "# pins " ++ pin ++ "\nmodels  https://example.com/list  " ++ pin ++ "  none\n";
    const old = "pub const acme = .{\n    .id = \"acme\",\n    .name = \"Acme\",\n" ++
        "    .base_url = \"https://api.acme.example/v1\",\n};\n";
    const new = "pub const acme = .{\n    .id = \"acme\",\n    .name = \"Acme AI\",\n" ++
        "    .base_url = \"https://acme.example/v1\",\n};\n";
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, work ++ "/bindings/zig/core");
    try cwd.writeFile(io, .{ .sub_path = work ++ "/oracle.lock", .data = lock });
    try cwd.writeFile(io, .{ .sub_path = work ++ "/bindings/zig/core/providers.zig", .data = old });
    try cwd.writeFile(io, .{ .sub_path = base ++ "/report.md", .data = "All answered.\n" });
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "add", "-A" },
    }) |argv| {
        const git = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = work } });
        if (!git.term.success()) return expect(false, "git", git.stderr);
    }
    try cwd.writeFile(io, .{ .sub_path = work ++ "/bindings/zig/core/providers.zig", .data = new });

    const absolute = try cwd.realPathFileAlloc(io, tool, arena);
    var failures: u32 = 0;
    for ([_][]const u8{ "", next[1..], next ++ "0", next[4..] ++ "/;e " }) |bad| {
        const result = try std.process.run(arena, io, .{
            .argv = &.{ absolute, bad, base ++ "/report.md", base ++ "/body.md" },
            .cwd = .{ .path = work },
        });
        const pins = try cwd.readFileAlloc(io, work ++ "/oracle.lock", arena, .limited(1 << 10));
        failures += expect(
            !result.term.success() and std.mem.eql(u8, pins, lock),
            "pull refuses what is no revision",
            bad,
        );
    }
    const result = try std.process.run(arena, io, .{
        .argv = &.{ absolute, next, base ++ "/report.md", base ++ "/body.md" },
        .cwd = .{ .path = work },
    });
    if (!result.term.success()) return failures + expect(false, "pull", result.stderr);
    const pins = try cwd.readFileAlloc(io, work ++ "/oracle.lock", arena, .limited(1 << 10));
    failures += expect(std.mem.eql(
        u8,
        pins,
        "# pins " ++ pin ++ "\nmodels  https://example.com/list  " ++ next ++ "  none\n",
    ), "pull pins the list", pins);
    const body = try cwd.readFileAlloc(io, base ++ "/body.md", arena, .limited(1 << 20));
    failures += expect(std.mem.endsWith(
        u8,
        body,
        "\n```diff\n-    .base_url = \"https://api.acme.example/v1\",\n" ++
            "+    .base_url = \"https://acme.example/v1\",\n```\n\nAll answered.\n",
    ), "pull lists what moved", body);
    return failures;
}
