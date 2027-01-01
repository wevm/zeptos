//! A session shared through a remote store, on one device (`specs/009-follow`, F1 to F10). A
//! `Follower` keeps the device's own copy of the session's log and its pending list, sends the
//! pending inputs, and opens the session's brain when the device may be it and no other process is.
//! Every decision is `src/remote/device.blood`'s, which the TypeScript package runs through
//! `zeptos-remote.wasm`.
//!
//! Each process of a device has a `Follower` on the device's store. One of them holds the
//! device's own lease, `inbox/pending/<id>`, and syncs. The others only read the copy and the
//! list, and add inputs. Rows that end an input and rows of the copy land only under that lease,
//! so a process that stalled past it cannot end an input that its successor sent again.
//!
//! Differences from `bindings/ts/src/internal/Follow.ts`: `step` makes one pass and returns, since
//! Zig has no event loop, so a host calls it from one thread, when rows arrived or a tick passed.
//! `deliver` and `stand` are the calls that other threads may make.
const std = @import("std");
const inbox_log = @import("inbox");
const remote = @import("remote");
const files = @import("files.zig");
const inbox = @import("inbox.zig");
const Store = @import("store.zig").Store;

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Device = remote.Device;

/// Rows read at a time.
const page = 256;
/// The most steps of one pass, so a pass always returns to its host.
const max_steps = 256;

/// The remote scopes a host may stream rows of.
pub const Source = enum { log, inbox };

/// What the device shows. Rows come once, in order.
pub const View = struct {
    ctx: ?*anyopaque = null,
    /// Rows of the log's copy, from position `from`.
    log: *const fn (ctx: ?*anyopaque, rows: []const []const u8, from: u32) void,
    /// The row at `position` of the pending list. An `add` row's input has the id `position + 1`.
    pending: *const fn (ctx: ?*anyopaque, row: []const u8, position: u32) void,
};

/// How the brain answered an input.
pub const Admission = union(enum) {
    /// The journal holds the request.
    admitted,
    /// Refused for good, with a word such as `queue-full`.
    refused: []const u8,
    /// No answer yet. The follower asks again with the same command.
    waiting,
};

/// The session's brain on this device: a session on the remote store, which holds its lease.
pub const Brain = struct {
    ctx: ?*anyopaque = null,
    /// Opens it. False when another process holds the lease or the store did not answer.
    open: *const fn (ctx: ?*anyopaque) bool,
    /// Admits an engine `send` command into the journal, once for each request id. Waits when the
    /// brain claimed a message past the first `after` rows of the inbox, which this device had not
    /// read, since that message may carry the same input (F7).
    admit: *const fn (ctx: ?*anyopaque, command: []const u8, after: u32) Admission,
    running: *const fn (ctx: ?*anyopaque) bool,
    /// Stops it and waits until it stopped.
    close: *const fn (ctx: ?*anyopaque) void,
};

pub const Options = struct {
    /// The session.
    id: []const u8,
    /// The device's own store, with `append_fenced`.
    local: Store,
    /// The store that every device shares.
    remote: Store,
    view: View,
    /// Null on a device that only follows.
    brain: ?Brain = null,
    /// The most inputs that wait, `limits.pending`.
    pending_limit: u32 = 64,
    /// The most messages that wait unclaimed in the inbox.
    inbox_limit: u32 = 64,
    /// How long the device's own lease outlives a process that stopped without a release.
    lease_ms: u32 = 10_000,
    /// How often a scope that no stream covers is read, in ms.
    poll_ms: u32 = 1000,
    /// The fewest milliseconds between two wakes of the server's brain.
    wake_ms: u32 = 5000,
};

pub const Error = error{
    OutOfMemory,
    /// The device's own store cannot be read or written.
    StoreUnavailable,
};

/// Rows that a stream or a brain on this device read, in this follower's memory.
const Mail = struct { source: Source, from: u32, rows: [][]u8 };

pub const Follower = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    device: Device,
    /// Names this process to the core.
    me: [32]u8,
    log_scope: []const u8,
    pending_scope: []const u8,
    inbox_scope: []const u8,
    /// The device's lease, while this process syncs.
    owner: ?inbox.Owner = null,
    /// The rows of the device's store that the view saw.
    seen_log: u32 = 0,
    seen_pending: ?u32 = null,
    /// When this process next tries to take the device's lease, or to open the brain, in ms of
    /// `Clock.boot`.
    take_at: u64 = 0,
    lead_at: u64 = 0,
    wake_at: u64 = 0,
    /// When each scope is read next.
    read_at: [2]u64 = @splat(0),
    /// The last read of a scope reached its end, and nothing was missed since.
    current: [2]bool = @splat(false),
    leading: bool = false,
    /// The file on its way to the server, with the rows that arrived.
    upload: ?struct { id: remote.Id, sha256: [64]u8, at: u32 } = null,
    /// The last pass stopped after one row of a file, so the next one follows at once.
    busy: bool = false,
    mutex: std.Io.Mutex = .init,
    mail: std.ArrayList(Mail) = .empty,
    /// A stream covers the scope, so nothing polls it. Under `mutex`, with `cut`.
    standing: [2]bool = @splat(false),
    /// A stream ended, or lost rows, so the scope is read again.
    cut: [2]bool = @splat(false),

    /// Reads what the device holds and reports it. `options.id` must outlive the follower.
    pub fn init(gpa: Allocator, io: std.Io, options: Options) Error!Follower {
        assert(options.id.len > 0);
        assert(options.pending_limit > 0);
        assert(options.local.append_fenced != null);
        var me: [32]u8 = undefined;
        randomHex(io, &me);
        const device = try open(gpa, &me, options);
        var f: Follower = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .device = device,
            .me = me,
            .log_scope = &.{},
            .pending_scope = &.{},
            .inbox_scope = &.{},
        };
        errdefer f.deinit();
        f.log_scope = try gpa.print("log/{s}", .{options.id});
        f.pending_scope = try gpa.print("pending/{s}", .{options.id});
        f.inbox_scope = try gpa.print("inbox/{s}", .{options.id});
        try f.beginPending();
        f.seen_pending = f.device.length;
        try f.readLocal();
        return f;
    }

    /// Ends the follower. The brain closes, and the device's lease passes on at once.
    pub fn deinit(f: *Follower) void {
        if (f.leading) f.options.brain.?.close(f.options.brain.?.ctx);
        if (f.owner) |*owner| {
            owner.release(f.io, .{});
            owner.deinit(f.gpa);
        }
        for (f.mail.items) |mail| f.free(mail);
        f.mail.deinit(f.gpa);
        f.device.deinit();
        f.gpa.free(f.log_scope);
        f.gpa.free(f.pending_scope);
        f.gpa.free(f.inbox_scope);
    }

    fn open(gpa: Allocator, me: []const u8, options: Options) error{OutOfMemory}!Device {
        return .init(gpa, me, .{ .pending = options.pending_limit, .inbox = options.inbox_limit });
    }

    fn free(f: *Follower, mail: Mail) void {
        for (mail.rows) |row| f.gpa.free(row);
        f.gpa.free(mail.rows);
    }

    /// Rows of `source` from position `from`, which a stream read or the brain on this device
    /// wrote. Rows that are out of order, repeated, or missing are fine. From any thread.
    pub fn deliver(
        f: *Follower,
        source: Source,
        batch: struct { from: u32, rows: []const []const u8 },
    ) error{OutOfMemory}!void {
        const rows = try f.gpa.alloc([]u8, batch.rows.len);
        var copied: usize = 0;
        errdefer {
            for (rows[0..copied]) |row| f.gpa.free(row);
            f.gpa.free(rows);
        }
        for (batch.rows, rows) |row, *copy| {
            copy.* = try f.gpa.dupe(u8, row);
            copied += 1;
        }
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        try f.mail.append(f.gpa, .{ .source = source, .from = batch.from, .rows = rows });
    }

    /// Whether a stream delivers every new row of `source`. One that ends may have missed rows, so
    /// the scope is read again. From any thread.
    pub fn stand(f: *Follower, source: Source, standing: bool) void {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const i = @backingInt(source);
        f.standing[i] = standing;
        // The stream starts at a row it chose, so the rows before it are read once more.
        f.cut[i] = true;
    }

    /// Whether this process holds the device's lease and read the inbox and the log to their ends.
    pub fn online(f: *const Follower) bool {
        return f.owner != null and f.current[0] and f.current[1];
    }

    /// Keeps an engine `send` command until the session's journal holds it, also across restarts
    /// and outages. False when the pending list is full (F8).
    pub fn keep(f: *Follower, command: []const u8) (Error || error{TooLarge})!bool {
        assert(command.len > 0);
        while (true) {
            const row = switch (try f.device.add(command, f.online())) {
                .row => |row| row,
                .full => return false,
                // Another process of the device kept the request first.
                .kept => return true,
            };
            defer f.gpa.free(row);
            const local = f.options.local;
            const at = f.device.length;
            local.append(local.ctx, f.pending_scope, at, &.{row}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unavailable => return error.StoreUnavailable,
                // Another process of the device appended first.
                error.Conflict => {
                    try f.readPending();
                    continue;
                },
            };
            try f.ingestPending(row);
            return true;
        }
    }

    /// Takes back the input of `request`. False once an attempt to send it began, since it may run.
    pub fn withdraw(f: *Follower, request: []const u8) Error!bool {
        while (true) {
            const plan = try f.device.withdraw(request);
            defer f.gpa.free(plan.text);
            if (plan.kind == .none) return false;
            assert(plan.kind == .refuse);
            const local = f.options.local;
            const at = f.device.length;
            local.append(local.ctx, f.pending_scope, at, &.{plan.text}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unavailable => return error.StoreUnavailable,
                // The row of another process came first, such as the mark of an attempt.
                error.Conflict => {
                    try f.readPending();
                    continue;
                },
            };
            try f.ingestPending(plan.text);
            return true;
        }
    }

    /// Reports what other processes and other followers of the device wrote. For a follower that
    /// never syncs, in place of `step`.
    pub fn poll(f: *Follower) Error!void {
        assert(f.owner == null);
        try f.readLocal();
    }

    /// One pass: takes the device's lease when it is free, joins new rows, opens the brain, and
    /// carries out what the core plans. A remote store that does not answer leaves its work to a
    /// later pass.
    pub fn step(f: *Follower) Error!void {
        f.busy = false;
        if (f.owner == null) try f.take();
        try f.readLocal();
        if (f.owner == null) return f.dropMail();
        f.owner.?.hold(f.io) catch |err| return f.lose(err);
        try f.pull();
        if (f.owner == null) return;
        try f.lead();
        try f.act();
    }

    /// Takes the device's lease, and starts the core again from what the store holds.
    fn take(f: *Follower) Error!void {
        const now = boot(f.io);
        if (now < f.take_at) return;
        f.take_at = now + 1000;
        const id = try f.gpa.print("pending/{s}", .{f.options.id});
        defer f.gpa.free(id);
        var machine: [192]u8 = undefined;
        const me = inbox.identity(f.io, &machine);
        const lease: inbox.Owner.AcquireOptions = .{
            .lease_ms = f.options.lease_ms,
            .host = me.host,
            .pid = me.pid,
        };
        var owner = inbox.Owner.acquire(f.gpa, f.io, f.options.local, id, lease) catch |err|
            switch (err) {
                error.LeaseHeld => return,
                else => |e| return e,
            };
        errdefer {
            owner.release(f.io, .{});
            owner.deinit(f.gpa);
        }
        const device = try open(f.gpa, &f.me, f.options);
        f.device.deinit();
        f.device = device;
        try f.beginPending();
        try f.readPending();
        f.device.start();
        try f.restoreCopy();
        f.owner = owner;
        f.current = @splat(false);
        f.read_at = @splat(0);
        f.lead_at = 0;
        assert(f.device.started);
    }

    /// Reports the inputs that the copy names already.
    fn restoreCopy(f: *Follower) Error!void {
        var length: u32 = 0;
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena.deinit();
            const rows = try f.readStore(f.log_scope, length, page, arena.allocator());
            // The drop that this may plan comes again from `act`, once the journal is known.
            for (rows) |row| f.gpa.free((try f.device.show(row)).text);
            length += @intCast(rows.len);
            if (rows.len < page) break;
        }
        f.device.copied(length);
    }

    /// The device's lease passed on, so another process of the device syncs from here.
    fn lose(f: *Follower, err: inbox.OwnerError) Error!void {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StoreUnavailable => return error.StoreUnavailable,
            error.LeaseLost => {},
        }
        if (f.leading) f.options.brain.?.close(f.options.brain.?.ctx);
        f.leading = false;
        f.owner.?.deinit(f.gpa);
        f.owner = null;
    }

    /// Reports the rows that other processes of the device wrote.
    fn readLocal(f: *Follower) Error!void {
        try f.readPending();
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena.deinit();
            const rows = try f.readStore(f.log_scope, f.seen_log, page, arena.allocator());
            f.showLog(rows);
            if (rows.len < page) return;
        }
    }

    fn showLog(f: *Follower, rows: []const []const u8) void {
        if (rows.len == 0) return;
        f.options.view.log(f.options.view.ctx, rows, f.seen_log);
        f.seen_log += @intCast(rows.len);
    }

    /// Starts the pending list at the last row that nothing waits before.
    fn beginPending(f: *Follower) Error!void {
        const local = f.options.local;
        const base = try inbox.seek(f.gpa, local, f.pending_scope, remote.isPendingBase);
        // Every row reaches the view once, so the list may start before its last base.
        if (base) |position| f.device.begin(@min(position, f.seen_pending orelse position));
    }

    fn readPending(f: *Follower) Error!void {
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena.deinit();
            const rows = try f.readStore(f.pending_scope, f.device.length, page, arena.allocator());
            for (rows) |row| try f.ingestPending(row);
            if (rows.len < page) return;
        }
    }

    fn ingestPending(f: *Follower, row: []const u8) error{OutOfMemory}!void {
        const position = f.device.length;
        try f.device.pending(row);
        assert(f.device.length == position + 1);
        if (position < f.seen_pending.?) return;
        assert(position == f.seen_pending.?);
        f.seen_pending = position + 1;
        f.options.view.pending(f.options.view.ctx, row, position);
    }

    fn readStore(
        f: *Follower,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Error![]const []const u8 {
        const local = f.options.local;
        return local.read(local.ctx, scope, from, limit, arena) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
    }

    /// Appends rows to the device's store under its lease. False when another writer was first.
    fn write(f: *Follower, scope: []const u8, at: u32, rows: []const []const u8) Error!bool {
        const local = f.options.local;
        const owner = &f.owner.?;
        const fence: Store.Fence = .{ .scope = owner.scope, .owner = owner.log.me };
        local.append_fenced.?(local.ctx, scope, at, rows, fence) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return error.StoreUnavailable,
            error.Conflict => return false,
        };
        return true;
    }

    fn dropMail(f: *Follower) void {
        while (f.nextMail()) |mail| f.free(mail);
    }

    fn nextMail(f: *Follower) ?Mail {
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        return if (f.mail.items.len == 0) null else f.mail.orderedRemove(0);
    }

    /// Joins delivered rows, then reads each scope that is due.
    fn pull(f: *Follower) Error!void {
        while (f.nextMail()) |mail| {
            defer f.free(mail);
            const rows: []const []const u8 = mail.rows;
            const joined = switch (mail.source) {
                .log => try f.join(rows, mail.from),
                .inbox => try f.hear(rows, mail.from),
            };
            if (f.owner == null) return;
            if (joined) continue;
            f.read_at[@backingInt(mail.source)] = 0;
            f.current[@backingInt(mail.source)] = false;
        }
        for ([_]Source{ .inbox, .log }) |source| {
            if (!f.due(source)) continue;
            const i = @backingInt(source);
            f.current[i] = try f.readRemote(source);
            if (f.owner == null) return;
            f.read_at[i] = boot(f.io) + f.options.poll_ms;
        }
    }

    fn due(f: *Follower, source: Source) bool {
        const i = @backingInt(source);
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        if (f.cut[i]) f.read_at[i] = 0;
        f.cut[i] = false;
        if (f.read_at[i] == 0) return true;
        // An outage is a scope that is not current, which a stream does not repair.
        if (f.standing[i] and f.current[i]) return false;
        return boot(f.io) >= f.read_at[i];
    }

    /// Reads a remote scope to its end. False when the store did not answer.
    fn readRemote(f: *Follower, source: Source) Error!bool {
        if (source == .inbox and f.device.log.length == 0) {
            const base = inbox.seek(
                f.gpa,
                f.options.remote,
                f.inbox_scope,
                inbox_log.isBase,
            ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
            if (base) |position| f.device.log.begin(position);
        }
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena.deinit();
            const shared = f.options.remote;
            const scope = if (source == .log) f.log_scope else f.inbox_scope;
            const from = if (source == .log) f.device.state.copied else f.device.log.length;
            const rows = shared.read(shared.ctx, scope, from, page, arena.allocator()) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else false;
            _ = if (source == .log) try f.join(rows, from) else try f.hear(rows, from);
            if (f.owner == null) return false;
            if (rows.len < page) return true;
        }
    }

    /// Reads inbox rows. False when rows before them are missing.
    fn hear(f: *Follower, rows: []const []const u8, from: u32) Error!bool {
        const length = f.device.log.length;
        // A row past a base that nothing read yet.
        if (from > length) return false;
        if (length - from >= rows.len) return true;
        for (rows[length - from ..]) |row| try f.device.ingest(row);
        assert(f.device.log.length == from + rows.len);
        return true;
    }

    /// Joins log rows to the copy (F6). False when rows before them are missing.
    fn join(f: *Follower, rows: []const []const u8, from: u32) Error!bool {
        const plan = f.device.rows(from, @intCast(rows.len));
        if (plan.kind == .read) return false;
        if (plan.kind != .copy) return true;
        const fresh = rows[plan.value..];
        const at = f.device.state.copied;
        if (!try f.write(f.log_scope, at, fresh)) {
            try f.lose(error.LeaseLost);
            return false;
        }
        f.device.copied(at + @as(u32, @intCast(fresh.len)));
        if (f.seen_log == at) f.showLog(fresh);
        for (fresh) |row| {
            try f.settle(try f.device.show(row));
            if (f.owner == null) return false;
        }
        return true;
    }

    /// Appends the row that marks or ends an input, and frees it.
    fn settle(f: *Follower, first: remote.Plan) Error!void {
        var plan = first;
        defer f.gpa.free(plan.text);
        while (plan.kind == .drop or plan.kind == .refuse or plan.kind == .mark) {
            const at = f.device.length;
            if (try f.write(f.pending_scope, at, &.{plan.text})) return f.ingestPending(plan.text);
            // Another process of the device kept or took back an input, or took the lease.
            try f.readPending();
            if (f.device.length == at) return f.lose(error.LeaseLost);
            const next = try f.device.again(plan.text);
            f.gpa.free(plan.text);
            plan = next;
        }
    }

    /// Opens the brain on this device while no process holds the session's lease.
    fn lead(f: *Follower) Error!void {
        const brain = f.options.brain orelse return;
        if (f.leading) {
            if (brain.running(brain.ctx)) return;
            f.leading = false;
            f.device.hold(false);
            f.lead_at = boot(f.io) + f.jitter(1000);
            return;
        }
        if (!f.current[@backingInt(Source.inbox)] or boot(f.io) < f.lead_at) return;
        if (f.device.log.holder(wall(f.io)) != .free) return;
        f.lead_at = boot(f.io) + f.jitter(1000);
        if (!brain.open(brain.ctx)) return;
        f.leading = true;
        f.device.hold(true);
    }

    /// Carries out the core's next steps, once the inbox was read to its end.
    fn act(f: *Follower) Error!void {
        for (0..max_steps) |_| {
            if (f.owner == null or !f.current[@backingInt(Source.inbox)]) return;
            const plan = try f.device.next(wall(f.io), f.current[@backingInt(Source.log)]);
            switch (plan.kind) {
                .none, .copy, .read => return,
                .wake => return f.wake(),
                .drop, .refuse, .mark => try f.settle(plan),
                .admit => if (!try f.admit(plan)) return,
                .send => if (!try f.send(plan)) return,
                .upload => if (!try f.copyFile(plan)) return,
            }
        }
    }

    fn wake(f: *Follower) void {
        const now = boot(f.io);
        const shared = f.options.remote;
        if (now < f.wake_at) return;
        f.wake_at = now + f.options.wake_ms;
        if (shared.wake) |call| call(shared.ctx, f.options.id);
    }

    /// Whether this process still holds the device's lease, before an attempt that may run an
    /// input. A successor may have reported an input as refused already (F7). One that takes the
    /// lease after this sends its message past every inbox row this process read, so the append
    /// here conflicts, or the server or this device's brain finds that message.
    fn confirm(f: *Follower) Error!bool {
        f.owner.?.confirm(f.io) catch |err| {
            try f.lose(err);
            return false;
        };
        return true;
    }

    /// Admits an input on the brain of this device. False when it goes again in a later pass.
    fn admit(f: *Follower, plan: remote.Plan) Error!bool {
        defer f.gpa.free(plan.text);
        const after = f.device.log.length;
        if (!try f.confirm()) return false;
        const brain = f.options.brain.?;
        switch (brain.admit(brain.ctx, plan.text, after)) {
            .waiting => return false,
            .admitted => try f.settle(try f.device.direct(plan.id)),
            .refused => |word| {
                const refusal = try f.device.deny(plan.id, word);
                // An earlier message may have run it, so only an answer in the inbox ends it.
                if (refusal.kind == .none) return false;
                try f.settle(refusal);
            },
        }
        return true;
    }

    /// Sends an input's message. False when it goes again in a later pass.
    fn send(f: *Follower, plan: remote.Plan) Error!bool {
        defer f.gpa.free(plan.text);
        var arena: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena.deinit();
        const shared = f.options.remote;
        const at = f.device.log.length;
        if (!try f.confirm()) return false;
        if (shared.send) |call| {
            const command = plan.text["{\"msg\":".len .. plan.text.len - 1];
            const sent = call(shared.ctx, f.options.id, command, at, arena.allocator()) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else false;
            switch (sent) {
                .full => return false,
                .refused => |word| {
                    const refusal = try f.device.deny(plan.id, word);
                    try f.settle(refusal);
                    return refusal.kind != .none;
                },
                .queued => |position| {
                    // The rows up to it come first, or the next step would send it again.
                    if (position == at) return f.hear(&.{plan.text}, at);
                    return f.catchUp();
                },
            }
        }
        var length: u32 = 0;
        if (at == 0) index(f.gpa, f.io, shared, .{
            .length = &length,
            .ids = &.{f.options.id},
        }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else false;
        shared.append(shared.ctx, f.inbox_scope, at, &.{plan.text}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unavailable => return false,
            error.Conflict => return f.catchUp(),
        };
        return f.hear(&.{plan.text}, at);
    }

    /// Sends one row of a file to the server, after those it holds (F10). False when the pass ends
    /// here, so new rows and the device's lease are served between two rows of a file.
    fn copyFile(f: *Follower, plan: remote.Plan) Error!bool {
        defer f.gpa.free(plan.text);
        var arena: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const scope = try files.scopeOf(a, f.options.id, plan.text);
        const known = if (f.upload) |u|
            u.id == plan.id and std.mem.eql(u8, &u.sha256, plan.text)
        else
            false;
        if (!known) {
            const held = files.held(f.gpa, f.options.remote, scope, plan.value) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else false;
            f.upload = .{ .id = plan.id, .sha256 = plan.text[0..64].*, .at = held };
        }
        const at = f.upload.?.at;
        if (at < plan.value) {
            const rows = try f.readStore(scope, at, 1, a);
            // The device lost the file, which nothing brings back.
            if (rows.len == 0) return f.denyFile(plan.id, "file-missing");
            switch (f.sendRow(scope, at, rows[0], a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unavailable => return false,
                // Another process of the device sent the row.
                error.Conflict => {
                    f.upload = null;
                    return true;
                },
            }) {
                .queued => f.upload.?.at = at + 1,
                .full => return false,
                .refused => |word| return f.denyFile(plan.id, word),
            }
            f.busy = true;
        }
        if (f.upload.?.at < plan.value) return false;
        f.upload = null;
        f.device.uploaded(plan.id);
        return !f.busy;
    }

    fn sendRow(
        f: *Follower,
        scope: []const u8,
        at: u32,
        row: []const u8,
        arena: Allocator,
    ) Store.Error!Store.Sent {
        const shared = f.options.remote;
        if (shared.upload) |call| return call(shared.ctx, scope, at, row, arena);
        try shared.append(shared.ctx, scope, at, &.{row});
        return .{ .queued = at };
    }

    fn denyFile(f: *Follower, id: remote.Id, word: []const u8) Error!bool {
        f.upload = null;
        const refusal = try f.device.deny(id, word);
        try f.settle(refusal);
        return refusal.kind != .none;
    }

    /// Reads the inbox to its end before the next step, which would send the input again.
    fn catchUp(f: *Follower) Error!bool {
        const read = try f.readRemote(.inbox);
        f.current[@backingInt(Source.inbox)] = read;
        if (!read) f.read_at[@backingInt(Source.inbox)] = 0;
        return read;
    }

    /// A random wait between half of `ms` and all of it, so devices do not act in step.
    fn jitter(f: *Follower, ms: u32) u64 {
        var bytes: [4]u8 = undefined;
        f.io.random(&bytes);
        return ms / 2 + std.mem.readInt(u32, &bytes, .little) % (ms / 2);
    }
};

/// Adds sessions to the store's `sessions` index in one append. A session may stand there twice.
/// `length` is how many rows of the index the caller knows, which grows to those it holds.
pub fn index(
    gpa: Allocator,
    io: std.Io,
    store: Store,
    new: struct { length: *u32, ids: []const []const u8 },
) Store.Error!void {
    assert(new.ids.len > 0);
    const length = new.length;
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const rows = try store.read(store.ctx, "sessions", length.*, page, arena.allocator());
        length.* += @intCast(rows.len);
        if (rows.len == page) continue;
        const added = try arena.allocator().alloc([]const u8, new.ids.len);
        for (added, new.ids) |*row, id| row.* = try std.json.Stringify.valueAlloc(
            arena.allocator(),
            .{ .session = id, .at = wall(io) },
            .{},
        );
        store.append(store.ctx, "sessions", length.*, added) catch |err| switch (err) {
            error.Conflict => continue,
            else => return err,
        };
        length.* += @intCast(added.len);
        return;
    }
}

fn boot(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.boot.now(io).toMilliseconds()));
}

fn wall(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
}

fn randomHex(io: std.Io, out: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}
