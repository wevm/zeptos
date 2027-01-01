//! Mechanical rules that review should not have to catch. Run from the repository root.
//!
//! 1. Layering: a file under `src/core` imports only `std` and other files under `src/core`.
//! 2. Purity: `src/core` uses no `std.Io`, clock, entropy, process, environment, or page
//!    allocator. The engine does no I/O (AGENTS.md, Layers).
//! 2a. `src/workspace` follows rules 1 and 2 for its own directory: it imports only `std` and its
//!    own files and does no I/O, so wasm and native hosts share it. It may allocate per call.
//! 2b. `src/tree`, `src/hand`, `src/voice`, `src/cells`, and `src/mcp` import only `std`, `core`,
//! `cells`, and their own files and follow the same
//!    bans, except `std.Io.Writer`, an in-memory buffer here, which `std.json.Stringify` writes to.
//! 3. Removed and deprecated APIs from Zig 0.15 to 0.17 (AGENTS.md, Zig rules, Version).
//! 4. No `anyerror` outside a vtable, which is marked `// tidy: vtable` on the same line.
//! 5. No semicolons or em dashes in Markdown prose outside code blocks (AGENTS.md, Prose).
//! 6. Every `ts` and `zig` block of `README.md` is lines copied whole from a program in
//!    `bindings/ts/examples` or `examples`, which `pnpm test` and `zig build examples` run, and
//!    creates a client, so each example in the README runs as shown.
//! 7. `src/hand/tools.json` is the bytes whose sha256 `src/hand/README.md` records.
//! 8. Each numbered chapter under `specs` follows the section order in `specs/template.md`, and
//!    `specs/README.md` links it.
//! 9. CI runs every packet and simulation of `build.zig`: Verify its models, proofs, and planted
//!    bugs, and Main its mutants, deep rows, full seeds, and new seeds.
//!
//! zempo's `src/tidy.zig` at its pinned revision does the same job.
const std = @import("std");

const banned_in_core = [_][]const u8{
    "std.Io",                  "std.time",               "std.crypto.random", "std.process", "std.posix", "std.os",
    "std.heap.page_allocator", "std.heap.smp_allocator", "std.Thread",        "std.fs.",
};

const deprecated = [_]struct { []const u8, []const u8 }{
    .{ "@intFromEnum(", "use @backingInt (0.17)" },
    .{ "@enumFromInt(", "use @fromBackingInt (0.17)" },
    .{ "std.fmt.allocPrint(", "use gpa.print (0.17)" },
    .{ "std.heap.DebugAllocator", "use std.heap.SafeAllocator (0.17)" },
    .{ "usingnamespace", "removed in 0.15" },
    .{ "std.io.getStdOut", "removed; use std.Io.File.stdout()" },
    .{ "BoundedArray", "removed in 0.15; take a caller buffer" },
    .{ "std.time.Timer", "replaced by std.Io.Timestamp (0.16)" },
    .{ "errdefer |", "removed in 0.17" },
    .{ "std.meta.fields(", "use @typeInfo(T).@\"struct\".field_names (0.17)" },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var problems: usize = 0;
    var files: usize = 0;
    for ([_][]const u8{ "src", "tools", "tests", "bench", "examples", "build.zig" }) |root| {
        var walker_paths: std.ArrayList([]const u8) = .empty;
        try collect(arena, io, root, &walker_paths);
        for (walker_paths.items) |path| {
            files += 1;
            const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
            if (std.mem.endsWith(u8, path, ".zig")) problems += checkZig(path, text);
        }
    }
    var docs: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "AGENTS.md", "README.md", "specs" }) |root| try collect(
        arena,
        io,
        root,
        &docs,
    );
    const cwd = std.Io.Dir.cwd();
    const main_yml = try cwd.readFileAlloc(io, workflows ++ "main.yml", arena, .limited(1 << 20));
    const template = try cwd.readFileAlloc(io, "specs/template.md", arena, .limited(1 << 20));
    const index = try cwd.readFileAlloc(io, "specs/README.md", arena, .limited(1 << 20));
    for (docs.items) |path| {
        const verdicts = std.mem.endsWith(u8, path, "/check.tsv");
        if (!verdicts and !std.mem.endsWith(u8, path, ".md")) continue;
        files += 1;
        const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
        if (verdicts) problems += checkDeepRows(text, main_yml);
        if (verdicts) continue;
        problems += checkProse(path, text);
        if (!isChapter(path)) continue;
        problems += checkSections(path, text, template);
        const link = try arena.print("]({s})", .{path["specs/".len..]});
        if (std.mem.indexOf(u8, index, link) == null) problems += report(
            path,
            1,
            "specs/README.md links each chapter",
            "no link",
        );
    }
    problems += checkWorkflows(.{
        .build = try cwd.readFileAlloc(io, "build.zig", arena, .limited(1 << 20)),
        .verify = try cwd.readFileAlloc(io, workflows ++ "verify.yml", arena, .limited(1 << 20)),
        .main = main_yml,
    });
    var programs: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "bindings/ts/examples", "examples" }) |root| try collect(
        arena,
        io,
        root,
        &programs,
    );
    var sources: std.ArrayList(Source) = .empty;
    for (programs.items) |path| {
        // Only the top-level programs run in the example suites.
        const name = std.fs.path.basename(path);
        if (!std.mem.eql(
            u8,
            std.fs.path.dirname(path).?,
            if (std.mem.endsWith(u8, name, ".ts")) "bindings/ts/examples" else "examples",
        )) continue;
        if (!std.mem.endsWith(u8, name, ".ts") and !std.mem.endsWith(u8, name, ".zig")) continue;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
        try sources.append(
            arena,
            .{ .path = path, .text = try std.mem.concat(arena, u8, &.{ "\n", text }) },
        );
    }
    problems += try checkReadme(
        arena,
        try std.Io.Dir.cwd().readFileAlloc(io, "README.md", arena, .limited(16 << 20)),
        sources.items,
    );
    problems += try checkSum(arena, io, "src/hand/tools.json", "src/hand/README.md");
    std.debug.print("tidy: {d} files, {d} problems\n", .{ files, problems });
    if (problems != 0) std.process.exit(1);
}

fn collect(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return out.append(arena, try arena.dupe(u8, root)),
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.path, "fixtures") != null) continue;
        try out.append(arena, try std.fs.path.join(arena, &.{ root, entry.path }));
    }
}

fn checkZig(path: []const u8, text: []const u8) usize {
    var problems: usize = 0;
    const in_core = std.mem.startsWith(u8, path, "src/core/");
    const in_workspace = std.mem.startsWith(u8, path, "src/workspace/");
    const in_tree = std.mem.startsWith(
        u8,
        path,
        "src/tree/",
    ) or std.mem.startsWith(
        u8,
        path,
        "src/hand/",
    ) or std.mem.startsWith(
        u8,
        path,
        "src/voice/",
    ) or std.mem.startsWith(u8, path, "src/cells/") or std.mem.startsWith(u8, path, "src/mcp/");
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var in_tests = false;
    while (lines.next()) |line| {
        number += 1;
        const code = stripComment(line);
        if (std.mem.startsWith(
            u8,
            line,
            "test \"",
        ) or std.mem.startsWith(u8, line, "const testing = ")) in_tests = true;
        if (in_core) {
            if (importOf(code)) |target| {
                const ok = std.mem.eql(u8, target, "std") or std.mem.eql(u8, target, "builtin") or
                    (std.mem.endsWith(
                        u8,
                        target,
                        ".zig",
                    ) and !std.mem.startsWith(u8, target, "../../")) or
                    (in_tests and std.mem.startsWith(u8, target, "fixtures/"));
                if (!ok) problems += report(
                    path,
                    number,
                    "src/core imports only std and src/core files",
                    target,
                );
            }
            // Tests may use the testing allocator and fixtures; the shipped code may not do I/O.
            if (!in_tests) for (banned_in_core) |name| {
                if (std.mem.indexOf(u8, code, name) != null) problems += report(
                    path,
                    number,
                    "src/core is pure: no I/O, clock, entropy, or process",
                    name,
                );
            };
        }
        if (in_workspace) {
            if (importOf(code)) |target| {
                // `options` holds the build's comptime constants, such as `counted_task_ids`.
                const ok = std.mem.eql(
                    u8,
                    target,
                    "std",
                ) or std.mem.eql(u8, target, "builtin") or std.mem.eql(u8, target, "wasm_heap") or
                    std.mem.eql(u8, target, "options") or
                    (std.mem.endsWith(
                        u8,
                        target,
                        ".zig",
                    ) and std.mem.indexOf(u8, target, "/") == null);
                if (!ok) problems += report(
                    path,
                    number,
                    "src/workspace imports only std, wasm_heap, options, and src/workspace files",
                    target,
                );
            }
            // The same bans as src/core. Allocating per call is allowed here.
            if (!in_tests) for (banned_in_core) |name| {
                if (std.mem.indexOf(u8, code, name) != null) problems += report(
                    path,
                    number,
                    "src/workspace does no I/O: no std.Io, clock, entropy, or process",
                    name,
                );
            };
        }
        if (in_tree) {
            if (importOf(code)) |target| {
                const ok = std.mem.eql(
                    u8,
                    target,
                    "std",
                ) or std.mem.eql(
                    u8,
                    target,
                    "core",
                ) or std.mem.eql(u8, target, "cells") or std.mem.eql(u8, target, "wasm_heap") or
                    (std.mem.endsWith(
                        u8,
                        target,
                        ".zig",
                    ) and std.mem.indexOf(u8, target, "/") == null);
                if (!ok) problems += report(
                    path,
                    number,
                    "src/tree, src/hand, src/voice, src/cells, and src/mcp import only std, " ++
                        "core, cells, wasm_heap, and their own files",
                    target,
                );
            }
            if (!in_tests) for (banned_in_core) |name| {
                var at: usize = 0;
                while (std.mem.indexOfPos(u8, code, at, name)) |i| : (at = i + name.len) {
                    if (std.mem.startsWith(u8, code[i..], "std.Io.Writer")) continue;
                    problems += report(
                        path,
                        number,
                        "src/tree, src/hand, src/voice, src/cells, and src/mcp do no I/O: no " ++
                            "std.Io, clock, entropy, or process",
                        name,
                    );
                    break;
                }
            };
        }
        for (deprecated) |entry| {
            if (std.mem.indexOf(
                u8,
                code,
                entry[0],
            ) != null and !std.mem.endsWith(u8, path, "tools/tidy.zig"))
                problems += report(path, number, entry[1], entry[0]);
        }
        if (std.mem.indexOf(
            u8,
            code,
            "anyerror",
        ) != null and std.mem.indexOf(
            u8,
            line,
            "tidy: vtable",
        ) == null and !in_tests and !std.mem.endsWith(u8, path, "tools/tidy.zig"))
            problems += report(
                path,
                number,
                "named error sets at boundaries; mark a vtable with `// tidy: vtable`",
                "anyerror",
            );
    }
    return problems;
}

fn checkProse(path: []const u8, text: []const u8) usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var fenced = false;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            fenced = !fenced;
            continue;
        }
        if (fenced) continue;
        const prose = withoutCode(line);
        // Markdown drops the backslash of `\,` and `\;`, so GitHub showed a bare comma or semicolon
        // in the formula. Its math renderer shows `\medspace` as an error and accepts `\thinspace`.
        for ([_][]const u8{ "\\,", "\\;", "\\medspace" }) |space| {
            if (std.mem.indexOf(u8, prose, space) != null) problems += report(
                path,
                number,
                "\\thinspace in math",
                space,
            );
        }
        if (std.mem.indexOf(u8, prose, "\u{2014}") != null) problems += report(
            path,
            number,
            "no em dashes in prose",
            "\u{2014}",
        );
        if (std.mem.indexOfScalar(u8, prose, ';') != null) problems += report(
            path,
            number,
            "no semicolons in prose",
            ";",
        );
    }
    return problems;
}

/// Whether `path` is a numbered chapter, `specs/<number>-<name>/README.md`.
fn isChapter(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "specs/")) return false;
    var parts = std.mem.splitScalar(u8, path["specs/".len..], '/');
    const dir = parts.first();
    const file = parts.next() orelse return false;
    return parts.next() == null and dir.len > 0 and std.ascii.isDigit(dir[0]) and
        std.mem.eql(u8, file, "README.md");
}

/// The next `## ` heading outside a fenced block, with its line number in `number`.
fn nextSection(lines: *std.mem.SplitIterator(u8, .scalar), number: *usize) ?[]const u8 {
    var fenced = false;
    while (lines.next()) |line| {
        number.* += 1;
        if (std.mem.startsWith(u8, line, "```")) fenced = !fenced;
        if (!fenced and std.mem.startsWith(u8, line, "## ")) return line;
    }
    return null;
}

/// Requires the `## ` headings of the chapter `text` to be those of `template`, in its order.
fn checkSections(path: []const u8, text: []const u8, template: []const u8) usize {
    var expected = std.mem.splitScalar(u8, template, '\n');
    var found = std.mem.splitScalar(u8, text, '\n');
    var ignored: usize = 0;
    var number: usize = 0;
    while (nextSection(&expected, &ignored)) |want| {
        const got = nextSection(&found, &number) orelse "the end of the chapter";
        if (!std.mem.eql(u8, want, got)) return report(path, number, want, got);
    }
    const extra = nextSection(&found, &number) orelse return 0;
    return report(path, number, "the chapter ends after the template's sections", extra);
}

const workflows = ".github/workflows/";

const Workflows = struct {
    build: []const u8,
    verify: []const u8,
    main: []const u8,
};

/// Requires a job for each packet, proof, and simulation that `build.zig` registers. A packet's
/// entry holds `.dir` after its name, a proof's `.packet`, and a simulation's `.seeds`. An entry of
/// `models` has no planted bugs in a core. A chapter that only Lean proves holds `.proofs` and no
/// model.
/// `delegate` had both and ran in no workflow until a reader of the matrix noticed.
fn checkWorkflows(files: Workflows) usize {
    var problems: usize = 0;
    var names: usize = 0;
    var rest = files.build;
    const models = std.mem.indexOf(u8, rest, "\nconst models = ") orelse rest.len;
    const models_end = std.mem.indexOfPos(u8, rest, models, "\n};") orelse rest.len;
    const key = ".name = \"";
    while (std.mem.indexOf(u8, rest, key)) |at| {
        rest = rest[at + key.len ..];
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse break];
        const after = std.mem.trimStart(u8, rest[name.len + 1 ..], ", \n");
        if (std.mem.startsWith(u8, after, ".dir = \"specs/")) {
            names += 1;
            const line = after[0 .. std.mem.indexOfScalar(u8, after, '\n') orelse after.len];
            const offset = files.build.len - rest.len;
            if (std.mem.indexOf(u8, line, ".proofs = ") != null) {
                problems += requireJob("main.yml", files.main, "packet: ", name);
                continue;
            }
            problems += requireJob("verify.yml", files.verify, "spec lab -Dpackets=", name);
            if (offset > models and offset < models_end) continue;
            // A packet without a lab plants its bugs in `mutants` alone.
            if (std.mem.indexOf(u8, line, ".labs = &.{}") == null)
                problems += requireJob("verify.yml", files.verify, "mutate -Dpackets=", name);
            problems += requireJob("main.yml", files.main, "packet: ", name);
        }
        const packet_key = ".packet = \"";
        if (std.mem.startsWith(u8, after, packet_key)) {
            names += 1;
            const packet = after[packet_key.len..];
            const end = std.mem.indexOfScalar(u8, packet, '"') orelse break;
            problems += requireJob("verify.yml", files.verify, "proofs -Dpackets=", packet[0..end]);
        }
        if (std.mem.startsWith(u8, after, ".seeds = ")) {
            names += 1;
            problems += requireJob("main.yml", files.main, "sims: '", name);
            problems += requireJob("main.yml", files.main, "args: ", name);
        }
    }
    if (names == 0) problems += report("build.zig", 1, "packets and simulations", "none found");
    return problems;
}

/// Requires a job in `main_yml` for each row of a `check.tsv` marked `deep`, which only `-Dfull`
/// checks. Three rows of `follow` ran in no workflow.
fn checkDeepRows(table: []const u8, main_yml: []const u8) usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#' or !std.mem.endsWith(u8, line, "\tdeep")) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = fields.first();
        problems += requireJob("main.yml", main_yml, "- ", fields.next().?);
    }
    return problems;
}

/// Requires `name` among the comma-separated names that follow some `prefix` in `text`.
fn requireJob(file: []const u8, text: []const u8, prefix: []const u8, name: []const u8) usize {
    var rest = text;
    while (std.mem.indexOf(u8, rest, prefix)) |at| {
        rest = rest[at + prefix.len ..];
        const list = rest[0 .. std.mem.indexOfAny(u8, rest, " '}\n") orelse rest.len];
        var items = std.mem.splitScalar(u8, list, ',');
        while (items.next()) |item| if (std.mem.eql(u8, item, name)) return 0;
    }
    std.debug.print("{s}{s}: no job names `{s}` after `{s}`\n", .{ workflows, file, name, prefix });
    return 1;
}

const Source = struct { path: []const u8, text: []const u8 };

/// Each `ts` and `zig` block of `readme` must appear whole, as consecutive lines, in one of
/// `sources` of its language, and create a client there.
fn checkReadme(arena: std.mem.Allocator, readme: []const u8, sources: []const Source) !usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, readme, '\n');
    var number: usize = 0;
    var block: ?struct { lang: []const u8, start: usize, from: usize } = null;
    var offset: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const at = offset;
        offset += line.len + 1;
        if (!std.mem.startsWith(u8, line, "```")) continue;
        if (block) |b| {
            block = null;
            const body = readme[b.from..at];
            const client = if (std.mem.eql(
                u8,
                b.lang,
                "ts",
            )) "Client.create(" else "zeptos.Client";
            if (std.mem.indexOf(u8, body, client) == null) problems += report(
                "README.md",
                b.start,
                "a README example creates a client",
                b.lang,
            );
            const needle = try std.mem.concat(arena, u8, &.{ "\n", body });
            const ext = if (std.mem.eql(u8, b.lang, "ts")) ".ts" else ".zig";
            const found = for (sources) |source| {
                if (std.mem.endsWith(
                    u8,
                    source.path,
                    ext,
                ) and std.mem.indexOf(u8, source.text, needle) != null) break true;
            } else false;
            if (!found) problems += report(
                "README.md",
                b.start,
                "a README example is lines of a program in bindings/ts/examples or examples",
                b.lang,
            );
            continue;
        }
        const lang = std.mem.trim(u8, line[3..], " ");
        block = if (std.mem.eql(u8, lang, "ts") or std.mem.eql(u8, lang, "zig")) .{
            .lang = lang,
            .start = number,
            .from = offset,
        } else null;
        // Other blocks are skipped to their closing fence.
        if (block == null and lang.len > 0) while (lines.next()) |inner| {
            number += 1;
            offset += inner.len + 1;
            if (std.mem.startsWith(u8, inner, "```")) break;
        };
    }
    return problems;
}

/// The line with inline code spans removed, so `a; b` inside backticks is not prose.
/// Reports a vendored `file` whose sha256 the table in `readme` does not record.
fn checkSum(arena: std.mem.Allocator, io: std.Io, file: []const u8, readme: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, file, arena, .limited(16 << 20));
    const table = try cwd.readFileAlloc(io, readme, arena, .limited(1 << 20));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    std.debug.assert(hex.len == 64);
    if (std.mem.indexOf(u8, table, &hex) != null) return 0;
    return report(readme, 1, "the sha256 of the vendored file is not in the README's table", file);
}

fn withoutCode(line: []const u8) []const u8 {
    const S = struct {
        var buffer: [4096]u8 = undefined;
    };
    var len: usize = 0;
    var in_code = false;
    for (line) |c| {
        if (c == '`') {
            in_code = !in_code;
            continue;
        }
        if (!in_code and len < S.buffer.len) {
            S.buffer[len] = c;
            len += 1;
        }
    }
    return S.buffer[0..len];
}

fn stripComment(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, "//") orelse return line;
    // A `//` inside a string literal is not a comment.
    if (std.mem.count(u8, line[0..at], "\"") % 2 == 1) return line;
    return line[0..at];
}

fn importOf(code: []const u8) ?[]const u8 {
    const key = "@import(\"";
    const start = (std.mem.indexOf(u8, code, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, code, start, '"') orelse return null;
    return code[start..end];
}

fn report(path: []const u8, line: usize, rule: []const u8, found: []const u8) usize {
    std.debug.print("{s}:{d}: {s} (found {s})\n", .{ path, line, rule, found });
    return 1;
}

test "a core file that imports the host or reads the clock is reported" {
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/core/x.zig", "const host = @import(\"../host/net.zig\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/core/x.zig", "const now = std.Io.Clock.now(io);\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig("src/core/x.zig", "const sse = @import(\"sse.zig\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig("bindings/zig/host/x.zig", "const now = std.Io.Clock.now(io);\n"),
    );
}

test "a tree file that imports the engine or blocks on std.Io is reported" {
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/tree/x.zig", "const engine = @import(\"engine\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/hand/x.zig", "const host = @import(\"host\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig("src/hand/x.zig", "const core = @import(\"core\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/cells/x.zig", "const engine = @import(\"engine\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig(
            "src/tree/x.zig",
            "t.mutex.lockUncancelable(t.io); var m: std.Io.Mutex = .init;\n",
        ),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig(
            "src/tree/x.zig",
            "var w: std.Io.Writer.Allocating = .init(gpa); const d = std.Io.Dir.cwd();\n",
        ),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig(
            "src/tree/x.zig",
            "const core = @import(\"core\");\nvar w: std.Io.Writer.Allocating = .init(gpa);\n",
        ),
    );
}

test "a workspace file that imports the host or opens a file is reported" {
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/workspace/x.zig", "const engine = @import(\"engine\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/workspace/x.zig", "const host = @import(\"../host/workspace.zig\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/workspace/x.zig", "const f = std.Io.Dir.cwd();\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        checkZig("src/workspace/x.zig", "var child = std.process.spawn(io, .{});\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig("src/workspace/x.zig", "const fs = @import(\"fs.zig\");\n"),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        checkZig("src/workspace/x.zig", "var arena: std.heap.ArenaAllocator = .init(gpa);\n"),
    );
}

test "prose rules skip code spans and fenced blocks" {
    try std.testing.expectEqual(@as(usize, 1), checkProse("x.md", "one; two\n"));
    try std.testing.expectEqual(@as(usize, 0), checkProse("x.md", "use `a; b` here\n"));
    try std.testing.expectEqual(@as(usize, 0), checkProse("x.md", "```\na; b\n```\n"));
}
