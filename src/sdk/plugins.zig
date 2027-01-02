//! The features a session can have, each added with `Client.init`'s `plugins`. After the
//! TypeScript package's `zeptos/plugins` (`bindings/ts/src/plugins/`).
const std = @import("std");
const plugin = @import("plugin.zig");

pub const WorkspaceOptions = struct {
    /// The directory the tools run in. Relative paths in tool calls resolve against it.
    root: []const u8,
    /// Reads the rules and skills written for coding agents when a session opens, as `zeptos exec`
    /// does: `AGENTS.md`, `CLAUDE.md`, and `SKILL.md` files of `root`, of the directories above it,
    /// and of the user's home directory, as `HOME` and `CODEX_HOME` of the client's `environ_map`
    /// name it. The `plain` harness takes none.
    rules: bool = false,
    /// Whether `rules` lists the same skills with their descriptions on every harness: those in
    /// the `skills` directories of `.agents`, `.claude`, and `.codex`. By default, each harness
    /// lists those its own client does. Without `rules`, it does nothing.
    shared_skills: bool = false,
};

/// Returns a plugin that runs the harness's Read, Write, Edit, and Bash tools in `root`
/// through the native host's workspace, and tells the model about the
/// directory.
pub fn workspace(options: WorkspaceOptions) plugin.Plugin {
    std.debug.assert(options.root.len > 0);
    return .{ .id = "workspace", .workspace = .{
        .root = options.root,
        .rules = options.rules,
        .shared_skills = options.shared_skills,
    } };
}

/// The plugins a client gives each session unless its own plugins replace them, as the
/// TypeScript package's `defaults()` (`bindings/ts/src/plugins/defaults.ts`): a workspace in the
/// current directory, as `zeptos exec` has, a `sandbox` with the defaults, and `codeMode`. The
/// default Code Mode runs on the claude and codex harnesses, with or without a workspace, and
/// never refuses a session. TypeScript's `zeptos/lite` defaults to none, which is
/// `.defaults = &.{}` here, since Zig links only what a program references and needs no second
/// module for it.
pub const defaults = [_]plugin.Plugin{
    workspace(.{ .root = "." }),
    sandbox(.{}),
    codeMode(),
};

pub const HandOptions = struct {
    /// Exact workspace tool names. Null permits all, an empty list permits none.
    allowed_tools: ?[]const []const u8 = null,
    /// With `id`, what the hand is good for, such as `16 cores and Docker, for full test runs`.
    /// Sessions on another hand then offer the model `run_on_hand`, which runs a command here with
    /// the files of the session's workspace and brings back what the command changed. Both
    /// workspaces are clones of one git repository. `allowed_tools`, if set, needs `sh.command`.
    /// Agents reach the hand too, with the files of the hand that they run on.
    description: ?[]const u8 = null,
    /// A unique plugin id. Named hands attach on first use and stay open for the session. One hand
    /// of a client may have none if each other one has a `description`. Every turn then runs on it,
    /// and the others only take `run_on_hand` calls.
    id: ?[]const u8 = null,
    /// A hand that listens at `url`, `ws://HOST:PORT` or `wss://HOST`, with `token` as its bearer.
    /// A link that drops is dialed again, and the hand's kept replies resume its calls while the
    /// hand's process lives. After a restart of the hand, a call it held has an unknown outcome.
    url: ?[]const u8 = null,
    token: []const u8 = "",
    /// With `url`, sent with each WebSocket upgrade, such as the `authorization` a private address
    /// asks for. With `authorization`, `token` travels in `x-zeptos-hand-token` instead.
    headers: []const std.http.Header = &.{},
    /// With `url`, a PEM file of the certificates `wss://` trusts in place of the system's.
    ca_file: ?[]const u8 = null,
    /// Or the hand the process `command` starts under `sh -c`, over its stdin and stdout.
    command: ?[]const u8 = null,
    /// The local directory whose facts the harness reports, besides the hand's workspace.
    root: []const u8 = ".",
    /// The directory the hand works in, as the hand reports it. With it the model is called without
    /// the hand, and the first tool call connects to it or starts its command. A hand that reports
    /// another directory runs nothing. Null attaches the hand before the model call.
    workspace: ?[]const u8 = null,
    /// With `workspace`, closes the connection or ends the command's process this many
    /// milliseconds after a turn that used the hand. The next tool call reaches it again.
    /// Null keeps the hand until the session closes.
    idle_ms: ?u32 = null,
    /// Whether agents inherit the session's hand, or `isolate` gives each a hand of its own.
    /// `isolate` needs `workspace` and `command`, which starts again for each agent.
    /// `ZEPTOS_AGENT_SESSION` in the command's environment names the agent's session, or for an
    /// agent that another one started, the session of the agent below the root. It is unset for the
    /// root. Every hand works in `workspace`, on a machine of its own or on one they share. An
    /// agent's hand ends when its session closes.
    scope: plugin.Hand.Scope = .inherit,
    /// Where Code Mode cells run. With `brain`, they run in this process and only their tool calls
    /// go to the hand. With `hand`, each script also runs in the hand's sandbox, and none falls
    /// back to this process: this process keeps the session's loop, journal, and snapshots, so a
    /// script still thaws after this process restarts. A message or a cancel does not wait for a
    /// script. A hand that restarts ends the scripts it ran, and one older than 0.6.6 fails each
    /// script with a text that says so. A client's hands all name the same place, and `hand` takes
    /// no sandbox plugin with `files` or an `image`.
    cells: plugin.Hand.Cells = .brain,
};

/// Returns a plugin that attaches each session to a hand, which runs the tool calls of any harness but
/// plain side by side, as `zeptos exec --runner-connect` and `--hand` do. With `max_depth`,
/// the cells run here, where the agent tools are, and every agent's calls go to the hand. Each
/// turn ends on the hand with `CancelTurn`. The TypeScript package's `hand()`, without its
/// `connect`: Zig has no WebSocket type for one to return, so a host whose hand dials in serves
/// that connection on a loopback port and names it in `url`.
pub fn hand(options: HandOptions) plugin.Plugin {
    std.debug.assert(options.root.len > 0);
    if (options.workspace) |path| std.debug.assert(path.len > 0);
    if (options.idle_ms != null) std.debug.assert(options.workspace != null);
    if (options.description) |text| std.debug.assert(text.len > 0);
    if (options.description != null) std.debug.assert(options.id != null);
    if (options.scope == .isolate) {
        std.debug.assert(options.workspace != null and options.command != null);
        std.debug.assert(options.id == null);
    }
    return .{
        .id = options.id orelse "hand",
        .workspace = .{
            .root = options.root,
            .hand = .{
                .allowed_tools = options.allowed_tools,
                .description = options.description,
                .id = options.id,
                .url = options.url,
                .token = options.token,
                .headers = options.headers,
                .ca_file = options.ca_file,
                .command = options.command,
                .workspace = options.workspace,
                .idle_ms = options.idle_ms,
                .scope = options.scope,
                .cells = options.cells,
            },
        },
    };
}

/// Returns a plugin that streams each session's deltas live, with seq 0, as the TypeScript
/// package's `stream()` does: assistant text and, with `tool_input`, each tool call's input.
pub fn stream(options: plugin.Stream) plugin.Plugin {
    return .{ .id = "stream", .stream = options };
}

pub const ToolOptions = struct {
    /// The tool's name, an identifier unique among the client's tools, such as `music`.
    name: []const u8,
    /// The tool's actions, each with its own `run`, and an action's `name` an identifier. Empty
    /// makes the plugin one tool, from the fields below.
    actions: []const plugin.Tool = &.{},
    /// What the tool does, for the model, without `actions`.
    description: []const u8 = "",
    /// The JSON Schema of the tool's input without `actions`, as the JSON text of an object
    /// schema.
    input_schema: []const u8 = "{\"type\":\"object\"}",
    /// What running the tool does, without `actions`.
    effect: plugin.Effect = .external,
    /// Whether a call lasts until its work ends, without `actions`, as `plugin.Tool.waits`.
    waits: bool = false,
    /// Whether agents can call the tool too, as `plugin.Tool.agents`.
    agents: bool = false,
    /// Runs each call of the tool, needed without `actions`.
    run: ?plugin.Run = null,
};

/// Returns a plugin that offers one tool the host runs, as the TypeScript package's `tool()`.
/// With `actions`, a Code Mode cell calls each as `tools.<name>.<action>(input)`, and a direct
/// call names it `<name>__<action>`, since the model APIs allow no dot in a tool name. Without,
/// the model calls the tool `name`.
pub fn tool(options: ToolOptions) plugin.Plugin {
    std.debug.assert(identifier(options.name));
    for (options.actions) |action| std.debug.assert(identifier(action.name));
    if (options.actions.len > 0) return .{
        .id = options.name,
        .tools = options.actions,
        .namespaced = true,
    };
    std.debug.assert(options.run != null);
    return .{ .id = options.name, .tool = .{
        .name = options.name,
        .description = options.description,
        .input_schema = options.input_schema,
        .effect = options.effect,
        .waits = options.waits,
        .agents = options.agents,
        .run = options.run,
    } };
}

/// Whether `text` is a JavaScript identifier of ASCII letters, digits, `_`, and `$`, which
/// `tools.<name>.<action>` needs. A `__` would split the name differently on the way back.
fn identifier(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    if (std.mem.indexOf(u8, text, "__") != null) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') return false;
    return true;
}

/// Returns a plugin that configures the session's Zembed sandbox, as the TypeScript package's
/// `sandbox()` does: JavaScript, files under `/workspace`, a shell, and Python, which cells reach
/// as `tools.fs`, `tools.sh`, and `tools.py`. Each engine builds its own sandbox at its first
/// cell, so sessions never share files. `files` seeds `/workspace` with files by absolute path,
/// and `image` gives every cell globals from `zeptos.images.build`. The caller keeps both for
/// the client's life. `defaults` has the plugin, and a session without it builds the sandbox
/// with the defaults, no files, and no image.
pub fn sandbox(options: plugin.Sandbox) plugin.Plugin {
    if (options.image) |image| std.debug.assert(image.len > 0);
    return .{ .id = "sandbox", .sandbox = options };
}

/// Returns a plugin that turns on Code Mode, as the TypeScript package's `codeMode()` does. The
/// model gets `exec` and `wait` instead of its tools, and calls each tool from inside a cell as
/// `tools.<name>(input)`, or a `tool` plugin's action as `tools.<name>.<action>(input)`. Cells
/// run in the session's sandbox, which `sandbox` configures. `defaults` has the plugin, and
/// then Code Mode runs on the claude and codex harnesses. As a client plugin, it requires Code
/// Mode: a session without a workspace runs it too, with the plugins' tools alone, and a session
/// that cannot run it fails with `CodeModeUnavailable` instead of running direct calls. A
/// session's `orchestration = .direct` still turns Code Mode off.
pub fn codeMode() plugin.Plugin {
    return .{ .id = "codeMode", .code_mode = true };
}

/// Returns a plugin that folds each event `Session.next` returns into a Harbor ATIF trajectory,
/// which `Session.trajectory` returns, as the TypeScript package's `trajectory()` adds
/// `session.trajectory.get`. With `child_events`, each agent's events go to its embedded
/// trajectory.
pub fn trajectory() plugin.Plugin {
    return .{ .id = "trajectory", .trajectory = true };
}
