//! Line coverage of `bindings/zig` under kcov, for `zig build coverage`.
//!
//! kcov reads DWARF line tables, which the LLVM backend writes and the self-hosted x86 backend
//! does not in a form kcov 43 parses, so every binary measured here is built with `use_llvm`.
//! kcov counts lines, not branches. A function no binary references is never compiled, so it
//! has no line table and appears in no report: `report` lists each `src` file that no run saw.
//!
//! Usage:
//!   coverage clean <dir>                         empty `<dir>/runs` and `<dir>/failed`
//!   coverage run <name> kcov|plain <program...>  run a program, under kcov into `runs/<name>`
//!                                                or as it is, and exit 0 whatever it exits
//!   coverage report <kcov> <dir> <src> <floor>  merge every run, write `<dir>/summary.md`,
//!                                                and fail below `<floor>` percent of lines
//!
//! A run under kcov is slower and traced, and a process kcov traces cannot be traced again, so
//! checks that time processes fail more often there. Coverage is measured, not
//! checked, so `run` records a failed program in `failed/<name>` and goes on, and `report` lists
//! each one. `zig build test` and `replay` are the checks.
//!
//! Built with the `wrap` option set, the binary is a stand-in for one program that tests spawn by
//! path, such as `zeptos`: it runs that program under kcov into a run directory of its own, so the
//! lines a child process runs count too. A process has one tracer, and kcov follows the forks of the
//! program it traces, so a stand-in that such a program starts runs its own program as it is.
const std = @import("std");
const options = @import("options");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (options.wrap.len != 0) {
        if (args.len == 4 and std.mem.eql(u8, args[1], start_watch))
            return startWatch(io, args);
        if (args.len == 4 and std.mem.eql(u8, args[1], watch_arg))
            return watch(arena, io, args[2], args[3]);
        return wrap(arena, io, init.environ_map, args);
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "clean")) {
        for ([_][]const u8{ "runs", "failed" }) |sub| {
            const path = try std.fs.path.join(arena, &.{ args[2], sub });
            std.Io.Dir.cwd().deleteTree(io, path) catch {};
            try std.Io.Dir.cwd().createDirPath(io, path);
        }
        return;
    }
    if (args.len >= 5 and std.mem.eql(u8, args[1], "run")) {
        return runProgram(
            arena,
            io,
            init.environ_map,
            args[2],
            std.mem.eql(u8, args[3], "kcov"),
            args[4..],
        );
    }
    if (args.len == 6 and std.mem.eql(u8, args[1], "report")) {
        return report(arena, io, args[2], args[3], args[4], try std.fmt.parseFloat(f64, args[5]));
    }
    std.debug.print(
        "usage: coverage clean <dir> | coverage run <name> kcov|plain <program...> | coverage " ++
            "report <kcov> <dir> <src> <floor>\n",
        .{},
    );
    std.process.exit(2);
}

/// Replaces this process with kcov running the wrapped program on this process's arguments.
fn wrap(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !void {
    // The options hold paths relative to the repository root, and tests spawn this program from
    // other directories. It lives in `<root>/.zig-cache/o/<hash>`.
    const root = try std.fs.path.resolve(
        arena,
        &.{ try std.process.executableDirPathAlloc(io, arena), "../../.." },
    );
    const program = try std.fs.path.resolve(arena, &.{ root, options.wrap });
    const src = try std.fs.path.resolve(arena, &.{ root, options.src });
    if (try traced(arena, io)) {
        const argv = try arena.alloc([]const u8, args.len);
        argv[0] = program;
        for (argv[1..], args[1..]) |*to, from| to.* = from;
        return std.process.replace(io, .{ .argv = argv, .environ_map = environ });
    }
    // Each process writes its own run directory, since kcov runs at once in parallel tests.
    var random: [8]u8 = undefined;
    io.random(&random);
    const out = try arena.print(
        "{s}/{s}/runs/{s}-{x}",
        .{
            root,
            options.dir,
            std.fs.path.basename(program),
            std.mem.readInt(u64, &random, .little),
        },
    );
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        arena,
        &.{
            options.kcov,
            "--skip-solibs",
            try arena.print("--include-path={s}", .{src}),
            out,
            program,
        },
    );
    for (args[1..]) |a| try argv.append(arena, a);
    // `kcov` takes this process's place, so a test that stops the program by its pid, such as a
    // `zeptos hand --listen` it started, signals kcov, which stops the program and writes its run.
    // kcov exits with the program's status.
    const pid = try arena.print("{d}", .{std.os.linux.getpid()});
    const self = try std.process.executablePathAlloc(io, arena);
    var starter = try std.process.spawn(io, .{
        .argv = &.{ self, start_watch, pid, program },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = try starter.wait(io);
    return std.process.replace(io, .{ .argv = argv.items, .environ_map = environ });
}

const start_watch = "--coverage-start-watch";
const watch_arg = "--coverage-watch";

/// Whether another process traces this one.
fn traced(arena: std.mem.Allocator, io: std.Io) !bool {
    const status = try readProc(arena, io, "/proc/self/status");
    const key = "\nTracerPid:\t";
    const at = std.mem.indexOf(u8, status, key) orelse return false;
    return !std.mem.startsWith(u8, status[at + key.len ..], "0\n");
}

/// Starts `watch` and exits, so the watcher is no child of kcov, which waits for its children.
fn startWatch(io: std.Io, args: []const [:0]const u8) !void {
    _ = try std.process.spawn(io, .{
        .argv = &.{ args[0], watch_arg, args[2], args[3] },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

/// Kills the program that kcov `pid` traces once kcov is gone. A test that crashes the program by
/// its pid kills kcov, and Linux lets a traced program run on without its tracer.
fn watch(arena: std.mem.Allocator, io: std.Io, pid: []const u8, program: []const u8) !void {
    const tracer = try processFd(try std.fmt.parseInt(i32, pid, 10));
    const children = try arena.print("/proc/{s}/task/{s}/children", .{ pid, pid });
    const child = found: while (!try ended(tracer, 5)) {
        const text = readProc(arena, io, children) catch continue;
        var it = std.mem.tokenizeAny(u8, text, " \n");
        while (it.next()) |id| {
            // The descriptor names one process, whatever later takes its id.
            const fd = processFd(try std.fmt.parseInt(i32, id, 10)) catch continue;
            var buffer: [4096]u8 = undefined;
            const exe = try arena.print("/proc/{s}/exe", .{id});
            const len = std.Io.Dir.readLinkAbsolute(io, exe, &buffer) catch 0;
            if (std.mem.eql(u8, buffer[0..len], program)) break :found fd;
            _ = std.os.linux.close(fd);
        }
    } else return;
    while (!try ended(tracer, -1)) {}
    _ = std.os.linux.pidfd_send_signal(child, .KILL, null, 0);
}

/// The text of a file under `/proc`, whose size reads as 0, so `readFileAlloc` finds nothing.
fn readProc(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(64 << 10));
}

fn processFd(pid: i32) !i32 {
    const rc = std.os.linux.pidfd_open(pid, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.NoProcess;
    return @intCast(rc);
}

/// Whether the process of `fd` ended, after waiting for up to `timeout_ms`, or without end for -1.
fn ended(fd: i32, timeout_ms: i32) !bool {
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, timeout_ms) > 0;
}

/// Runs `program` from the repository root, under kcov with `under_kcov`, and records a failure.
fn runProgram(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
    under_kcov: bool,
    program: []const [:0]const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    // A program that hangs, as kcov does when a child outlives the program it traces, ends as a
    // failure. kcov writes what it measured when a signal stops it.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "timeout", "--kill-after=60", "1200" });
    if (under_kcov) try argv.appendSlice(arena, &.{
        options.kcov,
        "--skip-solibs",
        try arena.print("--include-path={s}", .{try cwd.realPathFileAlloc(io, options.src, arena)}),
        try arena.print(
            "{s}/runs/{s}",
            .{ try cwd.realPathFileAlloc(io, options.dir, arena), name },
        ),
    });
    for (program) |a| try argv.append(arena, a);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = environ });
    const term = try child.wait(io);
    if (term == .exited and term.exited == 0) return;
    const path = try arena.print("{s}/failed/{s}", .{ options.dir, name });
    try cwd.writeFile(io, .{ .sub_path = path, .data = try arena.print("{any}\n", .{term}) });
    std.debug.print("coverage: {s} failed ({any}), measured anyway\n", .{ name, term });
}

const FileCoverage = struct { path: []const u8, lines: usize, hit: usize, missed: std.ArrayList(
    u32,
) };

fn report(
    arena: std.mem.Allocator,
    io: std.Io,
    kcov: []const u8,
    dir: []const u8,
    src_arg: []const u8,
    floor: f64,
) !void {
    const cwd = std.Io.Dir.cwd();
    // `cobertura.xml` names files by absolute path.
    const src = try cwd.realPathFileAlloc(io, src_arg, arena);
    const runs_path = try std.fs.path.join(arena, &.{ dir, "runs" });
    const merged = try std.fs.path.join(arena, &.{ dir, "merged" });
    cwd.deleteTree(io, merged) catch {};

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ kcov, "--merge", merged });
    var runs = try cwd.openDir(io, runs_path, .{ .iterate = true });
    defer runs.close(io);
    var it = runs.iterate();
    while (try it.next(io)) |entry| if (entry.kind == .directory) try argv.append(
        arena,
        try std.fs.path.join(arena, &.{ runs_path, entry.name }),
    );
    if (argv.items.len == 3) return error.NoRuns;
    const merge = try std.process.run(
        arena,
        io,
        .{
            .argv = argv.items,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        },
    );
    if (!merge.term.success()) {
        std.debug.print("{s}", .{merge.stderr});
        return error.MergeFailed;
    }

    const xml_path = try std.fs.path.join(arena, &.{ merged, "kcov-merged", "cobertura.xml" });
    const xml = try cwd.readFileAlloc(io, xml_path, arena, .limited(256 << 20));
    // `cobertura.xml` names each file relative to `<source>`, the longest prefix kcov stripped.
    const source_root = between(xml, "<source>", "</source>") orelse return error.BadCobertura;

    var files: std.StringArrayHashMapUnmanaged(FileCoverage) = .empty;
    var rest = xml;
    while (std.mem.indexOf(u8, rest, "<class ")) |start| {
        rest = rest[start..];
        const end = std.mem.indexOf(u8, rest, "</class>") orelse return error.BadCobertura;
        const class = rest[0..end];
        rest = rest[end..];
        const name = between(class, "filename=\"", "\"") orelse return error.BadCobertura;
        const path = try std.fs.path.join(arena, &.{ source_root, name });
        if (!std.mem.startsWith(u8, path, src) or !measured(path[src.len..])) continue;
        const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
        const tests = try testLines(arena, text);

        const gop = try files.getOrPut(arena, path);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .path = path,
            .lines = 0,
            .hit = 0,
            .missed = .empty,
        };
        var lines = class;
        while (std.mem.indexOf(u8, lines, "<line ")) |l| {
            lines = lines[l + 6 ..];
            const number = try std.fmt.parseInt(
                u32,
                between(lines, "number=\"", "\"") orelse return error.BadCobertura,
                10,
            );
            const hits = try std.fmt.parseInt(
                u64,
                between(lines, "hits=\"", "\"") orelse return error.BadCobertura,
                10,
            );
            // Lines of `test` blocks run whenever their binary does, so they would only pad the
            // numbers of the code they test.
            if (number == 0 or number > tests.len or tests[number - 1]) continue;
            gop.value_ptr.lines += 1;
            if (hits > 0) gop.value_ptr.hit += 1 else try gop.value_ptr.missed.append(
                arena,
                number,
            );
        }
    }

    // Every source file under `src`, so a file no run compiled shows as unseen.
    var unseen: std.ArrayList([]const u8) = .empty;
    var src_dir = try cwd.openDir(io, src, .{ .iterate = true });
    defer src_dir.close(io);
    var walker = try src_dir.walk(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !measured(entry.path)) continue;
        const path = try std.fs.path.join(arena, &.{ src, entry.path });
        if (!files.contains(path)) try unseen.append(arena, path);
    }
    std.mem.sort([]const u8, unseen.items, {}, lessThan);

    const Sorted = struct {
        fn less(_: void, a: FileCoverage, b: FileCoverage) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    };
    const all = files.values();
    std.mem.sort(FileCoverage, all, {}, Sorted.less);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var lines: usize = 0;
    var hit: usize = 0;
    for (all) |f| {
        lines += f.lines;
        hit += f.hit;
    }
    const total = percent(hit, lines);
    try w.print(
        "# Zig line coverage of bindings/zig\n\n{d} of {d} lines, {d:.2}%, kcov over every run in " ++
            "`{s}`.\n\n",
        .{ hit, lines, total, runs_path },
    );
    try w.writeAll(
        "| File | Lines | Covered | % | Missed lines |\n| --- | ---: | ---: | ---: | --- |\n",
    );
    for (all) |f| {
        try w.print(
            "| {s} | {d} | {d} | {d:.1} | ",
            .{ f.path[src.len + 1 ..], f.lines, f.hit, percent(f.hit, f.lines) },
        );
        try writeRanges(w, f.missed.items);
        try w.writeAll(" |\n");
    }
    if (unseen.items.len != 0) {
        try w.writeAll("\nFiles no run compiled:\n\n");
        // A wasm entry point compiles only for wasm32, where the TypeScript suite runs it.
        for (unseen.items) |path| try w.print(
            "- {s}{s}\n",
            .{
                path[src.len + 1 ..],
                if (std.mem.endsWith(
                    u8,
                    path,
                    "wasm.zig",
                )) " (wasm32 only, run by the TypeScript suite)" else "",
            },
        );
    }
    var failed: std.ArrayList([]const u8) = .empty;
    var failed_dir = try cwd.openDir(
        io,
        try std.fs.path.join(arena, &.{ dir, "failed" }),
        .{ .iterate = true },
    );
    defer failed_dir.close(io);
    var failed_it = failed_dir.iterate();
    while (try failed_it.next(io)) |entry| try failed.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, failed.items, {}, lessThan);
    if (failed.items.len != 0) {
        try w.writeAll("\nRuns that failed and were measured anyway:\n\n");
        for (failed.items) |name| try w.print("- {s}\n", .{name});
    }
    const summary = try std.fs.path.join(arena, &.{ dir, "summary.md" });
    try cwd.writeFile(io, .{ .sub_path = summary, .data = out.written() });

    // The per-directory table on stderr, the build's output.
    var dirs: std.StringArrayHashMapUnmanaged([2]usize) = .empty;
    for (all) |f| {
        const rel = f.path[src.len + 1 ..];
        const top = if (std.mem.indexOfScalar(u8, rel, '/')) |i| rel[0..i] else rel;
        const gop = try dirs.getOrPut(arena, top);
        if (!gop.found_existing) gop.value_ptr.* = .{ 0, 0 };
        gop.value_ptr[0] += f.lines;
        gop.value_ptr[1] += f.hit;
    }
    for (dirs.keys(), dirs.values()) |name, v| std.debug.print(
        "{s:<16} {d:>7} / {d:<7} {d:>6.2}%\n",
        .{ name, v[1], v[0], percent(v[1], v[0]) },
    );
    std.debug.print(
        "{s:<16} {d:>7} / {d:<7} {d:>6.2}%  ({d} files unseen, {d} runs failed, {s})\n",
        .{ "total", hit, lines, total, unseen.items.len, failed.items.len, summary },
    );
    if (lines == 0) {
        std.debug.print("FAIL kcov measured no line, so it traced no program\n", .{});
        std.process.exit(1);
    }
    if (total < floor) {
        std.debug.print(
            "FAIL line coverage {d:.2}% is below the floor {d:.2}%\n",
            .{ total, floor },
        );
        std.process.exit(1);
    }
}

/// For each line of `text`, whether it sits inside a `test` block. zig fmt puts a block's closing
/// brace at the indentation of its `test` line, which ends it.
fn testLines(arena: std.mem.Allocator, text: []const u8) ![]bool {
    var flags: std.ArrayList(bool) = .empty;
    var indent: ?usize = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        const depth = line.len - trimmed.len;
        if (indent) |d| {
            try flags.append(arena, true);
            if (depth == d and std.mem.startsWith(u8, trimmed, "}")) indent = null;
            continue;
        }
        const opens = std.mem.startsWith(
            u8,
            trimmed,
            "test \"",
        ) or std.mem.startsWith(u8, trimmed, "test {");
        try flags.append(arena, opens);
        if (opens and !std.mem.endsWith(u8, trimmed, "}")) indent = depth;
    }
    return flags.items;
}

fn writeRanges(w: *std.Io.Writer, missed: []const u32) !void {
    var i: usize = 0;
    var first = true;
    while (i < missed.len) {
        var j = i;
        while (j + 1 < missed.len and missed[j + 1] == missed[j] + 1) j += 1;
        if (!first) try w.writeAll(", ");
        first = false;
        if (j == i) try w.print(
            "{d}",
            .{missed[i]},
        ) else try w.print("{d}-{d}", .{ missed[i], missed[j] });
        i = j + 1;
    }
}

fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, text, open) orelse return null) + open.len;
    const end = std.mem.indexOfPos(u8, text, start, close) orelse return null;
    return text[start..end];
}

fn percent(part: usize, whole: usize) f64 {
    if (whole == 0) return 100;
    return @as(f64, @floatFromInt(part)) * 100 / @as(f64, @floatFromInt(whole));
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Whether a Zig file under `src` counts: the simulations in `bindings/zig/sim` and files ending in
/// `test.zig`, such as `bindings/zig/sdk/test.zig`, are test code, which would only pad the numbers.
fn measured(path: []const u8) bool {
    const rel = std.mem.trimStart(u8, path, "/");
    if (!std.mem.endsWith(u8, rel, ".zig")) return false;
    if (std.mem.startsWith(u8, rel, "sim/")) return false;
    return !std.mem.endsWith(u8, rel, "test.zig");
}
