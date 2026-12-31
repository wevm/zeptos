//! The `generic` harness: Codex CLI's prompt and tool for a model it does not know, sent as a
//! Chat Completions request, for any model that is neither Claude nor a known Codex model. Pure:
//! it writes into a caller-owned `json.Out` and never allocates.
//!
//! The texts are the codex harness's, captured from Codex CLI at its `oracle.lock` pin
//! (`codex/README.md`), so both OpenAI-style harnesses give a model the same instructions:
//! - `codex.base_instructions`, the unknown-model prompt, as the first system message.
//! - `codex.permissions`, Codex's permission texts, as a system message.
//! - `codex.writeEnvironment`, Codex's `<environment_context>`, as a user message.
//! - `codex.catalog`, Codex's `exec_command`, as a Chat Completions function tool. The workspace
//!   runs it as it does for the codex harness (`src/workspace/codex.zig`).
//!
//! Codex CLI no longer sends Chat Completions, so this request shape is zeptos's own:
//! - The context goes in front of the history on every request, where Codex records it in the
//!   history once. Chat Completions has no developer role on every server, so the permissions go
//!   as a system message.
//! - The rules and skills go as system messages after the permissions, where Codex sends them as
//!   developer and user messages. Their texts come from `src/workspace/rules.zig`.
//! - Reasoning and signatures in history go back only to the provider and model that wrote them
//!   (`openai_chat.writeSegment`).
//! - In ask mode the approval line is left out, since the host asks before each call with an
//!   effect. Codex's own texts for that policy are not captured.
//! - With `agents`, zeptos's agent tools follow the catalog as functions
//!   (`claude.writeAgentTools`). Codex CLI's own multi-agent tools are not sent.
//! - No `tool_choice` and no `parallel_tool_calls` go out, so the server's defaults apply.
const std = @import("std");
const json = @import("../json.zig");
const chat = @import("../protocol/openai_chat.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");

pub const Environment = codex.Environment;

/// The user message before the prompt that follows a cancelled turn, which the generic, grok, and
/// gemini harnesses send. The text is zeptos's own, in the tag of Codex CLI's `TurnAborted`. Codex's
/// text tells of its commands and does not say that the task is over, and a model without a note
/// goes back to the cancelled task. The grok and gemini summaries keep it with the prompts, since
/// they keep the cancelled one too.
pub const interrupted_text = "<turn_aborted>\nThe previous turn was interrupted before it " ++
    "finished. Its task no longer applies unless a later message asks for it.\n</turn_aborted>";

/// What the host's hooks tell the model on the generic, grok, gemini, and plain harnesses. The texts
/// are zeptos's own. A `<system-reminder>` tells the host's words from the user's, and a summary and
/// a transcript leave such a message out.
pub const HookText = enum { context, stop };

/// The start of a stop's message, which a restart reads back (`stop_marker`).
const stop_head = "<system-reminder>\nThe application asks you to keep working before you end " ++
    "this turn:\n";

/// `stop_head` as a JSON string starts with it.
pub const stop_marker = codex.escapeLiteral(stop_head);

/// One hook text, escaped into `out` without quotes: a context, or a stop's reason.
pub fn writeHookText(
    out: *json.Out,
    text: HookText,
    value: []const u8,
) json.Error!void {
    try out.escaped(if (text == .stop)
        stop_head
    else
        "<system-reminder>\nThe application adds this context:\n");
    try out.escaped(value);
    try out.escaped("\n</system-reminder>");
}

/// The result of a call to `tool` that a hook denied, as text.
pub fn deniedText(
    gpa: std.mem.Allocator,
    tool: []const u8,
    reason: []const u8,
) error{OutOfMemory}![]u8 {
    std.debug.assert(tool.len > 0);
    return gpa.print("The application blocked this {s} call: {s}", .{ tool, reason });
}

pub const Options = struct {
    model: []const u8,
    /// The tag of the provider and model the request goes to. Reasoning and signatures in
    /// history go out only when it wrote them.
    reader: chat.Tag,
    env: Environment,
    /// The host asks before each tool call with an effect, rather than running every call.
    ask: bool = false,
    /// Tools the host defines, as comma-joined Chat Completions function tool objects, sent after
    /// the catalog.
    host_tools: []const u8 = "",
    /// The rules of the user and the repository, and the list of their skills, or empty. Each is
    /// a system message after the permissions (`src/workspace/rules.zig`).
    instructions: []const u8 = "",
    skills: []const u8 = "",
    /// The host's system prompt in place of Codex's. Empty sends Codex's.
    system: []const u8 = "",
    /// Codex's tool and the messages about it and the machine: the permissions and the
    /// environment. Off, the request offers only the host's tools, for a host with no workspace.
    tools: bool = true,
    /// Offers the agent tools, as the claude harness does, for a session whose engine may have
    /// children.
    agents: bool = false,
    /// The agent tools take their relative forms (`claude.relative_splices`).
    relative_addressing: bool = false,
    /// With `agents`, the `provider` field of `spawn_agent`. Empty leaves it out.
    agent_providers: claude.AgentProviders = .{},
    /// The reasoning effort the caller asked for, sent as `reasoning_effort`, the field of OpenAI's
    /// Chat Completions that other providers read too. Empty sends none, zeptos's own.
    effort: []const u8 = "",
};

/// Admission facts for a tool name in this catalog or an agent tool, or null for an unknown name.
/// A command may change anything, so `exec_command` is external, and it is not gated, as in
/// headless exec.
pub fn toolInfo(name: []const u8) ?claude.ToolInfo {
    std.debug.assert(catalog.name.len > 0);
    for (claude.agent_names) |agent| if (std.mem.eql(u8, agent, name))
        return claude.toolInfo(name, false);
    if (!std.mem.eql(u8, name, catalog.name)) return null;
    std.debug.assert(name.len == catalog.name.len);
    return .{ .name = catalog.name, .effect = .external, .gated = false };
}

/// The full request body. `history` items are serialized messages, or comma-joined groups of
/// them, written verbatim after the context messages.
pub fn writeBody(out: *json.Out, options: Options, history: []const []const u8) json.Error!void {
    const before = out.len;
    std.debug.assert(options.tools or !options.agents);
    try chat.writeHead(out, options.model);
    try chat.writeTextMessage(out, .system, if (options.system.len != 0)
        options.system
    else
        codex.base_instructions);
    if (options.tools) {
        const p = codex.permissions;
        try out.byte(',');
        try chat.writeTextMessage(out, .system, if (options.ask)
            p.open ++ p.sandbox ++ p.close
        else
            p.open ++ p.sandbox ++ p.never ++ p.close);
    }
    for ([_][]const u8{ options.instructions, options.skills }) |text| if (text.len != 0) {
        try out.byte(',');
        try chat.writeTextMessage(out, .system, text);
    };
    if (options.tools) {
        try out.raw(",{\"role\":\"user\",\"content\":\"");
        try codex.writeEnvironment(out, options.env);
        try out.raw("\"}");
    }
    for (history) |segment| {
        try out.byte(',');
        try chat.writeSegment(out, segment, &options.reader);
    }
    try out.byte(']');
    if (options.tools or options.host_tools.len > 0) {
        try out.raw(",\"tools\":[");
        if (options.tools) try chat.writeTool(out, catalog);
        if (options.agents) try claude.writeAgentTools(
            out,
            options.relative_addressing,
            options.agent_providers,
            .chat,
        );
        if (options.tools and options.host_tools.len > 0) try out.byte(',');
        try out.raw(options.host_tools);
        try out.byte(']');
    }
    try chat.writeLimits(
        out,
        .{ .model = options.model, .messages = &.{}, .effort = options.effort },
    );
    std.debug.assert(out.len > before);
}

/// `codex.catalog`, a Responses function object
/// `{"type":"function","name":N,"description":D,"strict":false,"parameters":P}`, split at
/// comptime into the Chat Completions tool `writeTool` sends. No name or description holds a
/// byte the writer escapes, so the tool keeps Codex's bytes.
const catalog: chat.Tool = blk: {
    @setEvalBranchQuota(100_000);
    const text = codex.catalog;
    const name_head = "{\"type\":\"function\",\"name\":\"";
    if (!std.mem.startsWith(u8, text, name_head)) @compileError("codex.catalog: no name");
    const name_end = std.mem.indexOfScalarPos(u8, text, name_head.len, '"').?;
    const description_head = "\",\"description\":\"";
    if (!std.mem.startsWith(u8, text[name_end..], description_head)) @compileError(
        "codex.catalog: no description after the name",
    );
    const description_start = name_end + description_head.len;
    const description_end = std.mem.indexOfScalarPos(u8, text, description_start, '"').?;
    const description = text[description_start..description_end];
    for (description) |c| if (c == '\\' or c < 0x20) @compileError(
        "codex.catalog: an escape in the description",
    );
    const parameters_head = "\",\"strict\":false,\"parameters\":";
    if (!std.mem.startsWith(u8, text[description_end..], parameters_head)) @compileError(
        "codex.catalog: no parameters after the description",
    );
    if (text[text.len - 1] != '}') @compileError("codex.catalog does not close");
    if (std.mem.indexOf(u8, text, "},{") != null) @compileError("codex.catalog holds one tool");
    break :blk .{
        .name = text[name_head.len..name_end],
        .description = description,
        .parameters = text[description_end + parameters_head.len .. text.len - 1],
    };
};

comptime {
    std.debug.assert(std.mem.eql(u8, catalog.name, "exec_command"));
    std.debug.assert(catalog.parameters[0] == '{');
}
