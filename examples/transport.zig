//! A provider whose requests go through a transport the host writes, in place of `std.http`.
//! This one prints each request's method and path, then sends it on with its own `std.http`
//! client, as a proxy or a bridge to another process would answer it.
//!
//! transport PROMPT
//!
//! Reads the base URL from `ZEPTOS_ANTHROPIC_BASE_URL`, so a test server can stand in.
const std = @import("std");
const zeptos = @import("zeptos");

/// Sends each request on with `std.http`. One session sends one request at a time, so one
/// response is open at a time.
const Forward = struct {
    io: std.Io,
    base_url: []const u8,
    client: std.http.Client,
    open: Open = undefined,

    const Open = struct {
        request: std.http.Client.Request,
        response: std.http.Client.Response,
        transfer: [64]u8,
    };

    fn send(
        ctx: ?*anyopaque,
        request: zeptos.Transport.Request,
    ) zeptos.Transport.Error!zeptos.Transport.Response {
        const self: *Forward = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(std.mem.startsWith(u8, request.url, self.base_url));
        const rest = request.url[self.base_url.len..];
        const path = rest[0 .. std.mem.indexOfScalar(u8, rest, '?') orelse rest.len];
        var line: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "transport: {t} {s}\n", .{ request.method, path }) catch
            return error.RequestFailed;
        std.Io.File.stdout().writeStreamingAll(self.io, text) catch return error.RequestFailed;

        const uri = std.Uri.parse(request.url) catch return error.RequestFailed;
        const open = &self.open;
        // The request's headers already hold its content type and credential.
        open.request = self.client.request(request.method, uri, .{
            .headers = .{
                .content_type = .omit,
                .user_agent = .omit,
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = request.headers,
            .redirect_behavior = .unhandled,
        }) catch return error.RequestFailed;
        errdefer open.request.deinit();
        open.request.transfer_encoding = .{ .content_length = request.body.len };
        var buffer: [64]u8 = undefined;
        var body = open.request.sendBodyUnflushed(&buffer) catch return error.RequestFailed;
        body.writer.writeAll(request.body) catch return error.RequestFailed;
        body.end() catch return error.RequestFailed;
        open.request.connection.?.flush() catch return error.RequestFailed;
        open.response = open.request.receiveHead(&.{}) catch return error.RequestFailed;
        // A host that honors Retry-After also returns the response's headers.
        return .{
            .status = @backingInt(open.response.head.status),
            .body = open.response.reader(&open.transfer),
            .ctx = self,
            .close = close,
        };
    }

    fn close(ctx: ?*anyopaque) void {
        const self: *Forward = @ptrCast(@alignCast(ctx.?));
        self.open.request.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const prompt = if (args.len > 1) args[1] else "ping";
    const env = init.environ_map;
    const base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com";
    var forward: Forward = .{
        .io = init.io,
        .base_url = base_url,
        .client = .{ .allocator = init.gpa, .io = init.io },
    };
    defer forward.client.deinit();

    // Each request goes through `forward` in place of `std.http`.
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ANTHROPIC_API_KEY"),
            .base_url = base_url,
            .transport = .{ .ctx = &forward, .request = Forward.send },
        })},
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    const request = try session.send(.{ .prompt = prompt });
    const finished = try session.wait(request.id);
    switch (finished.result.?) {
        .ok => |ok| try std.Io.File.stdout().writeStreamingAll(init.io, ok.message),
        .err => |message| {
            std.debug.print("transport: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
