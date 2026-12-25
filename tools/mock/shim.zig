//! zeptos-sim's request shim: the rewrites a local model server needs before it accepts what a client
//! sends to Anthropic and OpenAI.
//!
//! Each rewrite answers a refusal recorded on Ollama 0.40.16:
//!
//! 1. Every provider path goes to the server's `/v1` endpoint with the same suffix, so the
//!    ChatGPT lane's `/backend-api/codex/responses` and a bare `/messages` reach
//!    `/v1/responses` and `/v1/messages`. The query stays, as Ollama accepts `?beta=true`.
//! 2. A Responses request for a known Codex model carries its tools in an `additional_tools`
//!    input item, nested in `namespace` tools, and its effort in a `configuration_update` item.
//!    Ollama answers 400 `unknown input item type` to both. The shim moves the tools to the
//!    top-level `tools`, unwrapping each namespace, and drops both items. zeptos's recorded body in
//!    the `codex-known-ping` golden's `req-0.json` holds both.
//! 3. With a model override, the body's `model` becomes the override, so one local model serves
//!    every model id the client asks for.
//!
//! A body that needs none of these is returned as received, byte for byte. A body that is not a
//! JSON object is returned as received too, and the server's own error reaches the client.
//!
//! The module is pure: no `std.Io`, and every allocation goes through the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The provider path suffixes the shim forwards, longest match first.
const suffixes = [_][]const u8{ "/chat/completions", "/messages", "/responses" };

/// Returns the upstream URL for a provider `path`: `base` without a trailing slash, then `/v1`,
/// the matched suffix, and the path's query. Null when `path` names no provider endpoint. The
/// result lives in `arena`.
pub fn target(arena: Allocator, base: []const u8, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const query_at = std.mem.findScalar(u8, path, '?') orelse path.len;
    const bare = path[0..query_at];
    const suffix = for (suffixes) |s| {
        if (std.mem.endsWith(u8, bare, s)) break s;
    } else return null;
    const trimmed = std.mem.trimEnd(u8, base, "/");
    return try std.mem.concat(arena, u8, &.{ trimmed, "/v1", suffix, path[query_at..] });
}

/// Returns `body` with the rewrites above applied. `path` decides whether the Responses rewrite
/// applies. The result is `body` itself when nothing changes, else it lives in `arena`.
pub fn rewrite(
    arena: Allocator,
    path: []const u8,
    body: []const u8,
    model: ?[]const u8,
) error{OutOfMemory}![]const u8 {
    var root = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return body,
    };
    if (root != .object) return body;
    var changed = false;

    if (model) |m| {
        try root.object.put(arena, "model", .{ .string = m });
        changed = true;
    }

    const bare = path[0 .. std.mem.findScalar(u8, path, '?') orelse path.len];
    if (std.mem.endsWith(
        u8,
        bare,
        "/responses",
    )) if (root.object.getPtr("input")) |input| if (input.* == .array) {
        var tools: std.json.Array = if (root.object.get(
            "tools",
        )) |t| if (t == .array) t.array else .init(arena) else .init(arena);
        var kept: std.json.Array = .init(arena);
        var moved = false;
        for (input.array.items) |item| {
            const kind = if (item == .object) if (item.object.get(
                "type",
            )) |t| if (t == .string) t.string else "" else "" else "";
            if (std.mem.eql(u8, kind, "additional_tools")) {
                if (item.object.get(
                    "tools",
                )) |list| if (list == .array) for (list.array.items) |tool| {
                    try appendUnwrapped(&tools, tool);
                };
                moved = true;
            } else if (std.mem.eql(u8, kind, "configuration_update")) {
                moved = true;
            } else try kept.append(item);
        }
        if (moved) {
            input.* = .{ .array = kept };
            try root.object.put(arena, "tools", .{ .array = tools });
            changed = true;
        }
    };

    if (!changed) return body;
    return std.json.Stringify.valueAlloc(arena, root, .{});
}

/// Appends `tool` to `tools`, or the tools of a `namespace` tool in its place.
fn appendUnwrapped(tools: *std.json.Array, tool: Value) error{OutOfMemory}!void {
    if (tool == .object) if (tool.object.get(
        "type",
    )) |t| if (t == .string and std.mem.eql(u8, t.string, "namespace")) {
        if (tool.object.get(
            "tools",
        )) |inner| if (inner == .array) for (inner.array.items) |each| try tools.append(each);
        return;
    };
    try tools.append(tool);
}

const testing = std.testing;

test "a provider path maps to the server's /v1 endpoint with its query, and nothing else maps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "http://127.0.0.1:11434/";
    try testing.expectEqualStrings(
        "http://127.0.0.1:11434/v1/messages?beta=true",
        (try target(arena, base, "/v1/messages?beta=true")).?,
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:11434/v1/messages",
        (try target(arena, base, "/messages")).?,
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:11434/v1/responses",
        (try target(arena, base, "/backend-api/codex/responses")).?,
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:11434/v1/chat/completions",
        (try target(arena, base, "/v1/chat/completions")).?,
    );
    // A query that names an endpoint does not make the path one.
    try testing.expectEqual(null, try target(arena, base, "/v1/models?x=/messages"));
    try testing.expectEqual(null, try target(arena, base, "/v1/messages/count_tokens"));
}

test "a known Codex model's request gets its tools at the top level and loses the items Ollama refuses" {
    // The recorded body for gpt-6.1-sol. Its `additional_tools` item holds a `functions`
    // namespace of two tools, listed here by reading the golden with jq, and the input holds
    // four messages besides the two items.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const golden = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "tests/golden/codex-known-ping/req-0.json",
        arena,
        .limited(1 << 20),
    );
    const record = try std.json.parseFromSliceLeaky(Value, arena, golden, .{});
    const body = try std.json.Stringify.valueAlloc(arena, record.object.get("body").?, .{});

    const out = try rewrite(arena, "/backend-api/codex/responses", body, "qwen3:1.7b");
    const got = try std.json.parseFromSliceLeaky(Value, arena, out, .{});
    try testing.expectEqualStrings("qwen3:1.7b", got.object.get("model").?.string);

    var names: std.ArrayList(u8) = .empty;
    for (got.object.get("tools").?.array.items) |tool| {
        const name = if (tool.object.get("name")) |n| n.string else tool.object.get(
            "type",
        ).?.string;
        try names.print(arena, "{s} ", .{name});
    }
    try testing.expectEqualStrings("exec_command apply_patch ", names.items);

    var kinds: std.ArrayList(u8) = .empty;
    for (got.object.get("input").?.array.items) |item| try kinds.print(
        arena,
        "{s} ",
        .{item.object.get("type").?.string},
    );
    try testing.expectEqualStrings("message message message message ", kinds.items);
}

test "a body that needs no rewrite comes back byte for byte" {
    // An unknown Codex model's body has top-level tools and no refused items, and a Messages
    // body is never touched without an override. Re-serializing either would reorder nothing
    // here, so the check is identity of the slice, not equal bytes.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const responses = "{\"model\":\"custom-gpt\",\"input\":[{\"type\":\"message\",\"role\":\"use" ++
        "r\",\"content\":\"hi\"}],\"tools\":[]}";
    try testing.expectEqual(
        responses.ptr,
        (try rewrite(arena, "/v1/responses", responses, null)).ptr,
    );
    const messages = "{\"model\":\"claude-opus-5-5\",\"messages\":[{\"role\":\"user\",\"content" ++
        "\":[{\"type\":\"additional_tools\"}]}]}";
    try testing.expectEqual(messages.ptr, (try rewrite(arena, "/v1/messages", messages, null)).ptr);
    try testing.expectEqual(
        "not json".ptr,
        (try rewrite(arena, "/v1/responses", "not json", "m")).ptr,
    );
}

test "the Responses rewrite keeps tools already at the top level and adds the moved ones after them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"tools":[{"type":"function","name":"a"}],"input":[{"type":"configuration_update"},
        \\{"type":"additional_tools","tools":[{"type":"function","name":"b"},{"type":"namespace","tools":[{"type":"custom","name":"c"}]}]},
        \\{"type":"message","role":"user","content":"x"}]}
    ;
    const got = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        try rewrite(arena, "/responses", body, null),
        .{},
    );
    const tools = got.object.get("tools").?.array.items;
    try testing.expectEqual(3, tools.len);
    try testing.expectEqualStrings("a", tools[0].object.get("name").?.string);
    try testing.expectEqualStrings("b", tools[1].object.get("name").?.string);
    try testing.expectEqualStrings("c", tools[2].object.get("name").?.string);
    try testing.expectEqual(1, got.object.get("input").?.array.items.len);
}
