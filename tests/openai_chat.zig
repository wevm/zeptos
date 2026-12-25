//! The Chat Completions reducer and writer against oracle traces and bodies, differential (2).
//!
//! Every stream in `tests/fixtures/openai-chat` goes through `core.sse` and
//! `core.protocol.openai_chat` whole, a byte at a time, and split at every byte, and each trace
//! must equal the oracle trace in `tests/oracle/fx/openai-chat/reducer` (that directory's README
//! holds the commands). The comparison applies this mapping, the whole of what differs, each item
//! stated in `src/core/protocol/openai_chat.zig`:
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
//! Each body in `tests/oracle/fx/openai-chat/writer` is the oracle request for one
//! conversation, and the writer must produce it byte for byte.
const std = @import("std");
const core = @import("core");
const options = @import("options");
const chat = core.protocol.openai_chat;
const json = core.json;
const testing = std.testing;

/// The reply of one stream in the oracle's trace format. The body is pushed `first` bytes, then
/// `rest` bytes at a time.
fn trace(gpa: std.mem.Allocator, body: []const u8, first: usize, rest: usize) ![]u8 {
    var frame_buffer: [64 * 1024]u8 = undefined;
    var scratch: [16 * 1024]u8 = undefined;
    var calls: [16]chat.Call = undefined;
    var log: [16 * 1024]u8 = undefined;
    var framer: core.sse.Framer = .init(&frame_buffer);
    var reducer: chat.Reducer = .init(
        .{ .scratch = &scratch, .calls = &calls, .log = &log },
        .auto,
    );
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    var number: usize = 0;
    // The call being emitted: its `tool_start` header and its joined argument fragments.
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(gpa);
    var arguments: std.ArrayList(u8) = .empty;
    defer arguments.deinit(gpa);
    var at: usize = 0;
    var size = first;
    feed: while (at < body.len) {
        const end = @min(body.len, at + size);
        try framer.push(body[at..end]);
        at = end;
        size = rest;
        while (try framer.next()) |event| {
            number += 1;
            const outputs = reducer.accept(event.data) catch |err| {
                try w.print("error {s} at {d}\n", .{ @errorName(err), number });
                return out.toOwnedSlice();
            };
            for (outputs) |output| switch (output) {
                .thinking => |t| try line(w, number, "thinking", t.text),
                .text => |t| try line(w, number, "text", t.text),
                .tool_start => |t| {
                    try testing.expectEqual(@as(usize, 0), header.items.len);
                    try header.print(
                        gpa,
                        "call {d} id {f} name {f}",
                        .{ t.index, std.json.fmt(t.id, .{}), std.json.fmt(t.name, .{}) },
                    );
                },
                .tool_input => |t| {
                    try testing.expect(header.items.len != 0);
                    try arguments.appendSlice(gpa, t.partial_json);
                },
                .block_stop => {
                    try w.print(
                        "{s} arguments {f}\n",
                        .{ header.items, std.json.fmt(arguments.items, .{}) },
                    );
                    header.clearRetainingCapacity();
                    arguments.clearRetainingCapacity();
                },
                .failed => |f| {
                    try testing.expectEqual(
                        chat.Output{
                            .failed = .{
                                .kind = .provider_error,
                                .raw = f.raw,
                                .message = f.message,
                            },
                        },
                        output,
                    );
                    try w.print("error ProviderError at {d}\n", .{number});
                    return out.toOwnedSlice();
                },
                .finished => |f| {
                    if (f.reason == .content_filter) {
                        const name = if (std.mem.eql(
                            u8,
                            f.raw,
                            "refusal",
                        )) "Refused" else "ContentFiltered";
                        try w.print("error {s} at {d}\n", .{ name, number });
                    } else {
                        try w.print("finish {s}\n", .{f.raw});
                        try w.print(
                            "usage input={d} output={d} cache_read={d}\n",
                            .{
                                f.usage.input_tokens,
                                f.usage.output_tokens,
                                f.usage.cache_read_tokens,
                            },
                        );
                    }
                    try testing.expectEqual(@as(u64, 0), f.usage.cache_write_tokens);
                    break :feed;
                },
                .none, .signature, .redacted_thinking, .compaction => unreachable,
            };
        }
    }
    if (reducer.phase != .done) reducer.end() catch |err| try w.print(
        "error {s} at end\n",
        .{@errorName(err)},
    );
    return out.toOwnedSlice();
}

fn line(w: *std.Io.Writer, number: usize, kind: []const u8, text: []const u8) !void {
    try w.print("{d} {s} ", .{ number, kind });
    try std.json.Stringify.value(text, .{}, w);
    try w.writeByte('\n');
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
    var dir = try std.Io.Dir.cwd().openDir(testing.io, options.corpus, .{ .iterate = true });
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
    const goldens_dir = try std.fs.path.join(gpa, &.{ options.goldens, "reducer" });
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
        const body = try readFile(gpa, options.corpus, name);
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

const weather_schema = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\",\"des" ++
    "cription\":\"A city name\"}},\"required\":[\"city\"],\"additionalProperties\":false}";
const read_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"requ" ++
    "ired\":[\"path\"]}";
const shell_schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"e" ++
    "nv\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}}},\"required\":[\"" ++
    "command\"]}";
const weather: chat.Tool = .{
    .name = "weather",
    .description = "Current weather for a city.",
    .parameters = weather_schema,
};
const read: chat.Tool = .{
    .name = "read_file",
    .description = "Read a file \"as is\".",
    .parameters = read_schema,
};
const shell: chat.Tool = .{
    .name = "shell",
    .description = "Run a command.\nReturns stdout.",
    .parameters = shell_schema,
};
const weather_call: chat.ToolCall = .{
    .id = "call_weather_1",
    .name = "weather",
    .arguments = "{\"city\":\"Lisbon\"}",
};
const read_call: chat.ToolCall = .{
    .id = "call_read_1",
    .name = "read_file",
    .arguments = "{\"path\":\"notes/a \\\"b\\\".txt\"}",
};
const shell_call: chat.ToolCall = .{
    .id = "call_shell_2",
    .name = "shell",
    .arguments = "{\"command\":\"ls -la\"}",
};

const Message = union(enum) {
    text: struct { chat.Role, []const u8 },
    assistant: struct { ?[]const u8, []const chat.ToolCall },
    result: struct { []const u8, []const u8 },
};

/// The conversations behind the bodies in `tests/oracle/fx/openai-chat/writer`, as the writer's
/// inputs. A conversation whose body sends a tool choice has a non-null `tool_choice` here.
const conversations =
    [_]struct { name: []const u8, request: chat.Request, history: []const Message }{
        .{ .name = "text", .request = .{
            .model = "gpt-4.1-mini",
            .system = "You are terse.",
            .messages = &.{},
        }, .history = &.{
            .{ .text = .{ .user, "hi" } },
        } },
        .{ .name = "history-escapes", .request = .{
            .model = "opaque/model:8b",
            .messages = &.{},
            .max_tokens = 512,
        }, .history = &.{
            .{ .text = .{ .user, "first" } },
            .{ .text = .{ .assistant, "reply with \"quotes\"\nand a newline \u{e9} \x01 \\ end" } },
            .{ .text = .{ .user, "second\ttab" } },
        } },
        .{ .name = "tool-round", .request = .{
            .model = "gpt-4.1-mini",
            .system = "Use tools.",
            .messages = &.{},
            .tools = &.{weather},
            .tool_choice = .auto,
            .parallel_tool_calls = true,
            .max_tokens = 1024,
        }, .history = &.{
            .{ .text = .{ .user, "Weather in Lisbon?" } },
            .{ .assistant = .{ null, &.{weather_call} } },
            .{ .result = .{ weather_call.id, "18C and sunny" } },
            .{ .text = .{ .assistant, "It is 18C and sunny." } },
            .{ .text = .{ .user, "Thanks" } },
        } },
        .{ .name = "parallel-calls", .request = .{
            .model = "gpt-4.1-mini",
            .system = "Be careful.",
            .messages = &.{},
            .tools = &.{ read, shell },
            .max_tokens = 2048,
            .limit_field = .max_completion_tokens,
        }, .history = &.{
            .{ .text = .{ .user, "Read the note and list files." } },
            .{ .assistant = .{ "Checking both.", &.{ read_call, shell_call } } },
            .{ .result = .{ read_call.id, "line one\nline \"two\"" } },
            .{ .result = .{ shell_call.id, "a.txt\nb.txt" } },
            .{ .text = .{ .user, "go on" } },
        } },
        .{ .name = "tool-choice-required", .request = .{
            .model = "gpt-4.1-mini",
            .messages = &.{},
            .tools = &.{ read, shell },
            .tool_choice = .required,
            .parallel_tool_calls = false,
        }, .history = &.{
            .{ .text = .{ .user, "List files." } },
        } },
    };

test "every request body equals the oracle body for the same conversation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const writer_dir = try std.fs.path.join(gpa, &.{ options.goldens, "writer" });
    for (conversations) |conversation| {
        var segments: std.ArrayList([]const u8) = .empty;
        for (conversation.history) |message| {
            const buffer = try gpa.alloc(u8, 1024);
            var out: json.Out = .init(buffer);
            switch (message) {
                .text => |m| try chat.writeTextMessage(&out, m[0], m[1]),
                .assistant => |m| try chat.writeAssistantMessage(&out, m[0], m[1]),
                .result => |m| try chat.writeToolResult(&out, m[0], m[1]),
            }
            try segments.append(gpa, out.written());
        }
        var request = conversation.request;
        request.messages = segments.items;
        var buffer: [4096]u8 = undefined;
        var out: json.Out = .init(&buffer);
        try chat.writeRequest(&out, request);
        const expected = try readFile(
            gpa,
            writer_dir,
            try std.mem.concat(gpa, u8, &.{ conversation.name, ".json" }),
        );
        try testing.expectEqualStrings(expected, out.written());
    }
}
