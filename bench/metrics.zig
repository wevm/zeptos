//! The harness metrics: one command that measures coding-agent harnesses on a fixed set of
//! metrics and writes them as metric lines for Uphill (wevm/uphill), which scores them against the
//! targets in `.agents/uphill/uphill.baseline.yaml` as Google Lighthouse scores a page. Every
//! harness runs the same
//! scenarios against `zeptos-mock --timing --lenient`, which answers at once, so the time a run takes
//! is the harness's own. The mock stamps each request's head and each answer's first and last byte
//! on the monotonic clock this runner reads, so the runner splits a turn into startup, request,
//! render, and tail without hooks inside the harness. Harnesses live in `bench/metrics.zon`.
//!
//! metrics --config FILE --mock PATH [--only a,b] [--var name=PATH]... [--keep]
//!
//! Appends one line per metric to the file at `$UPHILL_METRICS`, or writes the lines to stdout
//! without it. Each line names its harness, such as `zeptos: startup 0.638ms`. Uphill runs the
//! command 5 times and takes the median of each time and peak memory, so one run measures each
//! harness once. A failed scenario prints its reason to stderr and writes no value, except the
//! checks, which write `fail`.
//!
//! The scenarios, each on a fresh home and working directory with its own mock:
//! - **startup:** `--version`, timed from spawn to exit.
//! - **text:** a one-word turn: time to the first main-agent request, to the reply on stdout,
//!   render, tail, peak RSS, and the prompt's bytes.
//! - **tool:** a reply that calls the harness's shell tool with `printf`, then the time from
//!   that reply's last byte to the request that carries the output.
//! - **warm:** three turns in one process, for harnesses whose command keeps a session open.
//! - **faults:** a 429, a 500, and a cut stream, each before a good answer.
//! - **crash:** a tool call that appends to a file and sleeps, SIGKILL to the process group once
//!   the file exists, then the harness's resume command.
//! - **long:** 50 `printf` calls in one turn, each routed by the id of the call before it.
//! - **batch:** one reply of 64 `printf` calls, the engine's default `tool_calls` limit, run side
//!   by side where the harness allows it, as zeptos does with `--parallel-tools`.
//! - **big:** 32 steps whose replies carry 900 KiB of text each, so the last request holds about
//!   29 MiB of history, under the engine's 32 MiB `request_bytes`. A run whose largest request
//!   holds less than every step's text fails.
//! - **storm:** eight processes at once, each refused once by a 429 with `retry-after-ms: 1`.
//! - **compact:** a reply whose usage passes the compaction threshold of a 1,000,000-token
//!   window, so the next boundary sends a summary call before the turn goes on.
//! - **session:** five turns of one session, each a `printf` call and an answer, in one process
//!   for a harness with `turns`, or one resumed process per turn for a CLI with `session`.
const std = @import("std");

const Config = struct {
    /// Peak-memory targets for a harness on a managed runtime, written on its lines.
    runtime_targets: []const RuntimeTarget,
    harnesses: []const Harness,
};

/// A metric's target in MB for a harness on a managed runtime, `js` or `python`.
const RuntimeTarget = struct { runtime: []const u8, metric: []const u8, mb: f64 };

const Argv = []const []const u8;

const Harness = struct {
    id: []const u8,
    title: []const u8,
    kind: []const u8,
    /// The wire format of its model requests: anthropic, responses, or chat.
    family: []const u8,
    label: []const u8 = "",
    /// `js` or `python` for a harness on a managed runtime, which raises the memory targets.
    runtime: []const u8 = "native",
    /// A short name for one of this repository's harnesses. Empty for an alternative.
    tab: []const u8 = "",
    version: ?Argv = null,
    startup: ?Argv = null,
    exec: Argv,
    warm: ?Argv = null,
    /// The session scenario's command, which runs `session_turns` turns in one process with
    /// their prompts numbered.
    turns: ?Argv = null,
    /// The crash scenario's first command, `exec` when null.
    first: ?Argv = null,
    /// The resume command. The crash scenario does not apply without it.
    again: ?Argv = null,
    /// Where `{session}` comes from after a crash: a directory and the suffix of the file whose
    /// name before the suffix is the id.
    session: ?[2][]const u8 = null,
    env: []const [2][]const u8 = &.{},
    files: []const [2][]const u8 = &.{},
    main: []const u8,
    /// The shell tool's name and its input with `{cmd}` for the command.
    tool: ?[2][]const u8 = null,
    install: []const []const u8 = &.{},
    wasm: []const []const u8 = &.{},
    note: []const u8 = "",
};

const prompt = "metrics probe";
const marker = "Metrics ok";
const tool_out = "lh-tool-ok";
const tool_cmd = "printf 'lh-%s' tool-ok";
const crash_id = "lh_crash_call_01";
const crash_cmd = "echo ran >> lh-ran.txt; sleep 30";
const long_steps = 50;
/// Turns of the session scenario.
const session_turns = 5;
/// Calls in the batch scenario's one reply, the engine's default `tool_calls` limit.
const batch_calls = 64;
/// Steps of the big scenario, each reply with `big_pad` bytes of text before its call, so its
/// last request holds about 29 MiB of history, under the engine's 32 MiB `request_bytes`.
const big_steps = 32;
const big_pad = 900 << 10;
/// Text deltas of at most this many bytes, as providers stream text, under the engine's 64 KiB
/// `event_bytes`.
const pad_chunk = 16 << 10;
/// Processes the storm scenario runs at once, each refused once with a 429 that holds
/// `retry-after-ms: 1`, and the least spread of their retries, in ms, that is not lockstep.
const storm_sessions = 8;
const storm_spread_ms = 100;
/// The input tokens the compact scenario's tool reply reports: above the threshold of a
/// 1,000,000-token window, Claude Code's and zeptos's 967,000, so the next boundary compacts.
const compact_tokens = 990_000;
/// Substrings that only a summary request holds: zeptos's request for a provider block, and the
/// summary prompt of Claude Code (`src/core/harness/claude/compact.md`) and zeptos.
const summary_marks = [_][]const u8{ "\"compaction\":{\"type\":\"summarize\"}", "detailed summary of the conversation" };
const run_timeout_ms = 60_000;
/// How long the crash scenario waits for its tool call's file before it calls the call lost.
const crash_wait_ms = 30_000;

/// One process's run: its clock marks, its peak RSS, and what it wrote.
const Outcome = struct {
    ok: bool,
    spawn_us: i64,
    marker_us: ?i64,
    exit_us: i64,
    rss_kb: u64,
    /// User and system CPU time of the process and the children it waited for.
    cpu_us: u64,
    stdout: []const u8,
    stderr: []const u8,
};

/// A record `zeptos-mock --timing` wrote, with its answer's times when it answered.
const Request = struct {
    n: u64,
    at_us: i64,
    body: []const u8,
    first_us: ?i64 = null,
    last_us: ?i64 = null,
    violations: usize = 0,
};

/// How a metric's samples are written: milliseconds, bytes, or a check.
const Unit = enum { ms, bytes, check };

const Samples = struct { unit: Unit, values: std.ArrayList(f64) = .empty };

const Values = std.StringArrayHashMapUnmanaged(Samples);

/// What one harness measured: samples by metric id, and the facts stderr names.
const Result = struct {
    harness: *const Harness,
    available: bool = true,
    reason: []const u8 = "",
    version: []const u8 = "",
    samples: Values = .empty,
    failures: std.ArrayList([]const u8) = .empty,
    violations: std.StringArrayHashMapUnmanaged(void) = .empty,
};

const Ctx = struct {
    /// Scratch for one run, unmapped after it, so the runner holds one run's bytes at a time.
    arena: std.mem.Allocator,
    /// What outlives a run: samples, failures, and versions.
    long: std.mem.Allocator,
    /// Inodes `treeBytes` counted for the current harness, so a hard link counts once.
    inodes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    mock: []const u8,
    vars: std.StringHashMapUnmanaged([]const u8),
    root: []const u8,
    /// This runner's executable, which reruns each harness under `--measure` for its RSS. Null
    /// runs the harness directly and reports no RSS.
    self: ?[]const u8 = null,
    serial: u32 = 0,
    /// With `--keep`, each run's directory stays for inspection: its records, home, and stderr.
    keep: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 4 and std.mem.eql(u8, args[1], "--measure")) {
        return trampoline(io, .{ .rss_path = args[2], .argv = args[3..] });
    }
    var config_path: ?[]const u8 = null;
    var mock: ?[]const u8 = null;
    var only: ?[]const u8 = null;
    var vars: std.StringHashMapUnmanaged([]const u8) = .empty;
    var keep = false;
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        if (std.mem.eql(u8, args[i], "--keep")) {
            keep = true;
            i -= 1;
            continue;
        }
        const name = args[i];
        const value = args[i + 1];
        if (std.mem.eql(
            u8,
            name,
            "--config",
        )) config_path = value else if (std.mem.eql(
            u8,
            name,
            "--mock",
        )) mock = value else if (std.mem.eql(
            u8,
            name,
            "--only",
        )) only = value else if (std.mem.eql(u8, name, "--var")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse usage();
            // An empty path means the option was not given. Commands run in other directories, so
            // a path that exists is made absolute.
            if (eq + 1 < value.len) {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const given = value[eq + 1 ..];
                const n = std.Io.Dir.cwd().realPathFile(io, given, &buffer) catch 0;
                try vars.put(
                    arena,
                    value[0..eq],
                    if (n > 0) try arena.dupe(u8, buffer[0..n]) else given,
                );
            }
        } else usage();
    }
    if (i < args.len and std.mem.eql(u8, args[i], "--keep")) {
        keep = true;
        i += 1;
    }
    if (i != args.len) usage();

    const source = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        config_path orelse usage(),
        arena,
        .limited(1 << 20),
        .of(u8),
        0,
    );
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(
        Config,
        .{ .gpa = init.gpa, .arena = arena, .source = source, .diagnostics = &diagnostics },
    ) catch {
        diagnostics.log(config_path.?);
        std.process.exit(2);
    };

    var nonce: [6]u8 = undefined;
    io.random(&nonce);
    const root = try arena.print("/tmp/zeptos-metrics-{x}", .{nonce});
    try std.Io.Dir.cwd().createDirPath(io, root);
    defer if (!keep) std.Io.Dir.cwd().deleteTree(io, root) catch {};
    if (keep) std.debug.print("metrics: keeping runs in {s}\n", .{root});

    var ctx: Ctx = .{
        .arena = arena,
        .long = arena,
        .io = io,
        .environ = init.environ_map,
        .mock = mock orelse usage(),
        .vars = vars,
        .root = root,
        .self = try std.process.executablePathAlloc(io, arena),
        .keep = keep,
    };
    var results: std.ArrayList(Result) = .empty;
    for (config.harnesses) |*h| {
        if (only) |list| {
            var it = std.mem.splitScalar(u8, list, ',');
            const picked = while (it.next()) |id| {
                if (std.mem.eql(u8, id, h.id)) break true;
            } else false;
            if (!picked) continue;
        }
        try results.append(arena, .{ .harness = h });
        const r = &results.items[results.items.len - 1];
        if (try missing(&ctx, h)) |why| {
            r.available = false;
            r.reason = why;
            std.debug.print("metrics: {s}: {s}\n", .{ h.id, why });
        }
    }

    // Static facts first: versions, install and wasm sizes. Uphill repeats the whole command, so
    // each run measures every harness once, one after another, and host drift hits all alike.
    for (results.items) |*r| if (r.available) try scratched(&ctx, r, measureStatic);
    for (results.items) |*r| if (r.available) try scratched(&ctx, r, measureRound);
    for (results.items) |*r| if (r.available) {
        std.debug.print("metrics: {s}: faults, crash, long turn\n", .{r.harness.id});
        try scratched(&ctx, r, measureOnce);
    };
    ctx.arena = arena;

    for (results.items) |*r| if (r.available) {
        std.debug.print("metrics: {s}: {s}\n", .{ r.harness.id, r.version });
        for (r.violations.keys()) |v| std.debug.print(
            "metrics: {s}: broke contract rule {s}\n",
            .{ r.harness.id, v },
        );
    };

    const text = try metricLines(arena, config, results.items);
    var buffer: [4096]u8 = undefined;
    if (ctx.environ.get("UPHILL_METRICS")) |path| {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer file.close(io);
        var writer = file.writer(io, &buffer);
        try writer.seekTo(try file.length(io));
        try writer.interface.writeAll(text);
        try writer.interface.flush();
    } else {
        // Streaming, so lines stay whole when stdout and stderr share a file.
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.writeAll(text);
        try stdout.interface.flush();
    }
}

/// Renders every harness's measurements as metric lines, one per metric, named by the harness.
/// A metric with several samples in one run, such as the two later turns of the warm scenario,
/// writes their median. A JS harness's memory lines carry their raised target.
fn metricLines(arena: std.mem.Allocator, config: Config, results: []const Result) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (results) |*r| {
        if (!r.available) continue;
        var it = r.samples.iterator();
        while (it.next()) |entry| {
            const samples = entry.value_ptr.values.items;
            if (samples.len == 0) continue;
            const v = try medianOf(arena, samples);
            try w.print("{s}: {s} ", .{ r.harness.id, entry.key_ptr.* });
            switch (entry.value_ptr.unit) {
                .ms => try w.print("{d:.3}ms", .{v}),
                .bytes => try w.print("{d:.0}B", .{v}),
                .check => try w.writeAll(if (v == 1) "pass" else "fail"),
            }
            for (config.runtime_targets) |t| {
                if (!std.mem.eql(u8, t.runtime, r.harness.runtime)) continue;
                if (std.mem.eql(u8, t.metric, entry.key_ptr.*)) try w.print(
                    " target {d}MB",
                    .{t.mb},
                );
            }
            try w.writeAll("\n");
        }
    }
    return out.written();
}

/// Runs `measure` with a fresh scratch arena on pages that go back to the system after it.
fn scratched(ctx: *Ctx, r: *Result, comptime measure: anytype) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    ctx.arena = scratch.allocator();
    try measure(ctx, r);
}

fn usage() noreturn {
    std.debug.print(
        "usage: metrics --config FILE --mock PATH [--only a,b] [--var name=PATH]... [--keep]\n",
        .{},
    );
    std.process.exit(2);
}

/// Replaces each `{name}` whose name `values` holds. Any other brace stays, so JSON passes through.
fn subst(
    arena: std.mem.Allocator,
    text: []const u8,
    values: *const std.StringHashMapUnmanaged([]const u8),
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '{') {
            var j = i + 1;
            while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
            if (j < text.len and j > i + 1 and text[j] == '}') if (values.get(
                text[i + 1 .. j],
            )) |value| {
                try out.appendSlice(arena, value);
                i = j + 1;
                continue;
            };
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

/// The names in `text` written as `{name}`.
fn placeholders(
    arena: std.mem.Allocator,
    text: []const u8,
    into: *std.ArrayList([]const u8),
) !void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '{')) |at| {
        var j = at + 1;
        while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_')) j += 1;
        if (j < text.len and j > at + 1 and text[j] == '}') try into.append(
            arena,
            text[at + 1 .. j],
        );
        i = at + 1;
    }
}

const runtime_names = [_][]const u8{ "base", "home", "work", "prompt", "session", "cmd" };

/// Why the harness cannot run here, or null: a path it names was not given or does not exist.
fn missing(ctx: *Ctx, h: *const Harness) !?[]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const argvs = [_]?Argv{ h.version, h.startup, h.exec, h.warm, h.turns, h.first, h.again };
    for (argvs) |maybe| if (maybe) |argv| for (argv) |arg| try placeholders(ctx.arena, arg, &names);
    for (h.install) |p| try placeholders(ctx.arena, p, &names);
    for (h.wasm) |p| try placeholders(ctx.arena, p, &names);
    for (names.items) |name| {
        const runtime = for (runtime_names) |r| {
            if (std.mem.eql(u8, r, name)) break true;
        } else false;
        if (!runtime and ctx.vars.get(name) == null) return try ctx.arena.print(
            "not installed: pass -Dmetrics-{s}=PATH",
            .{name},
        );
    }
    for (h.install) |p| {
        const path = try subst(ctx.arena, p, &ctx.vars);
        std.Io.Dir.cwd().access(
            ctx.io,
            path,
            .{},
        ) catch return try ctx.arena.print("not installed: {s} does not exist", .{path});
    }
    for (h.wasm) |p| {
        const path = try subst(ctx.arena, p, &ctx.vars);
        std.Io.Dir.cwd().access(
            ctx.io,
            path,
            .{},
        ) catch return try ctx.arena.print("not built: {s} does not exist", .{path});
    }
    return null;
}

fn add(ctx: *Ctx, r: *Result, metric: []const u8, unit: Unit, sample: f64) !void {
    const entry = try r.samples.getOrPut(ctx.long, metric);
    if (!entry.found_existing) entry.value_ptr.* = .{ .unit = unit };
    try entry.value_ptr.values.append(ctx.long, sample);
}

fn fail(ctx: *Ctx, r: *Result, comptime format: []const u8, args: anytype) !void {
    const text = try ctx.long.print(format, args);
    std.debug.print("metrics: {s}: {s}\n", .{ r.harness.id, text });
    try r.failures.append(ctx.long, text);
}

fn ms(us: i64) f64 {
    return @as(f64, @floatFromInt(us)) / 1000.0;
}

fn measureStatic(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    r.version = h.label;
    if (h.version) |argv| {
        const run = try prepare(ctx, h, "version");
        const out = try execute(ctx, run, argv, null);
        const text = std.mem.trim(
            u8,
            if (out.stdout.len > 0) out.stdout else out.stderr,
            " \n\r\t",
        );
        r.version = try ctx.long.dupe(
            u8,
            text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len],
        );
    }
    // Hard links count once within a harness, never against another: uv links one cached copy
    // into every Python prefix, so a shared set dropped each later row's dependencies.
    ctx.inodes.clearRetainingCapacity();
    var install: u64 = 0;
    for (h.install) |p| install += try treeBytes(ctx, try subst(ctx.arena, p, &ctx.vars));
    if (h.install.len > 0) try add(ctx, r, "install-size", .bytes, @floatFromInt(install));
    var wasm: u64 = 0;
    for (h.wasm) |p| wasm += try gzipBytes(ctx, try subst(ctx.arena, p, &ctx.vars));
    if (h.wasm.len > 0) try add(ctx, r, "wasm-size", .bytes, @floatFromInt(wasm));
}

fn isTest(name: []const u8) bool {
    for ([_][]const u8{
        ".test.ts",
        ".test-d.ts",
        ".test.js",
        ".test-d.js",
    }) |suffix| if (std.mem.endsWith(u8, name, suffix)) return true;
    return false;
}

/// The bytes of a file, or of every regular file under a directory, leaving out colocated tests
/// and symbolic links, which point at files counted elsewhere or outside the install.
fn treeBytes(ctx: *Ctx, path: []const u8) !u64 {
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(ctx.io, path, .{});
    if (stat.kind != .directory) {
        // npm hard-links a platform binary into two packages, as Claude Code's is.
        if ((try ctx.inodes.getOrPut(ctx.long, @intCast(stat.inode))).found_existing) return 0;
        return stat.size;
    }
    var dir = try cwd.openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var total: u64 = 0;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        const child = try std.fs.path.join(ctx.arena, &.{ path, entry.name });
        switch (entry.kind) {
            .directory => total += try treeBytes(ctx, child),
            .file => if (!isTest(entry.name)) {
                total += try treeBytes(ctx, child);
            },
            else => {},
        }
    }
    return total;
}

/// The bytes of a file after gzip at level 9, the size a server sends it at without brotli.
fn gzipBytes(ctx: *Ctx, path: []const u8) !u64 {
    const data = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20));
    var sink_buffer: [64 * 1024]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buffer);
    const window = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
    var compress = try std.compress.flate.Compress.init(&sink.writer, window, .gzip, .level_9);
    try compress.writer.writeAll(data);
    try compress.finish();
    try sink.writer.flush();
    return sink.fullCount();
}

/// A run's fresh directories and the values its commands are written with.
const Run = struct {
    dir: []const u8,
    home: []const u8,
    work: []const u8,
    rec: []const u8,
    values: std.StringHashMapUnmanaged([]const u8),
    env: *std.process.Environ.Map,
    mock: ?Mock = null,
};

fn prepare(ctx: *Ctx, h: *const Harness, name: []const u8) !Run {
    ctx.serial += 1;
    const dir = try ctx.arena.print("{s}/{s}-{s}-{d}", .{ ctx.root, h.id, name, ctx.serial });
    const home = try std.fs.path.join(ctx.arena, &.{ dir, "home" });
    const work = try std.fs.path.join(ctx.arena, &.{ dir, "work" });
    const rec = try std.fs.path.join(ctx.arena, &.{ dir, "rec" });
    for ([_][]const u8{ home, work, rec }) |d| try std.Io.Dir.cwd().createDirPath(ctx.io, d);
    var values = try ctx.vars.clone(ctx.arena);
    try values.put(ctx.arena, "home", home);
    try values.put(ctx.arena, "work", work);
    try values.put(ctx.arena, "prompt", prompt);
    const env = try ctx.arena.create(std.process.Environ.Map);
    env.* = try ctx.environ.clone(ctx.arena);
    try env.put("HOME", home);
    // Some harnesses take their directory from `PWD` rather than the process's cwd, as opencode
    // does, so it names the run's working directory too.
    try env.put("PWD", work);
    return .{ .dir = dir, .home = home, .work = work, .rec = rec, .values = values, .env = env };
}

/// Starts the run's mock on `script`, then writes the harness's files and environment, which
/// name its origin.
fn serve(ctx: *Ctx, run: *Run, h: *const Harness, script: []const u8) !void {
    const path = try std.fs.path.join(ctx.arena, &.{ run.dir, "script.json" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = script });
    run.mock = try .start(ctx, path, run.rec);
    try run.values.put(ctx.arena, "base", run.mock.?.base_url);
    for (h.files) |file| {
        const target = try std.fs.path.join(ctx.arena, &.{ run.home, file[0] });
        try std.Io.Dir.cwd().createDirPath(ctx.io, std.fs.path.dirname(target).?);
        try std.Io.Dir.cwd().writeFile(
            ctx.io,
            .{ .sub_path = target, .data = try subst(ctx.arena, file[1], &run.values) },
        );
    }
    for (h.env) |pair| try run.env.put(pair[0], try subst(ctx.arena, pair[1], &run.values));
}

fn finish(ctx: *Ctx, run: *Run) void {
    if (run.mock) |*m| m.stop(ctx.io);
    run.mock = null;
    if (!ctx.keep) std.Io.Dir.cwd().deleteTree(ctx.io, run.dir) catch {};
}

fn nowUs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, 1000));
}

fn killAfter(io: std.Io, pid: std.posix.pid_t, after_ms: u64) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(@intCast(after_ms)), .awake);
    std.posix.kill(-pid, .KILL) catch {};
}

const TrampolineOptions = struct { rss_path: []const u8, argv: []const []const u8 };

/// Runs `argv` with this process's stdio, writes its peak RSS in KiB, its spawn and exit times,
/// and its CPU time to `rss_path`, and exits with its status. The times come from the same
/// monotonic clock as `nowUs` in the runner, so the runner's speed rows leave out this process's
/// own launch.
/// Linux keeps the parent's high-water mark in `ru_maxrss` across `exec`, so a harness forked
/// straight from the runner reported at least the runner's own RSS. This process starts from a
/// fresh `exec` with a small image, and the harness it forks starts from that.
fn trampoline(io: std.Io, options: TrampolineOptions) !void {
    std.debug.assert(options.argv.len > 0);
    std.debug.assert(options.rss_path.len > 0);
    const spawn_us = nowUs(io);
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    const exit_us = nowUs(io);
    const rss = child.resource_usage_statistics.getMaxRss() orelse 0;
    // `wait4` counts the harness and every child it reaped, such as the tool's shell.
    const cpu_us: u64 = if (child.resource_usage_statistics.rusage) |ru| cpu: {
        const user: i64 = @as(i64, ru.utime.sec) * 1_000_000 + ru.utime.usec;
        const system: i64 = @as(i64, ru.stime.sec) * 1_000_000 + ru.stime.usec;
        std.debug.assert(user >= 0);
        break :cpu @intCast(user + system);
    } else 0;
    var text: [96]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = options.rss_path,
        .data = try std.fmt.bufPrint(&text, "{d} {d} {d} {d}", .{
            rss / 1024, spawn_us, exit_us, cpu_us,
        }),
    });
    std.process.exit(switch (term) {
        .exited => |code| code,
        else => 128,
    });
}

/// Runs `argv` in its own process group in the run's working directory, reading stdout until
/// it closes and noting when `watch` first shows in it. A run that outlives `run_timeout_ms` is
/// killed with its group.
fn execute(ctx: *Ctx, run: Run, template: Argv, watch: ?[]const u8) !Outcome {
    // The harness runs under `trampoline` in a fresh copy of this runner, which reports its peak
    // RSS without the runner's own, and its own spawn and exit times.
    const rss_path = try std.fs.path.join(ctx.arena, &.{ run.dir, "rss" });
    const prefix: []const []const u8 = if (ctx.self) |self|
        &.{ self, "--measure", rss_path }
    else
        &.{};
    const argv = try ctx.arena.alloc([]const u8, prefix.len + template.len);
    @memcpy(argv[0..prefix.len], prefix);
    for (argv[prefix.len..], template) |*a, t| a.* = try subst(ctx.arena, t, &run.values);
    const err_path = try std.fs.path.join(ctx.arena, &.{ run.dir, "stderr" });
    const err_file = try std.Io.Dir.cwd().createFile(ctx.io, err_path, .{ .read = true });
    defer err_file.close(ctx.io);

    const spawn_us = nowUs(ctx.io);
    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .path = run.work },
        .environ_map = run.env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = err_file },
        .pgid = 0,
    }) catch |err| return .{
        .ok = false,
        .spawn_us = spawn_us,
        .marker_us = null,
        .exit_us = nowUs(ctx.io),
        .rss_kb = 0,
        .cpu_us = 0,
        .stdout = "",
        .stderr = @errorName(err),
    };
    const pid = child.id.?;
    var timer: std.Io.Group = .init;
    defer timer.cancel(ctx.io);
    try timer.concurrent(ctx.io, killAfter, .{ ctx.io, pid, run_timeout_ms });

    var out: std.ArrayList(u8) = .empty;
    var marker_us: ?i64 = null;
    var buffer: [16 * 1024]u8 = undefined;
    var reader = child.stdout.?.reader(ctx.io, &buffer);
    // One read per pass, so the marker is stamped when its bytes arrive. `readSliceShort` waits
    // for a full buffer or the end, which stamped every marker at exit.
    while (true) {
        reader.interface.fillMore() catch break;
        // Only the new bytes, and the end of the old ones a marker may straddle, are searched:
        // a scan of all of a 29 MiB reply on each read slowed the drain enough to stall the
        // harness on a full pipe.
        const from = if (watch) |w| out.items.len -| (w.len -| 1) else 0;
        try out.appendSlice(ctx.arena, reader.interface.buffered());
        reader.interface.tossBuffered();
        if (marker_us == null) if (watch) |w| {
            if (std.mem.indexOfPos(u8, out.items, from, w) != null) marker_us = nowUs(ctx.io);
        };
    }
    const term = try child.wait(ctx.io);
    const exit_us = nowUs(ctx.io);
    // Children the harness left behind, such as a backgrounded shell, die with the group.
    std.posix.kill(-pid, .KILL) catch {};
    const stderr = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        err_path,
        ctx.arena,
        .limited(1 << 20),
    ) catch "";
    // The trampoline's record, `rss_kb spawn_us exit_us cpu_us`, replaces the runner's own
    // times. A run killed with its group writes none and keeps the runner's.
    const Record = struct { rss_kb: u64 = 0, spawn_us: i64, exit_us: i64, cpu_us: u64 = 0 };
    const record: Record = record: {
        const fallback: Record = .{ .spawn_us = spawn_us, .exit_us = exit_us };
        const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, rss_path, ctx.arena, .limited(96)) catch
            break :record fallback;
        var fields = std.mem.tokenizeScalar(u8, text, ' ');
        const rss_kb = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch
            break :record fallback;
        const own_spawn = std.fmt.parseInt(i64, fields.next() orelse "", 10) catch
            break :record fallback;
        const own_exit = std.fmt.parseInt(i64, fields.next() orelse "", 10) catch
            break :record fallback;
        const cpu_us = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch
            break :record fallback;
        std.debug.assert(own_spawn >= spawn_us);
        std.debug.assert(own_exit >= own_spawn);
        break :record .{
            .rss_kb = rss_kb,
            .spawn_us = own_spawn,
            .exit_us = own_exit,
            .cpu_us = cpu_us,
        };
    };
    return .{
        .ok = term == .exited and term.exited == 0,
        .spawn_us = record.spawn_us,
        .marker_us = marker_us,
        .exit_us = record.exit_us,
        .rss_kb = record.rss_kb,
        .cpu_us = record.cpu_us,
        .stdout = out.items,
        .stderr = stderr,
    };
}

/// Every request the run's mock recorded, in arrival order, with its answer's times.
fn requests(ctx: *Ctx, run: Run) ![]Request {
    var list: std.ArrayList(Request) = .empty;
    var n: u64 = 0;
    while (true) : (n += 1) {
        const req_path = try ctx.arena.print("{s}/req-{d}.json", .{ run.rec, n });
        const text = std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            req_path,
            ctx.arena,
            .limited(16 << 20),
        ) catch break;
        const Record = struct { at_us: i64, body: []const u8, violations: ?[]const []const u8 =
            null };
        const record = try std.json.parseFromSliceLeaky(
            Record,
            ctx.arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        var req: Request = .{
            .n = n,
            .at_us = record.at_us,
            .body = record.body,
            .violations = if (record.violations) |v| v.len else 0,
        };
        const res_path = try ctx.arena.print("{s}/res-{d}.json", .{ run.rec, n });
        if (std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            res_path,
            ctx.arena,
            .limited(4096),
        )) |res_text| {
            const Timing = struct { first_us: i64, last_us: i64 };
            const timing = try std.json.parseFromSliceLeaky(
                Timing,
                ctx.arena,
                res_text,
                .{ .ignore_unknown_fields = true },
            );
            req.first_us = timing.first_us;
            req.last_us = timing.last_us;
        } else |_| {}
        try list.append(ctx.arena, req);
    }
    return list.items;
}

/// Notes the contract rules the harness's requests broke, which `--lenient` let through.
fn noteViolations(ctx: *Ctx, r: *Result, run: Run) !void {
    var n: u64 = 0;
    while (true) : (n += 1) {
        const path = try ctx.arena.print("{s}/req-{d}.json", .{ run.rec, n });
        const text = std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            path,
            ctx.arena,
            .limited(16 << 20),
        ) catch break;
        const Record = struct { violations: ?[]const []const u8 = null };
        const record = try std.json.parseFromSliceLeaky(
            Record,
            ctx.arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        if (record.violations) |list| for (list) |v| if (!r.violations.contains(
            v,
        )) try r.violations.put(ctx.long, try ctx.long.dupe(u8, v), {});
    }
}

fn isMain(h: *const Harness, req: Request) bool {
    return std.mem.indexOf(u8, req.body, h.main) != null;
}

fn measureRound(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    const arena = ctx.arena;
    if (h.startup) |argv| {
        var run = try prepare(ctx, h, "startup");
        defer finish(ctx, &run);
        const out = try execute(ctx, run, argv, null);
        if (out.ok) try add(
            ctx,
            r,
            "startup",
            .ms,
            ms(out.exit_us - out.spawn_us),
        ) else try fail(ctx, r, "startup exited unsuccessfully", .{});
    }

    text: {
        var run = try prepare(ctx, h, "text");
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, .text));
        const out = try execute(ctx, run, h.exec, marker);
        if (!out.ok or out.marker_us == null) {
            try fail(
                ctx,
                r,
                "text turn: exit {s}, stdout {s}, stderr {s}",
                .{ if (out.ok) "ok" else "failed", clip(out.stdout), clip(out.stderr) },
            );
            break :text;
        }
        try noteViolations(ctx, r, run);
        const reqs = try requests(ctx, run);
        const main_req = for (reqs) |q| {
            if (isMain(h, q)) break q;
        } else {
            try fail(ctx, r, "text turn sent no request holding {s}", .{h.main});
            break :text;
        };
        // The mock and this runner read one monotonic clock, so a request outside the process's
        // lifetime means the clocks differ and no speed row can be trusted.
        if (main_req.at_us < out.spawn_us or main_req.at_us > out.exit_us) {
            try fail(
                ctx,
                r,
                "text turn: the mock's clock disagrees with the runner's ({d} us outside the run)",
                .{
                    if (main_req.at_us < out.spawn_us) out.spawn_us - main_req.at_us else main_req.at_us - out.exit_us,
                },
            );
            break :text;
        }
        try add(ctx, r, "request-out", .ms, ms(main_req.at_us - out.spawn_us));
        try add(ctx, r, "first-token", .ms, ms(out.marker_us.? - out.spawn_us));
        try add(ctx, r, "turn-rss", .bytes, @as(f64, @floatFromInt(out.rss_kb)) * 1024.0);
        try add(ctx, r, "turn-cpu", .ms, @as(f64, @floatFromInt(out.cpu_us)) / 1000.0);
        try add(ctx, r, "prompt-size", .bytes, @floatFromInt(main_req.body.len));
        // The answer that carried the word is the last one to start before it showed.
        var first: ?i64 = null;
        var last: ?i64 = null;
        for (reqs) |q| {
            if (q.first_us) |f| if (f <= out.marker_us.?) {
                first = f;
            };
            if (q.last_us) |l| last = if (last) |prev| @max(prev, l) else l;
        }
        if (first) |f| try add(ctx, r, "render", .ms, ms(out.marker_us.? - f));
        if (last) |l| try add(ctx, r, "tail", .ms, ms(out.exit_us - l));
    }

    if (h.tool != null) tool: {
        var run = try prepare(ctx, h, "tool");
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, .tool));
        const out = try execute(ctx, run, h.exec, marker);
        const reqs = try requests(ctx, run);
        const result_req = for (reqs) |q| {
            if (std.mem.indexOf(u8, q.body, tool_out) != null) break q;
        } else {
            try fail(
                ctx,
                r,
                "tool turn: no request carried the tool's output; stdout {s}, stderr {s}",
                .{ clip(out.stdout), clip(out.stderr) },
            );
            break :tool;
        };
        if (!out.ok or out.marker_us == null) {
            try fail(ctx, r, "tool turn ended without the answer: {s}", .{clip(out.stderr)});
            break :tool;
        }
        var call_end: ?i64 = null;
        for (reqs) |q| if (q.n < result_req.n and isMain(h, q)) if (q.last_us) |l| {
            call_end = l;
        };
        if (call_end) |end| try add(ctx, r, "tool-round-trip", .ms, ms(result_req.at_us - end));
    }

    if (h.warm) |argv| warm: {
        var run = try prepare(ctx, h, "warm");
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, .text));
        const out = try execute(ctx, run, argv, marker);
        const line_at = std.mem.lastIndexOf(u8, out.stderr, "metrics {") orelse {
            try fail(ctx, r, "warm turns printed no metrics line: {s}", .{clip(out.stderr)});
            break :warm;
        };
        const line = std.mem.trimEnd(u8, out.stderr[line_at + "metrics ".len ..], "\n");
        const Line = struct { turnUs: []const i64 };
        const parsed = std.json.parseFromSliceLeaky(
            Line,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch {
            try fail(ctx, r, "warm turns printed {s}", .{line});
            break :warm;
        };
        if (!out.ok or parsed.turnUs.len < 2) {
            try fail(ctx, r, "warm turns failed: {s}", .{clip(out.stderr)});
            break :warm;
        }
        for (parsed.turnUs[1..]) |us| try add(ctx, r, "warm-turn", .ms, ms(us));
    }
}

fn measureOnce(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    const arena = ctx.arena;
    for ([_]struct { []const u8, Scenario }{ .{
        "fault-429",
        .fault_429,
    }, .{ "fault-500", .fault_500 }, .{ "fault-cut", .fault_cut } }) |entry| {
        var run = try prepare(ctx, h, entry[0]);
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, entry[1]));
        const out = try execute(ctx, run, h.exec, marker);
        const passed = out.ok and out.marker_us != null;
        if (!passed) try fail(
            ctx,
            r,
            "{s}: exit {s}, stderr {s}",
            .{ entry[0], if (out.ok) "ok" else "failed", clip(out.stderr) },
        );
        try add(ctx, r, entry[0], .check, if (passed) 1 else 0);
    }

    if (h.again != null and h.tool != null) crash: {
        var run = try prepare(ctx, h, "crash");
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, .crash));
        const ran = try std.fs.path.join(arena, &.{ run.work, "lh-ran.txt" });
        // The first command is killed once its tool call has run, the moment a crash costs most.
        {
            const argv = h.first orelse h.exec;
            const resolved = try arena.alloc([]const u8, argv.len);
            for (resolved, argv) |*a, t| a.* = try subst(arena, t, &run.values);
            var child = try std.process.spawn(
                ctx.io,
                .{
                    .argv = resolved,
                    .cwd = .{ .path = run.work },
                    .environ_map = run.env,
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                    .pgid = 0,
                },
            );
            const started = nowUs(ctx.io);
            const appeared = while (nowUs(ctx.io) - started < crash_wait_ms * 1000) {
                if (std.Io.Dir.cwd().access(ctx.io, ran, .{})) |_| break true else |_| {}
                try ctx.io.sleep(.fromMilliseconds(5), .awake);
            } else false;
            if (appeared) try ctx.io.sleep(.fromMilliseconds(200), .awake);
            std.posix.kill(-child.id.?, .KILL) catch {};
            _ = child.wait(ctx.io) catch {};
            if (!appeared) {
                try fail(ctx, r, "crash: the tool call never ran", .{});
                try add(ctx, r, "resume-safe", .check, 0);
                break :crash;
            }
        }
        const before = (try requests(ctx, run)).len;
        if (h.session) |where| if (!try findSession(ctx, r, &run, where)) {
            try add(ctx, r, "resume-safe", .check, 0);
            break :crash;
        };
        try run.values.put(arena, "prompt", "next");
        const out = try execute(ctx, run, h.again.?, marker);
        const reqs = try requests(ctx, run);
        const resumed = for (reqs[before..]) |q| {
            if (isMain(h, q)) break q;
        } else null;
        const lines = std.mem.count(
            u8,
            std.Io.Dir.cwd().readFileAlloc(ctx.io, ran, arena, .limited(4096)) catch "",
            "\n",
        );
        const restored = if (resumed) |q| std.mem.indexOf(u8, q.body, crash_id) != null else false;
        const safe = out.ok and restored and lines == 1;
        if (resumed) |q| try add(ctx, r, "resume", .ms, ms(q.at_us - out.spawn_us));
        if (!safe) try fail(
            ctx,
            r,
            "crash: exit {s}, transcript {s}, the call ran {d} times; stderr {s}",
            .{
                if (out.ok) "ok" else "failed",
                if (restored) "restored" else "lost",
                lines,
                clip(out.stderr),
            },
        );
        try add(ctx, r, "resume-safe", .check, if (safe) 1 else 0);
    }

    if (h.tool != null) long: {
        var run = try prepare(ctx, h, "long");
        defer finish(ctx, &run);
        try serve(ctx, &run, h, try scenarioScript(arena, h, .long));
        const out = try execute(ctx, run, h.exec, marker);
        if (!out.ok or out.marker_us == null) {
            try fail(
                ctx,
                r,
                "long turn: stdout {s}, stderr {s}",
                .{ clip(out.stdout), clip(out.stderr) },
            );
            break :long;
        }
        try add(ctx, r, "step-time", .ms, ms(out.exit_us - out.spawn_us) / long_steps);
        try add(ctx, r, "long-rss", .bytes, @as(f64, @floatFromInt(out.rss_kb)) * 1024.0);
        try add(ctx, r, "long-cpu", .ms, @as(f64, @floatFromInt(out.cpu_us)) / 1000.0 / long_steps);
    }
    if (h.tool != null) try measureBatch(ctx, r);
    if (h.tool != null) try measureBig(ctx, r);
    try measureStorm(ctx, r);
    if (h.tool != null) try measureCompact(ctx, r);
    if (h.tool != null) try measureSession(ctx, r);
}

/// One reply of `batch_calls` calls: from its last byte to the request that carries every
/// result, and the turn's peak memory.
fn measureBatch(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    var run = try prepare(ctx, h, "batch");
    defer finish(ctx, &run);
    try serve(ctx, &run, h, try scenarioScript(ctx.arena, h, .batch));
    const out = try execute(ctx, run, h.exec, marker);
    const reqs = try requests(ctx, run);
    const results = for (reqs) |q| {
        if (std.mem.count(u8, q.body, tool_out) >= batch_calls) break q;
    } else return fail(ctx, r, "batch: no request carried {d} results; stderr {s}", .{
        batch_calls,
        clip(out.stderr),
    });
    if (!out.ok or out.marker_us == null) return fail(ctx, r, "batch: {s}", .{clip(out.stderr)});
    var call_end: ?i64 = null;
    for (reqs) |q| if (q.n < results.n and isMain(h, q)) if (q.last_us) |l| {
        call_end = l;
    };
    std.debug.assert(results.at_us >= out.spawn_us);
    if (call_end) |end| try add(ctx, r, "batch-round-trip", .ms, ms(results.at_us - end));
    try add(ctx, r, "batch-rss", .bytes, @as(f64, @floatFromInt(out.rss_kb)) * 1024.0);
}

/// `big_steps` steps whose replies carry `big_pad` bytes each, so the history nears the
/// engine's request limit: the time per step and the peak memory.
fn measureBig(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    var run = try prepare(ctx, h, "big");
    defer finish(ctx, &run);
    try serve(ctx, &run, h, try scenarioScript(ctx.arena, h, .big));
    const out = try execute(ctx, run, h.exec, marker);
    if (!out.ok or out.marker_us == null) return fail(ctx, r, "big history: {s}", .{
        clip(out.stderr),
    });
    std.debug.assert(out.exit_us >= out.spawn_us);
    // A harness that dropped or truncated history would step faster on a smaller request, so the
    // last request must carry every step's text.
    const largest = try largestRequest(ctx, run);
    if (largest < big_steps * big_pad) return fail(ctx, r, "big history: the largest request " ++
        "holds {d} bytes, under the {d} of history", .{ largest, big_steps * big_pad });
    // The mock checks, routes, and records each 15 MB body before it answers, which is the
    // model's time, not the harness's. The other step metrics start at the mock's last byte.
    const mock_us = try mockLatency(ctx, run);
    std.debug.assert(mock_us <= out.exit_us - out.spawn_us);
    try add(ctx, r, "big-step-time", .ms, ms(out.exit_us - out.spawn_us - mock_us) / big_steps);
    try add(ctx, r, "big-rss", .bytes, @as(f64, @floatFromInt(out.rss_kb)) * 1024.0);
}

/// The size in bytes of the largest request the mock recorded.
fn largestRequest(ctx: *Ctx, run: Run) !u64 {
    var largest: u64 = 0;
    var n: u64 = 0;
    while (true) : (n += 1) {
        const path = try ctx.arena.print("{s}/req-{d}.json", .{ run.rec, n });
        const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch break;
        largest = @max(largest, stat.size);
    }
    std.debug.assert(n > 0 or largest == 0);
    return largest;
}

/// The microseconds the mock spent between reading each request's body and answering it, from
/// its `res-<n>.json` files, which hold no body, so the 29 MiB records stay unread.
fn mockLatency(ctx: *Ctx, run: Run) !i64 {
    var total: i64 = 0;
    var n: u64 = 0;
    // Every request has a record, and some have no answer timing, such as Claude Code's
    // `HEAD /api/hello`, so a missing `res-<n>.json` skips one request and a missing record ends.
    while (true) : (n += 1) {
        const req_path = try ctx.arena.print("{s}/req-{d}.json", .{ run.rec, n });
        std.Io.Dir.cwd().access(ctx.io, req_path, .{}) catch break;
        const path = try ctx.arena.print("{s}/res-{d}.json", .{ run.rec, n });
        const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(4096)) catch
            continue;
        const Timing = struct { body_us: i64, first_us: i64 };
        const timing = try std.json.parseFromSliceLeaky(
            Timing,
            ctx.arena,
            text,
            .{ .ignore_unknown_fields = true },
        );
        std.debug.assert(timing.first_us >= timing.body_us);
        total += timing.first_us - timing.body_us;
    }
    return total;
}

/// `storm_sessions` processes at once, each refused with a 429 that asks for a 1 ms wait: every
/// one ends, and their retries spread over at least `storm_spread_ms`, so a fleet does not retry
/// in lockstep.
fn measureStorm(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    var run = try prepare(ctx, h, "storm");
    defer finish(ctx, &run);
    try serve(ctx, &run, h, try scenarioScript(ctx.arena, h, .storm));
    var futures: [storm_sessions]std.Io.Future(@typeInfo(@TypeOf(execute)).@"fn".return_type.?) =
        undefined;
    for (&futures, 0..) |*future, i| {
        var own = run;
        own.dir = try std.fs.path.join(ctx.arena, &.{ run.dir, try ctx.arena.print("s{d}", .{i}) });
        try std.Io.Dir.cwd().createDirPath(ctx.io, own.dir);
        future.* = try ctx.io.concurrent(execute, .{ ctx, own, h.exec, marker });
    }
    var passed = true;
    for (&futures) |*future| {
        const out = future.await(ctx.io) catch {
            passed = false;
            continue;
        };
        if (!out.ok or out.marker_us == null) passed = false;
    }
    try add(ctx, r, "storm", .check, if (passed) 1 else 0);
    if (!passed) return fail(ctx, r, "storm: a session did not finish", .{});
    var mains: std.ArrayList(Request) = .empty;
    for (try requests(ctx, run)) |q| if (isMain(h, q)) try mains.append(ctx.arena, q);
    if (mains.items.len < 2 * storm_sessions) return fail(ctx, r, "storm: {d} attempts", .{
        mains.items.len,
    });
    var low: i64 = std.math.maxInt(i64);
    var high: i64 = 0;
    for (mains.items[storm_sessions .. 2 * storm_sessions]) |q| {
        low = @min(low, q.at_us);
        high = @max(high, q.at_us);
    }
    std.debug.assert(high >= low);
    try add(ctx, r, "storm-jitter", .check, if (high - low >= storm_spread_ms * 1000) 1 else 0);
}

/// A reply whose usage passes the compaction threshold: the summary call goes out, and the time
/// from the summary's last byte to the main request after it.
fn measureCompact(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    var run = try prepare(ctx, h, "compact");
    defer finish(ctx, &run);
    try serve(ctx, &run, h, try scenarioScript(ctx.arena, h, .compact));
    const out = try execute(ctx, run, h.exec, marker);
    var summary_end: ?i64 = null;
    var next: ?Request = null;
    for (try requests(ctx, run)) |q| {
        const summary = for (summary_marks) |mark| {
            if (std.mem.indexOf(u8, q.body, mark) != null) break true;
        } else false;
        if (summary) {
            summary_end = q.last_us;
            next = null;
        } else if (summary_end != null and next == null and isMain(h, q)) next = q;
    }
    const passed = out.ok and out.marker_us != null and next != null;
    try add(ctx, r, "compact", .check, if (passed) 1 else 0);
    if (!passed) return fail(ctx, r, "compact: summary {s}; stderr {s}", .{
        if (summary_end != null) "sent" else "never sent",
        clip(out.stderr),
    });
    try add(ctx, r, "compact-round-trip", .ms, ms(next.?.at_us - summary_end.?));
}

/// Puts the id of the session file in `where` into `{session}`, or reports why it found none.
fn findSession(ctx: *Ctx, r: *Result, run: *Run, where: [2][]const u8) !bool {
    std.debug.assert(where[0].len > 0);
    std.debug.assert(where[1].len > 0);
    const dir_path = try subst(ctx.arena, where[0], &run.values);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch {
        try fail(ctx, r, "no session directory {s}", .{dir_path});
        return false;
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| if (std.mem.endsWith(u8, entry.name, where[1])) {
        const id = try ctx.arena.dupe(u8, entry.name[0 .. entry.name.len - where[1].len]);
        try run.values.put(ctx.arena, "session", id);
        return true;
    };
    try fail(ctx, r, "no session file ending {s}", .{where[1]});
    return false;
}

/// `session_turns` tool turns of one session: in one process through `turns`, or one process
/// per turn through `exec` and then `again`. The wall and CPU time per turn, and the peak RSS.
fn measureSession(ctx: *Ctx, r: *Result) !void {
    const h = r.harness;
    if (h.turns == null and (h.again == null or h.session == null)) return;
    var run = try prepare(ctx, h, "session");
    defer finish(ctx, &run);
    try serve(ctx, &run, h, try scenarioScript(ctx.arena, h, .session));
    const processes: usize = if (h.turns != null) 1 else session_turns;
    var wall_us: i64 = 0;
    var cpu_us: u64 = 0;
    var rss_kb: u64 = 0;
    var answers: usize = 0;
    for (0..processes) |i| {
        if (h.turns == null) {
            const numbered = try ctx.arena.print("{s} {d}", .{ prompt, i + 1 });
            try run.values.put(ctx.arena, "prompt", numbered);
            if (i > 0 and !try findSession(ctx, r, &run, h.session.?)) return;
        }
        const argv = h.turns orelse if (i == 0) h.exec else h.again.?;
        const out = try execute(ctx, run, argv, null);
        wall_us += out.exit_us - out.spawn_us;
        cpu_us += out.cpu_us;
        rss_kb = @max(rss_kb, out.rss_kb);
        answers += std.mem.count(u8, out.stdout, marker);
        if (!out.ok) return fail(ctx, r, "session: turn {d} failed; stderr {s}", .{
            i + 1,
            clip(out.stderr),
        });
    }
    // One request holds every turn's call, so the session carried its history to the last turn,
    // and every turn printed its answer.
    const carried = for (try requests(ctx, run)) |q| {
        const all = for (1..session_turns + 1) |turn| {
            const id = try ctx.arena.print("lh_s{d}_", .{turn});
            if (std.mem.indexOf(u8, q.body, id) == null) break false;
        } else true;
        if (all) break true;
    } else false;
    if (!carried) return fail(ctx, r, "session: no request held all {d} calls", .{session_turns});
    if (answers < session_turns) return fail(ctx, r, "session: {d} answers", .{answers});
    std.debug.assert(wall_us > 0);
    const turns: f64 = @floatFromInt(session_turns);
    try add(ctx, r, "session-turn", .ms, ms(wall_us) / turns);
    try add(ctx, r, "session-cpu", .ms, @as(f64, @floatFromInt(cpu_us)) / 1000.0 / turns);
    try add(ctx, r, "session-rss", .bytes, @as(f64, @floatFromInt(rss_kb)) * 1024.0);
}

fn clip(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \n\r\t");
    return if (t.len > 300) t[t.len - 300 ..] else t;
}

const Scenario = enum {
    text,
    tool,
    crash,
    long,
    fault_429,
    fault_500,
    fault_cut,
    batch,
    big,
    storm,
    compact,
    session,
};

/// The mock's script for one scenario in the harness's wire format. Exchanges route by body
/// (`when`, `unless`), so title and quota requests, which hold no tool definition, take the
/// plain answer at the end and leave the main agent's answers in order.
fn scenarioScript(arena: std.mem.Allocator, h: *const Harness, scenario: Scenario) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("[\n");
    const text = try textBody(arena, h.family);
    switch (scenario) {
        .text => {},
        .tool => try exchange(
            w,
            h.main,
            tool_out,
            true,
            null,
            try toolBody(arena, h, .{ .id = "lh_tool_call_01", .cmd = tool_cmd }),
        ),
        .crash => try exchange(
            w,
            h.main,
            crash_id,
            true,
            null,
            try toolBody(arena, h, .{ .id = crash_id, .cmd = crash_cmd }),
        ),
        .long => for (0..long_steps) |step| {
            const id = try arena.print("lh_step_{d:0>3}_", .{step});
            const when = if (step == 0) h.main else try arena.print(
                "lh_step_{d:0>3}_",
                .{step - 1},
            );
            try exchange(w, when, id, false, null, try toolBody(arena, h, .{ .id = id, .cmd = tool_cmd }));
        },
        .batch => try exchange(w, h.main, "lh_batch_", false, null, try toolBody(
            arena,
            h,
            .{ .id = "lh_batch_", .cmd = tool_cmd, .calls = batch_calls },
        )),
        .big => for (0..big_steps) |step| {
            const id = try arena.print("lh_big_{d:0>3}_", .{step});
            const when = if (step == 0) h.main else try arena.print("lh_big_{d:0>3}_", .{step - 1});
            const body = try toolBody(arena, h, .{ .id = id, .cmd = tool_cmd, .pad = big_pad });
            try exchange(w, when, id, false, null, body);
        },
        .storm => for (0..storm_sessions) |_| try exchange(w, h.main, null, false, try faultOf(
            h,
            .fault_429,
            text,
        ), ""),
        .compact => {
            // The summary requests take the summary first, whatever else they hold.
            for (summary_marks) |mark| try exchange(w, mark, null, true, null, text);
            try exchange(w, h.main, "lh_compact_", false, null, try toolBody(
                arena,
                h,
                .{ .id = "lh_compact_", .cmd = tool_cmd, .input_tokens = compact_tokens },
            ));
        },
        // Turn N's prompt ends `probe N`, and its later requests hold its call's id.
        .session => for (1..session_turns + 1) |turn| {
            const id = try arena.print("lh_s{d}_", .{turn});
            const when = try arena.print("{s} {d}\"", .{ prompt, turn });
            const body = try toolBody(arena, h, .{ .id = id, .cmd = tool_cmd });
            try exchange(w, when, id, false, null, body);
        },
        .fault_429, .fault_500, .fault_cut => try exchange(
            w,
            h.main,
            null,
            false,
            try faultOf(h, scenario, text),
            "",
        ),
    }
    try exchange(w, null, null, true, null, text);
    try w.writeAll("]\n");
    return out.written();
}

/// The fault scenario's failed answer in the harness's wire format.
fn faultOf(h: *const Harness, scenario: Scenario, text: []const u8) !Fault {
    const openai = !std.mem.eql(u8, h.family, "anthropic");
    return switch (scenario) {
        .fault_429 => .{
            .status = 429,
            .body = if (openai) "{\"error\":{\"message\":\"Rate limit " ++
                "reached.\",\"type\":\"rate_limit_exceeded\",\"code\":\"rate_limit_excee" ++
                "ded\"}}" else "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_err" ++
                "or\",\"message\":\"Number of request tokens has exceeded your " ++
                "per-minute rate limit.\"}}",
        },
        .fault_500 => .{
            .status = 500,
            .body = if (openai) "{\"error\":{\"message\":\"The server had an " ++
                "error.\",\"type\":\"server_error\",\"code\":\"server_error\"}}" else "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"In" ++
                "ternal server error\"}}",
        },
        .fault_cut => .{ .status = 200, .body = text, .cut = 40 },
        else => unreachable,
    };
}

const Fault = struct { status: u16, body: []const u8, cut: ?usize = null };

fn exchange(
    w: *std.Io.Writer,
    when: ?[]const u8,
    unless: ?[]const u8,
    repeat: bool,
    fault: ?Fault,
    sse: []const u8,
) !void {
    const status: u16 = if (fault) |f| f.status else 200;
    const body = if (fault) |f| f.body else sse;
    const sse_type = status == 200;
    var j: std.json.Stringify = .{ .writer = w };
    try j.beginObject();
    if (when) |s| {
        try j.objectField("when");
        try j.write(s);
    }
    if (unless) |s| {
        try j.objectField("unless");
        try j.write(s);
    }
    if (repeat) {
        try j.objectField("repeat");
        try j.write(true);
    }
    if (fault) |f| if (f.cut) |n| {
        try j.objectField("cut");
        try j.write(n);
    };
    try j.objectField("request");
    try j.write(.{ .method = "POST", .path = "/v1/messages", .body = null });
    try j.objectField("response");
    try j.beginObject();
    try j.objectField("status");
    try j.write(status);
    try j.objectField("headers");
    if (sse_type) try j.write(
        .{ .@"content-type" = "text/event-stream" },
    ) else try j.write(
        .{ .@"content-type" = "application/json", .@"retry-after-ms" = "1", .@"retry-after" = "0" },
    );
    try j.objectField("body");
    try j.write(body);
    try j.endObject();
    try j.endObject();
    try w.writeAll(
        if (when == null and unless == null and repeat and fault == null) "\n" else ",\n",
    );
}

fn textBody(arena: std.mem.Allocator, family: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (std.mem.eql(u8, family, "anthropic")) {
        try sseEvent(
            w,
            "message_start",
            .{
                .type = "message_start",
                .message = .{
                    .id = "msg_lh",
                    .type = "message",
                    .role = "assistant",
                    .model = "claude-haiku-5-5",
                    .content = &[_]u32{},
                    .stop_reason = null,
                    .stop_sequence = null,
                    .usage = .{ .input_tokens = 30, .output_tokens = 1 },
                },
            },
        );
        try sseEvent(
            w,
            "content_block_start",
            .{
                .type = "content_block_start",
                .index = 0,
                .content_block = .{ .type = "text", .text = "" },
            },
        );
        try sseEvent(
            w,
            "content_block_delta",
            .{
                .type = "content_block_delta",
                .index = 0,
                .delta = .{ .type = "text_delta", .text = marker ++ "." },
            },
        );
        try sseEvent(w, "content_block_stop", .{ .type = "content_block_stop", .index = 0 });
        try sseEvent(
            w,
            "message_delta",
            .{
                .type = "message_delta",
                .delta = .{ .stop_reason = "end_turn", .stop_sequence = null },
                .usage = .{ .output_tokens = 5 },
            },
        );
        try sseEvent(w, "message_stop", .{ .type = "message_stop" });
    } else if (std.mem.eql(u8, family, "responses")) {
        try sseEvent(
            w,
            "response.created",
            .{
                .type = "response.created",
                .response = .{ .id = "resp_lh", .status = "in_progress" },
            },
        );
        try sseEvent(
            w,
            "response.output_item.added",
            .{
                .type = "response.output_item.added",
                .output_index = 0,
                .item = .{
                    .type = "message",
                    .id = "msg_lh",
                    .role = "assistant",
                    .status = "in_progress",
                    .content = &[_]u32{},
                },
            },
        );
        try sseEvent(
            w,
            "response.output_text.delta",
            .{
                .type = "response.output_text.delta",
                .output_index = 0,
                .item_id = "msg_lh",
                .content_index = 0,
                .delta = marker ++ ".",
            },
        );
        try sseEvent(
            w,
            "response.output_item.done",
            .{
                .type = "response.output_item.done",
                .output_index = 0,
                .item = .{
                    .type = "message",
                    .id = "msg_lh",
                    .role = "assistant",
                    .status = "completed",
                    .content = .{
                        .{ .type = "output_text", .text = marker ++ ".", .annotations = &[_]u32{} },
                    },
                },
            },
        );
        const text: []const Item.Text = &.{.{ .text = marker ++ "." }};
        const items = [_]Item{.message("msg_lh", text)};
        try completed(w, &items);
    } else {
        try chat(
            w,
            .{
                .id = "chatcmpl-lh",
                .object = "chat.completion.chunk",
                .model = "custom-chat",
                .choices = .{
                    .{
                        .index = 0,
                        .delta = .{ .role = "assistant", .content = marker ++ "." },
                        .finish_reason = null,
                    },
                },
            },
        );
        try chat(
            w,
            .{
                .id = "chatcmpl-lh",
                .object = "chat.completion.chunk",
                .model = "custom-chat",
                .choices = .{
                    .{ .index = 0, .delta = @as(struct {}, .{}), .finish_reason = "stop" },
                },
            },
        );
        try chat(
            w,
            .{
                .id = "chatcmpl-lh",
                .object = "chat.completion.chunk",
                .model = "custom-chat",
                .choices = &[_]u32{},
                .usage = .{ .prompt_tokens = 30, .completion_tokens = 5, .total_tokens = 35 },
            },
        );
        try w.writeAll("data: [DONE]\n\n");
    }
    return out.written();
}

/// A reply that calls the harness's shell tool `calls` times with `cmd`, after `pad` bytes of
/// text, and reports `input_tokens` of usage. Call `i` of several has id `id` and `i`.
const Calls = struct {
    id: []const u8,
    cmd: []const u8,
    calls: usize = 1,
    pad: usize = 0,
    input_tokens: u32 = 30,
};

fn toolBody(arena: std.mem.Allocator, h: *const Harness, options: Calls) ![]const u8 {
    std.debug.assert(options.calls >= 1);
    const tool = h.tool.?;
    var values: std.StringHashMapUnmanaged([]const u8) = .empty;
    try values.put(arena, "cmd", options.cmd);
    const input = try subst(arena, tool[1], &values);
    const ids = try arena.alloc([]const u8, options.calls);
    for (ids, 0..) |*id, i| id.* = if (options.calls == 1)
        options.id
    else
        try arena.print("{s}{d:0>2}", .{ options.id, i });
    const pad = try arena.alloc(u8, options.pad);
    @memset(pad, 'x');
    var out: std.Io.Writer.Allocating = .init(arena);
    const reply: Reply = .{
        .tool = tool[0],
        .input = input,
        .ids = ids,
        .pad = pad,
        .message = try arena.print("msg_{s}", .{options.id}),
    };
    if (std.mem.eql(u8, h.family, "anthropic")) {
        try anthropicCalls(&out.writer, reply, options.input_tokens);
    } else if (std.mem.eql(u8, h.family, "responses")) {
        try responsesCalls(arena, &out.writer, reply);
    } else try chatCalls(&out.writer, reply);
    std.debug.assert(out.written().len > 0);
    return out.written();
}

/// One tool reply's parts: the tool, its input, a call per id, and text before the calls.
/// `message` is the reply's own id, as each reply of a real provider has one: LangGraph merges
/// messages that share an id, so a repeated id dropped every step after the first.
const Reply = struct {
    tool: []const u8,
    input: []const u8,
    ids: []const []const u8,
    pad: []const u8,
    message: []const u8,
};

fn anthropicCalls(w: *std.Io.Writer, reply: Reply, input_tokens: u32) !void {
    try sseEvent(w, "message_start", .{
        .type = "message_start",
        .message = .{
            .id = reply.message,
            .type = "message",
            .role = "assistant",
            .model = "claude-haiku-5-5",
            .content = &[_]u32{},
            .stop_reason = null,
            .stop_sequence = null,
            .usage = .{ .input_tokens = input_tokens, .output_tokens = 1 },
        },
    });
    const first: usize = @intFromBool(reply.pad.len > 0);
    if (first == 1) {
        try sseEvent(w, "content_block_start", .{
            .type = "content_block_start",
            .index = 0,
            .content_block = .{ .type = "text", .text = "" },
        });
        var chunks = std.mem.window(u8, reply.pad, pad_chunk, pad_chunk);
        while (chunks.next()) |chunk| try sseEvent(w, "content_block_delta", .{
            .type = "content_block_delta",
            .index = 0,
            .delta = .{ .type = "text_delta", .text = chunk },
        });
        try sseEvent(w, "content_block_stop", .{ .type = "content_block_stop", .index = 0 });
    }
    for (reply.ids, first..) |id, index| {
        try sseEvent(w, "content_block_start", .{
            .type = "content_block_start",
            .index = index,
            .content_block = .{
                .type = "tool_use",
                .id = id,
                .name = reply.tool,
                .input = @as(struct {}, .{}),
            },
        });
        try sseEvent(w, "content_block_delta", .{
            .type = "content_block_delta",
            .index = index,
            .delta = .{ .type = "input_json_delta", .partial_json = reply.input },
        });
        try sseEvent(w, "content_block_stop", .{ .type = "content_block_stop", .index = index });
    }
    try sseEvent(w, "message_delta", .{
        .type = "message_delta",
        .delta = .{ .stop_reason = "tool_use", .stop_sequence = null },
        .usage = .{ .output_tokens = 5 },
    });
    try sseEvent(w, "message_stop", .{ .type = "message_stop" });
}

fn responsesCalls(arena: std.mem.Allocator, w: *std.Io.Writer, reply: Reply) !void {
    try sseEvent(w, "response.created", .{
        .type = "response.created",
        .response = .{ .id = "resp_lh", .status = "in_progress" },
    });
    const first: usize = @intFromBool(reply.pad.len > 0);
    if (first == 1) {
        var chunks = std.mem.window(u8, reply.pad, pad_chunk, pad_chunk);
        while (chunks.next()) |chunk| try sseEvent(w, "response.output_text.delta", .{
            .type = "response.output_text.delta",
            .output_index = 0,
            .item_id = reply.message,
            .content_index = 0,
            .delta = chunk,
        });
    }
    if (first == 1) try sseEvent(w, "response.output_item.done", .{
        .type = "response.output_item.done",
        .output_index = 0,
        .item = .{
            .type = "message",
            .id = reply.message,
            .role = "assistant",
            .status = "completed",
            .content = .{.{ .type = "output_text", .text = reply.pad, .annotations = &[_]u32{} }},
        },
    });
    for (reply.ids, first..) |id, index| {
        const item_id = try arena.print("fc_{s}", .{id});
        try sseEvent(w, "response.output_item.added", .{
            .type = "response.output_item.added",
            .output_index = index,
            .item = .{
                .type = "function_call",
                .id = item_id,
                .call_id = id,
                .name = reply.tool,
                .arguments = "",
                .status = "in_progress",
            },
        });
        try sseEvent(w, "response.function_call_arguments.delta", .{
            .type = "response.function_call_arguments.delta",
            .output_index = index,
            .item_id = item_id,
            .delta = reply.input,
        });
        try sseEvent(w, "response.function_call_arguments.done", .{
            .type = "response.function_call_arguments.done",
            .output_index = index,
            .item_id = item_id,
            .arguments = reply.input,
        });
        try sseEvent(w, "response.output_item.done", .{
            .type = "response.output_item.done",
            .output_index = index,
            .item = .{
                .type = "function_call",
                .id = item_id,
                .call_id = id,
                .name = reply.tool,
                .arguments = reply.input,
                .status = "completed",
            },
        });
    }
    const items = try arena.alloc(Item, first + reply.ids.len);
    const text: []const Item.Text = &.{.{ .text = reply.pad }};
    if (first == 1) items[0] = .message(reply.message, text);
    for (reply.ids, items[first..]) |id, *item| item.* = .{
        .type = "function_call",
        .id = try arena.print("fc_{s}", .{id}),
        .call_id = id,
        .name = reply.tool,
        .arguments = reply.input,
    };
    try completed(w, items);
}

fn chatCalls(w: *std.Io.Writer, reply: Reply) !void {
    const Function = struct { name: []const u8, arguments: []const u8 };
    const Call = struct { index: usize, id: []const u8, type: []const u8, function: Function };
    var chunks = std.mem.window(u8, reply.pad, pad_chunk, pad_chunk);
    while (chunks.next()) |chunk| try chat(w, .{
        .id = "chatcmpl-lh",
        .object = "chat.completion.chunk",
        .model = "custom-chat",
        .choices = .{.{
            .index = 0,
            .delta = .{ .role = "assistant", .content = chunk },
            .finish_reason = null,
        }},
    });
    for (reply.ids, 0..) |id, index| {
        const call: Call = .{
            .index = index,
            .id = id,
            .type = "function",
            .function = .{ .name = reply.tool, .arguments = reply.input },
        };
        try chat(w, .{
            .id = "chatcmpl-lh",
            .object = "chat.completion.chunk",
            .model = "custom-chat",
            .choices = .{.{
                .index = 0,
                .delta = .{ .role = "assistant", .tool_calls = .{call} },
                .finish_reason = null,
            }},
        });
    }
    try chat(w, .{
        .id = "chatcmpl-lh",
        .object = "chat.completion.chunk",
        .model = "custom-chat",
        .choices = .{
            .{ .index = 0, .delta = @as(struct {}, .{}), .finish_reason = "tool_calls" },
        },
    });
    try w.writeAll("data: [DONE]\n\n");
}

/// Writes `response.completed` with every output item again, as the Responses API does. The
/// OpenAI Agents SDK for TypeScript reads the turn's items from this event alone.
fn completed(w: *std.Io.Writer, items: anytype) !void {
    std.debug.assert(@typeInfo(@TypeOf(items)) == .pointer);
    try w.writeAll("event: response.completed\ndata: {\"type\":\"response.completed\"," ++
        "\"response\":{\"id\":\"resp_lh\",\"status\":\"completed\"," ++
        "\"model\":\"gpt-5-codex\",\"output\":");
    try std.json.Stringify.value(items, .{ .emit_null_optional_fields = false }, w);
    try w.writeAll(",\"usage\":{\"input_tokens\":30,\"input_tokens_details\":" ++
        "{\"cached_tokens\":0},\"output_tokens\":5,\"output_tokens_details\":" ++
        "{\"reasoning_tokens\":0},\"total_tokens\":35}}}\n\n");
}

/// One output item of a Responses reply, a message or a function call, as `completed` lists it.
const Item = struct {
    type: []const u8,
    id: []const u8,
    role: ?[]const u8 = null,
    content: ?[]const Text = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    status: []const u8 = "completed",

    const Text = struct {
        type: []const u8 = "output_text",
        text: []const u8,
        annotations: []const u32 = &.{},
    };

    fn message(id: []const u8, content: []const Text) Item {
        std.debug.assert(content.len == 1);
        std.debug.assert(id.len > 0);
        return .{ .type = "message", .id = id, .role = "assistant", .content = content };
    }
};

fn sseEvent(w: *std.Io.Writer, name: []const u8, data: anytype) !void {
    try w.print("event: {s}\ndata: ", .{name});
    try std.json.Stringify.value(data, .{}, w);
    try w.writeAll("\n\n");
}

fn chat(w: *std.Io.Writer, data: anytype) !void {
    try w.writeAll("data: ");
    try std.json.Stringify.value(data, .{}, w);
    try w.writeAll("\n\n");
}

test execute {
    // A process that prints its marker and then works for 300 ms: the marker lands at the print,
    // not at the exit, which is what render and first token measure.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    var ctx: Ctx = .{
        .arena = arena,
        .long = arena,
        .io = std.testing.io,
        .environ = &env,
        .mock = "",
        .vars = .empty,
        .root = dir,
    };
    const run: Run = .{
        .dir = dir,
        .home = dir,
        .work = dir,
        .rec = dir,
        .values = .empty,
        .env = &env,
    };
    const out = try execute(&ctx, run, &.{ "sh", "-c", "echo marker; sleep 0.3" }, "marker");
    try std.testing.expect(out.ok);
    try std.testing.expect(out.exit_us - out.marker_us.? >= 250_000);
}

/// The middle sample, or the upper of the two middle samples.
fn medianOf(arena: std.mem.Allocator, samples: []const f64) !f64 {
    const sorted = try arena.dupe(f64, samples);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    return sorted[sorted.len / 2];
}

/// A `zeptos-mock script` child with timing, leniency, and a record directory.
const Mock = struct {
    child: std.process.Child,
    base_url: []const u8,

    fn start(ctx: *Ctx, path: []const u8, rec: []const u8) !Mock {
        var child = try std.process.spawn(
            ctx.io,
            .{
                .argv = &.{ ctx.mock, "script", path, "--record", rec, "--timing", "--lenient" },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            },
        );
        errdefer child.kill(ctx.io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(ctx.io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        return .{
            .child = child,
            .base_url = try ctx.arena.print("http://127.0.0.1:{s}", .{port}),
        };
    }

    fn stop(self: *Mock, io: std.Io) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        _ = self.child.wait(io) catch {};
    }
};
