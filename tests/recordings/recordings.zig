//! Runs a session of the Zig SDK on every reply recorded from a real provider, in
//! `tests/fixtures/providers`, through `zeptos-mock`. Usage: recordings ZEPTOS_MOCK FIXTURES_DIR.
//!
//! Each file holds the exchanges of one recorded client with one provider. The runner splits it
//! into conversations, sends the recorded prompts on the generic harness, and answers each tool
//! call with the recorded result. The mock checks each request against the provider contract.
//!
//! Two sources outside zeptos say what is right:
//! - `std.json` reads the recorded bytes again, and the session's text and tool calls must equal
//!   what it reads.
//! - The recorded client sent each reply back in its next request, which the provider took. The
//!   reasoning, details, and signatures zeptos sends back must equal the ones it sent (`Sent`).
//!
//! The prompts and the harness differ from the recorded client's, so whole requests do not.
const std = @import("std");
const zeptos = @import("zeptos");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Exchange = struct {
    request: struct { method: []const u8, path: []const u8, body: Body },
    response: struct { status: u16, headers: Value, body: []const u8 },
};

const Body = struct {
    model: []const u8,
    messages: []const Value,
    tools: []const struct {
        type: []const u8 = "function",
        function: struct { name: []const u8, description: []const u8 = "", parameters: Value = .null },
    } = &.{},
};

const ignore: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: recordings ZEPTOS_MOCK FIXTURES_DIR\n", .{});
        std.process.exit(2);
    }
    var replies: u32 = 0;
    var failed: u32 = 0;
    var hosts = try std.Io.Dir.cwd().openDir(io, args[2], .{ .iterate = true });
    defer hosts.close(io);
    var walker = try hosts.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".json")) continue;
        var scratch: std.heap.ArenaAllocator = .init(init.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const text = try hosts.readFileAlloc(io, entry.path, a, .limited(16 << 20));
        const exchanges = try std.json.parseFromSliceLeaky([]const Exchange, a, text, ignore);
        var start: u32 = 0;
        while (start < exchanges.len) {
            var end = start + 1;
            while (end < exchanges.len and continues(
                exchanges[end - 1].request.body.messages,
                exchanges[end].request.body.messages,
            )) end += 1;
            replies += end - start;
            converse(init.gpa, io, a, args[1], exchanges[start..end]) catch |err| {
                std.debug.print("FAIL {s}, exchange {d}: {t}\n", .{ entry.path, start, err });
                failed += 1;
            };
            start = end;
        }
    }
    std.debug.print("{d} recorded replies, {d} failed conversations\n", .{ replies, failed });
    if (replies == 0 or failed != 0) std.process.exit(1);
}

/// Whether `later` is the conversation of `earlier` with more messages.
fn continues(earlier: []const Value, later: []const Value) bool {
    if (later.len <= earlier.len) return false;
    for (earlier, later[0..earlier.len]) |a, b| {
        if (!std.mem.eql(u8, string(a.object.get("role")), string(b.object.get("role")))) return false;
    }
    return true;
}

/// One reply as `std.json` reads its recorded bytes.
const Reply = struct {
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,

    const Call = struct {
        key: []const u8,
        id: []const u8 = "",
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
    };

    fn read(arena: Allocator, body: []const u8) !Reply {
        var reply: Reply = .{};
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const data = std.mem.trim(u8, std.mem.cutPrefix(u8, line, "data:") orelse continue, " \r");
            if (std.mem.eql(u8, data, "[DONE]")) break;
            const chunk = try std.json.parseFromSliceLeaky(Value, arena, data, .{});
            const choices = (chunk.object.get("choices") orelse continue).array.items;
            if (choices.len == 0) continue;
            const delta = (choices[0].object.get("delta") orelse continue).object;
            if (delta.get("content")) |content| try reply.text.appendSlice(arena, try textOf(arena, content));
            const calls = delta.get("tool_calls") orelse continue;
            if (calls != .array) continue;
            for (calls.array.items) |c| try reply.addCall(arena, c.object);
        }
        return reply;
    }

    /// A fragment belongs to the call of its `index`, or without one to the call of its `id`.
    fn addCall(self: *Reply, arena: Allocator, fragment: std.json.ObjectMap) !void {
        const id = string(fragment.get("id"));
        const key = if (fragment.get("index")) |i| try arena.print("{d}", .{i.integer}) else id;
        const call = for (self.calls.items) |*c| {
            if (std.mem.eql(u8, c.key, key)) break c;
        } else new: {
            try self.calls.append(arena, .{ .key = key });
            break :new &self.calls.items[self.calls.items.len - 1];
        };
        if (id.len > 0) call.id = id;
        const function = (fragment.get("function") orelse return).object;
        try call.name.appendSlice(arena, string(function.get("name")));
        try call.arguments.appendSlice(arena, string(function.get("arguments")));
    }
};

fn string(value: ?Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

/// The text of a message's `content`: a string, or the text parts of an array.
fn textOf(arena: Allocator, content: Value) ![]const u8 {
    if (content != .array) return string(content);
    var out: std.ArrayList(u8) = .empty;
    for (content.array.items) |part| try out.appendSlice(arena, string(part.object.get("text")));
    return out.items;
}

/// What a client sent back with one assistant message beside its text and calls.
const Sent = struct {
    /// The text of `reasoning`, `reasoning_content`, or a content array's thinking parts.
    reasoning: []const u8,
    /// `reasoning_details` as canonical JSON, or empty.
    details: []const u8,
    /// Each `extra_content` and `thought_signature`, of the message and then of its calls.
    extras: []const u8,

    fn read(arena: Allocator, message: Value) !Sent {
        const m = message.object;
        var reasoning: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "reasoning", "reasoning_content" }) |name| {
            if (reasoning.items.len == 0) try reasoning.appendSlice(arena, string(m.get(name)));
        }
        if (m.get("content")) |content| if (content == .array) for (content.array.items) |part| {
            const thinking = part.object.get("thinking") orelse continue;
            try reasoning.appendSlice(arena, try textOf(arena, thinking));
        };
        var extras: std.ArrayList(u8) = .empty;
        try addExtras(arena, &extras, m);
        if (m.get("tool_calls")) |calls| if (calls == .array) for (calls.array.items) |call| {
            try addExtras(arena, &extras, call.object);
        };
        return .{
            .reasoning = reasoning.items,
            .details = try detailsOf(arena, m.get("reasoning_details")),
            .extras = extras.items,
        };
    }

    fn addExtras(arena: Allocator, out: *std.ArrayList(u8), object: std.json.ObjectMap) !void {
        for ([_][]const u8{ "extra_content", "thought_signature" }) |name| {
            const value = object.get(name) orelse continue;
            try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, value, .{}));
        }
        try out.append(arena, '\n');
    }

    /// The details with their fields in one order. An `index` is left out, since a client may
    /// number them again.
    fn detailsOf(arena: Allocator, value: ?Value) ![]const u8 {
        const list = value orelse return "";
        if (list != .array) return "";
        var out: std.ArrayList(u8) = .empty;
        for (list.array.items) |detail| {
            for ([_][]const u8{ "type", "id", "format", "text", "summary", "data", "signature" }) |name| {
                const field = string(detail.object.get(name));
                if (field.len > 0) try out.print(arena, "{s}={s}\n", .{ name, field });
            }
        }
        return out.items;
    }
};

/// The recorded tool results, answered in the order the calls come.
const Results = struct {
    texts: []const []const u8,
    next: u32 = 0,

    fn call(
        ctx: ?*anyopaque,
        _: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Results = @ptrCast(@alignCast(ctx.?));
        defer self.next += 1;
        return .{ .text = if (self.next < self.texts.len) self.texts[self.next] else "ok" };
    }
};

fn converse(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    mock_path: []const u8,
    exchanges: []const Exchange,
) !void {
    const dir = "/tmp/zeptos-recordings";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir ++ "/record");
    defer cwd.deleteTree(io, dir) catch {};

    // The recorded client may have stopped at a tool call. The session goes on, so one more
    // reply ends its turn.
    var served: std.ArrayList(Value) = .empty;
    for (exchanges) |e| try served.append(arena, try exchange(arena, e.request.path, e.response.body));
    try served.append(arena, try exchange(arena, exchanges[0].request.path, closing));
    const fixture = dir ++ "/fixture.json";
    try cwd.writeFile(io, .{
        .sub_path = fixture,
        .data = try std.json.Stringify.valueAlloc(arena, served.items, .{}),
    });

    const first = exchanges[0].request.body;
    const last = exchanges[exchanges.len - 1].request.body;
    var results: std.ArrayList([]const u8) = .empty;
    var prompts: std.ArrayList([]const u8) = .empty;
    for (last.messages, 0..) |m, i| {
        const role = string(m.object.get("role"));
        const content = try textOf(arena, m.object.get("content") orelse .null);
        // What came before the first recorded exchange is history another client made.
        if (i + 1 < first.messages.len) continue;
        if (std.mem.eql(u8, role, "tool")) try results.append(arena, content);
        if (std.mem.eql(u8, role, "user")) try prompts.append(arena, content);
    }
    if (prompts.items.len == 0) try prompts.append(arena, "Go on.");
    const tools = try arena.alloc(zeptos.plugin.Tool, first.tools.len);
    for (tools, first.tools) |*tool, t| tool.* = .{
        .name = t.function.name,
        .description = t.function.description,
        .input_schema = if (t.function.parameters == .object)
            try std.json.Stringify.valueAlloc(arena, t.function.parameters, .{})
        else
            "{\"type\":\"object\"}",
    };
    var answers: Results = .{ .texts = results.items };

    var child = try std.process.spawn(io, .{
        .argv = &.{ mock_path, "replay", fixture, "--record", dir ++ "/record" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
    const prefix = std.mem.cutSuffix(u8, exchanges[0].request.path, "/chat/completions").?;

    var client: zeptos.Client = try .init(gpa, io, .{
        .providers = &.{zeptos.providers.openaiCompatible(.{
            .base_url = try arena.print("http://127.0.0.1:{s}{s}", .{ port, prefix }),
        })},
        .plugins = &.{.{
            .id = "tools",
            .tools = tools,
            .run = .{ .ctx = &answers, .call = Results.call },
        }},
        .defaults = &.{},
    });
    defer client.deinit();
    const session = try client.session(.{ .harness = .generic, .model = first.model });
    defer session.deinit();

    var expected: std.ArrayList(Reply) = .empty;
    for (exchanges) |e| try expected.append(arena, try .read(arena, e.response.body));
    var seen: Reply = .{};
    for (prompts.items) |prompt| {
        _ = try session.send(.{ .prompt = prompt });
        while (try session.next()) |event| switch (event.payload) {
            .assistant_message => |m| try seen.text.appendSlice(arena, m.text),
            .tool_call => |c| {
                try seen.calls.append(arena, .{ .key = "", .id = try arena.dupe(u8, c.call_id) });
                const call = &seen.calls.items[seen.calls.items.len - 1];
                try call.name.appendSlice(arena, c.tool);
                try call.arguments.appendSlice(
                    arena,
                    try std.json.Stringify.valueAlloc(arena, c.arguments, .{}),
                );
            },
            .run_failed => |f| {
                std.debug.print("{s}\n", .{f.message});
                return error.RunFailed;
            },
            else => {},
        };
    }
    try compareReplies(arena, expected.items, seen);
    try compareSent(io, arena, dir ++ "/record", exchanges);
}

const closing = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn exchange(arena: Allocator, path: []const u8, body: []const u8) !Value {
    const text = try std.json.Stringify.valueAlloc(arena, .{
        .request = .{ .method = "POST", .path = path, .body = null },
        .response = .{
            .status = 200,
            .headers = .{ .@"content-type" = "text/event-stream" },
            .body = body,
        },
    }, .{});
    return std.json.parseFromSliceLeaky(Value, arena, text, .{});
}

fn compareReplies(arena: Allocator, expected: []const Reply, seen: Reply) !void {
    var text: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    for (expected) |reply| {
        try text.appendSlice(arena, reply.text.items);
        for (reply.calls.items) |call| {
            if (n == seen.calls.items.len) return error.MissingToolCall;
            const got = seen.calls.items[n];
            n += 1;
            try same("call id", call.id, got.id);
            try same("tool", call.name.items, got.name.items);
            const input = if (call.arguments.items.len == 0) "{}" else call.arguments.items;
            const parsed = try std.json.parseFromSliceLeaky(Value, arena, input, .{});
            try same(
                "arguments",
                try std.json.Stringify.valueAlloc(arena, parsed, .{}),
                got.arguments.items,
            );
        }
    }
    try same("text", text.items, seen.text.items);
    if (n != seen.calls.items.len) return error.ExtraToolCall;
}

/// Compares what zeptos sent back of each reply with what the recorded client sent back.
fn compareSent(io: std.Io, arena: Allocator, record: []const u8, exchanges: []const Exchange) !void {
    for (1..exchanges.len) |i| {
        const path = try arena.print("{s}/req-{d}.json", .{ record, i });
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
        const entry = try std.json.parseFromSliceLeaky(struct { body: []const u8 }, arena, text, ignore);
        const body = try std.json.parseFromSliceLeaky(Body, arena, entry.body, ignore);
        const theirs = try assistants(arena, exchanges[i].request.body.messages[exchanges[0].request.body.messages.len..]);
        const ours = try assistants(arena, body.messages);
        if (ours.len != theirs.len) return error.MissingAssistantMessage;
        for (theirs, ours) |their, our| {
            const want: Sent = try .read(arena, their);
            const got: Sent = try .read(arena, our);
            try same("extras", want.extras, got.extras);
            // The details hold the reasoning text, so zeptos sends it once.
            if (want.details.len > 0) {
                try same("reasoning_details", want.details, got.details);
            } else try same("reasoning", want.reasoning, got.reasoning);
        }
    }
}

fn assistants(arena: Allocator, messages: []const Value) ![]const Value {
    var out: std.ArrayList(Value) = .empty;
    for (messages) |m| {
        if (std.mem.eql(u8, string(m.object.get("role")), "assistant")) try out.append(arena, m);
    }
    return out.items;
}

fn same(what: []const u8, want: []const u8, got: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    std.debug.print("{s} differs\n--- recorded\n{s}\n--- zeptos\n{s}\n", .{ what, want, got });
    return error.Differs;
}
