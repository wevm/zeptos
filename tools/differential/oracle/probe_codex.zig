//! The calls of the codex, generic, grok and gemini harnesses that the engine makes, for the
//! differential calls. The parts that the Blood harnesses took over from src/engine.zig are copies of
//! its lines.
const std = @import("std");
const core = @import("core");
const probe = @import("probe.zig");

const codex = core.harness.codex;
const gemini = core.harness.gemini;
const generic = core.harness.generic;
const grok = core.harness.grok;
const chat = core.protocol.openai_chat;
const interactions = core.protocol.gemini_interactions;
const json = core.json;
const Files = []const core.attachments.Attachment;

const Kind = enum {
    body,
    head,
    prompt,
    steer,
    summary,
    request,
    hooks,
    stop,
    denied,
    hands,
    model,
    cut,
    effect,
    output_id,
    feedback,
    generic_body,
    generic_prompt,
    generic_hook,
    generic_denied,
    generic_holds,
    generic_feedback,
    generic_effect,
    grok_body,
    grok_prompt,
    grok_summary,
    grok_request,
    grok_effect,
    gemini_body,
    gemini_prompt,
    gemini_summary,
    gemini_request,
    gemini_notice,
    gemini_effect,
};

const Input = struct {
    options: std.json.Value = .null,
    history: []const []const u8 = &.{},
    files: Files = &.{},
    hands: []const codex.Hand = &.{},
    a: []const u8 = "",
    b: []const u8 = "",
    n: u32 = 0,
    yes: bool = false,
    also: bool = false,
    reopened: bool = false,
    times: u32 = 1,
};

/// What a prompt holds on the harnesses whose hooks the engine places.
const Around = struct {
    interrupted: bool = false,
    session_context: []const u8 = "",
    prompt_context: []const u8 = "",
};

comptime {
    probe.exportAll(Kind, Input, handle);
}

fn truth(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn handle(arena: std.mem.Allocator, kind: Kind, in: Input) anyerror!?[]const u8 {
    var size: usize = 256 << 10;
    for (in.history) |segment| size += segment.len + 64;
    size += 12 * (in.a.len + in.b.len);
    for (in.files) |file| size += file.data.len;
    var buffer: json.Out = .init(try arena.alloc(u8, size));
    const out = &buffer;
    const history = if (in.a.len == 0) in.history else try std.mem.concat(arena, []const u8, &.{ in.history, &.{in.a} });
    switch (kind) {
        .body => {
            const options = try codexOptions(arena, in);
            for (0..in.times) |_| {
                out.len = 0;
                try codex.writeBody(out, options, history);
                if (out.len == 1) return null;
            }
        },
        .head => {
            const options = try codexOptions(arena, in);
            try out.raw("POST /responses\n");
            try codex.writeHeaders(out, options);
            if (options.summary) |s| if (s.remote) try out.raw("x-codex-beta-features: remote_compaction_v2\n");
            try out.raw("\n");
        },
        .prompt => try codex.writePrompt(out, try codexOptions(arena, in), in.n, in.a, in.files, in.yes),
        .steer => try codex.writeSteer(out, try codexOptions(arena, in), in.n, in.a, in.files),
        .summary => {
            const kept = try keptPrompts(arena, in.history, codex.keptPromptTokens(in.yes), codex.keptPrompt);
            try codex.writeSummary(out, try codexOptions(arena, in), in.n, kept, in.yes, in.a, in.b);
        },
        .request => try codex.writeSummaryRequest(out, in.yes),
        .hooks => {
            const options = try codexOptions(arena, in);
            var it = codex.hookParts(in.a);
            var n: u32 = 3;
            while (it.next()) |part| {
                if (n > 3) try out.byte(',');
                try codex.writeHookMessage(out, options, in.n, &n, if (in.yes) .stop else .context, part);
            }
        },
        .stop => try codex.writeHookText(out, .stop, in.a),
        .denied => return try codex.deniedText(arena, in.a, in.b),
        .hands => try codex.writeHands(out, in.hands),
        .model => {
            const known = codex.known(in.a);
            const hash = codex.compHash(in.a) orelse "null";
            const effort = if (known) |k| k.effort else "low";
            return if (known) |k|
                try arena.print("{s} {} {s} {s}", .{ k.name, k.lite, effort, hash })
            else
                try arena.print("null {s} {s}", .{ effort, hash });
        },
        .cut => {
            const text = try arena.alloc(u8, in.b.len * in.n);
            for (0..in.n) |i| @memcpy(text[i * in.b.len ..][0..in.b.len], in.b);
            const cut = codex.historyCut(in.a, text) orelse return null;
            return try arena.print("{d} {d} {d} {}", .{ cut.head, cut.tail, cut.removed, cut.chars });
        },
        .effect => return nameOf(codex.toolInfo(in.a, in.yes, in.also)),
        .output_id => try codex.writeOutputId(out, if (in.yes) "fco_" else "ctco_", in.a, in.n, 7),
        .feedback => return truth(isStop(in.a, codex.stop_marker)),

        .generic_body => try generic.writeBody(out, try optionsOf(generic.Options, arena, in), history),
        .generic_prompt => {
            const frame = [2][]const u8{ "{\"role\":\"user\",\"content\":\"", "\"}" };
            const around = try optionsOf(Around, arena, in);
            if (around.interrupted) {
                try chat.writeTextMessage(out, .user, generic.interrupted_text);
                try out.byte(',');
            }
            try writeBefore(out, around, frame);
            try chat.writeUserMessage(out, in.a, in.files);
            try writeAfter(out, around, frame);
        },
        .generic_hook => try generic.writeHookText(out, if (in.yes) .stop else .context, in.a),
        .generic_denied => return try generic.deniedText(arena, in.a, in.b),
        .generic_holds => return truth(holds(in.history, in.a)),
        .generic_feedback => return truth(isStop(in.a, generic.stop_marker)),
        .generic_effect => return nameOf(generic.toolInfo(in.a)),

        .grok_body => {
            var options = try optionsOf(grok.Options, arena, in);
            options.summary = in.yes;
            try out.raw(grok.head);
            try grok.writeBody(out, options, history);
        },
        .grok_prompt => {
            const frame = [2][]const u8{ grok.user_head, "\"}]}" };
            const around = try optionsOf(Around, arena, in);
            if (around.interrupted) {
                try grok.writeUser(out, generic.interrupted_text, &.{});
                try out.byte(',');
            }
            try writeBefore(out, around, frame);
            try grok.writePrompt(out, try optionsOf(grok.Options, arena, in), in.a, in.files, in.yes);
            try writeAfter(out, around, frame);
        },
        .grok_summary => {
            const kept = try keptPrompts(arena, in.history, grok.kept_prompt_tokens, grok.keptPrompt);
            try grok.writeSummary(out, try optionsOf(grok.Options, arena, in), kept, in.a);
        },
        .grok_request => try grok.writeSummaryRequest(out),
        .grok_effect => {
            const tool = grok.workspaceTool(in.a);
            const effect = nameOf(grok.toolInfo(tool orelse in.a)) orelse return null;
            return try std.mem.concat(arena, u8, &.{ effect, tool orelse "" });
        },

        .gemini_body => {
            var options = try optionsOf(gemini.Options, arena, in);
            options.summary = in.yes;
            try gemini.writeBody(out, options, history);
        },
        .gemini_prompt => {
            const frame = [2][]const u8{ interactions.user_head ++ "{\"type\":\"text\",\"text\":\"", "\"}]}" };
            const around = try optionsOf(Around, arena, in);
            if (around.interrupted) {
                try interactions.writeUserInput(out, generic.interrupted_text, &.{});
                try out.byte(',');
            }
            try writeBefore(out, around, frame);
            try interactions.writeUserInput(out, in.a, in.files);
            try writeAfter(out, around, frame);
        },
        .gemini_summary => {
            const kept = try keptPrompts(arena, in.history, codex.keptPromptTokens(false), gemini.keptPrompt);
            try gemini.writeSummary(out, kept, in.a);
        },
        .gemini_request => try gemini.writeSummaryRequest(out),
        .gemini_notice => try gemini.writeNotice(out, in.a),
        .gemini_effect => return try std.mem.concat(arena, u8, &.{
            truth(gemini.knownModel(in.a)), nameOf(gemini.toolInfo(in.a)) orelse "",
        }),
    }
    return out.written();
}

fn optionsOf(comptime T: type, arena: std.mem.Allocator, in: Input) !T {
    return std.json.parseFromValueLeaky(T, arena, in.options, .{ .ignore_unknown_fields = true });
}

fn codexOptions(arena: std.mem.Allocator, in: Input) !codex.Options {
    var options = try optionsOf(codex.Options, arena, in);
    options.known = codex.known(options.model);
    if (in.reopened) options.sent = codex.sentRules(in.history);
    return options;
}

fn nameOf(info: ?core.harness.claude.ToolInfo) ?[]const u8 {
    const i = info orelse return null;
    std.debug.assert(!i.gated);
    return @tagName(i.effect);
}

/// `Engine.writeHookMessages` of src/engine.zig.
fn writeMessages(out: *json.Out, parts: []const u8, frame: [2][]const u8) json.Error!void {
    var it = codex.hookParts(parts);
    var n: u32 = 0;
    while (it.next()) |part| {
        if (n > 0) try out.byte(',');
        try out.raw(frame[0]);
        try out.raw(part);
        try out.raw(frame[1]);
        n += 1;
    }
}

fn writeBefore(out: *json.Out, around: Around, frame: [2][]const u8) json.Error!void {
    if (around.session_context.len == 0) return;
    try writeMessages(out, around.session_context, frame);
    try out.byte(',');
}

fn writeAfter(out: *json.Out, around: Around, frame: [2][]const u8) json.Error!void {
    if (around.prompt_context.len == 0) return;
    try out.byte(',');
    try writeMessages(out, around.prompt_context, frame);
}

/// `Engine.holdsSessionText`.
fn holds(history: []const []const u8, part: []const u8) bool {
    for (history) |segment| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, segment, from, part)) |at| {
            if (std.mem.endsWith(u8, segment[0..at], "\":\"") and
                std.mem.startsWith(u8, segment[at + part.len ..], "\"}")) return true;
            from = at + 1;
        }
    }
    return false;
}

/// `Engine.isStopFeedback`.
fn isStop(segment: []const u8, marker: []const u8) bool {
    const at = std.mem.indexOf(u8, segment, marker) orelse return false;
    return std.mem.endsWith(u8, segment[0..at], "\":\"");
}

/// The prompts that `Engine.writeSummary` keeps.
fn keptPrompts(
    arena: std.mem.Allocator,
    history: []const []const u8,
    tokens_left: u64,
    comptime keeps: fn ([]const u8) bool,
) ![]const []const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var budget = tokens_left;
    var i = history.len;
    newest: while (i > 0) {
        i -= 1;
        var items: std.ArrayList([]const u8) = .empty;
        var at: u32 = 0;
        while (codex.nextItem(history[i], &at)) |item| if (keeps(item)) try items.append(arena, item);
        var k = items.items.len;
        while (k > 0) {
            k -= 1;
            const tokens = estimateTokens(items.items[k]);
            if (tokens > budget) break :newest;
            budget -= tokens;
            try kept.append(arena, items.items[k]);
        }
    }
    std.mem.reverse([]const u8, kept.items);
    return kept.items;
}

fn estimateTokens(bytes: []const u8) u64 {
    var tokens: u64 = 0;
    var units: u64 = 0;
    var rest = bytes;
    while (std.mem.find(u8, rest, "\"base64\",\"media_type\":\"")) |at| {
        const data = std.mem.findPos(u8, rest, at, "\"data\":\"") orelse break;
        const start = data + "\"data\":\"".len;
        const end = std.mem.findScalarPos(u8, rest, start, '"') orelse break;
        units += unitsOf(rest[0..start]);
        tokens += 2000;
        rest = rest[end..];
    }
    return tokens + (units + unitsOf(rest) + 3) / 4;
}

fn unitsOf(bytes: []const u8) u64 {
    var units: u64 = 0;
    for (bytes) |b| units += @as(u64, @intFromBool(b & 0xc0 != 0x80)) + @intFromBool(b >= 0xf0);
    return units;
}
