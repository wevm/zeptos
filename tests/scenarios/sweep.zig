//! The crash sweep: a shared scenario runs once without a fault, and then once for each append
//! to its store and each way that append can end. The process dies at that append, a session
//! opens on the same store, and the scenario's steps go on. `scenarios.zig` runs it with
//! `ZEPTOS_SCENARIO_SWEEP=I/N`, over every Nth crash from the Ith.
//!
//! A crash at an append leaves the append lost or landed. `bindings/zig/sim/store.zig` shows that the
//! native file keeps the same contract at every file operation of an append, so these two ends
//! stand for them. From the crash on, the store refuses every append until the next session
//! opens, as a dead process sends none. No crash cuts an inbox row, since a sender writes those
//! too and `bindings/zig/sim/inbox_log.zig` crashes at each of them. The next session waits until the dead
//! one's lease ends, and a sender keeps waiting for its answer, as a second process does.
//!
//! A scenario that plants a failed append crashes after it, so its session starts three times. A
//! scenario whose store never takes an append again is left out, and so is one whose turn a sixth
//! crash in a row ends.
//!
//! Each run with a crash passes midnight once its first session is open (`tests/midnight.zig`), so
//! it and the run without a crash name different dates to the model.
//!
//! The host then does what a client does after a restart: it sends each request again under its
//! id, since a request whose record was lost ran nothing, and goes on with the step that failed.
//!
//! Checks, against the run without a crash:
//! - **At most once (J4).** No Bash command and no host tool runs more often. Commands count by
//!   their text, so each call of a script that starts several needs a text of its own.
//! - **Every request ends (J8).** Each `wait` returns, with the same status and message.
//! - **Stored replies replay (J5).** The model reads the same requests in the same order. A
//!   request may arrive twice in a row, since a call without a stored reply goes out again.
//! - **No prompt is lost or doubled (Q4, J16).** Some request holds each prompt that one held
//!   without the crash, and no request holds it more often.
//! - **The end is stored (J7).** A session opened once more on the store has no request left to
//!   run and sends no request.
//!
//! Named normalizations:
//! - The date of the run reads `<date>`, whichever side of midnight a session opened on.
//! - A result that says the call was interrupted equals any result. So does everything the host
//!   says in a request that holds one, since a call that did not run changes what later calls see
//!   and which hooks run. The prompts in it are still counted.
//! - A scenario with steers, cancels, compactions, agents or background commands races, so only its
//!   commands, its prompts, its tool results, and that each request ends are compared. The model
//!   reads one result for each call. It is the one without the crash, except where tools report
//!   agents or the starts of a hand.
//! - A hook that is asked again, since the record of its answer was lost, answers as the first time.
//! - An interrupted result can be too short to start the compaction that the whole result starts, so
//!   in a session that compacts by itself the comparison of requests ends there.
//! - A model that reads an interrupted call may need one more reply than the script holds. The run
//!   may then end with the mock's refusal.
//! - A request whose finished record landed without its last event reports that its outcome was
//!   lost, which equals any outcome. No record holds the text of some failures, so a failed turn may
//!   then report a call without a reply.
//! - A process keeps in memory what each file held when the model read it, so after a restart a Write
//!   over a file asks for a Read first. That answer equals any result, as an interrupted one does.
//!   An Edit applies, and its result leaves out the note that the model knows the file. Only that
//!   note may be missing, and a note that the run without a crash lacks is a difference.
//! - Token counts are not compared, since a turn counts the calls of its own process. Neither is
//!   Codex's `turn_id`, which counts the turns of a process, nor the id of a cell, since a process
//!   counts on from the ids that the history names.
const std = @import("std");
const zeptos = @import("zeptos");

const Store = zeptos.store.Store;
const Value = std.json.Value;

/// Where the process dies.
pub const Cut = struct {
    /// The append, counted from 0 over every scope.
    at: u32,
    /// The append's rows reach the store, and its answer does not reach the process.
    landed: bool,
};

/// What one run did, and the store that kills it.
pub const Probe = struct {
    arena: std.mem.Allocator,
    inner: Store,
    io: std.Io,
    cut: ?Cut = null,
    dead: bool = false,
    crashed: bool = false,
    /// The scenario counts the processes that its turn stopped.
    counts: bool = false,
    appends: u32 = 0,
    /// The last append that the store itself refused, as a scenario with `storeFails` plants.
    refused: ?u32 = null,
    /// The scope of the append that the process died at.
    scope: []const u8 = "",
    mutex: std.Io.Mutex = .init,
    /// How often each host tool call ran, by its name and input.
    tools: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// Filled when the run ends.
    commands: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// The scenario's prompts, by their JSON text.
    prompts: []const []const u8 = &.{},
    /// Steers or agents make the order of requests a race, so a crash may change it.
    raced: bool = false,
    /// Tools report agents that a crash cut or the starts of a hand, which a restart changes.
    live: bool = false,
    /// The session compacts by itself once its history is long enough.
    compacts: bool = false,
    requests: []const Value = &.{},
    results: []const Value = &.{},

    pub fn store(p: *Probe) Store {
        return .{ .ctx = p, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const p: *Probe = @ptrCast(@alignCast(ctx.?));
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (std.mem.startsWith(u8, scope, "inbox/")) {
            // A process that sends a message lives on, and a dead owner cannot release its lease.
            // The next owner then waits for the lease's end, so only a scenario that counts crashes
            // refuses the release.
            if (p.dead and p.counts) for (rows) |row|
                if (std.mem.startsWith(u8, row, "{\"lease\":")) return error.Unavailable;
            return p.inner.append(p.inner.ctx, scope, expected, rows);
        }
        if (p.dead) return error.Unavailable;
        const index = p.appends;
        p.appends += 1;
        const at = if (p.cut) |cut| cut.at else index +| 1;
        if (p.crashed or index != at)
            return p.inner.append(p.inner.ctx, scope, expected, rows) catch |err| {
                p.refused = index;
                return err;
            };
        p.dead = true;
        p.crashed = true;
        p.scope = try p.arena.dupe(u8, scope);
        if (p.cut.?.landed) try p.inner.append(p.inner.ctx, scope, expected, rows);
        return error.Unavailable;
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) Store.Error![]const []const u8 {
        const p: *Probe = @ptrCast(@alignCast(ctx.?));
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        const rows = try p.inner.read(p.inner.ctx, scope, from, limit, arena);
        const copies = try arena.alloc([]const u8, rows.len);
        for (rows, copies) |row, *copy| copy.* = try arena.dupe(u8, row);
        return copies;
    }

    /// The next request to compare with `request`. A planted failure that lost a reply sent its
    /// request again, and the crash may have come before that, so such a repeat need not arrive.
    fn pastRepeats(p: *const Probe, from: u32, request: Value) u32 {
        std.debug.assert(from <= p.requests.len);
        if (p.refused == null) return from;
        var next = from;
        while (next > 0 and next < p.requests.len) : (next += 1) {
            if (same(p.requests[next], request) or
                !same(p.requests[next], p.requests[next - 1])) break;
        }
        std.debug.assert(next <= p.requests.len);
        return next;
    }

    pub fn ran(p: *Probe, name: []const u8, input: []const u8) error{OutOfMemory}!void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        try count(p.arena, &p.tools, try p.arena.print("{s} {s}", .{ name, input }));
    }
};

/// `command` without the random name of the shell's directory (`/sh-` and 16 hex digits).
pub fn plain(arena: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]const u8 {
    const key = "/sh-";
    var out: std.ArrayList(u8) = .empty;
    var rest = command;
    while (std.mem.indexOf(u8, rest, key)) |at| {
        const start = at + key.len;
        const digits = std.mem.indexOfNonePos(u8, rest, start, "0123456789abcdef") orelse rest.len;
        try out.appendSlice(arena, rest[0..start]);
        if (digits - start != 16) try out.appendSlice(arena, rest[start..digits]);
        rest = rest[digits..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

pub fn count(
    arena: std.mem.Allocator,
    map: *std.StringArrayHashMapUnmanaged(u32),
    key: []const u8,
) error{OutOfMemory}!void {
    const slot = try map.getOrPut(arena, key);
    slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
    std.debug.assert(slot.value_ptr.* > 0);
}

/// The first difference between `whole`, the run without a crash, and `cut`, or null.
pub fn differs(arena: std.mem.Allocator, whole: *const Probe, cut: *const Probe) !?[]const u8 {
    for (cut.tools.keys(), cut.tools.values()) |name, n| {
        const once = whole.tools.get(name) orelse 0;
        if (n > once) return try moreOften(arena, name, n, once);
    }
    // A command that its cell's timer stops before it starts can start in the next process.
    for (cut.commands.keys(), cut.commands.values()) |name, n| {
        const once = whole.commands.get(name) orelse 1;
        if (n > once) return try moreOften(arena, name, n, once);
    }
    const ended = try answered(arena, whole);
    const now = try answered(arena, cut);
    if (ended.len != now.len) return try arena.print(
        "{d} results, {d} without the crash",
        .{ now.len, ended.len },
    );
    for (ended, now, 0..) |a, b, i| {
        if (if (whole.raced) sameEnd(a, b) else sameResult(a, b)) continue;
        return try arena.print(
            "result {d} is {s}, {s} without the crash",
            .{ i, clip(try text(arena, b)), clip(try text(arena, a)) },
        );
    }
    for (whole.prompts) |prompt| {
        const once = try mostOf(arena, whole.requests, prompt);
        const most = try mostOf(arena, cut.requests, prompt);
        // A prompt that the full queue refused can have room in the next process.
        if (most > @max(once, 1)) return try arena.print(
            "a request holds {s} {d} times, {d} without the crash",
            .{ clip(prompt), most, once },
        );
        if (once > 0 and most == 0) return try arena.print("no request holds {s}", .{clip(prompt)});
    }
    if (whole.raced) return changedResult(arena, whole, cut);
    var next: u32 = 0;
    for (cut.requests, 0..) |request, i| {
        next = whole.pastRepeats(next, request);
        if (next < whole.requests.len and same(whole.requests[next], request)) {
            next += 1;
            continue;
        }
        // The model read of an interrupted call past the script's end.
        if (next == whole.requests.len and holdsInterrupted(request)) continue;
        // Sent again after the crash, with the reply it had or none.
        const again = for (whole.requests[0..next]) |earlier| {
            if (same(earlier, request)) break true;
        } else false;
        // The interrupted text is short, so history may stay below the size that compacts it.
        if (!again and whole.compacts and holdsInterrupted(request)) return null;
        if (!again) return try arena.print("request {d} differs from request {d}: {s}", .{
            i,
            next,
            try difference(arena, whole.requests[@min(next, whole.requests.len - 1)], request),
        });
    }
    next = whole.pastRepeats(next, .null);
    if (next < whole.requests.len) return try arena.print(
        "{d} of {d} requests arrived",
        .{ next, whole.requests.len },
    );
    return null;
}

/// The texts that a run's requests give as the result of each tool call, by the call's id.
const Told = std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void));

/// What the model reads wrong of a call in a scenario whose requests race, or null. It reads one
/// result for a call, the same in each later request. Unless tools report live state, that is the
/// result without the crash, or the text of an interrupted call.
fn changedResult(arena: std.mem.Allocator, whole: *const Probe, cut: *const Probe) !?[]const u8 {
    const before = try told(arena, whole.requests);
    const now = try told(arena, cut.requests);
    for (now.keys(), now.values()) |id, texts| {
        const known = before.get(id) orelse continue;
        std.debug.assert(texts.count() > 0);
        // Two sessions of one scenario may use one id.
        if (texts.count() > known.count()) return try arena.print(
            "call {s} has {d} results, {d} without the crash: {s} | {s}",
            .{ id, texts.count(), known.count(), clip(texts.keys()[0]), clip(texts.keys()[1]) },
        );
        if (whole.live) continue;
        for (texts.keys()) |t| {
            if (isInterrupted(.{ .string = t })) continue;
            for (known.keys()) |k| {
                if (sameText(k, t)) break;
            } else return try arena.print(
                "call {s} returned {s}, {s} without the crash",
                .{ id, clip(t), clip(known.keys()[0]) },
            );
        }
    }
    return null;
}

/// The results in `requests`, in any protocol.
fn told(arena: std.mem.Allocator, requests: []const Value) !Told {
    var out: Told = .empty;
    var stack: std.ArrayList(Value) = .empty;
    try stack.appendSlice(arena, requests);
    while (stack.pop()) |value| switch (value) {
        .array => |items| try stack.appendSlice(arena, items.items),
        .object => |o| {
            try stack.appendSlice(arena, o.values());
            const result = o.get("content") orelse o.get("output") orelse o.get("result") orelse
                continue;
            const id = for ([_][]const u8{ "tool_use_id", "call_id", "tool_call_id" }) |key| {
                if (o.get(key)) |id| if (id == .string) break id.string;
            } else continue;
            const slot = try out.getOrPutValue(arena, id, .empty);
            try slot.value_ptr.put(arena, try text(arena, result), {});
        },
        else => {},
    };
    return out;
}

/// The results to compare. A queue that was full may have room in the next process. In a race only
/// those of requests count, since a compaction that fails without the crash can pass there.
fn answered(arena: std.mem.Allocator, probe: *const Probe) ![]const Value {
    var kept: std.ArrayList(Value) = .empty;
    for (probe.results) |result| {
        if (result.object.get("requestId") == null) {
            if (probe.raced) continue;
            const e = result.object.get("error") orelse .null;
            if (e == .string and std.mem.eql(u8, e.string, "QueueFull")) continue;
        }
        try kept.append(arena, result);
    }
    return kept.items;
}

fn moreOften(arena: std.mem.Allocator, name: []const u8, n: u32, once: u32) ![]const u8 {
    std.debug.assert(n > once);
    // A command starts with the workspace's own lines, so its end names it.
    const end = name[name.len -| 300..];
    return arena.print("{s} ran {d} times, {d} without the crash", .{ end, n, once });
}

fn clip(s: []const u8) []const u8 {
    return s[0..@min(s.len, 300)];
}

fn text(arena: std.mem.Allocator, value: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// The error of a request whose finished record landed and whose last event did not. The session
/// knows that it ended and not how (`store-fails-log-lost-end`).
const lost_end = "the event log lost the outcome of this request";

/// The mock's answer to one request more than its script holds, as after an interrupted call, which
/// a script cannot foresee.
const script_ended = "no recorded exchange for request";

/// What the engine reports of a failure that no record explains.
const unexplained = "the turn ended before this model call replied";

/// Whether `b` is the end of the same request as `a`, with its text lost or replaced by the mock's.
fn lostText(a: Value, b: Value) bool {
    const e = b.object.get("error") orelse return false;
    const id = b.object.get("requestId") orelse return false;
    if (e != .string or !same(a.object.get("requestId") orelse return false, id)) return false;
    if (std.mem.eql(u8, e.string, lost_end)) return true;
    if (std.mem.indexOf(u8, e.string, script_ended) != null) return true;
    if (!same(a.object.get("status") orelse .null, .{ .string = "failed" })) return false;
    return std.mem.eql(u8, e.string, unexplained);
}

/// Two `wait` outcomes agree in what they say of the request, without its token counts.
fn sameResult(a: Value, b: Value) bool {
    if (lostText(a, b)) return true;
    for ([_][]const u8{ "requestId", "status", "message", "output", "error", "steered" }) |key| {
        const x = a.object.get(key) orelse .null;
        const y = b.object.get(key) orelse .null;
        if (!same(x, y)) return false;
    }
    return true;
}

/// Text that a crash puts in place of a result, whose own text is then unknown.
const interrupted = [_][]const u8{
    "File has not been read yet",
    "so its outcome is unknown",
    "was lost when the host restarted",
};

fn isInterrupted(value: Value) bool {
    if (value != .string) return false;
    for (interrupted) |mark| if (std.mem.indexOf(u8, value.string, mark) != null) return true;
    return false;
}

/// The most times one request holds `prompt`.
fn mostOf(arena: std.mem.Allocator, requests: []const Value, prompt: []const u8) !u32 {
    std.debug.assert(prompt.len > 2);
    var most: u32 = 0;
    for (requests) |request| {
        const n: u32 = @intCast(std.mem.count(u8, try text(arena, request), prompt));
        most = @max(most, n);
    }
    return most;
}

/// Whether a request ended, and the same request did.
fn sameEnd(a: Value, b: Value) bool {
    const id = a.object.get("requestId") orelse return true;
    const status = b.object.get("status") orelse return false;
    if (status == .string and std.mem.eql(u8, status.string, "running")) return false;
    return same(id, b.object.get("requestId") orelse return false);
}

fn same(a: Value, b: Value) bool {
    return parts(a, b) == null;
}

/// Whether two strings agree outside the numbers of turns and cells that they name, and the note
/// that only `a`, the text without the crash, may hold.
fn sameText(a: []const u8, b: []const u8) bool {
    return sameOutside(a, b, "\"turn_id\":\"", "\"") or
        sameOutside(a, b, "Script running with cell ID ", "\n") or
        lostNote(a, b);
}

/// What an Edit says of a file whose text the process knows that the model read.
const file_state = " (file state is current in your context \u{2014} no need to Read it back)";

/// Whether `b` is `a` without its note on the file's state.
fn lostNote(a: []const u8, b: []const u8) bool {
    const at = std.mem.indexOf(u8, a, file_state) orelse return false;
    if (b.len != a.len - file_state.len) return false;
    return std.mem.eql(u8, a[0..at], b[0..at]) and
        std.mem.eql(u8, a[at + file_state.len ..], b[at..]);
}

/// Whether two strings agree outside the texts from `key` to `close`.
fn sameOutside(a: []const u8, b: []const u8, key: []const u8, close: []const u8) bool {
    std.debug.assert(key.len > 0);
    std.debug.assert(close.len > 0);
    var x = a;
    var y = b;
    while (std.mem.indexOf(u8, x, key)) |at| {
        const end = at + key.len;
        if (y.len < end or !std.mem.eql(u8, x[0..end], y[0..end])) return false;
        x = x[std.mem.indexOfPos(u8, x, end, close) orelse x.len ..];
        y = y[std.mem.indexOfPos(u8, y, end, close) orelse y.len ..];
    }
    return std.mem.eql(u8, x, y);
}

/// Whether an object is what the host says to the model in some protocol: a tool's result, or a
/// message that is not the model's.
fn isHostText(o: std.json.ObjectMap) bool {
    if (o.get("role")) |role| if (role == .string and !std.mem.eql(u8, role.string, "assistant"))
        return true;
    const kind = o.get("type") orelse return false;
    if (kind != .string) return false;
    // An Interactions `model_output` step is the model's own.
    return std.mem.eql(u8, kind.string, "tool_result") or
        std.mem.eql(u8, kind.string, "function_result") or
        std.mem.eql(u8, kind.string, "user_input") or
        std.mem.endsWith(u8, kind.string, "_call_output");
}

/// The first two values where `b` differs from `a`, or null. Once `b` holds an interrupted result,
/// only what the model said is compared, since the host's texts follow from what each call did. The
/// walk keeps its own stack.
fn parts(a: Value, b: Value) ?[2]Value {
    const loose = holdsInterrupted(b);
    var stack: [8192][2]Value = undefined;
    stack[0] = .{ a, b };
    var len: u32 = 1;
    while (len > 0) {
        len -= 1;
        const x, const y = stack[len];
        if (isInterrupted(y)) continue;
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return .{ x, y };
        const from = len;
        switch (x) {
            .array => |items| {
                var i = nextOf(items.items, 0, loose);
                var j = nextOf(y.array.items, 0, loose);
                while (i < items.items.len and j < y.array.items.len) : (len += 1) {
                    if (len == stack.len) return .{ x, y };
                    stack[len] = .{ items.items[i], y.array.items[j] };
                    i = nextOf(items.items, i + 1, loose);
                    j = nextOf(y.array.items, j + 1, loose);
                }
                if (i < items.items.len or j < y.array.items.len) return .{ x, y };
            },
            .object => |o| {
                if (o.count() != y.object.count()) return .{ x, y };
                if (len + o.count() > stack.len) return .{ x, y };
                for (o.keys(), o.values()) |key, value| {
                    stack[len] = .{ value, y.object.get(key) orelse return .{ x, y } };
                    len += 1;
                }
            },
            .string => |s| if (!sameText(s, y.string)) return .{ x, y },
            .number_string => |s| if (!std.mem.eql(u8, s, y.number_string)) return .{ x, y },
            .integer => |n| if (n != y.integer) return .{ x, y },
            .float => |n| if (n != y.float) return .{ x, y },
            .bool => |n| if (n != y.bool) return .{ x, y },
            .null => {},
        }
        // The last pushed is the next read, so the walk meets the first difference first.
        std.mem.reverse([2]Value, stack[from..len]);
    }
    return null;
}

/// The index of the first item from `at` on to compare, or the length.
fn nextOf(items: []const Value, at: usize, loose: bool) usize {
    var i = at;
    while (i < items.len) : (i += 1)
        if (!loose or items[i] != .object or !isHostText(items[i].object)) return i;
    return items.len;
}

fn holdsInterrupted(value: Value) bool {
    var stack: [8192]Value = undefined;
    stack[0] = value;
    var len: u32 = 1;
    while (len > 0) {
        len -= 1;
        const next: []const Value = switch (stack[len]) {
            .array => |items| items.items,
            .object => |o| o.values(),
            .string => if (isInterrupted(stack[len])) return true else continue,
            else => continue,
        };
        std.debug.assert(len + next.len <= stack.len);
        @memcpy(stack[len..][0..next.len], next);
        len += @intCast(next.len);
    }
    return false;
}

/// Where two requests part, from a little before their first different byte.
fn difference(arena: std.mem.Allocator, a: Value, b: Value) ![]const u8 {
    const x, const y = parts(a, b) orelse return "they are the same";
    const was = try text(arena, x);
    const now = try text(arena, y);
    const at = (std.mem.indexOfDiff(u8, was, now) orelse 0) -| 60;
    return arena.print("{s} ... without the crash {s}", .{ clip(now[at..]), clip(was[at..]) });
}
