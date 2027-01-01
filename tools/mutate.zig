//! Applies each planted bug of a Zig or Lean file in a `mutations.json` to a copy of its module and
//! requires the module's checks to catch it. `tools/plant.zig` plants those of the Blood sources. A mutation whose `find` text is gone fails the run, so a
//! refactor cannot silently retire a check.
//!
//! Usage:
//!   mutate <mutations.json> --clean <check command...>
//!   mutate <mutations.json> --index N <check command...>
//!   mutate <mutations.json> --strict N <check command...>
//!   mutate <mutations.json> --tree <zig> [--shard I/N] [--check WORD]... [-Doption...]
//!
//! `--clean` runs the check command on the unpatched file, and `--index N` on mutation N, with
//! `ZEPTOS_MUTANT` set to the file. `build.zig` makes one step of each, so the build runner runs
//! every mutant beside the others and the clean check, and `mutate` fails when any of them fails.
//! The check must exit non-zero for every mutant and zero for the unpatched file, except a mutant
//! whose `check`
//! names an integration check, which `--tree` holds to that check instead. Exit 3 means the mutant
//! does
//! not build, which counts as missed, since a compile error would otherwise read as a catch.
//!
//! `--strict N` is `--index N` for the differential test of a core against its Lean model, which
//! must catch each mutant itself. A mutation that the model cannot show holds the reason in
//! `unmodeled`.
//!
//! With `--tree`, each mutation names in `check` the `zig build` arguments of the integration
//! checks that must catch it, such as `["scenarios", "-Dscenario=queue-steer"]`. A module that
//! the hosts reach only through `core` cannot be swapped by one `-M` flag, so the tracked files
//! are copied to `/tmp/zeptos-mutant-tree-<hash of the checkout>`, the mutant is written in place there, and the build runs
//! in that copy. Each distinct check must pass on the unpatched copy first. A compile error in
//! the build's output counts as a mutant that does not build. A mutation that no host can reach
//! holds the reason in `unreachable`, and the run prints it instead of planting it. `--shard I/N`
//! plants mutations I, I+N, and so on, and checks only the unpatched checks they name, so CI
//! splits a packet's tree builds across jobs. Every build of the copy takes the options. `--check`
//! gives the arguments of the check of a table whose mutations name none, such as a simulation's,
//! and then `unreachable` leaves no mutation out. The mutations of a file that `tools/plant.zig`
//! plants are left to it, except those that only `traces` catches.
const std = @import("std");
const assert = std.debug.assert;

/// The mutations at `index`, `index + count`, and so on, as `zig build -Dmutate-shard=I/N`.
const Shard = struct { index: u32 = 0, count: u32 = 1 };

fn parseShard(text: []const u8) error{InvalidShard}!Shard {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
    const index = std.fmt.parseInt(u32, text[0..slash], 10) catch return error.InvalidShard;
    const count = std.fmt.parseInt(u32, text[slash + 1 ..], 10) catch return error.InvalidShard;
    if (count == 0 or index >= count) return error.InvalidShard;
    return .{ .index = index, .count = count };
}

const Mutation = struct {
    id: []const u8,
    breaks: []const u8,
    find: []const u8,
    replace: []const u8,
    check: []const []const u8 = &.{},
    @"unreachable": []const u8 = "",
    /// Another file than the table's, such as the engine code that carries out a core's plan.
    /// The lab cannot see it, so only its integration check runs, under `--tree`.
    file: []const u8 = "",
    /// Why the chapter's Lean model cannot show the bug, such as a field it leaves out.
    unmodeled: []const u8 = "",
};
const Table = struct { about: []const u8 = "", file: []const u8, code: []const Mutation };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.debug.print(
            "usage: mutate <mutations.json> (--clean | --index N) <check command...>\n       " ++
                "mutate <mutations.json> --tree <zig> [--shard I/N] [--check WORD]... [-Doption...]\n",
            .{},
        );
        std.process.exit(2);
    }
    const table_text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 20));
    const table = try std.json.parseFromSliceLeaky(Table, arena, table_text, .{});
    const source = try std.Io.Dir.cwd().readFileAlloc(io, table.file, arena, .limited(16 << 20));
    if (std.mem.eql(u8, args[2], "--tree")) {
        const sharded = args.len >= 6 and std.mem.eql(u8, args[4], "--shard");
        const shard: Shard = if (sharded) try parseShard(args[5]) else .{};
        var command: std.ArrayList([]const u8) = .empty;
        var check: std.ArrayList([]const u8) = .empty;
        try command.appendSlice(arena, &.{ args[3], "build" });
        var at: usize = if (sharded) 6 else 4;
        while (at < args.len) : (at += 1) {
            if (std.mem.eql(u8, args[at], "--check") and at + 1 < args.len) {
                at += 1;
                try check.append(arena, args[at]);
            } else try command.append(arena, args[at]);
        }
        return tree(arena, io, init.environ_map, try rowsOf(arena, table, check.items, shard), source, command.items);
    }

    const dir = "/tmp/zeptos-mutants";
    try std.Io.Dir.cwd().createDirPath(io, dir);
    // Mutants of every table run at once, and ids repeat across tables, so each file name holds
    // its table's path, such as `spec-queue-mutations.json-no_cap-queue.zig`.
    const name = try std.mem.replaceOwned(
        u8,
        arena,
        try arena.print("{s}-{s}", .{ args[1], std.fs.path.basename(table.file) }),
        "/",
        "-",
    );

    // The unpatched file must pass, or every "catch" means nothing. The build runs this once per
    // table, beside its mutants, and fails when it fails.
    if (std.mem.eql(u8, args[2], "--clean")) {
        const clean = try arena.print("{s}/clean-{s}", .{ dir, name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = clean, .data = source });
        if (try runCheck(arena, io, init.environ_map, args[3..], clean) != .pass) {
            std.debug.print("FAIL the unpatched {s} does not pass its own checks\n", .{table.file});
            std.process.exit(1);
        }
        return;
    }
    const strict = std.mem.eql(u8, args[2], "--strict");
    if (!(strict or std.mem.eql(u8, args[2], "--index")) or args.len < 5) {
        std.debug.print("mutate: expected --clean, --index N, --strict N, or --tree\n", .{});
        std.process.exit(2);
    }
    const index = try std.fmt.parseInt(u32, args[3], 10);
    if (index >= table.code.len) {
        std.debug.print(
            "mutate: {s} holds {d} mutations, no index {d}\n",
            .{ args[1], table.code.len, index },
        );
        std.process.exit(2);
    }
    if (!try plant(
        arena,
        io,
        init.environ_map,
        table.code[index],
        .{
            .source = source,
            .file = table.file,
            .path = try arena.print(
                "{s}/{s}{s}-{s}",
                .{ dir, if (strict) "strict-" else "", table.code[index].id, name },
            ),
            .strict = strict,
            .check = args[4..],
        },
    )) std.process.exit(1);
}

/// The mutations of `table` that the copy of the tree plants, each with its check.
fn rowsOf(arena: std.mem.Allocator, table: Table, check: []const []const u8, shard: Shard) !Table {
    assert(shard.count > 0);
    assert(shard.index < shard.count);
    var rows: std.ArrayList(Mutation) = .empty;
    for (table.code, 0..) |row, index| {
        if (index % shard.count != shard.index) continue;
        const file = if (row.file.len > 0) row.file else table.file;
        const traced = row.check.len > 0 and std.mem.eql(u8, row.check[0], "traces");
        const script = std.mem.eql(u8, file, "src/core/offload.sh");
        if (!traced and (script or std.mem.endsWith(u8, file, ".blood"))) continue;
        // The kernel is Blood, so a Zig file of it is in no program and its bug would read as missed.
        if (std.mem.startsWith(u8, file, "src/") and std.mem.endsWith(u8, file, ".zig")) {
            std.debug.print("FAIL {s}: no program builds {s}\n", .{ row.id, file });
            std.process.exit(1);
        }
        var kept = row;
        if (check.len > 0) {
            kept.check = check;
            kept.@"unreachable" = "";
        }
        try rows.append(arena, kept);
    }
    return .{ .about = table.about, .file = table.file, .code = rows.items };
}

/// Where `plant` writes a mutant, and the check it runs on it.
const Planting = struct {
    source: []const u8,
    file: []const u8,
    path: []const u8,
    /// Whether this check must catch the mutant, whatever integration check it names.
    strict: bool,
    check: []const [:0]const u8,
};

/// Writes one mutant and runs the check on it. Returns whether the mutant was caught, or left
/// to the integration check it names.
fn plant(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    m: Mutation,
    planting: Planting,
) !bool {
    std.debug.assert(planting.check.len > 0);
    std.debug.assert(planting.source.len > 0);
    if (m.file.len > 0 and !std.mem.eql(u8, m.file, planting.file)) {
        const other = try std.Io.Dir.cwd().readFileAlloc(io, m.file, arena, .limited(16 << 20));
        const found = std.mem.count(u8, other, m.find);
        if (found != 1 or m.check.len == 0) {
            std.debug.print(
                "FAIL {s}: find text occurs {d} times in {s}, want 1, with a check\n",
                .{ m.id, found, m.file },
            );
            return false;
        }
        std.debug.print(
            "ok   {s} ({s}) in {s}, caught by zig build {s} instead\n",
            .{ m.id, m.breaks, m.file, try std.mem.join(arena, " ", m.check) },
        );
        return true;
    }
    if (planting.strict and m.unmodeled.len > 0) {
        std.debug.print("ok   {s} ({s}) not modeled: {s}\n", .{ m.id, m.breaks, m.unmodeled });
        return true;
    }
    const count = std.mem.count(u8, planting.source, m.find);
    if (count != 1) {
        std.debug.print(
            "FAIL {s}: find text occurs {d} times in {s}, want 1\n",
            .{ m.id, count, planting.file },
        );
        return false;
    }
    const patched = try std.mem.replaceOwned(u8, arena, planting.source, m.find, m.replace);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = planting.path, .data = patched });
    switch (try runCheck(arena, io, environ, planting.check, planting.path)) {
        // A bug the lab cannot see, such as one outside the model, is left to the integration
        // check it names, which `--tree` runs.
        .pass => if (m.check.len > 0 and !planting.strict) {
            std.debug.print(
                "ok   {s} ({s}) not seen by this check, caught by zig build {s} instead\n",
                .{ m.id, m.breaks, try std.mem.join(arena, " ", m.check) },
            );
        } else {
            std.debug.print("FAIL {s} ({s}): no check caught it\n", .{ m.id, m.breaks });
            return false;
        },
        .unbuilt => {
            std.debug.print("FAIL {s} ({s}): the mutant does not build\n", .{ m.id, m.breaks });
            return false;
        },
        .fail => std.debug.print("ok   {s} ({s}) caught\n", .{ m.id, m.breaks }),
    }
    return true;
}

/// `--tree`: each mutant in a copy of the tracked files, against the integration checks it names.
fn tree(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    table: Table,
    source: []const u8,
    /// `zig build` and the options of each build.
    command: []const []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const here = try cwd.realPathFileAlloc(io, ".", arena);
    const root = try arena.print("/tmp/zeptos-mutant-tree-{x}", .{std.hash.Wyhash.hash(0, here)});
    try cwd.createDirPath(io, root);
    // The runs of two tables take turns on the copy.
    const lock = try cwd.createFile(io, try arena.print("{s}.lock", .{root}), .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    const listed = try std.process.run(
        arena,
        io,
        .{
            .argv = &.{ "git", "ls-files", "-co", "--exclude-standard", "-z" },
            .stdout_limit = .limited(16 << 20),
        },
    );
    if (!listed.term.success()) return error.GitLsFiles;
    var names = std.mem.splitScalar(u8, listed.stdout, 0);
    while (names.next()) |name| {
        if (name.len == 0) continue;
        const to = try std.fs.path.join(arena, &.{ root, name });
        try cwd.createDirPath(io, std.fs.path.dirname(to).?);
        // A tracked file the worktree deleted is not part of the tree under test.
        cwd.copyFile(name, cwd, to, io, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    // `zig build test` expects a git repository at the root (`bindings/zig/host/environment.zig`), so the
    // copy is one, or no mutation could name that check.
    const init_git = try std.process.run(
        arena,
        io,
        .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = root } },
    );
    if (!init_git.term.success()) return error.GitInit;
    // The copy holds this worktree's edits, so the mutants patch what is checked here.
    const target = try std.fs.path.join(arena, &.{ root, table.file });
    try cwd.writeFile(io, .{ .sub_path = target, .data = source });

    var checked: std.StringHashMapUnmanaged(void) = .empty;
    for (table.code) |m| {
        if (m.@"unreachable".len > 0) continue;
        if (m.check.len == 0) {
            std.debug.print("FAIL {s}: names no integration check\n", .{m.id});
            std.process.exit(1);
        }
        const key = try std.mem.join(arena, " ", m.check);
        if ((try checked.getOrPut(arena, key)).found_existing) continue;
        const unpatched = try build(arena, io, environ, root, command, m.check);
        if (unpatched.end != .pass) {
            // A check such as replay can print its failure first and its passing cases after.
            const tail = unpatched.stderr[unpatched.stderr.len -| (1 << 20)..];
            std.debug.print(
                "{s}\nFAIL zig build {s} does not pass on the unpatched {s}\n",
                .{ tail, key, table.file },
            );
            std.process.exit(1);
        }
    }

    var missed: usize = 0;
    var skipped: usize = 0;
    var planted: usize = 0;
    for (table.code) |m| {
        planted += 1;
        // The lab still catches it. No host reaches the state it breaks, and the reason is listed.
        if (m.@"unreachable".len > 0) {
            std.debug.print(
                "skip {s} ({s}): unreachable through the hosts: {s}\n",
                .{ m.id, m.breaks, m.@"unreachable" },
            );
            skipped += 1;
            continue;
        }
        // A mutation of another file patches that file's copy in the tree.
        const file = if (m.file.len > 0) m.file else table.file;
        const path = try std.fs.path.join(arena, &.{ root, file });
        const original = if (m.file.len > 0)
            try cwd.readFileAlloc(io, path, arena, .limited(16 << 20))
        else
            source;
        const count = std.mem.count(u8, original, m.find);
        if (count != 1) {
            std.debug.print(
                "FAIL {s}: find text occurs {d} times in {s}, want 1\n",
                .{ m.id, count, file },
            );
            missed += 1;
            continue;
        }
        try cwd.writeFile(
            io,
            .{
                .sub_path = path,
                .data = try std.mem.replaceOwned(u8, arena, original, m.find, m.replace),
            },
        );
        const outcome = try build(arena, io, environ, root, command, m.check);
        try cwd.writeFile(io, .{ .sub_path = path, .data = original });
        const key = try std.mem.join(arena, " ", m.check);
        switch (outcome.end) {
            .pass => {
                std.debug.print(
                    "FAIL {s} ({s}): zig build {s} did not catch it\n",
                    .{ m.id, m.breaks, key },
                );
                missed += 1;
            },
            .unbuilt => {
                std.debug.print("FAIL {s} ({s}): the mutant does not build\n", .{ m.id, m.breaks });
                missed += 1;
            },
            .fail => std.debug.print(
                "ok   {s} ({s}) caught by zig build {s}\n",
                .{ m.id, m.breaks, key },
            ),
        }
    }
    std.debug.print(
        "{d} mutations, {d} missed, {d} unreachable\n",
        .{ planted, missed, skipped },
    );
    if (missed != 0) std.process.exit(1);
}

/// How a `zig build` ended, and what it wrote to stderr.
const Built = struct {
    end: enum { pass, fail, unbuilt },
    stderr: []const u8,
};

/// How `command` with `args` ended in `root`.
fn build(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    root: []const u8,
    command: []const []const u8,
    args: []const []const u8,
) !Built {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, command);
    try argv.appendSlice(arena, args);
    const result = try std.process.run(arena, io, .{
        .argv = argv.items,
        .cwd = .{ .path = root },
        .environ_map = environ,
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(64 << 20),
    });
    if (result.term.success()) return .{ .end = .pass, .stderr = result.stderr };
    // A compile error prints `path:line:col: error:`. A failed check prints its own lines.
    if (std.mem.indexOf(
        u8,
        result.stderr,
        ": error: ",
    ) != null and std.mem.indexOf(u8, result.stderr, "compile ") != null) {
        return .{ .end = .unbuilt, .stderr = result.stderr };
    }
    // tests/traces/library.sh prints this line when the Blood sources do not compile.
    if (std.mem.indexOf(u8, result.stderr, "library: blood does not build") != null) {
        return .{ .end = .unbuilt, .stderr = result.stderr };
    }
    return .{ .end = .fail, .stderr = result.stderr };
}

/// How the check ended for `file`.
fn runCheck(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    check: []const [:0]const u8,
    file: []const u8,
) !enum { pass, fail, unbuilt } {
    var env = try environ.clone(arena);
    try env.put("ZEPTOS_MUTANT", file);
    const argv = try arena.alloc([]const u8, check.len);
    for (check, argv) |a, *slot| slot.* = a;
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = &env,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(16 << 20),
    });
    if (result.term.success()) return .pass;
    return switch (result.term) {
        .exited => |code| if (code == 3) .unbuilt else .fail,
        else => .fail,
    };
}
