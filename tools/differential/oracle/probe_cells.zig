//! The Code Mode cell loop, the arguments of its calls and the results of MCP tools, for the
//! differential calls. One call of `run` opens a loop, carries out a list of events, and prints what the
//! loop asked its host for and the state it left after each.
const std = @import("std");
const core = @import("core");
const cells = @import("cells");
const probe = @import("probe.zig");

const codemode = core.codemode;
const Kind = enum { run, wait, blocks, frame, nested_tool };

const Event = struct {
    do: []const u8,
    /// A call's index, or the operation an answer picks of those that are open.
    n: u32 = 0,
    name: []const u8 = "",
    call_id: []const u8 = "",
    input: []const u8 = "",
    now: u64 = 0,
    /// The answer for each kind of operation.
    status: u32 = 0,
    report: []const u8 = "",
    result: []const u8 = "",
    clock: []const u8 = "",
    cut: cells.Loop.Cut = .{ .id = 1, .call_id = "" },
    hand: []const u8 = "",
    key: []const u8 = "",
    value: []const u8 = "",
};

const Input = struct {
    a: []const u8 = "",
    b: []const u8 = "",
    yes: bool = false,
    also: bool = false,
    serial: u64 = 0,
    agents: bool = false,
    harness_tools: bool = true,
    host_names: []const []const u8 = &.{},
    host_servers: []const []const u8 = &.{},
    host_waits: []const []const u8 = &.{},
    all_tools: []const u8 = "",
    snapshots: bool = false,
    lost_below: u32 = 0,
    limit: u8 = 8,
    events: []const Event = &.{},
};

comptime {
    probe.exportAll(Kind, Input, handle);
}

const Op = struct { id: u64, kind: cells.Kind };

const Host = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    open: std.ArrayList(Op) = .empty,
    next: u64 = 1,
    loop: *cells.Loop = undefined,
    /// A nested call of this answer carried the cell's output.
    carried: bool = false,

    fn print(h: *Host, comptime format: []const u8, args: anytype) void {
        h.out.print(h.arena, format, args) catch @panic("memory");
    }

    fn send(ctx: *anyopaque, kind: cells.Kind, stream: u64, payload: []const u8) u64 {
        const h: *Host = @ptrCast(@alignCast(ctx));
        const id = h.next;
        h.next += 1;
        switch (kind) {
            .cancel => {
                h.print("cancel {d} as {d}\n", .{ stream, id });
                h.close(stream);
                return id;
            },
            .tool => {
                const output = if (h.loop.snapshots and !h.carried) h.loop.pendingOutput(@intCast(stream)) catch @panic("memory") else "";
                h.carried = true;
                h.print("tool {d} {d} {s} {s}\n", .{ id, stream, payload, output });
                probe.gpa.free(output);
            },
            .cell => h.print("cell {d} {s}\n", .{ id, payload }),
            .wait => h.print("timer {d} {s}\n", .{ id, payload }),
        }
        h.open.append(h.arena, .{ .id = id, .kind = kind }) catch @panic("memory");
        return id;
    }

    fn close(h: *Host, id: u64) void {
        for (h.open.items, 0..) |op, i| if (op.id == id) {
            _ = h.open.orderedRemove(i);
            return;
        };
    }

    fn result(ctx: *anyopaque, call: u16, ok: bool, out: []const u8) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.print("result {d} {} {s}\n", .{ call, ok, out });
    }

    fn started(ctx: *anyopaque, slot: u8, call: u16) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.print("started {d} {d}\n", .{ slot, call });
    }

    fn writes(ctx: *anyopaque, entries: []const cells.Stored) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.print("writes", .{});
        for (entries) |e| h.print(" {s}|{s}|{s}", .{ e.hand, e.key, e.value });
        h.print("\n", .{});
    }

    fn ended(ctx: *anyopaque, call: cells.Ended) void {
        const h: *Host = @ptrCast(@alignCast(ctx));
        h.print("ended {d} {s} {d} {s} {t} {s}\n", .{ call.op, call.call_id, call.n, call.name, call.status, call.result });
    }
};

fn handle(arena: std.mem.Allocator, kind: Kind, in: Input) !?[]const u8 {
    var message: []const u8 = "";
    switch (kind) {
        .run => return try run(arena, in),
        .wait => {
            const wait = codemode.parseWait(arena, in.a, &message) catch |err| return switch (err) {
                error.OutOfMemory => err,
                error.Refused => try arena.print("false {s}", .{message}),
            };
            return try arena.print("{d} {?d} {}", .{ wait.id, wait.yield_ms, wait.terminate });
        },
        .blocks => return try codemode.readBlocks(arena, in.a),
        .frame => {
            const form: cells.mcp_result.Form = if (in.yes) .claude else .codex;
            const framed = cells.mcp_result.frame(arena, form, in.b, in.a) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidResult => return cells.mcp_result.invalid_text,
            };
            return try arena.print("{} {s}", .{ framed.is_error, framed.json });
        },
        .nested_tool => return if (cells.nestedTool(in.yes, in.also, in.a)) "true" else "false",
    }
}

fn run(arena: std.mem.Allocator, in: Input) ![]const u8 {
    var host: Host = .{ .arena = arena };
    const waits = try arena.alloc(bool, in.host_waits.len);
    for (waits, in.host_waits) |*w, text| w.* = text.len > 0;
    var loop: cells.Loop = .{
        .gpa = probe.gpa,
        .sink = .{ .ctx = &host, .send = &Host.send, .result = &Host.result, .started = &Host.started, .writes = &Host.writes, .ended = &Host.ended },
        .serial = in.serial,
        .claude = in.yes,
        .agents = in.agents,
        .harness_tools = in.harness_tools,
        .host_names = in.host_names,
        .host_servers = in.host_servers,
        .host_waits = waits,
        .frame = &cells.mcp_result.frame,
        .all_tools = in.all_tools,
        .snapshots = in.snapshots,
        .lost_below = in.lost_below,
    };
    loop.state.limit = in.limit;
    defer loop.deinit();
    host.loop = &loop;
    for (in.events) |e| {
        const is = struct {
            fn is(event: Event, name: []const u8) bool {
                return std.mem.eql(u8, event.do, name);
            }
        }.is;
        host.carried = false;
        host.print("> {s}\n", .{e.do});
        if (is(e, "call")) try loop.call(@intCast(e.n), e.name, e.call_id, e.input, e.now);
        if (is(e, "answer") and host.open.items.len > 0) {
            const op = host.open.orderedRemove(e.n % host.open.items.len);
            const taken = try loop.answer(op.id, e.status, switch (op.kind) {
                .cell => e.report,
                .tool => e.result,
                else => e.clock,
            });
            host.print("{} {d}\n", .{ taken, op.id });
        }
        if (is(e, "stray")) host.print("{}\n", .{try loop.answer(e.n + 1000, e.status, e.report)});
        if (is(e, "preempt")) try loop.preempt();
        if (is(e, "release")) try loop.release(@intCast(e.n));
        if (is(e, "end")) loop.end();
        if (is(e, "merge")) try loop.merge(e.hand, e.key, e.value);
        if (is(e, "clear")) loop.clearStored();
        if (is(e, "hand")) loop.hand = e.hand;
        if (is(e, "thaw")) {
            const live = for (loop.state.slots) |slot| {
                if (slot.id == e.cut.id) break true;
            } else false;
            if (!live) host.print("{?d}\n", .{try loop.thaw(e.cut)});
        }
        if (is(e, "take")) for (loop.state.slots, 0..) |slot, s| if (slot.id != 0) {
            const output = try loop.pendingOutput(@intCast(s));
            const replay = try loop.takeReplay(@intCast(s));
            const snapshot = loop.takeSnapshot(@intCast(s));
            host.print("{d} {s} {s} {s} {s}\n", .{ s, output, snapshot, replay.answers, replay.start });
            probe.gpa.free(output);
            probe.gpa.free(snapshot);
            probe.gpa.free(replay.answers);
            probe.gpa.free(replay.start);
        };
        for (loop.state.slots) |s| if (s.id != 0) host.print("[{d} {} {d} {} {} {} {d} {d}]", .{
            s.id,      s.ended,  if (s.observer == core.cells.no_call) 0 else s.observer + 1, s.busy, s.timer,
            s.holding, s.nested, s.settled,
        });
        host.print(" {d}", .{loop.state.next_id});
        for (loop.stored.items) |s| host.print(" {s}|{s}|{d}", .{ s.hand, s.key, s.value.len });
        host.print("\n", .{});
    }
    return host.out.items;
}
