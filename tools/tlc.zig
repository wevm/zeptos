//! Runs TLC on every row of a packet's `check.tsv` and requires each row's verdict.
//!
//! Usage: tlc <java> <tla2tools.jar> [--config NAME [--dump PATH]] <spec dir>...
//!
//! With `--config`, only that row runs. `build.zig` makes one step of each row, so the build
//! runner model-checks every config beside the others. With `--dump`, TLC also writes the
//! config's state graph to `PATH.dot` for a lab, so one TLC run serves the row and the lab.
//!
//! A row is `<Spec> <config> <expect>`. `-` must pass. A law name must be the invariant or
//! property TLC reports as violated, so a mutation caught by the wrong law fails the row.
//! `temporal` accepts any liveness violation, for properties TLC reports without a name.
//! A row that must be violated runs one worker, so the first violation TLC reports, and so the
//! verdict, is the same every run. A row that must pass runs `pass_workers`, since its verdict
//! does not depend on which state TLC reaches first, except a row whose graph a lab walks.
const std = @import("std");

/// TLC workers for a row that must pass and dumps no graph: a CI runner's cores.
const pass_workers = "4";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: tlc <java> <tla2tools.jar> [--config NAME] <spec dir>...\n", .{});
        std.process.exit(2);
    }
    const java = args[1];
    const jar = args[2];
    const only: ?[]const u8 = if (std.mem.eql(
        u8,
        args[3],
        "--config",
    ) and args.len >= 6) args[4] else null;
    const dump: ?[]const u8 = if (only != null and std.mem.eql(
        u8,
        args[5],
        "--dump",
    ) and args.len >= 8) args[6] else null;
    const dirs = if (dump != null) args[7..] else if (only != null) args[5..] else args[3..];
    std.debug.assert(dirs.len > 0);
    var failures: usize = 0;
    var rows: usize = 0;
    for (dirs) |dir_path| {
        const table_path = try std.fs.path.join(gpa, &.{ dir_path, "check.tsv" });
        defer gpa.free(table_path);
        const table = try std.Io.Dir.cwd().readFileAlloc(io, table_path, gpa, .limited(1 << 20));
        defer gpa.free(table);
        var lines = std.mem.splitScalar(u8, table, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const spec = fields.next() orelse continue;
            const config = fields.next() orelse return error.BadRow;
            const expect = fields.next() orelse return error.BadRow;
            if (only) |name| if (!std.mem.eql(u8, name, config)) continue;
            rows += 1;
            const verdict = try runOne(
                gpa,
                io,
                .{ .java = java, .jar = jar, .dir = dir_path, .dump = dump },
                .{ .spec = spec, .config = config, .expect = expect },
            );
            if (verdict.ok) {
                std.debug.print("ok   {s}/{s} ({s})\n", .{ dir_path, config, verdict.found });
            } else {
                failures += 1;
                std.debug.print(
                    "FAIL {s}/{s}: expected {s}, got {s}\n",
                    .{ dir_path, config, expect, verdict.found },
                );
            }
        }
    }
    std.debug.print("{d} rows, {d} failed\n", .{ rows, failures });
    // A config that names no row checks nothing, so it fails as a failed row does.
    if (failures != 0 or rows == 0) std.process.exit(1);
}

const Verdict = struct { ok: bool, found: []const u8 };

/// Copies a verdict's text out of TLC's output, which is freed before the caller prints it.
fn keep(found: []const u8) []const u8 {
    const S = struct {
        var storage: [16][128]u8 = undefined;
        var next: usize = 0;
    };
    const slot = &S.storage[S.next % S.storage.len];
    S.next += 1;
    const len = @min(found.len, slot.len);
    @memcpy(slot[0..len], found[0..len]);
    return slot[0..len];
}

/// The TLC to run and where: the spec directory, and the graph a lab walks, if any.
const Setup = struct { java: []const u8, jar: []const u8, dir: []const u8, dump: ?[]const u8 };

/// One row of `check.tsv`.
const Row = struct { spec: []const u8, config: []const u8, expect: []const u8 };

fn runOne(gpa: std.mem.Allocator, io: std.Io, setup: Setup, row: Row) !Verdict {
    const cfg = try gpa.print("{s}.cfg", .{row.config});
    defer gpa.free(cfg);
    const tla = try gpa.print("{s}.tla", .{row.spec});
    defer gpa.free(tla);
    const meta = try gpa.print("/tmp/zeptos-tlc-{s}", .{row.config});
    defer gpa.free(meta);
    const java = setup.java;
    const jar = setup.jar;
    const dir = setup.dir;
    const config = row.config;
    const expect = row.expect;
    const workers = if (std.mem.eql(u8, expect, "-") and setup.dump == null) pass_workers else "1";
    const plain = [_][]const u8{
        java,
        "-XX:+UseParallelGC",
        "-Xss4m",
        "-cp",
        jar,
        "tlc2.TLC",
        "-noGenerateSpecTE",
        "-workers",
        workers,
        "-cleanup",
        "-metadir",
        meta,
        "-config",
        cfg,
        tla,
    };
    const dumped = [_][]const u8{
        java,
        "-XX:+UseParallelGC",
        "-Xss4m",
        "-cp",
        jar,
        "tlc2.TLC",
        "-noGenerateSpecTE",
        "-workers",
        "1",
        "-cleanup",
        "-metadir",
        meta,
        "-dump",
        "dot,actionlabels",
        setup.dump orelse "",
        "-config",
        cfg,
        tla,
    };
    std.debug.assert(config.len > 0);
    const result = try std.process.run(gpa, io, .{
        .argv = if (setup.dump != null) &dumped else &plain,
        .cwd = .{ .path = dir },
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const out = result.stdout;
    const passed = result.term.success() and std.mem.indexOf(
        u8,
        out,
        "No error has been found",
    ) != null;
    if (std.mem.indexOf(u8, out, "Parsing or semantic analysis failed") != null) return .{
        .ok = false,
        .found = "a parse error",
    };
    const found = keep(
        violated(out) orelse if (passed) "-" else "an error without a named violation",
    );
    if (std.mem.eql(u8, expect, "-")) return .{ .ok = passed, .found = found };
    if (std.mem.eql(u8, expect, "temporal")) return .{ .ok = isTemporal(out), .found = found };
    return .{ .ok = std.mem.eql(u8, found, expect), .found = found };
}

fn isTemporal(out: []const u8) bool {
    return std.mem.indexOf(u8, out, "Temporal properties were violated") != null or
        std.mem.indexOf(u8, out, "Error: Temporal property ") != null;
}

/// The name of the invariant or property TLC reports as violated, borrowed from `out`.
fn violated(out: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Error: Temporal property ", "Invariant ", "Action property " }) |prefix| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, out, at, prefix)) |start| : (at = start + 1) {
            const rest = out[start + prefix.len ..];
            const end = std.mem.indexOf(
                u8,
                rest,
                " is violated",
            ) orelse std.mem.indexOf(u8, rest, " was violated") orelse continue;
            if (std.mem.indexOfScalar(u8, rest[0..end], '\n') != null) continue;
            return rest[0..end];
        }
    }
    if (std.mem.indexOf(u8, out, "Temporal properties were violated") != null) return "temporal";
    if (std.mem.indexOf(u8, out, "Deadlock reached") != null) return "deadlock";
    return null;
}

test "violated names the invariant, the action property, or a temporal violation" {
    try std.testing.expectEqualStrings(
        "NoSendAfterCancel",
        violated("Error: Invariant NoSendAfterCancel is violated.\n").?,
    );
    try std.testing.expectEqualStrings(
        "TerminalAbsorbing",
        violated("Error: Action property TerminalAbsorbing is violated.\n").?,
    );
    try std.testing.expectEqualStrings(
        "temporal",
        violated("Error: Temporal properties were violated.\n").?,
    );
    try std.testing.expectEqualStrings(
        "CanFinish",
        violated("Error: Temporal property CanFinish was violated.\n").?,
    );
    try std.testing.expectEqual(
        null,
        violated("Model checking completed. No error has been found.\n"),
    );
}
