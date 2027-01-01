//! Kill `run_on_hand` calls at any moment (`specs/017-offload`, O1 to O6). The steps are the real
//! ones: the library plans them and `offload.sh` runs in bash over real git clones, one process
//! group per step, which the sim ends with SIGKILL after a random time.
//!
//! Each seed takes 2 to 5 calls, each from a clone of its own, that run one command at once on one
//! more clone. On half of the seeds that clone starts with the lock of a dead call, and there and
//! on half of the others the calls wait until all of them reach it. `ln`, `mv`,
//! `cat` and `rm` wait up to 30 ms first, and one `ln` in four 150 ms, from a directory at the front
//! of `PATH`, since the lock's races are a few microseconds wide without it. The timing is the
//! machine's, so a seed repeats the choices and not the interleaving.
//!
//! The laws, each with its check:
//! - O1 one command at a time: a command that finds another alive in the workspace reports it,
//!   and so does one whose lock changes hands while it runs.
//! - O2 and O3 no dead call blocks the next: a call without faults ends every seed and succeeds.
//! - O4 a command runs at most once, on the files its call found: it logs its run and what it read.
//! - O5 a workspace with changes of its own refuses the call and keeps them.
//! - O6 a path that changed here meanwhile keeps its version, and the others land.
//!
//! On every clone the user's HEAD, branches, stash, index and ignored files must read the same at
//! the end.
const std = @import("std");
const host = @import("host");
const sim_io = @import("io.zig");
const Io = std.Io;
const Dir = Io.Dir;
const offload = host.protocol.offload;
const assert = std.debug.assert;

const max_calls = 5;
/// Longer than any seed takes on a loaded runner, so a call that waits forever fails.
const deadline_s = 60;

const World = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Holds the clones `here0`.., `there`, the shims and the logs.
    root: []const u8,
    environ: *const std.process.Environ.Map,
    trace: bool,

    fn path(w: World, arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
        assert(parts.len > 0);
        const below = try std.mem.concat(arena, u8, parts);
        return arena.print("{s}/{s}", .{ w.root, below });
    }

    fn read(w: World, arena: std.mem.Allocator, parts: []const []const u8) !?[]const u8 {
        const name = try w.path(arena, parts);
        return Dir.cwd().readFileAlloc(w.io, name, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    fn write(w: World, arena: std.mem.Allocator, parts: []const []const u8, data: []const u8) !void {
        try Dir.cwd().writeFile(w.io, .{ .sub_path = try w.path(arena, parts), .data = data });
    }

    /// Runs `script` in bash from the root and returns what it printed.
    fn bash(w: World, arena: std.mem.Allocator, script: []const u8, args: []const []const u8) ![]const u8 {
        const head: []const []const u8 = &.{ "bash", "-c", script, "sim" };
        const result = try std.process.run(arena, w.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ head, args }),
            .cwd = .{ .path = w.root },
        });
        if (!result.term.success()) {
            std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
            return error.ScriptFailed;
        }
        return result.stdout;
    }
};

/// The files every clone starts with, and a user's own branch, stash and staged change, which no
/// call may touch.
const setup =
    \\set -e
    \\export GIT_AUTHOR_NAME=u GIT_AUTHOR_EMAIL=u@u GIT_COMMITTER_NAME=u GIT_COMMITTER_EMAIL=u@u
    \\rm -rf origin here* there log.* in
    \\git init -q -b main origin
    \\cd origin
    \\echo base >a.txt; echo base >shared.txt; echo base >user.txt; echo base >gone.txt
    \\echo 'ignored/' >.gitignore
    \\git add -A; git commit -q -m base
    \\cd ..
    \\for name in there $1; do
    \\  git clone -q origin "$name"
    \\  cd "$name"
    \\  git branch topic
    \\  echo "stashed on $name" >shared.txt; git stash -q
    \\  mkdir ignored; echo "$name" >ignored/keep
    \\  cd ..
    \\done
    \\for name in $1; do
    \\  echo "$name" >"$name/a.txt"
    \\  echo staged >"$name/staged.txt"
    \\  git -C "$name" add staged.txt
    \\  mkdir -p "in/$name/.tool/.git"; ln -s "$PWD/$name" "in/$name/clone"
    \\done
;

/// What git shows of the user's own state.
const userState =
    \\cd "$1"
    \\export GIT_OPTIONAL_LOCKS=0
    \\git symbolic-ref HEAD; git rev-parse HEAD; git ls-files -s
    \\git for-each-ref refs/heads refs/stash; cat ignored/keep
;

/// `ln`, `mv`, `cat` and `rm` that wait first. On a seed with `log.slow`, the first call to link an
/// heir waits until another call's command runs, so it wakes as the heir of a lock that is gone.
const shims =
    \\mkdir -p shims
    \\for name in ln mv cat rm; do
    \\  cat >shims/$name <<SHIM
    \\#!/bin/bash
    \\ms=\$((RANDOM % 30))
    \\[ $name != ln ] || [ \$((RANDOM % 4)) != 0 ] || ms=150
    \\printf -v wait 0.%03d \$ms
    \\sleep \$wait
    \\if [ $name = ln ] && [[ \$2 == *.heir ]] && rmdir "$PWD/log.slow" 2>/dev/null; then
    \\  for _ in {1..200}; do [ ! -s "$PWD/log.holder" ] || break; sleep 0.05; done
    \\fi
    \\exec $(command -v $name) "\$@"
    \\SHIM
    \\  chmod +x shims/$name
    \\done
;

/// The command of call `$k`, which logs its run outside every clone. `$L` is the log's prefix.
/// In a container whose first process reaps no children, a killed command stays as a zombie, which
/// `kill -0` finds. It runs nothing, so `alive` leaves it out, as `offload.sh` does.
const command =
    \\alive() { kill -0 "$1" 2>/dev/null && ! grep -q ') Z ' "/proc/$1/stat" 2>/dev/null; }
    \\other=$(cat "$L.holder" 2>/dev/null)
    \\if [ -n "$other" ] && alive "$other"; then
    \\  sleep 0.2
    \\  ! alive "$other" || echo "$k beside $other" >>"$L.overlap"
    \\fi
    \\echo $$ >"$L.holder"
    \\lock=$(cat .git/zeptos/lock)
    \\echo "$k" >>"$L.runs"
    \\cp a.txt "$L.saw.$k"
    \\echo "$k" >shared.txt; rm -f gone.txt
    \\sleep 0.0$((RANDOM % 9))
    \\if rmdir "$L.long" 2>/dev/null; then
    \\  for _ in {1..20}; do [ "$(cat .git/zeptos/lock)" = "$lock" ] || break; sleep 0.05; done
    \\fi
    \\[ "$(cat .git/zeptos/lock)" = "$lock" ] || echo "call $k lost its lock" >>"$L.overlap"
    \\echo "$k" >"out-$k.txt"; echo theirs >user.txt
    \\: >"$L.holder"
    \\[ "$k" != 8 ] || printf 'é%.0s' $(seq 20000)
    \\[ "$k" = 8 ] || printf 'a\377'
    \\echo "printed by $k"
;

/// Holds the calls until each one is about to run its command, or ended before.
const Gate = struct {
    left: std.atomic.Value(u32),

    fn wait(gate: *Gate, io: Io) !void {
        _ = gate.left.fetchSub(1, .acq_rel);
        for (0..deadline_s * 200) |_| {
            if (gate.left.load(.acquire) == 0) return;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Stuck;
    }
};

const Caller = struct {
    world: World,
    gate: ?*Gate = null,
    /// The clone that the call starts from, and the call's name in the logs.
    index: u32,
    name: u32,
    seed: u64,
    /// Kills no step and edits nothing.
    calm: bool = false,
    /// Never kills the step that runs the command.
    steady: bool = false,
    edited: bool = false,
    text: []const u8 = "",
    is_error: bool = false,
    failure: ?[]const u8 = null,

    fn run(c: *Caller, arena: std.mem.Allocator) !void {
        defer c.pass();
        const w = c.world;
        var rng: std.Random.DefaultPrng = .init(c.seed);
        const random = rng.random();
        const here = try arena.print("{s}/here{d}", .{ w.root, c.index });
        const log = try w.path(arena, &.{"log"});
        const line = try arena.print("k={d} L='{s}'\n{s}", .{ c.name, log, command });
        const input = try std.json.Stringify.valueAlloc(arena, .{ .command = line, .hand = "cloud" }, .{});
        const call: offload.Run = try .open(input, "here", random.int(u64));
        defer call.close();
        // Half of the calls start from a folder that only holds its clone, also of those that must succeed.
        const from = if (c.seed % 2 == 0) here else try arena.print("{s}/in/here{d}", .{ w.root, c.index });
        var step = try call.start(arena, from, try w.path(arena, &.{"there"}));
        for (0..256) |n| {
            const next = switch (step) {
                .done => |done| {
                    c.text = done.text;
                    c.is_error = done.is_error;
                    if (w.trace) std.debug.print("call {d}: {s}\n", .{ c.name, c.text });
                    return;
                },
                .call => |next| next,
            };
            const phase = try phaseOf(arena, next.input);
            // The user edits a file that the command changed too, before the changes come back.
            if (phase == .land and !c.calm and random.boolean()) {
                try w.write(arena, &.{ here[w.root.len + 1 ..], "/user.txt" }, "mine\n");
                c.edited = true;
            }
            if (phase == .run) if (c.gate) |gate| {
                c.gate = null;
                try gate.wait(w.io);
            };
            const chance: u32 = if (phase == .run) 2 else 16;
            const cut = !c.calm and random.uintLessThan(u32, chance) == 0 and
                !(c.steady and phase == .run);
            // One kill in eight comes before bash opens the step's output.
            const most_ms: u32 = if (random.uintLessThan(u32, 8) == 0) 2 else 900;
            const kill_ms: ?u32 = if (cut) random.uintLessThan(u32, most_ms) else null;
            const id = try arena.print("{d}.{d}", .{ c.name, n });
            const reply = try c.process(arena, next.input, .{ .id = id, .kill_ms = kill_ms });
            step = try call.next(arena, reply orelse "The connection to the hand was lost.", reply == null);
        }
        return error.NoProgress;
    }

    /// The step of `offload.sh` that `input` runs, which its first argument names.
    fn phaseOf(arena: std.mem.Allocator, input: []const u8) !enum { run, land, other } {
        const Input = struct { argv: []const []const u8 };
        const parsed = try std.json.parseFromSliceLeaky(Input, arena, input, .{ .ignore_unknown_fields = true });
        const name = parsed.argv[4];
        if (std.mem.eql(u8, name, "run")) return .run;
        return if (std.mem.eql(u8, name, "land")) .land else .other;
    }

    /// The call no longer holds the others back.
    fn pass(c: *Caller) void {
        const gate = c.gate orelse return;
        _ = gate.left.fetchSub(1, .acq_rel);
        c.gate = null;
    }

    const Process = struct { id: []const u8, kill_ms: ?u32 };

    /// Runs one step as a hand does, in a process group of its own. Null when the sim killed it.
    fn process(c: *Caller, arena: std.mem.Allocator, input: []const u8, p: Process) !?[]const u8 {
        const w = c.world;
        const Input = struct { argv: []const []const u8, stdin: []const u8 };
        const parsed = try std.json.parseFromSliceLeaky(Input, arena, input, .{});
        try w.write(arena, &.{ "log.in.", p.id }, parsed.stdin);
        const in = try w.path(arena, &.{ "log.in.", p.id });
        const out = try w.path(arena, &.{ "log.out.", p.id });
        const head: []const []const u8 = &.{
            "bash", "-c", "in=$1 out=$2; shift 2; exec \"$@\" <\"$in\" >\"$out\" 2>&1", "sim", in, out,
        };
        var child = try std.process.spawn(w.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ head, parsed.argv }),
            .environ_map = w.environ,
            .pgid = 0,
            .stdin = .ignore,
        });
        const pid = child.id.?;
        var killer = try w.io.concurrent(kill, .{ w.io, pid, p.kill_ms orelse deadline_s * 1000 });
        const term = child.wait(w.io) catch |err| {
            _ = killer.cancel(w.io);
            return err;
        };
        const killed = killer.cancel(w.io);
        if (killed and p.kill_ms == null) return error.Stuck;
        // A kill before bash opens its output leaves none to read.
        if (killed or !term.success()) return null;
        const text = (try w.read(arena, &.{ "log.out.", p.id })).?;
        return try arena.print("{{\"status\":0,\"stdout\":{f}}}", .{std.json.fmt(text, .{})});
    }

    /// Returns whether it killed the group before the step ended.
    fn kill(io: Io, pid: std.posix.pid_t, after_ms: u32) bool {
        io.sleep(.fromMilliseconds(after_ms), .awake) catch return false;
        std.posix.kill(-pid, .KILL) catch return false;
        return true;
    }
};

/// Runs a caller as a task. `runSeed` reads the name of its error.
fn runCaller(c: *Caller, arena: *std.heap.ArenaAllocator) void {
    c.run(arena.allocator()) catch |err| {
        c.failure = @errorName(err);
    };
}

fn runSeed(init: std.process.Init, root: []const u8, seed: u64, trace: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try init.environ_map.clone(arena);
    const path = environ.get("PATH") orelse "/usr/bin:/bin";
    try environ.put("PATH", try arena.print("{s}/shims:{s}", .{ root, path }));
    const w: World = .{
        .gpa = init.gpa,
        .io = init.io,
        .root = root,
        .environ = &environ,
        .trace = trace,
    };
    var rng: std.Random.DefaultPrng = .init(seed);
    const random = rng.random();
    const count = random.intRangeAtMost(u32, 2, max_calls);
    _ = try w.bash(arena, shims, &.{});
    _ = try w.bash(arena, setup, &.{"here0 here1 here2 here3 here4"});
    const orphaned = random.boolean();
    if (orphaned) {
        try Dir.cwd().createDirPath(w.io, try w.path(arena, &.{"there/.git/zeptos"}));
        try w.write(arena, &.{"there/.git/zeptos/lock"}, "99999999 gone 1\n");
    }
    // One call finds the dead lock and stalls, another takes it over and runs its command meanwhile.
    const slow = orphaned and random.uintLessThan(u32, 4) == 0;
    if (slow) for ([_][]const u8{ "log.slow", "log.long" }) |name|
        try Dir.cwd().createDirPath(w.io, try w.path(arena, &.{name}));
    try leaveRefLocks(w, arena, orphaned);
    var before: [max_calls + 1][]const u8 = undefined;
    for (&before, clones) |*state, name| state.* = try w.bash(arena, userState, &.{name});

    var callers: [max_calls]Caller = undefined;
    var arenas: [max_calls]std.heap.ArenaAllocator = undefined;
    var tasks: [max_calls]Io.Future(void) = undefined;
    var gate: Gate = .{ .left = .init(count) };
    const together = random.boolean() or orphaned;
    for (callers[0..count], arenas[0..count], tasks[0..count], 0..) |*c, *a, *task, i| {
        c.* = .{ .world = w, .index = @intCast(i), .name = @intCast(i), .seed = random.int(u64) };
        c.steady = slow;
        if (together) c.gate = &gate;
        a.* = .init(init.gpa);
        task.* = try w.io.concurrent(runCaller, .{ c, a });
    }
    defer for (arenas[0..count]) |*a| a.deinit();
    for (tasks[0..count]) |*task| task.await(w.io);
    for (callers[0..count]) |*c| {
        if (c.failure) |name| {
            std.debug.print("call {d}: {s}\n", .{ c.name, name });
            return error.CallFailed;
        }
        try check(c, arena);
    }
    try checkAfter(w, arena, random.int(u64));
    // The last call from `here0` cleared an old lock, so its ref names what that call brought back.
    if (orphaned and try w.read(arena, &.{ "here0/", try handRef(arena) }) == null)
        return error.RefStillLocked;
    for (before, clones) |was, name| {
        const now = try w.bash(arena, userState, &.{name});
        if (!std.mem.eql(u8, was, now)) {
            std.debug.print("{s} was\n{s}and is\n{s}", .{ name, was, now });
            return error.UserStateChanged;
        }
    }
    if (try w.read(arena, &.{"log.overlap"})) |text| {
        std.debug.print("{s}", .{text});
        return error.TwoAtOnce;
    }
}

/// Leaves the lock files of a git that died while it wrote a ref: the workspace's own ref there,
/// and the hand's ref in `here0`. The latter can belong to a live call unless it is old.
fn leaveRefLocks(w: World, arena: std.mem.Allocator, old: bool) !void {
    const refs = "/.git/refs/worktree/zeptos";
    for ([_][]const u8{ "there", "here0" }) |name|
        try Dir.cwd().createDirPath(w.io, try w.path(arena, &.{ name, refs }));
    if (old) try w.write(arena, &.{ "there", refs, "/synced.lock" }, "");
    try w.write(arena, &.{ "here0/", try handRef(arena), ".lock" }, "");
    if (old) _ = try w.bash(arena, "touch -t 202001010000 \"$1\"", &.{
        try w.path(arena, &.{ "here0/", try handRef(arena), ".lock" }),
    });
}

/// The file of the ref that a call from a clone moves to what the hand `cloud` ran last.
fn handRef(arena: std.mem.Allocator) ![]const u8 {
    return arena.print(".git/refs/worktree/zeptos/{x}", .{std.hash.Wyhash.hash(0, "cloud")});
}

const clones = [max_calls + 1][]const u8{ "there", "here0", "here1", "here2", "here3", "here4" };

/// O4 and O6 for one call, whatever killed it.
fn check(c: *const Caller, arena: std.mem.Allocator) !void {
    const w = c.world;
    const here = try arena.print("here{d}/", .{c.index});
    const name = try arena.print("{d}", .{c.name});
    const line = try arena.print("{d}\n", .{c.name});
    const runs = try countRuns(w, arena, c.name);
    if (runs > 1) return error.RanTwice;
    if (std.mem.startsWith(u8, c.text, "The command did not run") and runs != 0)
        return error.RanAndDenied;
    if (runs == 1) {
        const saw = try w.read(arena, &.{ "log.saw.", name }) orelse "";
        const own = try arena.print("here{d}\n", .{c.index});
        if (saw.len > 0 and !std.mem.eql(u8, saw, own)) return error.WrongFiles;
    }
    const landed = try w.read(arena, &.{ here, "out-", name, ".txt" });
    if (runs == 0 and landed != null) return error.LandedWithoutRun;
    const user = try w.read(arena, &.{ here, "user.txt" }) orelse return error.UserEditLost;
    if (c.edited and !std.mem.eql(u8, user, "mine\n")) return error.UserEditLost;
    if (c.is_error) return;
    if (runs != 1) return error.SuccessWithoutRun;
    // The command printed a byte that is not UTF-8 before its line.
    const printed = try arena.print("a?printed by {d}", .{c.name});
    if (std.mem.indexOf(u8, c.text, printed) == null) return error.WrongOutput;
    if (!std.mem.eql(u8, landed orelse "", line)) return error.NotLanded;
    const shared = try w.read(arena, &.{ here, "shared.txt" }) orelse "";
    if (!std.mem.eql(u8, shared, line)) return error.NotLanded;
    if (try w.read(arena, &.{ here, "gone.txt" }) != null) return error.NotLanded;
    if (!c.edited and !std.mem.eql(u8, user, "theirs\n")) return error.NotLanded;
    const named = std.mem.indexOf(u8, c.text, "kept its own version:\nuser.txt") != null;
    if (named != c.edited) return error.WrongReport;
}

/// O2, O3 and O5: a call without faults succeeds whatever the killed ones left, and a workspace with a
/// change of its own then refuses the next one.
fn checkAfter(w: World, arena: std.mem.Allocator, seed: u64) !void {
    var last: Caller = .{ .world = w, .index = 0, .name = 8, .seed = seed, .calm = true };
    try last.run(arena);
    if (last.is_error) {
        std.debug.print("{s}\n", .{last.text});
        return error.Blocked;
    }
    if (try countRuns(w, arena, 8) != 1) return error.Blocked;
    // It printed 40,013 bytes, 40,000 of them characters of two bytes. The last 30,000 start inside
    // a character, whose second byte goes too, uncounted.
    if (std.mem.indexOf(u8, last.text, "[10013 earlier bytes not shown]\né") == null)
        return error.WrongOutput;
    if (std.mem.indexOf(u8, last.text, "éprinted by 8") == null) return error.WrongOutput;
    if (!std.unicode.utf8ValidateSlice(last.text)) return error.WrongOutput;
    try w.write(arena, &.{"there/own.txt"}, "own\n");
    var refused: Caller = .{ .world = w, .index = 1, .name = 9, .seed = seed +% 1, .calm = true };
    try refused.run(arena);
    const own = try w.read(arena, &.{"there/own.txt"}) orelse "";
    if (!std.mem.eql(u8, own, "own\n")) return error.OwnChangeLost;
    if (!refused.is_error or try countRuns(w, arena, 9) != 0) return error.OwnChangeIgnored;
}

fn countRuns(w: World, arena: std.mem.Allocator, name: u32) !usize {
    const runs = try w.read(arena, &.{"log.runs"}) orelse return 0;
    var lines = std.mem.tokenizeScalar(u8, runs, '\n');
    var count: usize = 0;
    while (lines.next()) |line| count += @intFromBool(try std.fmt.parseInt(u32, line, 10) == name);
    return count;
}

/// The seed that runs now, for a panic on any thread.
var current: std.atomic.Value(u64) = .init(0);

/// Names the seed before the trace, which `main` cannot do for a panic.
pub const panic = std.debug.FullPanic(panicWithSeed);

fn panicWithSeed(message: []const u8, address: ?usize) noreturn {
    std.debug.print(replay, .{current.load(.monotonic)});
    std.debug.defaultPanic(message, address);
}

const replay = "replay: zig build sim -Dsim=offload -Dseed={d}\n";

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 24;
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    var buffer: [96]u8 = undefined;
    const root = sim_io.scratch(init.io, &buffer, "offload");
    try Dir.cwd().createDirPath(init.io, root);
    defer Dir.cwd().deleteTree(init.io, root) catch {};
    for (first..first + seeds) |seed| {
        current.store(seed, .monotonic);
        errdefer std.debug.print(replay, .{seed});
        try runSeed(init, root, seed, trace);
    }
    std.debug.print("offload sim: {d} seeds from {d}\n", .{ seeds, first });
}
