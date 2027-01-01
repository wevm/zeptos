//! The calls of src/core/harness/claude.zig that the engine makes, for the differential calls. The
//! head of a request and the text of a denied call are copies of the engine's own lines, which the
//! Blood harness holds.
const std = @import("std");
const core = @import("core");
const probe = @import("probe.zig");

const claude = core.harness.claude;
const json = core.json;

const Kind = enum { agents, body, compaction, defaults, denied, effect, enforcement, feedback, head, held, holds, hook, moved, nested, notices, prompt, steer, stop, summary, request };

const Input = struct {
    options: claude.Options,
    arch: []const u8 = "",
    history: []const []const u8 = &.{},
    files: []const core.attachments.Attachment = &.{},
    prompt: claude.Prompt = .later,
    shape: claude.AgentShape = .messages,
    hook: claude.HookText = .context,
    /// The texts of a call, by the letter that its Blood parameters take in order.
    a: []const u8 = "",
    b: []const u8 = "",
    c: []const u8 = "",
    yes: bool = false,
    also: bool = false,
    /// How often the body is written, for a measurement.
    times: u32 = 1,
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
    size += 12 * (in.a.len + in.b.len + in.c.len) + 2 * (in.options.system.len + in.options.instructions.len);
    for (in.files) |file| size += file.data.len;
    var out: json.Out = .init(try arena.alloc(u8, size));
    switch (kind) {
        .agents => {
            try out.raw(if (in.yes) "[" else "[{}");
            try claude.writeAgentTools(&out, in.options.relative_addressing, in.options.agent_fields, in.shape);
        },
        .nested => try claude.writeAgentNested(&out, in.options.relative_addressing, in.options.agent_fields),
        .body => for (0..in.times) |_| {
            out.len = 0;
            try claude.writeBody(&out, in.options, in.history);
            if (in.times > 1 and out.len == 1) return null;
        },
        .head => {
            if (in.options.plan) try writePlanHead(&out, in) else try out.raw(
                "POST /v1/messages\ncontent-type: application/json\naccept: " ++
                    "text/event-stream\nanthropic-version: 2023-06-01\n",
            );
            try out.raw("anthropic-beta: ");
            try out.raw(claude.betas(in.options));
            try out.raw("\n\n");
        },
        .prompt => try claude.writePrompt(&out, in.options, in.a, in.files, in.prompt),
        .steer => try claude.writeSteerContext(&out, in.a),
        .notices => try claude.writeRoundNotices(&out, in.a, in.history),
        .held => try claude.writeHeldNotice(&out, in.a),
        .hook => try claude.writeHookText(&out, in.hook, in.a, in.b, in.c),
        .denied => {
            const parts = claude.hook_texts.denied.parts;
            return try arena.print("{s}PreToolUse:{s}{s}{s}{s}", .{ parts[0], in.a, parts[1], in.b, parts[2] });
        },
        .stop => try claude.writeStopFeedback(&out, in.a),
        .feedback => return truth(claude.isStopFeedback(in.a)),
        .enforcement => return truth(claude.isEnforcement(in.a)),
        .holds => return truth(claude.holdsSessionText(in.history, in.a)),
        .moved => return truth(claude.environmentMoved(in.history, in.a, in.b)),
        .request => try claude.writeCompactInstructions(&out),
        .compaction => try claude.writeCompactionMessage(&out, in.a, in.b, in.yes, in.also),
        .summary => {
            var names: [64][]const u8 = undefined;
            const used = claude.toolsUsed(in.history, &names);
            const text = claude.compactSummary(in.a, try arena.alloc(u8, 2 * in.a.len + 16));
            try claude.writeSummaryMessage(&out, text, used, in.yes, in.also);
        },
        .defaults => return try arena.print("{} {d} {?d} {?s}", .{
            claude.knownModel(in.a), claude.defaultWindow(in.a), claude.defaultMaxTokens(in.a), claude.defaultEffort(in.a),
        }),
        .effect => {
            const info = claude.toolInfo(in.a, in.yes) orelse return null;
            std.debug.assert(!info.gated);
            return @tagName(info.effect);
        },
    }
    return out.written();
}

/// `Engine.writePlanHead` of src/engine.zig.
fn writePlanHead(out: *json.Out, in: Input) json.Error!void {
    try out.raw("POST /v1/messages?beta=true\ncontent-type: application/json\naccept: " ++
        "application/json\nanthropic-version: 2023-06-01\n" ++
        "user-agent: claude-cli/" ++ claude.claude_code_version ++ " (external, " ++
        "cli)\nx-app: cli\nx-stainless-lang: js\n" ++
        "x-stainless-runtime: node\nx-stainless-runtime-version: " ++
        "v26.3.0\nx-stainless-package-version: " ++ claude.claude_code_sdk_version ++ "\n" ++
        "x-stainless-retry-count: 0\nx-stainless-timeout: " ++
        "600\nanthropic-dangerous-direct-browser-access: true\nx-stainless-os: ");
    const os = [_][2][]const u8{
        .{ "darwin", "MacOS" },
        .{ "windows", "Windows" },
        .{ "win32", "Windows" },
        .{ "linux", "Linux" },
        .{ "freebsd", "FreeBSD" },
    };
    try writeNamed(out, in.options.env.platform, &os, "Other::");
    try out.raw("\nx-stainless-arch: ");
    const arch = [_][2][]const u8{
        .{ "amd64", "x64" },
        .{ "x64", "x64" },
        .{ "arm64", "arm64" },
        .{ "aarch64", "arm64" },
        .{ "386", "x86" },
        .{ "x86", "x86" },
        .{ "ia32", "x86" },
    };
    try writeNamed(out, in.arch, &arch, "other::");
    try out.raw("\nx-claude-code-session-id: ");
    try out.raw(in.options.session_id);
    try out.byte('\n');
}

fn writeNamed(
    out: *json.Out,
    value: []const u8,
    table: []const [2][]const u8,
    fallback: []const u8,
) json.Error!void {
    for (table) |entry| if (std.ascii.eqlIgnoreCase(entry[0], value)) return out.raw(entry[1]);
    try out.raw(fallback);
    for (value) |c| try out.byte(std.ascii.toLower(c));
}
