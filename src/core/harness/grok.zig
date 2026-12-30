//! The `grok` harness request: a Grok model over xAI's Responses API, on an API key. Pure: it
//! writes into a caller-owned `json.Out` and never allocates.
//!
//! The texts in `grok/` are zeptos's own. They were written after a study of Grok Build, xAI's
//! coding agent (xai-org/grok-build at 2bdd1d6a, version 1.0.45, Apache-2.0), and hold none of its
//! text. `grok/README.md` names what was studied and how the shipped `grok` differs.
//!
//! The request follows xAI's documentation, read on 2026-12-28:
//! - `tools` holds plain functions. The `ModelTool` schema of xAI's OpenAPI document
//!   (`docs.x.ai/openapi.json`, read on 2026-12-29) has no freeform tool and no namespace, so the
//!   harness sends neither, and has no Code Mode, whose `exec` is freeform.
//! - A function output is a string or a list of `input_text` and `input_image` items
//!   (`FunctionToolCallOutput`), so an MCP result goes in the codex harness's form.
//! - `store` is false and `include` names `reasoning.encrypted_content`. Each reasoning item goes
//!   back unchanged in its place, which keeps the model's reasoning and the cached prefix
//!   (`developers/advanced-api-usage/troubleshooting-reasoning`).
//! - `prompt_cache_key` is the session id, which routes a session to one server's cache.
//! - `reasoning.effort` goes only when the host set one, so the API applies the model's default.
//!
//! What it takes from Grok Build: the catalog's shape and tool names, a system message in place of
//! `instructions`, input messages without ids, and compaction at 80% of the window by a prompt
//! (`xai-grok-models/default_models.json`, `session/helpers/session_compact.rs`).
//!
//! Differences from Grok Build:
//! - The catalog is `run_terminal_command`, `read_file`, and `search_replace`, which the workspace
//!   serves as its `Bash`, `Read`, and `Edit` (`workspaceTool`). The shell lists and searches, and
//!   no command runs in the background. `read_file` names its path `file_path`, as
//!   `search_replace` does, so the workspace's own error texts name the right parameter.
//! - The summary call keeps the turn's tools and sends `tool_choice` none, so it reads the cached
//!   prefix of the calls before it.
//! - A summary keeps the newest user prompts within 20,000 tokens, as the codex harness does.
//! - Retries follow the codex lane's classes and `core.retry`, not Grok Build's 15 attempts.
//! - With `agents`, zeptos's agent tools follow the catalog as functions
//!   (`claude.writeAgentTools`), in place of Grok Build's own subagent tools.
//! - `POST /v1/responses/compact`, xAI's own summary, is not used. It answers with JSON outside
//!   the stream, and its item can be read only by xAI.
const std = @import("std");
const json = @import("../json.zig");
const attachments = @import("../attachments.zig");
const responses = @import("../protocol/openai_responses.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");

pub const Options = struct {
    model: []const u8,
    /// The reasoning effort. Empty sends none, and the API applies the model's own.
    effort: []const u8 = "",
    /// The bound on visible output. Null sends none, and the API applies its default.
    max_tokens: ?u32 = null,
    env: codex.Environment,
    /// The prompt cache key.
    session_id: []const u8,
    /// Tools the host defines, as comma-joined Messages tool objects, `Engine.host_tools`.
    host_tools: []const u8 = "",
    /// The host's MCP servers. The system message ends with each server's own instructions.
    mcp_servers: []const claude.McpServer = &.{},
    /// The JSON Schema the final message must follow, or empty.
    output_schema: []const u8 = "",
    /// The rules of the user and the repository, and the list of their skills, or empty. The system
    /// message ends with them, since each request holds it, also after a summary.
    instructions: []const u8 = "",
    skills: []const u8 = "",
    /// The host's system prompt, unescaped, in place of `system-prompt.md`. Empty sends that.
    system: []const u8 = "",
    /// The harness's own tools and the environment.
    tools: bool = true,
    /// Offers the agent tools, as the claude harness does, for a session whose engine may have
    /// children.
    agents: bool = false,
    /// The agent tools take their relative forms (`claude.relative_splices`).
    relative_addressing: bool = false,
    /// With `agents`, the `provider` field of `spawn_agent`. Empty leaves it out.
    agent_providers: claude.AgentProviders = .{},
    /// The request is a compaction's summary call.
    summary: bool = false,
};

/// The budget of the user prompts a summary keeps, in estimated tokens.
pub const kept_prompt_tokens: u64 = 20_000;

/// The workspace tool that serves the catalog's tool `name`, or null for a name outside it. The
/// parameters are the same, so only the name changes.
pub fn workspaceTool(name: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "run_terminal_command", "Bash" },
        .{ "read_file", "Read" },
        .{ "search_replace", "Edit" },
    };
    for (names) |pair| if (std.mem.eql(u8, pair[0], name)) {
        std.debug.assert(claude.toolInfo(pair[1], false) != null);
        return pair[1];
    };
    return null;
}

/// Admission facts for a workspace tool name `workspaceTool` returned or an agent tool, or null
/// for another name.
pub fn toolInfo(name: []const u8) ?claude.ToolInfo {
    for ([_][]const u8{ "Bash", "Read", "Edit" } ++ claude.agent_names) |tool| {
        std.debug.assert(tool.len > 0);
        if (std.mem.eql(u8, tool, name)) return claude.toolInfo(name, false);
    }
    return null;
}

/// The input items for one user prompt, comma-joined. With `moved`, the environment comes first: on
/// a session's first prompt, and on the first one after the turn's hand changed.
pub fn writePrompt(
    out: *json.Out,
    options: Options,
    text: []const u8,
    files: []const attachments.Attachment,
    moved: bool,
) json.Error!void {
    if (moved and options.tools) {
        try writeEnvironment(out, options.env);
        try out.byte(',');
    }
    try writeUser(out, text, files);
}

/// One user message, which is also a prompt steered into a running turn.
pub fn writeUser(
    out: *json.Out,
    text: []const u8,
    files: []const attachments.Attachment,
) json.Error!void {
    const before = out.len;
    try out.raw("{\"type\":\"message\",\"role\":\"user\",\"content\":[");
    try attachments.writeResponses(out, files);
    try out.raw("{\"type\":\"input_text\",\"text\":");
    try out.string(text);
    try out.raw("}]}");
    std.debug.assert(out.buffer[before] == '{');
    std.debug.assert(out.len - before > text.len);
}

/// The environment as a user message. `transcript.zig` and `keptPrompt` know it by its tag.
fn writeEnvironment(out: *json.Out, env: codex.Environment) json.Error!void {
    const before = out.len;
    try out.raw(user_head);
    try out.escaped(environment_tag);
    inline for (.{
        .{ "\nWorking directory: ", "workdir" },
        .{ "\nShell: ", "shell" },
        .{ "\nDate: ", "date" },
        .{ "\nTime zone: ", "timezone" },
    }) |line| if (@field(env, line[1]).len > 0) {
        try out.escaped(line[0]);
        try out.escaped(@field(env, line[1]));
    };
    try out.escaped("\n</environment_context>");
    try out.raw("\"}]}");
    std.debug.assert(out.buffer[before] == '{');
    std.debug.assert(out.buffer[out.len - 1] == '}');
}

/// The last input item of a summary call.
pub fn writeSummaryRequest(out: *json.Out) json.Error!void {
    return writeUser(out, compact_prompt, &.{});
}

/// Whether `item` is a user prompt a summary keeps: neither the environment, a hook's text, nor an
/// earlier summary.
pub fn keptPrompt(item: []const u8) bool {
    if (!std.mem.startsWith(u8, item, user_head)) return false;
    const text = item[user_head.len..];
    std.debug.assert(text.len > 0);
    if (std.mem.startsWith(u8, text, environment_tag)) return false;
    // What a hook added (`generic.writeHookText`).
    if (std.mem.startsWith(u8, text, "<system-reminder>")) return false;
    return !std.mem.startsWith(u8, text, summary_lead);
}

/// The history message a summary becomes, comma-joined items: `kept` in order, with the
/// environment before the last of them, then the summary.
pub fn writeSummary(
    out: *json.Out,
    options: Options,
    kept: []const []const u8,
    text: []const u8,
) json.Error!void {
    std.debug.assert(!options.summary);
    const last = kept.len -| 1;
    for (kept[0..last]) |item| {
        try out.raw(item);
        try out.byte(',');
    }
    if (options.tools) {
        try writeEnvironment(out, options.env);
        try out.byte(',');
    }
    for (kept[last..]) |item| {
        std.debug.assert(keptPrompt(item));
        try out.raw(item);
        try out.byte(',');
    }
    try out.raw(user_head);
    try out.escaped(summary_prefix ++ "\n");
    try out.escaped(text);
    try out.raw("\"}]}");
}

/// The request line and head, up to the blank line.
pub const head = "POST /responses\ncontent-type: application/json\naccept: text/event-stream\n\n";

/// The full request body. `history` items are serialized input items, or comma-joined groups of
/// them, written verbatim after the system message.
pub fn writeBody(out: *json.Out, options: Options, history: []const []const u8) json.Error!void {
    std.debug.assert(options.session_id.len > 0);
    // The agent tools follow the catalog, each after a comma.
    std.debug.assert(options.tools or !options.agents);
    try responses.writeHead(out, options.model);
    try out.raw("{\"role\":\"system\",\"content\":\"");
    try out.escaped(if (options.system.len > 0) options.system else system_prompt);
    try writeServers(out, options.mcp_servers);
    for ([_][]const u8{ options.instructions, options.skills }) |text| if (text.len > 0) {
        try out.escaped("\n\n");
        try out.escaped(text);
    };
    try out.raw("\"}");
    for (history) |segment| {
        std.debug.assert(segment.len > 0);
        try out.byte(',');
        try out.raw(segment);
    }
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
        try writeHostTools(out, options.host_tools);
        try out.raw("],\"tool_choice\":");
        try out.raw(if (options.summary) "\"none\"" else "\"auto\"");
        try out.raw(",\"parallel_tool_calls\":true");
    }
    if (options.effort.len > 0) {
        try out.raw(",\"reasoning\":{\"effort\":");
        try out.string(options.effort);
        try out.byte('}');
    }
    if (options.max_tokens) |n| {
        try out.raw(",\"max_output_tokens\":");
        try out.int(n);
    }
    try out.raw(",\"store\":false,\"stream\":true,\"include\":[\"reasoning.encrypted_content\"]");
    try out.raw(",\"prompt_cache_key\":");
    try out.string(options.session_id);
    if (options.output_schema.len > 0 and !options.summary) {
        try out.raw(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":\"output\"," ++
            "\"strict\":true,\"schema\":");
        try out.raw(options.output_schema);
        try out.raw("}}");
    }
    try out.byte('}');
}

/// Each MCP server's instructions under its name, escaped. A server without any is left out.
fn writeServers(out: *json.Out, servers: []const claude.McpServer) json.Error!void {
    var written: u32 = 0;
    for (servers) |server| {
        std.debug.assert(server.name.len > 0);
        const text = std.mem.trim(u8, server.instructions, " \t\r\n");
        if (text.len == 0) continue;
        if (written == 0) try out.escaped("\n# MCP servers\n\nEach server wrote the text under " ++
            "its name about its own tools, whose names start with `mcp__<server>__`.\n");
        try out.escaped("\n## ");
        try out.escaped(server.name);
        try out.escaped("\n\n");
        try out.escaped(text);
        try out.escaped("\n");
        written += 1;
    }
    std.debug.assert(written <= servers.len);
}

/// Writes Messages tool objects, `{"name":...,"description":...,"input_schema":...}`, as function
/// objects. A quote inside a string is escaped, so the first bare `input_schema` key is the
/// tool's own.
fn writeHostTools(out: *json.Out, tools: []const u8) json.Error!void {
    const key = ",\"input_schema\":";
    var at: u32 = 0;
    var n: u32 = 0;
    while (codex.nextItem(tools, &at)) |tool| : (n += 1) {
        const split = std.mem.indexOf(u8, tool, key).?;
        std.debug.assert(split > 0);
        std.debug.assert(tool[0] == '{');
        if (n > 0) try out.byte(',');
        try out.raw("{\"type\":\"function\",");
        try out.raw(tool[1..split]);
        try out.raw(",\"parameters\":");
        try out.raw(tool[split + key.len ..]);
    }
}

pub const user_head = "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"";
const environment_tag = "<environment_context>";
const system_prompt = @embedFile("grok/system-prompt.md");
const compact_prompt = @embedFile("grok/compact-prompt.md");
const summary_prefix = @embedFile("grok/summary-prefix.md");
/// How the summary message's text starts, up to a byte that JSON escapes.
const summary_lead = summary_prefix[0..std.mem.indexOfAny(u8, summary_prefix, "\"\\\n").?];
const tools_json = @embedFile("grok/tools.json");
/// The catalog's function objects, without the array's brackets.
const catalog = tools_json[1 .. tools_json.len - 1];

comptime {
    std.debug.assert(tools_json[0] == '[');
    std.debug.assert(tools_json[tools_json.len - 1] == ']');
    std.debug.assert(summary_lead.len > 32);
}
