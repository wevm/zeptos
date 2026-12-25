//! Trace validation: checks that what the engine actually fed a pure core is a behavior of the
//! core's TLA+ model, the direction a lab never checks (a lab walks the core along the model's
//! graph). A trace build of the engine (`engine.trace_dir`) records each core step as one JSON
//! line, and a host writes each engine's records to an `.ndjson` file. This tool reads every
//! file, keeps the records of one packet's core, writes them into `TraceData.tla` beside the
//! packet's `Trace<Packet>.tla`, and runs TLC on `trace.cfg`. The trace spec walks the model's
//! actions along each trace and prints how far each one matched. A trace that stops short is
//! rejected, and the tool prints the record no model step matches, with its file and line.
//!
//! Usage:
//!   tracecheck --clear <traces dir>
//!   tracecheck <java> <tla2tools.jar> <spec dir> <traces dir>...
//!
//! Record rules, the same for every packet: `core` names the packet the record belongs to, a
//! record whose `e` is `sync` merges its fields into the packet's record before it (the engine
//! appended after the step), and `core` `meta` lines name the session for the report. A file
//! with no record of the packet is skipped. Traces go to TLC in chunks of at most
//! `chunk_records` records, one TLC per chunk, run beside each other, since one TLC run with one
//! worker reads the progress registers the trace spec writes. This is the method of Cirstea,
//! Kuppe, Loillier, Merz, and Rogers, "Validating Traces of Distributed Programs Against TLA+
//! Specifications" (2024), with the trace as a TLA+ constant instead of their JSON reader, which
//! lives in the CommunityModules the pinned jar does not hold.
const std = @import("std");

/// Records per TLC run. A chunk of 20,000 records parses and checks in about 10 s.
const chunk_records = 20_000;
/// TLC runs at once.
const jobs = 4;

const Trace = struct {
    path: []const u8,
    /// The `meta` line, or empty.
    meta: []const u8,
    records: std.ArrayList(Record) = .empty,
};

const Record = struct {
    /// The 1-based line of the step record in its file.
    line: u32,
    fields: std.json.ObjectMap,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--clear")) {
        std.Io.Dir.cwd().deleteTree(io, args[2]) catch {};
        try std.Io.Dir.cwd().createDirPath(io, args[2]);
        return;
    }
    if (args.len < 5) {
        std.debug.print(
            "usage: tracecheck --clear <dir>\n" ++
                "       tracecheck <java> <tla2tools.jar> <spec dir> <traces dir>...\n",
            .{},
        );
        std.process.exit(2);
    }
    const spec_dir = args[3];
    const packet = std.fs.path.basename(spec_dir);
    std.debug.assert(packet.len > 0);
    var traces: std.ArrayList(Trace) = .empty;
    for (args[4..]) |dir| try collect(arena, io, .{ .dir = dir, .packet = packet }, &traces);
    var records: usize = 0;
    for (traces.items) |trace| records += trace.records.items.len;
    if (traces.items.len == 0) {
        std.debug.print("tracecheck {s}: no trace holds a {s} record\n", .{ packet, packet });
        std.process.exit(1);
    }
    const chunks = try split(arena, traces.items);
    const results = try arena.alloc(Chunk, chunks.len);
    for (results, chunks, 0..) |*result, range, k| result.* = .{
        .arena = arena,
        .io = io,
        .java = args[1],
        .jar = args[2],
        .spec_dir = spec_dir,
        .packet = packet,
        .index = k,
        .traces = traces.items[range[0]..range[1]],
    };
    try runAll(io, results);
    var rejected: usize = 0;
    for (results) |result| rejected += try report(result);
    std.debug.print("tracecheck {s}: {d} traces, {d} records, {d} TLC runs, {d} rejected\n", .{
        packet, traces.items.len, records, chunks.len, rejected,
    });
    if (rejected != 0) std.process.exit(1);
}

const Source = struct { dir: []const u8, packet: []const u8 };

/// Reads every `.ndjson` file in `source.dir`, in name order, and appends each one that holds a
/// record of the packet.
fn collect(
    arena: std.mem.Allocator,
    io: std.Io,
    source: Source,
    traces: *std.ArrayList(Trace),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, source.dir, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".ndjson")) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        const path = try std.fs.path.join(arena, &.{ source.dir, name });
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20));
        const trace = try parse(arena, .{ .path = path, .text = text, .packet = source.packet });
        if (trace.records.items.len > 0) try traces.append(arena, trace);
    }
    std.debug.assert(traces.items.len <= traces.capacity);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const File = struct { path: []const u8, text: []const u8, packet: []const u8 };

fn parse(arena: std.mem.Allocator, file: File) !Trace {
    var trace: Trace = .{ .path = file.path, .meta = "" };
    var lines = std.mem.splitScalar(u8, file.text, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        number += 1;
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        if (value != .object) return error.BadRecord;
        const fields = value.object;
        const core = fields.get("core") orelse return error.BadRecord;
        if (core != .string) return error.BadRecord;
        if (std.mem.eql(u8, core.string, "meta")) trace.meta = line;
        if (!std.mem.eql(u8, core.string, file.packet)) continue;
        const e = fields.get("e") orelse return error.BadRecord;
        if (e == .string and std.mem.eql(u8, e.string, "sync")) {
            // The engine appended after the step, so its fields belong to the record before.
            const last = if (trace.records.items.len > 0)
                &trace.records.items[trace.records.items.len - 1]
            else
                return error.SyncFirst;
            var it = fields.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "e")) continue;
                try last.fields.put(arena, kv.key_ptr.*, kv.value_ptr.*);
            }
            continue;
        }
        try trace.records.append(arena, .{ .line = number, .fields = fields });
    }
    std.debug.assert(number > 0 or file.text.len == 0);
    return trace;
}

/// Splits the traces into runs of at most `chunk_records` records, a long trace alone.
fn split(arena: std.mem.Allocator, traces: []const Trace) ![]const [2]usize {
    var chunks: std.ArrayList([2]usize) = .empty;
    var start: usize = 0;
    var size: usize = 0;
    for (traces, 0..) |trace, i| {
        const n = trace.records.items.len;
        if (i > start and size + n > chunk_records) {
            try chunks.append(arena, .{ start, i });
            start = i;
            size = 0;
        }
        size += n;
    }
    try chunks.append(arena, .{ start, traces.len });
    std.debug.assert(chunks.items.len > 0);
    std.debug.assert(chunks.items[chunks.items.len - 1][1] == traces.len);
    return chunks.items;
}

/// One TLC run over some traces, and what it printed.
const Chunk = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    java: []const u8,
    jar: []const u8,
    spec_dir: []const u8,
    packet: []const u8,
    index: usize,
    traces: []const Trace,
    out: []const u8 = "",
    /// The error that stopped the run, by name.
    failed: ?[]const u8 = null,

    fn run(self: *Chunk) void {
        self.out = self.check() catch |err| {
            self.failed = @errorName(err);
            return;
        };
    }

    fn check(self: *Chunk) ![]const u8 {
        const arena = self.arena;
        const io = self.io;
        const dir = try arena.print("/tmp/zeptos-tracecheck-{s}-{d}", .{ self.packet, self.index });
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        try std.Io.Dir.cwd().createDirPath(io, dir);
        try copySpec(arena, io, self.spec_dir, dir);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ dir, "TraceData.tla" }),
            .data = try traceData(arena, self.traces),
        });
        const module = try arena.print("Trace{c}{s}.tla", .{
            std.ascii.toUpper(self.packet[0]),
            self.packet[1..],
        });
        const result = try std.process.run(arena, io, .{
            .argv = &.{
                self.java,           "-XX:+UseParallelGC", "-Xss16m", "-cp",      self.jar,   "tlc2.TLC",
                "-noGenerateSpecTE", "-workers",           "1",       "-cleanup", "-metadir", try std.fs.path.join(arena, &.{ dir, "meta" }),
                "-config",           "trace.cfg",          module,
            },
            .cwd = .{ .path = dir },
            .stdout_limit = .limited(64 << 20),
            .stderr_limit = .limited(1 << 20),
        });
        std.debug.assert(result.stdout.len <= 64 << 20);
        return result.stdout;
    }
};

fn runAll(io: std.Io, chunks: []Chunk) !void {
    var next: usize = 0;
    while (next < chunks.len) {
        const end = @min(next + jobs, chunks.len);
        var futures: [jobs]std.Io.Future(void) = undefined;
        for (chunks[next..end], 0..) |*chunk, i| futures[i] = try io.concurrent(Chunk.run, .{chunk});
        for (futures[0 .. end - next]) |*future| future.await(io);
        next = end;
    }
    std.debug.assert(next == chunks.len);
}

/// Copies the packet's modules and `trace.cfg` into the run's directory.
fn copySpec(arena: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer dir.close(io);
    var target = try std.Io.Dir.cwd().openDir(io, to, .{});
    defer target.close(io);
    var copied: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        const wanted = std.mem.endsWith(u8, entry.name, ".tla") or
            std.mem.eql(u8, entry.name, "trace.cfg");
        if (entry.kind != .file or !wanted) continue;
        try dir.copyFile(entry.name, target, entry.name, io, .{});
        copied += 1;
    }
    _ = arena;
    if (copied < 3) return error.NoTraceSpec;
}

/// `TraceData.tla`: `Traces`, a sequence of traces, each a sequence of records.
fn traceData(arena: std.mem.Allocator, traces: []const Trace) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "---- MODULE TraceData ----\nTraces == <<\n");
    for (traces, 0..) |trace, i| {
        try out.appendSlice(arena, if (i == 0) "  <<" else ",\n  <<");
        for (trace.records.items, 0..) |record, j| {
            if (j > 0) try out.appendSlice(arena, ",\n    ");
            try writeRecord(arena, &out, record.fields);
        }
        try out.appendSlice(arena, ">>");
    }
    try out.appendSlice(arena, "\n>>\n====\n");
    std.debug.assert(out.items.len > 0);
    return out.items;
}

fn writeRecord(arena: std.mem.Allocator, out: *std.ArrayList(u8), fields: std.json.ObjectMap) !void {
    try out.append(arena, '[');
    var first = true;
    var it = fields.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "core")) continue;
        if (!first) try out.appendSlice(arena, ", ");
        first = false;
        try out.print(arena, "{s} |-> ", .{kv.key_ptr.*});
        switch (kv.value_ptr.*) {
            .integer => |n| try out.print(arena, "{d}", .{n}),
            .bool => |b| try out.appendSlice(arena, if (b) "TRUE" else "FALSE"),
            .string => |s| {
                try out.append(arena, '"');
                for (s) |c| {
                    if (c == '"' or c == '\\') try out.append(arena, '\\');
                    try out.append(arena, c);
                }
                try out.append(arena, '"');
            },
            else => return error.BadField,
        }
    }
    std.debug.assert(!first);
    try out.append(arena, ']');
}

/// Prints each trace the run rejected and returns how many. A run that printed no verdict for
/// a trace, or reported an error, fails with its output.
fn report(chunk: Chunk) !usize {
    if (chunk.failed) |err| {
        std.debug.print("tracecheck: TLC run {d} failed: {s}\n", .{ chunk.index, err });
        return chunk.traces.len;
    }
    var rejected: usize = 0;
    var verdicts: usize = 0;
    var lines = std.mem.splitScalar(u8, chunk.out, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "<<\"trace\", ")) continue;
        var numbers = std.mem.tokenizeAny(u8, line["<<\"trace\", ".len..], ", >");
        const i = try std.fmt.parseInt(usize, numbers.next() orelse return error.BadVerdict, 10);
        const matched = try std.fmt.parseInt(usize, numbers.next() orelse return error.BadVerdict, 10);
        const len = try std.fmt.parseInt(usize, numbers.next() orelse return error.BadVerdict, 10);
        verdicts += 1;
        if (matched == len) continue;
        rejected += 1;
        printRejected(chunk.traces[i - 1], matched);
    }
    const clean = std.mem.indexOf(u8, chunk.out, "No error has been found") != null;
    if (verdicts != chunk.traces.len or !clean) {
        std.debug.print("tracecheck: TLC run {d} reported an error:\n{s}\n", .{
            chunk.index,
            chunk.out[chunk.out.len -| 6000..],
        });
        return @max(rejected, 1);
    }
    return rejected;
}

fn printRejected(trace: Trace, matched: usize) void {
    std.debug.assert(matched < trace.records.items.len);
    const record = trace.records.items[matched];
    std.debug.print("REJECTED {s}:{d}: no step of the model matches record {d} of {d}\n", .{
        trace.path,
        record.line,
        matched + 1,
        trace.records.items.len,
    });
    if (trace.meta.len > 0) std.debug.print("  {s}\n", .{trace.meta});
    const from = matched -| 4;
    for (trace.records.items[from .. matched + 1], from..) |r, k| {
        std.debug.print("  {s} {d}: {f}\n", .{
            if (k == matched) ">>" else "  ",
            k + 1,
            std.json.fmt(std.json.Value{ .object = r.fields }, .{}),
        });
    }
}
