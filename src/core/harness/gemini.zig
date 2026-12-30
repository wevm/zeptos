//! The `gemini` harness: zeptos's own prompt and one shell tool, sent as a stateless Gemini
//! Interactions request. Pure: it writes into a caller-owned `json.Out` and never allocates.
//!
//! The texts in `gemini/` are zeptos's own. `gemini/README.md` names the principles behind them
//! and where each was read. Nothing here is captured from a Google client.
//! - `gemini/system.md`, then the approval and environment lines, then the rules and skills the
//!   generic harness reads too (`src/workspace/rules.zig`), make the `system_instruction`, one
//!   string. It goes out on every request and never into history.
//! - `gemini/tools.json` is `exec_command` as an Interactions function tool. It takes the
//!   arguments `src/workspace/codex.zig` reads, so the workspace runs it as Codex's.
//! - A summary is asked for with `gemini/compact.md` and goes back after `summary_head`, with
//!   the newest user prompts before it (`codex.keptPromptTokens`).
//!
//! The request shape follows https://ai.google.dev/gemini-api/docs/function-calling, "Stateless
//! function calling":
//! - `store` is false and `input` holds the whole history, since the engine owns it and the
//!   journal restores it. `previous_interaction_id` needs a stored interaction.
//! - Function tools have no `strict`, which `FunctionT` of `@google/genai` 3.12.0 lacks. The
//!   API refuses a parameter it does not know (`parameter_unknown`).
//! - `thinking_level` and `max_output_tokens` go out only when the host sets them, so the
//!   model's defaults apply. The provider decides which levels a model takes.
//! - Thoughts and signatures go back only to the provider and model that wrote them
//!   (`openai_chat.writeSegment`), where Google asks for every thought step after a switch of
//!   models too. `specs/014-providers` V2 holds the rule and what no live call has checked.
//! - With `agents`, zeptos's agent tools follow `exec_command` (`claude.writeAgentTools`).
//! - A summary call sends `tool_choice` `none`, so its reply is text.
const std = @import("std");
const json = @import("../json.zig");
const interactions = @import("../protocol/gemini_interactions.zig");
const chat = @import("../protocol/openai_chat.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");

pub const Environment = codex.Environment;

pub const Options = struct {
    model: []const u8,
    /// The provider and model the request goes to. The thoughts and signatures of another one's
    /// replies stay out of it.
    reader: chat.Tag,
    env: Environment,
    /// The host asks before each tool call with an effect, rather than running every call.
    ask: bool = false,
    /// Tools the host defines, as comma-joined Interactions function tools, sent after the
    /// catalog.
    host_tools: []const u8 = "",
    /// The rules of the user and the repository, and the list of their skills, or empty. They end
    /// the `system_instruction`.
    instructions: []const u8 = "",
    skills: []const u8 = "",
    /// The host's system prompt in place of `gemini/system.md`. Empty sends that file.
    system: []const u8 = "",
    /// `exec_command` and the lines about it and the machine. Off, the request offers only the
    /// host's tools, for a host with no workspace.
    tools: bool = true,
    /// Offers the agent tools, as the claude harness does, for a session whose engine may have
    /// children.
    agents: bool = false,
    /// The agent tools take their relative forms (`claude.relative_splices`).
    relative_addressing: bool = false,
    /// With `agents`, the `provider` field of `spawn_agent`. Empty leaves it out.
    agent_providers: claude.AgentProviders = .{},
    /// `generation_config.thinking_level`. Empty keeps the model's default.
    effort: []const u8 = "",
    /// `generation_config.max_output_tokens`. Null keeps the model's default.
    max_tokens: ?u32 = null,
    /// The request asks for a compaction summary.
    summary: bool = false,
};

/// Admission facts for a tool name in this catalog or an agent tool, or null for an unknown name.
/// A command may change anything, so `exec_command` is external, and it is not gated, as in
/// headless exec.
pub fn toolInfo(name: []const u8) ?claude.ToolInfo {
    std.debug.assert(tool_name.len > 0);
    for (claude.agent_names) |agent| if (std.mem.eql(u8, agent, name))
        return claude.toolInfo(name, false);
    if (!std.mem.eql(u8, name, tool_name)) return null;
    std.debug.assert(name.len == tool_name.len);
    return .{ .name = tool_name, .effect = .external, .gated = false };
}

/// Whether `model` is one of Google's Gemini models, which the native API serves.
pub fn knownModel(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "gemini-");
}

/// The full request body. `history` items are serialized steps, or comma-joined groups of them,
/// written verbatim but for the parts tagged for another reader (`openai_chat.writeSegment`).
pub fn writeBody(out: *json.Out, options: Options, history: []const []const u8) json.Error!void {
    const before = out.len;
    std.debug.assert(history.len > 0);
    std.debug.assert(options.tools or !options.agents);
    try out.raw("{\"model\":");
    try out.string(options.model);
    try out.raw(",\"store\":false,\"stream\":true,\"system_instruction\":\"");
    try out.escaped(if (options.system.len != 0) options.system else system_prompt);
    if (options.tools) {
        try out.escaped(if (options.ask) approval_ask else approval_never);
        try writeEnvironment(out, options.env);
    }
    for ([_][]const u8{ options.instructions, options.skills }) |text| if (text.len > 0) {
        try out.escaped("\n");
        try out.escaped(text);
        try out.escaped("\n");
    };
    try out.raw("\",\"input\":[");
    const input = out.len;
    for (history) |segment| {
        const comma = out.len;
        if (comma > input) try out.byte(',');
        const start = out.len;
        try chat.writeSegment(out, segment, &options.reader);
        // A reply of thoughts alone leaves another reader nothing, so its comma goes too.
        if (out.len == start) out.len = comma;
    }
    std.debug.assert(out.len > input);
    try out.byte(']');
    if (options.tools or options.host_tools.len > 0) {
        try out.raw(",\"tools\":[");
        if (options.tools) try out.raw(catalog);
        if (options.agents) try claude.writeAgentTools(
            out,
            options.relative_addressing,
            options.agent_providers,
            .loose,
        );
        if (options.tools and options.host_tools.len > 0) try out.byte(',');
        try out.raw(options.host_tools);
        try out.byte(']');
    }
    try writeConfig(out, options);
    try out.byte('}');
    std.debug.assert(out.len > before);
}

/// The machine's facts, one per line, the last lines of the `system_instruction`.
fn writeEnvironment(out: *json.Out, env: Environment) json.Error!void {
    std.debug.assert(env.workdir.len > 0);
    std.debug.assert(env.shell.len > 0);
    try out.escaped("\n# Environment\n\n");
    inline for (.{
        .{ "Working directory", "workdir" },
        .{ "Shell", "shell" },
        .{ "Date", "date" },
        .{ "Time zone", "timezone" },
    }) |line| {
        try out.escaped("- " ++ line[0] ++ ": ");
        try out.escaped(@field(env, line[1]));
        try out.escaped("\n");
    }
}

fn writeConfig(out: *json.Out, options: Options) json.Error!void {
    const choice = options.summary and (options.tools or options.host_tools.len > 0);
    if (options.effort.len == 0 and options.max_tokens == null and !choice) return;
    try out.raw(",\"generation_config\":{");
    const start = out.len;
    if (options.max_tokens) |limit| {
        std.debug.assert(limit > 0);
        try out.raw("\"max_output_tokens\":");
        try out.int(limit);
    }
    if (options.effort.len > 0) {
        if (out.len > start) try out.byte(',');
        try out.raw("\"thinking_level\":");
        try out.string(options.effort);
    }
    if (choice) {
        if (out.len > start) try out.byte(',');
        try out.raw("\"tool_choice\":\"none\"");
    }
    std.debug.assert(out.len > start);
    try out.byte('}');
}

/// The last step of a summary call.
pub fn writeSummaryRequest(out: *json.Out) json.Error!void {
    return interactions.writeUserInput(out, compact_prompt, &.{});
}

/// A notice from the host as user input, in Claude Code's `<system-reminder>` framing, as every
/// harness sends one. Interactions has `system_input` steps too, which the engine does not send.
pub fn writeNotice(out: *json.Out, notice: []const u8) json.Error!void {
    std.debug.assert(notice.len > 0);
    try out.raw(interactions.user_head ++ "{\"type\":\"text\",\"text\":\"");
    try out.escaped(notice_head);
    try out.escaped(notice);
    try out.escaped("\n</system-reminder>");
    try out.raw("\"}]}");
}

const notice_head = "<system-reminder>\n" ++ claude.notification_preamble;

/// Whether `step` is a prompt a summary keeps: user input that is neither a notice nor an
/// earlier summary.
pub fn keptPrompt(step: []const u8) bool {
    if (!std.mem.startsWith(u8, step, interactions.user_head)) return false;
    const body = step[interactions.user_head.len..];
    const text_head = "{\"type\":\"text\",\"text\":\"";
    if (std.mem.startsWith(u8, body, text_head ++ "<system-reminder>")) return false;
    return !std.mem.startsWith(u8, body, text_head ++ summary_head);
}

/// The history steps a summary becomes: `kept`, the prompts the budget keeps in order, then
/// `summary_head` and the summary as user input.
pub fn writeSummary(out: *json.Out, kept: []const []const u8, text: []const u8) json.Error!void {
    std.debug.assert(text.len > 0);
    for (kept) |step| {
        std.debug.assert(keptPrompt(step));
        try out.raw(step);
        try out.byte(',');
    }
    try out.raw(interactions.user_head ++ "{\"type\":\"text\",\"text\":\"");
    try out.escaped(summary_head ++ "\n\n");
    try out.escaped(text);
    try out.raw("\"}]}");
}

const tool_name = "exec_command";

const system_prompt = @embedFile("gemini/system.md");
const compact_prompt = @embedFile("gemini/compact.md");

/// The line of a session that runs each command at once, and of one that asks first.
const approval_never = "\n# Approval\n\n" ++
    "- A command runs at once with the user's own access to files and the network.\n";
const approval_ask = "\n# Approval\n\n" ++
    "- The user approves each command before it runs. Do not send a refused command again.\n";

/// The line before a summary in history. It holds no byte a JSON writer escapes, so
/// `keptPrompt` finds it in a written step.
const summary_head = "The earlier part of this conversation left the context. " ++
    "This is its handoff, written by the agent that did the work.";

/// The one function of `gemini/tools.json`, without its array.
const catalog: []const u8 = blk: {
    @setEvalBranchQuota(100_000);
    const text = std.mem.trim(u8, @embedFile("gemini/tools.json"), "\n");
    const head = "[{\"type\":\"function\",\"name\":\"" ++ tool_name ++ "\"";
    if (!std.mem.startsWith(u8, text, head)) @compileError("gemini/tools.json: its head");
    if (!std.mem.endsWith(u8, text, "}]")) @compileError("gemini/tools.json: its end");
    break :blk text[1 .. text.len - 1];
};

comptime {
    for (summary_head) |c| std.debug.assert(c >= 0x20 and c != '"' and c != '\\');
    std.debug.assert(compact_prompt.len < 3500);
}
