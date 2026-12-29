//! One assistant reply, assembled from the Messages reducer's outputs into the bytes that go
//! into history: the content blocks as JSON (text, thinking with its signature, redacted
//! thinking, tool_use), the escaped text ranges for `assistant.message`, and the tool calls.
//! Then, once the calls have run, the user message of `tool_result` blocks in call order.
//!
//! Text is escaped once, as it arrives, and every later use splices the escaped bytes. The
//! buffers are kept across replies, so a reply no longer than an earlier one allocates nothing.
//! Shapes follow the reviewed golden `tests/golden/claude-direct-bash`:
//! `{"type":"tool_result","tool_use_id":...,"content":"...","is_error":false}`, where `is_error`
//! is present on an error and on every Bash result, and absent otherwise.
const std = @import("std");
const core = @import("core");
const families = @import("families");
const json = core.json;
const messages = core.protocol.anthropic_messages;
const responses = core.protocol.openai_responses;
const chat = core.protocol.openai_chat;

pub const Range = struct {
    start: u32,
    end: u32,

    pub fn of(self: Range, bytes: []const u8) []const u8 {
        return bytes[self.start..self.end];
    }
};

pub const Call = struct {
    /// Escaped, inside `content`. A Responses call's `call_id`.
    id: Range,
    name: Range,
    /// The raw input JSON object, inside `content`. A Responses call's `arguments`, escaped
    /// inside their string, which `inputOf` reads back.
    input: Range,
    /// The host operation running or permitting it, or 0.
    op: u64 = 0,
    /// The result text, escaped, inside `results`.
    result: Range = .{ .start = 0, .end = 0 },
    /// The call failed, was denied, or was interrupted.
    is_error: bool = false,
    /// Its journal step, once begun: it acts or replays once the journal lets it.
    step: ?u32 = null,
    /// A call the engine answers itself on its next `poll`: `StructuredOutput`, a malformed one, or
    /// one to a tool that a plain session never offered.
    local: bool = false,
    /// A Responses call whose arguments are not one JSON value, or another protocol's call whose
    /// input is not a JSON object, which `closeInput` wrote as `{}`.
    malformed: bool = false,
    /// The result is a JSON value, a Code Mode `exec` call's output, not escaped text.
    raw: bool = false,
    /// The tool the call names, inside `keys`, when it differs from `name`: a namespaced
    /// Responses call's host tool. `toolName` reads it.
    key: ?Range = null,
};

/// Reads a journal payload: little-endian integers and fields of a u32 length and its bytes.
/// Every read checks its bounds, since a payload comes from a store outside the process.
pub const Reader = struct {
    bytes: []const u8,
    /// At most `bytes.len`, and every read refuses a payload of 4 GiB or more, so it fits a u32.
    at: u32 = 0,

    pub fn int(r: *Reader, comptime T: type) error{Corrupt}!T {
        const n = @sizeOf(T);
        // The engine writes no record of 4 GiB, so a larger payload is not its own.
        if (r.bytes.len > std.math.maxInt(u32)) return error.Corrupt;
        std.debug.assert(r.at <= r.bytes.len);
        if (r.bytes.len - r.at < n) return error.Corrupt;
        defer r.at += n;
        return std.mem.readInt(T, r.bytes[r.at..][0..n], .little);
    }

    pub fn field(r: *Reader) error{Corrupt}![]const u8 {
        const n = try r.int(u32);
        std.debug.assert(r.at <= r.bytes.len);
        if (r.bytes.len - r.at < n) return error.Corrupt;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }
};

/// Whether escaped text holds only white space, as JavaScript's `trim` reads it.
fn blank(text: []const u8) bool {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    const spaces = [_][]const u8{
        " ",        "\\n",      "\\r",      "\\t",      "\\f",      "\\u000b",
        "\u{a0}",   "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}",
        "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}",
        "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}", "\u{3000}",
        "\u{feff}",
    };
    var rest = text;
    while (rest.len > 0) {
        const len = for (spaces) |space| {
            if (std.mem.startsWith(u8, rest, space)) break space.len;
        } else return false;
        std.debug.assert(len > 0);
        rest = rest[len..];
    }
    return true;
}

pub const Error = error{ OutOfMemory, TooLarge, TooManyCalls, InvalidStream };

const Block = enum {
    none,
    text,
    thinking,
    thinking_signature,
    tool_use,
    message,
    function_call,
    custom_tool_call,
    /// The steps of an Interactions reply (`acceptStep`).
    thought_step,
    output_step,
    function_step,
};

/// The Messages result of a tool call that failed without a text. The API answers 400 to an empty
/// error, on every later request of the session too. zeptos's own.
const empty_error_text = "This tool call ended with an error and no message. Check what it did " ++
    "before you run it again.";

pub const Reply = struct {
    gpa: std.mem.Allocator,
    /// The most bytes of the reply's content.
    max_bytes: u32,
    /// The most bytes of its calls' results together.
    max_result_bytes: u32,
    max_calls: u16,
    /// The content blocks, comma separated, without the enclosing array. A Chat Completions
    /// reply's echo follows them, from its `chat.echo_mark`.
    content: std.ArrayList(u8) = .empty,
    texts: std.ArrayList(Range) = .empty,
    calls: std.ArrayList(Call) = .empty,
    results: std.ArrayList(u8) = .empty,
    /// The calls' `key` names.
    keys: std.ArrayList(u8) = .empty,
    block: Block = .none,
    blocks: u32 = 0,
    input_start: u32 = 0,
    /// Drops a text block that holds only white space, which the Messages API streams and then
    /// refuses in a later request's history.
    drop_blank: bool = false,
    /// Where the open block starts in `content`, before its comma.
    block_start: u32 = 0,
    /// The open Responses function call's `call_id`, written after its arguments.
    call_id: std.ArrayList(u8) = .empty,
    /// The open Interactions step's signature, written after its summary or arguments.
    signature: std.ArrayList(u8) = .empty,
    /// The open Interactions step has a text part open.
    text_open: bool = false,
    /// The provider and model that write an Interactions reply. Its thoughts and signatures go
    /// back only to them (`openStep`).
    writer: chat.Tag = @splat('0'),

    pub fn deinit(self: *Reply) void {
        self.content.deinit(self.gpa);
        self.texts.deinit(self.gpa);
        self.calls.deinit(self.gpa);
        self.results.deinit(self.gpa);
        self.keys.deinit(self.gpa);
        self.call_id.deinit(self.gpa);
        self.signature.deinit(self.gpa);
    }

    pub fn reset(self: *Reply) void {
        self.content.clearRetainingCapacity();
        self.texts.clearRetainingCapacity();
        self.calls.clearRetainingCapacity();
        self.results.clearRetainingCapacity();
        self.keys.clearRetainingCapacity();
        self.signature.clearRetainingCapacity();
        self.text_open = false;
        self.block = .none;
        self.blocks = 0;
    }

    pub fn empty(self: *const Reply) bool {
        return self.blocks == 0;
    }

    /// Feeds one reducer output. Returns the escaped bytes a text output added, for the
    /// `assistant.delta` event, or null.
    pub fn accept(self: *Reply, output: messages.Output) Error!?[]const u8 {
        switch (output) {
            .text => |t| {
                if (t.text.len == 0) return null;
                if (self.block != .text) {
                    try self.close();
                    try self.open("{\"type\":\"text\",\"text\":\"");
                    self.block = .text;
                    try self.texts.append(self.gpa, .{ .start = self.len(), .end = self.len() });
                }
                const before = self.len();
                try self.escaped(t.text);
                self.texts.items[self.texts.items.len - 1].end = self.len();
                return self.content.items[before..];
            },
            .thinking => |t| {
                if (self.block != .thinking) {
                    try self.close();
                    try self.open("{\"type\":\"thinking\",\"thinking\":\"");
                    self.block = .thinking;
                }
                try self.escaped(t.text);
            },
            .signature => |s| {
                if (self.block != .thinking and self.block != .thinking_signature) {
                    try self.close();
                    try self.open("{\"type\":\"thinking\",\"thinking\":\"");
                    self.block = .thinking;
                }
                if (self.block == .thinking) {
                    try self.raw("\",\"signature\":\"");
                    self.block = .thinking_signature;
                }
                try self.escaped(s.signature);
            },
            .redacted_thinking => |r| {
                try self.close();
                try self.open("{\"type\":\"redacted_thinking\",\"data\":");
                try self.string(r.data);
                try self.raw("}");
            },
            .tool_start => |t| {
                try self.close();
                if (self.calls.items.len == self.max_calls) return error.TooManyCalls;
                try self.open("{\"type\":\"tool_use\",\"id\":\"");
                const id_start = self.len();
                try self.escaped(t.id);
                const id_end = self.len();
                try self.raw("\",\"name\":\"");
                const name_start = self.len();
                try self.escaped(t.name);
                const name_end = self.len();
                try self.raw("\",\"input\":");
                self.input_start = self.len();
                try self.calls.append(
                    self.gpa,
                    .{
                        .id = .{ .start = id_start, .end = id_end },
                        .name = .{ .start = name_start, .end = name_end },
                        .input = undefined,
                    },
                );
                self.block = .tool_use;
            },
            .tool_input => |t| {
                if (self.block != .tool_use) return error.InvalidStream;
                try self.raw(t.partial_json);
            },
            .block_stop => try self.close(),
            // The engine takes a server summary itself, and it never joins a reply.
            .none, .finished, .failed, .compaction => {},
        }
        return null;
    }

    /// Closes the open block. A reply cut off mid-block is closed the same way.
    pub fn close(self: *Reply) Error!void {
        switch (self.block) {
            .none => {},
            .text => if (self.drop_blank and blank(self.texts.getLast().of(self.content.items))) {
                std.debug.assert(self.blocks > 0);
                std.debug.assert(self.block_start < self.len());
                self.content.items.len = self.block_start;
                self.blocks -= 1;
                _ = self.texts.pop();
            } else try self.raw("\"}"),
            .thinking => try self.raw("\",\"signature\":\"\"}"),
            .thinking_signature => try self.raw("\"}"),
            .tool_use => {
                try self.closeInput();
                try self.raw("}");
            },
            // Only `acceptStep` opens these, which no other build links.
            .thought_step, .output_step, .function_step => if (comptime families.gemini)
                try self.closeStep()
            else
                unreachable,
            // A Responses item cut off by `response.incomplete` closes with what streamed.
            .message, .function_call, .custom_tool_call => _ = try self.acceptResponses(
                .{ .item_done = .{ .index = 0, .rest = "" } },
            ),
        }
        self.block = .none;
    }

    /// Ends the open call's input.
    fn closeInput(self: *Reply) Error!void {
        std.debug.assert(self.calls.items.len > 0);
        // A tool with no input streams no delta: its input is the empty object.
        if (self.len() == self.input_start) try self.raw("{}");
        // The input goes back compact, as a JSON writer prints the parsed value, so
        // whitespace the model streamed between tokens goes.
        var end = self.input_start;
        var quoted = false;
        var escape = false;
        for (self.content.items[self.input_start..]) |c| {
            if (!quoted and std.ascii.isWhitespace(c)) continue;
            if (quoted) {
                if (escape) escape = false else if (c == '\\') escape =
                    true else if (c == '"') quoted = false;
            } else if (c == '"') quoted = true;
            self.content.items[end] = c;
            end += 1;
        }
        self.content.items.len = end;
        const input = self.content.items[self.input_start..];
        const call = &self.calls.items[self.calls.items.len - 1];
        // The input goes into history as JSON, not text, so a reply cut off inside it
        // would break every later request.
        if (!std.mem.startsWith(u8, input, "{") or
            !try std.json.validate(self.gpa, input))
        {
            self.content.items.len = self.input_start;
            try self.raw("{}");
            call.malformed = true;
        }
        call.input = .{
            .start = self.input_start,
            .end = self.len(),
        };
        std.debug.assert(self.len() > self.input_start);
    }

    /// Opens an Interactions step. A thought lies between `chat.only_begin` and `chat.only_end`
    /// with its comma, so a request for another provider or model leaves both out. The comma of a
    /// step that follows only thoughts is the writer's alone too.
    fn openStep(self: *Reply, head: []const u8, thought: bool) Error!void {
        std.debug.assert(self.block == .none);
        std.debug.assert(head[0] == '{');
        // Each step but a thought has a text or a call.
        const shared = self.texts.items.len + self.calls.items.len > 0;
        const comma = self.blocks > 0;
        const own = thought or (comma and !shared);
        if (own) try self.beginOnly();
        if (comma) try self.raw(",");
        if (own and !thought) try self.raw(&.{chat.only_end});
        try self.raw(head);
        self.blocks += 1;
    }

    /// Starts bytes that only `writer` reads.
    fn beginOnly(self: *Reply) Error!void {
        try self.raw(&.{chat.only_begin});
        try self.raw(&self.writer);
    }

    /// Closes an Interactions step with the signature it came with, which only `writer` reads.
    fn closeStep(self: *Reply) Error!void {
        std.debug.assert(self.block != .none);
        const thought = self.block == .thought_step;
        // `texts` of an output step end where its text does.
        if (self.block == .function_step) try self.closeInput() else if (self.text_open)
            try self.raw("\"}]");
        if (self.signature.items.len > 0) {
            if (!thought) try self.beginOnly();
            try self.raw(",\"signature\":");
            try self.string(self.signature.items);
            if (!thought) try self.raw(&.{chat.only_end});
        }
        try self.raw("}");
        if (thought) try self.raw(&.{chat.only_end});
        self.signature.clearRetainingCapacity();
        self.text_open = false;
    }

    /// Feeds one Interactions reducer output, into the steps a stateless request sends back
    /// (`core.protocol.gemini_interactions`):
    /// `{"type":"thought","summary":[{"type":"text","text":...}],"signature":...}`,
    /// `{"type":"model_output","content":[{"type":"text","text":...}]}`, and
    /// `{"type":"function_call","id":...,"name":...,"arguments":{...},"signature":...}`, each
    /// without the members the model left out. The thoughts and signatures carry the tag of
    /// `writer`. The journal keeps these bytes, so a resumed session decides as the first one did
    /// who reads them. Returns the escaped text a text output added, or null.
    pub fn acceptStep(self: *Reply, output: messages.Output) Error!?[]const u8 {
        switch (output) {
            .thinking => |t| {
                if (self.block == .none) {
                    try self.openStep("{\"type\":\"thought\"", true);
                    self.block = .thought_step;
                }
                if (self.block != .thought_step) return error.InvalidStream;
                if (t.text.len == 0) return null;
                if (!self.text_open) {
                    try self.raw(",\"summary\":[{\"type\":\"text\",\"text\":\"");
                    self.text_open = true;
                }
                try self.escaped(t.text);
            },
            .text => |t| {
                // A step with no text sends none back.
                if (t.text.len == 0) return null;
                if (self.block == .none) try self.openOutput();
                if (self.block != .output_step) return error.InvalidStream;
                const before = self.len();
                try self.escaped(t.text);
                self.texts.items[self.texts.items.len - 1].end = self.len();
                return self.content.items[before..];
            },
            .signature => |s| {
                // Only an output step waits for its text to open.
                if (self.block == .none) try self.openOutput();
                std.debug.assert(self.signature.items.len == 0);
                if (s.signature.len > self.max_bytes) return error.TooLarge;
                try self.signature.appendSlice(self.gpa, s.signature);
            },
            .tool_start => |t| {
                if (self.block != .none) return error.InvalidStream;
                if (self.calls.items.len == self.max_calls) return error.TooManyCalls;
                try self.openStep("{\"type\":\"function_call\",\"id\":\"", false);
                const id_start = self.len();
                try self.escaped(t.id);
                const id_end = self.len();
                try self.raw("\",\"name\":\"");
                const name_start = self.len();
                try self.escaped(t.name);
                const name_end = self.len();
                try self.raw("\",\"arguments\":");
                self.input_start = self.len();
                try self.calls.append(self.gpa, .{
                    .id = .{ .start = id_start, .end = id_end },
                    .name = .{ .start = name_start, .end = name_end },
                    .input = undefined,
                });
                self.block = .function_step;
            },
            .tool_input => |t| {
                if (self.block != .function_step) return error.InvalidStream;
                try self.raw(t.partial_json);
            },
            .block_stop => try self.close(),
            .none, .finished, .failed => {},
            // The Interactions reducer makes neither.
            .redacted_thinking, .compaction => unreachable,
        }
        return null;
    }

    /// Opens an Interactions `model_output` step at its text.
    fn openOutput(self: *Reply) Error!void {
        std.debug.assert(self.block == .none);
        std.debug.assert(!self.text_open);
        try self.openStep(
            "{\"type\":\"model_output\",\"content\":[{\"type\":\"text\",\"text\":\"",
            false,
        );
        self.block = .output_step;
        self.text_open = true;
        try self.texts.append(self.gpa, .{ .start = self.len(), .end = self.len() });
    }

    /// The `function_result` steps, one per call in call order, comma-joined.
    pub fn writeStepResults(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        std.debug.assert(self.calls.items.len > 0);
        for (self.calls.items, 0..) |call, i| {
            std.debug.assert(!call.raw);
            if (i > 0) try out.append(self.gpa, ',');
            try out.appendSlice(self.gpa, "{\"type\":\"function_result\",\"call_id\":\"");
            try out.appendSlice(self.gpa, call.id.of(self.content.items));
            try out.appendSlice(self.gpa, "\",\"name\":\"");
            try out.appendSlice(self.gpa, call.name.of(self.content.items));
            try out.appendSlice(self.gpa, "\",\"result\":[{\"type\":\"text\",\"text\":\"");
            try out.appendSlice(self.gpa, call.result.of(self.results.items));
            try out.appendSlice(self.gpa, if (call.is_error) "\"}],\"is_error\":true}" else "\"}]}");
        }
    }

    /// Feeds one Responses reducer output, into output items as Codex CLI sends them back
    /// (`ResponseItem`, `tests/golden/codex-direct-exec`): a message
    /// `{"type":"message","id":...,"role":"assistant","content":[{"type":"output_text","text":...,
    /// "annotations":[]}],"status":"completed"}`, a function call
    /// `{"type":"function_call","id":...,
    /// "name":...,"arguments":"...","call_id":...,"status":"completed"}`, a custom tool call
    /// `{"type":"custom_tool_call","id":...,"status":"completed","call_id":...,"name":...,
    /// "input":"..."}` (`tests/golden/codex-known-apply-patch`), and a reasoning item
    /// `{"type":"reasoning","id":...,"summary":[{"type":"summary_text","text":...}],
    /// "encrypted_content":...}`. Returns the escaped text a text output added, or null.
    pub fn acceptResponses(self: *Reply, output: responses.Output) Error!?[]const u8 {
        switch (output) {
            .item_start => |item| switch (item.kind) {
                .message => {
                    try self.open("{\"type\":\"message\",\"id\":");
                    try self.string(item.id);
                    try self.raw(
                        ",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\"" ++
                            ":\"",
                    );
                    self.block = .message;
                    try self.texts.append(self.gpa, .{ .start = self.len(), .end = self.len() });
                },
                .function_call => {
                    if (self.block == .message) try self.endMessage();
                    if (self.calls.items.len == self.max_calls) return error.TooManyCalls;
                    try self.open("{\"type\":\"function_call\",\"id\":");
                    try self.string(item.id);
                    try self.raw(",\"name\":\"");
                    const name_start = self.len();
                    try self.escaped(item.name);
                    const name_end = self.len();
                    // Codex CLI writes a namespaced call's `namespace` right after its name, where
                    // `namespaceOf` reads it back, also from a reply the journal restores.
                    if (item.namespace.len > 0) {
                        try self.raw("\",\"namespace\":\"");
                        try self.escaped(item.namespace);
                    }
                    try self.raw("\",\"arguments\":\"");
                    self.input_start = self.len();
                    self.call_id.clearRetainingCapacity();
                    try self.call_id.appendSlice(self.gpa, item.call_id);
                    try self.calls.append(
                        self.gpa,
                        .{
                            .id = undefined,
                            .name = .{ .start = name_start, .end = name_end },
                            .input = undefined,
                        },
                    );
                    self.block = .function_call;
                },
                // Codex CLI's field order for a custom tool call: the call id is known at the
                // start, so only the input is left open.
                .custom_tool_call => {
                    if (self.block == .message) try self.endMessage();
                    if (self.calls.items.len == self.max_calls) return error.TooManyCalls;
                    try self.open("{\"type\":\"custom_tool_call\",\"id\":");
                    try self.string(item.id);
                    try self.raw(",\"status\":\"completed\",\"call_id\":\"");
                    const id_start = self.len();
                    try self.escaped(item.call_id);
                    const id_end = self.len();
                    try self.raw("\",\"name\":\"");
                    const name_start = self.len();
                    try self.escaped(item.name);
                    const name_end = self.len();
                    try self.raw("\",\"input\":\"");
                    self.input_start = self.len();
                    try self.calls.append(
                        self.gpa,
                        .{
                            .id = .{ .start = id_start, .end = id_end },
                            .name = .{ .start = name_start, .end = name_end },
                            .input = undefined,
                        },
                    );
                    self.block = .custom_tool_call;
                },
                .reasoning => unreachable,
            },
            .text => |t| {
                if (self.block != .message) return error.InvalidStream;
                if (t.text.len == 0) return null;
                const before = self.len();
                try self.escaped(t.text);
                self.texts.items[self.texts.items.len - 1].end = self.len();
                return self.content.items[before..];
            },
            .arguments => |a| {
                if (self.block != .function_call and
                    self.block != .custom_tool_call) return error.InvalidStream;
                try self.escaped(a.delta);
            },
            .item_done => |d| switch (self.block) {
                .message => {
                    // Text that came only with the finished item is shown whole.
                    const before = self.len();
                    try self.escaped(d.rest);
                    const after = self.len();
                    self.texts.items[self.texts.items.len - 1].end = after;
                    try self.endMessage();
                    if (before != after) return self.content.items[before..after];
                },
                .function_call => {
                    try self.escaped(d.rest);
                    const call = &self.calls.items[self.calls.items.len - 1];
                    call.input = .{ .start = self.input_start, .end = self.len() };
                    try self.raw("\",\"call_id\":\"");
                    const id_start = self.len();
                    try self.escaped(self.call_id.items);
                    call.id = .{ .start = id_start, .end = self.len() };
                    try self.raw("\",\"status\":\"completed\"}");
                    self.block = .none;
                },
                .custom_tool_call => {
                    try self.escaped(d.rest);
                    self.calls.items[self.calls.items.len - 1].input = .{
                        .start = self.input_start,
                        .end = self.len(),
                    };
                    try self.raw("\"}");
                    self.block = .none;
                },
                else => return error.InvalidStream,
            },
            .reasoning => |r| {
                try self.open("{\"type\":\"reasoning\",\"id\":");
                try self.string(r.id);
                try self.raw(",\"summary\":[");
                for (r.summary, 0..) |part, i| {
                    try self.raw(
                        if (i > 0) ",{\"type\":\"summary_text\",\"text\":" else "{\"type\":\"summary_text\",\"text\":",
                    );
                    try self.string(part.value);
                    try self.raw("}");
                }
                try self.raw("]");
                // Codex CLI sends `content` back only when it holds a `reasoning_text` part
                // (`should_serialize_reasoning_content`, `codex-rs/protocol/src/models.rs`).
                if (r.content.len > 0) {
                    for (r.content, 0..) |part, i| {
                        try self.raw(if (i > 0) "," else ",\"content\":[");
                        try self.raw("{\"type\":\"reasoning_text\",\"text\":");
                        try self.string(part.value);
                        try self.raw("}");
                    }
                    try self.raw("]");
                }
                if (r.encrypted_content) |e| {
                    try self.raw(",\"encrypted_content\":");
                    try self.string(e);
                }
                try self.raw("}");
            },
            .none, .finished, .failed, .compaction => {},
        }
        return null;
    }

    /// Ends the open Responses message: its item is done, or a call opened inside it, as xAI's do.
    fn endMessage(self: *Reply) Error!void {
        std.debug.assert(self.block == .message);
        std.debug.assert(self.texts.items.len > 0);
        try self.raw("\",\"annotations\":[]}],\"status\":\"completed\"}");
        self.block = .none;
    }

    /// A Responses call's arguments as the JSON text the model wrote, unescaped into `out`, and
    /// `{}` for empty arguments, so a tool reads an object as it does from Messages.
    pub fn inputOf(
        self: *const Reply,
        call: Call,
        out: *std.ArrayList(u8),
    ) error{ OutOfMemory, InvalidStream }!void {
        const escaped_input = call.input.of(self.content.items);
        if (escaped_input.len == 0) return out.appendSlice(self.gpa, "{}");
        try out.ensureUnusedCapacity(self.gpa, escaped_input.len);
        // The input is a `Range` of content, whose u32 bounds keep `i` within a u32.
        var i: u32 = 0;
        while (i < escaped_input.len) : (i += 1) {
            const c = escaped_input[i];
            if (c != '\\') {
                out.appendAssumeCapacity(c);
                continue;
            }
            // `json.Out.escaped` wrote every escape, so each is one of its forms.
            i += 1;
            if (i == escaped_input.len) return error.InvalidStream;
            switch (escaped_input[i]) {
                '"', '\\', '/' => |e| out.appendAssumeCapacity(e),
                'n' => out.appendAssumeCapacity('\n'),
                'r' => out.appendAssumeCapacity('\r'),
                't' => out.appendAssumeCapacity('\t'),
                'b' => out.appendAssumeCapacity(8),
                'f' => out.appendAssumeCapacity(12),
                'u' => {
                    if (escaped_input.len - i < 5) return error.InvalidStream;
                    const unit = std.fmt.parseInt(
                        u8,
                        escaped_input[i + 1 .. i + 5],
                        16,
                    ) catch return error.InvalidStream;
                    out.appendAssumeCapacity(unit);
                    i += 4;
                },
                else => return error.InvalidStream,
            }
        }
    }

    /// The Responses `function_call_output` items, one per call in call order, comma-joined:
    /// `{"type":"function_call_output","id":...,"call_id":...,"output":...}`, with
    /// `custom_tool_call_output` and a `ctco_` id for a freeform call. An empty `session_id` is
    /// the grok harness, whose outputs carry no id and whose catalog holds no freeform tool.
    pub fn writeOutputs(
        self: *const Reply,
        out: *std.ArrayList(u8),
        session_id: []const u8,
        segment: u32,
    ) error{OutOfMemory}!void {
        for (self.calls.items, 0..) |call, i| {
            if (i > 0) try out.append(self.gpa, ',');
            // A freeform call answers with `custom_tool_call_output` (`ResponseItem`), and in Code
            // Mode an `exec` call's output is a string or an item array. The grok harness has none.
            const custom = session_id.len > 0 and self.isFreeform(call);
            try out.appendSlice(
                self.gpa,
                if (custom) "{\"type\":\"custom_tool_call_output\"" else "{\"type\":\"function_call_output\"",
            );
            if (session_id.len > 0) {
                try out.ensureUnusedCapacity(self.gpa, session_id.len * 6 + 56);
                var id: json.Out = .{
                    .buffer = out.allocatedSlice(),
                    .len = @intCast(out.items.len),
                };
                id.raw(",\"id\":") catch unreachable;
                core.harness.codex.writeOutputId(
                    &id,
                    if (custom) "ctco_" else "fco_",
                    session_id,
                    segment,
                    i,
                ) catch unreachable;
                out.items.len = id.len;
            }
            try out.appendSlice(self.gpa, ",\"call_id\":\"");
            try out.appendSlice(self.gpa, call.id.of(self.content.items));
            if (call.raw) {
                try out.appendSlice(self.gpa, "\",\"output\":");
                try out.appendSlice(self.gpa, call.result.of(self.results.items));
                try out.append(self.gpa, '}');
                continue;
            }
            try out.appendSlice(self.gpa, "\",\"output\":\"");
            try out.appendSlice(self.gpa, call.result.of(self.results.items));
            try out.appendSlice(self.gpa, "\"}");
        }
    }

    /// The reply's Responses output items, comma-joined, for history.
    pub fn writeItems(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        try out.appendSlice(self.gpa, self.content.items);
    }

    /// The reply's Interactions steps, comma-joined, for history. `chat.writeSegment` leaves the
    /// thoughts and signatures out for a reader that did not write them.
    pub fn writeSteps(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        std.debug.assert(!self.empty());
        try out.append(self.gpa, chat.echo_mark);
        try out.appendSlice(self.gpa, self.content.items);
    }

    /// `{"role":"assistant","content":[...]}`.
    pub fn writeMessage(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        try out.appendSlice(self.gpa, "{\"role\":\"assistant\",\"content\":[");
        try out.appendSlice(self.gpa, self.content.items);
        try out.appendSlice(self.gpa, "]}");
    }

    /// Whether the reply has text or tool calls, which a Chat Completions assistant message needs.
    /// A reply with neither, such as one of reasoning alone, sends no assistant message.
    pub fn hasChatMessage(self: *const Reply) bool {
        return self.texts.items.len > 0 or self.calls.items.len > 0;
    }

    /// Keeps what a Chat Completions reply's provider wants back beside its text and calls,
    /// after the content of a closed reply. `tag` names the provider and the model that wrote it.
    pub fn setEcho(self: *Reply, reducer: *const chat.Reducer, tag: chat.Tag) Error!void {
        std.debug.assert(self.block == .none);
        std.debug.assert(chat.Echo.read(self.content.items) == null);
        // The echo is about the log's size. A member that arrived late is escaped only now and may
        // take six times its bytes, so a full buffer doubles up to the reply's cap.
        var size: usize = reducer.log_len + tag.len + 256;
        while (true) : (size *= 2) {
            try self.content.ensureUnusedCapacity(self.gpa, size);
            var out: json.Out = .{ .buffer = self.content.allocatedSlice(), .len = self.len() };
            reducer.writeEcho(&out, tag) catch |err| switch (err) {
                error.Full => if (size > self.max_bytes) return error.TooLarge else continue,
            };
            if (out.len > self.max_bytes) return error.TooLarge;
            self.content.items.len = out.len;
            return;
        }
    }

    /// The reply as a Chat Completions assistant message: `content` is the text blocks joined, or
    /// null without text, and each call's `arguments` is its input as a string. Reasoning and
    /// signatures go back to the provider and model that wrote them in the fields they came in,
    /// and `chat.writeSegment` leaves them out for any other.
    pub fn writeChatMessage(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        std.debug.assert(self.hasChatMessage());
        const gpa = self.gpa;
        var echo = chat.Echo.read(self.content.items);
        if (echo != null) try out.append(gpa, chat.echo_mark);
        try out.appendSlice(gpa, "{\"role\":\"assistant\",\"content\":");
        const parts = if (echo) |e| e.field == .content else false;
        if (parts) {
            const head = "[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"";
            try self.writeThinking(out, &echo.?, head, "\"}]},{\"type\":\"text\",\"text\":");
        }
        if (self.texts.items.len == 0) {
            try out.appendSlice(gpa, if (parts) "\"\"" else "null");
        } else {
            try out.append(gpa, '"');
            for (self.texts.items) |range| try out.appendSlice(gpa, range.of(self.content.items));
            try out.append(gpa, '"');
        }
        if (echo) |*e| {
            switch (e.field) {
                .none => {},
                .content => try e.only(gpa, out, "}]"),
                .reasoning => try self.writeThinking(out, e, ",\"reasoning\":\"", "\""),
                .reasoning_content => try self.writeThinking(
                    out,
                    e,
                    ",\"reasoning_content\":\"",
                    "\"",
                ),
            }
            if (e.message.len > 0) try e.only(gpa, out, e.message);
        }
        if (self.calls.items.len > 0) {
            try out.appendSlice(gpa, ",\"tool_calls\":[");
            for (self.calls.items, 0..) |call, i| {
                try out.appendSlice(gpa, if (i > 0) ",{\"id\":\"" else "{\"id\":\"");
                try out.appendSlice(gpa, call.id.of(self.content.items));
                try out.appendSlice(gpa, "\",\"type\":\"function\",\"function\":{\"name\":\"");
                try out.appendSlice(gpa, call.name.of(self.content.items));
                try out.appendSlice(gpa, "\",\"arguments\":");
                const input = call.input.of(self.content.items);
                try out.ensureUnusedCapacity(gpa, input.len * 6 + 2);
                var arguments: json.Out = .{
                    .buffer = out.allocatedSlice(),
                    .len = @intCast(out.items.len),
                };
                arguments.string(input) catch unreachable;
                out.items.len = arguments.len;
                try out.append(gpa, '}');
                if (echo) |*e| {
                    const members = e.next();
                    if (members.len > 0) try e.only(gpa, out, members);
                }
                try out.append(gpa, '}');
            }
            try out.append(gpa, ']');
        }
        try out.append(gpa, '}');
    }

    /// Writes `head`, the text of the reply's thinking blocks, and `tail` for the provider and
    /// model of `echo` alone.
    fn writeThinking(
        self: *const Reply,
        out: *std.ArrayList(u8),
        echo: *const chat.Echo,
        head: []const u8,
        tail: []const u8,
    ) error{OutOfMemory}!void {
        std.debug.assert(echo.field != .none);
        // The Chat Completions reducer emits every call after the text, and a call's input is raw
        // JSON that could spell a block, as a member of the echo is, so the search ends at the
        // first call, or at the echo.
        const calls = self.calls.items;
        const end = if (calls.len > 0)
            calls[0].id.start
        else
            std.mem.lastIndexOfScalar(u8, self.content.items, chat.echo_mark).?;
        const blocks = self.content.items[0..end];
        const block_head = "{\"type\":\"thinking\",\"thinking\":\"";
        const block_tail = "\",\"signature\":\"";
        try out.append(self.gpa, chat.only_begin);
        try out.appendSlice(self.gpa, &echo.tag);
        try out.appendSlice(self.gpa, head);
        var rest = blocks;
        // A string inside a block has its quotes escaped, so neither marker occurs in one.
        while (std.mem.indexOf(u8, rest, block_head)) |at| {
            const block = rest[at + block_head.len ..];
            const size = std.mem.indexOf(u8, block, block_tail) orelse break;
            try out.appendSlice(self.gpa, block[0..size]);
            rest = block[size..];
        }
        std.debug.assert(rest.len <= blocks.len);
        try out.appendSlice(self.gpa, tail);
        try out.append(self.gpa, chat.only_end);
    }

    /// One Chat Completions `tool` message per call, in call order, comma-joined:
    /// `{"role":"tool","content":...,"tool_call_id":...}`.
    pub fn writeToolMessages(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        for (self.calls.items, 0..) |call, i| {
            try out.appendSlice(
                self.gpa,
                if (i > 0) ",{\"role\":\"tool\",\"content\":\"" else "{\"role\":\"tool\",\"conte" ++
                    "nt\":\"",
            );
            try out.appendSlice(self.gpa, call.result.of(self.results.items));
            try out.appendSlice(self.gpa, "\",\"tool_call_id\":\"");
            try out.appendSlice(self.gpa, call.id.of(self.content.items));
            try out.appendSlice(self.gpa, "\"}");
        }
    }

    /// The reply as a journal payload: its block count, text ranges, calls, then its content.
    pub fn writeStored(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        const words = 3 + 2 * self.texts.items.len + 6 * self.calls.items.len;
        try out.ensureUnusedCapacity(self.gpa, words * 4 + self.content.items.len);
        const put = struct {
            fn put(list: *std.ArrayList(u8), value: u32) void {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, value, .little);
                list.appendSliceAssumeCapacity(&bytes);
            }
        }.put;
        put(out, self.blocks);
        // Each text block is a `Range` of content with u32 bounds, so the count fits a u32.
        put(out, @intCast(self.texts.items.len));
        for (self.texts.items) |t| {
            put(out, t.start);
            put(out, t.end);
        }
        std.debug.assert(self.calls.items.len <= self.max_calls);
        put(out, @intCast(self.calls.items.len));
        for (self.calls.items) |c| for ([_]Range{ c.id, c.name, c.input }) |range| {
            put(out, range.start);
            put(out, range.end);
        };
        out.appendSliceAssumeCapacity(self.content.items);
    }

    /// Restores a reply `writeStored` wrote, as a closed reply with no results.
    pub fn readStored(self: *Reply, bytes: []const u8) error{ Corrupt, OutOfMemory }!void {
        self.reset();
        errdefer self.reset();
        var r: Reader = .{ .bytes = bytes };
        const blocks = try r.int(u32);
        const texts = try r.int(u32);
        if (texts > (bytes.len - r.at) / 8) return error.Corrupt;
        const text_at = r.at;
        r.at += texts * 8;
        const calls = try r.int(u32);
        if (calls > self.max_calls or calls > (bytes.len - r.at) / 24) return error.Corrupt;
        const call_at = r.at;
        const content = bytes[call_at + calls * 24 ..];
        if (content.len > self.max_bytes) return error.Corrupt;
        // The check above bounds the content by `max_bytes`, a u32.
        const bound: u32 = @intCast(content.len);
        try self.content.appendSlice(self.gpa, content);
        r = .{ .bytes = bytes, .at = text_at };
        for (0..texts) |_| try self.texts.append(self.gpa, try readRange(&r, bound));
        r.at = call_at;
        for (0..calls) |_| try self.calls.append(self.gpa, .{
            .id = try readRange(&r, bound),
            .name = try readRange(&r, bound),
            .input = try readRange(&r, bound),
        });
        self.blocks = blocks;
    }

    fn readRange(r: *Reader, bound: u32) error{Corrupt}!Range {
        const range: Range = .{ .start = try r.int(u32), .end = try r.int(u32) };
        if (range.start > range.end or range.end > bound) return error.Corrupt;
        return range;
    }

    /// Whether a Responses call is a `custom_tool_call`, whose input is text and not JSON
    /// arguments. `acceptResponses` writes that input right after the call's name, where this also
    /// finds it in a reply the journal restores.
    pub fn isFreeform(self: *const Reply, call: Call) bool {
        std.debug.assert(call.name.end <= self.content.items.len);
        return std.mem.startsWith(u8, self.content.items[call.name.end..], "\",\"input\":\"");
    }

    /// A Responses call's `namespace`, escaped, or empty. `acceptResponses` writes it right after
    /// the call's name.
    pub fn namespaceOf(self: *const Reply, call: Call) []const u8 {
        const marker = "\",\"namespace\":\"";
        const after = self.content.items[call.name.end..];
        if (!std.mem.startsWith(u8, after, marker)) return "";
        const value = after[marker.len..];
        // The value lies in content, which `Range`'s u32 bounds address.
        var at: u32 = 0;
        while (at < value.len and value[at] != '"') : (at += 1) {
            if (value[at] == '\\') at += 1;
        }
        std.debug.assert(at <= value.len);
        return value[0..@min(at, value.len)];
    }

    /// Names the tool call `index` runs, `parts` joined, in place of its name.
    pub fn setKey(self: *Reply, index: u16, parts: []const []const u8) error{OutOfMemory}!void {
        std.debug.assert(index < self.calls.items.len);
        const start: u32 = @intCast(self.keys.items.len);
        for (parts) |part| try self.keys.appendSlice(self.gpa, part);
        self.calls.items[index].key = .{ .start = start, .end = @intCast(self.keys.items.len) };
        std.debug.assert(self.keys.items.len >= start);
    }

    /// The tool a call runs: its `key`, or else its name.
    pub fn toolName(self: *const Reply, call: Call) []const u8 {
        if (call.key) |key| return key.of(self.keys.items);
        return self.text(call.name);
    }

    pub fn text(self: *const Reply, range: Range) []const u8 {
        return range.of(self.content.items);
    }

    /// Stores the result text of call `index`, escaped. At most `max_result_bytes` across the reply.
    pub fn setResult(self: *Reply, index: u16, result: []const u8) Error!void {
        std.debug.assert(index < self.calls.items.len);
        const start: u32 = @intCast(self.results.items.len);
        try self.results.ensureUnusedCapacity(self.gpa, result.len * 6);
        var out: json.Out = .{
            .buffer = self.results.allocatedSlice(),
            .len = @intCast(self.results.items.len),
        };
        out.escaped(result) catch unreachable;
        if (out.len > self.max_result_bytes) return error.TooLarge;
        self.results.items.len = out.len;
        self.calls.items[index].result = .{ .start = start, .end = @intCast(out.len) };
        self.calls.items[index].raw = false;
    }

    /// Sets a call's result to the JSON value `value`, written as it is.
    pub fn setRaw(self: *Reply, index: u16, value: []const u8) Error!void {
        std.debug.assert(index < self.calls.items.len);
        const start: u32 = @intCast(self.results.items.len);
        if (start + value.len > self.max_result_bytes) return error.TooLarge;
        try self.results.appendSlice(self.gpa, value);
        self.calls.items[index].result = .{
            .start = start,
            .end = @intCast(self.results.items.len),
        };
        self.calls.items[index].raw = true;
    }

    /// `{"role":"user","content":[{"type":"tool_result",...},...]}`, one block per call in call
    /// order. A failed call whose tool gave no text reads `empty_error_text`, since the Messages API
    /// refuses an error without content.
    pub fn writeResults(self: *const Reply, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        try out.appendSlice(self.gpa, "{\"role\":\"user\",\"content\":[");
        for (self.calls.items, 0..) |call, i| {
            const err = call.is_error;
            const result = call.result.of(self.results.items);
            const silent = err and blank(if (call.raw) std.mem.trim(u8, result, "\"[]") else result);
            if (i > 0) try out.append(self.gpa, ',');
            try out.appendSlice(self.gpa, "{\"type\":\"tool_result\",\"tool_use_id\":\"");
            try out.appendSlice(self.gpa, call.id.of(self.content.items));
            if (silent) {
                try out.appendSlice(self.gpa, "\",\"content\":\"" ++ empty_error_text ++
                    "\",\"is_error\":true}");
                continue;
            }
            // A Code Mode `exec` or `wait` result is a JSON string or a block array.
            if (call.raw) {
                try out.appendSlice(self.gpa, "\",\"content\":");
                try out.appendSlice(self.gpa, result);
                try out.appendSlice(self.gpa, if (err) ",\"is_error\":true}" else "}");
                continue;
            }
            try out.appendSlice(self.gpa, "\",\"content\":\"");
            try out.appendSlice(self.gpa, result);
            const bash = std.mem.eql(u8, call.name.of(self.content.items), "Bash");
            try out.appendSlice(
                self.gpa,
                if (err) "\",\"is_error\":true}" else if (bash) "\",\"is_error\":false}" else "\"}",
            );
        }
        try out.appendSlice(self.gpa, "]}");
    }

    fn len(self: *const Reply) u32 {
        return @intCast(self.content.items.len);
    }

    fn open(self: *Reply, head: []const u8) Error!void {
        self.block_start = self.len();
        if (self.blocks > 0) try self.raw(",");
        self.blocks += 1;
        try self.raw(head);
    }

    fn raw(self: *Reply, bytes: []const u8) Error!void {
        if (self.content.items.len + bytes.len > self.max_bytes) return error.TooLarge;
        try self.content.appendSlice(self.gpa, bytes);
    }

    fn string(self: *Reply, bytes: []const u8) Error!void {
        try self.raw("\"");
        try self.escaped(bytes);
        try self.raw("\"");
    }

    fn escaped(self: *Reply, bytes: []const u8) Error!void {
        // Escaping grows text at most sixfold. The buffer doubles and is kept across replies.
        const need = self.content.items.len + bytes.len * 6;
        if (need > self.content.capacity) try self.content.ensureTotalCapacity(
            self.gpa,
            @max(need, self.content.capacity * 2, 4096),
        );
        var out: json.Out = .{
            .buffer = self.content.allocatedSlice(),
            .len = @intCast(self.content.items.len),
        };
        out.escaped(bytes) catch unreachable;
        if (out.len > self.max_bytes) return error.TooLarge;
        self.content.items.len = out.len;
    }
};

const testing = std.testing;

test "text, thinking with a signature, and a streamed tool call assemble into valid content" {
    var reply: Reply = .{ .gpa = testing.allocator, .max_bytes = 1 << 20, .max_result_bytes = 1 << 20, .max_calls = 4 };
    defer reply.deinit();
    const outputs = [_]messages.Output{
        .{ .thinking = .{ .index = 0, .text = "let me \"think\"" } },
        .{ .signature = .{ .index = 0, .signature = "sig" } },
        .{ .block_stop = 0 },
        .{ .text = .{ .index = 1, .text = "Run" } },
        .{ .text = .{ .index = 1, .text = "ning\n" } },
        .{ .block_stop = 1 },
        .{ .tool_start = .{ .index = 2, .id = "toolu_1", .name = "Bash" } },
        .{ .tool_input = .{ .index = 2, .partial_json = "{\"command\":" } },
        .{ .tool_input = .{ .index = 2, .partial_json = "\"ls\"}" } },
        .{ .block_stop = 2 },
        .{ .tool_start = .{ .index = 3, .id = "toolu_2", .name = "TaskStop" } },
        .{ .block_stop = 3 },
    };
    var deltas: std.ArrayList(u8) = .empty;
    defer deltas.deinit(testing.allocator);
    for (outputs) |o| if (try reply.accept(o)) |d| try deltas.appendSlice(testing.allocator, d);
    try testing.expectEqualStrings("Running\\n", deltas.items);
    try reply.setResult(0, "file\n");
    try reply.setResult(1, "no task");
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(testing.allocator);
    try reply.writeMessage(&message);
    try message.append(testing.allocator, ',');
    reply.calls.items[1].is_error = true;
    try reply.writeResults(&message);

    // Parse with std.json, an independent reader, and compare values.
    const WireBlock = struct { type: []const u8, text: ?[]const u8 = null, thinking: ?[]const u8 =
        null,
        signature: ?[]const u8 = null, id: ?[]const u8 = null, name: ?[]const u8 =
            null,
        input: ?std.json.Value = null, tool_use_id: ?[]const u8 = null, content: ?[]const u8 =
            null,
        is_error: ?bool = null };
    const Message = struct { role: []const u8, content: []const WireBlock };
    const wrapped = try std.mem.concat(testing.allocator, u8, &.{ "[", message.items, "]" });
    defer testing.allocator.free(wrapped);
    const parsed = try std.json.parseFromSlice([]const Message, testing.allocator, wrapped, .{});
    defer parsed.deinit();
    const assistant = parsed.value[0].content;
    try testing.expectEqualStrings("let me \"think\"", assistant[0].thinking.?);
    try testing.expectEqualStrings("sig", assistant[0].signature.?);
    try testing.expectEqualStrings("Running\n", assistant[1].text.?);
    try testing.expectEqualStrings("ls", assistant[2].input.?.object.get("command").?.string);
    try testing.expectEqual(@as(u32, 0), assistant[3].input.?.object.count());
    const results = parsed.value[1].content;
    try testing.expectEqualStrings("toolu_1", results[0].tool_use_id.?);
    try testing.expectEqualStrings("file\n", results[0].content.?);
    try testing.expectEqual(false, results[0].is_error.?);
    try testing.expectEqualStrings("toolu_2", results[1].tool_use_id.?);
    try testing.expectEqual(true, results[1].is_error.?);
    try testing.expectEqual(@as(u32, 2), reply.calls.items.len);

    // A successful result of any tool but Bash carries no `is_error` at all.
    reply.calls.items[1].is_error = false;
    message.clearRetainingCapacity();
    try reply.writeResults(&message);
    try testing.expectEqualStrings(
        \\{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"file\n","is_error":false},{"type":"tool_result","tool_use_id":"toolu_2","content":"no task"}]}
    , message.items);
}

test "the call limit and the byte limit are typed errors" {
    var reply: Reply = .{ .gpa = testing.allocator, .max_bytes = 64, .max_result_bytes = 64, .max_calls = 1 };
    defer reply.deinit();
    _ = try reply.accept(.{ .tool_start = .{ .index = 0, .id = "a", .name = "b" } });
    try testing.expectError(
        error.TooManyCalls,
        reply.accept(.{ .tool_start = .{ .index = 1, .id = "c", .name = "d" } }),
    );
    reply.reset();
    const big: [100]u8 = @splat('x');
    try testing.expectError(
        error.TooLarge,
        reply.accept(.{ .text = .{ .index = 0, .text = &big } }),
    );
}
