//! The store server: serves a client's store to devices over HTTP, so their sessions share one
//! log, and runs a fallback brain for a session that no device runs. After the TypeScript
//! package's `server()` plugin (`bindings/ts/src/plugins/server.ts`), with the same routes and
//! answers, which `src/remote/rules.zig` decides. Devices reach it with `Remote.store`.
//!
//! The server starts a brain in three cases: an input lands for a session whose lease nobody
//! holds, a device asks with `wake`, or a lease reaches its deadline without a release
//! (`specs/009-follow` F9). A brain that fails starts again after `retry_ms`, and one that finds
//! the lease held starts again at its deadline.
//!
//! Bounds: `Options.max_connections` open connections, each on a thread with one arena,
//! `Options.head_ms` for a head and five times that for a body or an answer,
//! `rules.max_append_bytes` for one body, and `max_messages` channel messages for each reader, of
//! which a slow one loses the oldest.
//!
//! A server with many devices has many more threads than processors, where the allocators of Zig's
//! standard library spin. `Heap` serves such a program, as `examples/server.zig` shows.
//!
//! What lands wakes only the readers of its scope or topic, so the work of one append does not
//! grow with the open streams. Appends to different scopes run side by side in a store that
//! declares itself `concurrent`. One mutex orders the calls of any other.
//!
//! Differences from TypeScript: the server listens itself, since Zig has no `fetch` handler that
//! a host calls, and it serves no `/socket` route, so each stream takes a connection. There the
//! host's own server bounds the time of a request. A conflict
//! names no `actual` length, and a reader that fell behind keeps at most `max_waiting_bytes`.
const std = @import("std");
const inbox_log = @import("inbox");
const remote = @import("remote");
const Client = @import("client.zig").Client;
const Session = @import("session.zig").Session;
const Store = @import("store.zig").Store;
const follow = @import("follow.zig");
const inbox = @import("inbox.zig");
const live = @import("live.zig");

const http = std.http;
const rules = remote.rules;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The channel messages, and their bytes past the first, kept for a reader that has not caught up.
const max_messages = 1024;
const max_waiting_bytes = 1 << 20;
/// The most messages that wait unclaimed in one inbox, `limits.inbox`.
const inbox_limit = 64;
/// The most bytes of rows one answer or event holds, unless its first row is longer.
const batch_bytes = 1 << 20;
/// How often a stream without news sends a ping.
const ping_ms = 15_000;
/// How often a stream reads a store that another process may write too.
const poll_ms = 1000;
/// A lease that ended this long ago is over on every clock the owner's margin allows.
const expired_ms = 250;
/// How long a session waits after its brain failed, and a namespace after its recall did.
const retry_ms = 2000;
/// How long a fallback brain waits for another input before it releases the lease.
const linger_ms = 1000;
/// The most a request's head holds, as Node bounds it. Each connection keeps a buffer this long.
const max_head_bytes = 16 << 10;
/// A request's body and its answer may each take this many times `Options.head_ms`, as Node allows
/// 60 s for a head and 300 s for a request.
const body_share = 5;
/// The namespaces whose index length is kept between new sessions.
const max_indexes = 256;

/// A command a device sends, for `authorize`.
pub const Command = struct {
    type: enum { agent, cancel, move, replace, send, steer },
    /// The request it names.
    request_id: ?[]const u8 = null,
    /// A prompt's text.
    text: ?[]const u8 = null,
    /// The hand a prompt asks for.
    hand: ?[]const u8 = null,
};

/// What a request touches. `session` is empty for the namespace's own routes.
pub const Touched = struct {
    action: rules.Action,
    session: []const u8 = "",
    /// The scope of an append, a read, or a follow, or a channel's topic.
    name: []const u8 = "",
    /// The rows of an append.
    rows: []const []const u8 = &.{},
    command: ?Command = null,
};

/// How `authorize` answers.
pub const Grant = union(enum) {
    unauthorized,
    forbidden,
    allowed: struct {
        /// Names the caller to `Server.close`.
        caller: []const u8,
        /// The store's part that the caller reaches.
        namespace: []const u8 = "",
    },
};

pub const Authorize = struct {
    ctx: ?*anyopaque = null,
    /// Admits a request by its headers and what it touches. The arena lives as long as the
    /// request. Any connection's thread may call it.
    call: *const fn (
        ctx: ?*anyopaque,
        headers: []const http.Header,
        touched: Touched,
        arena: Allocator,
    ) Grant,
};

/// Answers the settings of a fallback brain's session, such as its model.
pub const Settings = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (
        ctx: ?*anyopaque,
        run: Run,
        arena: Allocator,
    ) Session.Options,

    /// The session that a fallback brain opens.
    pub const Run = struct { namespace: []const u8, session_id: []const u8 };
};

/// An error that reached no caller.
pub const Failure = Client.InitError || Session.OpenError || Session.Error || inbox.Error ||
    Store.Error || std.Io.ConcurrentError || std.Io.Writer.Error ||
    std.Io.Reader.Error || http.Server.Request.ExpectContinueError;

pub const Options = struct {
    authorize: Authorize,
    /// Run a session that no device runs. Needs one of the client's `providers`.
    brain: bool = true,
    /// The path the routes live under, such as `/sync`.
    path: []const u8 = "",
    session: ?Settings = null,
    /// The most connections open at once, from 1. One more is closed as it opens, and its device
    /// tries again. Each open stream holds one, on a thread and a file descriptor of its own.
    max_connections: u32 = 1024,
    /// How long a connection may take to send the head of a request, from its start or its last
    /// answer. Its body and its answer may take five times as long, and so may each event of a
    /// stream. The server closes a connection that takes longer.
    head_ms: u32 = 60_000,
    /// The namespaces whose sessions a server that crashed or restarted left in the middle, which
    /// it runs on as it starts. Without them, a session waits for a device or its next input.
    namespaces: []const []const u8 = &.{},
    /// Hears an error that reached no caller, such as a brain that could not open.
    fail: ?*const fn (err: Failure) void = null,
};

/// The session of a namespace, as the key of the server's maps.
const Key = []const u8;

/// A stream or a brain that waits for what lands at one place.
const Listener = struct {
    kind: enum { scope, topic },
    /// The namespace, a zero, and the scope or the topic. Outlives the listener.
    place: []const u8,
    /// What `Server.close` ends it by. Null for a brain.
    stream: ?struct { caller: []const u8, session: []const u8, name: []const u8 } = null,
    /// The next one in the same bucket.
    next: ?*Listener = null,
    changed: std.Io.Condition = .init,
    /// Something landed since `Server.fresh`.
    news: bool = false,
    ended: bool = false,
    /// A topic's messages that this reader has not taken, oldest first.
    messages: std.ArrayList([]u8) = .empty,
    bytes: u64 = 0,
};

/// An open connection, which `watch` ends at its deadline.
const Connection = struct {
    stream: std.Io.net.Stream,
    node: std.DoublyLinkedList.Node = .{},
    until: u64 = std.math.maxInt(u64),
};

/// The last lease of a session. A count is a row's position and one.
const Lease = struct {
    /// When it ends, or 0 once it was released.
    until: u64 = 0,
    count: u64 = 0,
    /// The last message in the inbox.
    asked: u64 = 0,
    /// When a brain starts again after one that failed. It may have failed before its lease.
    retry: u64 = 0,
};

/// The new sessions of one namespace, whose rows go to its index together.
const Index = struct {
    /// The rows of the index that this server saw.
    length: u32 = 0,
    users: u32 = 0,
    busy: bool = false,
    waiting: std.ArrayList(*Ticket) = .empty,
    settled: std.Io.Condition = .init,

    const Ticket = struct { id: []const u8, result: ?Store.Error!void = null };
};

/// A server of one client. `init`, then `serve` on a listener.
pub const Server = struct {
    gpa: Allocator,
    io: std.Io,
    client: *const Client,
    options: Options,
    /// Orders the calls of a store that is not `concurrent`.
    store_mutex: std.Io.Mutex = .init,
    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    connections: u32 = 0,
    open: std.DoublyLinkedList = .{},
    /// The open streams, without the brains.
    streams: u32 = 0,
    /// How often `close` ran, so a stream that opens meanwhile asks `authorize` again.
    closes: u64 = 0,
    /// Who waits, by the hash of the place.
    listeners: [1024]?*Listener = @splat(null),
    indexes: std.StringHashMapUnmanaged(*Index) = .empty,
    /// The leases of the sessions that this server heard from and somebody holds.
    leases: std.StringHashMapUnmanaged(Lease) = .empty,
    /// The sessions a fallback brain runs, and whether one was asked for meanwhile.
    running: std.StringHashMapUnmanaged(bool) = .empty,
    stopping: bool = false,

    /// `client` needs a `store` with `append_fenced`. It and `options` must outlive the server.
    pub fn init(client: *const Client, options: Options) error{InvalidStore}!Server {
        const store = client.options.store orelse return error.InvalidStore;
        if (store.append_fenced == null) return error.InvalidStore;
        assert(options.max_connections > 0);
        assert(options.head_ms > 0);
        return .{ .gpa = client.gpa, .io = client.io, .client = client, .options = options };
    }

    pub fn deinit(s: *Server) void {
        assert(s.connections == 0);
        assert(s.open.first == null);
        assert(s.running.count() == 0);
        for (s.listeners) |first| assert(first == null);
        while (s.indexes.count() > 0) s.dropIndex();
        s.indexes.deinit(s.gpa);
        var keys = s.leases.keyIterator();
        while (keys.next()) |key| s.gpa.free(key.*);
        s.leases.deinit(s.gpa);
        s.running.deinit(s.gpa);
    }

    /// Serves `listener` until the task is canceled. Open sessions of the fallback brain stop
    /// where they are, as after a crash, and resume at the next wake.
    pub fn serve(s: *Server, listener: *std.Io.net.Server) error{ Canceled, AcceptFailed }!void {
        var tasks: std.Io.Group = .init;
        // Without a unit of concurrency there is no server, only a listener that nobody hears.
        defer {
            s.stop();
            tasks.cancel(s.io);
        }
        tasks.concurrent(s.io, watch, .{ s, &tasks }) catch return error.AcceptFailed;
        // Its own task, since a store that never answers holds `watch`.
        tasks.concurrent(s.io, cutLate, .{s}) catch return error.AcceptFailed;
        while (true) {
            const stream = listener.accept(s.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionAborted,
                error.SystemResources,
                error.ProcessFdQuotaExceeded,
                error.SystemFdQuotaExceeded,
                => {
                    try s.io.sleep(.fromMilliseconds(10), .awake);
                    continue;
                },
                else => return error.AcceptFailed,
            };
            if (!s.admit()) {
                stream.close(s.io);
                continue;
            }
            tasks.concurrent(s.io, connection, .{ s, &tasks, stream }) catch {
                stream.close(s.io);
                s.leave();
            };
        }
    }

    fn stop(s: *Server) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.stopping = true;
        for (s.listeners) |first| {
            var it = first;
            while (it) |l| : (it = l.next) l.changed.signal(s.io);
        }
    }

    fn admit(s: *Server) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.connections >= s.options.max_connections) return false;
        s.connections += 1;
        return true;
    }

    fn leave(s: *Server) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        assert(s.connections > 0);
        s.connections -= 1;
    }

    fn track(s: *Server, c: *Connection) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.open.append(&c.node);
    }

    fn untrack(s: *Server, c: *Connection) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.open.remove(&c.node);
    }

    /// Gives a connection `ms` for what it does next.
    fn limit(s: *Server, c: *Connection, ms: u64) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        c.until = boot(s.io) +| ms;
    }

    /// Ends the connections past their deadline. Their tasks then close them.
    fn cutLate(s: *Server) std.Io.Cancelable!void {
        while (true) {
            try s.io.sleep(.fromMilliseconds(expired_ms), .awake);
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            const now = boot(s.io);
            var it = s.open.first;
            while (it) |node| : (it = node.next) {
                const c: *Connection = @fieldParentPtr("node", node);
                if (c.until > now) continue;
                c.until = std.math.maxInt(u64);
                // A peer that is gone already has nothing left to end.
                c.stream.shutdown(s.io, .both) catch {};
            }
        }
    }

    fn bucket(s: *Server, place: []const u8) *?*Listener {
        return &s.listeners[std.hash.Wyhash.hash(0, place) % s.listeners.len];
    }

    fn listen(s: *Server, l: *Listener) void {
        assert(l.next == null);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const first = s.bucket(l.place);
        l.next = first.*;
        first.* = l;
        if (l.stream != null) s.streams += 1;
    }

    fn unlisten(s: *Server, l: *Listener) void {
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            var at = s.bucket(l.place);
            while (at.*.? != l) at = &at.*.?.next;
            at.* = l.next;
            if (l.stream != null) s.streams -= 1;
        }
        for (l.messages.items) |data| s.gpa.free(data);
        l.messages.deinit(s.gpa);
    }

    /// Forgets the news a listener has, which then looks for itself. False once it must end.
    fn fresh(s: *Server, l: *Listener) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        l.news = false;
        return !l.ended and !s.stopping;
    }

    /// Waits for news since `fresh`, at most `ms`.
    fn wait(s: *Server, l: *Listener, ms: u64) std.Io.Cancelable!void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.waitLocked(l, ms);
    }

    fn waitLocked(s: *Server, l: *Listener, ms: u64) std.Io.Cancelable!void {
        if (l.news or l.ended or s.stopping) return;
        l.changed.waitTimeout(s.io, &s.mutex, timeout(s.io, ms)) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }

    /// Whether a listener must end, without forgetting its news.
    fn over(s: *Server, l: *const Listener) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return l.ended or s.stopping;
    }

    fn closed(s: *Server) u64 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.closes;
    }

    fn report(s: *Server, err: Failure) void {
        if (err == error.Canceled) return;
        if (s.options.fail) |fail| fail(err);
    }

    pub const CloseOptions = struct {
        caller: []const u8,
        /// Ends the streams of this session. Without it and `name`, all of the caller's.
        session: ?[]const u8 = null,
        /// Ends the streams of this scope or topic, besides those of `session`.
        name: ?[]const u8 = null,

        fn names(options: CloseOptions, session: []const u8, name: []const u8) bool {
            if (options.session == null and options.name == null) return true;
            if (options.session) |id| if (std.mem.eql(u8, session, id)) return true;
            return if (options.name) |of| std.mem.eql(u8, name, of) else false;
        }
    };

    /// Ends the open streams of a caller, for an app that revokes access. The app removes the
    /// grant first, so the device's reconnect fails `authorize`. A stream that was admitted before
    /// and opens now asks again. No row that lands after this reaches the caller. From any thread.
    pub fn close(s: *Server, options: CloseOptions) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.closes += 1;
        for (s.listeners) |first| {
            var it = first;
            while (it) |l| : (it = l.next) {
                const stream = l.stream orelse continue;
                if (!std.mem.eql(u8, stream.caller, options.caller)) continue;
                if (!options.names(stream.session, stream.name)) continue;
                l.ended = true;
                l.changed.signal(s.io);
            }
        }
    }

    /// Starts a brain for each lease that reached its deadline without a release, first those an
    /// earlier server left.
    fn watch(s: *Server, tasks: *std.Io.Group) std.Io.Cancelable!void {
        var left: std.ArrayList([]const u8) = .empty;
        defer left.deinit(s.gpa);
        if (s.brains()) left.appendSlice(s.gpa, s.options.namespaces) catch |err| s.report(err);
        var recall_at: u64 = 0;
        while (true) {
            if (left.items.len > 0 and boot(s.io) >= recall_at) {
                s.recallAll(tasks, &left);
                recall_at = boot(s.io) + retry_ms;
            }
            try s.io.sleep(.fromMilliseconds(expired_ms), .awake);
            while (s.expired()) |key| {
                defer s.gpa.free(key);
                const at = std.mem.indexOfScalar(u8, key, 0).?;
                s.wake(tasks, .{ .server = s, .namespace = key[0..at] }, key[at + 1 ..]);
            }
        }
    }

    /// Recalls each namespace, and keeps those whose store failed.
    fn recallAll(s: *Server, tasks: *std.Io.Group, left: *std.ArrayList([]const u8)) void {
        var kept: u32 = 0;
        for (left.items) |namespace| {
            s.recall(tasks, .{ .server = s, .namespace = namespace }) catch |err| {
                s.report(err);
                left.items[kept] = namespace;
                kept += 1;
            };
        }
        left.shrinkRetainingCapacity(kept);
    }

    /// Reads the last lease of each session in the index.
    fn recall(s: *Server, tasks: *std.Io.Group, space: Space) !void {
        var length: u32 = 0;
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            const page: Space.Range = .{ .from = length, .limit = 256 };
            const rows = try space.read("sessions", page, arena.allocator());
            for (rows) |row| {
                const Entry = struct { session: []const u8 };
                const entry = parse(Entry, arena.allocator(), row) orelse continue;
                if (try s.recallOne(space, entry.session)) s.wake(tasks, space, entry.session);
            }
            length += @intCast(rows.len);
            if (rows.len < 256) return;
        }
    }

    /// Keeps the deadline of a session's last lease. True when the session is not at rest: a brain
    /// takes the lease at once when its process on this machine is gone, and else at the deadline.
    fn recallOne(s: *Server, space: Space, id: []const u8) !bool {
        var log: inbox_log.Log = try .init(s.gpa, "server", inbox_limit);
        defer log.deinit();
        try space.readInbox(&log, id);
        // A released lease with nothing in the inbox is a session at rest.
        const until = if (log.lease) |last| last.until else 0;
        if (until == 0 and log.unclaimed() == 0) return false;
        const key = try space.key(s.gpa, id);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const known = s.leases.getOrPut(s.gpa, key) catch |err| {
            s.gpa.free(key);
            return err;
        };
        if (known.found_existing) s.gpa.free(key) else known.value_ptr.* = .{ .until = until };
        return true;
    }

    fn expired(s: *Server) ?Key {
        const now = wall(s.io);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var it = s.leases.iterator();
        while (it.next()) |entry| {
            const lease = entry.value_ptr;
            if (@max(lease.until +| expired_ms, lease.retry) > now) continue;
            const key = entry.key_ptr.*;
            s.leases.removeByPtr(entry.key_ptr);
            return key;
        }
        return null;
    }

    /// Reads the rows that landed in a session's inbox, and wakes the scope's listeners.
    fn landed(s: *Server, tasks: *std.Io.Group, space: Space, a: Landed) void {
        s.tell(space, a.scope);
        const kind = "inbox/";
        if (!std.mem.startsWith(u8, a.scope, kind) or !s.brains()) return;
        const id = a.scope[kind.len..];
        if (s.hear(space, id, a)) s.wake(tasks, space, id);
    }

    /// Keeps a session's lease as its rows land. True when a message stands after the last lease
    /// ended. Two appends may report their rows out of order, so positions decide, not arrival.
    fn hear(s: *Server, space: Space, id: []const u8, a: Landed) bool {
        var asked: ?u64 = null;
        var lease: ?Lease = null;
        for (a.rows, @as(u64, a.from) + 1..) |row, count| {
            if (std.mem.startsWith(u8, row, "{\"msg\":")) asked = count;
            if (!std.mem.startsWith(u8, row, "{\"lease\":")) continue;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            const read = parse(struct { until: u64 }, arena.allocator(), row) orelse continue;
            lease = .{ .until = read.until, .count = count };
        }
        if (asked == null and lease == null) return false;
        const key = space.key(s.gpa, id) catch return asked != null;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        // A lease that is forgotten for want of memory leaves its open turn to the devices' wakes.
        const entry = s.leases.getOrPut(s.gpa, key) catch {
            s.gpa.free(key);
            return asked != null;
        };
        if (entry.found_existing) s.gpa.free(key) else entry.value_ptr.* = .{};
        const known = entry.value_ptr;
        if (asked) |count| known.asked = @max(known.asked, count);
        if (lease) |new| if (new.count > known.count) {
            known.until = new.until;
            known.count = new.count;
        };
        if (known.until > wall(s.io)) return false;
        const waits = known.asked > known.count;
        // A lease that ended without a release leaves a turn open, which `watch` finds (F9).
        if (known.until != 0 and !waits) return false;
        const name = entry.key_ptr.*;
        s.leases.removeByPtr(entry.key_ptr);
        s.gpa.free(name);
        return waits;
    }

    const Landed = struct { scope: []const u8, from: u32, rows: []const []const u8 };

    fn tell(s: *Server, space: Space, scope: []const u8) void {
        // A listener that hears nothing for want of memory looks again within `poll_ms`.
        const place = space.key(s.gpa, scope) catch return;
        defer s.gpa.free(place);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var it = s.bucket(place).*;
        while (it) |l| : (it = l.next) {
            if (l.kind != .scope or !std.mem.eql(u8, l.place, place)) continue;
            l.news = true;
            l.changed.signal(s.io);
        }
    }

    /// Adds a session to its namespace's index, in one append with the others that wait.
    fn indexed(s: *Server, tasks: *std.Io.Group, space: Space, id: []const u8) Store.Error!void {
        var view: View = .{ .space = space, .tasks = tasks };
        var ticket: Index.Ticket = .{ .id = id };
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const index = try s.indexOf(space.namespace);
        index.users += 1;
        defer index.users -= 1;
        try index.waiting.append(s.gpa, &ticket);
        while (true) {
            if (ticket.result) |result| return result;
            if (index.busy) {
                index.settled.waitUncancelable(s.io, &s.mutex);
                continue;
            }
            index.busy = true;
            var batch = index.waiting;
            index.waiting = .empty;
            s.mutex.unlock(s.io);
            const result = s.indexAll(view.store(), &index.length, batch.items);
            s.mutex.lockUncancelable(s.io);
            for (batch.items) |waiter| waiter.result = result;
            batch.deinit(s.gpa);
            index.busy = false;
            index.settled.broadcast(s.io);
        }
    }

    fn indexAll(
        s: *Server,
        store: Store,
        length: *u32,
        batch: []const *Index.Ticket,
    ) Store.Error!void {
        assert(batch.len > 0);
        const ids = try s.gpa.alloc([]const u8, batch.len);
        defer s.gpa.free(ids);
        for (ids, batch) |*id, ticket| id.* = ticket.id;
        return follow.index(s.gpa, s.io, store, .{ .length = length, .ids = ids });
    }

    /// The index of a namespace. The caller holds `mutex`.
    fn indexOf(s: *Server, namespace: []const u8) error{OutOfMemory}!*Index {
        if (s.indexes.get(namespace)) |known| return known;
        if (s.indexes.count() >= max_indexes) s.dropIndex();
        const name = try s.gpa.dupe(u8, namespace);
        errdefer s.gpa.free(name);
        const index = try s.gpa.create(Index);
        errdefer s.gpa.destroy(index);
        index.* = .{};
        try s.indexes.put(s.gpa, name, index);
        return index;
    }

    /// Forgets one index that no session waits for.
    fn dropIndex(s: *Server) void {
        var it = s.indexes.iterator();
        while (it.next()) |entry| {
            const index = entry.value_ptr.*;
            if (index.users > 0) continue;
            const name = entry.key_ptr.*;
            index.waiting.deinit(s.gpa);
            s.gpa.destroy(index);
            s.indexes.removeByPtr(entry.key_ptr);
            return s.gpa.free(name);
        }
    }

    fn brains(s: *const Server) bool {
        return s.options.brain and s.client.options.providers.len > 0;
    }

    /// Runs session `id` unless some process holds its lease.
    fn wake(s: *Server, tasks: *std.Io.Group, space: Space, id: []const u8) void {
        if (!s.brains()) return;
        const key = space.key(s.gpa, id) catch |err| return s.report(err);
        const first = first: {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            if (s.stopping) break :first false;
            const known = s.running.getOrPut(s.gpa, key) catch |err| {
                s.report(err);
                break :first false;
            };
            known.value_ptr.* = known.found_existing;
            break :first !known.found_existing;
        };
        if (!first) return s.gpa.free(key);
        tasks.concurrent(s.io, runBrain, .{ s, tasks, key }) catch |err| {
            s.report(err);
            s.settled(key);
        };
    }

    /// Starts another brain for a session in `retry_ms`, or at the deadline of its lease.
    fn later(s: *Server, name: Key) error{OutOfMemory}!void {
        const key = try s.gpa.dupe(u8, name);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const known = s.leases.getOrPut(s.gpa, key) catch |err| {
            s.gpa.free(key);
            return err;
        };
        if (known.found_existing) s.gpa.free(key) else known.value_ptr.* = .{};
        known.value_ptr.retry = wall(s.io) +| retry_ms;
    }

    fn settled(s: *Server, key: Key) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        assert(s.running.remove(key));
        s.gpa.free(key);
    }

    /// Whether a brain was asked for while one ran. Forgets the session otherwise.
    fn again(s: *Server, key: Key) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const asked = s.running.getPtr(key).?;
        if (asked.* and !s.stopping) {
            asked.* = false;
            return true;
        }
        assert(s.running.remove(key));
        s.gpa.free(key);
        return false;
    }

    /// The task of one session's fallback brain, until nothing is left of the session.
    fn runBrain(s: *Server, tasks: *std.Io.Group, key: Key) std.Io.Cancelable!void {
        while (true) {
            // A brain may fail before it took the lease, so no deadline would start another.
            s.brain(tasks, key) catch |err| {
                s.report(err);
                s.later(key) catch |full| s.report(full);
            };
            if (!s.again(key)) return;
        }
    }

    fn brain(s: *Server, tasks: *std.Io.Group, key: Key) !void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const at = std.mem.indexOfScalar(u8, key, 0).?;
        const id = key[at + 1 ..];
        const space: Space = .{ .server = s, .namespace = key[0..at] };
        var view: View = .{ .space = space, .tasks = tasks };
        var client = try s.client.fork(view.store());
        defer client.deinit();
        var settings: Session.Options = if (s.options.session) |settings|
            settings.call(
                settings.ctx,
                .{ .namespace = space.namespace, .session_id = id },
                arena.allocator(),
            )
        else
            .{};
        settings.id = id;
        settings.inbox = true;
        const session = client.session(settings) catch |err| switch (err) {
            // Another process runs the session, until its lease ends. This server heard no row of
            // a holder that appends elsewhere, or that took the lease before this server started.
            error.LeaseHeld => {
                _ = try s.recallOne(space, id);
                return;
            },
            else => return err,
        };
        defer session.deinit();
        var publisher: live.Publisher = try .init(s.gpa, s.io);
        defer publisher.deinit();
        const topic = try arena.allocator().print("{s}\x00sessions/{s}/live", .{
            space.namespace, id,
        });
        // Only the session's inbox brings it work.
        var listener: Listener = .{
            .kind = .scope,
            .place = try arena.allocator().print("{s}\x00inbox/{s}", .{ space.namespace, id }),
        };
        s.listen(&listener);
        defer s.unlisten(&listener);
        var idle_at = boot(s.io);
        while (s.fresh(&listener)) {
            while (session.next() catch |err| return if (err == error.Closed) {} else err) |event| {
                idle_at = boot(s.io);
                if (try publisher.message(event)) |message| {
                    defer s.gpa.free(message);
                    try s.publish(topic, message);
                }
            }
            // A device often sends its next input once a turn ends.
            const idle = boot(s.io) - idle_at;
            if (idle >= linger_ms and try session.retire()) return;
            try s.wait(&listener, @min(poll_ms, linger_ms -| idle + 1));
        }
    }

    /// Sends `data` to the subscribers of `topic`, which starts with its namespace and a zero.
    fn publish(s: *Server, topic: []const u8, data: []const u8) error{OutOfMemory}!void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var it = s.bucket(topic).*;
        while (it) |l| : (it = l.next) {
            if (l.kind != .topic or !std.mem.eql(u8, l.place, topic)) continue;
            const copy = try s.gpa.dupe(u8, data);
            errdefer s.gpa.free(copy);
            try l.messages.append(s.gpa, copy);
            l.bytes += copy.len;
            while (l.messages.items.len > max_messages or
                (l.bytes > max_waiting_bytes and l.messages.items.len > 1))
            {
                const oldest = l.messages.orderedRemove(0);
                l.bytes -= oldest.len;
                s.gpa.free(oldest);
            }
            l.news = true;
            l.changed.signal(s.io);
        }
    }

    /// The task of one connection, which answers its requests in order.
    fn connection(
        s: *Server,
        tasks: *std.Io.Group,
        stream: std.Io.net.Stream,
    ) std.Io.Cancelable!void {
        defer s.leave();
        defer stream.close(s.io);
        const head = s.gpa.create([max_head_bytes]u8) catch return;
        defer s.gpa.destroy(head);
        var out: [4096]u8 = undefined;
        var reader = stream.reader(s.io, head);
        var writer = stream.writer(s.io, &out);
        var server: http.Server = .init(&reader.interface, &writer.interface);
        var open: Connection = .{ .stream = stream };
        s.track(&open);
        defer s.untrack(&open);
        while (true) {
            s.limit(&open, s.options.head_ms);
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            var request = server.receiveHead() catch return;
            s.limit(&open, @as(u64, s.options.head_ms) * body_share);
            var call: Call = .{
                .s = s,
                .tasks = tasks,
                .open = &open,
                .arena = arena.allocator(),
            };
            const keep = call.answer(&request) catch |err| {
                s.report(err);
                return;
            };
            if (!keep) return;
        }
    }
};

/// One namespace of the server's store.
const Space = struct {
    server: *Server,
    namespace: []const u8,

    fn key(space: Space, gpa: Allocator, id: []const u8) error{OutOfMemory}!Key {
        return std.mem.concat(gpa, u8, &.{ space.namespace, "\x00", id });
    }

    fn append(space: Space, tasks: *std.Io.Group, a: Append) Store.Error!void {
        const s = space.server;
        const place = try rules.place(s.gpa, space.namespace, a.scope);
        defer s.gpa.free(place);
        // The index comes first, so a crash between the two leaves a session that is listed.
        if (a.expected == 0 and std.mem.startsWith(u8, a.scope, "inbox/"))
            try s.indexed(tasks, space, a.scope["inbox/".len..]);
        {
            const store = s.client.options.store.?;
            if (!store.concurrent) s.store_mutex.lockUncancelable(s.io);
            defer if (!store.concurrent) s.store_mutex.unlock(s.io);
            if (a.fence) |fence| {
                const at = try rules.place(s.gpa, space.namespace, fence.scope);
                defer s.gpa.free(at);
                const placed: Store.Fence = .{ .scope = at, .owner = fence.owner };
                try store.append_fenced.?(store.ctx, place, a.expected, a.rows, placed);
            } else try store.append(store.ctx, place, a.expected, a.rows);
        }
        s.landed(tasks, space, .{ .scope = a.scope, .from = a.expected, .rows = a.rows });
    }

    const Append = struct {
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: ?Store.Fence = null,
    };

    const Range = struct { from: u32, limit: u32 };

    fn read(
        space: Space,
        scope: []const u8,
        range: Range,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const s = space.server;
        const place = try rules.place(s.gpa, space.namespace, scope);
        defer s.gpa.free(place);
        const store = s.client.options.store.?;
        if (!store.concurrent) s.store_mutex.lockUncancelable(s.io);
        defer if (!store.concurrent) s.store_mutex.unlock(s.io);
        return store.read(store.ctx, place, range.from, range.limit, arena);
    }

    /// Queues a command and returns its row's position, or null when the inbox is full. With
    /// `request_id`, a message of that request at `after` or later stands for this one.
    fn send(
        space: Space,
        tasks: *std.Io.Group,
        input: struct {
            session: []const u8,
            command: []const u8,
            request_id: ?[]const u8,
            after: u32,
        },
        arena: Allocator,
    ) !?u32 {
        const s = space.server;
        const scope = try arena.print("inbox/{s}", .{input.session});
        const row = try std.mem.concat(arena, u8, &.{ "{\"msg\":", input.command, "}" });
        while (true) {
            var log: inbox_log.Log = try .init(s.gpa, "server", inbox_limit);
            defer log.deinit();
            // The length comes first: an attempt that lands after the search for this request
            // makes the append conflict, and the next round finds it.
            try space.readInbox(&log, input.session);
            if (input.request_id) |id| if (try space.sentAt(scope, input.after, id)) |at| return at;
            if (log.unclaimed() >= inbox_limit) return null;
            const at = log.length;
            space.append(tasks, .{ .scope = scope, .expected = at, .rows = &.{row} }) catch |err|
                switch (err) {
                    // A brain or another device wrote to the inbox meanwhile.
                    error.Conflict => continue,
                    else => return err,
                };
            return at;
        }
    }

    /// Reads a session's inbox from its last base to its end.
    fn readInbox(space: Space, log: *inbox_log.Log, id: []const u8) !void {
        const gpa = space.server.gpa;
        const scope = try gpa.print("inbox/{s}", .{id});
        defer gpa.free(scope);
        var tasks: std.Io.Group = .init;
        var view: View = .{ .space = space, .tasks = &tasks };
        if (try inbox.seek(gpa, view.store(), scope, inbox_log.isBase)) |base| log.begin(base);
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const range: Range = .{ .from = log.length, .limit = 256 };
            const page = try space.read(scope, range, arena.allocator());
            for (page) |row| try log.ingest(row);
            if (page.len < 256) return;
        }
    }

    /// The position of the first message at `from` or later that sends request `id`.
    fn sentAt(space: Space, scope: []const u8, from: u32, id: []const u8) Store.Error!?u32 {
        var at = from;
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(space.server.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const rows = try space.read(scope, .{ .from = at, .limit = 256 }, a);
            for (rows, at..) |row, position| {
                if (!std.mem.startsWith(u8, row, "{\"msg\":")) continue;
                const Sent = struct { msg: Command };
                const command = (parse(Sent, a, row) orelse continue).msg;
                if (command.type != .send) continue;
                const named = command.request_id orelse continue;
                if (std.mem.eql(u8, named, id)) return @intCast(position);
            }
            if (rows.len < 256) return null;
            at += 256;
        }
    }

    /// Whether the first row of `owner/<agent>` names `session`.
    fn owns(space: Space, session: []const u8, scope: []const u8, arena: Allocator) !bool {
        const agent = scope[std.mem.indexOfScalar(u8, scope, '/').? + 1 ..];
        const owner = try arena.print("owner/{s}", .{agent});
        const rows = try space.read(owner, .{ .from = 0, .limit = 1 }, arena);
        return rows.len == 1 and std.mem.eql(u8, rows[0], try quoted(arena, session));
    }
};

/// A namespace's scopes as a store, for the fallback brain and the index.
const View = struct {
    space: Space,
    tasks: *std.Io.Group,

    fn store(view: *View) Store {
        return .{ .ctx = view, .append = append, .append_fenced = fenced, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const view: *View = @ptrCast(@alignCast(ctx.?));
        const input: Space.Append = .{ .scope = scope, .expected = expected, .rows = rows };
        return view.space.append(view.tasks, input);
    }

    fn fenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const view: *View = @ptrCast(@alignCast(ctx.?));
        return view.space.append(view.tasks, .{
            .scope = scope,
            .expected = expected,
            .rows = rows,
            .fence = fence,
        });
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const view: *View = @ptrCast(@alignCast(ctx.?));
        return view.space.read(scope, .{ .from = from, .limit = limit }, arena);
    }
};

/// One request.
const Call = struct {
    s: *Server,
    tasks: *std.Io.Group,
    open: *Connection,
    arena: Allocator,

    const Body = struct {
        touched: Touched,
        expected: u32 = 0,
        fence: ?Store.Fence = null,
        /// The command or the channel's message.
        text: []const u8 = "",
    };

    /// Answers a request. False when the connection ends.
    fn answer(c: *Call, request: *http.Server.Request) !bool {
        // The head lies in the buffer that the body reuses.
        const target = try c.arena.dupe(u8, request.head.target);
        var headers: std.ArrayList(http.Header) = .empty;
        var it = request.iterateHeaders();
        while (it.next()) |h| try headers.append(c.arena, .{
            .name = try std.ascii.allocLowerString(c.arena, h.name),
            .value = try c.arena.dupe(u8, h.value),
        });
        const base = std.mem.trimEnd(u8, c.s.options.path, "/");
        const mark = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        if (!std.mem.startsWith(u8, target[0..mark], base)) return refuse(request, "not-found");
        const route = try rules.route(c.arena, .{
            .method = @tagName(request.head.method),
            .path = target[base.len..mark],
            .query = if (mark < target.len) target[mark + 1 ..] else "",
        });
        switch (route.action) {
            .not_found, .socket => return refuse(request, "not-found"),
            .invalid => return refuse(request, "invalid-request"),
            else => {},
        }
        const body = switch (try c.read(request, route)) {
            .body => |body| body,
            .refused => |word| return refuse(request, word),
        };
        const closes = c.s.closed();
        const authorize = c.s.options.authorize;
        const grant = authorize.call(authorize.ctx, headers.items, body.touched, c.arena);
        switch (grant) {
            .unauthorized => return refuse(request, "unauthorized"),
            .forbidden => return refuse(request, "forbidden"),
            .allowed => |allowed| return c.serve(request, .{
                .body = body,
                .caller = allowed.caller,
                .closes = closes,
                .headers = headers.items,
                .route = route,
                .space = .{ .server = c.s, .namespace = allowed.namespace },
            }),
        }
    }

    /// Reads what a request touches, or the word that refuses its body.
    fn read(c: *Call, request: *http.Server.Request, route: rules.Route) !union(enum) {
        body: Body,
        refused: []const u8,
    } {
        var touched: Touched = .{
            .action = route.action,
            .session = route.session,
            .name = route.name,
        };
        if (route.action == .publish or route.action == .subscribe) if (route.session.len > 0) {
            touched.name = try c.arena.print("sessions/{s}/{s}", .{ route.session, route.name });
        };
        const most: u32 = switch (route.action) {
            .read, .follow, .subscribe, .wake => return .{ .body = .{ .touched = touched } },
            .publish => rules.max_message_bytes,
            else => rules.max_append_bytes,
        };
        if ((request.head.content_length orelse 0) > most) return .{ .refused = "too-large" };
        const buffer = try c.arena.alloc(u8, 4096);
        const reader = try request.readerExpectContinue(buffer);
        const text = reader.allocRemaining(c.arena, .limited(most)) catch |err| switch (err) {
            error.StreamTooLong => return .{ .refused = "too-large" },
            else => |e| return e,
        };
        // A device that went in the middle of its body sent no message.
        if (request.server.reader.state != .ready) return error.ReadFailed;
        if (route.action == .publish)
            return .{ .body = .{ .touched = touched, .text = text } };
        if (route.action == .send) {
            touched.command = parse(Command, c.arena, text) orelse
                return .{ .refused = "invalid-request" };
            // The row is one line of JSON, whatever the body's layout.
            const value = parse(std.json.Value, c.arena, text).?;
            const line = try std.json.Stringify.valueAlloc(c.arena, value, .{});
            return .{ .body = .{ .touched = touched, .text = line } };
        }
        assert(route.action == .append);
        const Append = struct {
            scope: []const u8,
            expected: u32,
            rows: []const []const u8,
            fence: ?Store.Fence = null,
        };
        const sent = parse(Append, c.arena, text) orelse return .{ .refused = "invalid-request" };
        if (sent.rows.len == 0) return .{ .refused = "invalid-request" };
        touched.name = sent.scope;
        touched.rows = sent.rows;
        return .{ .body = .{
            .touched = touched,
            .expected = sent.expected,
            .fence = sent.fence,
        } };
    }

    const Admitted = struct {
        body: Body,
        caller: []const u8,
        /// `Server.closes` before `authorize` ran.
        closes: u64,
        headers: []const http.Header,
        route: rules.Route,
        space: Space,
    };

    fn serve(c: *Call, request: *http.Server.Request, a: Admitted) !bool {
        return c.dispatch(request, a) catch |err| {
            // A store that is away answers the device, which tries again.
            if (err != error.Unavailable) return err;
            c.s.report(error.Unavailable);
            return refuse(request, "unavailable");
        };
    }

    fn dispatch(c: *Call, request: *http.Server.Request, a: Admitted) !bool {
        const touched = a.body.touched;
        switch (touched.action) {
            .append => return c.append(request, a),
            .send => {
                const command = touched.command.?;
                const at = try a.space.send(c.tasks, .{
                    .session = touched.session,
                    .command = a.body.text,
                    .request_id = if (command.type == .send) command.request_id else null,
                    .after = a.route.from,
                }, c.arena) orelse return refuse(request, "inbox-full");
                return respond(request, .ok, try c.arena.print("{{\"seq\":{d}}}", .{at + 1}));
            },
            .read => {
                if (!try c.mayRead(a)) return refuse(request, "forbidden");
                const range: Space.Range = .{ .from = a.route.from, .limit = a.route.limit };
                const all = try a.space.read(touched.name, range, c.arena);
                const rows = cut(all);
                const page = .{
                    .more = rows.len < all.len or all.len == a.route.limit,
                    .rows = rows,
                };
                return respond(request, .ok, try std.json.Stringify.valueAlloc(c.arena, page, .{}));
            },
            .wake => c.s.wake(c.tasks, a.space, touched.session),
            .publish => {
                const topic = try a.space.key(c.arena, touched.name);
                try c.s.publish(topic, a.body.text);
            },
            .follow, .subscribe => {
                if (touched.action == .follow and !try c.mayRead(a))
                    return refuse(request, "forbidden");
                return c.stream(request, a);
            },
            .not_found, .invalid, .socket => unreachable,
        }
        return respond(request, .no_content, "");
    }

    fn mayRead(c: *Call, a: Admitted) !bool {
        const touched = a.body.touched;
        return switch (rules.mayRead(touched.session, touched.name)) {
            .allowed => true,
            .owned => a.space.owns(touched.session, touched.name, c.arena),
            .forbidden, .claims => false,
        };
    }

    fn append(c: *Call, request: *http.Server.Request, a: Admitted) !bool {
        const touched = a.body.touched;
        const fence = if (a.body.fence) |fence| fence.scope else "";
        const allowed = switch (rules.mayAppend(touched.session, touched.name, fence)) {
            .allowed => true,
            .forbidden => false,
            .owned => try a.space.owns(touched.session, touched.name, c.arena),
            // The first row of `owner/<agent>` names the session that wrote it.
            .claims => a.body.expected == 0 and touched.rows.len == 1 and
                std.mem.eql(u8, touched.rows[0], try quoted(c.arena, touched.session)),
        };
        if (!allowed) return refuse(request, "forbidden");
        a.space.append(c.tasks, .{
            .scope = touched.name,
            .expected = a.body.expected,
            .rows = touched.rows,
            .fence = a.body.fence,
        }) catch |err| {
            if (err != error.Conflict) return err;
            const fenced = a.body.fence != null and try c.ends(a);
            return refuse(request, if (fenced) "fenced" else "conflict");
        };
        return respond(request, .no_content, "");
    }

    /// Whether the scope holds `expected` rows, so the fence and not the position refused.
    fn ends(c: *Call, a: Admitted) !bool {
        const name = a.body.touched.name;
        const at = a.body.expected;
        if (at > 0) {
            const last = try a.space.read(name, .{ .from = at - 1, .limit = 1 }, c.arena);
            if (last.len == 0) return false;
        }
        return (try a.space.read(name, .{ .from = at, .limit = 1 }, c.arena)).len == 0;
    }

    /// Whether `authorize` still admits a stream that opened while the app closed one.
    fn admits(c: *Call, a: Admitted) bool {
        if (c.s.closed() == a.closes) return true;
        const authorize = c.s.options.authorize;
        return switch (authorize.call(authorize.ctx, a.headers, a.body.touched, c.arena)) {
            .unauthorized, .forbidden => false,
            .allowed => |allowed| std.mem.eql(u8, allowed.caller, a.caller) and
                std.mem.eql(u8, allowed.namespace, a.space.namespace),
        };
    }

    /// Answers with server-sent events until the stream ends or its reader goes.
    fn stream(c: *Call, request: *http.Server.Request, a: Admitted) !bool {
        const s = c.s;
        const touched = a.body.touched;
        const topic = touched.action == .subscribe;
        var entry: Listener = .{
            .kind = if (topic) .topic else .scope,
            .place = try a.space.key(c.arena, touched.name),
            .stream = .{
                .caller = a.caller,
                .session = touched.session,
                .name = touched.name,
            },
        };
        // A topic starts at the messages after this moment.
        s.listen(&entry);
        defer s.unlisten(&entry);
        // From here on `close` finds the stream.
        if (!c.admits(a)) return refuse(request, "forbidden");
        var next: u32 = a.route.from;
        var buffer: [4096]u8 = undefined;
        // A stream ends its connection, and `respond` says why the body it left unread matters.
        var out = try request.respondStreaming(&buffer, .{ .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        } });
        // The reader learns that the stream is open before the first event.
        try ping(&out);
        var pinged_at = boot(s.io);
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            // The stream looks again within `poll_ms`, so only a reader that stopped takes longer.
            s.limit(c.open, poll_ms + ping_ms + @as(u64, s.options.head_ms) * body_share);
            const event = if (topic)
                try c.message(&entry, arena.allocator())
            else
                try c.batch(&entry, a.space, &next, arena.allocator());
            switch (event) {
                .ended => break,
                .data => |data| {
                    try out.writer.print("data: {s}\n\n", .{data});
                    try push(&out);
                },
                .none => {
                    if (boot(s.io) - pinged_at < ping_ms) continue;
                    try ping(&out);
                },
            }
            pinged_at = boot(s.io);
        }
        try out.end();
        return false;
    }

    const Next = union(enum) { none, ended, data: []const u8 };

    /// The rows of a scope from `next` on, or none after a wait.
    fn batch(c: *Call, entry: *Listener, space: Space, next: *u32, arena: Allocator) !Next {
        for (0..2) |round| {
            if (!c.s.fresh(entry)) return .ended;
            const from = next.*;
            const all = try space.read(entry.stream.?.name, .{ .from = from, .limit = 256 }, arena);
            const rows = cut(all);
            // A row may have landed after the app closed the caller.
            if (c.s.over(entry)) return .ended;
            if (rows.len > 0) {
                next.* += @intCast(rows.len);
                const data = .{ .from = from, .rows = rows };
                return .{ .data = try std.json.Stringify.valueAlloc(arena, data, .{}) };
            }
            // Another process may write the store too, so news is not the only reason to look.
            if (round == 0) try c.s.wait(entry, poll_ms);
        }
        return .none;
    }

    /// The next message of a topic, or none after a wait.
    fn message(c: *Call, entry: *Listener, arena: Allocator) !Next {
        const s = c.s;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (0..2) |round| {
            entry.news = false;
            if (entry.ended or s.stopping) return .ended;
            if (entry.messages.items.len > 0) {
                const data = entry.messages.orderedRemove(0);
                defer s.gpa.free(data);
                entry.bytes -= data.len;
                return .{ .data = try quoted(arena, data) };
            }
            if (round == 0) try s.waitLocked(entry, poll_ms);
        }
        return .none;
    }

    fn ping(out: *http.BodyWriter) !void {
        try out.writer.writeAll(": ping\n\n");
        try push(out);
    }

    /// Sends what was written as one chunk, now.
    fn push(out: *http.BodyWriter) !void {
        try out.writer.flush();
        try out.flush();
    }
};

/// The first rows that fit one answer, at least one.
fn cut(rows: []const []const u8) []const []const u8 {
    var bytes: u64 = 0;
    for (rows, 0..) |row, i| {
        bytes += row.len;
        if (bytes > batch_bytes) return rows[0..@max(1, i)];
    }
    return rows;
}

/// Answers a request. False when the connection ends, since a body that nobody read would read as
/// the next request. `std.http` would wait for the body, and stop the process if it never came.
fn respond(request: *http.Server.Request, status: http.Status, body: []const u8) !bool {
    const read = switch (request.server.reader.state) {
        .ready => true,
        .received_head => request.head.transfer_encoding == .none and
            (request.head.content_length orelse 0) == 0,
        else => false,
    };
    try request.respond(body, .{
        .status = status,
        .keep_alive = read,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
    });
    return read and request.head.keep_alive;
}

/// Answers a refusal with its word.
fn refuse(request: *http.Server.Request, word: []const u8) !bool {
    const Word = enum {
        @"not-found",
        @"invalid-request",
        unauthorized,
        forbidden,
        @"too-large",
        conflict,
        fenced,
        @"inbox-full",
        unavailable,
    };
    const status: http.Status = switch (std.meta.stringToEnum(Word, word).?) {
        .@"not-found" => .not_found,
        .@"invalid-request" => .bad_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .@"too-large" => .payload_too_large,
        .conflict, .fenced, .@"inbox-full" => .conflict,
        .unavailable => .service_unavailable,
    };
    var buffer: [64]u8 = undefined;
    const body = std.fmt.bufPrint(&buffer, "{{\"code\":\"{s}\"}}", .{word}) catch unreachable;
    return respond(request, status, body);
}

fn quoted(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, text, .{});
}

/// Reads JSON from outside the process. Null when it does not fit `T`.
fn parse(comptime T: type, arena: Allocator, text: []const u8) ?T {
    const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(T, arena, text, lax) catch null;
}

fn timeout(io: std.Io, ms: u64) std.Io.Timeout {
    return .{ .deadline = .fromNow(io, .{
        .raw = .fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    }) };
}

fn wall(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
}

fn boot(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.boot.now(io).toMilliseconds()));
}
