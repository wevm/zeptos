//! A session's inbox across processes that share a store (`specs/008-inbox`), as `zeptos send`
//! reaches the process that runs a saved session. A session opened with `inbox` holds the session's
//! lease in the store, renews it while `next` or `wait` run, and runs each message `send` queues
//! as a command of its engine. `send` from any process queues a prompt for that session and
//! returns the owner's answer, or reports that no process holds the lease, so the caller opens
//! the session itself. The rows and every decision are `src/inbox/log.blood`'s, which the
//! TypeScript package runs through `zeptos-inbox.wasm`.
//!
//! Differences from `zeptos`, whose inbox is files and an exclusive `flock`: the lease is rows in the
//! store with a deadline, renewed every third of `lease_ms`, so a process that stops holding it
//! frees it after at most `lease_ms`. A Zig owner serves and renews only inside `next` and
//! `wait`, as `zeptos exec` serves only while it drives, so an owner left idle longer than its term
//! lets the lease lapse. Its next call takes the lease back when no other process took it, and
//! otherwise closes the session (`Owner.hold`). A sender whose lease is free returns `unowned`,
//! `withdrawn`, or `lost`, where `zeptos send` runs the prompt itself.
//!
//! The store must give one order to every append of a scope, as a `flock` gives one owner: a
//! store on a network file system that does not keep compare-and-set atomic fences nothing.
const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("inbox");
const Client = @import("client.zig").Client;
const Store = @import("store.zig").Store;
const uuid = @import("session.zig").uuid;
const Session = @import("session.zig").Session;

const Log = log_mod.Log;

/// How long a lease lasts unless its owner renews it.
pub const default_lease_ms = 30_000;

/// The fewest milliseconds between two reads of the inbox, as the native drive loop lists it.
const poll_ms = 100;

/// How a message ended. The owner's answers are `zeptos send`'s words, and the last three mean no
/// process holds the lease, so the caller opens the session with `inbox` and sends it there.
pub const Answer = enum {
    queued,
    steered,
    cancelled,
    replaced,
    moved,
    switched,
    existing,
    sent,
    queue_full,
    not_queued,
    not_running,
    conflict,
    busy,
    unknown_agent,
    closing,
    unread_full,
    invalid_command,
    out_of_memory,
    /// The prompt's files are longer than the session's request or its store takes.
    too_large,
    refused,
    inbox_full,
    /// No process held the lease, and nothing was queued.
    unowned,
    /// The lease ended before an owner claimed the message, which was withdrawn.
    withdrawn,
    /// An owner claimed the message and stopped before it answered. A resend with the same
    /// request id is answered `existing` when the owner admitted it (X6). When another process takes
    /// the lease from that owner, the send goes to it by itself, except a message to an agent
    /// without a request id, which ends so.
    lost,

    /// The answer an owner wrote, in kebab case.
    pub fn parse(word: []const u8) Answer {
        var buffer: [32]u8 = undefined;
        if (word.len > buffer.len) return .refused;
        for (word, 0..) |c, i| buffer[i] = if (c == '-') '_' else c;
        return std.meta.stringToEnum(Answer, buffer[0..word.len]) orelse .refused;
    }

    /// The answer in kebab case, as an owner writes it.
    pub fn text(self: Answer, buffer: *[32]u8) []const u8 {
        const name = @tagName(self);
        std.debug.assert(name.len > 0);
        std.debug.assert(name.len <= buffer.len);
        for (name, 0..) |c, i| buffer[i] = if (c == '_') '-' else c;
        return buffer[0..name.len];
    }
};

pub const SendOptions = struct {
    /// The session to send to.
    session_id: []const u8,
    /// The prompt's text.
    prompt: []const u8,
    /// The request's id. Null makes a random one. Send the same id again after `lost`.
    request_id: ?[]const u8 = null,
    /// Steer the prompt into the running turn instead of queueing it.
    steer: bool = false,
    /// Send the prompt to agent `agent` of the session's tree instead, as the host.
    agent: ?u32 = null,
    /// Images and PDFs sent with the prompt, as `Session.send` takes them. Not with `agent`.
    attachments: []const Session.Attachment = &.{},
    /// The app's own data on the prompt, as `Session.send` takes it. Not with `agent`.
    meta: ?std.json.Value = null,
    /// The most messages that wait unclaimed, `limits.inbox`.
    limit: u32 = 64,
};

pub const Error = StoreError || error{
    /// The client has no store.
    NoStore,
    Canceled,
};

/// What the owner's calls return. `LeaseLost`: another process holds the lease now, or this one
/// could not renew it within its term, so the owner acts on nothing more.
pub const OwnerError = StoreError || error{LeaseLost};

pub const StoreError = error{
    OutOfMemory,
    /// The store cannot be read or written.
    StoreUnavailable,
};

/// Queues `prompt` for the process that holds session `session_id`'s lease in the client's
/// store and returns its answer, or `unowned`, `withdrawn`, or `lost` once no process holds it.
/// Waits while the owner holds the lease and has not answered. TypeScript's `Inbox.send`.
pub fn send(client: *const Client, options: SendOptions) Error!Answer {
    if (options.agent != null and (options.attachments.len > 0 or options.meta != null))
        return .invalid_command;
    const gpa = client.gpa;
    var command: std.Io.Writer.Allocating = .init(gpa);
    defer command.deinit();
    const request_id = uuid(client.io);
    (if (options.agent) |agent|
        std.json.Stringify.value(
            .{
                .type = "agent",
                .agent = agent,
                .text = options.prompt,
                .steer = options.steer,
                .request_id = options.request_id,
            },
            .{ .emit_null_optional_fields = false },
            &command.writer,
        )
    else
        std.json.Stringify.value(
            .{
                .type = "send",
                .request_id = options.request_id orelse &request_id,
                .text = options.prompt,
                .steer = options.steer,
                .attachments = options.attachments,
                .meta = options.meta,
            },
            .{ .emit_null_optional_fields = false },
            &command.writer,
        )) catch return error.OutOfMemory;
    return deliverAs(client, options.session_id, options.limit, command.written());
}

pub const RequestOptions = struct {
    /// The session to send to.
    session_id: []const u8,
    /// The request to act on.
    request_id: []const u8,
    /// The most messages that wait unclaimed, `limits.inbox`.
    limit: u32 = 64,
};

/// Cancels request `request_id` of the session another process holds, as `Session.cancel`
/// does on the owner: a queued request leaves the queue, and a running one ends `cancelled`
/// at the engine's next step, also during a tool call. Returns the owner's answer,
/// `cancelled` or `not_queued`, or `unowned`, `withdrawn`, or `lost` once no process holds
/// the lease. TypeScript's `Inbox.cancel`.
pub fn cancel(client: *const Client, options: RequestOptions) Error!Answer {
    return requestCommand(client, "cancel", options);
}

/// Steers queued request `request_id` into the running turn of the session another process
/// holds, as `Session.steer` does on the owner. Returns `steered`, `not_queued`, `not_running`,
/// or `queue_full`, or `unowned`, `withdrawn`, or `lost` once no process holds the lease.
/// TypeScript's `Inbox.steer`.
pub fn steer(client: *const Client, options: RequestOptions) Error!Answer {
    return requestCommand(client, "steer", options);
}

pub const MoveOptions = struct {
    /// The session to send to.
    session_id: []const u8,
    /// The queued request to move.
    request_id: []const u8,
    /// The queued request it starts right before. Null puts it at the back.
    before: ?[]const u8 = null,
    /// The most messages that wait unclaimed, `limits.inbox`.
    limit: u32 = 64,
};

/// Moves queued request `request_id` of the session another process holds right before queued
/// request `before`, or to the back, as `Session.move` does on the owner. Returns `moved` or
/// `not_queued`, or `unowned`, `withdrawn`, or `lost` once no process holds the lease. The same
/// move again changes nothing, so a resend after `lost` is safe. TypeScript's `Inbox.move`.
pub fn move(client: *const Client, options: MoveOptions) Error!Answer {
    var bytes: std.Io.Writer.Allocating = .init(client.gpa);
    defer bytes.deinit();
    std.json.Stringify.value(
        .{ .type = "move", .request_id = options.request_id, .before = options.before },
        .{ .emit_null_optional_fields = false },
        &bytes.writer,
    ) catch return error.OutOfMemory;
    return deliverAs(client, options.session_id, options.limit, bytes.written());
}

fn requestCommand(client: *const Client, comptime kind: []const u8, options: RequestOptions) Error!Answer {
    var bytes: std.Io.Writer.Allocating = .init(client.gpa);
    defer bytes.deinit();
    std.json.Stringify.value(
        .{ .type = kind, .request_id = options.request_id },
        .{},
        &bytes.writer,
    ) catch return error.OutOfMemory;
    return deliverAs(client, options.session_id, options.limit, bytes.written());
}

fn deliverAs(
    client: *const Client,
    session_id: []const u8,
    limit: u32,
    bytes: []const u8,
) Error!Answer {
    const store = client.options.store orelse return error.NoStore;
    return deliver(client.gpa, client.io, store, .{
        .session_id = session_id,
        .limit = limit,
        .command = bytes,
    });
}

/// Queues one engine command in session `session_id`'s inbox and waits for the owner's answer. The
/// first check comes after 1 ms and each wait doubles up to `poll_ms`, since an owner that heard
/// of the row answers within a few milliseconds.
pub fn deliver(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: Store,
    message: struct { session_id: []const u8, limit: u32, command: []const u8 },
) (StoreError || error{Canceled})!Answer {
    std.debug.assert(message.command.len > 0);
    var me: [32]u8 = undefined;
    randomHex(io, &me);
    var log: Log = try .init(gpa, &me, message.limit);
    defer log.deinit();
    const scope = try scopeOf(gpa, message.session_id);
    defer gpa.free(scope);

    if (try seek(gpa, store, scope, log_mod.isBase)) |base| log.begin(base);
    var wait_ms: u32 = 1;
    while (true) {
        try readNew(&log, store, scope);
        switch (try log.send(message.command, wall(io))) {
            .append => |a| {
                defer gpa.free(a.row);
                if (try append(&log, store, scope, a.expected, a.row)) log.sent(a.expected);
            },
            .wait => {
                io.sleep(.fromMilliseconds(wait_ms), .awake) catch return error.Canceled;
                wait_ms = @min(wait_ms * 2, poll_ms);
            },
            .answered => |word| return Answer.parse(word),
            .inbox_full => return .inbox_full,
            .unowned => |why| return switch (why) {
                .unowned => .unowned,
                .withdrawn => .withdrawn,
                .lost => .lost,
            },
        }
    }
}

/// Commands from another thread of the process that runs a session, which `Session.next` runs as
/// it runs the inbox's, without a trip through the store. `Session.Options.mailbox` names it.
pub const Mailbox = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    listener: Listener,
    letters: std.ArrayList(Letter) = .empty,
    ending: bool = false,

    /// `after` counts the inbox rows that the asker had read.
    const Letter = struct { command: []u8, after: u32, answer: ?Answer = null };

    /// Hears that a command was queued, answered, or that the mailbox stopped. From any thread.
    pub const Listener = struct { ctx: ?*anyopaque, heard: *const fn (ctx: ?*anyopaque) void };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, listener: Listener) Mailbox {
        return .{ .gpa = gpa, .io = io, .listener = listener };
    }

    pub fn deinit(m: *Mailbox) void {
        for (m.letters.items) |letter| m.gpa.free(letter.command);
        m.letters.deinit(m.gpa);
    }

    /// The answer to `command`, or null while there is none. The first call queues it, and the
    /// caller asks again with the same bytes. `after` is how many rows of the inbox the caller had
    /// read when it queued the command.
    pub fn ask(m: *Mailbox, command: []const u8, after: u32) error{OutOfMemory}!?Answer {
        const answer, const queued = try m.askLocked(command, after);
        if (queued) m.listener.heard(m.listener.ctx);
        return answer;
    }

    fn askLocked(
        m: *Mailbox,
        command: []const u8,
        after: u32,
    ) error{OutOfMemory}!struct { ?Answer, bool } {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        for (m.letters.items, 0..) |letter, i| {
            if (!std.mem.eql(u8, letter.command, command)) continue;
            const answer = letter.answer orelse return .{ null, false };
            m.gpa.free(letter.command);
            _ = m.letters.orderedRemove(i);
            return .{ answer, false };
        }
        const copy = try m.gpa.dupe(u8, command);
        errdefer m.gpa.free(copy);
        try m.letters.append(m.gpa, .{ .command = copy, .after = after });
        return .{ null, true };
    }

    /// The oldest command without an answer. It lives until `reply`. `claimed` is the last message
    /// the owner claimed. A command queued before its asker read that message is dropped, since the
    /// message may carry the same request with an answer already, so its asker reads on and asks
    /// again (`specs/009-follow` F7).
    pub fn take(m: *Mailbox, claimed: u64) ?[]const u8 {
        const command, const dropped = m.takeLocked(claimed);
        if (dropped) m.listener.heard(m.listener.ctx);
        return command;
    }

    fn takeLocked(m: *Mailbox, claimed: u64) struct { ?[]const u8, bool } {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        var dropped = false;
        var i: u32 = 0;
        while (i < m.letters.items.len) {
            const letter = m.letters.items[i];
            if (letter.answer != null) {
                i += 1;
                continue;
            }
            // A message's number is its row's position plus one.
            if (claimed <= letter.after) return .{ letter.command, dropped };
            m.gpa.free(letter.command);
            _ = m.letters.orderedRemove(i);
            dropped = true;
        }
        return .{ null, dropped };
    }

    /// Answers the command that `take` returned.
    pub fn reply(m: *Mailbox, answer: Answer) void {
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            const letter = for (m.letters.items) |*letter| {
                if (letter.answer == null) break letter;
            } else unreachable;
            letter.answer = answer;
        }
        m.listener.heard(m.listener.ctx);
    }

    /// Makes `Session.next` return `error.Closed` at its next step, with the session as it is.
    pub fn stop(m: *Mailbox) void {
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            m.ending = true;
        }
        m.listener.heard(m.listener.ctx);
    }

    pub fn stopped(m: *Mailbox) bool {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.ending;
    }
};

/// The owner's side, which a session opened with `inbox` holds.
///
/// The term: the owner takes its lease's age from the monotonic clock that counts suspended time
/// (`Clock.boot`), never from the wall clock, and every difference saturates. It reads the wall
/// clock once, when it takes the lease, and each deadline it writes is that reading plus the
/// monotonic time since, so a later step of its wall clock moves no deadline. It renews every
/// third of `lease_ms`, and holds the lease only while the last renewal is younger than
/// `lease_ms` less a skew margin of a quarter. Other processes read the deadline on their own
/// wall clocks, so the margin covers skew between machines up to a quarter of the term.
pub const Owner = struct {
    log: Log,
    store: Store,
    scope: []u8,
    lease_ms: u32,
    /// When the last lease row this process wrote was made, and when the inbox was last read,
    /// in ms of `Clock.boot`.
    renewed_at: u64 = 0,
    read_at: u64 = 0,
    /// The wall clock and `Clock.boot` when this process took the lease, in ms, from which each
    /// deadline follows.
    taken_wall: u64 = 0,
    taken_at: u64 = 0,
    /// The answer row that the store did not take, which the next `poll` writes.
    owed: ?[]u8 = null,
    /// Another process took the lease, or the term ran out without a renewal. The owner then
    /// acts on nothing: `hold`, `poll`, and `answer` return `error.LeaseLost`.
    lost: bool = false,
    /// The last message this process claimed, by its row's position plus one, or 0.
    claimed: u64 = 0,
    /// The lease row counts crashes from before the turn that starts, so the next `hold` writes it
    /// again.
    stale: bool = false,

    pub const AcquireOptions = struct {
        /// How long the lease lasts unless the owner renews it, in ms. At least 3.
        lease_ms: u32 = default_lease_ms,
        /// This machine and process, from `identity`, which the lease rows name so a process on
        /// the same machine takes over at once once this one no longer runs. Empty names none.
        host: []const u8 = "",
        pid: u32 = 0,
    };

    /// Takes session `id`'s lease, or returns `error.LeaseHeld` while another process holds it.
    /// A holder on this machine whose process no longer runs holds nothing.
    pub fn acquire(
        gpa: std.mem.Allocator,
        io: std.Io,
        store: Store,
        id: []const u8,
        options: AcquireOptions,
    ) (StoreError || error{LeaseHeld})!Owner {
        std.debug.assert(options.lease_ms >= 3);
        var me: [32]u8 = undefined;
        randomHex(io, &me);
        var self: Owner = .{
            .log = try .init(gpa, &me, 64),
            .store = store,
            .scope = &.{},
            .lease_ms = options.lease_ms,
        };
        errdefer self.deinit(gpa);
        self.scope = try scopeOf(gpa, id);
        try self.log.identify(options.host, options.pid);
        if (try seek(gpa, store, self.scope, log_mod.isBase)) |base| self.log.begin(base);
        // A conflict means another process wrote first, so the lease is read again.
        for (0..8) |_| {
            try readNew(&self.log, store, self.scope);
            const started = monotonic(io);
            const at = wall(io);
            const dead = if (self.log.probe(at)) |pid| !alive(pid) else false;
            if (!self.log.mayLease(at, dead)) return error.LeaseHeld;
            const row = try self.log.leaseRow(at +| options.lease_ms);
            defer gpa.free(row);
            if (!try append(&self.log, store, self.scope, self.log.length, row)) continue;
            if (!self.log.owned()) return error.LeaseHeld;
            self.renewed_at = started;
            self.taken_wall = at;
            self.taken_at = started;
            return self;
        }
        return error.StoreUnavailable;
    }

    pub fn deinit(self: *Owner, gpa: std.mem.Allocator) void {
        if (self.owed) |row| gpa.free(row);
        self.log.deinit();
        gpa.free(self.scope);
    }

    /// The lease's fence. Returns while this process holds the lease, renewing it every third of
    /// its term, or `error.LeaseLost` once another process took it or the term ran out without a
    /// renewal. A session calls it before each journal append and again once the append landed,
    /// before the engine acts on it, so a record lands and acts only inside a term (X1).
    pub fn hold(self: *Owner, io: std.Io) OwnerError!void {
        if (self.lost) return error.LeaseLost;
        const started = monotonic(io);
        const age = started -| self.renewed_at;
        if (age < self.lease_ms / 3 and !self.stale) return;
        self.renew(started) catch |err| switch (err) {
            // A store that is down leaves the lease as it is, which holds until its margin. A row
            // that still counts the crashes of an earlier turn stops the record behind it (B11).
            error.StoreUnavailable => if (self.stale) return err,
            else => |e| return e,
        };
        // Even a successful renewal can return after its term if the process stalls in the store.
        if (monotonic(io) >= self.dispatchUntil()) {
            self.lost = true;
            return error.LeaseLost;
        }
    }

    /// Holds the lease and reads the rows since the last read, so a lease that another process took
    /// is known now and not at the next renewal.
    pub fn confirm(self: *Owner, io: std.Io) OwnerError!void {
        try self.hold(io);
        try readNew(&self.log, self.store, self.scope);
        if (self.log.owned()) return;
        self.lost = true;
        return error.LeaseLost;
    }

    /// A hand about to send on another task uses the same boot clock and skew margin as `hold`.
    pub fn dispatchUntil(self: *const Owner) u64 {
        std.debug.assert(!self.lost);
        std.debug.assert(self.lease_ms >= 3);
        return self.renewed_at +| (self.lease_ms - self.lease_ms / 4);
    }

    /// Writes a lease row at the log's end, which lands only when no row is unread, so the rows
    /// read so far decide: a lease another process took while this one stalled stands.
    fn renew(self: *Owner, started: u64) OwnerError!void {
        const at = self.taken_wall +| (started -| self.taken_at);
        while (true) {
            // X1: another process took the lease after this one let it end.
            if (!self.log.mayLease(at, false)) {
                self.lost = true;
                return error.LeaseLost;
            }
            const row = try self.log.leaseRow(at +| self.lease_ms);
            defer self.log.gpa.free(row);
            if (try append(&self.log, self.store, self.scope, self.log.length, row)) break;
            try readNew(&self.log, self.store, self.scope);
        }
        if (!self.log.owned()) {
            self.lost = true;
            return error.LeaseLost;
        }
        self.renewed_at = started;
        self.stale = false;
    }

    /// A journal record that starts with `head` is stored after the next `hold`. The first record of
    /// a turn ends the count of the holders that stopped before it.
    pub fn storing(self: *Owner, head: *const [16]u8) void {
        if (!self.lost and self.log.storing(head)) self.stale = true;
    }

    /// Holds the lease, and with `due` reads the inbox at most every 100 ms. Returns the
    /// command of the next message this process claimed, oldest first (X3), which the caller
    /// answers through `answer` before the next `poll`.
    pub fn poll(self: *Owner, io: std.Io, due: bool) OwnerError!?Claim {
        try self.hold(io);
        try self.settle();
        const at = monotonic(io);
        if (due and at -| self.read_at < poll_ms) return null;
        self.read_at = at;
        try readNew(&self.log, self.store, self.scope);
        while (try self.log.next()) |seq| {
            // X1: a lease row another process wrote since this one renewed ends its claims.
            if (!self.log.owned()) {
                self.lost = true;
                return error.LeaseLost;
            }
            const row = try self.log.claimRow(seq);
            defer self.log.gpa.free(row);
            if (!try append(&self.log, self.store, self.scope, self.log.length, row)) {
                try readNew(&self.log, self.store, self.scope);
                continue;
            }
            self.claimed = seq;
            // A withdraw that came first leaves the message to its sender (X2).
            const command = self.log.claimed(seq) orelse continue;
            if (command.len > 0) return .{ .seq = seq, .command = command };
            // The message's row lies before the log's base, so it is read on its own.
            var arena: std.heap.ArenaAllocator = .init(self.log.gpa);
            defer arena.deinit();
            const rows = self.store.read(
                self.store.ctx,
                self.scope,
                // The store addresses rows with `u32`, so a seq past that names no row.
                std.math.cast(u32, seq - 1) orelse return error.StoreUnavailable,
                1,
                arena.allocator(),
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.StoreUnavailable,
            };
            return .{
                .seq = seq,
                .command = try self.log.body(seq, if (rows.len == 1) rows[0] else ""),
            };
        }
        return null;
    }

    /// Writes the answer to a claimed message, unless another process took the lease, which
    /// leaves the message unanswered, so its sender reads it as lost (X5). An answer that the
    /// store does not take goes again at the next `poll`, since the command already ran.
    pub fn answer(self: *Owner, claim: Claim, text: []const u8) OwnerError!void {
        std.debug.assert(self.owed == null);
        self.owed = try self.log.answerRow(claim.seq, text);
        try self.settle();
    }

    /// Writes the answer that is owed. A second row for one message changes nothing.
    fn settle(self: *Owner) OwnerError!void {
        const row = self.owed orelse return;
        while (true) {
            if (!self.log.owned()) {
                self.lost = true;
                return error.LeaseLost;
            }
            if (try append(&self.log, self.store, self.scope, self.log.length, row)) break;
            try readNew(&self.log, self.store, self.scope);
        }
        self.log.gpa.free(row);
        self.owed = null;
        self.log.answered();
    }

    /// Whether a claimed message's request is one the journal holds, so it is answered with it.
    pub fn existing(self: *Owner, known: bool) bool {
        return self.log.existing(known);
    }

    /// Releases the lease unless a message waits, and returns whether it did. An owner that did
    /// not still holds the lease and serves on. TypeScript's `quit`.
    pub fn quit(self: *Owner, io: std.Io) OwnerError!bool {
        try self.confirm(io);
        try self.settle();
        std.debug.assert(self.log.claiming == null);
        if (try self.log.next() != null) return false;
        const row = try self.log.leaseRow(0);
        defer self.log.gpa.free(row);
        // A message that lands first makes the append conflict, so none is left behind.
        if (!try append(&self.log, self.store, self.scope, self.log.length, row)) return false;
        self.lost = true;
        return true;
    }

    /// Releases the lease when nothing waits and every claim is answered (X4). Otherwise the
    /// lease ends at its deadline, and a sender then withdraws its message. With `cut`, the lease
    /// ends at once but does not read as released, since a turn is open (`specs/009-follow` F9).
    pub fn release(self: *Owner, io: std.Io, options: struct { cut: bool = false }) void {
        if (self.lost) return;
        readNew(&self.log, self.store, self.scope) catch return;
        self.settle() catch return;
        if (!self.log.quiet()) return;
        const row = self.log.leaseRow(if (options.cut) wall(io) else 0) catch return;
        defer self.log.gpa.free(row);
        _ = append(&self.log, self.store, self.scope, self.log.length, row) catch {};
    }
};

/// This machine and this process, as an owner's lease rows name them. On Linux the machine is
/// the boot id and the pid namespace, which tells apart containers that share a kernel and
/// machines that share a host name. Elsewhere it is the host name. Empty when it cannot be read.
pub fn identity(io: std.Io, buffer: *[192]u8) struct { host: []const u8, pid: u32 } {
    const pid: u32 = @intCast(std.posix.system.getpid());
    if (builtin.os.tag == .linux) {
        const boot = std.Io.Dir.cwd().readFile(
            io,
            "/proc/sys/kernel/random/boot_id",
            buffer[0..64],
        ) catch return .{ .host = "", .pid = pid };
        const id = std.mem.trim(u8, boot, " \n");
        std.mem.copyForwards(u8, buffer[0..id.len], id);
        buffer[id.len] = '/';
        const n = std.Io.Dir.readLinkAbsolute(
            io,
            "/proc/self/ns/pid",
            buffer[id.len + 1 ..],
        ) catch return .{ .host = "", .pid = pid };
        return .{ .host = buffer[0 .. id.len + 1 + n], .pid = pid };
    }
    var name: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&name) catch return .{ .host = "", .pid = pid };
    const len = @min(host.len, buffer.len);
    @memcpy(buffer[0..len], host[0..len]);
    return .{ .host = buffer[0..len], .pid = pid };
}

/// Whether process `pid` of this machine runs. One that another user runs counts.
fn alive(pid: u32) bool {
    std.posix.kill(@intCast(pid), @fromBackingInt(0)) catch |err| return err != error.ProcessNotFound;
    return true;
}

/// A message the owner claimed: its command lives until the next `poll`.
pub const Claim = struct { seq: log_mod.Seq, command: []const u8 };

fn scopeOf(gpa: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]u8 {
    return gpa.print("inbox/{s}", .{id});
}

/// The wall clock in ms, which lease rows hold, since other processes read them.
fn wall(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
}

/// The clock that never steps back and counts suspended time, in ms, for the lease's age.
pub fn monotonic(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.boot.now(io).toMilliseconds()));
}

fn randomHex(io: std.Io, out: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

/// Reads the rows after those `log` holds, in pages of 256.
fn readNew(log: *Log, store: Store, scope: []const u8) StoreError!void {
    std.debug.assert(std.mem.startsWith(u8, scope, "inbox/"));
    const before = log.length;
    defer std.debug.assert(log.length >= before);
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(log.gpa);
        defer arena.deinit();
        const rows = store.read(
            store.ctx,
            scope,
            log.length,
            page,
            arena.allocator(),
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        for (rows) |row| try log.ingest(row);
        if (rows.len < page) return;
    }
}

/// The position of the last row that `isBase` accepts, from which a reader may start, so it reads
/// about one term of rows, not the whole log. Null for a log shorter than a page, or one with no
/// such row in its last four pages. The store has no length, so a probe of one row doubles until
/// it reads nothing, and the gap then halves: about 2 log2(n) reads of one row.
pub fn seek(
    gpa: std.mem.Allocator,
    store: Store,
    scope: []const u8,
    isBase: *const fn (std.mem.Allocator, []const u8) bool,
) StoreError!?u32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if ((try readPage(store, scope, page, 1, a)).len == 0) return null;
    var known: u32 = page;
    var missing: u32 = page * 2;
    while ((try readPage(store, scope, missing, 1, a)).len == 1) {
        known = missing;
        missing *|= 2;
    }
    while (missing - known > 1) {
        const mid = known + (missing - known) / 2;
        if ((try readPage(store, scope, mid, 1, a)).len == 1) known = mid else missing = mid;
    }
    var end = known + 1;
    for (0..4) |_| {
        const from = end -| page;
        const rows = try readPage(store, scope, from, end - from, a);
        var i = rows.len;
        while (i > 0) {
            i -= 1;
            if (isBase(gpa, rows[i])) return from + @as(u32, @intCast(i));
        }
        if (from == 0) return null;
        end = from;
    }
    return null;
}

/// Rows the store reads at a time.
const page = 256;

fn readPage(
    store: Store,
    scope: []const u8,
    from: u32,
    limit: u32,
    arena: std.mem.Allocator,
) StoreError![]const []const u8 {
    return store.read(store.ctx, scope, from, limit, arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.StoreUnavailable,
    };
}

/// Appends `row` at `expected` and ingests it. False when another writer appended first.
fn append(
    log: *Log,
    store: Store,
    scope: []const u8,
    expected: @FieldType(Log, "length"),
    row: []const u8,
) StoreError!bool {
    // Each append lands at the length of the log this process read.
    std.debug.assert(log.length == expected);
    store.append(store.ctx, scope, expected, &.{row}) catch |err| return switch (err) {
        error.Conflict => false,
        error.OutOfMemory => error.OutOfMemory,
        error.Unavailable => error.StoreUnavailable,
    };
    try log.ingest(row);
    std.debug.assert(log.length == expected + 1);
    return true;
}
