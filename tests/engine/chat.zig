//! The Chat Completions reducer in Blood against the traces of an independent reader in `tests/oracle/openai-chat/reducer`
//! (that directory's README holds the commands). A library of `tests/engine/library.sh` serves the reducer.
//!
//! Every stream in `tests/fixtures/openai-chat` goes through `core.sse` and `core.protocol.chat` whole, a byte at a time, and split at
//! every byte. The comparison applies this mapping, the whole of what differs:
//!
//! - A `failed` output is the oracle's `error ProviderError`, and `finished` with reason
//!   `content_filter` is `error ContentFiltered` when its raw reason is "content_filter"
//!   and `error Refused` when it is "refusal".
//! - The oracle's `MalformedChatCompletionsChunk` is `MalformedChunk`.
//! - The oracle's `generation` and `provider_state` lines and its `reasoning` count are dropped,
//!   and a count the oracle reports as null is 0.
//! - The oracle refuses the streams in `accepted`, which real servers send, and the reducer reads
//!   them. Their traces are written there by hand from the streams.
//!
//! `src/reply/chat_tests.blood` compares the messages of a request with the bodies in `tests/oracle/openai-chat/writer`.
const std = @import("std");
const testing = std.testing;

const corpus_dir = "tests/fixtures/openai-chat";
const goldens_dir = "tests/oracle/openai-chat/reducer";

extern fn zeptos_chat_records(first: usize, rest: usize, body: [*]const u8, body_len: usize, at: *[*]const u8, len: *usize) ?*anyopaque;
extern fn zeptos_internals_free(result: ?*anyopaque) void;

const Kind = enum(u8) { text, thinking, signature, redacted_thinking, tool_start, tool_input, compaction, block_stop, finished, failed, malformed };

const Reader = struct {
    bytes: []const u8,

    fn int(r: *Reader, comptime T: type) T {
        defer r.bytes = r.bytes[@sizeOf(T)..];
        return std.mem.readInt(T, r.bytes[0..@sizeOf(T)], .little);
    }

    fn text(r: *Reader) []const u8 {
        const len = r.int(u32);
        defer r.bytes = r.bytes[len..];
        return r.bytes[0..len];
    }
};

/// The reply of one stream in the oracle's trace format. The body arrives `first` bytes, then `rest` bytes at a time.
fn trace(gpa: std.mem.Allocator, body: []const u8, first: usize, rest: usize) ![]u8 {
    var at: [*]const u8 = undefined;
    var len: usize = 0;
    const result = zeptos_chat_records(first, rest, body.ptr, body.len, &at, &len) orelse return error.OutOfMemory;
    defer zeptos_internals_free(result);
    var from: Reader = .{ .bytes = at[0..len] };
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    // The call being emitted: its `tool_start` header and its joined argument fragments.
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(gpa);
    var arguments: std.ArrayList(u8) = .empty;
    defer arguments.deinit(gpa);
    var calls: usize = 0;
    while (from.bytes.len > 0) {
        const number = from.int(u32);
        const kind: Kind = @fromBackingInt(@intCast(from.int(u8)));
        const a = from.text();
        const b = from.text();
        switch (kind) {
            .thinking, .text => {
                try w.print("{d} {t} ", .{ number, kind });
                try std.json.Stringify.value(a, .{}, w);
                try w.writeByte('\n');
            },
            .tool_start => {
                try testing.expectEqual(0, header.items.len);
                try header.print(gpa, "call {d} id {f} name {f}", .{ calls, std.json.fmt(a, .{}), std.json.fmt(b, .{}) });
                calls += 1;
            },
            .tool_input => {
                try testing.expect(header.items.len != 0);
                try arguments.appendSlice(gpa, a);
            },
            .block_stop => {
                try w.print("{s} arguments {f}\n", .{ header.items, std.json.fmt(arguments.items, .{}) });
                header.clearRetainingCapacity();
                arguments.clearRetainingCapacity();
            },
            .failed => {
                try w.print("error ProviderError at {d}\n", .{number});
                return out.toOwnedSlice();
            },
            .malformed => {
                // Blood shows an error as `Error.Name`.
                try w.print("error {s} at {d}\n", .{ a[std.mem.lastIndexOfScalar(u8, a, '.').? + 1 ..], number });
                return out.toOwnedSlice();
            },
            .finished => {
                const input = from.int(u64);
                const output = from.int(u64);
                const cache_read = from.int(u64);
                try testing.expectEqual(0, from.int(u64));
                try testing.expectEqual(0, from.bytes.len);
                if (std.mem.eql(u8, b, "filtered")) {
                    const name = if (std.mem.eql(u8, a, "refusal")) "Refused" else "ContentFiltered";
                    try w.print("error {s} at {d}\n", .{ name, number });
                } else {
                    try w.print("finish {s}\n", .{a});
                    try w.print("usage input={d} output={d} cache_read={d}\n", .{ input, output, cache_read });
                }
                return out.toOwnedSlice();
            },
            .signature, .redacted_thinking, .compaction => unreachable,
        }
    }
    // The engine reports a stream that ends before its reply does.
    try w.writeAll("error IncompleteStream at end\n");
    return out.toOwnedSlice();
}

/// An oracle trace with the mapping in the module comment applied.
fn normalize(gpa: std.mem.Allocator, golden: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    while (lines.next()) |text| {
        if (text.len == 0) continue;
        if (std.mem.startsWith(
            u8,
            text,
            "generation ",
        ) or std.mem.startsWith(u8, text, "provider_state ")) continue;
        if (std.mem.startsWith(u8, text, "usage ")) {
            const kept = text[0 .. std.mem.indexOf(u8, text, " reasoning=") orelse text.len];
            const zeroed = try std.mem.replaceOwned(u8, gpa, kept, "=null", "=0");
            defer gpa.free(zeroed);
            try out.appendSlice(gpa, zeroed);
        } else if (std.mem.startsWith(u8, text, "error MalformedChatCompletionsChunk ")) {
            try out.appendSlice(gpa, "error MalformedChunk ");
            try out.appendSlice(gpa, text["error MalformedChatCompletionsChunk ".len..]);
        } else try out.appendSlice(gpa, text);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

/// Streams the oracle refuses and the reducer reads, with the trace each one holds.
const accepted = std.StaticStringMap([]const u8).initComptime(.{
    // Azure sends its prompt's filter results in a first chunk without a choice.
    .{ "azure-prompt-filter-first.sse", "2 text \"Hi\"\nfinish stop\n" ++ no_usage },
    // Cloudflare numbers its last chunk apart from the rest.
    .{ "chunk-id-changes.sse", "1 text \"a\"\n2 text \"b\"\nfinish stop\n" ++ no_usage },
    .{ "empty-choices-before-finish.sse", "1 text \"a\"\nfinish stop\n" ++ no_usage },
    // DeepInfra and Mistral finish a reply that made calls with `stop`.
    .{
        "finish-stop-with-call.sse",
        "call 0 id \"call_x\" name \"read_file\" arguments \"{}\"\nfinish tool_calls\n" ++ no_usage,
    },
    // Usage is a report beside the reply, so a sum that is off does not refuse it.
    .{ "usage-total-mismatch.sse", "1 text \"a\"\nfinish stop\nusage input=10 output=2 cache_read=0\n" },
});
const no_usage = "usage input=0 output=0 cache_read=0\n";

fn readFile(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 22));
}

fn listCorpus(gpa: std.mem.Allocator) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, corpus_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".sse")) try names.append(
            gpa,
            try gpa.dupe(u8, entry.name),
        );
    }
    return names.toOwnedSlice(gpa);
}

test "every corpus stream reduces to its oracle trace, at every split point" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const names = try listCorpus(gpa);
    // A golden for every stream and a stream for every golden, so no file is silently skipped.
    var goldens = try std.Io.Dir.cwd().openDir(testing.io, goldens_dir, .{ .iterate = true });
    defer goldens.close(testing.io);
    var golden_count: usize = 0;
    var it = goldens.iterate();
    while (try it.next(testing.io)) |entry| golden_count += @intFromBool(
        std.mem.endsWith(u8, entry.name, ".txt"),
    );
    try testing.expectEqual(names.len, golden_count);
    try testing.expect(names.len >= 30);

    var failures: usize = 0;
    for (names) |name| {
        const body = try readFile(gpa, corpus_dir, name);
        const golden_name = try std.mem.concat(
            gpa,
            u8,
            &.{ name[0 .. name.len - ".sse".len], ".txt" },
        );
        const oracle = try normalize(gpa, try readFile(gpa, goldens_dir, golden_name));
        const expected = accepted.get(name) orelse oracle;
        // An entry of `accepted` that the oracle reads too would hide a difference.
        if (accepted.has(name)) try testing.expect(std.mem.indexOf(u8, oracle, "error ") != null);
        const whole = try trace(gpa, body, body.len, body.len);
        if (!std.mem.eql(u8, expected, whole)) {
            failures += 1;
            std.debug.print(
                "{s}: differs from the oracle\n--- oracle\n{s}--- zeptos\n{s}",
                .{ name, expected, whole },
            );
            continue;
        }
        const bytewise = try trace(gpa, body, 1, 1);
        try testing.expectEqualStrings(expected, bytewise);
        for (1..body.len) |split| {
            const got = try trace(testing.allocator, body, split, body.len);
            defer testing.allocator.free(got);
            if (!std.mem.eql(u8, expected, got)) {
                std.debug.print("{s}: split at {d} differs\n", .{ name, split });
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}
