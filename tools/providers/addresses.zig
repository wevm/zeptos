//! Reports the listed addresses that do not answer as a model API, in Markdown:
//! `addresses [--through URL] [FILE]`.
//!
//! Each address of `bindings/zig/core/providers.zig` takes one POST of `{}` without a key. An API refuses it
//! with 400, 401, 402, 403, or 422. Any other status, or none within `deadline_ms`, is a row of the
//! report. A row is no proof that the provider is down, since some answer an empty request with
//! 404, and an address that answers is no proof that a turn runs there.
//!
//! An address with a `${NAME}` of the caller's account, or on this machine, is not tried.
//!
//! `--through` sends each request to `URL/HOST/PATH` instead, as `check.zig` runs the tool.
const std = @import("std");
const catalog = @import("core").catalog;
const within = @import("host").login.within;

const deadline_ms = 15_000;
const workers = 16;

const Address = struct {
    id: []const u8,
    url: []const u8,
    /// The status of the answer, or 0 when none came.
    status: u32 = 0,

    fn answers(self: Address) bool {
        return switch (self.status) {
            400, 401, 402, 403, 422 => true,
            else => false,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = (try init.minimal.args.toSlice(arena))[1..];
    const through: []const u8 = if (args.len > 1 and std.mem.eql(u8, args[0], "--through")) url: {
        defer args = args[2..];
        break :url args[1];
    } else "";
    if (args.len > 1) return error.Usage;

    var addresses: std.ArrayList(Address) = .empty;
    for (catalog.providers.all) |d| {
        try add(arena, &addresses, d.id, .{ .protocol = d.protocol, .base_url = d.base_url });
        for (d.endpoints) |endpoint| try add(arena, &addresses, d.id, endpoint);
    }
    std.debug.assert(addresses.items.len > 0);

    var next: std.atomic.Value(u32) = .init(0);
    var group: std.Io.Group = .init;
    for (0..workers) |_|
        try group.concurrent(init.io, work, .{ init.gpa, init.io, addresses.items, &next, through });
    try group.await(init.io);

    var out: std.Io.Writer.Allocating = .init(arena);
    var silent: u32 = 0;
    for (addresses.items) |a| if (!a.answers()) {
        silent += 1;
    };
    try out.writer.print(
        "{d} of {d} addresses answered an empty request without a key as an API does.\n",
        .{ addresses.items.len - silent, addresses.items.len },
    );
    if (silent > 0) try out.writer.writeAll("\n| Provider | Address | Status |\n| --- | --- | --- |\n");
    for (addresses.items) |a| if (!a.answers()) {
        try out.writer.print("| `{s}` | {s} | ", .{ a.id, a.url });
        if (a.status == 0) try out.writer.writeAll("none |\n") else try out.writer.print(
            "{d} |\n",
            .{a.status},
        );
    };
    if (args.len == 1)
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[0], .data = out.written() })
    else
        try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}

fn add(
    arena: std.mem.Allocator,
    addresses: *std.ArrayList(Address),
    id: []const u8,
    endpoint: catalog.Endpoint,
) !void {
    std.debug.assert(id.len > 0);
    if (std.mem.find(u8, endpoint.base_url, "${") != null) return;
    if (!std.mem.startsWith(u8, endpoint.base_url, "https://")) return;
    const path = switch (endpoint.protocol) {
        .@"anthropic-messages" => "/v1/messages",
        .@"openai-chat-completions" => "/chat/completions",
        .@"openai-responses" => "/responses",
        .@"gemini-interactions" => "/interactions",
    };
    const url = try std.mem.concat(arena, u8, &.{ endpoint.base_url, path });
    try addresses.append(arena, .{ .id = id, .url = url });
}

/// Takes addresses until none is left. Each worker writes only the ones it took.
fn work(
    gpa: std.mem.Allocator,
    io: std.Io,
    addresses: []Address,
    next: *std.atomic.Value(u32),
    through: []const u8,
) std.Io.Cancelable!void {
    for (0..addresses.len) |_| {
        const i = next.fetchAdd(1, .monotonic);
        if (i >= addresses.len) return;
        const answer = within(
            io,
            deadline_ms,
            post,
            .{ gpa, io, addresses[i].url, through },
        ) orelse continue;
        addresses[i].status = answer catch 0;
    }
}

fn post(gpa: std.mem.Allocator, io: std.Io, address: []const u8, through: []const u8) !u32 {
    std.debug.assert(std.mem.startsWith(u8, address, "https://"));
    const url = if (through.len == 0) try gpa.dupe(u8, address) else try std.mem.concat(
        gpa,
        u8,
        &.{ through, "/", address["https://".len..] },
    );
    defer gpa.free(url);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Discarding = .init(&.{});
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = "{}",
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .response_writer = &body.writer,
    });
    return @backingInt(result.status);
}
