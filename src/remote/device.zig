//! One device's side of a session it shares through a remote store: the rows of its pending list
//! and of the session's inbox, over the decisions of `core.follow` (`specs/009-follow`, F1 to F10).
//! The host reads rows into it, asks for the next step, and carries out the plan on its stores.
//!
//! The pending list is the scope `pending/<session>` of the device's own store. A row is one JSON
//! object:
//!
//! - `{"add":COMMAND}`: the user sent COMMAND, an engine `send`. Its id is its row's position plus
//!   one, so ids follow the order in which the device's processes wrote them. `"tried":true`
//!   beside it says that the process sends it at once.
//! - `{"try":ID}`: the device is about to send an input for the first time, or to admit it as the
//!   brain. An input without this row or `tried` cannot run yet, so a refusal ends it (F7).
//! - `{"drop":ID}` and `{"refuse":ID,"code":WORD}`: the input left the list, done or refused.
//!   `"code":"withdrawn"` says that the user took it back before any attempt.
//!   `"empty":true` on either marks that nothing waits after it, so a reader may start there.
//!
//! An input's files travel ahead of it, from the device's store to the remote one (`files.zig`).
//! The device plans an `upload` for each before the first attempt, so a `try` row also says that
//! the server holds them (F10).
//!
//! One process of a device syncs at a time, under a lease in the device's store. The others read
//! the same rows, add inputs, and take back those that no attempt marked. A process that takes over
//! starts a new `Device`, which is a restart to the core.
//!
//! Bounds: at most `core.follow.max_pending` inputs of `rules.max_append_bytes` each, and the inbox
//! bounds of `src/inbox/log.zig`.
const std = @import("std");
const core = @import("core");
const inbox = @import("inbox");
const files = @import("files.zig");
const rules = @import("rules.zig");

const follow = core.follow;
const json = core.json;
const assert = std.debug.assert;

pub const Id = follow.Id;

/// An input of the pending list, whose strings are owned.
const Input = struct {
    id: Id,
    request: []u8,
    command: []u8,
    tried: bool,
    /// The files it names, of which the server holds the first `held`.
    files: []files.File,
    held: u32 = 0,
};

const PendingRow = struct {
    add: json.Raw = .{},
    tried: bool = false,
    @"try": ?json.Uint(Id) = null,
    drop: ?json.Uint(Id) = null,
    refuse: ?json.Uint(Id) = null,
    code: ?json.String = null,
    empty: bool = false,
};
const Named = struct { request_id: ?json.String = null };
const MessageRow = struct { msg: ?Named = null };
const LogRow = struct { request_id: ?json.String = null, payload: ?Named = null };

/// What the host does next. The caller frees `text`.
pub const Plan = struct {
    kind: Kind = .none,
    /// The input that `send`, `admit`, `drop`, and `refuse` name.
    id: Id = 0,
    /// The rows to skip for `copy`, the position to read from for `read`, and the rows of the file
    /// for `upload`.
    value: u32 = 0,
    /// The inbox row of `send`, the command of `admit`, the pending row of `drop`, `refuse`, and
    /// `mark`, and the digest of `upload`.
    text: []u8 = &.{},

    pub const Kind = enum(u8) { none, send, admit, wake, drop, refuse, copy, read, mark, upload };
};

/// Whether a reader of the pending list may start at `row`.
pub fn isBase(gpa: std.mem.Allocator, row: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = json.parse(PendingRow, arena.allocator(), row) catch return false;
    return r.empty;
}

pub const Device = struct {
    gpa: std.mem.Allocator,
    state: follow.State,
    /// The session's inbox as this device reads it.
    log: inbox.Log,
    inbox_limit: u32,
    /// The pending list's rows read, the length the next append names.
    length: u32 = 0,
    inputs: std.ArrayList(Input) = .empty,
    way: ?inbox.Seq = null,
    /// The host read every row that an earlier process wrote, so this process sends each input it
    /// reads from here on first.
    started: bool = false,

    /// `me` names this process, `pending_limit` is `limits.pending`, and `inbox_limit` is
    /// `limits.inbox`.
    pub fn init(
        gpa: std.mem.Allocator,
        me: []const u8,
        limits: struct { pending: u32, inbox: u32 },
    ) error{OutOfMemory}!Device {
        assert(limits.pending > 0);
        assert(limits.pending <= follow.max_pending);
        return .{
            .gpa = gpa,
            .state = .{ .limit = limits.pending },
            .log = try .init(gpa, me, limits.inbox),
            .inbox_limit = limits.inbox,
        };
    }

    pub fn deinit(d: *Device) void {
        for (d.inputs.items) |input| d.freeInput(input);
        d.inputs.deinit(d.gpa);
        d.log.deinit();
    }

    fn freeInput(d: *Device, input: Input) void {
        d.gpa.free(input.request);
        d.gpa.free(input.command);
        d.gpa.free(input.files);
    }

    /// Starts the pending list at `position`, a row `isBase` accepts. Before any row.
    pub fn begin(d: *Device, position: u32) void {
        assert(d.length == 0);
        assert(d.inputs.items.len == 0);
        d.length = position;
    }

    /// The host read the stored list to its end.
    pub fn start(d: *Device) void {
        assert(!d.started);
        d.started = true;
    }

    /// What `add` answers: the row to append at `length`, which the caller frees, that the list is
    /// full (F8), or that it holds the command's request already.
    pub const Added = union(enum) { row: []u8, full, kept };

    /// The pending row that adds `command`. Fails for a command longer than a server takes. With
    /// `ready` the host sends it at once, so the row counts as its `mark`. One with files waits for
    /// them first.
    pub fn add(
        d: *const Device,
        command: []const u8,
        ready: bool,
    ) error{ OutOfMemory, TooLarge }!Added {
        // No server takes it, and each attempt would hold back the inputs after it.
        if (command.len > rules.max_append_bytes) return error.TooLarge;
        // Another process of the device may keep the same request first. A second input would
        // still run after a user took back the first.
        if (try d.holds(command)) return .kept;
        // The core forgets an input it refused, which waits here until its row lands. The row may
        // not land, since another process of the device may take the lease first.
        if (d.inputs.items.len >= d.state.limit) return .full;
        // The input joins the list once its row is read back, so the core only answers here.
        var state = d.state;
        switch (follow.step(&state, .{ .submit = d.length + 1 })) {
            .keep => {},
            else => return .full,
        }
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const bare = (try files.named(arena.allocator(), command)).len == 0;
        const end = if (ready and bare) ",\"tried\":true}" else "}";
        const row = try std.mem.concat(d.gpa, u8, &.{ "{\"add\":", command, end });
        assert(row.len > command.len);
        return .{ .row = row };
    }

    fn holds(d: *const Device, command: []const u8) error{OutOfMemory}!bool {
        if (d.inputs.items.len == 0) return false;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const head = json.parse(Named, arena.allocator(), command) catch return false;
        const request = head.request_id orelse return false;
        return d.named(request.value) != null;
    }

    /// Reads the pending row at position `length`. A row that does not read changes nothing.
    pub fn pending(d: *Device, row: []const u8) error{OutOfMemory}!void {
        assert(d.length < std.math.maxInt(u32));
        d.length += 1;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const r = json.parse(PendingRow, arena.allocator(), row) catch return;
        if (r.add.bytes.len > 0) return d.restore(arena.allocator(), r);
        if (r.@"try") |id| {
            const i = d.indexOf(id.value) orelse return;
            d.inputs.items[i].tried = true;
            // An earlier process sent it, which the core reads only from `restore`.
            if (!d.started) d.rebuild();
            return;
        }
        const gone = if (r.drop) |id| id.value else (r.refuse orelse return).value;
        const i = d.indexOf(gone) orelse return;
        _ = follow.step(&d.state, .{ .dropped = gone });
        // No attempt was under way, so the inputs after it keep what this process knows of them.
        _ = follow.step(&d.state, .{ .withdraw = gone });
        d.freeInput(d.inputs.orderedRemove(i));
        // Another process of the device settled the input, so this core never saw it end.
        for (d.state.pending()) |entry| if (entry.id == gone) return d.rebuild();
    }

    fn restore(d: *Device, arena: std.mem.Allocator, row: PendingRow) error{OutOfMemory}!void {
        const command = row.add.bytes;
        const head = json.parse(Named, arena, command) catch return;
        const request = (head.request_id orelse return).value;
        // Only a writer that skips `add` fills the list past its limit.
        if (d.state.count >= follow.max_pending) return;
        try d.inputs.ensureUnusedCapacity(d.gpa, 1);
        const name = try d.gpa.dupe(u8, request);
        errdefer d.gpa.free(name);
        const bytes = try d.gpa.dupe(u8, command);
        errdefer d.gpa.free(bytes);
        const named_files = try d.gpa.dupe(files.File, try files.named(arena, command));
        errdefer d.gpa.free(named_files);
        const id: Id = d.length;
        const fresh = !row.tried or d.started;
        _ = follow.step(&d.state, .{ .restore = .{ .id = id, .fresh = fresh } });
        d.inputs.appendAssumeCapacity(.{
            .id = id,
            .request = name,
            .command = bytes,
            .tried = row.tried,
            .files = named_files,
        });
        // An input that the core refused stays here until its row is read back.
        assert(d.inputs.items.len >= d.state.count);
    }

    /// Starts the core again on the inputs left, for a process that only reads the list.
    fn rebuild(d: *Device) void {
        var state: follow.State = .{
            .limit = d.state.limit,
            .holding = d.state.holding,
            .copied = d.state.copied,
        };
        for (d.inputs.items) |input|
            _ = follow.step(&state, .{ .restore = .{ .id = input.id, .fresh = !input.tried } });
        d.state = state;
        assert(d.state.count == d.inputs.items.len);
    }

    fn indexOf(d: *const Device, id: Id) ?u32 {
        for (d.inputs.items, 0..) |input, i| if (input.id == id) return @intCast(i);
        return null;
    }

    fn named(d: *const Device, request: []const u8) ?Id {
        for (d.inputs.items) |input| if (std.mem.eql(u8, input.request, request)) return input.id;
        return null;
    }

    /// Reads the inbox row at position `log.length`.
    pub fn ingest(d: *Device, row: []const u8) error{OutOfMemory}!void {
        try d.log.ingest(row);
        const seq: inbox.Seq = d.log.length;
        if (std.mem.startsWith(u8, row, "{\"msg\":")) try d.track(row, seq);
    }

    fn track(d: *Device, row: []const u8, seq: inbox.Seq) error{OutOfMemory}!void {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const r = json.parse(MessageRow, arena.allocator(), row) catch return;
        const request = ((r.msg orelse return).request_id orelse return).value;
        const id = d.named(request) orelse return;
        _ = follow.step(&d.state, .{ .sent = .{ .id = id, .seq = seq } });
        for (d.state.pending()) |entry| if (entry.id == id and entry.sent == seq) {
            // The brain on this device admitted the input before its message landed, so the device
            // waits for no answer to it, but may wait for one to the next input's message.
            if (entry.admitted) break;
            d.way = seq;
            // The log keeps the message this device waits for.
            d.log.mine = seq;
        };
    }

    fn find(d: *const Device, seq: inbox.Seq) ?@TypeOf(d.log.messages.items[0]) {
        for (d.log.messages.items) |m| if (m.seq == seq) return m;
        return null;
    }

    /// This device became the brain, or stopped being it.
    pub fn hold(d: *Device, holding: bool) void {
        _ = follow.step(&d.state, .{ .lease = .{ .holding = holding } });
        assert(d.state.holding == holding);
    }

    /// The brain on this device admitted its own input `id`.
    pub fn direct(d: *Device, id: Id) error{OutOfMemory}!Plan {
        return d.settle(follow.step(&d.state, .{ .direct = id }), "");
    }

    /// The server refused the append of input `id`'s message for good, or the brain on this
    /// device refused the input, with `code`. No step when an earlier message may have run it.
    pub fn deny(d: *Device, id: Id, code: []const u8) error{OutOfMemory}!Plan {
        return d.settle(follow.step(&d.state, .{ .denied = id }), code);
    }

    /// The row that takes back the input of `request`, or no step once an attempt to send it began.
    /// Any process of the device appends it at `length`, without the lease. The first attempt
    /// marks the input in this list before it leaves (`next`), so of the two rows only one lands
    /// there, and the other's writer reads it first.
    pub fn withdraw(d: *const Device, request: []const u8) error{OutOfMemory}!Plan {
        const id = d.named(request) orelse return .{};
        if (d.inputs.items[d.indexOf(id).?].tried) return .{};
        // The input leaves once its row is read back, so the core only answers here.
        var state = d.state;
        return d.settle(follow.step(&state, .{ .withdraw = id }), "withdrawn");
    }

    /// The device read `count` rows of the log from position `from`: `copy` those after `value`,
    /// `read` again from `value`, or nothing (F6).
    pub fn rows(d: *Device, from: u32, count: u32) Plan {
        return switch (follow.step(&d.state, .{ .rows = .{ .from = from, .count = count } })) {
            .copy => |copy| .{ .kind = .copy, .value = copy.skip },
            .read => |at| .{ .kind = .read, .value = at },
            else => .{},
        };
    }

    /// The device's copy of the log holds `length` rows.
    pub fn copied(d: *Device, length: u32) void {
        _ = follow.step(&d.state, .{ .copied = length });
        assert(d.state.copied >= length);
    }

    /// The copy holds `row`. Only a device with pending inputs needs to report one.
    pub fn show(d: *Device, row: []const u8) error{OutOfMemory}!Plan {
        if (d.inputs.items.len == 0) return .{};
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const r = json.parse(LogRow, arena.allocator(), row) catch return .{};
        // A steered prompt first appears on the running request, which names it in the payload.
        const steered = if (r.payload) |payload| payload.request_id else null;
        for ([_]?json.String{ r.request_id, steered }) |request| {
            const id = d.named((request orelse continue).value) orelse continue;
            return d.settle(follow.step(&d.state, .{ .shown = id }), "");
        }
        return .{};
    }

    /// The device's next step at `now`, once it read the inbox to its end. `current`: the copy
    /// holds every row of the log.
    pub fn next(d: *Device, now: u64, current: bool) error{OutOfMemory}!Plan {
        const holder = d.log.holder(now);
        const live = holder != .free;
        const answered = try d.answer(live);
        if (answered.kind != .none) return answered;
        var state = d.state;
        const plan = follow.step(&state, .{ .next = .{
            .unclaimed = d.log.unclaimed(),
            .limit = d.inbox_limit,
            .live = live,
            .cut = !live and d.log.lease != null and d.log.lease.?.until != 0,
            .current = current,
        } });
        // The device's store learns of the first attempt before the attempt can land.
        const first: ?Id = switch (plan) {
            .send, .admit => |id| if (d.inputs.items[d.indexOf(id).?].tried) null else id,
            else => null,
        };
        // F10: the server holds the input's files before its message can land.
        if (first) |id| if (d.nextFile(id)) |file| return .{
            .kind = .upload,
            .id = id,
            .value = file.rows(),
            .text = try d.gpa.dupe(u8, &file.sha256),
        };
        if (first) |id| return .{
            .kind = .mark,
            .id = id,
            .text = try d.gpa.print("{{\"try\":{d}}}", .{id}),
        };
        d.state = state;
        return switch (plan) {
            .send => |id| .{
                .kind = .send,
                .id = id,
                .text = try std.mem.concat(d.gpa, u8, &.{ "{\"msg\":", d.commandOf(id), "}" }),
            },
            .admit => |id| .{
                .kind = .admit,
                .id = id,
                .text = try d.gpa.dupe(u8, d.commandOf(id)),
            },
            .wake => .{ .kind = .wake },
            else => .{},
        };
    }

    /// The remote store holds the whole file that the last `upload` of input `id` named.
    pub fn uploaded(d: *Device, id: Id) void {
        const input = &d.inputs.items[d.indexOf(id) orelse return];
        assert(input.held < input.files.len);
        input.held += 1;
    }

    /// The first file of input `id` that the server may lack.
    fn nextFile(d: *const Device, id: Id) ?files.File {
        const input = d.inputs.items[d.indexOf(id).?];
        return if (input.held < input.files.len) input.files[input.held] else null;
    }

    fn commandOf(d: *const Device, id: Id) []const u8 {
        return d.inputs.items[d.indexOf(id).?].command;
    }

    /// Reports how the message on its way stands.
    fn answer(d: *Device, live: bool) error{OutOfMemory}!Plan {
        const way = d.way orelse return .{};
        const m = d.find(way) orelse return .{};
        var ended = false;
        const word: []const u8 = m.answer orelse "";
        const status: follow.Status = switch (m.status) {
            .queued => .queued,
            // Only a sender that gives up withdraws, and another process took the lease from the
            // claimer of a lost message, so the input goes again.
            .withdrawn, .lost => ended: {
                ended = true;
                break :ended .claimed;
            },
            .claimed => claimed: {
                // The claim is lost once the lease that wrote it ended.
                ended = !live;
                break :claimed .claimed;
            },
            .answered => if (admits(word)) .admitted else .refused,
        };
        if (ended or m.status == .answered) d.way = null;
        return d.settle(follow.step(&d.state, .{
            .message = .{ .seq = m.seq, .status = status, .ended = ended },
        }), word);
    }

    fn admits(word: []const u8) bool {
        const words = [_][]const u8{ "queued", "steered", "existing", "sent" };
        for (words) |w| if (std.mem.eql(u8, w, word)) return true;
        return false;
    }

    /// Whether an answer is one of the brain's kebab-case words.
    fn plain(word: []const u8) bool {
        for (word) |c| if (c != '-' and (c < 'a' or c > 'z')) return false;
        return word.len > 0;
    }

    /// The row of `drop`, `refuse`, or `mark` for the list as it stands, after another process's rows
    /// took its place. No step once the input left the list. An input kept meanwhile still waits, so
    /// the new row does not mark the list as empty.
    pub fn again(d: *const Device, row: []const u8) error{OutOfMemory}!Plan {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const r = json.parse(PendingRow, arena.allocator(), row) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        const id = if (r.@"try") |id| id.value else (r.drop orelse r.refuse.?).value;
        if (d.indexOf(id) == null) return .{};
        if (r.@"try" != null) return .{ .kind = .mark, .id = id, .text = try d.gpa.dupe(u8, row) };
        const code = if (r.code) |word| word.value else "";
        return d.settle(if (r.drop != null) .{ .drop = id } else .{ .refuse = id }, code);
    }

    /// Writes the row that ends an input.
    fn settle(d: *const Device, plan: follow.Plan, code: []const u8) error{OutOfMemory}!Plan {
        const kind: Plan.Kind, const id = switch (plan) {
            .drop => |id| .{ .drop, id },
            .refuse => |id| .{ .refuse, id },
            else => return .{},
        };
        assert(d.inputs.items.len > 0);
        const empty: []const u8 = if (d.inputs.items.len == 1) ",\"empty\":true" else "";
        const text = if (kind == .drop)
            try d.gpa.print("{{\"drop\":{d}{s}}}", .{ id, empty })
        else
            try d.gpa.print("{{\"refuse\":{d},\"code\":\"{s}\"{s}}}", .{
                id,
                if (plain(code)) code else "refused",
                empty,
            });
        return .{ .kind = kind, .id = id, .text = text };
    }
};
