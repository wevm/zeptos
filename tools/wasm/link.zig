//! Stands in for `BLOOD_WASM_LD` in the build of the Wasm modules (build.sh). Blood links a release
//! module twice: it asks for the program after LTO (`--save-temps`), changes its calls, compiles it,
//! and links the objects. This program edits LLVM's text before LTO and once more in the file Blood then
//! reads. It follows tools/wasm/link.zig of Zembed at 37d54187, without what only its engine needs.
//! Each edit keeps the program's meaning:
//!
//! - **The program is optimized for size a second time.** LTO decides what to inline before constants
//!   of the whole program reach the callees, and it does not merge equal functions.
//! - **A drop tests its buffer inside the call.** Blood tests at each place whether a buffer owns
//!   memory. A call that tests inside is 7 bytes shorter, and 14 where it takes the header's address.
//! - **A failed check traps at once.** It first records its kind and its place in memory that no export
//!   returns. One function that takes nothing traps for all of them, so their calls merge. The host
//!   sees the same `RuntimeError`.
//!
//! `ZEPTOS_LINK_EXPORTS` names a file with one export a line. The module exports those functions and
//! no other, so the optimizer drops what only Blood's own exports reach. `ZEPTOS_LINK_EXTRA` names the
//! bitcode of the C files, one a line. `ZEPTOS_LINK_HEAP` is the heap a module starts with, in bytes.
//! `link --self-test` runs each edit on a small module.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const features = "+simd128,+bulk-memory,+mutable-globals,+sign-ext,+nontrapping-fptoint";
const stack = "stack-size=1048576";
const passes = "-passes=default<Oz>,mergefunc";

const Tools = struct {
    init: std.process.Init,
    arena: Allocator,
    bin: []const u8,
    work: []const u8,

    fn path(tools: *const Tools, name: []const u8) ![]const u8 {
        return tools.arena.print("{s}/{s}", .{ tools.work, name });
    }

    fn run(tools: *const Tools, name: []const u8, args: []const []const u8) !void {
        assert(name.len != 0);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(tools.arena, try tools.arena.print("{s}/{s}", .{ tools.bin, name }));
        try argv.appendSlice(tools.arena, args);
        var child = try std.process.spawn(tools.init.io, .{ .argv = argv.items });
        const term = try child.wait(tools.init.io);
        switch (term) {
            .exited => |code| if (code == 0) return,
            else => {},
        }
        std.debug.print("link: {s} failed\n", .{name});
        return error.ToolFailed;
    }

    fn read(tools: *const Tools, name: []const u8) ![]const u8 {
        const limit: std.Io.Limit = .limited(256 << 20);
        return std.Io.Dir.cwd().readFileAlloc(tools.init.io, name, tools.arena, limit);
    }

    fn write(tools: *const Tools, name: []const u8, data: []const u8) !void {
        assert(data.len != 0);
        try std.Io.Dir.cwd().writeFile(tools.init.io, .{ .sub_path = name, .data = data });
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const work = init.environ_map.get("ZEPTOS_LINK_DIR") orelse return error.MissingLinkDir;
    const tools: Tools = .{
        .init = init,
        .arena = arena,
        .bin = init.environ_map.get("ZEPTOS_LLVM_BIN") orelse "/usr/lib/llvm-22/bin",
        .work = work,
    };
    if (args.len == 2 and std.mem.eql(u8, args[1], "--self-test")) return selfTest(&tools);
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version")) return tools.run("wasm-ld", args[1..]);
    }
    try link(&tools, try expand(&tools, args[1..]));
}

/// `args` with each `@FILE` replaced by the arguments of that response file, one a line.
fn expand(tools: *const Tools, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "@")) {
            try out.append(tools.arena, arg);
            continue;
        }
        var lines = std.mem.tokenizeScalar(u8, try tools.read(arg[1..]), '\n');
        while (lines.next()) |line| try out.append(tools.arena, std.mem.trim(u8, line, "\"' "));
    }
    return out.items;
}

fn link(tools: *const Tools, args: []const []const u8) !void {
    var bitcode: std.ArrayList([]const u8) = .empty;
    var rest: std.ArrayList([]const u8) = .empty;
    var output: ?[]const u8 = null;
    var index: u32 = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-o")) {
            index += 1;
            output = args[index];
        } else if (std.mem.eql(u8, arg, "--strip-all") or std.mem.eql(u8, arg, "--compress-relocations")) {
            // `wasm-opt` strips the names after `ZEPTOS_RAW` keeps a copy with them. `wasm-ld`
            // compresses relocations only in a module without names.
        } else if (std.mem.eql(u8, arg, "--export-if-defined=__wasm_call_ctors")) {
            // No C or Blood file here has a constructor, so no host calls one.
        } else if (try isBitcode(tools, arg)) {
            try bitcode.append(tools.arena, arg);
        } else try rest.append(tools.arena, arg);
    }
    const out = output orelse return error.NoOutput;
    try rest.appendSlice(tools.arena, &.{ "-z", stack, "-o", out });
    if (tools.init.environ_map.get("ZEPTOS_LINK_HEAP")) |bytes| {
        try rest.append(tools.arena, try tools.arena.print("--initial-heap={s}", .{bytes}));
    }
    const listed = tools.init.environ_map.get("ZEPTOS_LINK_EXPORTS") orelse return error.MissingExports;
    var names = std.mem.tokenizeScalar(u8, try tools.read(listed), '\n');
    while (names.next()) |name| try rest.append(tools.arena, try tools.arena.print("--export={s}", .{name}));
    if (bitcode.items.len == 0) {
        try tools.run("wasm-ld", rest.items);
        return;
    }

    // Blood keeps the module of this link when its own edit fails, without a word. That module then
    // lacks the second optimization, so `out` holds no module until Blood writes one.
    try tools.write(try tools.path("arguments"), try std.mem.join(tools.arena, "\n", args));
    if (tools.init.environ_map.get("ZEPTOS_LINK_EXTRA")) |extra| {
        var files = std.mem.tokenizeScalar(u8, try tools.read(extra), '\n');
        while (files.next()) |file| try bitcode.append(tools.arena, file);
    }
    const joined = try tools.path("joined.ll");
    const text = try tools.path("edited.ll");
    const edited = try tools.path("edited.bc");
    try tools.run("llvm-link", try concat(tools, &.{ "-S", "-o", joined }, bitcode.items));
    _ = try editText(tools, joined, text, hideExports);
    if (try editText(tools, text, text, trapAtOnce) == 0) return error.NoTrap;
    try tools.run("llvm-as", &.{ text, "-o", edited });
    try tools.run("wasm-ld", try concat(tools, rest.items, &.{edited}));
    try std.Io.Dir.cwd().deleteFile(tools.init.io, out);

    // `--save-temps` of the arguments left the optimized program beside `out`.
    const whole = try tools.arena.print("{s}.0.5.precodegen.bc", .{out});
    const small = try tools.path("small.ll");
    try tools.run("opt", &.{ whole, "-S", passes, "-o", small });
    // Before the second run, LLVM still finds buffers that are always empty and deletes their drops.
    const drops = try editText(tools, small, small, dropBuffers);
    try tools.run("opt", &.{ small, passes, "-o", whole });
    std.debug.print("link: {d} drops in one call\n", .{drops});
}

fn concat(tools: *const Tools, a: []const []const u8, b: []const []const u8) ![]const []const u8 {
    return std.mem.concat(tools.arena, []const u8, &.{ a, b });
}

fn isBitcode(tools: *const Tools, name: []const u8) !bool {
    if (name.len == 0 or name[0] == '-') return false;
    const file = std.Io.Dir.cwd().openFile(tools.init.io, name, .{}) catch return false;
    defer file.close(tools.init.io);
    var magic: [4]u8 = undefined;
    const count = file.readPositionalAll(tools.init.io, &magic, 0) catch return false;
    return count == 4 and std.mem.eql(u8, &magic, "BC\xc0\xde");
}

/// Makes each function that records why the program stopped trap through one function instead.
/// Returns the functions changed.
fn trapAtOnce(_: Allocator, text: []const u8, w: *Writer) !u32 {
    const names = [_][]const u8{ "@__blood_trap_", "@__blood_rt_trap(" };
    var changed: u32 = 0;
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (inside) {
            inside = !std.mem.eql(u8, line, "}");
            continue;
        }
        const known = for (names) |name| {
            if (std.mem.startsWith(u8, line, "define ") and std.mem.indexOf(u8, line, name) != null) break true;
        } else false;
        if (!known) {
            try w.print("{s}\n", .{line});
            continue;
        }
        // The attribute group names `noinline`, so the function gets attributes of its own.
        const end = std.mem.lastIndexOf(u8, line, " #") orelse return error.UnreadableFunction;
        assert(std.mem.endsWith(u8, line, " {"));
        try w.print("{s} alwaysinline cold noreturn nounwind {{\n", .{line[0..end]});
        try w.writeAll("  call fastcc void @zeptos_stop()\n  unreachable\n}\n");
        inside = true;
        changed += 1;
    }
    if (std.mem.indexOf(u8, text, "\ndeclare void @llvm.trap()") == null) {
        try w.writeAll("declare void @llvm.trap()\n");
    }
    try w.writeAll(
        \\define internal fastcc void @zeptos_stop() noinline cold noreturn nounwind {
        \\  call void @llvm.trap()
        \\  unreachable
        \\}
        \\
    );
    return changed;
}

/// Writes the text of `from` to `to`, edited.
fn editText(tools: *const Tools, from: []const u8, to: []const u8, comptime edit: anytype) !u32 {
    const text = try tools.read(from);
    var out: Writer.Allocating = try .initCapacity(tools.arena, text.len + text.len / 4);
    const count = try edit(tools.arena, text, &out.writer);
    try tools.write(to, out.written());
    return count;
}

/// Removes the marks that export a function, since the command line names every export. Returns the
/// marks removed.
fn hideExports(_: Allocator, text: []const u8, w: *Writer) !u32 {
    const mark = "\"wasm-export-name\"=\"";
    var removed: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@llvm.used = ")) continue;
        var rest = line;
        while (std.mem.indexOf(u8, rest, mark)) |at| {
            const end = std.mem.indexOfScalarPos(u8, rest, at + mark.len, '"') orelse return error.UnreadableExport;
            try w.writeAll(rest[0..at]);
            rest = rest[end + 1 ..];
            removed += 1;
        }
        try w.print("{s}\n", .{rest});
    }
    return removed;
}

fn closing(line: []const u8, open: usize) ?usize {
    var depth: u32 = 0;
    for (line[open..], open..) |c, at| switch (c) {
        '(' => depth += 1,
        ')' => {
            depth -= 1;
            if (depth == 0) return at;
        },
        else => {},
    };
    return null;
}

/// The parenthesis that opens the arguments, after the callee's name.
fn argumentsAt(line: []const u8, start: usize) ?usize {
    var at = start;
    while (at < line.len and line[at] != '@' and line[at] != '%') at += 1;
    var quoted = false;
    while (at < line.len) : (at += 1) {
        if (line[at] == '"') quoted = !quoted;
        if (!quoted and line[at] == '(') return at;
    }
    return null;
}

/// `line` without the metadata at its end.
fn bare(line: []const u8) []const u8 {
    return line[0 .. std.mem.indexOf(u8, line, ", !") orelse line.len];
}

/// A pointer into a buffer's header: the header's name, and 8 or 16 for its length and capacity.
const Field = struct { base: []const u8, offset: []const u8 };

fn fieldOf(line: []const u8) ?Field {
    const marker = " = getelementptr inbounds nuw i8, ptr ";
    const at = std.mem.indexOf(u8, line, marker) orelse return null;
    const base = line[at + marker.len ..];
    const comma = std.mem.indexOfScalar(u8, base, ',') orelse return null;
    const offset = bare(base[comma..]);
    if (!std.mem.eql(u8, offset, ", i32 8") and !std.mem.eql(u8, offset, ", i32 16")) return null;
    return .{ .base = base[0..comma], .offset = offset[", i32 ".len..] };
}

fn nameOf(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, " = ") orelse return "";
    return std.mem.trimStart(u8, line[0..at], " ");
}

const free = "@\"blood$std.rt.buf_free_sized$";

/// Replaces each `if capacity != 0 { buf_free_sized(pointer) }` by a call of a function that tests the
/// capacity. The block may load the pointer too, which reads the same header as the capacity. Returns
/// the places changed.
fn dropBuffers(arena: Allocator, text: []const u8, w: *Writer) !u32 {
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| try lines.append(arena, line);
    var callee: ?[]const u8 = null;
    var changed: u32 = 0;
    var labels: std.StringHashMapUnmanaged(usize) = .empty;
    var zeros: std.StringHashMapUnmanaged([]const u8) = .empty;
    var block: []const u8 = "";
    for (lines.items, 0..) |line, at| {
        if (std.mem.startsWith(u8, line, "define ")) {
            labels.clearRetainingCapacity();
            zeros.clearRetainingCapacity();
            block = "";
            for (lines.items[at..], at..) |inner, place| {
                if (std.mem.eql(u8, inner, "}")) break;
                if (labelOf(inner)) |label| try labels.put(arena, label, place);
            }
        }
        if (labelOf(line)) |label| block = label;
        const test_mark = " = icmp eq i64 ";
        if (std.mem.indexOf(u8, line, test_mark)) |mark| {
            const compared = bare(line[mark + test_mark.len ..]);
            if (std.mem.endsWith(u8, compared, ", 0")) {
                try zeros.put(arena, nameOf(line), compared[0 .. compared.len - ", 0".len]);
            }
        }
        const drop = dropAt(lines.items, line, &labels, &zeros) orelse continue;
        if (!try joinBlocks(arena, lines.items, drop.end, block, drop.start)) continue;
        lines.items[at] = try arena.print("  br label %{s}", .{drop.start});
        const call = lines.items[drop.call];
        const name = std.mem.indexOf(u8, call, free).?;
        const open = argumentsAt(call, name).?;
        const close = closing(call, open).?;
        callee = call[name..open];
        // The header may lie in the caller's frame, which a `tail` call does not read.
        lines.items[drop.call] = if (headerOf(lines.items, at, drop)) |header|
            try arena.print("  call fastcc void @zeptos_drop_header(ptr {s}{s}", .{ header, call[close..] })
        else
            try arena.print("{s}@zeptos_drop_buffer{s}, i64 {s}{s}", .{
                call[0..name], call[open..close], drop.capacity, call[close..],
            });
        changed += 1;
    }
    for (lines.items) |line| try w.print("{s}\n", .{line});
    try w.print(
        \\define internal fastcc void @zeptos_drop_buffer(i64 %pointer, i64 %capacity) noinline nounwind minsize optsize {{
        \\  %empty = icmp eq i64 %capacity, 0
        \\  br i1 %empty, label %end, label %full
        \\full:
        \\  call fastcc void {s}(i64 %pointer)
        \\  br label %end
        \\end:
        \\  ret void
        \\}}
        \\define internal fastcc void @zeptos_drop_header(ptr %header) noinline nounwind minsize optsize {{
        \\  %pointer = load i32, ptr %header, align 4
        \\  %wide = zext i32 %pointer to i64
        \\  %place = getelementptr inbounds i8, ptr %header, i32 16
        \\  %capacity = load i64, ptr %place, align 4
        \\  tail call fastcc void @zeptos_drop_buffer(i64 %wide, i64 %capacity)
        \\  ret void
        \\}}
        \\
    , .{callee orelse return error.NoDrop});
    return changed;
}

/// The header that holds the pointer and the capacity of a drop, when neither changes from the load
/// of the capacity to the branch at line `at`.
fn headerOf(lines: []const []const u8, at: usize, drop: Drop) ?[]const u8 {
    const pointer = drop.call - 3;
    if (std.mem.indexOf(u8, lines[pointer + 1], "= ptrtoint ptr ") == null) return null;
    if (std.mem.indexOf(u8, lines[pointer + 2], "= zext i32 ") == null) return null;
    const header = loadedFrom(lines[pointer], "ptr") orelse return null;
    var index = at;
    const load = while (index > 0) {
        index -= 1;
        const line = lines[index];
        if (line.len == 0 or line[0] != ' ') return null;
        if (std.mem.eql(u8, nameOf(line), drop.capacity)) break line;
        const writes = [_][]const u8{ "  store ", " call ", " atomicrmw ", " cmpxchg " };
        for (writes) |name| if (std.mem.indexOf(u8, line, name) != null) return null;
    } else return null;
    const place = loadedFrom(load, "i64") orelse return null;
    while (index > 0) {
        index -= 1;
        if (std.mem.startsWith(u8, lines[index], "define ")) return null;
        if (!std.mem.eql(u8, nameOf(lines[index]), place)) continue;
        const field = fieldOf(lines[index]) orelse return null;
        if (!std.mem.eql(u8, field.offset, "16") or !std.mem.eql(u8, field.base, header)) return null;
        return header;
    }
    return null;
}

/// The address that a line loads a `kind` from.
fn loadedFrom(line: []const u8, kind: []const u8) ?[]const u8 {
    const marker = " = load ";
    const at = (std.mem.indexOf(u8, line, marker) orelse return null) + marker.len;
    if (!std.mem.startsWith(u8, line[at..], kind)) return null;
    const middle = ", ptr ";
    if (!std.mem.startsWith(u8, line[at + kind.len ..], middle)) return null;
    const address = line[at + kind.len + middle.len ..];
    return address[0 .. std.mem.indexOfScalar(u8, address, ',') orelse return null];
}

/// A branch to block `start`, which frees a buffer in line `call`, or to `end`, which follows it.
const Drop = struct { capacity: []const u8, start: []const u8, end: usize, call: usize };

fn dropAt(
    lines: []const []const u8,
    line: []const u8,
    labels: *const std.StringHashMapUnmanaged(usize),
    zeros: *const std.StringHashMapUnmanaged([]const u8),
) ?Drop {
    const branch = "  br i1 ";
    if (!std.mem.startsWith(u8, line, branch)) return null;
    var parts = std.mem.splitSequence(u8, bare(line[branch.len..]), ", label %");
    const capacity = zeros.get(parts.first()) orelse return null;
    const end = parts.next() orelse return null;
    const start = parts.next() orelse return null;
    const top = labels.get(start) orelse return null;
    // Only this branch enters the block, so its own test is the one that guards the call.
    const enters = std.mem.indexOf(u8, lines[top], "; preds = ") orelse return null;
    if (std.mem.count(u8, lines[top][enters..], "%") != 1) return null;
    var at = top + 1;
    while (std.mem.indexOf(u8, lines[at], free) == null) : (at += 1) {
        const value = std.mem.indexOf(u8, lines[at], " = ") orelse return null;
        const known = [_][]const u8{ "load ptr,", "load i64,", "getelementptr ", "ptrtoint ptr ", "zext i32 " };
        for (known) |name| {
            if (std.mem.startsWith(u8, lines[at][value + 3 ..], name)) break;
        } else return null;
    }
    if (std.mem.indexOf(u8, lines[at], "call fastcc void ") == null) return null;
    const jump = "  br label %";
    if (!std.mem.startsWith(u8, lines[at + 1], jump)) return null;
    if (!std.mem.eql(u8, bare(lines[at + 1][jump.len..]), end)) return null;
    return .{ .capacity = capacity, .start = start, .end = labels.get(end) orelse return null, .call = at };
}

/// Removes `block` from the blocks that enter the one at line `top`. Returns false, with
/// no line changed, when a value there depends on whether `through` ran.
fn joinBlocks(arena: Allocator, lines: [][]const u8, top: usize, block: []const u8, through: []const u8) !bool {
    var edits: std.ArrayList([]const u8) = .empty;
    for (lines[top + 1 ..]) |line| {
        const mark = std.mem.indexOf(u8, line, " = phi ") orelse break;
        var skipped: ?[]const u8 = null;
        var kept: ?[]const u8 = null;
        var out: Writer.Allocating = .init(arena);
        const open = std.mem.indexOf(u8, line[mark..], " [ ") orelse return false;
        try out.writer.writeAll(line[0 .. mark + open]);
        var entries = std.mem.splitSequence(u8, line[mark + open ..], " [ ");
        assert(entries.first().len == 0);
        var count: u32 = 0;
        var tail: []const u8 = "";
        while (entries.next()) |entry| {
            const close = std.mem.lastIndexOf(u8, entry, " ]") orelse return false;
            const comma = std.mem.lastIndexOf(u8, entry[0..close], ", %") orelse return false;
            const from = entry[comma + ", %".len .. close];
            if (std.mem.eql(u8, from, through)) kept = entry[0..comma];
            tail = std.mem.trimStart(u8, entry[close + " ]".len ..], ",");
            if (std.mem.eql(u8, from, block)) {
                skipped = entry[0..comma];
                continue;
            }
            try out.writer.print("{s} [ {s} ]", .{ if (count == 0) "" else ",", entry[0..close] });
            count += 1;
        }
        try out.writer.writeAll(if (tail.len == 0) "" else try arena.print(",{s}", .{tail}));
        if (kept == null or skipped == null or !std.mem.eql(u8, kept.?, skipped.?)) return false;
        try edits.append(arena, out.written());
    }
    for (edits.items, top + 1..) |line, at| lines[at] = line;
    return true;
}

/// The label that starts a block, as branches name it.
fn labelOf(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] == ' ' or line[0] == '}') return null;
    if (line[0] == '"') {
        const close = std.mem.indexOfScalarPos(u8, line, 1, '"') orelse return null;
        return if (close + 1 < line.len and line[close + 1] == ':') line[0 .. close + 1] else null;
    }
    const end = std.mem.indexOfAny(u8, line, ": ") orelse return null;
    return if (line[end] == ':') line[0..end] else null;
}

/// Compares what the edited module returns with arithmetic that JavaScript does on its own.
const check =
    \\const { exports: e } = new WebAssembly.Instance(new WebAssembly.Module(
    \\  require("fs").readFileSync(process.argv[1])));
    \\const equal = (a, b) => { if (a !== b) throw new Error(`${a} is not ${b}`); };
    \\equal(e.dropped(3n, 4n), 3n);
    \\equal(e.dropped(5n, 0n), 3n);
    \\equal(e.dropped(8n, 1n), 11n);
    \\equal(e.dropped_header(20n, 0n), 11n);
    \\equal(e.dropped_header(20n, 9n), 31n);
    \\equal(e.told(0n, 0n), 0n);
    \\equal(e.told(0n, 9n), 1n);
    \\equal(e.checked(9), 0);
    \\let trapped = false;
    \\try { e.checked(10); } catch (error) { trapped = error instanceof WebAssembly.RuntimeError; }
    \\equal(trapped, true);
    \\equal(e.checked(0), 0);
;

/// Runs the edits on `self.ll`, optimizes it as the program, and compares its results with known ones.
fn selfTest(tools: *const Tools) !void {
    const source = try tools.path("self.ll");
    try tools.write(source, @embedFile("self.ll"));
    if (try editText(tools, source, source, trapAtOnce) != 1) return error.TrapNotAtOnce;
    if (try editText(tools, source, source, dropBuffers) != 2) return error.DropNotMoved;
    if (std.mem.indexOf(u8, try tools.read(source), "@zeptos_drop_header(ptr %header)") == null) return error.DropNotMoved;
    try tools.run("opt", &.{ source, "-S", passes, "-o", source });
    const object = try tools.path("self.o");
    const module = try tools.path("self.wasm");
    try tools.run("llc", &.{ "-O2", "-filetype=obj", "-mattr=" ++ features, source, "-o", object });
    try tools.run("wasm-ld", &.{ object, "--no-entry", "--export-all", "-o", module });
    const result = try std.process.run(tools.arena, tools.init.io, .{
        .argv = &.{ "node", "-e", check, module },
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("{s}", .{result.stderr});
        return error.WrongResult;
    }
}
