//! Traceability for one packet: every law in `README.md` names an invariant or property that
//! its TLA+ specs define, a spec mutation config, a code mutation in `mutations.json`, and a test
//! that exists in the named Zig file. Every invariant and property in the design config is
//! cited by some law.
//!
//! Usage: trace <chapter dir> [--model <table>...]
//!        trace <chapter dir> --proof <name>...
//!
//! `--proof` checks a chapter that only Lean proves. A law names its theorem as Theorem `name` in
//! place of the invariant, and its planted bug in a proof as `proof:x` in place of `spec:x`. The
//! theorems and bugs come from `lean/<Name>.lean`, `lean/<name>.mutations.json`, and
//! `dst/<name>.mutations.json` of each name.
//!
//! `--model` checks a chapter without a pure core. Each law names its invariant and its spec
//! mutation. With `<table>.mutations.json` files, a host follows the model: each law also names a
//! `code:` bug of a table that breaks it and its simulation as the test, which plants every bug of
//! the tables. Without them, those land with the core.
//!
//! A law line is a capital letter and a number, the packet's law prefix (`L` for turn, `T` for
//! tools), and looks like:
//! `- **L2. ...** Inv `Name`. Mutation `spec:x`, `code:y`. Test `scenario:name`.`
//!
//! The test is an integration test (`AGENTS.md`, Testing): `scenario:NAME` in
//! `tests/scenarios/scenarios.json`, `replay:TEXT` printed by `tests/replay/replay.zig` or a case
//! in `tests/replay/cases.json`, or `sim:NAME` in `bindings/zig/sim`. Each mutation names the test in
//! its `check`, so `zig build mutants` can run it against the planted bug. A law whose bug
//! no host can reach names `lab:NAME`, and its mutation states why in `unreachable`. A packet
//! that has not moved off unit tests yet names `zig:path#test name` or `blood:path#test name`.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const model_only = args.len >= 3 and std.mem.eql(u8, args[2], "--model");
    if (args.len > 3 and std.mem.eql(u8, args[2], "--proof"))
        return proof(arena, io, args[1], args[3..]);
    if (args.len != 2 and !model_only) {
        std.debug.print(
            "usage: trace <chapter dir> [--model <table>... | --proof <name>...]\n",
            .{},
        );
        std.process.exit(2);
    }
    const dir = args[1];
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
        const law = lawOf(line) orelse continue;
        laws += 1;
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
        if (model_only) {
            if (args.len > 3) problems += try checkHost(arena, io, law, line, args[3..]);
            continue;
        }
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
        problems += try checkTest(arena, io, .{ .law = law, .line = line, .mutation = code_mut, .table = mutations });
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

/// Requires the law of a model without a core to name a planted bug of `tables` that breaks it,
/// and a simulation that exists. Returns the problems found.
fn checkHost(
    arena: std.mem.Allocator,
    io: std.Io,
    law: []const u8,
    line: []const u8,
    tables: []const [:0]const u8,
) !usize {
    var problems: usize = 0;
    const bug = token(line, "`code:") orelse "";
    const breaks = for (tables) |table| {
        const text = try read(arena, io, "", try arena.print("{s}.mutations.json", .{table}));
        if (planted(arena, text, bug, law)) break true;
    } else false;
    if (!breaks) problems += say(law, "code mutation {s} does not break it", bug);
    const key = " Test `sim:";
    const sim = token(line, key) orelse return problems + say(law, "names no simulation", "");
    const path = try arena.print("bindings/zig/sim/{s}.zig", .{sim});
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        problems += say(law, "simulation {s} does not exist", path);
    };
    return problems;
}

/// A law's test, and the planted bug in the core that must fail it.
const Citation = struct {
    law: []const u8,
    line: []const u8,
    mutation: ?[]const u8,
    /// The text of the table that holds the bug.
    table: []const u8,
};

/// Requires the law to name a test that exists, which the `check` of its bug runs. Returns the
/// problems found.
fn checkTest(arena: std.mem.Allocator, io: std.Io, citation: Citation) error{OutOfMemory}!usize {
    const law = citation.law;
    var problems: usize = 0;
    const test_name = token(citation.line, " Test `") orelse {
        problems += say(law, "names no test", "");
        return problems;
    };
    const colon = std.mem.indexOfScalar(u8, test_name, ':') orelse {
        problems += say(law, "test {s} names no kind", test_name);
        return problems;
    };
    const kind = test_name[0..colon];
    const name = test_name[colon + 1 ..];
    // A law whose bug no host can reach names its lab, and its mutation says why.
    if (std.mem.eql(u8, kind, "lab")) {
        if (citation.mutation == null or !isUnreachable(arena, citation.table, citation.mutation.?)) problems += say(
            law,
            "names lab test {s}, but its code mutation is not marked unreachable",
            test_name,
        );
        return problems;
    }
    // A test in a file, `zig:` for one of the Zig host and `blood:` for one of a core.
    if (std.mem.eql(u8, kind, "zig") or std.mem.eql(u8, kind, "blood")) {
        const hash = std.mem.indexOfScalar(u8, name, '#') orelse {
            problems += say(law, "test {s} has no #name", name);
            return problems;
        };
        const source = std.Io.Dir.cwd().readFileAlloc(io, name[0..hash], arena, .limited(16 << 20)) catch {
            problems += say(law, "test file {s} does not exist", name[0..hash]);
            return problems;
        };
        const decl = try arena.print("test \"{s}\"", .{name[hash + 1 ..]});
        if (std.mem.indexOf(u8, source, decl) == null) problems += say(
            law,
            "names test {s}, which does not exist",
            test_name,
        );
        return problems;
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
                .file = try arena.print("bindings/zig/sim/{s}.zig", .{name}),
                .holds = "",
                .runs = try arena.print("-Dsim={s}", .{name}),
            }
        else {
            const kinds = "a scenario, replay, or sim test";
            problems += say(law, "test {s} is not " ++ kinds, test_name);
            return problems;
        };
    const source = std.Io.Dir.cwd().readFileAlloc(io, where.file, arena, .limited(16 << 20)) catch {
        problems += say(law, "test file {s} does not exist", where.file);
        return problems;
    };
    const cases = if (std.mem.eql(u8, kind, "replay")) std.Io.Dir.cwd().readFileAlloc(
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
    if (citation.mutation) |m| {
        if (!checkRuns(arena, citation.table, m, where.runs)) problems += say(
            law,
            "code mutation {s} does not run its test in its check",
            m,
        );
    }
    return problems;
}

/// The id of the law that `line` states, or null for any other line.
fn lawOf(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "- **") or line.len < 6) return null;
    if (!std.ascii.isUpper(line[4]) or !std.ascii.isDigit(line[5])) return null;
    const end = std.mem.indexOfScalar(u8, line[5..], '.') orelse return null;
    return line[4 .. 5 + end];
}

fn read(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ dir, name }),
        arena,
        .limited(16 << 20),
    );
}

/// The laws of a chapter that only Lean proves, against the proofs `names`.
fn proof(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    names: []const [:0]const u8,
) !void {
    const design = try read(arena, io, dir, "README.md");
    const lean = try std.fs.path.join(arena, &.{ dir, "lean" });
    const Tables = struct { theorems: []const u8, bugs: []const u8, core: []const u8 };
    const tables = try arena.alloc(Tables, names.len);
    for (tables, names) |*t, name| {
        const file = try arena.print("{s}.lean", .{name});
        file[0] = std.ascii.toUpper(file[0]);
        t.* = .{
            .theorems = try read(arena, io, lean, file),
            .bugs = try read(arena, io, lean, try arena.print("{s}.mutations.json", .{name})),
            .core = try read(arena, io, dir, try arena.print("dst/{s}.mutations.json", .{name})),
        };
    }

    var problems: usize = 0;
    var laws: usize = 0;
    var lines = std.mem.splitScalar(u8, design, '\n');
    while (lines.next()) |line| {
        const law = lawOf(line) orelse continue;
        laws += 1;
        const theorem = token(line, " Theorem `") orelse {
            problems += say(law, "names no theorem", "");
            continue;
        };
        // The bugs of a law come from the proof that holds its theorem.
        const start = try arena.print("\ntheorem {s} ", .{theorem});
        const t = for (tables) |t| {
            if (std.mem.indexOf(u8, t.theorems, start) != null) break t;
        } else {
            problems += say(law, "names {s}, which no proof holds", theorem);
            continue;
        };
        const bug = token(line, "`proof:") orelse "";
        if (!planted(arena, t.bugs, bug, law))
            problems += say(law, "proof mutation {s} does not break it", bug);
        const code = token(line, "`code:") orelse "";
        if (!planted(arena, t.core, code, law))
            problems += say(law, "code mutation {s} does not break it", code);
        problems += try checkTest(arena, io, .{
            .law = law,
            .line = line,
            .mutation = code,
            .table = t.core,
        });
    }
    if (laws == 0) problems += say("README.md", "has no laws", "");
    std.debug.print("trace {s}: {d} laws, {d} problems\n", .{ dir, laws, problems });
    if (problems != 0) std.process.exit(1);
}

/// Whether `table` holds mutation `id`, which breaks `law`.
fn planted(arena: std.mem.Allocator, table: []const u8, id: []const u8, law: []const u8) bool {
    const Table = struct { code: []const struct { id: []const u8, breaks: []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(
        Table,
        arena,
        table,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    for (parsed.code) |m| {
        if (!std.mem.eql(u8, m.id, id)) continue;
        // The law stands alone, or before a colon and what the bug breaks of it.
        if (!std.mem.startsWith(u8, m.breaks, law)) return false;
        return m.breaks.len == law.len or m.breaks[law.len] == ':';
    }
    return false;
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
