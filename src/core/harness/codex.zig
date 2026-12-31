//! The `codex` harness request body: the OpenAI Responses request Codex CLI sends, for a model it
//! knows or one it does not, with the direct tool catalog or Code Mode's `exec` and `wait`. Pure:
//! it writes into a caller-owned `json.Out` and never allocates.
//!
//! The texts and tools in `codex/` are what Codex CLI 0.174.0 (openai/codex `rust-v0.174.0`)
//! sends, captured from the client itself by `zig build capture` (`tools/capture.zig`), and
//! `codex/upstream.json` records each file's sha256. The request follows that capture:
//! - A model Codex does not know gets `codex-unknown-model.md` as its first developer message and
//!   the direct catalog in `tools`.
//! - A known model (`codex/models.json`) gets its own base prompt, its tools in an
//!   `additional_tools` item under the `functions` namespace, `parallel_tool_calls` false,
//!   `text.verbosity` low, `reasoning.context` all turns, and the
//!   `x-openai-internal-codex-responses-lite` header.
//! - The environment is Codex's `<environment_context>` user message, with the filesystem block
//!   of an unrestricted session and XML escaping of each value.
//! - `prompt_cache_key` is the session id, and `client_metadata` carries the session, the thread,
//!   and the turn metadata, as Codex sends them.
//! - An output schema goes as the strict `text.format` Codex sends for `--output-schema`, captured
//!   from `codex exec --output-schema` against `zeptos-mock` on 2026-12-05.
//!
//! The harness's own choices, which Codex does not make:
//! - The first prompt carries Codex's permission texts for full access with network access and
//!   approval policy never (`danger_full_access.md`, `never.md`), as a developer message.
//! - The direct catalog is `exec_command` alone, where Codex also sends `write_stdin` and
//!   `view_image`. A known model's direct catalog adds Codex's freeform `apply_patch`. Every
//!   command runs to its end, so the workspace serves neither (`src/workspace/codex.zig`).
//! - `exec_command` offers only the parameters the workspace serves, and `exec`'s description
//!   keeps only the nested tools zeptos serves (`tools/capture.zig`).
//! - glm, kimi, and mimo run this harness with the unknown-model prompt.
//! - `deepseek-flash` and `deepseek-v4-pro` do too, without the lite shape (`Known.lite`), since
//!   DeepSeek's API takes only the tools it documents
//!   (https://api-docs.deepseek.com/guides/responses_api). It refuses every custom tool but
//!   `apply_patch`, so Code Mode's `exec` is a function, and it ignores a namespace, so an MCP tool
//!   goes under its host name.
//! - Item ids are `msg_{session}`, `msg_{session}-{segment}-{n}`, and
//! `fco_{session}-{segment}-{n}`,
//!   where Codex draws a UUID for each. They are unique within a session and stable across a
//!   resume. Replay names every id by its order of first appearance before it compares.
//! - The hands summary, a developer message before the first prompt when a hand is ready.
//! - In Code Mode the host's tools leave the top level, and `exec`'s description declares each
//!   after Codex's own nested tools, as Codex CLI declares a dynamic tool (`core.declaration`).
//! - A session that may have children offers zeptos's agent tree tools, the claude harness's
//!   text (`claude.writeAgentTools`), where Codex CLI offers its own multi-agent tools: as
//!   functions after the catalog, and in Code Mode as `exec`'s nested tools after Codex's own,
//!   before the host's. The tree's semantics are the same on both harnesses (`src/tree`).
//!
//! Compaction follows Codex CLI rust-v0.174.0 and the requests a `codex exec` run sent to
//! zeptos-mock on 2026-12-06 (`tools/capture.zig` takes the texts from such a run):
//! - The remote summary is the turn's request with the history before the cut and then a
//!   `compaction_trigger` item, and `x-codex-beta-features: remote_compaction_v2` in its head
//!   (`compact_remote_v2_attempt.rs:252-254`). Its reply holds one `compaction` item.
//! - The local summary is the history before the cut and then `compact-prompt.md` as a user
//!   message with no id, with `tools` empty and `parallel_tool_calls` false for a model Codex does
//!   not know (`compact.rs:285-340`). A known model's request keeps its lite shape.
//! - History after a summary keeps the user prompts before the cut, newest first within a budget
//!   (20,000 tokens for the local summary, `compact.rs:69`, and 64,000 for the remote one,
//!   `compact_remote_v2.rs:98`), with the session's context before the last of them
//!   (`insert_initial_context_before_last_real_user_or_summary`), and then the summary:
//!   `summary-prefix.md`, a newline, and the summary text as a user message, or the
//!   `compaction` item as the API sent it.
//! - The turn metadata names the request kind `compaction` and Codex's `compaction` object.
//!
//! Differences from Codex in compaction:
//! - A prompt that passes the budget is left out with every older one, where Codex keeps its
//!   text cut to the budget.
//! - The context carries the hands summary when a hand is ready, as the first prompt does.
const std = @import("std");
const json = @import("../json.zig");
const attachments = @import("../attachments.zig");
const responses = @import("../protocol/openai_responses.zig");
const claude = @import("claude.zig");

pub const Environment = struct {
    workdir: []const u8,
    shell: []const u8,
    date: []const u8,
    /// An IANA name, such as `Etc/UTC`.
    timezone: []const u8,
};

pub const Options = struct {
    model: []const u8,
    /// The reasoning effort Codex sends for a model it does not know.
    effort: []const u8 = "low",
    env: Environment,
    session_id: []const u8,
    /// This process's turn, from 1, so a resumed session counts from 1 again.
    turn: u32 = 1,
    /// Tools the host defines, as comma-joined Responses function objects, sent after the catalog.
    host_tools: []const u8 = "",
    /// The same tools' entries in Code Mode's `exec` description, JSON-escaped, which Code Mode
    /// sends in place of `host_tools`, after the nested tools Codex declares.
    host_nested: []const u8 = "",
    /// The model, when Codex knows it: the request then takes Codex's Responses lite shape.
    known: ?Known = null,
    /// The hands summary `writeHands` wrote, sent as a developer message before the first
    /// prompt's developer context, or empty without a hand.
    hands: []const u8 = "",
    /// The skills list and the `AGENTS.md` message, unescaped, or empty. Codex sends the first as
    /// a developer message before the permissions and the second as a user message before the
    /// environment.
    skills: []const u8 = "",
    instructions: []const u8 = "",
    /// The skills and rules a reopened session's history sends, or null when they are `skills` and
    /// `instructions`. The next prompt sends what changed.
    sent: ?Sent = null,
    /// A zeptos hand switch changes the environment without starting a new session.
    hand_switched: bool = false,
    /// Code Mode: the model calls tools from JavaScript cells through `exec` and `wait`, the
    /// catalog Codex sends a known model, instead of the direct catalog.
    code_mode: bool = false,
    /// The JSON Schema the final message must follow, as `responses.Tail.output_schema`.
    output_schema: []const u8 = "",
    /// The agent tree tools, offered when the session may have children.
    agents: bool = false,
    /// With `agents`, coordination takes `agent_id: "parent"` and `list_agents` a `relation`
    /// filter, as on the claude harness.
    relative_addressing: bool = false,
    /// With `agents`, the `provider` field of `spawn_agent`. Empty leaves it out.
    agent_providers: claude.AgentProviders = .{},
    /// The request is a compaction's summary call, and how it asks.
    summary: ?Summary = null,
    /// The host's base prompt, unescaped, in place of Codex's for the model. Empty sends Codex's.
    system: []const u8 = "",
    /// Codex's own tools and the context about them and the machine: the catalog, the nested
    /// tools of `exec`, the permissions, and the environment. Off, the request offers only the
    /// host's tools. Off is zeptos's own, for a host with no workspace to run Codex's tools.
    tools: bool = true,
    /// What the SessionStart hooks added, which goes before the prompt, and what the UserPromptSubmit
    /// hooks added, which goes after it, as Codex records them (`hookParts`).
    session_context: []const u8 = "",
    prompt_context: []const u8 = "",
    /// The turn before the prompt was cancelled, so `interrupted_text` comes before the prompt.
    interrupted: bool = false,
};

/// A summary call: `remote` asks the API for its `compaction` item, and `local` asks the model
/// with `compact-prompt.md`. `phase` and `manual` fill the turn metadata's `compaction` object.
pub const Summary = struct {
    remote: bool,
    manual: bool,
    /// The compaction runs before the turn's first call.
    pre_turn: bool,
    /// The model switched to one that cannot read the block at history's head.
    switched: bool = false,
};

/// A hand the session has ready.
pub const Hand = struct {
    name: []const u8,
    /// The workspace its catalog advertised.
    workspace: ?[]const u8 = null,
    tools: u32,
};

/// The hands summary, unescaped: the hands a session's exec cells can run on.
pub fn writeHands(out: *json.Out, hands: []const Hand) json.Error!void {
    std.debug.assert(hands.len > 0);
    try out.raw("Hands ready for this session: ");
    for (hands, 0..) |h, i| {
        if (i > 0) try out.raw("; ");
        try out.raw(h.name);
        try out.raw(" (workspace ");
        try out.raw(h.workspace orelse "not advertised");
        try out.raw(", ");
        try out.int(h.tools);
        try out.raw(" tools)");
    }
    try out.raw(
        ". Exec cells run on the selected hands. Call the runners tool with action=select to " ++
            "choose one hand, several, or all of them.",
    );
}

/// A model the harness gives Codex's lite request shape, and what its request carries.
pub const Known = struct {
    /// The id sent for every slug of the model.
    name: []const u8,
    /// Which base prompt the model gets. An enum, not the text, so a host that only looks a
    /// model up, such as the hand, links none of the prompts.
    base: enum { gpt63_astra, gpt62, gpt61_sol, gpt6_astra, gpt6_luna, daybreak, unknown },
    /// The reasoning effort Codex sends for the model (`codex/models.json`).
    effort: []const u8,
    /// Whether the request asks for a reasoning summary.
    summary: bool,
    /// Whether the model takes effort updates: the first prompt is followed by a
    /// `configuration_update` with the effort.
    effort_updates: bool,
    /// Whether the request takes the Responses lite shape of OpenAI's backend. Without it the
    /// model is another vendor's, whose API takes only documented tools: they go in `tools`, as
    /// for a model Codex does not know, with Code Mode's `exec` a function (`code_function`), and
    /// the harness writes its summaries itself.
    lite: bool = true,

    /// The base prompt, Codex's for the model, or the unknown-model prompt for a model Codex
    /// does not know.
    pub fn prompt(k: Known) []const u8 {
        return switch (k.base) {
            .gpt63_astra => prompt_gpt63_astra,
            .gpt62 => prompt_gpt62,
            .gpt61_sol => prompt_gpt61_sol,
            .gpt6_astra => prompt_gpt6_astra,
            .gpt6_luna => prompt_gpt6_luna,
            .daybreak => prompt_daybreak,
            .unknown => base_instructions,
        };
    }
};

/// Where Codex CLI cuts a function output's text as it records it in history: the head ends at
/// `head`, the tail starts at `tail`, and `removed` counts what goes, in tokens or, with `chars`,
/// in characters. The marker between them is `…N tokens truncated…` or `…N chars truncated…`.
pub const HistoryCut = struct {
    head: u32,
    tail: u32,
    removed: u64,
    chars: bool,
};

/// The cut of `text` for model `slug`, or null when it fits. Codex records each output under the
/// model's `truncation_policy` times its 20% serialization allowance. Every model it declares
/// has 10,000 tokens, and a model it does not know has 10,000 bytes
/// (`record_item_with_metadata` in `codex-rs/core/src/context_manager/history.rs`,
/// `codex-rs/utils/output-truncation`, `codex-rs/utils/string/src/truncate.rs`, and
/// `codex-rs/models-manager/models.json` at rust-v0.174.0).
pub fn historyCut(slug: []const u8, text: []const u8) ?HistoryCut {
    const tokens = known(slug) != null or compHash(slug) != null;
    // 12,000 tokens at four bytes a token, or 12,000 bytes.
    const max_bytes: u32 = if (tokens) 48_000 else 12_000;
    if (text.len <= max_bytes) return null;
    // A text past 4 GiB goes uncut, and the reply refuses it against its `max_bytes`.
    const len = std.math.cast(u32, text.len) orelse return null;
    const left = max_bytes / 2;
    var head: u32 = left;
    while (head > 0 and continuation(text[head])) head -= 1;
    var tail: u32 = len - (max_bytes - left);
    while (tail < text.len and continuation(text[tail])) tail += 1;
    tail = @max(tail, head);
    std.debug.assert(head <= left);
    std.debug.assert(tail <= text.len);
    if (tokens) return .{
        .head = head,
        .tail = tail,
        .removed = (text.len - max_bytes + 3) / 4,
        .chars = false,
    };
    var removed: u64 = 0;
    for (text[head..tail]) |byte| removed += @intFromBool(!continuation(byte));
    return .{ .head = head, .tail = tail, .removed = removed, .chars = true };
}

fn continuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

/// The compaction hash Codex declares for `slug` or the model a known slug names, or null for a
/// model it declares none for. A model reads only blocks written under its own hash. The values
/// are `comp_hash` in `codex-rs/models-manager/models.json` at rust-v0.178.0, metadata the
/// captured requests do not carry.
pub fn compHash(slug: []const u8) ?[]const u8 {
    const name = if (known(slug)) |k| k.name else slug;
    if (std.mem.eql(u8, name, "gpt-5.5")) return "2911";
    const current = [_][]const u8{
        "gpt-6.3-astra",           "gpt-6.2-sol",       "gpt-6.2-astra",
        "gpt-6-astra",             "gpt-6.1-sol",       "gpt-6.1-terra",
        "gpt-6-sol",               "gpt-6-luna",        "gpt-5.6-sol",
        "gpt-5.6-terra",           "gpt-5.6-luna",      "gpt-daybreak-blue-latest",
        "gpt-daybreak-red-latest", "codex-auto-review",
    };
    for (current) |c| if (std.mem.eql(u8, name, c)) return "3000";
    return null;
}

/// The known model for `slug`, or null for a model the harness sends the custom request.
pub fn known(slug: []const u8) ?Known {
    const Entry = struct { slugs: []const []const u8, model: Known };
    const table = [_]Entry{
        .{
            .slugs = &.{"gpt-6.3-astra"},
            .model = .{
                .name = "gpt-6.3-astra",
                .base = .gpt63_astra,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{ "gpt-6.2-sol", "sol" },
            .model = .{
                .name = "gpt-6.2-sol",
                .base = .gpt62,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{"gpt-6.1-sol"},
            .model = .{
                .name = "gpt-6.1-sol",
                .base = .gpt61_sol,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{ "gpt-6.1-terra", "terra" },
            .model = .{
                .name = "gpt-6.1-terra",
                .base = .gpt6_astra,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{ "gpt-6-luna", "luna" },
            .model = .{
                .name = "gpt-6-luna",
                .base = .gpt6_luna,
                .effort = "medium",
                .summary = false,
                .effort_updates = false,
            },
        },
        .{
            .slugs = &.{ "gpt-6.2-astra", "astra" },
            .model = .{
                .name = "gpt-6.2-astra",
                .base = .gpt62,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{"gpt-6-astra"},
            .model = .{
                .name = "gpt-6-astra",
                .base = .gpt6_astra,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
        .{
            .slugs = &.{ "@cf/zai-org/glm-5.3", "glm-5.3", "glm53" },
            .model = .{
                .name = "@cf/zai-org/glm-5.3",
                .base = .unknown,
                .effort = "low",
                .summary = true,
                .effort_updates = false,
            },
        },
        .{
            .slugs = &.{ "kimi-k3", "kimi" },
            .model = .{
                .name = "kimi-k3",
                .base = .unknown,
                .effort = "low",
                .summary = true,
                .effort_updates = false,
            },
        },
        .{
            .slugs = &.{ "mimo-v2.6-pro", "mimo" },
            .model = .{
                .name = "mimo-v2.6-pro",
                .base = .unknown,
                .effort = "low",
                .summary = true,
                .effort_updates = false,
            },
        },
        .{
            .slugs = &.{"deepseek-flash"},
            .model = .{
                .name = "deepseek-flash",
                .base = .unknown,
                .effort = "high",
                .summary = false,
                .effort_updates = false,
                .lite = false,
            },
        },
        .{
            .slugs = &.{"deepseek-v4-pro"},
            .model = .{
                .name = "deepseek-v4-pro",
                .base = .unknown,
                .effort = "high",
                .summary = false,
                .effort_updates = false,
                .lite = false,
            },
        },
        .{
            .slugs = &.{ "gpt-daybreak-blue-latest", "daybreak-blue" },
            .model = .{
                .name = "gpt-daybreak-blue-latest",
                .base = .daybreak,
                .effort = "low",
                .summary = false,
                .effort_updates = true,
            },
        },
    };
    for (table) |entry| for (entry.slugs) |name| if (std.mem.eql(
        u8,
        name,
        slug,
    )) return entry.model;
    return null;
}

/// Admission facts for a tool name in this catalog, or null for an unknown name. A known model's
/// catalog adds the freeform `apply_patch`. Tools that only read are effect none, the rest
/// external, and none is gated in headless exec.
pub fn toolInfo(name: []const u8, is_known: bool, code_mode: bool) ?claude.ToolInfo {
    // A cell may call any nested tool, and `wait` may stop one, so both are external.
    if (code_mode) {
        for ([_][]const u8{ "exec", "wait" }) |tool| if (std.mem.eql(u8, tool, name)) return .{
            .name = tool,
            .effect = .external,
            .gated = false,
        };
        return null;
    }
    // The tree answers the agent tools, which change other sessions.
    for (claude.agent_names) |agent| if (std.mem.eql(u8, agent, name)) return .{
        .name = agent,
        .effect = .external,
        .gated = false,
    };
    if (is_known and std.mem.eql(u8, name, "apply_patch")) return .{
        .name = "apply_patch",
        .effect = .external,
        .gated = false,
    };
    if (std.mem.eql(u8, name, "exec_command")) return .{
        .name = "exec_command",
        .effect = .external,
        .gated = false,
    };
    return null;
}

/// The input items for one user prompt, comma-joined, with ids for history segment `segment`. A
/// session's first prompt gets the hands summary when a hand is ready, the permissions, and the
/// environment, then the prompt. Only a change of hand repeats that context.
pub fn writePrompt(
    out: *json.Out,
    options: Options,
    segment: u64,
    text: []const u8,
    files: []const attachments.Attachment,
    first: bool,
) json.Error!void {
    var n: u32 = 0;
    if (options.interrupted) {
        try itemStart(out, options, segment, &n, .developer);
        try out.escaped(interrupted_text);
        try itemEnd(out);
        try out.byte(',');
    }
    if (first or options.hand_switched) {
        if (try writeContext(out, options, segment, &n)) try out.byte(',');
    } else if (options.sent) |sent| if (options.tools) try writeChanges(
        out,
        options,
        segment,
        &n,
        sent,
    );
    var session = hookParts(options.session_context);
    while (session.next()) |part| {
        try writeHookMessage(out, options, segment, &n, .context, part);
        try out.byte(',');
    }
    try itemStartFiles(out, options, segment, &n, .user, files);
    try out.escaped(text);
    try itemEnd(out);
    // The session's effort, recorded once after its first prompt.
    if (options.known) |k| if (first and k.effort_updates) {
        try out.raw(",{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":");
        try out.string(options.effort);
        try out.raw("}}");
    };
    var added = hookParts(options.prompt_context);
    while (added.next()) |part| {
        try out.byte(',');
        try writeHookMessage(out, options, segment, &n, .context, part);
    }
}

/// `INTERRUPTED_NEUTRAL_GUIDANCE` in Codex's `context/turn_aborted.rs`, which goes out as a
/// developer message. Codex's other text names the user, and an agent may have cancelled the turn.
const interrupted_text = "<turn_aborted>\nThe previous turn was interrupted on purpose. Any " ++
    "running unified exec processes may still be running in the background. If any " ++
    "tools/commands were aborted, they may have partially executed.\n</turn_aborted>";

/// The session's context, comma-joined: the hands summary when a hand is ready, the
/// permissions, and the environment. A first prompt starts with it, and a summary puts it back.
/// A request without Codex's tools has none, and the call returns whether it wrote any.
fn writeContext(out: *json.Out, options: Options, segment: u64, n: *u32) json.Error!bool {
    // A hand runs Codex's tools, so it never accompanies a request without them.
    if (!options.tools) std.debug.assert(options.hands.len == 0);
    if (!options.tools) return false;
    if (options.hands.len > 0) {
        try itemStart(out, options, segment, n, .developer);
        try out.escaped(options.hands);
        try itemEnd(out);
        try out.byte(',');
    }
    if (options.skills.len > 0) {
        try itemStart(out, options, segment, n, .developer);
        for (skillParts(options.skills)) |part| try out.escaped(part);
        try itemEnd(out);
        try out.byte(',');
    }
    try itemStart(out, options, segment, n, .developer);
    try out.escaped(permissions.open ++ permissions.sandbox ++ permissions.never ++
        permissions.close);
    try itemEnd(out);
    try out.byte(',');
    if (options.instructions.len > 0) {
        try itemStart(out, options, segment, n, .user);
        for (instructionParts(options.instructions)) |part| try out.escaped(part);
        try itemEnd(out);
        try out.byte(',');
    }
    try itemStart(out, options, segment, n, .user);
    try writeEnvironment(out, options.env);
    try itemEnd(out);
    return true;
}

/// The texts of history's last skills, `AGENTS.md` and environment messages, as JSON escapes them,
/// or empty.
pub const Sent = struct {
    skills: []const u8 = "",
    instructions: []const u8 = "",
    environment: []const u8 = "",
};

/// The start of every skills message, and of every `AGENTS.md` message.
const skills_head = "<skills_instructions>";
const instructions_head = "# AGENTS.md instructions";
const environment_head = "<environment_context>";
/// `NO_SKILLS_UPDATE` in Codex's `ext/skills`, and the notices of
/// `core/src/context/world_state/agents_md.rs`.
const no_skills = skills_head ++ "\n## Host skills update\nNo host skills are currently " ++
    "available.\n</skills_instructions>";
const rules_replaced = "These AGENTS.md instructions replace all previously provided AGENTS.md " ++
    "instructions.\n\n";
const rules_removed = instructions_head ++ "\n\n<INSTRUCTIONS>\nThe previously provided AGENTS.md " ++
    "instructions no longer apply.\n</INSTRUCTIONS>";

/// Finds what `history` last sent of the skills, the rules and the environment. The result borrows from `history`.
pub fn sentRules(history: []const []const u8) Sent {
    var sent: Sent = .{};
    const start = "\"content\":[{\"type\":\"input_text\",\"text\":\"";
    for (history) |segment| {
        var at: u32 = 0;
        while (nextItem(segment, &at)) |item| {
            if (!std.mem.startsWith(u8, item, "{\"type\":\"message\",\"id\":\"msg_")) continue;
            const found = std.mem.indexOf(u8, item, start) orelse continue;
            const text = item[found + start.len .. item.len - "\"}]}".len];
            const developer = std.mem.endsWith(u8, item[0..found], "\"role\":\"developer\",");
            const user = std.mem.endsWith(u8, item[0..found], "\"role\":\"user\",");
            if (developer and std.mem.startsWith(u8, text, skills_head)) sent.skills = text;
            if (user and std.mem.startsWith(u8, text, instructions_head)) sent.instructions = text;
            if (user and std.mem.startsWith(u8, text, environment_head)) sent.environment = text;
        }
    }
    return sent;
}

/// The `AGENTS.md` message before its rules, the rules, and the message after them. A host's text
/// without Codex's frame gets it, so a reopened session finds the message in history.
fn instructionParts(text: []const u8) [3][]const u8 {
    const open = "\n\n<INSTRUCTIONS>\n";
    std.debug.assert(text.len > 0);
    const found = std.mem.indexOf(u8, text, open);
    if (found == null or !std.mem.startsWith(u8, text, instructions_head))
        return .{ instructions_head ++ open, text, "\n</INSTRUCTIONS>" };
    const start = found.? + open.len;
    std.debug.assert(start <= text.len);
    return .{ text[0..start], text[start..], "" };
}

/// The skills message, with Codex's tags around a host's text that has none.
fn skillParts(text: []const u8) [3][]const u8 {
    std.debug.assert(text.len > 0);
    if (std.mem.startsWith(u8, text, skills_head)) return .{ text, "", "" };
    return .{ skills_head ++ "\n", text, "\n</skills_instructions>" };
}

/// Sends the skills and rules that differ from `sent`, as Codex does when it resumes a session:
/// the new skills list, then the rules that replace the old ones or a notice that they are gone,
/// then a notice that no skill is left, then the environment when the working directory moved.
fn writeChanges(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    sent: Sent,
) json.Error!void {
    if (options.skills.len > 0) {
        const parts = skillParts(options.skills);
        _ = try writeChange(out, options, segment, n, .developer, &parts, sent.skills);
    }
    const gone = sent.instructions.len == 0 or
        std.mem.eql(u8, sent.instructions, comptime escapeLiteral(rules_removed));
    if (options.instructions.len > 0) {
        const parts = instructionParts(options.instructions);
        const start = out.len;
        const changed = try writeChange(out, options, segment, n, .user, &parts, sent.instructions);
        if (changed and !gone) {
            out.len = start;
            n.* -= 1;
            const text: []const []const u8 = &.{ parts[0], rules_replaced, parts[1], parts[2] };
            _ = try writeChange(out, options, segment, n, .user, text, sent.instructions);
        }
    } else if (!gone)
        _ = try writeChange(out, options, segment, n, .user, &.{rules_removed}, sent.instructions);
    if (options.skills.len == 0 and sent.skills.len > 0)
        _ = try writeChange(out, options, segment, n, .developer, &.{no_skills}, sent.skills);
    try writeMoved(out, options, segment, n, sent.environment);
}

/// Writes the environment message and a comma when `sent`, history's last one, names another
/// working directory, as `EnvironmentsState::render_diff` of Codex's
/// `core/src/context/world_state/environment.rs` does.
fn writeMoved(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    sent: []const u8,
) json.Error!void {
    if (sent.len == 0) return;
    const end = "</cwd>";
    const start = out.len;
    try itemStart(out, options, segment, n, .user);
    const text = out.len;
    try writeEnvironment(out, options.env);
    const written = out.written()[text..];
    const line = std.mem.indexOf(u8, written, end).? + end.len;
    if (std.mem.startsWith(u8, sent, written[0..line])) {
        out.len = start;
        n.* -= 1;
        return;
    }
    try itemEnd(out);
    try out.byte(',');
}

/// Writes a message of `parts` and a comma, or nothing when `sent` already holds its text.
/// Returns whether it wrote one.
fn writeChange(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    role: Role,
    parts: []const []const u8,
    sent: []const u8,
) json.Error!bool {
    std.debug.assert(parts.len > 0);
    const start = out.len;
    try itemStart(out, options, segment, n, role);
    const text = out.len;
    for (parts) |part| try out.escaped(part);
    std.debug.assert(out.len > text);
    if (std.mem.eql(u8, out.written()[text..], sent)) {
        out.len = start;
        n.* -= 1;
        return false;
    }
    try itemEnd(out);
    try out.byte(',');
    return true;
}

/// The last input item of a summary call: the trigger of the remote summary, or the local
/// summary's prompt as a user message with no id.
pub fn writeSummaryRequest(out: *json.Out, remote: bool) json.Error!void {
    if (remote) return out.raw("{\"type\":\"compaction_trigger\"}");
    try out.raw(
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"",
    );
    try out.escaped(compact_prompt);
    try itemEnd(out);
}

/// The budget of the user prompts a summary keeps, in estimated tokens.
pub fn keptPromptTokens(remote: bool) u64 {
    return if (remote) 64_000 else 20_000;
}

/// The next top-level JSON object of `segment`, comma-joined items, from `at.*`, or null at the
/// end. The segment is JSON the engine wrote or the API sent, so a brace inside a string is
/// always quoted.
pub fn nextItem(segment: []const u8, at: *u32) ?[]const u8 {
    var start = at.*;
    while (start < segment.len and segment[start] != '{') start += 1;
    if (start == segment.len) return null;
    var depth: u32 = 0;
    var quoted = false;
    var escaped = false;
    var i = start;
    while (i < segment.len) : (i += 1) {
        const c = segment[i];
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') quoted = false;
            continue;
        }
        switch (c) {
            '"' => quoted = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) {
                    at.* = i + 1;
                    return segment[start .. i + 1];
                }
            },
            else => {},
        }
    }
    return null;
}

/// Whether `item` is a user prompt a summary keeps: a user message the harness wrote that is
/// neither the environment, the `AGENTS.md` message, nor an earlier summary, as Codex keeps only
/// real user messages.
pub fn keptPrompt(item: []const u8) bool {
    const head = "{\"type\":\"message\",\"id\":\"msg_";
    const user = "\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"";
    if (!std.mem.startsWith(u8, item, head)) return false;
    const at = std.mem.indexOf(u8, item, user) orelse return false;
    // The id holds no quote, so the role follows it directly.
    if (std.mem.indexOfScalar(u8, item[head.len..at], '"') != null) return false;
    const text = item[at + user.len ..];
    if (std.mem.startsWith(u8, text, environment_head)) return false;
    // `AGENTS_MD_FRAGMENT` in Codex's `context/user_instructions.rs`.
    if (std.mem.startsWith(u8, text, instructions_head)) return false;
    // `TurnItem::HookPrompt` in Codex's `protocol/src/items.rs` is no user message.
    if (std.mem.startsWith(u8, text, stop_marker)) return false;
    return !std.mem.startsWith(u8, text, comptime escapeLiteral(summary_prefix ++ "\n"));
}

/// The history message a summary becomes, comma-joined items with ids for segment `segment`:
/// `kept`, the prompts the budget keeps in order, with the context before the last of them,
/// then the summary, `summary-prefix.md` and the text as a user message, or for a remote summary
/// the `compaction` item with its id and encrypted content.
pub fn writeSummary(
    out: *json.Out,
    options: Options,
    segment: u64,
    kept: []const []const u8,
    remote: bool,
    text: []const u8,
    item_id: []const u8,
) json.Error!void {
    var n: u32 = 0;
    for (kept, 0..) |item, i| {
        if (i + 1 == kept.len) {
            if (try writeContext(out, options, segment, &n)) try out.byte(',');
        }
        try out.raw(item);
        try out.byte(',');
    }
    if (kept.len == 0) {
        if (try writeContext(out, options, segment, &n)) try out.byte(',');
    }
    if (remote) {
        try out.raw("{\"type\":\"compaction\"");
        if (item_id.len > 0) {
            try out.raw(",\"id\":");
            try out.string(item_id);
        }
        try out.raw(",\"encrypted_content\":");
        try out.string(text);
        return out.byte('}');
    }
    try itemStart(out, options, segment, &n, .user);
    try out.escaped(summary_prefix ++ "\n");
    try out.escaped(text);
    try itemEnd(out);
}

/// A literal as it reads escaped inside a JSON string.
pub fn escapeLiteral(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var buffer: [text.len * 6]u8 = undefined;
        var out: json.Out = .init(&buffer);
        out.escaped(text) catch unreachable;
        const written = buffer[0..out.len].*;
        return &written;
    }
}

/// A prompt steered into a running turn: one user message.
pub fn writeSteer(
    out: *json.Out,
    options: Options,
    segment: u64,
    text: []const u8,
    files: []const attachments.Attachment,
) json.Error!void {
    var n: u32 = 0;
    try itemStartFiles(out, options, segment, &n, .user, files);
    try out.escaped(text);
    try itemEnd(out);
}

/// Hook texts as Codex CLI 0.178.0 sends them, recorded by running the pinned binary against
/// zeptos-mock with a hook on each event:
/// - Each added context is its own developer message, without a label.
/// - A Stop hook's reason is a user message in a `hook_prompt` element. Codex names the hook's file
///   in `hook_run_id`. A host's callback has none, so the id here is `stop`.
/// - A denied call's result names PreToolUse, without the reason's last full stops.
///
/// zeptos differs in one place: a round's contexts follow its results, where Codex records them
/// before the output of the call they are about.
pub const HookText = enum { context, stop };

const stop_head = "<hook_prompt hook_run_id=\"stop\">";

/// `stop_head` as a JSON string starts with it, which a restart and `keptPrompt` read back.
pub const stop_marker = escapeLiteral(stop_head);

/// One hook text, escaped into `out` without quotes.
pub fn writeHookText(out: *json.Out, text: HookText, value: []const u8) json.Error!void {
    if (text == .context) return out.escaped(value);
    try out.escaped(stop_head);
    // Codex's XML writer leaves quotes in a text as they are.
    for (value, 0..) |c, i| switch (c) {
        '&' => try out.raw("&amp;"),
        '<' => try out.raw("&lt;"),
        '>' => try out.raw("&gt;"),
        else => try out.escaped(value[i..][0..1]),
    };
    try out.escaped("</hook_prompt>");
}

/// The result of a call to `tool` that a PreToolUse hook denied, as text
/// (`core/src/hook_runtime.rs`).
pub fn deniedText(
    gpa: std.mem.Allocator,
    tool: []const u8,
    reason: []const u8,
) error{OutOfMemory}![]u8 {
    std.debug.assert(tool.len > 0);
    const text = std.mem.trimEnd(u8, reason, ".");
    if (std.mem.eql(u8, tool, "exec_command") or std.mem.eql(u8, tool, "apply_patch"))
        return gpa.print("Command blocked by PreToolUse hook: {s}", .{text});
    return gpa.print("Tool call blocked by PreToolUse hook: {s}. Tool: {s}", .{ text, tool });
}

/// The hook texts of a list that the engine keeps, one for each message. No escaped text holds a line
/// feed, so one separates two texts.
pub fn hookParts(list: []const u8) std.mem.TokenIterator(u8, .scalar) {
    return std.mem.tokenizeScalar(u8, list, '\n');
}

/// A message that holds one hook text, `part`, which `writeHookText` escaped: a developer message for
/// a context and a user message for a stop's reason. `n` counts the segment's items.
pub fn writeHookMessage(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    text: HookText,
    part: []const u8,
) json.Error!void {
    std.debug.assert(part.len > 0);
    try itemStart(out, options, segment, n, if (text == .stop) .user else .developer);
    try out.raw(part);
    try itemEnd(out);
}

/// A call output's id: `{prefix}{session}-{segment}-{n}`, `fco_` for a function call and `ctco_`
/// for a custom one.
pub fn writeOutputId(
    out: *json.Out,
    prefix: []const u8,
    session_id: []const u8,
    segment: u64,
    n: u64,
) json.Error!void {
    try out.byte('"');
    try out.raw(prefix);
    try out.escaped(session_id);
    try out.byte('-');
    try out.int(segment);
    try out.byte('-');
    try out.int(n);
    try out.byte('"');
}

/// The request head lines after the request line, as Codex sends them: the media types, the
/// response fields the stream may leave out, the lite marker for a known model's body only, and
/// the session as session, thread, and request id. The exclusions are Codex CLI 0.174.0's
/// (`build_responses_headers` and `with_default_stream_exclusions` in `codex-rs/core/src/
/// client.rs`): the reducer reads no echoed tool catalog, usage attribution, delta sequence
/// number, or reasoning ciphertext before the item is done.
pub fn writeHeaders(out: *json.Out, options: Options) json.Error!void {
    try out.raw("content-type: application/json\naccept: text/event-stream\n");
    try out.raw("x-codex-exclude: tools,usage.attribution\n");
    try out.raw(
        "x-codex-exclude-stream-fields: delta.sequence_number,reasoning.added.encrypted_content\n",
    );
    if (options.known) |k| if (k.lite) try out.raw(
        "x-openai-internal-codex-responses-lite: true\n",
    );
    inline for (.{ "session-id: ", "thread-id: ", "x-client-request-id: " }) |name| {
        try out.raw(name);
        try out.raw(options.session_id);
        try out.byte('\n');
    }
}

/// The full request body. `history` items are serialized input items, or comma-joined groups of
/// them, written verbatim after the base instructions.
pub fn writeBody(out: *json.Out, options: Options, history: []const []const u8) json.Error!void {
    if (options.known) |k| if (k.lite) return writeKnownBody(out, options, k, history);
    try responses.writeHead(out, options.model);
    try out.raw("{\"type\":\"message\",\"id\":\"msg_");
    try out.escaped(options.session_id);
    try out.raw("\",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"");
    try out.escaped(if (options.system.len != 0) options.system else base_instructions);
    try out.raw("\"}]}");
    for (history) |segment| {
        try out.byte(',');
        try out.raw(segment);
    }
    // The local summary offers no tools.
    const local = if (options.summary) |s| !s.remote else false;
    // Agent nodes run the workspace's tools, so the agent tools come with Codex's.
    if (options.agents) std.debug.assert(options.tools);
    const cells = options.code_mode and !local;
    // `exec` as a function: another head, and its parameters in place of its format.
    const function = cells and options.known != null;
    const skipped: u32 = if (function) code_function.skipped else 0;
    const tools: []const u8 = if (local) "" else if (options.code_mode)
        code_catalog[skipped..]
    else if (!options.tools) "" else if (options.known != null) known_catalog else catalog;
    try responses.writeTail(out, .{
        .model = options.model,
        .tools = tools,
        .before = if (function) code_function.head else "",
        .insert = if (cells) options.host_nested else "",
        .insert_at = (if (options.tools) code_exec_end else code_nested_start) - skipped,
        .after = if (function) code_function.parameters else "",
        // Without Codex's tools, `exec` skips its nested tools and resumes at its format.
        .resume_at = if (function)
            code_function.end - skipped
        else if (cells) code_exec_end else null,
        .more = if (options.agents and !local) .{
            .nested = options.code_mode,
            .ctx = &options,
            .write = writeAgents,
        } else null,
        .host_tools = if (options.code_mode or local) "" else options.host_tools,
        .parallel_tool_calls = !local,
        .effort = options.effort,
        .session_id = options.session_id,
        .turn = options.turn,
        .summary = if (options.known) |k| k.summary else true,
        .output_schema = options.output_schema,
        .compaction = compactionMetadata(options.summary),
    });
}

/// The turn metadata's `compaction` object, Codex's for its auto, manual, and mid-turn
/// compactions (`x-codex-turn-metadata` in the captured requests).
fn compactionMetadata(summary: ?Summary) ?responses.Compaction {
    const s = summary orelse return null;
    return .{
        .trigger = if (s.manual) "manual" else "auto",
        .reason = if (s.manual)
            "user_requested"
        else if (s.switched) "comp_hash_changed" else "context_limit",
        .implementation = if (s.remote) "responses_compaction_v2" else "responses",
        .phase = if (s.manual) "standalone_turn" else if (s.pre_turn) "pre_turn" else "mid_turn",
    };
}

/// A known model's body: the catalog in an `additional_tools` item under the `functions`
/// namespace, then the base prompt, the history, and the lite tail.
fn writeKnownBody(
    out: *json.Out,
    options: Options,
    k: Known,
    history: []const []const u8,
) json.Error!void {
    try responses.writeHead(out, k.name);
    // The backend refuses a namespace with no tools, so a turn with none sends no item.
    if (options.code_mode or options.tools or options.host_tools.len > 0) {
        try out.raw("{\"type\":\"additional_tools\",\"id\":\"at_");
        try out.escaped(options.session_id);
        try out.raw(
            "\",\"role\":\"developer\",\"tools\":[{\"type\":\"namespace\",\"name\":\"functions\",\"d" ++
                "escription\":\"\",\"tools\":[",
        );
        // Agent nodes run the workspace's tools, so the agent tools come with Codex's.
        if (options.agents) std.debug.assert(options.tools);
        const tools_start = out.len;
        if (options.code_mode) {
            try out.raw(code_catalog[0..if (options.tools) code_exec_end else code_nested_start]);
            if (options.agents) try writeAgents(&options, out);
            try out.raw(options.host_nested);
            try out.raw(code_catalog[code_exec_end..]);
        } else if (options.tools) {
            try out.raw(known_catalog);
            if (options.agents) try writeAgents(&options, out);
        }
        if (options.host_tools.len > 0 and !options.code_mode) {
            if (out.len > tools_start) try out.byte(',');
            try out.raw(options.host_tools);
        }
        try out.raw("]}]},");
    }
    try out.raw("{\"type\":\"message\",\"id\":\"msg_");
    try out.escaped(options.session_id);
    try out.raw("\",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"");
    try out.escaped(if (options.system.len != 0) options.system else k.prompt());
    try out.raw("\"}]}");
    for (history) |segment| {
        try out.byte(',');
        try out.raw(segment);
    }
    try responses.writeTail(out, .{
        .model = k.name,
        .tools = "",
        .parallel_tool_calls = false,
        .effort = options.effort,
        .session_id = options.session_id,
        .turn = options.turn,
        .lite = true,
        .summary = k.summary,
        .output_schema = options.output_schema,
        .compaction = compactionMetadata(options.summary),
    });
}

/// Writes the agent tools in the session's form: `exec`'s nested entries in Code Mode, and
/// functions otherwise.
fn writeAgents(ctx: *const anyopaque, out: *json.Out) json.Error!void {
    const options: *const Options = @ptrCast(@alignCast(ctx));
    std.debug.assert(options.agents);
    const relative = options.relative_addressing;
    const providers = options.agent_providers;
    if (options.code_mode) return claude.writeAgentNested(out, relative, providers);
    return claude.writeAgentTools(out, relative, providers, .responses);
}

const Role = enum { developer, user };

fn itemStart(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    role: Role,
) json.Error!void {
    return itemStartFiles(out, options, segment, n, role, &.{});
}

/// A message item's head, then `files` as input items before its text part.
fn itemStartFiles(
    out: *json.Out,
    options: Options,
    segment: u64,
    n: *u32,
    role: Role,
    files: []const attachments.Attachment,
) json.Error!void {
    try out.raw("{\"type\":\"message\",\"id\":\"msg_");
    try out.escaped(options.session_id);
    try out.byte('-');
    try out.int(segment);
    try out.byte('-');
    try out.int(n.*);
    n.* += 1;
    try out.raw("\",\"role\":\"");
    try out.raw(@tagName(role));
    try out.raw("\",\"content\":[");
    try attachments.writeResponses(out, files);
    try out.raw("{\"type\":\"input_text\",\"text\":\"");
}

fn itemEnd(out: *json.Out) json.Error!void {
    try out.raw("\"}]}");
}

/// `render_environment` of a full snapshot, escaped into the string `out` writes. The generic
/// harness sends it too.
pub fn writeEnvironment(out: *json.Out, env: Environment) json.Error!void {
    try out.escaped(environment_head ++ "\n");
    inline for (.{
        .{ "cwd", "workdir" },
        .{ "shell", "shell" },
        .{ "current_date", "date" },
        .{ "timezone", "timezone" },
    }) |line| {
        try out.escaped("  <" ++ line[0] ++ ">");
        try xmlEscaped(out, @field(env, line[1]));
        try out.escaped("</" ++ line[0] ++ ">\n");
    }
    try out.escaped("  <filesystem><workspace_roots><root>");
    try xmlEscaped(out, env.workdir);
    try out.escaped(
        "</root></workspace_roots><permission_profile type=\"disabled\"><file_system " ++
            "type=\"unrestricted\" /></permission_profile></filesystem>\n</environment_context>",
    );
}

/// `push_xml_escaped_text`, then JSON escaping.
fn xmlEscaped(out: *json.Out, text: []const u8) json.Error!void {
    // The bytes after the last entity, which go out at the next entity or the end.
    var rest = text;
    const before = out.len;
    for (text, 0..) |c, i| {
        const entity: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            else => continue,
        };
        std.debug.assert(rest.len >= text.len - i);
        try out.escaped(rest[0 .. rest.len - (text.len - i)]);
        try out.raw(entity);
        rest = text[i + 1 ..];
    }
    try out.escaped(rest);
    std.debug.assert(out.len - before >= text.len);
}

fn replaceOnce(
    comptime text: []const u8,
    comptime needle: []const u8,
    comptime with: []const u8,
) []const u8 {
    const at = std.mem.indexOf(
        u8,
        text,
        needle,
    ) orelse @compileError("vendored text lacks " ++ needle);
    return text[0..at] ++ with ++ text[at + needle.len ..];
}

/// Codex's base prompt for a model it does not know, unescaped. The generic harness sends it too.
pub const base_instructions = @embedFile("codex/codex-unknown-model.md");

/// Codex's permission texts, unescaped: the tags around them, the sandbox of full access with
/// network access, and approval policy never. The generic harness sends them too.
pub const permissions = .{
    .open = "<permissions instructions>\n",
    .sandbox = replaceOnce(danger_full_access, "{{ network_access }}", "enabled"),
    .never = never,
    .close = "</permissions instructions>",
};
const prompt_gpt63_astra = @embedFile("codex/known-gpt-6.3-astra.md");
const prompt_gpt62 = @embedFile("codex/known-gpt-6.2-sol.md");
const prompt_gpt61_sol = @embedFile("codex/known-gpt-6.1-sol.md");
const prompt_gpt6_astra = @embedFile("codex/known-gpt-6-astra.md");
const prompt_gpt6_luna = @embedFile("codex/known-gpt-6-luna.md");
const prompt_daybreak = @embedFile("codex/known-gpt-daybreak-blue-latest.md");
const danger_full_access = @embedFile("codex/danger_full_access.md");
const never = @embedFile("codex/never.md");
const tools_json = @embedFile("codex/tools.json");
const apply_patch_json = @embedFile("codex/apply-patch.json");
const code_tools_json = @embedFile("codex/code-tools.json");
const mcp_json = @embedFile("codex/mcp.json");
const compact_prompt = @embedFile("codex/compact-prompt.md");
const summary_prefix = @embedFile("codex/summary-prefix.md");

/// Codex CLI's MCP texts (`mcp.json`), escaped: the header of a direct call's output with its
/// `{seconds}`, the output for a tool the namespace lacks with `{namespace}{name}`, and an
/// `ALL_TOOLS` entry's description with `{description}`, `{instructions}`, and `{declaration}`.
pub const mcp = .{
    .output = stringMember(mcp_json, "output"),
    .unsupported_call = stringMember(mcp_json, "unsupported_call"),
    .all_tools = stringMember(mcp_json, "all_tools"),
};

/// The escaped body of the top-level string member `key` of the JSON object `text`, which writes
/// each member as `"key": "value"`.
fn stringMember(comptime text: []const u8, comptime key: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const start = (std.mem.indexOf(
        u8,
        text,
        "\"" ++ key ++ "\": \"",
    ) orelse @compileError("mcp.json lacks " ++ key)) + key.len + 5;
    var at = start;
    while (text[at] != '"') : (at += 1) {
        if (text[at] == '\\') at += 1;
    }
    const value: [at - start]u8 = text[start..at].*;
    const copy = value;
    return &copy;
}

/// A JSON array's elements, comma-joined, without its brackets.
fn inner(comptime array: []const u8) []const u8 {
    if (array[0] != '[' or array[array.len - 1] != ']') @compileError("not a JSON array");
    return array[1 .. array.len - 1];
}

/// The custom catalog: Codex's `exec_command`, as a Responses function object. The generic
/// harness sends the same tool as a Chat Completions function.
pub const catalog: []const u8 = inner(tools_json);
/// A known model's direct catalog: `exec_command`, then `apply_patch`.
const known_catalog: []const u8 = catalog ++ "," ++ apply_patch_json;
/// The Code Mode catalog, `exec` and `wait`, for both custom and known models.
const code_catalog: []const u8 = inner(code_tools_json);
/// Where `exec`'s description ends in `code_catalog`, after its last nested tool's entry.
const code_exec_end: u32 = blk: {
    @setEvalBranchQuota(100_000);
    const at = std.mem.indexOf(
        u8,
        code_catalog,
        "\",\"format\":",
    ) orelse @compileError("code-tools.json lacks exec's format after its description");
    break :blk at;
};
/// `exec` as a function tool, for an API that takes no custom tool of that name, such as
/// DeepSeek's: `head`, `code_catalog` from `skipped` to `code_exec_end`, `parameters`, and
/// `code_catalog` from `end`, which is `wait`. The parameters are zeptos's own text, since Codex
/// CLI sends `exec` only as a custom tool, and name the argument as the claude harness does.
const code_function: struct {
    head: []const u8,
    skipped: u32,
    parameters: []const u8,
    end: u32,
} = blk: {
    @setEvalBranchQuota(100_000);
    const custom = "{\"type\":\"custom\"";
    if (!std.mem.startsWith(u8, code_catalog, custom)) @compileError(
        "code-tools.json starts with a custom exec",
    );
    const wait = ",{\"type\":\"function\",\"name\":\"wait\"";
    break :blk .{
        .head = "{\"type\":\"function\"",
        .skipped = custom.len,
        .parameters = "\",\"strict\":false,\"parameters\":{\"type\":\"object\"," ++
            "\"properties\":{\"code\":{\"type\":\"string\",\"description\":" ++
            "\"The raw JavaScript source text to run.\"}},\"required\":[\"code\"]," ++
            "\"additionalProperties\":false}}",
        .end = std.mem.indexOf(u8, code_catalog, wait) orelse
            @compileError("code-tools.json lacks wait after exec"),
    };
};
/// Where `exec`'s first nested tool's section starts in `code_catalog`. A request without
/// Codex's tools sends the description up to here, then the host's entries.
const code_nested_start: u32 = blk: {
    @setEvalBranchQuota(100_000);
    const at = std.mem.indexOf(u8, code_catalog, "\\n\\n### `") orelse
        @compileError("code-tools.json lacks exec's first nested tool");
    std.debug.assert(at < code_exec_end);
    break :blk at;
};

const testing = std.testing;

test "the vendored files are the bytes codex/upstream.json records" {
    const Upstream = struct { files: []const struct { file: []const u8, sha256: []const u8 } };
    const upstream = try std.json.parseFromSlice(
        Upstream,
        testing.allocator,
        @embedFile("codex/upstream.json"),
        .{ .ignore_unknown_fields = true },
    );
    defer upstream.deinit();
    const embedded = [_]struct { []const u8, []const u8 }{
        .{ "codex-unknown-model.md", base_instructions },
        .{ "tools.json", tools_json },
        .{ "known-gpt-6.3-astra.md", prompt_gpt63_astra },
        .{ "known-gpt-6.2-sol.md", prompt_gpt62 },
        .{ "known-gpt-6-astra.md", prompt_gpt6_astra },
        .{ "known-gpt-6.1-sol.md", prompt_gpt61_sol },
        .{ "known-gpt-6-luna.md", prompt_gpt6_luna },
        .{ "known-gpt-daybreak-blue-latest.md", prompt_daybreak },
        .{ "code-tools.json", code_tools_json },
        .{ "mcp.json", mcp_json },
        .{ "apply-patch.json", apply_patch_json },
        .{ "danger_full_access.md", danger_full_access },
        .{ "never.md", never },
        .{ "compact-prompt.md", compact_prompt },
        .{ "summary-prefix.md", summary_prefix },
    };
    for (embedded) |file| {
        const recorded = for (upstream.value.files) |f| {
            if (std.mem.eql(u8, f.file, file[0])) break f.sha256;
        } else return error.NotRecorded;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file[1], &digest, .{});
        try testing.expectEqualStrings(recorded, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "each known model sends the prompt and effort Codex sent for it" {
    const Models = []const struct { model: []const u8, file: []const u8, effort: ?[]const u8 };
    const models = try std.json.parseFromSlice(
        Models,
        testing.allocator,
        @embedFile("codex/models.json"),
        .{ .ignore_unknown_fields = true },
    );
    defer models.deinit();
    const files = [_]struct { []const u8, []const u8 }{
        .{ "known-gpt-6.3-astra.md", prompt_gpt63_astra },
        .{ "known-gpt-6.2-sol.md", prompt_gpt62 },
        .{ "known-gpt-6-astra.md", prompt_gpt6_astra },
        .{ "known-gpt-6.1-sol.md", prompt_gpt61_sol },
        .{ "known-gpt-6-luna.md", prompt_gpt6_luna },
        .{ "known-gpt-daybreak-blue-latest.md", prompt_daybreak },
    };
    try testing.expectEqual(8, models.value.len);
    for (models.value) |m| {
        const k = known(m.model).?;
        const text = for (files) |f| {
            if (std.mem.eql(u8, f[0], m.file)) break f[1];
        } else return error.UnknownFile;
        try testing.expectEqualStrings(text, k.prompt());
        try testing.expectEqualStrings(m.effort.?, k.effort);
    }
}

test "a custom model's first request carries Codex's prompt, the permissions, the environment, and the catalog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const options: Options = .{
        .model = "custom-gpt",
        .env = .{
            .workdir = "/workdir",
            .shell = "bash",
            .date = "2026-11-20",
            .timezone = "Etc/UTC",
        },
        .session_id = "s1",
    };
    const buffer = try a.alloc(u8, 96 << 10);
    var segment: json.Out = .init(buffer[0 .. 16 << 10]);
    try writePrompt(&segment, options, 0, "ping", &.{}, true);
    var out: json.Out = .init(buffer[16 << 10 ..]);
    try writeBody(&out, options, &.{segment.written()});

    const Body = struct {
        model: []const u8,
        input: []const struct { role: []const u8, content: []const struct { text: []const u8 } },
        tools: []const struct { name: []const u8 },
        prompt_cache_key: []const u8,
    };
    const body = try std.json.parseFromSliceLeaky(
        Body,
        a,
        out.written(),
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqualStrings("custom-gpt", body.model);
    try testing.expectEqual(4, body.input.len);
    try testing.expectEqualStrings(base_instructions, body.input[0].content[0].text);
    try testing.expectEqualStrings("developer", body.input[1].role);
    try testing.expect(
        std.mem.startsWith(u8, body.input[1].content[0].text, "<permissions instructions>\n"),
    );
    try testing.expect(
        std.mem.indexOf(u8, body.input[1].content[0].text, "Network access is enabled.") != null,
    );
    try testing.expectEqualStrings(
        "<environment_context>\n  <cwd>/workdir</cwd>\n  <shell>bash</shell>\n  " ++
            "<current_date>2026-11-20</current_date>\n  <timezone>Etc/UTC</timezone>\n  " ++
            "<filesystem><workspace_roots><root>/workdir</root></workspace_roots><permission_pro" ++
            "file type=\"disabled\"><file_system type=\"unrestricted\" " ++
            "/></permission_profile></filesystem>\n</environment_context>",
        body.input[2].content[0].text,
    );
    try testing.expectEqualStrings("ping", body.input[3].content[0].text);
    try testing.expectEqual(1, body.tools.len);
    try testing.expectEqualStrings("exec_command", body.tools[0].name);
    try testing.expectEqualStrings("s1", body.prompt_cache_key);
}

test "a known model's request without tools sends no empty namespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var options: Options = .{
        .model = "gpt-6-luna",
        .known = known("gpt-6-luna").?,
        .env = .{ .workdir = "/w", .shell = "bash", .date = "d", .timezone = "t" },
        .session_id = "s1",
        .tools = false,
    };
    const Body = struct {
        input: []const struct { type: ?[]const u8 = null, role: []const u8, tools: ?[]const struct {
            name: []const u8,
            tools: []const struct { name: []const u8 },
        } = null },
    };
    const buffer = try a.alloc(u8, 96 << 10);
    var out: json.Out = .init(buffer);
    try writeBody(&out, options, &.{});
    var body = try std.json.parseFromSliceLeaky(Body, a, out.written(), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(1, body.input.len);
    try testing.expectEqualStrings("developer", body.input[0].role);
    try testing.expect(body.input[0].tools == null);

    // A host tool alone still goes under the `functions` namespace.
    options.host_tools = "{\"type\":\"function\",\"name\":\"weather\"}";
    out = .init(buffer);
    try writeBody(&out, options, &.{});
    body = try std.json.parseFromSliceLeaky(Body, a, out.written(), .{ .ignore_unknown_fields = true });
    try testing.expectEqual(2, body.input.len);
    try testing.expectEqualStrings("additional_tools", body.input[0].type.?);
    try testing.expectEqualStrings("functions", body.input[0].tools.?[0].name);
    try testing.expectEqualStrings("weather", body.input[0].tools.?[0].tools[0].name);
}

test "a later prompt is the prompt alone, and xml text is escaped" {
    var buffer: [8192]u8 = undefined;
    var out: json.Out = .init(&buffer);
    const options: Options = .{
        .model = "m",
        .env = .{ .workdir = "/a&b", .shell = "bash", .date = "d", .timezone = "t" },
        .session_id = "s",
    };
    try writePrompt(&out, options, 4, "again", &.{}, false);
    const Items = []const struct {
        id: []const u8,
        role: []const u8,
        content: []const struct { text: []const u8 },
    };
    const wrapped = try std.mem.concat(testing.allocator, u8, &.{ "[", out.written(), "]" });
    defer testing.allocator.free(wrapped);
    const parsed = try std.json.parseFromSlice(
        Items,
        testing.allocator,
        wrapped,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try testing.expectEqual(1, parsed.value.len);
    try testing.expectEqualStrings("msg_s-4-0", parsed.value[0].id);
    try testing.expectEqualStrings("user", parsed.value[0].role);
    try testing.expectEqualStrings("again", parsed.value[0].content[0].text);

    // The five XML characters are escaped in the environment.
    out = .init(&buffer);
    try writePrompt(&out, options, 0, "x", &.{}, true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "<cwd>/a&amp;b</cwd>") != null);
}

test "the catalog's tools have their effects, and only a known model's has apply_patch" {
    try testing.expectEqual(
        claude.Effect.external,
        toolInfo("exec_command", false, false).?.effect,
    );
    try testing.expect(toolInfo("view_image", false, false) == null);
    try testing.expect(toolInfo("Bash", true, false) == null);
    try testing.expect(toolInfo("apply_patch", false, false) == null);
    try testing.expectEqual(claude.Effect.external, toolInfo("apply_patch", true, false).?.effect);
    // Code Mode admits only its two entry points: the direct tools run inside cells.
    try testing.expectEqual(claude.Effect.external, toolInfo("exec", false, true).?.effect);
    try testing.expectEqual(claude.Effect.external, toolInfo("wait", true, true).?.effect);
    try testing.expect(toolInfo("exec_command", false, true) == null);
    try testing.expect(toolInfo("exec", true, false) == null);
}
