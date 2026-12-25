//! Traceability for one packet: every law in `README.md` names an invariant or property that
//! its TLA+ specs define, a spec mutation config, a code mutation in `mutations.json`, and a test
//! that exists in the named Zig file. Every invariant and property in the design config is
//! cited by some law.
//!
//! Usage: trace <chapter dir> [--model]
//!
//! `--model` checks a packet written before its core: each law names its invariant and its spec
//! mutation, and the code mutation, the test, and `mutations.json` land with the core.
//!
//! A law line is a capital letter and a number, the packet's law prefix (`L` for turn, `T` for
//! tools), and looks like:
//! `- **L2. ...** Inv `Name`. Mutation `spec:x`, `code:y`. Test `scenario:name`.`
//!
//! The test is an integration test (`AGENTS.md`, Testing): `scenario:NAME` in
//! `tests/scenarios/scenarios.json`, `replay:TEXT` printed by `tests/replay/replay.zig` or a case
//! in `tests/replay/cases.json`, or `sim:NAME` in `src/sim`. Each mutation names the test in
//! its `check`, so `zig build mutants` can run it against the planted bug. A law whose bug
//! no host can reach names `lab:NAME`, and its mutation states why in `unreachable`. A packet
//! that has not moved off unit tests yet names `zig:path#test name`.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const model_only = args.len == 3 and std.mem.eql(u8, args[2], "--model");
    if (args.len != 2 and !model_only) {
        std.debug.print("usage: trace <chapter dir> [--model]\n", .{});
        std.process.exit(2);
    }
    const dir = args[1];
    const cwd = std.Io.Dir.cwd();
    const read = struct {
        fn f(a: std.mem.Allocator, i: std.Io, d: []const u8, name: []const u8) ![]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(
                i,
                try std.fs.path.join(a, &.{ d, name }),
                a,
                .limited(16 << 20),
            );
        }
    }.f;
    const design = try read(arena, io, dir, "README.md");
    const model = try std.fs.path.join(arena, &.{ dir, "tla" });
    const mutations = if (model_only) "" else try read(arena, io, model, "mutations.json");
    const check = try read(arena, io, model, "check.tsv");
    // The models: each spec that check.tsv names, and all of their text.
    var specs: std.StringArrayHashMapUnmanaged(void) = .empty;
    var rows = std.mem.splitScalar(u8, check, '\n');
    while (rows.next()) |row| {
        if (row.len == 0 or row[0] == '#') continue;
        var f = std.mem.tokenizeAny(u8, row, " \t");
        try specs.put(arena, f.next().?, {});
    }
    if (specs.count() == 0) return error.EmptyCheckTable;
    var texts: std.ArrayList([]const u8) = .empty;
    for (specs.keys()) |name|
        try texts.append(arena, try read(arena, io, model, try arena.print("{s}.tla", .{name})));
    const tla = try std.mem.concat(arena, u8, texts.items);

    var problems: usize = 0;
    var laws: usize = 0;
    var cited: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, design, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(
            u8,
            line,
            "- **",
        ) or line.len < 6 or !std.ascii.isUpper(line[4]) or !std.ascii.isDigit(line[5])) continue;
        laws += 1;
        const id_end = std.mem.indexOfScalar(u8, line[5..], '.') orelse continue;
        const law = line[4 .. 5 + id_end];
        const definitions = [_][]const u8{ " Inv `", " Property `" };
        var found_def = false;
        for (definitions) |key| {
            // A law may name several, as in Inv `One`, `Two`.
            var rest = line;
            var next = key;
            while (token(rest, next)) |name| : (next = ", `") {
                if (next.ptr != key.ptr and !std.mem.startsWith(u8, rest, next)) break;
                rest = rest[std.mem.indexOf(u8, rest, next).? + next.len + name.len + 1 ..];
                found_def = true;
                try cited.append(arena, name);
                const def = try arena.print("\n{s} ==", .{name});
                if (std.mem.indexOf(u8, tla, def) == null) problems += say(
                    law,
                    "names {s}, which the spec does not define",
                    name,
                );
            }
        }
        if (!found_def) problems += say(law, "names no invariant or property", "");

        const spec_mut = token(line, "`spec:") orelse blk: {
            problems += say(law, "names no spec mutation", "");
            break :blk null;
        };
        if (spec_mut) |m| {
            const cfg = try arena.print("-mutation-{s}\t", .{dashed(arena, m)});
            if (std.mem.indexOf(u8, check, cfg) == null) problems += say(
                law,
                "spec mutation {s} has no row in check.tsv",
                m,
            );
        }
        if (model_only) continue;
        const code_mut = token(line, "`code:") orelse blk: {
            problems += say(law, "names no code mutation", "");
            break :blk null;
        };
        if (code_mut) |m| {
            const key = try arena.print("\"id\": \"{s}\"", .{m});
            if (std.mem.indexOf(u8, mutations, key) == null) problems += say(
                law,
                "code mutation {s} is not in mutations.json",
                m,
            );
        }
        const test_name = token(line, " Test `") orelse {
            problems += say(law, "names no test", "");
            continue;
        };
        const colon = std.mem.indexOfScalar(u8, test_name, ':') orelse {
            problems += say(law, "test {s} names no kind", test_name);
            continue;
        };
        const kind = test_name[0..colon];
        const name = test_name[colon + 1 ..];
        // A law whose bug no host can reach names its lab, and its mutation says why.
        if (std.mem.eql(u8, kind, "lab")) {
            if (code_mut == null or !isUnreachable(arena, mutations, code_mut.?)) problems += say(
                law,
                "names lab test {s}, but its code mutation is not marked unreachable",
                test_name,
            );
            continue;
        }
        // A packet that has not moved to integration tests yet still names a unit test.
        if (std.mem.eql(u8, kind, "zig")) {
            const hash = std.mem.indexOfScalar(u8, name, '#') orelse {
                problems += say(law, "test {s} has no #name", name);
                continue;
            };
            const source = cwd.readFileAlloc(io, name[0..hash], arena, .limited(16 << 20)) catch {
                problems += say(law, "test file {s} does not exist", name[0..hash]);
                continue;
            };
            const decl = try arena.print("test \"{s}\"", .{name[hash + 1 ..]});
            if (std.mem.indexOf(u8, source, decl) == null) problems += say(
                law,
                "names test {s}, which does not exist",
                test_name,
            );
            continue;
        }
        // Where the test is defined, and what the mutation's check must hold to run it.
        const where: struct { file: []const u8, holds: []const u8, runs: []const u8 } =
            if (std.mem.eql(u8, kind, "scenario"))
                .{
                    .file = "tests/scenarios/scenarios.json",
                    .holds = try arena.print("\"name\": \"{s}\"", .{name}),
                    .runs = name,
                }
            else if (std.mem.eql(u8, kind, "replay"))
                .{ .file = "tests/replay/replay.zig", .holds = name, .runs = "replay" }
            else if (std.mem.eql(u8, kind, "sim"))
                .{
                    .file = try arena.print("src/sim/{s}.zig", .{name}),
                    .holds = "",
                    .runs = try arena.print("-Dsim={s}", .{name}),
                }
            else {
                const kinds = "a scenario, replay, or sim test";
                problems += say(law, "test {s} is not " ++ kinds, test_name);
                continue;
            };
        const source = cwd.readFileAlloc(io, where.file, arena, .limited(16 << 20)) catch {
            problems += say(law, "test file {s} does not exist", where.file);
            continue;
        };
        const cases = if (std.mem.eql(u8, kind, "replay")) cwd.readFileAlloc(
            io,
            "tests/replay/cases.json",
            arena,
            .limited(16 << 20),
        ) catch "" else "";
        if (std.mem.indexOf(
            u8,
            source,
            where.holds,
        ) == null and std.mem.indexOf(
            u8,
            cases,
            where.holds,
        ) == null) problems += say(law, "names test {s}, which does not exist", test_name);
        if (code_mut) |m| {
            if (!checkRuns(arena, mutations, m, where.runs)) problems += say(
                law,
                "code mutation {s} does not run its test in its check",
                m,
            );
        }
    }
    if (laws == 0) problems += say("README.md", "has no laws", "");

    // Every invariant and property the design configs check is cited by a law, or is TypeOK.
    for (specs.keys()) |name| {
        const lower = try std.ascii.allocLowerString(arena, name);
        const config = try read(arena, io, model, try arena.print("{s}.cfg", .{lower}));
        problems += checkConfig(config, cited.items);
    }
    std.debug.print("trace {s}: {d} laws, {d} problems\n", .{ dir, laws, problems });
    if (problems != 0) std.process.exit(1);
}

/// Reports each invariant and property that `config` checks and no law cites.
fn checkConfig(config: []const u8, cited: []const []const u8) usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, config, '\n');
    var section = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "INVARIANTS") or std.mem.eql(u8, line, "PROPERTIES")) {
            section = true;
            continue;
        }
        if (line.len == 0 or std.ascii.isUpper(
            line[0],
        ) and std.mem.indexOfScalar(u8, line, ' ') == null and isKeyword(line)) {
            section = false;
            continue;
        }
        if (!section or std.mem.eql(u8, line, "TypeOK")) continue;
        for (cited) |name| {
            if (std.mem.eql(u8, name, line)) break;
        } else problems += say("config", "checks {s}, which no law cites", line);
    }
    return problems;
}

/// Whether mutation `id` in `mutations` is marked unreachable through the hosts.
fn isUnreachable(arena: std.mem.Allocator, mutations: []const u8, id: []const u8) bool {
    const Table = struct { code: []const struct { id: []const u8, @"unreachable": []const u8 =
        "" } };
    const table = std.json.parseFromSliceLeaky(
        Table,
        arena,
        mutations,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    for (table.code) |m| if (std.mem.eql(u8, m.id, id)) return m.@"unreachable".len > 0;
    return false;
}

/// Whether the `check` of mutation `id` in `mutations` holds an argument containing `runs`.
fn checkRuns(
    arena: std.mem.Allocator,
    mutations: []const u8,
    id: []const u8,
    runs: []const u8,
) bool {
    const Table = struct { code: []const struct { id: []const u8, check: []const []const u8 =
        &.{} } };
    const table = std.json.parseFromSliceLeaky(
        Table,
        arena,
        mutations,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    for (table.code) |m| if (std.mem.eql(u8, m.id, id)) {
        for (m.check) |arg| if (std.mem.indexOf(u8, arg, runs) != null) return true;
        return false;
    };
    return false;
}

fn isKeyword(line: []const u8) bool {
    for ([_][]const u8{
        "SPECIFICATION",
        "CONSTANTS",
        "CONSTRAINT",
        "INIT",
        "NEXT",
        "SYMMETRY",
        "VIEW",
        "CHECK_DEADLOCK",
    }) |k| {
        if (std.mem.eql(u8, line, k)) return true;
    }
    return false;
}

/// The text after `key` up to the next backtick.
fn token(line: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, line, start, '`') orelse return null;
    return line[start..end];
}

fn dashed(arena: std.mem.Allocator, name: []const u8) []const u8 {
    const out = arena.dupe(u8, name) catch @panic("out of memory");
    for (out) |*c| if (c.* == '_') {
        c.* = '-';
    };
    return out;
}

fn say(law: []const u8, comptime message: []const u8, arg: []const u8) usize {
    if (comptime std.mem.indexOf(u8, message, "{s}") != null) {
        std.debug.print("{s}: " ++ message ++ "\n", .{ law, arg });
    } else {
        std.debug.print("{s}: " ++ message ++ "\n", .{law});
    }
    return 1;
}
