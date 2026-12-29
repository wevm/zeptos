//! Deterministic simulation of the engine reading a model's reply from a hostile byte stream, one
//! seed per run (`src/core/sse.zig`, the Messages and Responses reducers in `src/core/protocol`,
//! `src/reply.zig`, and `src/engine.zig`).
//!
//! Each seed plans a reply: text of any script, reasoning, and tool calls with nested inputs. It
//! writes the plan as Anthropic Messages or OpenAI Responses events, in JSON whose strings are
//! escaped in any spelling the grammar allows, then as SSE with any of the three line ends, a
//! byte order mark, comments, unknown fields, keep-alive pings, empty events and data split over
//! several lines. The expected text and calls come from the plan, never from the engine.
//!
//! The host then serves the same bytes to one engine per case:
//! - **Whole.** The engine reports the plan's text, dispatches exactly its calls with their
//!   inputs, and ends the request once.
//! - **Split.** One byte per read, and pieces of seeded sizes, give the same transcript of
//!   operations and events as the whole stream, byte for byte (S1).
//! - **Cut.** The stream ends at a seeded byte before its last event. No tool call goes out and
//!   nothing ends before the retry, and the retry's reply is the one reported (S2).
//! - **Failed.** An error event before the rest of the stream ends the attempt, and a retry's reply
//!   is the one reported.
//! - **Refused.** A line feed or invalid UTF-8 inside a string, or an event name past the
//!   framer's bound, fails the run (S3). So does a Messages reply without its stop
//!   reason or with a tool input that is not JSON.
//! - **Hostile.** Events are dropped, repeated, swapped, renamed, or grown past the limit, and
//!   bytes flipped. The engine neither crashes nor hangs, the request ends once, and every split
//!   still agrees (S1, S3).
//!
//! After every case the host sends a second prompt, and each request must pass zeptos-mock's
//! provider contract (`tools/mock/contract.zig`), so no reply leaves history that a provider
//! refuses.
//!
//! An event whose bytes lie between `most_event_bytes` and that plus `Limits.read_bytes` may pass
//! or fail with the split, since the frame buffer holds one read more than an event, so the sim
//! grows events only past both.
//!
//! Usage: streams_sim [first_seed] [count] [--trace], as `src/sim/engine.zig`.
const std = @import("std");
const engine_mod = @import("engine");
const contract = @import("contract");

const Allocator = std.mem.Allocator;
const Engine = engine_mod.Engine;
const OpHeader = engine_mod.OpHeader;
const Value = std.json.Value;

/// How the simulation reads JSON that holds a call's input. A damaged reply may repeat a key there,
/// which is JSON all the same, and the hosts keep the last value, as `JSON.parse` does.
const lenient: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .duplicate_field_behavior = .use_last,
};

/// Small limits, so a grown event is a few kilobytes and a seed costs little. Most replies hold an
/// event larger than `event_bytes`, which the engine makes room for.
const limits: engine_mod.Limits = .{
    .event_bytes = 512,
    .read_bytes = 256,
    .scratch_bytes = 128,
    .reply_bytes = 8 << 10,
    .request_bytes = 1 << 20,
    .tool_calls = 4,
    .result_bytes = 64 << 10,
};
/// The largest event the engine takes, `Engine.mostEventBytes`.
const most_event_bytes = limits.event_bytes + 2 * limits.reply_bytes;
/// Operations one engine may ask for. One byte per read of the longest stream stays below it.
const max_steps = 200_000;

const Family = enum { messages, responses };

const Call = struct { id: []const u8, name: []const u8, input: []const u8 };

const Item = union(enum) {
    text: []const u8,
    thinking: []const u8,
    /// A Messages redacted block, or nothing in a Responses stream.
    redacted: []const u8,
    /// A block or item of a type the client does not know, whose fields have other shapes.
    unknown,
    call: Call,
};

/// How the provider ends the reply. Only a whole one runs its calls.
const Ending = enum {
    whole,
    limit,
    filter,
    pause,
    /// A reason the client does not know, which completes the turn.
    other,

    fn fails(ending: Ending) bool {
        return switch (ending) {
            .whole, .other => false,
            .limit, .filter, .pause => true,
        };
    }
};

const Plan = struct {
    family: Family,
    items: []const Item,
    /// The reply asks for more calls than the engine takes, so the run fails.
    refused: bool,
    ending: Ending,

    fn calls(plan: Plan) u32 {
        var n: u32 = 0;
        for (plan.items) |item| n += @intFromBool(item == .call);
        return n;
    }

    fn fails(plan: Plan) bool {
        return plan.refused or plan.ending.fails();
    }
};

/// One event before framing. `data` is its JSON.
const Event = struct { name: []const u8, data: []const u8 };

/// A framed stream. `last` is where its last event starts, so a cut before it is incomplete.
const Stream = struct { bytes: []const u8, last: u32 };

/// Writes one seeded plan as provider bytes.
const Writer = struct {
    arena: Allocator,
    r: std.Random,

    fn print(w: Writer, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return w.arena.print(fmt, args);
    }

    /// Text that lands splits inside code points, escapes and SSE delimiters.
    fn text(w: Writer, most: u32) Allocator.Error![]const u8 {
        const samples = [_][]const u8{
            "a",      "word ",  "\u{e9}",   "\u{4e2d}\u{6587}", "\u{1f600}", "\"",       "\\",
            "\n",     "\r\n",   "\t",       "\n\ndata: x\n\n",  "\u{0}",     "\u{2028}", "/",
            "\u{8}",  "\u{c}",  "\u{feff}", "event: error",     "}",         "{\"a\":1", "\u{7f}",
            "\u{1f}", "\\u00e", ": ",       "\u{fffd}",         "[DONE]",
        };
        var out: std.ArrayList(u8) = .empty;
        for (0..1 + w.r.uintLessThan(u32, most)) |_|
            try out.appendSlice(w.arena, samples[w.r.uintLessThan(usize, samples.len)]);
        return out.items;
    }

    /// A JSON string literal, with each code point raw or in any escape that stands for it.
    fn string(w: Writer, value: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(w.arena, '"');
        var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
        const upper = w.r.boolean();
        while (it.nextCodepointSlice()) |raw| {
            const point = std.unicode.utf8Decode(raw) catch unreachable;
            const short: ?u8 = switch (point) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                8 => 'b',
                12 => 'f',
                '\n' => 'n',
                '\r' => 'r',
                '\t' => 't',
                else => null,
            };
            const must = point < 0x20 or point == '"' or point == '\\';
            if (!must and w.r.uintLessThan(u8, 5) != 0) {
                try out.appendSlice(w.arena, raw);
            } else if (short != null and w.r.uintLessThan(u8, 4) != 0) {
                try out.appendSlice(w.arena, &.{ '\\', short.? });
            } else {
                var units: [2]u16 = undefined;
                const n = std.unicode.utf8ToUtf16Le(&units, raw) catch unreachable;
                for (units[0..n]) |unit| {
                    const code = std.mem.littleToNative(u16, unit);
                    try out.appendSlice(w.arena, if (upper)
                        try w.print("\\u{X:0>4}", .{code})
                    else
                        try w.print("\\u{x:0>4}", .{code}));
                }
            }
        }
        try out.append(w.arena, '"');
        return out.items;
    }

    /// Seeded pieces of `value` that end between code points, as a provider's deltas do.
    fn pieces(w: Writer, value: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
        var start: usize = 0;
        while (it.nextCodepointSlice()) |_| {
            if (w.r.uintLessThan(u8, 4) != 0) continue;
            try out.append(w.arena, value[start..it.i]);
            start = it.i;
            if (w.r.uintLessThan(u8, 6) == 0) try out.append(w.arena, "");
        }
        if (start < value.len) try out.append(w.arena, value[start..]);
        return out.items;
    }

    fn plan(w: Writer) Allocator.Error!Plan {
        const family: Family = if (w.r.boolean()) .messages else .responses;
        const refused = w.r.uintLessThan(u8, 16) == 0;
        const early = !refused and w.r.uintLessThan(u8, 6) == 0;
        const endings: []const Ending = switch (family) {
            .messages => &.{ .limit, .filter, .pause, .other },
            .responses => &.{ .limit, .filter, .other },
        };
        var items: std.ArrayList(Item) = .empty;
        const most: u32 = if (refused) limits.tool_calls + 1 else w.r.uintAtMost(u32, limits.tool_calls);
        if (w.r.boolean()) try items.append(w.arena, .{ .thinking = try w.text(12) });
        if (w.r.uintLessThan(u8, 6) == 0) try items.append(w.arena, .{ .redacted = "c2VjcmV0" });
        if (most == 0 or w.r.boolean()) try items.append(w.arena, .{ .text = try w.text(24) });
        for (0..most) |i| {
            if (w.r.uintLessThan(u8, 6) == 0) try items.append(w.arena, .unknown);
            if (w.r.uintLessThan(u8, 4) == 0)
                try items.append(w.arena, .{ .text = try w.text(8) });
            const empty = w.r.uintLessThan(u8, 5) == 0;
            const input = if (empty) "" else try w.print(
                "{{\"city\":{s},\"deep\":{{\"list\":[1,{s},null,true],\"n\":{d}}}}}",
                .{ try w.string(try w.text(8)), try w.string(try w.text(4)), w.r.int(i32) },
            );
            try items.append(w.arena, .{ .call = .{
                .id = try w.print("call_{d}", .{i}),
                .name = "weather",
                .input = input,
            } });
        }
        return .{
            .family = family,
            .items = items.items,
            .refused = refused,
            .ending = if (early) endings[w.r.uintLessThan(usize, endings.len)] else .whole,
        };
    }

    fn events(w: Writer, p: Plan) Allocator.Error![]Event {
        return switch (p.family) {
            .messages => w.messages(p),
            .responses => w.responses(p),
        };
    }

    fn add(w: Writer, list: *std.ArrayList(Event), name: []const u8, data: []const u8) !void {
        try list.append(w.arena, .{ .name = name, .data = data });
        // Events a client must ignore, between any two others.
        const noise: ?Event = switch (w.r.uintLessThan(u8, 24)) {
            0 => .{ .name = "ping", .data = "{\"type\": \"ping\"}" },
            1 => .{ .name = "later", .data = "{\"type\":\"later.event\",\"index\":-1.5e3,\"x" ++
                "\":[{}]}" },
            2 => .{ .name = "", .data = "{\"type\":\"\"}" },
            // Every field a known event reads, in another shape.
            3 => .{ .name = "later", .data = "{\"type\":\"later.event\",\"message\":[],\"content_b" ++
                "lock\":7,\"delta\":[],\"item\":\"x\",\"response\":false,\"error\":3,\"usage\":\"\"}" },
            else => null,
        };
        if (noise) |event| try list.append(w.arena, event);
    }

    /// The Messages stream of `tests/fixtures/anthropic/tool.json`.
    fn messages(w: Writer, p: Plan) Allocator.Error![]Event {
        var out: std.ArrayList(Event) = .empty;
        const delta = "content_block_delta";
        try w.add(&out, "message_start", "{\"type\":\"message_start\",\"message\":{\"id\":\"" ++
            "msg_1\"," ++
            "\"content\":[],\"usage\":{\"input_tokens\":40,\"output_tokens\":1}}}");
        for (p.items, 0..) |item, i| {
            try w.add(&out, "content_block_start", switch (item) {
                .text => try w.print("{{\"type\":\"content_block_start\",\"index\":{d}," ++
                    "\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}", .{i}),
                .thinking => try w.print("{{\"type\":\"content_block_start\",\"index\":{d}," ++
                    "\"content_block\":{{\"type\":\"thinking\",\"thinking\":\"\"," ++
                    "\"signature\":\"\"}}}}", .{i}),
                .unknown => try w.print("{{\"type\":\"content_block_start\",\"index\":{d}," ++
                    "\"content_block\":{{\"type\":\"web_search_tool_result\",\"id\":7," ++
                    "\"content\":[{{\"title\":\"x\"}}]}}}}", .{i}),
                .redacted => |data| try w.print("{{\"type\":\"content_block_start\",\"index" ++
                    "\":{d}," ++
                    "\"content_block\":{{\"type\":\"redacted_thinking\",\"data\":\"{s}\"}}" ++
                    "}}", .{ i, data }),
                .call => |c| try w.print("{{\"type\":\"content_block_start\",\"index\":{d}," ++
                    "\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\"," ++
                    "\"input\":{{}}}}}}", .{ i, c.id, c.name }),
            });
            const kind: []const u8, const field: []const u8, const value: []const u8 = switch (item) {
                .text => |t| .{ "text_delta", "text", t },
                .thinking => |t| .{ "thinking_delta", "thinking", t },
                .redacted => .{ "", "", "" },
                // A text delta takes the reducer's path without a JSON parser.
                .unknown => if (i % 2 == 0)
                    .{ "text_delta", "text", "hidden" }
                else
                    .{ "input_json_delta", "partial_json", "{\"query\":\"x\"}" },
                .call => |c| .{ "input_json_delta", "partial_json", c.input },
            };
            for (try w.pieces(value)) |piece| try w.add(&out, delta, try w.print(
                "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"{s}\"," ++
                    "\"{s}\":{s}}}}}",
                .{ i, kind, field, try w.string(piece) },
            ));
            // A delta of a type the client does not know, whose fields have other shapes.
            if (w.r.uintLessThan(u8, 6) == 0) try w.add(&out, delta, try w.print(
                "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"later_delta\"," ++
                    "\"text\":{{}},\"partial_json\":7}}}}",
                .{i},
            ));
            if (item == .thinking) try w.add(&out, delta, try w.print(
                "{{\"delta\":{{\"signature\":\"c2ln\",\"type\":\"signature_delta\"}}," ++
                    "\"index\":{d},\"type\":\"content_block_delta\"}}",
                .{i},
            ));
            try w.add(&out, "content_block_stop", try w.print(
                "{{\"type\":\"content_block_stop\",\"index\":{d}}}",
                .{i},
            ));
        }
        const reason = switch (p.ending) {
            .whole => if (p.calls() > 0) "tool_use" else "end_turn",
            .limit => "max_tokens",
            .filter => "refusal",
            .pause => "pause_turn",
            .other => "later_reason",
        };
        try w.add(&out, "message_delta", try w.print("{{\"type\":\"message_delta\",\"delta\":" ++
            "{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":9}}}}", .{reason}));
        try out.append(w.arena, .{ .name = "message_stop", .data = "{\"type\":\"message_stop\"}" });
        return out.items;
    }

    /// The Responses stream of `tests/fixtures/zeptos/codex-apply-patch.json`. A message may end
    /// after the calls that follow it, as in xAI's `tests/fixtures/xai/text-calls.json`.
    fn responses(w: Writer, p: Plan) Allocator.Error![]Event {
        var out: std.ArrayList(Event) = .empty;
        const added = "response.output_item.added";
        const done = "response.output_item.done";
        var held: ?[]const u8 = null;
        try w.add(&out, "response.created", "{\"type\":\"response.created\",\"response\":{}}");
        for (p.items, 0..) |item, i| switch (item) {
            .redacted => {},
            .unknown => for ([_][]const u8{ added, done }) |name| try w.add(&out, name, try w.print(
                "{{\"type\":\"{s}\",\"output_index\":{d},\"item\":{{\"type\":\"tool_search_c" ++
                    "all\"," ++
                    "\"id\":null,\"arguments\":{{\"query\":\"x\"}},\"content\":7}}}}",
                .{ name, i },
            )),
            .thinking => |t| {
                const summary = try w.string(t);
                try w.add(&out, added, try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"reasoning\",\"id\":\"rs_{d}\",\"summary\":[]}}" ++
                    "}}", .{ added, i, i }));
                try w.add(&out, "response.reasoning_summary_text.delta", try w.print(
                    "{{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":{s}}}",
                    .{summary},
                ));
                try w.add(&out, done, try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"reasoning\",\"id\":\"rs_{d}\",\"summary\":[{{\"ty" ++
                    "pe\":" ++
                    "\"summary_text\",\"text\":{s}}}],\"encrypted_content\":\"ZW5j\"}}" ++
                    "}}", .{ done, i, i, summary }));
            },
            .text => |t| {
                if (held) |end| try w.add(&out, done, end);
                held = null;
                try w.add(&out, added, try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"message\",\"id\":\"msg_{d}\",\"content\":[]}}" ++
                    "}}", .{ added, i, i }));
                // A server that streams no deltas sends the text with the finished item.
                const late = w.r.uintLessThan(u8, 5) == 0;
                if (!late) for (try w.pieces(t)) |piece| try w.add(&out, "response.output_te" ++
                    "xt.delta", try w.print(
                    "{{\"type\":\"response.output_text.delta\",\"item_id\":\"msg_{d}\",\"del" ++
                        "ta\":{s}}}",
                    .{ i, try w.string(piece) },
                ));
                held = try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"message\",\"id\":\"msg_{d}\",\"content\":[{{\"type\":" ++
                    "\"output_text\",\"text\":{s}}}]}}}}", .{ done, i, i, try w.string(t) });
                if (late or w.r.boolean()) {
                    try w.add(&out, done, held.?);
                    held = null;
                }
            },
            .call => |c| {
                try w.add(&out, added, try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{d}\",\"call_id\":\"" ++
                    "{s}\"," ++
                    "\"name\":\"{s}\",\"arguments\":\"\"}}}}", .{ added, i, i, c.id, c.name }));
                const late = w.r.uintLessThan(u8, 5) == 0;
                if (!late) for (try w.pieces(c.input)) |piece| try w.add(
                    &out,
                    "response.function_call_arguments.delta",
                    try w.print("{{\"type\":\"response.function_call_arguments.delta\",\"del" ++
                        "ta\":{s}}}", .{
                        try w.string(piece),
                    }),
                );
                try w.add(&out, done, try w.print("{{\"type\":\"{s}\",\"output_index\":{d}," ++
                    "\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{d}\",\"call_id\":\"" ++
                    "{s}\"," ++
                    "\"name\":\"{s}\",\"arguments\":{s}}}" ++
                    "}}", .{ done, i, i, c.id, c.name, try w.string(c.input) }));
            },
        };
        if (held) |end| try w.add(&out, done, end);
        const usage = "\"usage\":{\"input_tokens\":40,\"output_tokens\":9," ++
            "\"input_tokens_details\":{\"cached_tokens\":2}}";
        try out.append(w.arena, if (p.ending != .whole) .{
            .name = "response.incomplete",
            .data = try w.print("{{\"type\":\"response.incomplete\",\"response\":{{" ++
                "\"incomplete_details\":{{\"reason\":\"{s}\"}},{s}}}}}", .{ switch (p.ending) {
                .limit => "max_output_tokens",
                .filter => "content_filter",
                else => "later_reason",
            }, usage }),
        } else .{
            .name = "response.completed",
            .data = "{\"type\":\"response.completed\",\"response\":{" ++ usage ++ "}}",
        });
        return out.items;
    }

    /// Frames events as SSE, in any spelling WHATWG's grammar allows.
    fn frame(w: Writer, list: []const Event) Allocator.Error!Stream {
        var out: std.ArrayList(u8) = .empty;
        const mixed = w.r.boolean();
        const one = w.r.uintLessThan(u8, 3);
        if (w.r.uintLessThan(u8, 4) == 0) try out.appendSlice(w.arena, "\u{feff}");
        var last: u32 = 0;
        for (list) |event| {
            last = @intCast(out.items.len);
            const named = event.name.len > 64 or
                (event.name.len > 0 and w.r.uintLessThan(u8, 6) != 0);
            const after = named and w.r.uintLessThan(u8, 6) == 0;
            if (w.r.uintLessThan(u8, 8) == 0) try w.line(&out, mixed, one, ": keep-alive", "");
            if (w.r.uintLessThan(u8, 8) == 0) try w.line(&out, mixed, one, "id: 7", "");
            if (named and !after) try w.line(&out, mixed, one, "event:", event.name);
            var rest = event.data;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |at| {
                try w.line(&out, mixed, one, "data:", rest[0..at]);
                rest = rest[at + 1 ..];
            }
            // A line feed between tokens is JSON white space, so the data may break there.
            while (w.r.uintLessThan(u8, 4) == 0) {
                const at = breakAt(rest) orelse break;
                try w.line(&out, mixed, one, "data:", rest[0..at]);
                rest = rest[at..];
                if (w.r.uintLessThan(u8, 4) == 0) try w.line(&out, mixed, one, "data", "");
            }
            try w.line(&out, mixed, one, "data:", rest);
            if (after) try w.line(&out, mixed, one, "event:", event.name);
            if (w.r.uintLessThan(u8, 8) == 0) try w.line(&out, mixed, one, "retry: 10", "");
            try w.line(&out, mixed, one, "", "");
            // An event without data, and a second blank line, dispatch nothing.
            if (w.r.uintLessThan(u8, 8) == 0) try w.line(&out, mixed, one, "", "");
            if (w.r.uintLessThan(u8, 8) == 0) {
                try w.line(&out, mixed, one, "event: error", "");
                try w.line(&out, mixed, one, "", "");
            }
        }
        return .{ .bytes = out.items, .last = last };
    }

    /// One field line. A value that starts with a space needs the optional one before it.
    fn line(
        w: Writer,
        out: *std.ArrayList(u8),
        mixed: bool,
        one: u8,
        field: []const u8,
        value: []const u8,
    ) Allocator.Error!void {
        try out.appendSlice(w.arena, field);
        const spaced = field.len > 0 and field[field.len - 1] == ':' and w.r.uintLessThan(u8, 4) != 0;
        if (spaced or std.mem.startsWith(u8, value, " ")) try out.append(w.arena, ' ');
        try out.appendSlice(w.arena, value);
        const ends = [_][]const u8{ "\n", "\r\n", "\r" };
        const pick = if (mixed) w.r.uintLessThan(u8, 3) else one;
        const len = out.items.len;
        // A lone LF after a CR would end that line, not an empty one.
        const joins = pick == 0 and len > 0 and out.items[len - 1] == '\r';
        try out.appendSlice(w.arena, if (joins) "\r" else ends[pick]);
    }

    /// The place after a comma or colon outside strings, or null.
    fn breakAt(data: []const u8) ?usize {
        var quoted = false;
        var escape = false;
        for (data, 0..) |c, i| {
            if (escape) {
                escape = false;
            } else if (quoted) {
                if (c == '\\') escape = true;
                if (c == '"') quoted = false;
            } else if (c == '"') quoted = true else if (c == ',' and i + 1 < data.len) return i + 1;
        }
        return null;
    }

    /// An error event, as either API sends one, with and without its details.
    fn failure(w: Writer) Event {
        return .{ .name = "error", .data = if (w.r.boolean())
            "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Over" ++
                "loaded\"}}"
        else
            "{\"type\":\"error\"}" };
    }

    /// Damages one event so that no correct reader takes the reply: a line feed inside a string,
    /// which the joined `data` lines hold, a byte that no UTF-8 text holds, or a name past the
    /// framer's bound. A Messages reply may instead lose the event with its stop reason, or call
    /// a tool with an input that is not JSON.
    fn refuse(w: Writer, p: Plan, list: []const Event) Allocator.Error![]Event {
        if (p.family == .messages and p.ending == .whole and w.r.boolean()) {
            if (try w.breakInput(list)) |out| return out;
        }
        if (p.ending == .whole and p.calls() > 1 and w.r.boolean()) return w.shareId(list);
        if (w.r.uintLessThan(u8, 5) == 0) for (list, 0..) |event, i| {
            if (!std.mem.eql(u8, event.name, "message_delta")) continue;
            return std.mem.concat(w.arena, Event, &.{ list[0..i], list[i + 1 ..] });
        };
        const out = try w.arena.dupe(Event, list);
        const at = w.r.uintLessThan(usize, out.len);
        const event = &out[at];
        switch (w.r.uintLessThan(u8, 4)) {
            0 => event.data = try w.print("{s}\n{s}", .{ event.data[0..3], event.data[3..] }),
            1 => event.name = &@as([65]u8, @splat('n')),
            else => |kind| {
                // Half the time a text delta, which a reducer reads on a path of its own.
                const hurt = for (0..out.len) |n| {
                    const next = &out[(at + n) % out.len];
                    if (kind == 2) break next;
                    if (std.mem.indexOf(u8, next.data, "text_delta") != null) break next;
                } else event;
                // The last quote ends a string, so the byte before it is inside one.
                const quote = std.mem.lastIndexOfScalar(u8, hurt.data, '"').?;
                hurt.data = try w.print("{s}\xff{s}", .{ hurt.data[0..quote], hurt.data[quote..] });
            },
        }
        return out;
    }

    /// Gives the second call the id of the first.
    fn shareId(w: Writer, list: []const Event) Allocator.Error![]Event {
        const out = try w.arena.dupe(Event, list);
        for (out) |*event| event.data = try std.mem.replaceOwned(
            u8,
            w.arena,
            event.data,
            "\"call_1\"",
            "\"call_0\"",
        );
        return out;
    }

    /// Opens an array before the first call's input, or returns null when no call streams one.
    fn breakInput(w: Writer, list: []const Event) Allocator.Error!?[]Event {
        const key = "\"partial_json\":\"";
        var called = false;
        for (list, 0..) |event, i| {
            if (std.mem.startsWith(u8, event.data, "{\"type\":\"content_block_start\""))
                called = std.mem.indexOf(u8, event.data, "\"tool_use\",") != null;
            const at = std.mem.indexOf(u8, event.data, key) orelse continue;
            if (!called) continue;
            const out = try w.arena.dupe(Event, list);
            const start = at + key.len;
            out[i].data = try w.print("{s}[{s}", .{ event.data[0..start], event.data[start..] });
            return out;
        }
        return null;
    }

    /// Breaks the plan's events as a faulty provider or proxy would.
    fn spoil(w: Writer, list: []Event) Allocator.Error![]Event {
        var out: std.ArrayList(Event) = .empty;
        try out.appendSlice(w.arena, list);
        for (0..1 + w.r.uintLessThan(u8, 3)) |_| {
            if (out.items.len == 0) break;
            const at = w.r.uintLessThan(usize, out.items.len);
            const event = &out.items[at];
            switch (w.r.uintLessThan(u8, 9)) {
                0 => _ = out.orderedRemove(at),
                1 => try out.insert(w.arena, at, out.items[at]),
                2 => std.mem.swap(Event, event, &out.items[w.r.uintLessThan(usize, out.items.len)]),
                // Truncated JSON. A grown event ends below the limit, not between it and the buffer.
                3 => {
                    const most = @min(event.data.len, most_event_bytes / 2);
                    event.data = event.data[0..w.r.uintAtMost(usize, most)];
                },
                4 => {
                    const bytes = try w.arena.dupe(u8, event.data);
                    if (bytes.len > 0) {
                        const c = w.r.int(u8);
                        // A line end in data would be framing, which `frame` owns.
                        bytes[w.r.uintLessThan(usize, bytes.len)] = if (c == '\n' or c == '\r') 0xff else c;
                    }
                    event.data = bytes;
                },
                // Past the frame buffer, whatever the split.
                5 => {
                    const pad = try w.arena.alloc(u8, most_event_bytes + limits.read_bytes + 1);
                    @memset(pad, ' ');
                    event.data = try w.print("{s}{s}", .{ event.data, pad });
                },
                6 => event.data = "",
                7 => event.* = w.failure(),
                8 => event.data = "null",
                else => unreachable,
            }
        }
        return out.items;
    }
};

/// How a host cuts a body into reads.
const Pace = union(enum) { whole, bytes, seeded: u64 };

/// One engine and the host that serves it.
const World = struct {
    gpa: Allocator,
    arena: Allocator,
    family: Family,
    /// The bodies of the first fetches. Later fetches get `closing`.
    bodies: []const []const u8,
    pace: Pace,
    rng: std.Random.DefaultPrng,
    closing: []const u8,
    ops: std.ArrayList(Op) = .empty,
    /// Every operation but reads, and every event, in order.
    log: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,
    message: std.ArrayList(u8) = .empty,
    deltas: std.ArrayList(u8) = .empty,
    inputs: std.ArrayList(u8) = .empty,
    fetches: u32 = 0,
    waits: u32 = 0,
    ends: u32 = 0,
    failed: bool = false,
    /// The request the reply answered failed.
    first_failed: bool = false,
    /// Something went out before the first body ended that only a whole reply may cause.
    early: bool = false,
    body: []const u8 = "",
    at: usize = 0,
    failure: ?[]const u8 = null,

    const Op = struct { header: OpHeader, payload: []const u8 };

    fn onOp(ctx: ?*anyopaque, header: *const OpHeader, payload: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        w.op(header.*, payload) catch {
            w.failure = "out of memory";
        };
    }

    fn op(w: *World, header: OpHeader, payload: []const u8) Allocator.Error!void {
        const bytes = try w.arena.dupe(u8, payload);
        if (header.kind != .cancel and header.kind != .close)
            try w.ops.append(w.arena, .{ .header = header, .payload = bytes });
        if (header.kind == .read) return;
        try w.log.print(w.arena, "op {t} {s}\n", .{ header.kind, bytes });
        switch (header.kind) {
            .fetch => try w.checkRequest(bytes),
            .wait => w.waits += 1,
            .tool => {
                if (w.waits == 0) w.early = true;
                const Payload = struct { id: []const u8, name: []const u8, input: Value };
                const parsed = std.json.parseFromSliceLeaky(
                    Payload,
                    w.arena,
                    bytes,
                    lenient,
                ) catch {
                    w.failure = "a tool operation is not JSON";
                    return;
                };
                try w.calls.append(w.arena, .{
                    .id = parsed.id,
                    .name = parsed.name,
                    .input = try canonical(w.arena, parsed.input),
                });
            },
            else => {},
        }
    }

    fn onEmit(ctx: ?*anyopaque, event: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx.?));
        w.emit(event) catch {
            w.failure = "out of memory";
        };
    }

    fn emit(w: *World, event: []const u8) Allocator.Error!void {
        try w.log.print(w.arena, "event {s}\n", .{event});
        const Line = struct { type: []const u8, payload: Value };
        const line = try w.arena.dupe(u8, event);
        const parsed = std.json.parseFromSliceLeaky(Line, w.arena, line, lenient) catch {
            w.failure = try w.arena.print("an event is not JSON: {s}", .{event});
            return;
        };
        const end = std.mem.eql(u8, parsed.type, "run.completed");
        const failed = std.mem.eql(u8, parsed.type, "run.failed");
        if (end or failed) w.ends += 1;
        if (failed) w.failed = true;
        if (end or std.mem.eql(u8, parsed.type, "assistant.message")) if (w.waits == 0) {
            w.early = true;
        };
        const text = switch (parsed.payload) {
            .object => |o| if (o.get("text")) |t| if (t == .string) t.string else "" else "",
            else => "",
        };
        if (std.mem.eql(u8, parsed.type, "assistant.message") and w.fetches == w.bodies.len)
            try w.message.appendSlice(w.arena, text);
        if (std.mem.eql(u8, parsed.type, "assistant.delta") and w.fetches == w.bodies.len)
            try w.deltas.appendSlice(w.arena, text);
        if (std.mem.eql(u8, parsed.type, "tool.input.delta") and w.fetches == w.bodies.len)
            try w.inputs.appendSlice(w.arena, text);
    }

    /// The request passes the provider contract.
    fn checkRequest(w: *World, payload: []const u8) Allocator.Error!void {
        const split = std.mem.indexOf(u8, payload, "\n\n") orelse {
            w.failure = "a fetch has no head";
            return;
        };
        var lines = std.mem.splitScalar(u8, payload[0..split], '\n');
        const first = lines.next().?;
        const space = std.mem.indexOfScalar(u8, first, ' ') orelse first.len;
        var headers: std.ArrayList(std.http.Header) = .empty;
        while (lines.next()) |field| {
            const colon = std.mem.indexOf(u8, field, ": ") orelse continue;
            try headers.append(w.arena, .{
                .name = try std.ascii.allocLowerString(w.arena, field[0..colon]),
                .value = field[colon + 2 ..],
            });
        }
        const path = first[@min(first.len, space + 1)..];
        const rules = try contract.check(w.arena, first[0..space], path, headers.items, payload[split + 2 ..]);
        if (rules.len > 0) w.failure = try w.arena.print("a request breaks the" ++
            " contract: {s}", .{rules[0]});
    }

    fn answer(w: *World, e: *Engine, o: Op) !void {
        const id = o.header.id;
        switch (o.header.kind) {
            .fetch => {
                w.body = if (w.fetches < w.bodies.len) w.bodies[w.fetches] else w.closing;
                w.at = 0;
                w.fetches += 1;
                try e.complete(id, 200, "content-type: text/event-stream\n");
            },
            .read => {
                const left = w.body.len - w.at;
                const most: usize = @min(left, o.header.limit);
                const n = if (most == 0) 0 else switch (w.pace) {
                    .whole => most,
                    .bytes => 1,
                    .seeded => 1 + w.rng.random().uintLessThan(usize, @min(most, 97)),
                };
                w.at += n;
                try e.complete(id, 0, w.body[w.at - n .. w.at]);
            },
            .tool => try e.complete(id, 0, "sunny"),
            .permit, .hold, .wait => try e.complete(id, 0, ""),
            else => w.failure = "an operation the sim does not serve",
        }
    }

    fn settle(w: *World, e: *Engine) !void {
        for (0..max_steps) |_| {
            const open = e.poll();
            if (w.failure != null) return;
            if (w.ops.items.len == 0) {
                if (open != 0) w.failure = "the engine waits for an operation it never sent";
                return;
            }
            const o = w.ops.orderedRemove(0);
            try w.answer(e, o);
        }
        w.failure = "the engine never settles";
    }

    fn run(w: *World) !void {
        const e = try Engine.open(w.gpa, limits, .{ .ctx = w, .op = onOp, .emit = onEmit });
        defer e.close();
        try e.command(switch (w.family) {
            .messages => "{\"type\":\"settings\",\"harness\":\"plain\",\"workdir\":\"/w\"," ++
                "\"date\":\"2026-11-21\",\"session_id\":\"s1\",\"parallel_tools\":true,\"too" ++
                "l_input_deltas\":true," ++ tools ++ "}",
            .responses => "{\"type\":\"settings\",\"harness\":\"codex\",\"model\":\"custom-g" ++
                "pt\"," ++
                "\"workdir\":\"/w\",\"date\":\"2026-11-21\",\"session_id\":\"s1\",\"parallel" ++
                "_tools\":true,\"tool_input_deltas\":true," ++ tools ++ "}",
        });
        inline for (.{ "r1", "r2" }, 1..) |id, ends| {
            try e.command("{\"type\":\"send\",\"request_id\":\"" ++ id ++ "\",\"text\":\"ping\"}");
            try w.settle(e);
            if (w.failure != null) return;
            if (w.ends != ends) {
                w.failure = "a request did not end exactly once";
                return;
            }
            if (ends == 1) {
                w.first_failed = w.failed;
                w.failed = false;
            }
        }
        if (w.failed) w.failure = "the request after the reply failed";
    }

    const tools = "\"tools\":[{\"name\":\"weather\",\"description\":\"Weather.\"," ++
        "\"input_schema\":{\"type\":\"object\",\"properties\":{}}}]";
};

/// Whether text holds only white space. The samples hold no space beyond these.
fn blank(text: []const u8) bool {
    var rest = text;
    outer: while (rest.len > 0) {
        for ([_][]const u8{ "\u{feff}", "\u{2028}", " ", "\n", "\r", "\t", "\u{c}" }) |space| {
            if (!std.mem.startsWith(u8, rest, space)) continue;
            rest = rest[space.len..];
            continue :outer;
        }
        return false;
    }
    return true;
}

/// A parsed value written back in one form, so two spellings of the same JSON compare equal.
fn canonical(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

const Seed = struct {
    gpa: Allocator,
    arena: Allocator,
    seed: u64,
    trace: bool,
    plan: Plan,
    closing: []const u8,

    fn serve(s: *Seed, bodies: []const []const u8, pace: Pace) Allocator.Error!World {
        var w: World = .{
            .gpa = s.gpa,
            .arena = s.arena,
            .family = s.plan.family,
            .bodies = bodies,
            .pace = pace,
            .rng = .init(if (pace == .seeded) pace.seeded else 0),
            .closing = s.closing,
        };
        w.run() catch |err| {
            w.failure = try s.arena.print("the engine refused the host: {t}", .{err});
        };
        totals.streams += 1;
        if (s.trace) std.debug.print("read {t}:\n{s}\n", .{ pace, w.log.items });
        return w;
    }

    fn explain(s: *Seed, comptime fmt: []const u8, args: anytype) []const u8 {
        return s.arena.print(fmt, args) catch "out of memory";
    }

    /// The reply in `w` is the plan's: its text, its deltas, and exactly its calls.
    fn matches(s: *Seed, w: *const World) Allocator.Error!?[]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var streamed: std.ArrayList(u8) = .empty;
        var inputs: std.ArrayList(u8) = .empty;
        var at: u32 = 0;
        if (s.plan.fails()) {
            if (!w.first_failed) return "a reply past a limit did not fail its run";
            if (w.calls.items.len > 0) return "a refused reply dispatched a call";
            return null;
        }
        if (w.first_failed) return "a whole reply failed its run";
        for (s.plan.items) |item| switch (item) {
            // The Messages API refuses a blank text block in history, so the reply drops it.
            .text => |t| {
                const kept = s.plan.family == .responses or !blank(t);
                if (kept) try text.appendSlice(s.arena, t);
                try streamed.appendSlice(s.arena, t);
            },
            .call => |c| {
                try inputs.appendSlice(s.arena, c.input);
                if (s.plan.ending == .other) continue;
                if (at == w.calls.items.len) return "a planned call never went out (S2)";
                const got = w.calls.items[at];
                at += 1;
                const parsed = std.json.parseFromSliceLeaky(
                    Value,
                    s.arena,
                    if (c.input.len == 0) "{}" else c.input,
                    .{},
                ) catch unreachable;
                const want = try canonical(s.arena, parsed);
                if (!std.mem.eql(u8, got.id, c.id) or !std.mem.eql(u8, got.name, c.name))
                    return s.explain("call {s} went out as {s}", .{ c.id, got.id });
                if (!std.mem.eql(u8, got.input, want))
                    return s.explain("call {s} got input {s}, not {s} (S1" ++
                        ")", .{ c.id, got.input, want });
            },
            else => {},
        };
        if (at != w.calls.items.len) return "a call the reply never made went out";
        if (!std.mem.eql(u8, w.message.items, text.items)) return s.explain(
            "the text is {f}, not {f} (S1)",
            .{ std.json.fmt(w.message.items, .{}), std.json.fmt(text.items, .{}) },
        );
        // A Responses server may send a call's arguments only with its finished item.
        if (s.plan.family == .messages and !std.mem.eql(u8, w.inputs.items, inputs.items))
            return "the input deltas are not the inputs (S1)";
        if (!std.mem.eql(u8, w.deltas.items, streamed.items)) return "the deltas are not the" ++
            " text (S1)";
        return null;
    }

    /// Serves the stream in one byte reads and in seeded pieces, and requires `whole`'s log.
    fn splits(
        s: *Seed,
        bodies: []const []const u8,
        whole: *const World,
    ) Allocator.Error!?[]const u8 {
        for ([_]Pace{ .bytes, .{ .seeded = s.seed }, .{ .seeded = ~s.seed } }) |pace| {
            const w = try s.serve(bodies, pace);
            if (w.failure) |failure| return s.explain("read {t}: {s}", .{ pace, failure });
            if (std.mem.eql(u8, w.log.items, whole.log.items)) continue;
            const at = std.mem.indexOfDiff(u8, w.log.items, whole.log.items).?;
            const from = at -| 80;
            return s.explain("read {t}: the transcript differs at {d} (S1):\n  {s}\n  {s}", .{
                pace,
                at,
                w.log.items[from..@min(w.log.items.len, at + 80)],
                whole.log.items[from..@min(whole.log.items.len, at + 80)],
            });
        }
        return null;
    }

    fn run(s: *Seed, writer: Writer) Allocator.Error!?[]const u8 {
        const list = try writer.events(s.plan);
        const stream = try writer.frame(list);
        if (s.trace) std.debug.print("{s}\n", .{stream.bytes});
        const whole = try s.serve(&.{stream.bytes}, .whole);
        if (whole.failure) |failure| return s.explain("whole: {s}", .{failure});
        if (try s.matches(&whole)) |failure| return s.explain("whole: {s}", .{failure});
        if (try s.splits(&.{stream.bytes}, &whole)) |failure| return failure;

        // A call past the limit fails the run before the stream ends, so a cut may never show.
        for (0..if (s.plan.refused) 0 else 3) |_| {
            const cut = writer.r.uintAtMost(u32, stream.last);
            const pace: Pace = if (writer.r.boolean()) .whole else .{ .seeded = writer.r.int(u64) };
            const w = try s.serve(&.{ stream.bytes[0..cut], stream.bytes }, pace);
            totals.cuts += 1;
            if (w.failure) |failure| return s.explain("cut at {d}: {s}", .{ cut, failure });
            if (w.early) return s.explain("cut at {d}: a cut reply acted before its retry (S" ++
                "2)", .{cut});
            if (w.waits != 1) return s.explain("cut at {d}: {d} retries", .{ cut, w.waits });
            if (try s.matches(&w)) |failure| return s.explain("cut at {d}: {s}", .{ cut, failure });
        }

        // An error event ends its attempt, whatever follows it.
        if (!s.plan.refused) {
            const at = writer.r.uintLessThan(usize, list.len);
            const failed = try writer.frame(try std.mem.concat(s.arena, Event, &.{
                list[0..at], &.{writer.failure()}, list[at..],
            }));
            const w = try s.serve(&.{ failed.bytes, s.closing }, .{ .seeded = s.seed });
            if (w.failure) |failure| return s.explain("error at {d}: {s}", .{ at, failure });
            if (w.early and !w.first_failed) return "a failed reply acted before its retry (S2)";
            if (w.waits > 1) return "a failed reply was retried twice";
            if (w.calls.items.len > 0) return "a failed reply dispatched a call";
            if (w.waits == 1 and !std.mem.eql(u8, w.message.items, "ok"))
                return s.explain("error at {d}: the retry's text is {s}", .{ at, w.message.items });
            totals.errors += 1;
            totals.retried += w.waits;
        }

        const refused = try writer.frame(try writer.refuse(s.plan, list));
        const closed = try s.serve(&.{refused.bytes}, .{ .seeded = s.seed });
        if (closed.failure) |failure| return s.explain("refused: {s}", .{failure});
        if (!closed.first_failed) return "a reply with an event no client may read completed (S3)";

        const broken = try writer.frame(try writer.spoil(list));
        if (s.trace) std.debug.print("spoiled:\n{s}\n", .{broken.bytes});
        const hostile = try s.serve(&.{broken.bytes}, .whole);
        totals.failed += @intFromBool(hostile.first_failed);
        totals.hostile += 1;
        if (hostile.failure) |failure| return s.explain("hostile: {s}", .{failure});
        if (try s.splits(&.{broken.bytes}, &hostile)) |failure| return s.explain("hostile " ++
            "{s}", .{failure});
        return null;
    }
};

/// What every seed of a run did, printed at the end so a change that stops reaching a path shows.
var totals: struct {
    streams: u64 = 0,
    cuts: u64 = 0,
    errors: u64 = 0,
    retried: u64 = 0,
    hostile: u64 = 0,
    failed: u64 = 0,
    calls: u64 = 0,
} = .{};

fn runSeed(gpa: Allocator, seed: u64, trace: bool) ?[]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var rng: std.Random.DefaultPrng = .init(seed);
    const writer: Writer = .{ .arena = arena_state.allocator(), .r = rng.random() };
    const failure = inner: {
        const plan = writer.plan() catch break :inner "out of memory";
        totals.calls += plan.calls();
        const after = writer.events(.{
            .family = plan.family,
            .items = &.{.{ .text = "ok" }},
            .refused = false,
            .ending = .whole,
        }) catch break :inner "out of memory";
        const closing = writer.frame(after) catch break :inner "out of memory";
        var s: Seed = .{
            .gpa = safe.allocator(),
            .arena = writer.arena,
            .seed = seed,
            .trace = trace,
            .plan = plan,
            .closing = closing.bytes,
        };
        break :inner s.run(writer) catch "out of memory";
    };
    if (failure) |text| std.debug.print("streams sim: seed {d} failed: {s}\n", .{ seed, text });
    if (safe.deinit() != 0 and failure == null) return "an engine leaked memory";
    return failure;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 100;
    const trace = args.len > 3 and std.mem.eql(u8, args[3], "--trace");
    std.debug.assert(seeds > 0);
    for (first..first + seeds) |seed| {
        if (runSeed(std.heap.smp_allocator, seed, trace) != null) std.process.exit(1);
    }
    std.debug.print(
        "streams sim: {d} seeds from {d}, 0 failures, {d} streams, {d} calls planned, {d} cuts, " ++
            "{d} error events of which {d} retried, {d} spoiled replies of which {d} failed " ++
            "their run\n",
        .{
            seeds,
            first,
            totals.streams,
            totals.calls,
            totals.cuts,
            totals.errors,
            totals.retried,
            totals.hostile,
            totals.failed,
        },
    );
}
