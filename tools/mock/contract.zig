//! Provider contract rules for zeptos-mock: the rules each provider API documents and rejects with a
//! 400, checked on every request the mock receives, so that a request a live provider would refuse
//! fails a test even though the mock answers it.
//!
//! The checks are `check`, `json`, `messages`, `completions`, `responses`, and `interactions`, each
//! with a fixed rule text so that failures compare across hosts. Notes on the rules:
//!
//! 1. A Messages request is any POST whose path ends in `/messages`, not only `/v1/messages`,
//!    because a client with a bare base URL sends `/messages`. Without this the rules would skip
//!    every request such a client makes.
//! 2. A body that is empty or not JSON breaks the rule `body is not JSON`, so a
//!    parse failure names a rule.
//! 3. WebSocket requests are not checked, since zeptos-mock serves no sockets.
//! 4. Values of the wrong type, such as a float where a string goes, are compared as JavaScript
//!    would coerce them, approximately. A request a provider SDK builds never reaches these.
//!
//! The module is pure: no `std.Io`, no clock, and every allocation goes through the caller's
//! allocator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Header = std.http.Header;

pub const Error = error{OutOfMemory};

/// Returns the rules the request breaks, empty when it breaks none. The caller owns the slice and
/// every string in it and frees them with `free`.
pub fn check(
    gpa: Allocator,
    method: []const u8,
    path: []const u8,
    headers: []const Header,
    body: []const u8,
) Error![]const []const u8 {
    const bare = path[0 .. std.mem.findScalar(u8, path, '?') orelse path.len];
    if (!std.mem.eql(u8, method, "POST")) return &.{};
    // Difference 1: `/messages`, which covers `/v1/messages`.
    const api: Api = if (std.mem.endsWith(u8, bare, "/messages"))
        .messages
    else if (std.mem.endsWith(u8, bare, "/chat/completions"))
        .completions
    else if (std.mem.endsWith(u8, bare, "/responses"))
        .responses
    else if (std.mem.endsWith(u8, bare, "/interactions"))
        .interactions
    else if (std.mem.endsWith(u8, bare, "/live/sessions"))
        .live
    else if (std.mem.endsWith(u8, bare, "/auth_tokens"))
        .auth_tokens
    else
        return &.{};

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var c: Checker = .{ .gpa = gpa, .arena = arena_state.allocator(), .headers = headers };
    errdefer for (c.errors.items) |rule| gpa.free(rule);
    defer c.errors.deinit(gpa);

    try c.json();
    // Difference 2: a body that does not parse breaks one rule and skips the API's rules.
    const parsed: ?Value = std.json.parseFromSliceLeaky(Value, c.arena, body, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (parsed == null or parsed.? == .null) {
        try c.push("body is not JSON", .{});
    } else switch (api) {
        .messages => try c.messages(parsed.?),
        .completions => try c.completions(parsed.?),
        .responses => try c.responses(parsed.?),
        .interactions => try c.interactions(parsed.?),
        .live => try c.live(parsed.?),
        .auth_tokens => try c.authTokens(parsed.?),
    }
    return c.errors.toOwnedSlice(gpa);
}

/// Frees what `check` returned.
pub fn free(gpa: Allocator, rules: []const []const u8) void {
    for (rules) |rule| gpa.free(rule);
    gpa.free(rules);
}

const Api = enum { messages, completions, responses, interactions, live, auth_tokens };

const Checker = struct {
    gpa: Allocator,
    /// Holds the parsed body and scratch sets. Freed when `check` returns.
    arena: Allocator,
    headers: []const Header,
    /// Rule texts, each owned by `gpa`.
    errors: std.ArrayList([]const u8) = .empty,
    breakpoints: u32 = 0,

    fn push(c: *Checker, comptime format: []const u8, args: anytype) Error!void {
        try c.errors.ensureUnusedCapacity(c.gpa, 1);
        c.errors.appendAssumeCapacity(try c.gpa.print(format, args));
    }

    /// A header as Node presents it: names match case-insensitively, a repeated `content-type`
    /// keeps its first value, and other repeated headers join with ", ".
    fn header(c: *Checker, name: []const u8) Error!?[]const u8 {
        var found: ?[]const u8 = null;
        for (c.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            if (found) |first| {
                if (std.mem.eql(u8, name, "content-type")) continue;
                found = try c.arena.print("{s}, {s}", .{ first, h.value });
            } else found = h.value;
        }
        return found;
    }

    /// A JSON request body needs its content type.
    fn json(c: *Checker) Error!void {
        const value = try c.header("content-type");
        if (value) |t| if (std.mem.startsWith(u8, t, "application/json")) return;
        const shown = if (value) |t| try stringify(c.arena, .{ .string = t }) else "undefined";
        try c.push("content-type is {s}, not application/json", .{shown});
    }

    /// The Anthropic Messages API.
    fn messages(c: *Checker, body: Value) Error!void {
        const version = try c.header("anthropic-version");
        if (version == null or !std.mem.eql(u8, version.?, "2023-06-01"))
            try c.push("anthropic-version must be 2023-06-01", .{});
        if (!nonEmptyString(get(body, "model"))) try c.push("model must be a string", .{});
        const max_tokens = get(body, "max_tokens");
        if (!isInteger(max_tokens) or number(max_tokens.?).? < 1)
            try c.push("max_tokens must be a positive integer", .{});

        const betas = (try c.header("anthropic-beta")) orelse "";
        const thinking = get(body, "thinking");
        // A beta parameter without its beta header is an unknown parameter.
        const Beta = struct { present: bool, name: []const u8, beta: []const u8 };
        const table = [_]Beta{
            .{
                .present = get(body, "compaction") != null,
                .name = "compaction",
                .beta = "compact-2026-09-04",
            },
            .{
                .present = get(body, "context_management") != null,
                .name = "context_management",
                .beta = "context-management-2025-06-27",
            },
            .{
                .present = get(body, "speed") != null,
                .name = "speed",
                .beta = "fast-mode-2026-02-01",
            },
            .{
                .present = if (thinking) |t| get(t, "block_binding") != null else false,
                .name = "thinking.block_binding",
                .beta = "thinking-binding-controls-2026-08-01",
            },
        };
        for (table) |row| if (row.present and !hasBeta(betas, row.beta))
            try c.push("{s} needs the {s} beta", .{ row.name, row.beta });

        if (thinking) |t| if (isString(get(t, "type"), "enabled")) {
            const budget = get(t, "budget_tokens");
            const left: f64 = if (budget == null or budget.? == .null) 0 else toNumber(budget);
            if (!(left < toNumber(max_tokens)))
                try c.push("thinking.budget_tokens must be less than max_tokens", .{});
        };

        c.breakpoints = if (truthy(get(body, "cache_control"))) 1 else 0;
        if (get(body, "system")) |system| _ = try c.blocks("system", system);

        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (array(get(body, "tools")) orelse &.{}) |tool| {
            if (truthy(get(tool, "cache_control"))) c.breakpoints += 1;
            const name = try jsString(c.arena, get(tool, "name"));
            if (names.contains(name)) try c.push("tool \"{s}\" is declared twice", .{name});
            try names.put(c.arena, name, {});

            if (get(tool, "type")) |kind| if (!isString(kind, "custom")) continue;
            if (!validToolName(name)) try c.push("tool name \"{s}\" is invalid", .{name});
            const schema = get(tool, "input_schema");
            if (schema == null or !isString(get(schema.?, "type"), "object"))
                try c.push("tool \"{s}\" needs an input_schema of type object", .{name});
        }

        const list = array(get(body, "messages"));
        if (list == null or list.?.len == 0) try c.push("messages must not be empty", .{});

        var used: std.StringHashMapUnmanaged(void) = .empty;
        var calls: std.ArrayList([]const u8) = .empty;
        for (list orelse &.{}, 0..) |message, index| {
            const where = try c.arena.print("messages[{d}]", .{index});
            const role = get(message, "role");

            // The mid-conversation-output-config beta changes settings with an empty system
            // message.
            if (isString(role, "system") and get(message, "output_config") != null) {
                if (!hasBeta(betas, "mid-conversation-output-config-2026-07-01"))
                    try c.push("{s} changes output_config without its beta", .{where});
                continue;
            }

            // The claude harness sends its environment as a `role: "system"` message of text blocks
            // after the first prompt (the `claude-direct-ping` golden). Contract.ts at f260ab29
            // predates it. It takes no part in tool call pairing.
            if (isString(role, "system")) {
                const content = try c.blocks(where, get(message, "content") orelse .null);
                for (content) |block| if (!isString(get(block, "type"), "text"))
                    try c.push("{s} is a system message with a non-text block", .{where});
                // The API's placement rule: it follows a user turn, and a reply or nothing follows
                // it. Several in a row count as one.
                // https://platform.claude.com/docs/en/build-with-claude/mid-conversation-system-messages
                if (content.len > 0) {
                    const all = list.?;
                    if (index == 0 or isString(get(all[index - 1], "role"), "assistant"))
                        try c.push("{s} is a system message that follows no user turn", .{where});
                    if (index + 1 < all.len and isString(get(all[index + 1], "role"), "user"))
                        try c.push("{s} is a system message before a user turn", .{where});
                }
                continue;
            }

            const is_user = isString(role, "user");
            const is_assistant = isString(role, "assistant");
            if (!is_user and !is_assistant)
                try c.push("{s} has role {s}", .{ where, try stringifyOptional(c.arena, role) });
            // An absent content is no string and no array, as JSON null is.
            const content = try c.blocks(where, get(message, "content") orelse .null);

            // Every tool_use is answered by a tool_result at the start of the next message.
            var results: usize = 0;
            var leading: ?usize = null;
            var answered: std.ArrayList([]const u8) = .empty;
            for (content, 0..) |block, i| {
                if (isString(get(block, "type"), "tool_result")) {
                    results += 1;
                    try answered.append(c.arena, try jsString(c.arena, get(block, "tool_use_id")));
                    try c.toolResult(where, i, block);
                } else if (leading == null) leading = i;
            }
            if (results > 0) if (leading) |l| if (l < results)
                try c.push("{s} puts content before its tool_result blocks", .{where});
            for (calls.items) |id| if (!contains(answered.items, id))
                try c.push("{s} lacks a tool_result for tool_use {s}", .{ where, id });
            for (answered.items) |id| if (!contains(calls.items, id))
                try c.push(
                    "{s} has a tool_result for {s}, which the previous message didn't call",
                    .{ where, id },
                );
            if (results > 0 and !is_user) try c.push("{s} has tool_result blocks", .{where});

            // An image or a PDF is a user block with a base64 source of a type the API reads.
            for (content, 0..) |block, i| {
                const image = isString(get(block, "type"), "image");
                if (!image and !isString(get(block, "type"), "document")) continue;
                if (!is_user) try c.push("{s}[{d}] is a file block outside a user message", .{ where, i });
                if (!readable(block, image))
                    try c.push("{s}[{d}] needs a base64 source of a supported media type", .{ where, i });
            }

            calls = .empty;
            for (content) |block| {
                if (!isString(get(block, "type"), "tool_use")) continue;
                const id = try jsString(c.arena, get(block, "id"));
                if (!is_assistant) try c.push("{s} has a tool_use block", .{where});
                if (used.contains(id)) try c.push("{s} reuses the tool_use id {s}", .{ where, id });
                const input = get(block, "input");
                if (input == null or input.? != .object)
                    try c.push("{s} has a tool_use whose input isn't an object", .{where});
                try used.put(c.arena, id, {});
                try calls.append(c.arena, id);
            }
        }

        if (c.breakpoints > 4) try c.push(
            "{d} cache_control breakpoints, more than 4",
            .{c.breakpoints},
        );
    }

    /// Whether the API reads the source of an image or a PDF block.
    fn readable(block: Value, image: bool) bool {
        const source = get(block, "source") orelse .null;
        const media = get(source, "media_type");
        const known = if (image) for ([_][]const u8{
            "image/png",
            "image/jpeg",
            "image/gif",
            "image/webp",
        }) |m| {
            if (isString(media, m)) break true;
        } else false else isString(media, "application/pdf");
        const data = get(source, "data") orelse return false;
        if (!isString(get(source, "type"), "base64") or !known or !nonEmptyString(data)) return false;
        const body = std.mem.trimEnd(u8, data.string, "=");
        for (body) |ch| switch (ch) {
            'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => {},
            else => return false,
        };
        return true;
    }

    /// The API answers 400 to an error without content, and inside a result to a text block without
    /// text and to an image it cannot read.
    fn toolResult(c: *Checker, where: []const u8, index: usize, block: Value) Error!void {
        const content = get(block, "content") orelse .null;
        const failed = get(block, "is_error");
        const empty = switch (content) {
            .string => |text| text.len == 0,
            .array => |list| list.items.len == 0,
            else => true,
        };
        if (empty and failed != null and failed.? == .bool and failed.?.bool)
            try c.push("{s}[{d}] is an error without content", .{ where, index });
        if (content != .array) return;
        for (content.array.items) |part| {
            if (isString(get(part, "type"), "image") and !readable(part, true))
                try c.push("{s}[{d}] holds an image it cannot read", .{ where, index });
            if (!isString(get(part, "type"), "text")) continue;
            const text = get(part, "text") orelse .null;
            if (text != .string or jsTrim(text.string).len == 0)
                try c.push("{s}[{d}] holds a text block without text", .{ where, index });
        }
    }

    /// Checks one system prompt or message content and returns its blocks. A string content stands
    /// for one text block, which no later rule inspects, so it returns no blocks.
    fn blocks(c: *Checker, where: []const u8, content: Value) Error![]const Value {
        if (content == .string) {
            if (jsTrim(content.string).len == 0) try c.push("{s} is empty", .{where});
            return &.{};
        }
        if (content != .array or content.array.items.len == 0) {
            try c.push("{s} has no content", .{where});
            return &.{};
        }
        for (content.array.items, 0..) |block, index| {
            if (truthy(get(block, "cache_control"))) c.breakpoints += 1;
            if (!isString(get(block, "type"), "text")) continue;
            const text = get(block, "text");
            const blank = if (text == null or text.? == .null)
                true
            else
                jsTrim(try jsString(c.arena, text)).len == 0;
            if (blank) try c.push("{s}[{d}] is a text block without text", .{ where, index });
        }
        return content.array.items;
    }

    /// GPT-Live's `POST /v1/live/sessions`: an OpenAI key, the session's model, and a WebRTC
    /// offer, the request the playground sends.
    fn live(c: *Checker, body: Value) Error!void {
        const authorization = (try c.header("authorization")) orelse "";
        if (!std.mem.startsWith(u8, authorization, "Bearer ") or authorization.len == "Bearer ".len)
            try c.push("authorization must be a bearer key", .{});
        if (!nonEmptyString(get(get(body, "session") orelse .null, "model")))
            try c.push("session.model must be a string", .{});
        const transport = get(body, "transport") orelse .null;
        if (!isString(get(transport, "type"), "webrtc"))
            try c.push("transport.type must be webrtc", .{});
        if (!nonEmptyString(get(transport, "sdp")))
            try c.push("transport.sdp must be a string", .{});
    }

    /// The Gemini API's `POST /v1beta/auth_tokens`: a Gemini key, at least one use, and a Live
    /// setup that names its model as `models/NAME`, the token a Gemini voice mints
    /// (ai.google.dev, ephemeral tokens).
    fn authTokens(c: *Checker, body: Value) Error!void {
        const key = (try c.header("x-goog-api-key")) orelse "";
        if (key.len == 0) try c.push("x-goog-api-key must be set", .{});
        const uses = get(body, "uses");
        if (uses == null or uses.? != .integer or uses.?.integer < 1)
            try c.push("uses must be a positive integer", .{});
        const model = get(get(body, "bidiGenerateContentSetup") orelse .null, "model");
        const named = model != null and model.? == .string and
            std.mem.startsWith(u8, model.?.string, "models/") and
            model.?.string.len > "models/".len;
        if (!named) try c.push("bidiGenerateContentSetup.model must be models/NAME", .{});
    }

    /// The OpenAI Responses API over HTTP.
    fn responses(c: *Checker, body: Value) Error!void {
        if (!nonEmptyString(get(body, "model"))) try c.push("model must be a string", .{});
        const input = array(get(body, "input"));
        if (input == null or input.?.len == 0) try c.push("input must not be empty", .{});

        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (array(get(body, "tools")) orelse &.{}) |tool| {
            const kind = get(tool, "type");
            if (!isString(kind, "function") and !isString(kind, "custom")) continue;
            const name = try jsString(c.arena, get(tool, "name"));
            if (names.contains(name)) try c.push("tool \"{s}\" is declared twice", .{name});
            try names.put(c.arena, name, {});
            // https://api-docs.deepseek.com/guides/responses_api, Tools.
            if (isDeepSeek(body) and isString(kind, "custom") and
                !std.mem.eql(u8, name, "apply_patch"))
                try c.push("DeepSeek takes no custom tool \"{s}\"", .{name});
        }

        const model = get(body, "model");
        if (model != null and model.? == .string and
            std.mem.startsWith(u8, model.?.string, "grok-")) try c.xai(body);

        // An output answers a call in this input, or one the previous response made.
        var calls: std.StringHashMapUnmanaged(void) = .empty;
        const previous = truthy(get(body, "previous_response_id"));
        // A compaction trigger is a beta item, as a beta parameter is on Messages. Codex CLI
        // rust-v0.174.0 sends its feature header with it (`compact_remote_v2_attempt.rs:252`).
        const features = (try c.header("x-codex-beta-features")) orelse "";
        for (input orelse &.{}, 0..) |item, index| {
            const kind = get(item, "type");
            if (isString(kind, "compaction_trigger") and !hasBeta(features, "remote_compaction_v2"))
                try c.push(
                    "input[{d}] compaction_trigger requires x-codex-beta-features: " ++
                        "remote_compaction_v2",
                    .{index},
                );
            const id = try jsString(c.arena, get(item, "call_id"));
            if (isString(kind, "function_call") or isString(kind, "custom_tool_call"))
                try calls.put(c.arena, id, {});
            const output = isString(
                kind,
                "function_call_output",
            ) or isString(kind, "custom_tool_call_output");
            if (output and !calls.contains(id) and !previous)
                try c.push(
                    "input[{d}] answers {s}, which no call in the request made",
                    .{ index, id },
                );
        }
    }

    /// What xAI's OpenAPI document and reasoning guide leave out of OpenAI's API, as read on
    /// 2026-12-29 (`src/core/harness/grok/README.md`). On that day the live API refused a property
    /// schema of `false`, and the effort `none` on `grok-4.7`. No request tried the other rules.
    fn xai(c: *Checker, body: Value) Error!void {
        // The `ModelTool` schema's types. A freeform tool or a namespace is none.
        const kinds = [_][]const u8{
            "function",    "web_search",       "x_search", "image_generation",
            "file_search", "code_interpreter", "mcp",      "shell",
            "tool_search",
        };
        for (array(get(body, "tools")) orelse &.{}, 0..) |tool, index| {
            const kind = get(tool, "type");
            const served = for (kinds) |k| {
                if (isString(kind, k)) break true;
            } else false;
            if (!served) try c.push(
                "tools[{d}] has type {s}, which xAI does not document",
                .{ index, try stringifyOptional(c.arena, kind) },
            );
            if (get(tool, "parameters")) |schema| if (try c.refusesProperty(schema)) try c.push(
                "tools[{d}].parameters holds a property with a schema of false, which xAI refuses",
                .{index},
            );
        }
        for (array(get(body, "input")) orelse &.{}, 0..) |item, index| {
            const kind = get(item, "type");
            const freeform = isString(kind, "custom_tool_call_output") or
                isString(kind, "additional_tools");
            if (freeform) try c.push(
                "input[{d}] has type {s}, which xAI does not document",
                .{ index, try stringifyOptional(c.arena, kind) },
            );
        }
        // Only grok-4.3 takes `none`.
        const model = try jsString(c.arena, get(body, "model"));
        if (!std.mem.startsWith(u8, model, "grok-4.3") and
            isString(get(get(body, "reasoning") orelse .null, "effort"), "none"))
            try c.push("reasoning.effort none is refused by xAI", .{});
        if (truthy(get(body, "metadata"))) try c.push("metadata is not supported by xAI", .{});
    }

    /// Whether an object in `schema` holds a property whose schema is `false`, which xAI answers
    /// with a 400 (`developers/model-capabilities/text/structured-outputs`, Rejected schemas).
    fn refusesProperty(c: *Checker, schema: Value) Error!bool {
        var rest: std.ArrayList(Value) = .empty;
        try rest.append(c.arena, schema);
        // Each value of the schema enters the list once.
        while (rest.pop()) |value| switch (value) {
            .array => |items| try rest.appendSlice(c.arena, items.items),
            .object => |object| {
                if (object.get("properties")) |properties| if (properties == .object) {
                    for (properties.object.values()) |property| {
                        if (property == .bool and !property.bool) return true;
                    }
                };
                try rest.appendSlice(c.arena, object.values());
            },
            else => {},
        };
        return false;
    }

    /// Google's Interactions API, for a model. The rules come from its documents, not from a live
    /// refusal: https://ai.google.dev/gemini-api/docs/function-calling, "Stateless function
    /// calling", for the steps a request sends back, /api-errors for `parameter_unknown`, and the
    /// types of `@google/genai` 3.12.0 for the members each object takes.
    fn interactions(c: *Checker, body: Value) Error!void {
        const key = (try c.header("x-goog-api-key")) orelse "";
        if (key.len == 0) try c.push("x-goog-api-key must be set", .{});
        if (!nonEmptyString(get(body, "model"))) try c.push("model must be a string", .{});
        try c.members("body", body, &.{
            "background",      "cache_control",           "cached_content",     "continuation_token",
            "environment",     "generation_config",       "input",              "input_mode",
            "labels",          "model",                   "response_format",    "response_mime_type",
            "safety_settings", "response_modalities",     "service_tier",       "store",
            "stream",          "previous_interaction_id", "system_instruction", "tools",
            "webhook_config",
        });
        const config = get(body, "generation_config") orelse Value{ .object = .empty };
        try c.members("generation_config", config, &.{
            "audio_config",         "image_config",       "max_output_tokens",              "seed",
            "speech_config",        "stop_sequences",     "proactivity_config",             "temperature",
            "thinking_level",       "thinking_summaries", "tool_choice",                    "top_p",
            "transcription_config", "video_config",       "stream_function_call_arguments",
        });

        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (array(get(body, "tools")) orelse &.{}, 0..) |tool, index| {
            if (!isString(get(tool, "type"), "function")) continue;
            const where = try c.arena.print("tools[{d}]", .{index});
            try c.members(where, tool, &.{
                "defer_loading",     "description", "name", "parameters",
                "short_description", "type",
            });
            const name = try jsString(c.arena, get(tool, "name"));
            if (!validToolName(name)) try c.push("tool name \"{s}\" is invalid", .{name});
            if (names.contains(name)) try c.push("tool \"{s}\" is declared twice", .{name});
            try names.put(c.arena, name, {});
        }

        const input = array(get(body, "input"));
        if (input == null or input.?.len == 0) try c.push("input must not be empty", .{});
        // A stateless request holds each call before its result, and each result before the next
        // step that is not one.
        const stored = truthy(get(body, "previous_interaction_id"));
        var open: std.ArrayList([]const u8) = .empty;
        var results = false;
        for (input orelse &.{}, 0..) |step, index| {
            const where = try c.arena.print("input[{d}]", .{index});
            const kind = std.meta.stringToEnum(
                enum { user_input, thought, model_output, function_call, function_result },
                try jsString(c.arena, get(step, "type")),
            ) orelse {
                try c.push("{s} has type {s}", .{
                    where,
                    try stringifyOptional(c.arena, get(step, "type")),
                });
                continue;
            };
            if (kind == .user_input or (results and kind != .function_result)) {
                for (open.items) |id| try c.push("{s} comes before the result of {s}", .{ where, id });
                open.clearRetainingCapacity();
            }
            results = kind == .function_result;
            switch (kind) {
                .user_input => try c.members(where, step, &.{ "type", "content" }),
                .model_output => try c.members(where, step, &.{ "type", "content", "error" }),
                .thought => {
                    try c.members(where, step, &.{ "type", "summary", "signature" });
                    if (!nonEmptyString(get(step, "signature")))
                        try c.push("{s} is a thought without its signature", .{where});
                },
                .function_call => {
                    // The type has no `signature`, which the function calling page shows.
                    try c.members(where, step, &.{ "type", "id", "name", "arguments", "signature" });
                    const arguments = get(step, "arguments");
                    if (arguments == null or arguments.? != .object)
                        try c.push("{s} has arguments that are not an object", .{where});
                    try open.append(c.arena, try jsString(c.arena, get(step, "id")));
                },
                .function_result => {
                    try c.members(where, step, &.{ "type", "call_id", "name", "result", "is_error" });
                    const id = try jsString(c.arena, get(step, "call_id"));
                    const at = for (open.items, 0..) |o, i| {
                        if (std.mem.eql(u8, o, id)) break i;
                    } else null;
                    if (at) |i| _ = open.orderedRemove(i) else if (!stored)
                        try c.push("{s} answers {s}, which no open call made", .{ where, id });
                },
            }
        }
        for (open.items) |id| try c.push("input ends before the result of {s}", .{id});
    }

    /// Reports each member of `object` that `known` lacks, which the API refuses.
    fn members(
        c: *Checker,
        where: []const u8,
        object: Value,
        known: []const []const u8,
    ) Error!void {
        std.debug.assert(where.len > 0);
        std.debug.assert(known.len > 0);
        if (object != .object) return c.push("{s} is not an object", .{where});
        for (object.object.keys()) |name| if (!contains(known, name))
            try c.push("{s} has the unknown member {s}", .{ where, name });
    }

    /// OpenAI-compatible Chat Completions.
    fn completions(c: *Checker, body: Value) Error!void {
        if (!nonEmptyString(get(body, "model"))) try c.push("model must be a string", .{});
        const list = array(get(body, "messages"));
        if (list == null or list.?.len == 0) try c.push("messages must not be empty", .{});

        // `Set.has(String(x))` never matches a call id that is not a string, so only strings enter.
        var calls: std.StringHashMapUnmanaged(void) = .empty;
        // DeepSeek thinks by default, and then refuses a request with tools that leaves out the
        // `reasoning_content` of an earlier reply
        // (https://api-docs.deepseek.com/guides/thinking_mode).
        const thinks = isDeepSeek(body) and
            if (array(get(body, "tools"))) |tools| tools.len > 0 else false;
        for (list orelse &.{}, 0..) |message, index| {
            const role = get(message, "role");
            const known = for ([_][]const u8{
                "assistant",
                "developer",
                "system",
                "tool",
                "user",
            }) |r| {
                if (isString(role, r)) break true;
            } else false;
            if (!known)
                try c.push(
                    "messages[{d}] has role {s}",
                    .{ index, try stringifyOptional(c.arena, role) },
                );
            if (thinks and isString(role, "assistant") and
                !nonEmptyString(get(message, "reasoning_content")))
                try c.push("messages[{d}] needs its reasoning_content", .{index});
            for (array(get(message, "tool_calls")) orelse &.{}) |call| {
                if (get(call, "id")) |id| if (id == .string) try calls.put(c.arena, id.string, {});
            }
            if (isString(role, "tool")) {
                const id = try jsString(c.arena, get(message, "tool_call_id"));
                if (!calls.contains(id))
                    try c.push("messages[{d}] answers {s}, which no call made", .{ index, id });
            }
        }
    }
};

/// Whether the request names a DeepSeek model, whose API refuses more than OpenAI's does.
fn isDeepSeek(body: Value) bool {
    const model = get(body, "model") orelse return false;
    return model == .string and std.mem.startsWith(u8, model.string, "deepseek-");
}

/// `object[key]`, or null when `object` is not an object or has no such key.
fn get(object: Value, key: []const u8) ?Value {
    if (object != .object) return null;
    return object.object.get(key);
}

fn array(value: ?Value) ?[]const Value {
    const v = value orelse return null;
    return if (v == .array) v.array.items else null;
}

fn isString(value: ?Value, text: []const u8) bool {
    const v = value orelse return false;
    return v == .string and std.mem.eql(u8, v.string, text);
}

fn nonEmptyString(value: ?Value) bool {
    const v = value orelse return false;
    return v == .string and v.string.len > 0;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// `String(header).split(',').includes(beta)`, without trimming, as Contract.ts does.
fn hasBeta(header_value: []const u8, beta: []const u8) bool {
    var it = std.mem.splitScalar(u8, header_value, ',');
    while (it.next()) |part| if (std.mem.eql(u8, part, beta)) return true;
    return false;
}

/// `/^[a-zA-Z0-9_-]{1,128}$/`
fn validToolName(name: []const u8) bool {
    if (name.len < 1 or name.len > 128) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

/// The value of a JSON number, or null for any other kind.
fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// `Number.isInteger(value)`.
fn isInteger(value: ?Value) bool {
    const n = number(value orelse return false) orelse return false;
    return std.math.isFinite(n) and @floor(n) == n;
}

/// JavaScript `Number(value)` as `<` applies it: undefined is NaN, null is 0.
fn toNumber(value: ?Value) f64 {
    const v = value orelse return std.math.nan(f64);
    return switch (v) {
        .null => 0,
        .bool => |b| if (b) 1 else 0,
        .integer, .float, .number_string => number(v) orelse std.math.nan(f64),
        .string => |s| blk: {
            const t = jsTrim(s);
            if (t.len == 0) break :blk 0;
            break :blk std.fmt.parseFloat(f64, t) catch std.math.nan(f64);
        },
        .array, .object => std.math.nan(f64),
    };
}

/// JavaScript truthiness of a property that may be absent.
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer, .float, .number_string => if (number(v)) |n| n != 0 and !std.math.isNan(
            n,
        ) else true,
        .string => |s| s.len > 0,
        .array, .object => true,
    };
}

/// JavaScript `String(value)` for a property that may be absent.
fn jsString(arena: Allocator, value: ?Value) Error![]const u8 {
    const v = value orelse return "undefined";
    return switch (v) {
        .null => "null",
        .bool => |b| if (b) "true" else "false",
        .integer => |i| try arena.print("{d}", .{i}),
        .float => |f| try arena.print("{d}", .{f}),
        .number_string, .string => |s| s,
        .object => "[object Object]",
        .array => |a| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (a.items, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                if (item != .null) try out.appendSlice(arena, try jsString(arena, item));
            }
            break :blk out.items;
        },
    };
}

/// `JSON.stringify(value)` for a property that may be absent.
fn stringifyOptional(arena: Allocator, value: ?Value) Error![]const u8 {
    return stringify(arena, value orelse return "undefined");
}

fn stringify(arena: Allocator, value: Value) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// `String.prototype.trim`: strips JavaScript white space and line terminators from both ends.
fn jsTrim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const n = jsSpaceAt(text, start);
        if (n == 0) break;
        start += n;
    }
    var end = text.len;
    outer: while (end > start) {
        // A white space code point is one to three bytes long.
        var back: usize = 1;
        while (back <= 3 and back <= end - start) : (back += 1) {
            if (jsSpaceAt(text, end - back) == back) {
                end -= back;
                continue :outer;
            }
        }
        break;
    }
    return text[start..end];
}

/// The byte length of the JavaScript white space code point at `i`, or 0.
fn jsSpaceAt(text: []const u8, i: usize) usize {
    switch (text[i]) {
        '\t', '\n', 0x0b, 0x0c, '\r', ' ' => return 1,
        else => {},
    }
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 0;
    if (len == 1 or i + len > text.len) return 0;
    const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return 0;
    return switch (cp) {
        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => len,
        else => 0,
    };
}

// Tests. Expected rule texts are copied from Contract.ts, not from this file.

const testing = std.testing;

/// The headers of the `claude-code-haiku` golden's `req-0.json`, a recorded Claude request.
const golden_headers = [_]Header{
    .{
        .name = "anthropic-beta",
        .value = "context-management-2025-06-27,thinking-binding-controls-2026-08-01,mid-convers" ++
            "ation-output-config-2026-07-01",
    },
    .{ .name = "anthropic-version", .value = "2023-06-01" },
    .{ .name = "content-type", .value = "application/json" },
};

/// Returns the body of a recorded golden request as raw JSON text. Caller frees.
fn goldenBody(name: []const u8) ![]u8 {
    return goldenBodyIn("claude-code-haiku", name);
}

fn goldenBodyIn(dir: []const u8, name: []const u8) ![]u8 {
    const path = try testing.allocator.print("tests/golden/{s}/{s}", .{ dir, name });
    defer testing.allocator.free(path);
    const file = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(4 << 20),
    );
    defer testing.allocator.free(file);
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, file, .{});
    defer parsed.deinit();
    return std.json.Stringify.valueAlloc(testing.allocator, parsed.value.object.get("body").?, .{});
}

/// Checks a request and asserts it breaks exactly the rules in `expected`, in order.
fn expectRules(
    path: []const u8,
    headers: []const Header,
    body: []const u8,
    expected: []const []const u8,
) !void {
    const rules = try check(testing.allocator, "POST", path, headers, body);
    defer free(testing.allocator, rules);
    errdefer for (rules) |rule| std.debug.print("rule: {s}\n", .{rule});
    try testing.expectEqual(expected.len, rules.len);
    for (expected, rules) |e, r| try testing.expectEqualStrings(e, r);
}

/// Returns `body` with the first `from` replaced by `to`. Caller frees.
fn edit(body: []const u8, from: []const u8, to: []const u8) ![]u8 {
    const at = std.mem.find(u8, body, from) orelse return error.TestEditNotFound;
    return std.mem.concat(testing.allocator, u8, &.{ body[0..at], to, body[at + from.len ..] });
}

test "every golden request breaks no rule, at /messages and /v1/messages" {
    for ([_][2][]const u8{
        .{ "claude-code-haiku", "req-0.json" },
        .{ "claude-direct-ping", "req-0.json" },
    }) |golden| {
        const body = try goldenBodyIn(golden[0], golden[1]);
        defer testing.allocator.free(body);
        try expectRules("/messages", &golden_headers, body, &.{});
        try expectRules("/v1/messages?beta=true", &golden_headers, body, &.{});
    }
}

test "a missing anthropic-version breaks exactly its rule" {
    const body = try goldenBody("req-0.json");
    defer testing.allocator.free(body);
    const headers = [_]Header{ golden_headers[0], golden_headers[2] };
    try expectRules("/v1/messages", &headers, body, &.{"anthropic-version must be 2023-06-01"});
}

test "max_tokens 0 breaks exactly its rule" {
    const body = try goldenBody("req-0.json");
    defer testing.allocator.free(body);
    const bad = try edit(body, "\"max_tokens\":128000", "\"max_tokens\":0");
    defer testing.allocator.free(bad);
    try expectRules(
        "/v1/messages",
        &golden_headers,
        bad,
        &.{"max_tokens must be a positive integer"},
    );
}

test "context_management without its beta header breaks exactly its rule" {
    const body = try goldenBody("req-0.json");
    defer testing.allocator.free(body);
    const headers = [_]Header{
        .{
            .name = "anthropic-beta",
            .value = "thinking-binding-controls-2026-08-01,mid-conversation-output-config-2026-0" ++
                "7-01",
        },
        golden_headers[1],
        golden_headers[2],
    };
    try expectRules(
        "/v1/messages",
        &headers,
        body,
        &.{"context_management needs the context-management-2025-06-27 beta"},
    );
}

test "an empty text block breaks exactly its rule" {
    const body = try goldenBody("req-0.json");
    defer testing.allocator.free(body);
    const bad = try edit(body, "\"text\":\"ping\"", "\"text\":\" \\n\"");
    defer testing.allocator.free(bad);
    try expectRules(
        "/v1/messages",
        &golden_headers,
        bad,
        &.{"messages[0][0] is a text block without text"},
    );
    // String.prototype.trim also strips no-break space and the byte order mark.
    const unicode = try edit(body, "\"text\":\"ping\"", "\"text\":\"\\u00a0\\ufeff\"");
    defer testing.allocator.free(unicode);
    try expectRules(
        "/v1/messages",
        &golden_headers,
        unicode,
        &.{"messages[0][0] is a text block without text"},
    );
}

test "a wrong content type, a tool_use without its tool_result, and a body that is not JSON" {
    const plain = [_]Header{
        .{ .name = "Content-Type", .value = "text/plain" },
        golden_headers[1],
    };
    try expectRules("/v1/messages", &plain, "{\"model\":\"m\",\"max_tokens\":1,\"messages\":[{\"" ++
        "role\":\"user\",\"content\":\"hi\"}]}", &.{
        "content-type is \"text/plain\", not application/json",
    });
    try expectRules("/v1/messages", &golden_headers,
        \\{"model":"m","max_tokens":5,"messages":[{"role":"user","content":"go"},
        \\{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"x","input":{}}]},
        \\{"role":"user","content":[{"type":"text","text":"next"}]}]}
    , &.{"messages[2] lacks a tool_result for tool_use t1"});
    try expectRules("/messages", &golden_headers, "", &.{"body is not JSON"});
}

test "an image or a PDF needs a base64 source of its media type in a user message" {
    try expectRules("/v1/messages", &golden_headers,
        \\{"model":"m","max_tokens":5,"messages":[{"role":"user","content":[
        \\{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBO"}},
        \\{"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"JVBE"}},
        \\{"type":"image","source":{"type":"base64","media_type":"application/pdf","data":"JVBE"}},
        \\{"type":"text","text":"look"}]},
        \\{"role":"assistant","content":[{"type":"image","source":{"type":"url","url":"u"}}]}]}
    , &.{
        "messages[0][2] needs a base64 source of a supported media type",
        "messages[1][0] is a file block outside a user message",
        "messages[1][0] needs a base64 source of a supported media type",
    });
}

test "chat completions and responses rules" {
    const headers = [_]Header{golden_headers[2]};
    try expectRules("/v1/chat/completions", &headers,
        \\{"model":"m","messages":[{"role":"robot"},{"role":"tool","tool_call_id":"c9"}]}
    , &.{ "messages[0] has role \"robot\"", "messages[1] answers c9, which no call made" });
    try expectRules("/v1/responses", &headers,
        \\{"model":"m","input":[{"type":"function_call_output","call_id":"c1"}]}
    , &.{"input[0] answers c1, which no call in the request made"});
    try expectRules("/v1/responses", &headers,
        \\{"model":"m","previous_response_id":"r","input":[{"type":"function_call_output","call_id":"c1"}]}
    , &.{});
    // DeepSeek refuses what OpenAI takes: a custom tool besides `apply_patch`, and with tools a
    // reply without its reasoning.
    try expectRules("/responses", &headers,
        \\{"model":"deepseek-flash","input":[{"type":"message"}],"tools":[
        \\{"type":"custom","name":"apply_patch"},{"type":"custom","name":"exec"},
        \\{"type":"function","name":"wait"}]}
    , &.{"DeepSeek takes no custom tool \"exec\""});
    try expectRules("/v1/responses", &headers,
        \\{"model":"m","input":[{"type":"message"}],"tools":[{"type":"custom","name":"exec"}]}
    , &.{});
    try expectRules("/chat/completions", &headers,
        \\{"model":"deepseek-flash","tools":[{}],"messages":[{"role":"user"},
        \\{"role":"assistant","reasoning_content":"r"},{"role":"assistant","content":"a"}]}
    , &.{"messages[2] needs its reasoning_content"});
    try expectRules("/chat/completions", &headers,
        \\{"model":"deepseek-flash","messages":[{"role":"assistant","content":"a"}]}
    , &.{});
    try expectRules("/v1/responses", &headers,
        \\{"model":"grok-4.7","metadata":{"a":"b"},"reasoning":{"effort":"none"},
        \\ "tools":[{"type":"function","name":"f","parameters":{"type":"object",
        \\ "properties":{"a":{"type":"string"}},"else":{"properties":{"a":false}}}},
        \\ {"type":"custom","name":"exec"}],
        \\ "input":[{"type":"additional_tools","tools":[]},{"role":"user","content":"hi"}]}
    , &.{
        "tools[0].parameters holds a property with a schema of false, which xAI refuses",
        "tools[1] has type \"custom\", which xAI does not document",
        "input[0] has type \"additional_tools\", which xAI does not document",
        "reasoning.effort none is refused by xAI",
        "metadata is not supported by xAI",
    });
}

test "interactions rules" {
    const headers = [_]Header{
        golden_headers[2],
        .{ .name = "x-goog-api-key", .value = "k" },
    };
    // Two calls and their results, then a prompt: the shape of a second stateless turn.
    try expectRules("/v1beta/interactions", &headers,
        \\{"model":"m","store":false,"input":[{"type":"user_input","content":[]},
        \\{"type":"thought","signature":"s"},
        \\{"type":"function_call","id":"a","name":"f","arguments":{},"signature":"t"},
        \\{"type":"function_call","id":"b","name":"f","arguments":{}},
        \\{"type":"function_result","call_id":"a","result":"x"},
        \\{"type":"function_result","call_id":"b","result":"y"},
        \\{"type":"model_output","content":[]},{"type":"user_input","content":[]}]}
    , &.{});
    try expectRules("/v1beta/interactions", headers[0..1],
        \\{"model":"m","strict":true,"tools":[{"type":"function","name":"f","strict":false}],
        \\"input":[{"type":"thought"},{"type":"function_call","id":"a","name":"f","arguments":"{}"},
        \\{"type":"function_result","call_id":"z","result":"x"},{"type":"user_input","content":[]},
        \\{"type":"message"},{"type":"function_call","id":"c","name":"f","arguments":{}}]}
    , &.{
        "x-goog-api-key must be set",
        "body has the unknown member strict",
        "tools[0] has the unknown member strict",
        "input[0] is a thought without its signature",
        "input[1] has arguments that are not an object",
        "input[2] answers z, which no open call made",
        "input[3] comes before the result of a",
        "input[4] has type \"message\"",
        "input ends before the result of c",
    });
}

test "a request to another path or method breaks no rule" {
    const rules = try check(testing.allocator, "GET", "/v1/messages", &.{}, "");
    defer free(testing.allocator, rules);
    try testing.expectEqual(0, rules.len);
}
