//! Crash the brain twice in one Zembed cell (journal J10). The low four seed bits cover every
//! pair of cuts around the intent and receipt of actions B and C. The next two select which
//! restarts meet an incompatible checkpoint and need the journal. The seventh selects the hand's
//! sandbox for the cell (`cell_steps.zig`), whose loop, journal and snapshots stay on the brain. The
//! hand keeps its file, and there the cell of the brain that crashed, which no restart may use, but
//! each restart opens a fresh engine, sandbox and connection. Only the journal links the brains.
//! A missing receipt must read as unknown, even if the file proves the action ran.
const std = @import("std");
const engine = @import("engine");
const host = @import("host");
const sandbox = @import("sandbox");
const sim_io = @import("io.zig");
const Io = std.Io;
const assert = std.debug.assert;

const Cut = enum(u2) {
    before_intent,
    after_intent,
    before_receipt,
    after_receipt,

    fn unknown(cut: Cut) bool {
        return cut == .after_intent or cut == .before_receipt;
    }
};

const World = struct {
    io: Io,
    url: []const u8,
    script: []const u8,
    records: std.ArrayList([]u8) = .empty,
    cuts: [2]Cut,
    incompatible: [2]bool,
    /// The cell runs in the hand's sandbox.
    on_hand: bool,
    crashes: u32 = 0,
    trace: bool,

    fn cutHere(w: *World, record: []const u8, after: bool) bool {
        assert(record.len >= 16);
        assert(w.crashes <= w.cuts.len);
        // The journal header holds the nested ordinal (A is zero), type and kind.
        if (w.crashes == w.cuts.len or record[13] != 4 or record[12] > 1) return false;
        if (std.mem.readInt(u64, record[0..8], .little) != w.crashes + 1) return false;
        const cut = w.cuts[w.crashes];
        if (@backingInt(cut) != record[12] * 2 + @as(u8, @intFromBool(after))) return false;
        if (w.trace) std.debug.print("cut {c} {t}\n", .{ "BC"[w.crashes], cut });
        w.crashes += 1;
        return true;
    }
};

const Brain = struct {
    queue: host.drive.Queue,
    completions: u32 = 0,

    fn op(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const b: *Brain = @ptrCast(@alignCast(ctx.?));
        b.queue.push(header, payload) catch @panic("out of memory in the sim");
    }

    fn emit(ctx: ?*anyopaque, event: []const u8) void {
        const b: *Brain = @ptrCast(@alignCast(ctx.?));
        if (std.mem.indexOf(u8, event, "\"type\":\"run.completed\"") != null) b.completions += 1;
    }
};

fn runBrain(w: *World, gpa: std.mem.Allocator) !void {
    const life = w.crashes;
    assert(life <= w.cuts.len);
    const hand = try host.hand.Hand.dial(gpa, w.io, .{ .url = w.url, .token = "t" }, host.hand.handshake_ms);
    defer hand.close();
    var cells: host.cell.Cells = .{ .gpa = gpa, .io = w.io, .runtime = sandbox.default };
    cells.limits.on_hand = w.on_hand;
    defer cells.deinit();
    var b: Brain = .{ .queue = .{ .gpa = gpa } };
    const q = &b.queue;
    const e = try engine.Engine.open(gpa, .{}, .{ .ctx = &b, .op = Brain.op, .emit = Brain.emit });
    defer e.close();
    defer q.deinit();
    try e.command(
        \\{"type":"settings","session_id":"s","journal":true,"harness":"claude",
        \\ "model":"custom-claude","workdir":"/w","orchestration":"code-mode"}
    );
    if (w.crashes == 0) {
        try e.command("{\"type\":\"send\",\"request_id\":\"r\",\"text\":\"edit\"}");
    } else {
        var cmd: Io.Writer.Allocating = .init(gpa);
        defer cmd.deinit();
        try host.journal.writeResume(&cmd.writer, w.records.items);
        try e.command(cmd.written());
    }
    try drive(w, e, q, hand, &cells);
    if (b.completions != @intFromBool(life == w.cuts.len)) return error.WrongCompletions;
}

fn drive(
    w: *World,
    e: *engine.Engine,
    q: *host.drive.Queue,
    hand: *host.hand.Hand,
    cells: *host.cell.Cells,
) !void {
    const gpa = q.gpa;
    var journal = host.journal.Journal.memory(gpa, w.io, &w.records);
    const context: host.drive.HandContext = .{ .session_id = "s", .harness = "claude" };
    var reply: []const u8 = w.script;
    var refuse = w.crashes != 0 and w.incompatible[w.crashes - 1];
    var saw_answers = false;
    // A resumed cell can yield before the next action, so the provider waits for it again.
    for (0..128) |_| {
        _ = e.poll();
        if (q.head == q.items.items.len) {
            if (try q.timers.fireDue(e, w.io)) continue;
            if (q.remote.busy()) {
                try q.remote.finish(e, q.timers.earliest());
            } else if (q.timers.len > 0) {
                try q.timers.sleep(w.io, false);
            } else break;
            continue;
        }
        const op = q.items.items[q.head];
        q.head += 1;
        defer op.free(gpa);
        const id = op.header.id;
        if (w.trace) std.debug.print("{t} {d}\n", .{ op.header.kind, id });
        switch (op.header.kind) {
            .store => {
                if (w.cutHere(op.payload, false)) return;
                try journal.append(&.{op.payload});
                if (w.cutHere(op.payload, true)) return;
                q.remote.committed(op.header.stream);
                try e.complete(id, 0, "");
            },
            .fetch => {
                if (std.mem.indexOf(u8, op.payload, "answers:A") != null) {
                    try checkReply(w, op.payload);
                    saw_answers = true;
                    reply = done;
                } else if (w.crashes != 0) {
                    reply = if (w.crashes == 1) wait1 else wait2;
                }
                try e.complete(id, 200, "");
            },
            .read => try e.complete(id, 0, reply),
            .cell => {
                const old = if (refuse) try oldThaw(gpa, op.payload) else null;
                defer if (old) |bytes| gpa.free(bytes);
                if (w.trace and refuse) std.debug.print("thaw ZCP4\n", .{});
                refuse = false;
                const payload = old orelse op.payload;
                if (w.on_hand) {
                    hand.beginTurn();
                    try q.remote.startCell(hand, context, id, payload, cells.limits);
                } else try cells.perform(e, id, payload);
            },
            .tool => try host.drive.handOp(e, hand, context, op.header, op.payload, null, &q.remote),
            .hold => try e.complete(id, 0, ""),
            .cancel => {
                cells.cancel(op.header.stream);
                q.timers.cancel(op.header.stream);
                q.remote.stop(op.header.stream);
                q.remote.dropCell(hand, context.session_id, op.header.stream);
            },
            .wait => try q.timers.arm(e, w.io, op.header, op.payload, q.items.items[q.head..]),
            .close => {},
            else => return error.UnexpectedOperation,
        }
    } else return error.NoProgress;
    if (!saw_answers or e.phase != .idle) return error.Unfinished;
}

/// Zembed checks the format before the checksum. Return an owned copy with the v0.32.4
/// header and zero prior outputs. The journal and its run ID stay intact.
fn oldThaw(gpa: std.mem.Allocator, payload: []const u8) ![]u8 {
    const field = "\"thaw\":\"";
    const at = std.mem.indexOf(u8, payload, field) orelse return error.MissingThaw;
    const header = "ZC01\x00\x00\x00\x00ZCP4";
    const encoder = std.base64.standard.Encoder;
    const start = at + field.len;
    assert(start <= payload.len);
    assert(encoder.calcSize(header.len) < payload.len - start);
    const copy = try gpa.dupe(u8, payload);
    _ = encoder.encode(copy[start..], header);
    return copy;
}

fn checkReply(w: *World, body: []const u8) !void {
    var expected = "answers:ABCD".*;
    for (w.cuts, "answers:A".len..) |cut, i| if (cut.unknown()) {
        expected[i] = '?';
    };
    if (std.mem.indexOf(u8, body, &expected) == null) {
        if (w.trace) std.debug.print("{s}\n", .{body[body.len -| 512..]});
        return error.WrongReceipts;
    }
    if (w.trace) std.debug.print("{s}\n", .{expected});
}

fn serve(gpa: std.mem.Allocator, io: Io, listener: *Io.net.Server, root: []const u8) void {
    var workspace: host.workspace.Workspace = .init(gpa, io, root);
    var buf: [256]u8 = undefined;
    var log: Io.Writer.Discarding = .init(&buf);
    var cells: host.cell.Cells = .{ .gpa = gpa, .io = io, .runtime = sandbox.default };
    defer cells.deinit();
    host.hand_server.serve(gpa, io, listener, .{
        .name = "sim",
        .token = "t",
        .workspace = root,
        .platform = "linux",
        .os_version = "sim",
        .shell = "sh",
        .is_git = false,
        .runtime_id = "00000000000000000000000000000001",
        .cells = &cells,
    }, &workspace, &log.writer) catch {};
}

fn runSeed(init: std.process.Init, root: []const u8, seed: u64, trace: bool) !void {
    var sim: sim_io.Sim = undefined;
    sim.init(init.gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed);
    sim.preempt = rng.random().uintAtMost(u8, 160);
    sim.latency_ms = rng.random().uintAtMost(u32, 20);
    sim.stall_ms = rng.random().uintAtMost(u32, 10);
    const io = sim.io();
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const heap = arena.allocator();
    const path = try heap.print("{s}/actions", .{root});
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = "END\n" });
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    sim.spawning = 1;
    var listener = try address.listen(io, .{});
    sim.spawning = 0;
    _ = try sim.spawnProcess(1, serve, .{ heap, io, &listener, root });
    defer sim.killProcess(1);
    const source = try std.mem.replaceOwned(u8, heap, code, "$file", path);
    const input = try std.json.Stringify.valueAlloc(heap, .{ .code = source }, .{});
    var world: World = .{
        .io = io,
        .url = try heap.print("ws://127.0.0.1:{d}/", .{listener.socket.address.getPort()}),
        .script = try std.mem.replaceOwned(u8, heap, script, "$input", try heap.print("{f}", .{
            std.json.fmt(input, .{}),
        })),
        .cuts = .{
            @fromBackingInt(@as(u2, @truncate(seed))),
            @fromBackingInt(@as(u2, @truncate(seed >> 2))),
        },
        .incompatible = .{ seed & 16 != 0, seed & 32 != 0 },
        .on_hand = seed & 64 != 0,
        .trace = trace,
    };
    defer {
        for (world.records.items) |row| init.gpa.free(row);
        world.records.deinit(init.gpa);
    }
    for (0..3) |life| {
        if (world.crashes != life) return error.MissedCut;
        try runBrain(&world, init.gpa);
    }
    var want: Io.Writer.Allocating = .init(heap);
    try want.writer.writeAll("A\n");
    for (world.cuts, "BC") |cut, letter| {
        if (cut != .after_intent) try want.writer.print("{c}\n", .{letter});
    }
    try want.writer.writeAll("D\nEND\n");
    const actual = try Io.Dir.cwd().readFileAlloc(init.io, path, heap, .limited(256));
    if (trace) std.debug.print("effects:\n{s}", .{actual});
    if (!std.mem.eql(u8, actual, want.written())) return error.WrongEffects;
}

// Replacing the sentinel leaves it available for a duplicate execution to add another line.
const code =
    \\let result = 'answers:';
    \\for (const key of 'ABCD') {
    \\  result += await tools.Edit({file_path:'$file', old_string:'END', new_string:key+'\nEND'})
    \\    .then(() => key, error => String(error).includes('unknown') ? '?' : '!');
    \\}
    \\text(result);
;

const script = toolReply("c", "exec", "$input");
const wait_input = "\"{\\\"cell_id\\\":\\\"1\\\",\\\"yield_time_ms\\\":5000}\"";
const wait1 = toolReply("wait1", "wait", wait_input);
const wait2 = toolReply("wait2", "wait", wait_input);

fn toolReply(
    comptime id: []const u8,
    comptime name: []const u8,
    comptime input: []const u8,
) []const u8 {
    return
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"m","usage":{"input_tokens":1}}}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use",
    ++ "\"name\":\"" ++ name ++ "\",\"id\":\"" ++ id ++ "\",\"input\":{}}}\n\n" ++
        \\event: content_block_delta
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta",
    ++ "\"partial_json\":" ++ input ++ "}}\n\n" ++
        \\event: content_block_stop
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\event: message_delta
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":1}}
        \\
        \\event: message_stop
        \\data: {"type":"message_stop"}
        \\
        \\
    ;
}

const done =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"end","usage":{"input_tokens":1}}}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":0}
    \\
    \\event: message_delta
    \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
    \\
    \\event: message_stop
    \\data: {"type":"message_stop"}
    \\
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 16;
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    var buffer: [96]u8 = undefined;
    const root = sim_io.scratch(init.io, &buffer, "sandbox");
    try Io.Dir.cwd().createDirPath(init.io, root);
    defer Io.Dir.cwd().deleteTree(init.io, root) catch {};
    for (first..first + seeds) |seed| {
        errdefer std.debug.print("replay: zig build sim -Dsim=sandbox -Dseed={d}\n", .{seed});
        try runSeed(init, root, seed, trace);
    }
    std.debug.print("sandbox sim: {d} seeds from {d}, {d} crashes\n", .{ seeds, first, seeds * 2 });
}
