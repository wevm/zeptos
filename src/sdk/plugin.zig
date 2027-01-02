//! The contract of a plugin, which adds a capability to every session of a client: tools the
//! model can call and the function that runs them, or the workspace that runs the harness's own
//! tools. After the TypeScript package's `Plugin` (`bindings/ts/src/Plugin.ts`). TypeScript
//! plugins also add namespaces of actions to a client or a session, which Zig has no type to
//! merge into, so a Zig plugin has none, and `Client` and `Session` methods take their place,
//! such as `Session.trajectory` for `session.trajectory.get`.
const std = @import("std");
const host = @import("host");

pub const Plugin = struct {
    /// The plugin's name, unique within a client, such as `tools`.
    id: []const u8,
    /// Tools the model can call, after the harness's own. Each tool's `run` runs it, else `run`.
    tools: []const Tool = &.{},
    /// Runs one call of a tool in `tools` without its own `run`.
    run: ?Run = null,
    /// One more tool, held in the plugin, as `plugins.tool` declares a tool without actions.
    tool: ?Tool = null,
    /// The model calls each tool `<id>__<name>`, and a Code Mode cell `tools.<id>.<name>`, as
    /// `plugins.tool` declares its actions.
    namespaced: bool = false,
    /// Where the harness's Read, Write, Edit, and Bash tools run, and every call of a tool no
    /// plugin declares. Only named hands may share the workspace slot. Without one, the harness
    /// offers none of its own tools and says nothing about the machine.
    workspace: ?Workspace = null,
    /// Streams the session's deltas live: `next` returns `assistant.delta` and, with
    /// `tool_input`, `tool.input.delta` with seq 0 and `live` set. One plugin of a client at most
    /// streams.
    stream: ?Stream = null,
    /// Turns on Code Mode: the claude and codex harnesses offer the model `exec` and `wait` in
    /// place of their tools, and the model calls them from JavaScript cells that run in the
    /// session's sandbox. One plugin of a client at most turns it on.
    code_mode: bool = false,
    /// The session's Zembed sandbox, which runs its cells. One plugin of a client at most
    /// configures it.
    sandbox: ?Sandbox = null,
    /// Folds the events `Session.next` returns into a trajectory, which `Session.trajectory`
    /// returns.
    trajectory: bool = false,
    /// The MCP servers whose tools `tools` holds. A tool names its server in `Tool.server`.
    servers: []const McpServer = &.{},
};

/// An MCP server a plugin serves tools of.
pub const McpServer = struct {
    /// The server's name, unique within a client, such as `docs`.
    name: []const u8,
    /// The server's instructions for the model, from its `initialize` result, or empty.
    instructions: []const u8 = "",
};

/// A session's Zembed sandbox: JavaScript, files under `/workspace`, a shell, and Python, which
/// cells reach as `tools.fs`, `tools.sh`, and `tools.py`.
pub const Sandbox = struct {
    /// Files the sandbox starts with, by absolute path under `/workspace`, as text or bytes.
    /// Cells read and edit them, and an edit stays in the session's sandbox. The caller owns the
    /// paths and bytes, which must outlive the client. `Session.open` returns
    /// `error.InvalidCommand` for a path outside `/workspace`, with an empty, `.`, or `..` part,
    /// named twice, or that is also a directory of another file, and for more than
    /// `max_files` files. A checkpoint restores only with the same files.
    files: []const File = &.{},
    /// A runtime image from `zeptos.images.build`, Zembed's `images.build`, whose setup scripts
    /// define globals every cell starts with. Null starts each cell from Zembed's own realm. The
    /// caller owns the bytes, which must outlive the client. A checkpoint restores only with the
    /// same image bytes.
    image: ?[]const u8 = null,
    /// Interrupt checks across all runs of a cell, or 0 for Zembed's fuel ceiling.
    interrupt_checks: u64 = 1_000_000,
    /// The most bytes a cell's heap may hold.
    memory_bytes: u64 = 64 << 20,

    /// A file the sandbox starts with: its path, such as `/workspace/parts/bass.txt`, and its
    /// bytes.
    pub const File = host.cell.Cells.File;

    /// The most files `files` may hold, so the check of their paths stays within 2^19 pairs.
    pub const max_files = 1024;
};

/// How a session streams its deltas.
pub const Stream = struct {
    /// Whether tool calls stream their input as the model writes it.
    tool_input: bool = false,
};

/// A tool the model can call, run by the plugin that declares it.
pub const Tool = struct {
    /// The tool's name, unique within a client.
    name: []const u8,
    /// What the tool does, for the model.
    description: []const u8,
    /// The JSON Schema of the tool's input, as the JSON text of an object schema.
    input_schema: []const u8,
    /// What running the tool does. The engine runs `none` calls beside each other, and asks the
    /// client's permit before the others in `ask` mode.
    effect: Effect = .external,
    /// Whether a call lasts until its work ends, however long that takes, as a clone does. It then
    /// runs on a task of its own, beside the session, which still reads its inbox and renews its
    /// lease. A cancel cancels the task, so `run` must return `error.Canceled` from its waits. A
    /// Code Mode script that awaits the call does not yield. Without it, a call holds the session
    /// until it returns.
    waits: bool = false,
    /// Whether the session's agents can call the tool too. An agent runs it from its own thread,
    /// beside its other calls and those of other agents, so `run` must be safe to call from several
    /// threads at once. A cancel cancels the task, as with `waits`. `ToolCall.session_id` then
    /// names the agent. TypeScript and Swift offer agents every tool, since one thread runs them.
    agents: bool = false,
    /// The MCP server in `Plugin.servers` that serves the tool, or empty. An MCP tool is named
    /// `mcp__<server>__<tool>`, and its call returns the server's `CallToolResult` as JSON in
    /// `Result.text`, which the harness frames as Claude Code or Codex CLI frames it.
    server: []const u8 = "",
    /// Runs the tool's calls in place of its plugin's `run`.
    run: ?Run = null,
};

/// `external` changes something outside the session, `idempotent` is safe to run again, and
/// `none` changes nothing.
pub const Effect = enum { external, idempotent, none };

pub const Run = struct {
    ctx: ?*anyopaque = null,
    /// Returns the text the model reads. A returned error reaches the model as an error result
    /// whose text is the error's name.
    call: *const fn (ctx: ?*anyopaque, call: ToolCall) anyerror!Result, // tidy: vtable
};

/// One call of a plugin's tool. Every slice lives until the call returns.
pub const ToolCall = struct {
    /// The model's id for the call.
    call_id: []const u8,
    /// Pass to `append_fenced` to reject a write after takeover. Null without a lease.
    fence: ?@import("store.zig").Store.Fence = null,
    /// Zembed's stable receipt key for a cell call, or null for a direct call.
    operation_id: ?[]const u8 = null,
    name: []const u8,
    /// The JSON the model wrote, without the whitespace it streamed between tokens, matching the
    /// tool's `input_schema`.
    input: []const u8,
    /// The request the call belongs to, or empty for an agent's call.
    request_id: []const u8,
    /// The session whose agent made the call.
    session_id: []const u8,
    /// Freed once the call's result is sent, so a result can be allocated here.
    arena: std.mem.Allocator,
};

/// What a tool call returns to the model.
pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
};

/// A directory where the harness's tools run, or a hand that runs them.
pub const Workspace = struct {
    /// Resolved against the current directory when a session opens. With `hand`, the directory
    /// whose facts the harness reports, besides the hand's workspace.
    root: []const u8,
    /// Whether a session reads the rules and skills of `root` and of the user.
    rules: bool = false,
    /// Whether `rules` lists the same skills on every harness.
    shared_skills: bool = false,
    /// The hand that runs the calls in place of `root`, as `zeptos exec --runner-connect` or `--hand`.
    hand: ?Hand = null,
};

/// A hand to attach each session to: one that listens at `url`, or the process `command` starts.
pub const Hand = struct {
    allowed_tools: ?[]const []const u8 = null,
    /// What the hand is good for. The model reads it and can run commands there.
    description: ?[]const u8 = null,
    /// The session and turn selector. Null attaches one unnamed hand at session open.
    id: ?[]const u8 = null,
    /// `ws://HOST:PORT` or `wss://HOST`, with the hand's `token`. Null with `command`.
    url: ?[]const u8 = null,
    token: []const u8 = "",
    /// Sent with each WebSocket upgrade to `url`.
    headers: []const std.http.Header = &.{},
    /// A PEM file of the certificates `wss://` trusts in place of the system's.
    ca_file: ?[]const u8 = null,
    /// Started under `sh -c`, speaking one JSON frame a line on its stdin and stdout, such as
    /// `ssh HOST zeptos hand --stdio`. Null with `url`.
    command: ?[]const u8 = null,
    /// The directory the hand will report. With it the hand is reached with the first tool call.
    workspace: ?[]const u8 = null,
    /// How long after a turn a hand with `workspace` is let go. Null keeps it.
    idle_ms: ?u32 = null,
    /// With `isolate`, each agent starts `command` for itself.
    scope: Scope = .inherit,
    /// With `hand`, the cells of the session and of its agents run on their hand.
    cells: Cells = .brain,

    /// Whether agents run their calls on the session's hand or on hands of their own.
    pub const Scope = enum { inherit, isolate };

    /// Whose sandbox runs the Code Mode cells.
    pub const Cells = enum { brain, hand };
};
