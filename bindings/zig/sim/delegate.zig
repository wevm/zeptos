//! Kill the brain once at each boundary of a delegated command (`specs/012-delegate`, G1 to G5). A
//! Code Mode cell writes files in the brain's Zembed sandbox, sends `perl step.pl` to the hand
//! through `sh.command`, edits a file of its base while the hand works, and reports the outcome
//! and its files. The hand runs the command on real programs over a scratch tree and returns the
//! tree's changes, which the brain lands with `fs.apply(mount, changes, { base })` (Zembed D3, D4).
//!
//! The seed's low three bits pick the cut, the next two the lane, and the sixth whether the
//! restart meets an incompatible checkpoint and replays the cell from the journal. Each restart
//! opens a fresh engine, sandbox and hand connection. The hand's server and its scratch trees
//! outlive the brain, and a file outside every tree counts the command's runs.
//!
//! The lanes: `js` calls `sh.command` from JavaScript, `conflict` does too with a command that
//! also edits the file the cell edits, `sh` sends it from the middle of a shell script, which
//! pauses there and runs on after the answer, and `py` starts from a file the sandbox's Python
//! wrote. Zembed yields `py.command` only for a script `py.spawn` starts, which Code Mode never
//! does, so the py lane delegates from the shell too. Zembed's shell runs `python3` scripts
//! itself, so the command is Perl, which the sandbox lacks.
//!
//! The laws, each with its check:
//! - G1 no call runs twice: the hand's run count is at most one, zero when the brain died
//!   before it sent the call, and one whenever the cell read an outcome.
//! - G2 nothing is acknowledged before it is saved: the cell reads an outcome only when the
//!   journal holds the call's result, and reads unknown exactly when the cut fell between the
//!   intent's commit and the result's.
//! - G3 apply is all or nothing: the hand's files are in the sandbox exactly when the cell read
//!   success, and a conflict leaves none of them.
//! - G4 a newer edit is never overwritten: the cell's edit after the base survives every lane.
//! - G5 every call ends: each seed's turn finishes, whichever checkpoint the restart thaws.
const std = @import("std");
const engine = @import("engine");
const host = @import("host");
const sandbox = @import("sandbox");
const sim_io = @import("io.zig");
const Io = std.Io;
const assert = std.debug.assert;

/// Where the brain dies, in the order a delegated call meets the boundaries.
const Cut = enum(u3) {
    none,
    /// The cell stopped and Zembed took its checkpoint, which the call's intent carries, but
    /// the journal has not committed the intent: before dispatch.
    before_intent,
    /// The intent is saved and the call is not yet sent.
    after_intent,
    /// The call reached the hand's connection and the brain died before the reply.
    after_send,
    /// The reply arrived and its result is not saved.
    before_receipt,
    /// The result is saved and the engine has not heard so.
    after_receipt,
    /// The result is saved and the cell has not read it, so `fs.apply` has not run.
    before_apply,
    /// `fs.apply` ran in the sandbox and the cell ran on, and the records that follow are not
    /// saved: between Zembed's new state and the journal's commit.
    after_apply,

    /// The cut leaves the call's outcome unknown: its intent is saved and its result is not.
    fn unknown(cut: Cut) bool {
        return cut == .after_intent or cut == .after_send or cut == .before_receipt;
    }
};

const Lane = enum(u2) { js, conflict, sh, py };

const World = struct {
    io: Io,
    url: []const u8,
    script: []const u8,
    records: std.ArrayList([]u8) = .empty,
    cut: Cut,
    lane: Lane,
    incompatible: bool,
    crashed: bool = false,
    /// The nested ordinal of the `sh.command` call, from its intent.
    ordinal: ?u64 = null,
    /// The result of the call is in the journal.
    saved: bool = false,
    /// The answer that `fs.apply` lands is the first cell operation after the saved result.
    answer_pending: bool = false,
    /// That answer reached the sandbox.
    applied: bool = false,
    /// The cell's report, from the model request that carries it.
    report: ?[]u8 = null,
    trace: bool,

    /// Appends a record unless the brain dies at it. Returns false when it dies.
    fn commit(
        w: *World,
        journal: *host.journal.Journal,
        q: *host.drive.Queue,
        e: *engine.Engine,
        op: host.drive.Queue.Pending,
    ) !bool {
        assert(op.payload.len >= 16);
        const saved = w.saved;
        if (w.store(op.payload, op.payload[16..], false)) return false;
        if (w.applied and w.crash(.after_apply)) return false;
        try journal.append(&.{op.payload});
        if (w.store(op.payload, op.payload[16..], true)) return false;
        if (!saved and w.saved) w.answer_pending = true;
        q.remote.committed(op.header.stream);
        try e.complete(op.header.id, 0, "");
        return true;
    }

    /// Reads the cell's report from a model request. Returns true once the turn may end.
    fn model(w: *World, gpa: std.mem.Allocator, body: []const u8) !bool {
        assert(body.len > 0);
        if (w.trace) if (std.mem.lastIndexOf(u8, body, "tool_use_id")) |at| {
            std.debug.print("{s}\n", .{body[at..@min(body.len, at + 700)]});
        };
        if (std.mem.indexOf(u8, body, "\"text\":\"result:")) |at| {
            w.report = try gpa.dupe(u8, body[at..@min(body.len, at + 400)]);
            return true;
        }
        if (w.report != null) return false;
        if (has(body, "the cell did not replay") or has(body, "was lost when the host restarted")) {
            w.report = try gpa.dupe(u8, "result:diverged");
            return true;
        }
        // The cell itself was lost, which no cut after its first record allows.
        if (has(body, "\"tool_use_id\":\"c\"") and has(body, "outcome is unknown") and
            !has(body, "runs on as exec cell"))
        {
            w.report = try gpa.dupe(u8, "result:cell-lost");
            return true;
        }
        return false;
    }

    fn crash(w: *World, at: Cut) bool {
        if (w.crashed or w.cut != at) return false;
        if (w.trace) std.debug.print("cut {t}\n", .{at});
        w.crashed = true;
        return true;
    }

    /// Notes the delegated call's records and reports whether the brain dies at this store.
    fn store(w: *World, record: []const u8, payload: []const u8, after: bool) bool {
        assert(record.len >= 16);
        if (record[13] != 4 or record[12] > 1) return false;
        const ordinal = std.mem.readInt(u64, record[0..8], .little);
        const intent = record[12] == 0;
        if (intent and w.ordinal == null and std.mem.indexOf(u8, payload, "sh.command") != null) {
            w.ordinal = ordinal;
        }
        if (w.ordinal != ordinal) return false;
        if (intent) return w.crash(if (after) .after_intent else .before_intent);
        if (!after) return w.crash(.before_receipt);
        w.saved = true;
        return w.crash(.after_receipt);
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

fn runBrain(w: *World, gpa: std.mem.Allocator, life: u32) !void {
    assert(life < 2);
    const hand = try host.hand.Hand.dial(gpa, w.io, .{ .url = w.url, .token = "t" }, host.hand.handshake_ms);
    defer hand.close();
    var cells: host.cell.Cells = .{ .gpa = gpa, .io = w.io, .runtime = sandbox.default };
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
    if (life == 0) {
        try e.command("{\"type\":\"send\",\"request_id\":\"r\",\"text\":\"go\"}");
    } else {
        var cmd: Io.Writer.Allocating = .init(gpa);
        defer cmd.deinit();
        try host.journal.writeResume(&cmd.writer, w.records.items);
        try e.command(cmd.written());
    }
    const crashed = w.crashed;
    try drive(w, e, q, hand, &cells, life);
    const finished = w.crashed == crashed;
    if (b.completions != @intFromBool(finished)) return error.WrongCompletions;
}

fn drive(
    w: *World,
    e: *engine.Engine,
    q: *host.drive.Queue,
    hand: *host.hand.Hand,
    cells: *host.cell.Cells,
    life: u32,
) !void {
    const gpa = q.gpa;
    var journal = host.journal.Journal.memory(gpa, w.io, &w.records);
    const context: host.drive.HandContext = .{ .session_id = "s", .harness = "claude" };
    var refuse = life == 1 and w.incompatible;
    var reply: []const u8 = if (life == 0) w.script else wait;
    for (0..256) |_| {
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
            .store => if (!try w.commit(&journal, q, e, op)) return,
            .fetch => {
                if (try w.model(gpa, op.payload)) reply = done;
                try e.complete(id, 200, "");
            },
            .read => try e.complete(id, 0, reply),
            .cell => {
                const restart = has(op.payload, "\"thaw\"") or has(op.payload, "\"source\"");
                if (w.answer_pending and !restart) {
                    if (w.crash(.before_apply)) return;
                    w.answer_pending = false;
                    w.applied = true;
                }
                if (refuse) {
                    const stale = try staleThaw(gpa, op.payload);
                    defer gpa.free(stale);
                    try cells.perform(e, id, stale);
                    refuse = false;
                } else try cells.perform(e, id, op.payload);
            },
            .tool => {
                try host.drive.handOp(e, hand, context, op.header, op.payload, null, &q.remote);
                if (has(op.payload, "sh.command") and w.crash(.after_send)) return;
            },
            .hold => try e.complete(id, 0, ""),
            .cancel => {
                cells.cancel(op.header.stream);
                q.timers.cancel(op.header.stream);
                q.remote.stop(op.header.stream);
            },
            .wait => try q.timers.arm(e, w.io, op.header, op.payload, q.items.items[q.head..]),
            .close => {},
            else => return error.UnexpectedOperation,
        }
    } else return error.NoProgress;
    if (w.trace) std.debug.print("stopped in {t}\n", .{e.phase});
    if (w.report == null or e.phase != .idle) return error.Unfinished;
}

/// Zembed checks a snapshot's format before its checksum, so an old header makes the restart
/// replay the cell from the journal. Returns an owned copy.
fn staleThaw(gpa: std.mem.Allocator, payload: []const u8) ![]u8 {
    const field = "\"thaw\":\"";
    const copy = try gpa.dupe(u8, payload);
    const at = std.mem.indexOf(u8, payload, field) orelse return copy;
    const header = "ZC01\x00\x00\x00\x00ZCP4";
    const encoder = std.base64.standard.Encoder;
    const start = at + field.len;
    assert(start <= payload.len);
    assert(encoder.calcSize(header.len) < payload.len - start);
    _ = encoder.encode(copy[start..], header);
    return copy;
}

fn serve(
    gpa: std.mem.Allocator,
    io: Io,
    real: Io,
    listener: *Io.net.Server,
    root: []const u8,
) void {
    // The hand's commands are real processes, which the sim's `std.Io` cannot start, so its
    // workspace runs on the real one. The connection stays on the sim's.
    var workspace: host.workspace.Workspace = .init(gpa, real, root);
    var buf: [256]u8 = undefined;
    var log: Io.Writer.Discarding = .init(&buf);
    host.hand_server.serve(gpa, io, listener, .{
        .name = "sim",
        .token = "t",
        .workspace = root,
        .platform = "linux",
        .os_version = "sim",
        .shell = "sh",
        .is_git = false,
        .runtime_id = "00000000000000000000000000000001",
    }, &workspace, &log.writer) catch {};
}

fn runSeed(init: std.process.Init, root: []const u8, seed: u64, trace: bool) !void {
    var sim: sim_io.Sim = undefined;
    sim.init(init.gpa, seed);
    defer sim.deinit();
    var rng: std.Random.DefaultPrng = .init(seed);
    sim.preempt = rng.random().uintAtMost(u8, 160);
    // The hand's round trip takes at least two hops, so the cell's zero-delay timer fires first
    // and its edit lands after the base and before the answer.
    sim.latency_ms = 1 + rng.random().uintAtMost(u32, 20);
    sim.stall_ms = rng.random().uintAtMost(u32, 10);
    const io = sim.io();
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const heap = arena.allocator();
    const runs = try heap.print("{s}/runs", .{root});
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = runs, .data = "" });
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    sim.spawning = 1;
    var listener = try address.listen(io, .{});
    sim.spawning = 0;
    _ = try sim.spawnProcess(1, serve, .{ heap, io, init.io, &listener, root });
    defer sim.killProcess(1);
    const lane: Lane = @fromBackingInt(@as(u2, @truncate(seed >> 3)));
    const seen = try heap.print("{s}/seen", .{root});
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = seen, .data = "" });
    const source = try cellCode(heap, lane, runs, seen);
    const input = try std.json.Stringify.valueAlloc(heap, .{ .code = source }, .{});
    var world: World = .{
        .io = io,
        .url = try heap.print("ws://127.0.0.1:{d}/", .{listener.socket.address.getPort()}),
        .script = try std.mem.replaceOwned(u8, heap, script, "$input", try heap.print("{f}", .{
            std.json.fmt(input, .{}),
        })),
        .cut = @fromBackingInt(@as(u3, @truncate(seed))),
        .lane = lane,
        .incompatible = seed & 32 != 0,
        .trace = trace,
    };
    defer {
        for (world.records.items) |row| init.gpa.free(row);
        world.records.deinit(init.gpa);
        if (world.report) |r| init.gpa.free(r);
    }
    try runBrain(&world, init.gpa, 0);
    if (world.cut != .none) {
        if (!world.crashed) return error.MissedCut;
        try runBrain(&world, init.gpa, 1);
    }
    const count = try Io.Dir.cwd().readFileAlloc(init.io, runs, heap, .limited(256));
    const read = try Io.Dir.cwd().readFileAlloc(init.io, seen, heap, .limited(256));
    try check(&world, std.mem.count(u8, count, "run\n"), read);
}

/// The four laws over the cell's report and the hand's run count.
fn check(w: *World, runs: usize, seen: []const u8) !void {
    const report = w.report orelse return error.NoReport;
    if (w.trace) std.debug.print("runs {d} seen {s}\n{s}\n", .{ runs, seen, report });
    const Outcome = enum { ok, conflict, unknown, diverged, other };
    const outcome: Outcome = for ([_]Outcome{ .ok, .conflict, .unknown, .diverged }) |o| {
        var buf: [32]u8 = undefined;
        if (has(report, std.fmt.bufPrint(&buf, "result:{t}", .{o}) catch unreachable)) break o;
    } else .other;
    // G1: at most one run, none before the send, one behind every outcome.
    if (runs > 1) return error.RanTwice;
    if (w.cut == .after_intent and runs != 0) return error.RanUnsent;
    if ((outcome == .ok or outcome == .conflict) and runs != 1) return error.OutcomeWithoutRun;
    if (outcome == .other) return error.WrongOutcome;
    // A checkpoint from another Zembed holds the sandbox's files, which the journal's answers
    // cannot rebuild, so a cell that used them fails its replay. It reads no outcome.
    if (outcome == .diverged) {
        if (!w.incompatible) return error.WrongOutcome;
        return;
    }
    // G2: an outcome only from a saved result, and unknown exactly when the result is lost. A
    // cell that read an outcome its restart does not reproduce read one the store lacked.
    var lines = std.mem.tokenizeScalar(u8, seen, '\n');
    while (lines.next()) |line| if (!std.mem.startsWith(u8, line, @tagName(outcome))) {
        return error.AcknowledgedUnsaved;
    };
    if (w.cut.unknown() != (outcome == .unknown)) return error.WrongAcknowledgment;
    if (outcome != .unknown and !w.saved) return error.AcknowledgedUnsaved;
    // The conflict lane's command edits the file the cell edits after the base. A restart past
    // the saved result settles the call before the cell's timer, which no one saw ordered.
    if (outcome == .conflict and w.lane != .conflict) return error.WrongConflict;
    const reordered = @backingInt(w.cut) >= @backingInt(Cut.after_receipt);
    if (outcome == .ok and w.lane == .conflict and !reordered) return error.WrongConflict;
    // G3: every hand file landed with success, and none otherwise.
    const want_hand = switch (w.lane) {
        .js, .conflict => "hand=H;",
        .sh => "hand=S;",
        .py => "hand=P;",
    };
    if (has(report, want_hand) != (outcome == .ok)) return error.PartialApply;
    if (outcome != .ok and !has(report, "hand=-;")) return error.PartialApply;
    if (w.lane == .sh and !has(report, "after.txt=A;")) return error.ScriptStopped;
    // G4: the cell's edit after the base survives.
    if (!has(report, "keep=brain-1;")) return error.NewerEditLost;
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

/// The cell of a lane. `step.pl` counts its run outside the tree, writes `hand`, and in the
/// conflict lane also `keep`, the file the cell edits after the base.
fn cellCode(
    arena: std.mem.Allocator,
    lane: Lane,
    runs: []const u8,
    seen: []const u8,
) ![]const u8 {
    const step = try arena.print(
        \\open my $r, ">>", {f}; print $r "run\n"; close $r;
        \\my ($src) = grep {{ -e }} ("sh.txt", "py.txt");
        \\my $t = "H\n";
        \\if ($src) {{ open my $f, "<", $src; local $/; $t = <$f>; }}
        \\open my $h, ">", "hand"; print $h $t; close $h;
        \\if (-e "touch_keep") {{ open my $k, ">", "keep"; print $k "hand\n"; }}
        \\
    , .{std.json.fmt(runs, .{})});
    const prelude = switch (lane) {
        .js => "",
        .conflict => "await tools.fs.writeFile('/workspace/touch_keep', '1');\n",
        .sh => "",
        .py => "await tools.py.exec('open(\"py.txt\", \"w\").write(\"P\\\\n\")');\n",
    };
    const command = switch (lane) {
        .sh => "echo S > sh.txt; perl step.pl; s=$?; echo A > after.txt; ls; exit $s",
        else => "perl step.pl",
    };
    return arena.print(
        \\await tools.Read({{ file_path: {f} }});
        \\await tools.fs.writeFile('/workspace/step.pl', {f});
        \\await tools.fs.writeFile('/workspace/keep', 'brain-0\n');
        \\{s}const run = tools.sh.exec({f});
        \\await new Promise((resolve) => setTimeout(resolve, 0));
        \\await tools.fs.writeFile('/workspace/keep', 'brain-1\n');
        \\// A nested call after the edit stores a newer snapshot, which a restart thaws. A cut
        \\// can leave it interrupted.
        \\await tools.Read({{ file_path: {f} }}).catch(() => {{}});
        \\// A shell reads a failed command as its exit status and message.
        \\let stdout = '';
        \\const out = await run.then(
        \\  (r) => (stdout = r.stdout, r.exitCode === 0 ? 'ok' : r.exitCode + ' ' + r.stderr),
        \\  (e) => 'error ' + e);
        \\const kind = out === 'ok' ? 'ok' : /none of its changes/.test(out) ? 'conflict'
        \\  : /unknown|interrupted|crash/.test(out) ? 'unknown' : out;
        \\// What the cell read leaves the sandbox before the next model call does.
        \\await tools.Bash({{ command: 'echo ' + kind.split(' ')[0] + ' >> ' + {f} }});
        \\let files = '';
        \\for (const f of ['keep', 'hand', 'after.txt']) {{
        \\  const t = await tools.fs.readFile('/workspace/' + f, 'utf8').catch(() => '-');
        \\  files += f + '=' + String(t).trim() + ';';
        \\}}
        \\text('result:' + kind + '|' + files + '|' + out + '|' + stdout);
    , .{
        std.json.fmt(runs, .{}),
        std.json.fmt(step, .{}),
        prelude,
        std.json.fmt(command, .{}),
        std.json.fmt(runs, .{}),
        std.json.fmt(seen, .{}),
    });
}

const script = toolReply("c", "exec", "$input");
const wait = toolReply(
    "w",
    "wait",
    "\"{\\\"cell_id\\\":\\\"1\\\",\\\"yield_time_ms\\\":5000}\"",
);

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
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 64;
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    var buffer: [96]u8 = undefined;
    const root = sim_io.scratch(init.io, &buffer, "delegate");
    try Io.Dir.cwd().createDirPath(init.io, root);
    defer Io.Dir.cwd().deleteTree(init.io, root) catch {};
    var crashes: u64 = 0;
    for (first..first + seeds) |seed| {
        errdefer std.debug.print("replay: zig build sim -Dsim=delegate -Dseed={d}\n", .{seed});
        try runSeed(init, root, seed, trace);
        crashes += @intFromBool(seed & 7 != 0);
    }
    std.debug.print("delegate sim: {d} seeds from {d}, {d} crashes\n", .{ seeds, first, crashes });
}
