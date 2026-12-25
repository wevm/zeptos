//! The native host's session inbox (`specs/008-inbox`): the files through which any process sends a
//! session an engine command, and the lease that lets one process at a time act on them. The
//! decisions are `core.inbox`'s. This file carries them out on the file system.
//!
//! - The lease is an exclusive `flock` on `<sessions>/<id>.owner`, which ends with its process,
//!   so no renewal or expiry is needed.
//! - A message is `<sessions>/<id>.inbox/<seq>.msg`, an engine command such as `{"type":"send",
//!   "request_id":"r1","text":"hi"}`, written to `<seq>.tmp` and renamed. The sender takes `seq`
//!   from the file `next` under an exclusive `flock` on `lock`.
//! - The owner claims a message by renaming it to `<seq>.claimed`, and answers it by writing
//!   `<seq>.answer` the same way and deleting the claim. A sender that holds the lease withdraws
//!   its message by renaming it to `<seq>.withdrawn`. A rename is atomic, so a message is claimed
//!   or withdrawn, never both (X2).
//! - The answer is one word: `queued`, `steered`, `cancelled`, `replaced`, `moved`, or `existing` for a
//!   request the session already holds, or the engine's refusal in kebab case, such as
//!   `queue-full` or `not-running`.
//! - A message `{"type":"agent","agent":N,"text":...,"steer":...}` goes to agent N of the
//!   owner's tree as the host's prompt (`Tree.message`), answered `sent`, or `unknown-agent`,
//!   `closing`, or `unread-full`. It is not an engine command, since the tree owns the agents.
//!
//! - Files that no reader needs go: a process that takes the lease deletes every withdrawn
//!   message and every claim an earlier owner left, which covers its own withdrawn or lost
//!   message, temporary files older than a minute, and answers no sender read within ten
//!   minutes. A sender that finds neither its message, its claim, nor an answer reads the message
//!   as lost, and queues it again (X5). A sender deletes the answer it read. A message is at most `max_message_bytes`, which `queue` checks, and an
//!   owner that cannot read a claimed message or write its answer gives its slot back, so one bad
//!   message never keeps the lease held (X4).
//! - The lease is a `flock`, which fences only on a local file system. NFS and SMB may grant two
//!   processes one lock, so a session's directory lives on local storage.
//!
//! The drive loop
//! lists the inbox before each operation, at most every 100 ms, and once more when it runs out
//! of operations. A wait for a tool call ends every 100 ms to list it too (`callDeadline` in
//! `drive.zig`), and so does a wait for the model (`Model` there), so a silent model holds up no
//! message, and a steer sent during a Bash call reaches the next model request.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const Core = core.inbox;
const Tree = @import("tree.zig").Tree;

/// The fewest milliseconds between two listings of the inbox while the drive loop runs.
const list_interval_ms = 100;

/// The longest message a sender queues, the most the owner reads.
pub const max_message_bytes = 16 << 20;

/// How old a temporary file and an unread answer are before the owner deletes them, in seconds.
const stale_tmp_s = 60;
const stale_answer_s = 600;

pub const Inbox = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// `<id>.inbox`, owned.
    dir: std.Io.Dir,
    /// `<id>.owner`, owned. Locked while this process holds the lease.
    owner: std.Io.File,
    held: bool = false,
    state: Core.State = .{},
    /// The owner's agent tree, which `agent` messages go to. Null without one.
    agents: ?*Tree = null,
    /// The owner must commit the command before its sender can observe a successful answer.
    commit: ?struct {
        ctx: *anyopaque,
        flush: *const fn (*anyopaque, *engine.Engine) engine.Error!void,
    } = null,
    /// The message this process queued, while it waits.
    mine: Core.Seq = 0,
    /// When the drive loop last listed the inbox.
    listed_at: ?std.Io.Timestamp = null,

    pub const Error = error{ OutOfMemory, Unavailable };
    /// `queue`'s errors. `TooLarge`: the message is longer than `max_message_bytes`.
    pub const QueueError = Error || error{TooLarge};

    /// Opens the inbox of session `id` in `sessions`, creating its files.
    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        sessions: std.Io.Dir,
        id: []const u8,
    ) Error!Inbox {
        var buffer: [256]u8 = undefined;
        const dir_name = std.fmt.bufPrint(
            &buffer,
            "{s}.inbox",
            .{id},
        ) catch return error.Unavailable;
        sessions.createDirPath(io, dir_name) catch return error.Unavailable;
        var dir = sessions.openDir(
            io,
            dir_name,
            .{ .iterate = true },
        ) catch return error.Unavailable;
        errdefer dir.close(io);
        const owner_name = std.fmt.bufPrint(
            &buffer,
            "{s}.owner",
            .{id},
        ) catch return error.Unavailable;
        const owner = sessions.createFile(
            io,
            owner_name,
            .{ .truncate = false },
        ) catch return error.Unavailable;
        return .{ .gpa = gpa, .io = io, .dir = dir, .owner = owner };
    }

    pub fn close(self: *Inbox) void {
        if (self.held) self.owner.unlock(self.io);
        self.owner.close(self.io);
        self.dir.close(self.io);
    }

    /// Tries the lease. A waiting sender that takes it withdraws its message when no owner
    /// claimed it. Returns the core's plan: `own`, `withdraw`, `lost`, or `none` without it.
    pub fn tryLease(self: *Inbox) Error!Core.Plan {
        const acquired = self.owner.tryLock(self.io, .exclusive) catch return error.Unavailable;
        // With the lease held no owner can claim, so the rename decides for good.
        const mine: Core.Mine = if (acquired and self.state.role == .waiting) mine: {
            var from: [32]u8 = undefined;
            var to: [32]u8 = undefined;
            self.dir.rename(
                name(&from, self.mine, "msg"),
                self.dir,
                name(&to, self.mine, "withdrawn"),
                self.io,
            ) catch {
                // X5: an owner that answered after the last poll did not lose the message. The
                // lease goes back, and the next poll reads the answer.
                if (self.dir.access(self.io, name(&to, self.mine, "answer"), .{})) |_| {
                    self.owner.unlock(self.io);
                    return .none;
                } else |_| {}
                break :mine .claimed;
            };
            break :mine .queued;
        } else .queued;
        const plan = Core.step(&self.state, .{ .lease = .{ .acquired = acquired, .mine = mine } });
        self.held = self.state.role == .owning;
        if (acquired and !self.held) self.owner.unlock(self.io);
        if (self.held) self.sweep();
        return plan;
    }

    /// For a new owner: deletes the files no reader needs, those an earlier owner or a sender
    /// that stopped left behind. A file it cannot read or delete stays for the next owner.
    fn sweep(self: *Inbox) void {
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        var it = self.dir.iterate();
        while (it.next(self.io) catch return) |entry| {
            const dot = std.mem.indexOfScalar(u8, entry.name, '.') orelse continue;
            _ = std.fmt.parseInt(Core.Seq, entry.name[0..dot], 10) catch continue;
            const kind = entry.name[dot + 1 ..];
            const stale_s: i64 = if (std.mem.eql(u8, kind, "claimed") or
                std.mem.eql(u8, kind, "withdrawn")) 0 else if (std.mem.eql(u8, kind, "tmp"))
                stale_tmp_s
            else if (std.mem.eql(u8, kind, "answer")) stale_answer_s else continue;
            if (stale_s > 0) {
                const stat = self.dir.statFile(self.io, entry.name, .{}) catch continue;
                if (now - stat.mtime.toSeconds() < stale_s) continue;
            }
            self.dir.deleteFile(self.io, entry.name) catch {};
        }
    }

    /// Queues `command` for the owner. Returns `enqueue`, or `inbox_full` when `limit` messages
    /// wait unclaimed (X7).
    pub fn queue(self: *Inbox, command: []const u8) QueueError!Core.Plan {
        if (command.len > max_message_bytes) return error.TooLarge;
        const lock = self.dir.createFile(
            self.io,
            "lock",
            .{ .truncate = false },
        ) catch return error.Unavailable;
        defer lock.close(self.io);
        lock.lock(self.io, .exclusive) catch return error.Unavailable;
        defer lock.unlock(self.io);
        const plan = Core.step(&self.state, .{ .held = .{ .unclaimed = try self.unclaimed() } });
        if (plan != .enqueue) return plan;
        var text: [24]u8 = undefined;
        // Only a missing `next` starts at 1: a read that fails would reuse a taken seq.
        const seq: Core.Seq = if (self.dir.readFile(self.io, "next", &text)) |bytes|
            std.fmt.parseInt(
                Core.Seq,
                std.mem.trim(u8, bytes, " \n"),
                10,
            ) catch return error.Unavailable
        else |err| switch (err) {
            error.FileNotFound => 1,
            else => return error.Unavailable,
        };
        // Through a rename, so a sender that stops mid-write leaves the old `next`, not an
        // empty one that no later sender can read.
        self.dir.writeFile(self.io, .{ .sub_path = "next.tmp", .data = std.fmt.bufPrint(&text, "{d}", .{seq + 1}) catch unreachable }) catch return error.Unavailable;
        self.dir.rename("next.tmp", self.dir, "next", self.io) catch return error.Unavailable;
        try self.publish(seq, "msg", command);
        self.mine = seq;
        return plan;
    }

    /// For a waiting sender: its answer, which the caller frees, or null when the owner has not
    /// answered and the caller should try the lease (X5).
    pub fn poll(self: *Inbox) Error!?[]u8 {
        var buffer: [32]u8 = undefined;
        const answer_name = name(&buffer, self.mine, "answer");
        const text = self.dir.readFileAlloc(
            self.io,
            answer_name,
            self.gpa,
            .limited(4096),
        ) catch |err| switch (err) {
            error.FileNotFound => {
                _ = Core.step(&self.state, .{ .poll = .{ .answered = false } });
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unavailable,
        };
        _ = Core.step(&self.state, .{ .poll = .{ .answered = true } });
        // The owner can die between publishing the answer and unlinking the claim.
        var claim_name: [32]u8 = undefined;
        self.dir.deleteFile(self.io, name(&claim_name, self.mine, "claimed")) catch {};
        self.dir.deleteFile(self.io, answer_name) catch {};
        return text;
    }

    /// For a waiting sender whose last `poll` found no answer: whether its message is lost while
    /// another owner holds the lease (X5), so the caller queues it again. An owner writes the
    /// answer before it deletes the claim, so the answer is read last.
    pub fn stranded(self: *Inbox) bool {
        for ([_][]const u8{ "msg", "claimed", "answer" }) |kind| {
            var buffer: [32]u8 = undefined;
            self.dir.access(self.io, name(&buffer, self.mine, kind), .{}) catch |err| {
                if (err == error.FileNotFound) continue;
            };
            return false;
        }
        return Core.step(&self.state, .stranded) == .again;
    }

    /// For the owner: runs every queued message through `e`, oldest first, and answers each.
    /// With `throttle`, at most once per `list_interval_ms`. Returns how many it served.
    pub fn serve(self: *Inbox, e: *engine.Engine, throttle: bool) Error!u32 {
        if (!self.held) return 0;
        const now: std.Io.Timestamp = .now(self.io, .awake);
        if (throttle) if (self.listed_at) |at| if (at.durationTo(
            now,
        ).toMilliseconds() < list_interval_ms) return 0;
        self.listed_at = now;
        var count: u32 = 0;
        var seqs: std.ArrayList(Core.Seq) = .empty;
        defer seqs.deinit(self.gpa);
        // One listing serves every message it found, and a message queued meanwhile has a later
        // seq, so the next listing finds it in order (X3).
        while (true) {
            seqs.clearRetainingCapacity();
            try self.list(&seqs);
            if (seqs.items.len == 0) return count;
            while (try self.claim(&seqs)) |seq| : (count += 1) {
                var buffer: [32]u8 = undefined;
                const command = self.dir.readFileAlloc(
                    self.io,
                    name(&buffer, seq, "claimed"),
                    self.gpa,
                    .limited(max_message_bytes),
                ) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.drop(seq);
                        return error.OutOfMemory;
                    },
                    // The message cannot be read, which its sender learns.
                    else => {
                        self.answer(seq, "unreadable");
                        continue;
                    },
                };
                defer self.gpa.free(command);
                const text = answerFor(e, &self.state, self.agents, command) catch |err| {
                    self.drop(seq);
                    return err;
                };
                if (e.journal_on) {
                    const commit = self.commit.?;
                    commit.flush(commit.ctx, e) catch |err| {
                        self.drop(seq);
                        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
                    };
                    if (e.stopped) {
                        self.drop(seq);
                        return error.Unavailable;
                    }
                }
                self.answer(seq, text);
            }
        }
    }

    /// For the owner: releases the lease once nothing waits and every claim is answered (X4).
    pub fn release(self: *Inbox) Error!bool {
        if (!self.held) return true;
        if (Core.step(
            &self.state,
            .{ .quiet = .{ .unclaimed = try self.unclaimed() } },
        ) != .release) return false;
        self.owner.unlock(self.io);
        self.held = false;
        return true;
    }

    /// Reports the owner's own request to the core, which owns before it releases.
    pub fn ownServed(self: *Inbox, known: bool) void {
        _ = Core.step(&self.state, .{ .handle = .{ .own = true, .known = known } });
    }

    /// Claims the oldest message of `seqs`, a listing, and takes it out of `seqs` (X3). Returns
    /// its seq, or null when none is left. A message its sender withdrew since the listing is
    /// skipped, and a claim that fails gives its slot back, so the owner can still release (X4).
    fn claim(self: *Inbox, seqs: *std.ArrayList(Core.Seq)) Error!?Core.Seq {
        while (true) {
            const plan = Core.step(&self.state, .{ .listed = seqs.items });
            if (plan != .claim) return null;
            const at = std.mem.indexOfScalar(Core.Seq, seqs.items, plan.claim).?;
            _ = seqs.swapRemove(at);
            var from: [32]u8 = undefined;
            var to: [32]u8 = undefined;
            self.dir.rename(
                name(&from, plan.claim, "msg"),
                self.dir,
                name(&to, plan.claim, "claimed"),
                self.io,
            ) catch |err| {
                self.giveUp();
                if (err == error.FileNotFound) continue;
                return error.Unavailable;
            };
            return plan.claim;
        }
    }

    /// Gives back the slot of a claim the owner will not answer.
    fn giveUp(self: *Inbox) void {
        _ = Core.step(&self.state, .answered);
    }

    /// Writes the answer to claimed message `seq` and drops the claim, also when the answer cannot
    /// be written, so its sender reads the message as lost (X5).
    fn answer(self: *Inbox, seq: Core.Seq, text: []const u8) void {
        self.publish(seq, "answer", text) catch {};
        self.drop(seq);
    }

    /// Deletes claimed message `seq` and gives its slot back, so the owner can still release (X4).
    fn drop(self: *Inbox, seq: Core.Seq) void {
        defer self.giveUp();
        var buffer: [32]u8 = undefined;
        self.dir.deleteFile(self.io, name(&buffer, seq, "claimed")) catch {};
    }

    /// Writes `<seq>.<kind>` through a temporary file and a rename, so a reader sees it whole.
    fn publish(self: *Inbox, seq: Core.Seq, kind: []const u8, data: []const u8) Error!void {
        // The rename's target differs from the temporary file.
        std.debug.assert(kind.len > 0);
        std.debug.assert(!std.mem.eql(u8, kind, "tmp"));
        var tmp: [32]u8 = undefined;
        var final: [32]u8 = undefined;
        const tmp_name = name(&tmp, seq, "tmp");
        self.dir.writeFile(
            self.io,
            .{ .sub_path = tmp_name, .data = data },
        ) catch return error.Unavailable;
        self.dir.rename(
            tmp_name,
            self.dir,
            name(&final, seq, kind),
            self.io,
        ) catch return error.Unavailable;
    }

    fn unclaimed(self: *Inbox) Error!u32 {
        var seqs: std.ArrayList(Core.Seq) = .empty;
        defer seqs.deinit(self.gpa);
        try self.list(&seqs);
        return @intCast(seqs.items.len);
    }

    /// The seqs of the queued messages, in directory order.
    fn list(self: *Inbox, seqs: *std.ArrayList(Core.Seq)) Error!void {
        var it = self.dir.iterate();
        while (it.next(self.io) catch return error.Unavailable) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".msg")) continue;
            const seq = std.fmt.parseInt(
                Core.Seq,
                entry.name[0 .. entry.name.len - 4],
                10,
            ) catch continue;
            try seqs.append(self.gpa, seq);
        }
    }
};

fn name(buffer: *[32]u8, seq: Core.Seq, kind: []const u8) []const u8 {
    // A seq has at most 20 digits, so a kind of up to 11 bytes fits the buffer.
    std.debug.assert(kind.len > 0);
    std.debug.assert(kind.len <= 11);
    return std.fmt.bufPrint(buffer, "{d}.{s}", .{ seq, kind }) catch unreachable;
}

/// Runs one message's command and returns its answer.
fn answerFor(
    e: *engine.Engine,
    state: *Core.State,
    agents: ?*Tree,
    command: []const u8,
) error{OutOfMemory}![]const u8 {
    const Head = struct { type: core.json.String, request_id: ?core.json.String = null };
    var buffer: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buffer);
    const head = core.json.parse(Head, fba.allocator(), command) catch return "invalid-command";
    const Type = enum { send, steer, cancel, replace, move, agent };
    const kind = std.meta.stringToEnum(Type, head.type.value) orelse return "invalid-command";
    if (kind == .agent) {
        _ = Core.step(state, .{ .handle = .{ .own = false, .known = false } });
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const Agent = struct { agent: core.json.Uint(
            u32,
        ), text: core.json.String, steer: bool = false };
        const message = core.json.parse(
            Agent,
            arena.allocator(),
            command,
        ) catch return "invalid-command";
        const t = agents orelse return "unknown-agent";
        const refusal = try t.message(
            message.agent.value,
            message.text.value,
            message.steer,
        ) orelse return "sent";
        return switch (refusal) {
            .unknown, .self => "unknown-agent",
            .closing => "closing",
            .unread_full => "unread-full",
            else => "refused",
        };
    }
    // X6: a send that names a request the session holds is answered with it.
    const known = kind == .send and head.request_id != null and e.knows(head.request_id.?.value);
    if (Core.step(
        state,
        .{ .handle = .{ .own = false, .known = known } },
    ) == .existing) return "existing";
    e.command(command) catch |err| return switch (err) {
        error.QueueFull => "queue-full",
        error.NotQueued => "not-queued",
        error.NotRunning => "not-running",
        error.Conflict => "conflict",
        error.Busy => "busy",
        error.OutOfMemory => "out-of-memory",
        else => "invalid-command",
    };
    return switch (kind) {
        // A send with `steer` is steered into the running turn, or queued without one.
        .send => for (e.requests.items) |request| {
            if (std.mem.eql(
                u8,
                request.id,
                head.request_id.?.value,
            )) break if (request.state == .steered) "steered" else "queued";
        } else "queued",
        .steer => "steered",
        .cancel => "cancelled",
        .replace => "replaced",
        .move => "moved",
        .agent => unreachable,
    };
}

const testing = std.testing;

/// An engine whose operations and events go nowhere: the inbox tests only send it commands.
fn quietEngine() !*engine.Engine {
    const ignore = struct {
        fn op(_: ?*anyopaque, _: *const engine.OpHeader, _: []const u8) void {}
        fn emit(_: ?*anyopaque, _: []const u8) void {}
    };
    return engine.Engine.open(
        testing.allocator,
        .{},
        .{ .ctx = null, .op = ignore.op, .emit = ignore.emit },
    );
}

test "a sender's message reaches the owner, which answers it once and then releases" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer owner.close();
    var sender: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer sender.close();
    const e = try quietEngine();
    defer e.close();

    try testing.expectEqual(Core.Plan.own, try owner.tryLease());
    owner.ownServed(false);
    // X1: the lease is one process's at a time.
    try testing.expectEqual(Core.Plan.none, try sender.tryLease());
    try testing.expectEqual(
        Core.Plan.enqueue,
        try sender.queue("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"hi\"}"),
    );
    try testing.expectEqual(@as(?[]u8, null), try sender.poll());
    // X4: a queued message keeps the lease.
    try testing.expect(!try owner.release());
    try testing.expectEqual(1, try owner.serve(e, false));
    try testing.expect(e.knows("r1"));
    const answer = (try sender.poll()).?;
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("queued", answer);
    // X2: the answered message is gone, so nothing is served twice.
    try testing.expectEqual(0, try owner.serve(e, false));
    try testing.expect(try owner.release());
    // The released lease is free for the next process.
    var next: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer next.close();
    try testing.expectEqual(Core.Plan.own, try next.tryLease());
}

test "a sender withdraws its message from a stopped owner, or reads a claimed one as lost" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const command = "{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"hi\"}";
    for ([_]bool{ false, true }) |claimed| {
        var owner: Inbox = try .open(
            testing.allocator,
            testing.io,
            tmp.dir,
            if (claimed) "lost" else "free",
        );
        var sender: Inbox = try .open(
            testing.allocator,
            testing.io,
            tmp.dir,
            if (claimed) "lost" else "free",
        );
        defer sender.close();
        _ = try owner.tryLease();
        _ = try sender.queue(command);
        // The owner claims the message, then stops without an answer, as a crash does.
        if (claimed) {
            var seqs: std.ArrayList(Core.Seq) = .empty;
            defer seqs.deinit(testing.allocator);
            try owner.list(&seqs);
            try testing.expectEqual(@as(?Core.Seq, 1), try owner.claim(&seqs));
        }
        owner.close();
        try testing.expectEqual(@as(?[]u8, null), try sender.poll());
        try testing.expectEqual(
            @as(Core.Plan, if (claimed) .lost else .withdraw),
            try sender.tryLease(),
        );
        // X2: a withdrawn message is out of the inbox, and a claimed one stays the claimer's.
        try testing.expectEqual(@as(u32, 0), try sender.unclaimed());
    }
}

test "a sender whose message was answered after its last poll reads the answer, not a loss" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer owner.close();
    var sender: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer sender.close();
    const e = try quietEngine();
    defer e.close();
    _ = try owner.tryLease();
    owner.ownServed(false);
    _ = try sender.queue("{\"type\":\"send\",\"request_id\":\"r1\",\"text\":\"hi\"}");
    try testing.expectEqual(@as(?[]u8, null), try sender.poll());
    // The owner answers and releases between the sender's poll and its next try of the lease.
    try testing.expectEqual(1, try owner.serve(e, false));
    try testing.expect(try owner.release());
    // X5: no owner crashed, so the message is not lost.
    try testing.expectEqual(Core.Plan.none, try sender.tryLease());
    const answer = (try sender.poll()).?;
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("queued", answer);
}

test "a send past the inbox limit is refused with inbox-full" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer owner.close();
    _ = try owner.tryLease();
    // X7: a limit of two, so the third sender is refused.
    for (0..3) |i| {
        var sender: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
        defer sender.close();
        sender.state.limit = 2;
        try testing.expectEqual(
            @as(Core.Plan, if (i < 2) .enqueue else .inbox_full),
            try sender.queue("{}"),
        );
    }
}

test "an agent message to an owner without a tree is refused and never reaches the root engine" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
    defer owner.close();
    const e = try quietEngine();
    defer e.close();

    _ = try owner.tryLease();
    owner.ownServed(false);
    const messages = [_][2][]const u8{
        .{
            "{\"type\":\"agent\",\"agent\":1,\"text\":\"hi\",\"request_id\":\"r1\"}",
            "unknown-agent",
        },
        .{ "{\"type\":\"agent\",\"agent\":\"one\",\"text\":\"hi\"}", "invalid-command" },
    };
    for (messages) |message| {
        var sender: Inbox = try .open(testing.allocator, testing.io, tmp.dir, "s1");
        defer sender.close();
        try testing.expectEqual(Core.Plan.enqueue, try sender.queue(message[0]));
        try testing.expectEqual(1, try owner.serve(e, false));
        const answer = (try sender.poll()).?;
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings(message[1], answer);
    }
    // The tree owns agent messages, so the root engine never queues one as a send.
    try testing.expect(!e.knows("r1"));
}
