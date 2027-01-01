//! A store over the HTTP routes of a store server (`src/remote/rules.blood`), such as `zeptos serve` or
//! a TypeScript client with the `server()` plugin. After the TypeScript package's `Store.remote`
//! (`bindings/ts/src/Store.ts`): a call that fails on the way goes again up to five times with
//! growing, jittered waits. An append whose answer was lost may have landed, so a later conflict
//! reads the rows back, and rows equal to the caller's count as its own.
//!
//! Differences from TypeScript: `Store.Error` names only `Conflict` and `Unavailable`, so a fence
//! that another process took reads as a conflict, and a refused read or append as `Unavailable`.
//! `refusal` returns the word of the last one. `follow` calls a listener and blocks its task,
//! where TypeScript returns an iterator.
const std = @import("std");
const host = @import("host");
const Channel = @import("channel.zig").Channel;
const Store = @import("store.zig").Store;
const rules = @import("remote").rules;

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// How long one request may take, and how often one that fails on the way is sent.
const request_ms = 30_000;
const attempts = 5;
/// An idle connection is used again within this time. Node's HTTP server closes one after 5 s.
const idle_ms = 4000;
/// A server sends a ping every 15 s, so a stream silent for three of them is cut.
const stall_ms = 45_000;
/// The most bytes one answer or one event of a stream holds: a row of the largest append, whose
/// JSON may double it, and the largest batch besides.
const max_answer_bytes = 64 << 20;
/// The longest row that an append's body holds beside its other fields.
const max_row_bytes = rules.max_append_bytes - (64 << 10);

pub const Remote = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    http: std.http.Client,
    /// When the last request went out, on the `boot` clock.
    sent_at: std.atomic.Value(u64) = .init(0),
    /// The word of the last refusal, under `mutex`.
    mutex: std.Io.Mutex = .init,
    word: [32]u8 = undefined,
    word_len: u8 = 0,

    pub const Options = struct {
        /// The server's URL, with the path its routes live under. Borrowed.
        url: []const u8,
        /// Headers for each request, such as `authorization`. Borrowed.
        headers: []const std.http.Header = &.{},
        /// Returns the headers of one request in place of `headers`, for a token that expires. The
        /// arena lives until the request ends. Any thread may call it.
        authorize: ?Authorize = null,
    };

    pub const Authorize = struct {
        ctx: ?*anyopaque = null,
        call: *const fn (ctx: ?*anyopaque, arena: Allocator) Store.Error![]const std.http.Header,
    };

    /// Opens nothing until the first call. `deinit` closes the connections.
    pub fn init(gpa: Allocator, io: std.Io, options: Options) Remote {
        assert(options.url.len > 0);
        return .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .http = .{ .allocator = gpa, .io = host.dialer.over(io) },
        };
    }

    /// Closes the connections. No call may run.
    pub fn deinit(self: *Remote) void {
        self.http.deinit();
    }

    /// The store for a client's `remote`. The remote must not move while it is used.
    pub fn store(self: *Remote) Store {
        return .{
            .ctx = self,
            .append = append,
            .append_fenced = appendFenced,
            .read = read,
            .send = send,
            .upload = upload,
            .wake = wake,
            .follow = follow,
            .session = session,
            .max_row_bytes = max_row_bytes,
        };
    }

    /// The server's channel routes, for a client's `channel`, as TypeScript's `relay()`.
    pub fn channel(self: *Remote) Channel {
        return .{ .ctx = self, .publish = publish, .subscribe = subscribe };
    }

    /// The word of the last call the server refused, such as `unauthorized`, copied to `buffer`.
    pub fn refusal(self: *Remote, buffer: *[32]u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        @memcpy(buffer[0..self.word_len], self.word[0..self.word_len]);
        return buffer[0..self.word_len];
    }

    fn refused(self: *Remote, code: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.word_len = @intCast(@min(code.len, self.word.len));
        @memcpy(self.word[0..self.word_len], code[0..self.word_len]);
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        return self.write(.{ .scope = scope, .expected = expected, .rows = rows });
    }

    fn appendFenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        return self.write(.{ .scope = scope, .expected = expected, .rows = rows, .fence = fence });
    }

    const Append = struct {
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: ?Store.Fence = null,
        session: ?[]const u8 = null,
    };

    fn write(self: *Remote, a: Append) Store.Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        return switch (try self.put(arena.allocator(), a)) {
            .queued => {},
            .full, .refused => error.Unavailable,
        };
    }

    fn upload(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        row: []const u8,
        arena: Allocator,
    ) Store.Error!Store.Sent {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        return self.put(arena, .{ .scope = scope, .expected = expected, .rows = &.{row} });
    }

    /// Appends rows, or returns the word of a server that refuses them for good.
    fn put(self: *Remote, arena: Allocator, a: Append) Store.Error!Store.Sent {
        assert(a.rows.len > 0);
        const body = try json(arena, .{
            .scope = a.scope,
            .expected = a.expected,
            .rows = a.rows,
            .fence = a.fence,
        });
        const path = try route(arena, a.session, a.scope, "append");
        var unsure = false;
        for (0..attempts) |attempt| {
            if (attempt > 0) try self.pause(@intCast(attempt - 1));
            const answer = self.call(arena, .POST, path, body) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                unsure = true;
                continue;
            };
            if (answer.status == 204) return .{ .queued = a.expected };
            const code = answer.code(arena);
            self.refused(code);
            if (std.mem.eql(u8, code, "fenced")) return error.Conflict;
            if (std.mem.eql(u8, code, "conflict")) {
                // An earlier attempt may have landed these rows without its answer arriving.
                if (unsure and try self.same(arena, a))
                    return .{ .queued = a.expected };
                return error.Conflict;
            }
            // A token may be renewed.
            if (std.mem.eql(u8, code, "unauthorized")) return error.Unavailable;
            if (!std.mem.eql(u8, code, "unavailable")) return .{ .refused = code };
            unsure = true;
        }
        return error.Unavailable;
    }

    fn same(self: *Remote, arena: Allocator, a: Append) Store.Error!bool {
        const landed = try self.rowsOf(a.session, a.scope, .{
            .from = a.expected,
            .limit = @intCast(a.rows.len),
        }, arena);
        if (landed.len != a.rows.len) return false;
        for (landed, a.rows) |row, mine| if (!std.mem.eql(u8, row, mine)) return false;
        return true;
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        return self.rowsOf(null, scope, .{ .from = from, .limit = limit }, arena);
    }

    const Range = struct { from: u32, limit: u32 };

    fn rowsOf(
        self: *Remote,
        id: ?[]const u8,
        scope: []const u8,
        range: Range,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        var rows: std.ArrayList([]const u8) = .empty;
        while (rows.items.len < range.limit) {
            const got: u32 = @intCast(rows.items.len);
            const path = try arena.print("{s}?scope={s}&from={d}&limit={d}", .{
                try route(arena, id, scope, "read"),
                try escape(arena, scope),
                range.from + got,
                range.limit - got,
            });
            const Page = struct { more: bool, rows: []const []const u8 };
            const page = parse(Page, arena, try self.answered(arena, .GET, path, "")) orelse
                return error.Unavailable;
            try rows.appendSlice(arena, page.rows);
            if (!page.more or page.rows.len == 0) break;
        }
        assert(rows.items.len <= range.limit);
        return rows.items;
    }

    fn send(
        ctx: ?*anyopaque,
        id: []const u8,
        command: []const u8,
        after: u32,
        arena: Allocator,
    ) Store.Error!Store.Sent {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        const path = try arena.print("/v1/sessions/{s}/send?from={d}", .{
            try escape(arena, id), after,
        });
        var unsure = false;
        for (0..attempts) |attempt| {
            if (attempt > 0) try self.pause(@intCast(attempt - 1));
            const answer = self.call(arena, .POST, path, command) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                unsure = true;
                continue;
            };
            const Queued = struct { seq: u32 };
            if (answer.status == 200) {
                const queued = parse(Queued, arena, answer.body) orelse return error.Unavailable;
                if (queued.seq == 0) return error.Unavailable;
                return .{ .queued = queued.seq - 1 };
            }
            const code = answer.code(arena);
            self.refused(code);
            if (std.mem.eql(u8, code, "inbox-full")) return .full;
            if (std.mem.eql(u8, code, "unavailable")) {
                unsure = true;
                continue;
            }
            // An earlier attempt may have queued the command, and a token may be renewed.
            if (unsure or std.mem.eql(u8, code, "unauthorized")) return error.Unavailable;
            return .{ .refused = code };
        }
        return error.Unavailable;
    }

    fn wake(ctx: ?*anyopaque, id: []const u8) void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const name = escape(arena.allocator(), id) catch return;
        const path = arena.allocator().print("/v1/sessions/{s}/wake", .{name}) catch return;
        // The device asks again while its input waits.
        _ = self.call(arena.allocator(), .POST, path, "") catch return;
    }

    fn follow(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        listener: Store.Listener,
    ) Store.Error!void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        return self.stream(null, scope, from, listener);
    }

    /// Reads a scope's server-sent events, each a line `data: {"from":0,"rows":[]}`.
    fn stream(
        self: *Remote,
        id: ?[]const u8,
        scope: []const u8,
        from: u32,
        listener: Store.Listener,
    ) Store.Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try a.print("{s}?scope={s}&from={d}", .{
            try route(a, id, scope, "follow"), try escape(a, scope), from,
        });
        const Rows = struct {
            listener: Store.Listener,
            next: u32,

            fn heard(r: *@This(), scratch: Allocator, data: ?[]const u8) Store.Error!void {
                const text = data orelse return r.listener.heard(r.listener.ctx, &.{}, r.next);
                const Batch = struct { from: u32, rows: []const []const u8 };
                const batch = parse(Batch, scratch, text) orelse return error.Unavailable;
                if (batch.from != r.next) return error.Unavailable;
                r.listener.heard(r.listener.ctx, batch.rows, r.next);
                r.next += @intCast(batch.rows.len);
            }
        };
        var rows: Rows = .{ .listener = listener, .next = from };
        return self.events(path, &rows);
    }

    /// Reads the server-sent events of `path` until the stream ends. `reader.heard` takes the data
    /// of each, or null for a ping.
    fn events(self: *Remote, path: []const u8, reader: anytype) Store.Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const open = try a.create(Open);
        try self.connect(a, open, .GET, path, "");
        defer open.request.deinit();
        if (open.status != 200) {
            const answer = open.rest(self.io, a) catch return error.Unavailable;
            self.refused(answer.code(a));
            return error.Unavailable;
        }
        var line: std.Io.Writer.Allocating = .init(self.gpa);
        defer line.deinit();
        while (try readLine(self.io, open.body, &line)) {
            const text = line.written();
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            if (std.mem.startsWith(u8, text, ":"))
                try reader.heard(scratch.allocator(), null)
            else if (std.mem.startsWith(u8, text, "data: "))
                try reader.heard(scratch.allocator(), text["data: ".len..]);
        }
    }

    fn publish(ctx: ?*anyopaque, topic: []const u8, data: []const u8) void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const path = topicRoute(arena.allocator(), topic) catch return;
        // A message that is lost on the way stays lost.
        _ = self.call(arena.allocator(), .POST, path, data) catch return;
    }

    fn subscribe(
        ctx: ?*anyopaque,
        topic: []const u8,
        listener: Channel.Listener,
    ) error{ OutOfMemory, Unavailable }!void {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const Messages = struct {
            listener: Channel.Listener,

            fn heard(m: @This(), scratch: Allocator, data: ?[]const u8) Store.Error!void {
                const text = data orelse return;
                const message = parse([]const u8, scratch, text) orelse return error.Unavailable;
                m.listener.heard(m.listener.ctx, message);
            }
        };
        const path = try topicRoute(arena.allocator(), topic);
        self.events(path, Messages{ .listener = listener }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
    }

    /// The store of one session, whose agents' scopes it reaches through the session's routes.
    const Scoped = struct { remote: *Remote, id: []const u8 };

    fn session(ctx: ?*anyopaque, id: []const u8, arena: Allocator) Store.Error!Store {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        const scoped = try arena.create(Scoped);
        scoped.* = .{ .remote = self, .id = try arena.dupe(u8, id) };
        const Calls = struct {
            fn of(c: ?*anyopaque) *Scoped {
                return @ptrCast(@alignCast(c.?));
            }

            fn append(
                c: ?*anyopaque,
                scope: []const u8,
                expected: u32,
                rows: []const []const u8,
            ) Store.Error!void {
                return of(c).remote.write(.{
                    .scope = scope,
                    .expected = expected,
                    .rows = rows,
                    .session = of(c).id,
                });
            }

            fn appendFenced(
                c: ?*anyopaque,
                scope: []const u8,
                expected: u32,
                rows: []const []const u8,
                fence: Store.Fence,
            ) Store.Error!void {
                return of(c).remote.write(.{
                    .scope = scope,
                    .expected = expected,
                    .rows = rows,
                    .fence = fence,
                    .session = of(c).id,
                });
            }

            fn read(
                c: ?*anyopaque,
                scope: []const u8,
                from: u32,
                limit: u32,
                a: Allocator,
            ) Store.Error![]const []const u8 {
                const range: Range = .{ .from = from, .limit = limit };
                return of(c).remote.rowsOf(of(c).id, scope, range, a);
            }

            fn follow(
                c: ?*anyopaque,
                scope: []const u8,
                from: u32,
                listener: Store.Listener,
            ) Store.Error!void {
                return of(c).remote.stream(of(c).id, scope, from, listener);
            }

            fn send(
                c: ?*anyopaque,
                to: []const u8,
                command: []const u8,
                after: u32,
                a: Allocator,
            ) Store.Error!Store.Sent {
                return Remote.send(of(c).remote, to, command, after, a);
            }

            fn upload(
                c: ?*anyopaque,
                scope: []const u8,
                expected: u32,
                row: []const u8,
                a: Allocator,
            ) Store.Error!Store.Sent {
                return of(c).remote.put(a, .{
                    .scope = scope,
                    .expected = expected,
                    .rows = &.{row},
                    .session = of(c).id,
                });
            }

            fn wake(c: ?*anyopaque, to: []const u8) void {
                Remote.wake(of(c).remote, to);
            }
        };
        return .{
            .ctx = scoped,
            .append = Calls.append,
            .append_fenced = Calls.appendFenced,
            .read = Calls.read,
            .send = Calls.send,
            .upload = Calls.upload,
            .max_row_bytes = max_row_bytes,
            .wake = Calls.wake,
            .follow = Calls.follow,
        };
    }

    const Answer = struct {
        status: u32,
        body: []const u8,

        /// The word of a refused request's body. A proxy's own page counts as `unavailable`.
        fn code(a: Answer, arena: Allocator) []const u8 {
            const Body = struct { code: []const u8 };
            if (a.status >= 500 or a.status == 429) return "unavailable";
            if (parse(Body, arena, a.body)) |body| return body.code;
            return switch (a.status) {
                401 => "unauthorized",
                403 => "forbidden",
                else => "invalid-response",
            };
        }
    };

    /// Runs a request that changes nothing until the server answers 200, and returns the body.
    fn answered(
        self: *Remote,
        arena: Allocator,
        method: std.http.Method,
        path: []const u8,
        body: []const u8,
    ) Store.Error![]const u8 {
        for (0..attempts) |attempt| {
            if (attempt > 0) try self.pause(@intCast(attempt - 1));
            const answer = self.call(arena, method, path, body) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            if (answer.status == 200) return answer.body;
            const code = answer.code(arena);
            self.refused(code);
            if (!std.mem.eql(u8, code, "unavailable")) return error.Unavailable;
        }
        return error.Unavailable;
    }

    /// Sends one request and reads its whole answer.
    fn call(
        self: *Remote,
        arena: Allocator,
        method: std.http.Method,
        path: []const u8,
        body: []const u8,
    ) Store.Error!Answer {
        const answer = host.login.within(self.io, request_ms, exchange, .{
            self, arena, method, path, body,
        }) orelse return error.Unavailable;
        return answer catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.dropIdle();
            return error.Unavailable;
        };
    }

    /// Closes the idle connections. The server closed them too, when it closed one like them, and
    /// each would cost the next request an attempt.
    fn dropIdle(self: *Remote) void {
        const pool = &self.http.connection_pool;
        pool.mutex.lockUncancelable(self.http.io);
        defer pool.mutex.unlock(self.http.io);
        while (pool.free.popFirst()) |node| {
            const idle: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            pool.free_len -= 1;
            idle.destroy(self.http.io);
        }
        assert(pool.free_len == 0);
    }

    fn exchange(
        self: *Remote,
        arena: Allocator,
        method: std.http.Method,
        path: []const u8,
        body: []const u8,
    ) !Answer {
        var open: Open = undefined;
        try self.sendHead(arena, &open, method, path, body);
        defer open.request.deinit();
        return .{
            .status = open.status,
            .body = try open.body.allocRemaining(arena, .limited(max_answer_bytes)),
        };
    }

    /// A request whose head was answered, and its body.
    const Open = struct {
        request: std.http.Client.Request,
        response: std.http.Client.Response,
        status: u32,
        body: *std.Io.Reader,
        transfer: [16 << 10]u8,
        ready: bool,

        fn rest(open: *Open, io: std.Io, arena: Allocator) !Answer {
            const body = host.login.within(io, request_ms, std.Io.Reader.allocRemaining, .{
                open.body, arena, std.Io.Limit.limited(max_answer_bytes),
            }) orelse return error.ReadFailed;
            return .{ .status = open.status, .body = try body };
        }
    };

    fn connect(
        self: *Remote,
        arena: Allocator,
        open: *Open,
        method: std.http.Method,
        path: []const u8,
        body: []const u8,
    ) Store.Error!void {
        open.ready = false;
        const sent = host.login.within(self.io, request_ms, sendHead, .{
            self, arena, open, method, path, body,
        }) orelse {
            // The answer may have come as the task was canceled.
            if (open.ready) open.request.deinit();
            return error.Unavailable;
        };
        sent catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.dropIdle();
            return error.Unavailable;
        };
    }

    /// Sends a request and reads the head of its answer into `open`, which must not move.
    fn sendHead(
        self: *Remote,
        arena: Allocator,
        open: *Open,
        method: std.http.Method,
        path: []const u8,
        body: []const u8,
    ) !void {
        const base = std.mem.trimEnd(u8, self.options.url, "/");
        const url = try std.mem.concat(arena, u8, &.{ base, path });
        const headers = if (self.options.authorize) |a|
            try a.call(a.ctx, arena)
        else
            self.options.headers;
        const now: u64 = @intCast(@max(0, std.Io.Clock.boot.now(self.io).toMilliseconds()));
        if (now -| self.sent_at.swap(now, .monotonic) > idle_ms) self.dropIdle();
        open.request = try self.http.request(method, try std.Uri.parse(url), .{
            .headers = .{
                .content_type = if (body.len > 0) .{ .override = "application/json" } else .omit,
                // Without a decompressor linked, as `host.net` sends its requests.
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        });
        errdefer host.dialer.abandon(&open.request);
        if (method == .POST) {
            open.request.transfer_encoding = .{ .content_length = body.len };
            // `sendBodyComplete` would use `body` as its buffer and overwrite it once a socket takes
            // a part, and a call that fails on the way sends it once more.
            var buffer: [64]u8 = undefined;
            var writer = try open.request.sendBodyUnflushed(&buffer);
            try writer.writer.writeAll(body);
            try writer.end();
            try open.request.connection.?.flush();
        } else try open.request.sendBodiless();
        open.response = try open.request.receiveHead(&.{});
        open.status = @backingInt(open.response.head.status);
        open.body = open.response.reader(&open.transfer);
        open.ready = true;
    }

    /// Waits 50 ms doubled for each attempt, up to 5 s, less a random half.
    fn pause(self: *Remote, attempt: u6) Store.Error!void {
        const most: u64 = @min(5000, @as(u64, 50) << @min(attempt, 10));
        var bytes: [4]u8 = undefined;
        self.io.random(&bytes);
        const ms = most / 2 + std.mem.readInt(u32, &bytes, .little) % (most / 2);
        // A canceled task stops here, and its next wait reports the cancelation.
        self.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {
            self.io.recancel();
            return error.Unavailable;
        };
    }
};

/// Reads one line without its end into `line`. False at the end of the stream.
fn readLine(
    io: std.Io,
    body: *std.Io.Reader,
    line: *std.Io.Writer.Allocating,
) Store.Error!bool {
    line.clearRetainingCapacity();
    const limit: std.Io.Limit = .limited(max_answer_bytes);
    const read = host.login.within(io, stall_ms, std.Io.Reader.streamDelimiterLimit, .{
        body, &line.writer, '\n', limit,
    }) orelse return error.Unavailable;
    _ = read catch return error.Unavailable;
    // The delimiter stays in the buffer, and the end of the stream leaves nothing there.
    const end = body.takeByte() catch return false;
    return if (end == '\n') true else error.Unavailable;
}

/// The path of `action` on `scope`: its session's, or the namespace's for `app/` and `sessions`.
fn route(
    arena: Allocator,
    id: ?[]const u8,
    scope: []const u8,
    action: []const u8,
) error{OutOfMemory}![]const u8 {
    const slash = std.mem.indexOfScalar(u8, scope, '/');
    if (slash == null or std.mem.startsWith(u8, scope, "app/"))
        return arena.print("/v1/{s}", .{action});
    const name = try escape(arena, id orelse scope[slash.? + 1 ..]);
    return arena.print("/v1/sessions/{s}/{s}", .{ name, action });
}

/// The path of a topic. One of a session, `sessions/<id>/<name>`, sits under the session's.
fn topicRoute(arena: Allocator, topic: []const u8) error{OutOfMemory}![]const u8 {
    const kind = "sessions/";
    if (std.mem.startsWith(u8, topic, kind)) {
        const rest = topic[kind.len..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| return arena.print(
            "/v1/sessions/{s}/channel/{s}",
            .{ try escape(arena, rest[0..slash]), try escape(arena, rest[slash + 1 ..]) },
        );
    }
    return arena.print("/v1/channel/{s}", .{try escape(arena, topic)});
}

/// `text` as one part of a path or a query.
fn escape(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.Uri.Component.percentEncode(&out.writer, text, unreserved) catch return error.OutOfMemory;
    return out.written();
}

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null;
}

fn json(arena: Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch
        return error.OutOfMemory;
    return out.written();
}

/// Reads an answer of the server. Null for one that is not the server's.
fn parse(comptime T: type, arena: Allocator, text: []const u8) ?T {
    const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(T, arena, text, lax) catch null;
}
