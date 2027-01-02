//! The agent tree's semantics, shared by every host: the agent tools (`claude/agents.json`) served
//! over
//! `core.tree`, each node's record (its role, task, output contract, model, result, usage, and
//! mailbox), the prompts a node's engine receives, the completions that go to a parent, and the
//! tree's log rows. No I/O, no clock, no entropy, and no threads: a host owns the sessions, runs
//! the drives, and blocks where `interrupt_agent` waits, and reaches this table under its own
//! lock. The table asks the host through `Hooks` to give a node a drive, to kick a node out of a
//! Bash wait, to stop a node's session, and to append a log row. The native host
//! (`src/host/tree.zig`) runs it on threads, and `zeptos-tree.wasm` (`src/tree/wasm.zig`) runs
//! it for JavaScript hosts.
//!
//! Model: `specs/010-tree` (E1 to E6). Every rule the core owns is a `core.tree.step` here: spawn,
//! message, read, finish, deliver, routed, interrupt, close, stop_next, and stopped.
//! The tool texts, prompts, receipts, and refusals are zeptos's own. Replay records the
//! requests of agent sessions in `tests/golden/claude-direct-agents-*`.
//!
//! Design choices:
//! - Model and host requests share completion routes within one tree. A foreground child can
//!   start empty. An assignment reports to its parent unless the caller names other recipients.
//! - A parent receives model-created children's completions (D-3) as an `<agent_completion
//!   agent_id="N" status="…" />` marker after the completion prompt, and a list entry ends with
//!   `depth` and `relation` (D-6).
//! - No agent waits on another (jxom, 2026-11-22), so there is no `wait_agent`. A child's
//!   default assignment reports to its parent: steered into a running turn, so it reaches the model
//!   at its next step, or starting a turn of an idle parent. Agents reach each other with
//!   `send_agent_message`, `interrupt_agent`, and `close_agent`. A completion that arrives while a
//!   tool call runs, such as the one an `interrupt_agent` causes, goes into the model call with
//!   that call's answer. A steer the turn had not read when it failed or was cancelled goes again
//!   under the request id suffix `~N`. One the process died before reading is lost, as an unread
//!   message is.
//! - `submit_result` checks the schemas that `output_contract` builds (type, enum, properties,
//!   required, additionalProperties, items), not all of JSON Schema.
//! - A node runs on its parent's provider and harness, unless the host (`ChildOptions.provider`)
//!   or `spawn_agent` names another one. The host places what a call names (`Context.place`),
//!   since it alone knows the models. A `harness` in `spawn_agent` may only name the caller's.
//!   The row of a node on another provider than the root's holds its session under `agent`, where
//!   versions that know one provider per tree miss it and refuse the log. They would otherwise
//!   send the node's history to the root's provider.
//! - A `label` in `spawn_agent` is one of `Config.labels`, which only the host reads a meaning into.
//!   The tree keeps it with the node, and refuses one that the tool does not list.
//! - With `relative_addressing`, `send_agent_message` takes `"parent"` for the caller's parent
//!   and `list_agents` a `relation` filter over `State.relation` (D-7). Off, agents are
//!   addressed by id only.
//! - The host talks to a child alone (jxom, 2026-11-22, D-9). A turn the host's prompt starts on
//!   a child, request id `host-message-N`, is a conversation: its prompt carries no
//!   `submit_result` reminder, its result goes to no parent, and completions wait for the turn
//!   after it. A host steer into a turn the parent assigned joins that turn without the
//!   reminder, and that turn's result goes to the parent.
//! - An agent spawns in a conversation with the host (jxom, 2026-11-23, D-10). The host spawns
//!   the child for it, since the core counts no conversation as a turn, and the child is the
//!   agent's own. Its completions go into the agent's conversations, request id
//!   `host-message-agent-completion-N.R`: steered into a running one, or starting one when the
//!   agent is idle, and waiting out an assigned turn. So their answer stays with the agent, and
//!   its parent hears nothing.
//! - Any agent messages any other, whatever their relation, the root included (jxom,
//!   2026-11-22, D-2). A message to the root waits in its mail and goes as a completion does:
//!   steered into its running turn or starting one, request id `agent-message-N` with N the
//!   message id, as the bare prompt. A delegate message to the root is refused, since nothing
//!   manages it. `list_agents` lists the root first, as foreground agent 0, and lists the
//!   caller under `include_self` whatever its status.
//! - The log holds each message until the turn that read it ends. A restart posts the ones that the
//!   target's journal does not hold. A message that a failed turn did not read goes out again under
//!   `agent-message-N~M`, where M counts the attempts.
const std = @import("std");
const core = @import("core");

const tree = core.tree;
pub const Id = tree.Id;
const Value = std.json.Value;
const assert = std.debug.assert;

pub const Error = error{OutOfMemory};

/// What the table asks of its host. Each call happens with the host's lock held.
pub const Hooks = struct {
    ctx: ?*anyopaque,
    /// Reserve the host's directory before a new range of ids becomes visible.
    reserve: ?*const fn (?*anyopaque, u32) Error!void = null,
    /// Node `id` has mail: a child needs a drive, the root a wake. False when no drive runs and
    /// none can start, so nothing would ever take the mail.
    post: *const fn (ctx: ?*anyopaque, id: Id) bool,
    /// Node `id` was told to interrupt or close: stop what its session waits on, such as Bash.
    kick: *const fn (ctx: ?*anyopaque, id: Id) void,
    /// Stops node `id`'s session and returns once it stopped. Its record has `close` set.
    stop: *const fn (ctx: ?*anyopaque, id: Id) void,
    /// Appends a row to the tree's log, or ignores it when the tree keeps none. A row goes out
    /// before what it records takes effect elsewhere, such as a completion in the parent's mail.
    save: *const fn (ctx: ?*anyopaque, row: []const u8) void,
};

pub const Config = struct {
    max_depth: u8,
    /// Who may manage whom by kinship (`specs/010-tree/README.md`, amended E4). The default is
    /// strict ancestors only.
    policy: tree.Policy = .{},
    /// The most nodes the table holds, the root included.
    max_nodes: u32 = 256,
    /// The most unread messages a node holds (E2), 64 by default.
    unread: u32 = tree.default_unread,
    /// `send_agent_message` takes `"parent"` and `list_agents` a `relation` filter (D-7). The
    /// root's `settings` carry the same flag, so the harness offers the matching schemas.
    relative_addressing: bool = false,
    /// The root's harness, which every node on the root's provider runs.
    harness: Harness = .claude,
    /// The labels that `spawn_agent` takes, as `agent_labels` in the engine's settings. They outlive
    /// the table.
    labels: []const []const u8 = &.{},
};

/// The harnesses, which all offer the agent tools. `zt_open` takes the value as an index, so a new
/// one goes last.
pub const Harness = enum(u8) { claude, codex, grok, generic, gemini, plain };

pub const Usage = struct { turns: u32 = 0, input: u64 = 0, output: u64 = 0 };

const max_targets = 16;
const Route = struct {
    ids: [max_targets]Id = @splat(0),
    len: u8 = 0,

    fn slice(route: *const Route) []const Id {
        return route.ids[0..route.len];
    }

    fn add(route: *Route, id: Id) void {
        if (std.mem.indexOfScalar(Id, route.slice(), id) != null) return;
        assert(route.len < max_targets);
        route.ids[route.len] = id;
        route.len += 1;
    }
};

// A request keeps one result until each recipient starts its own private turn.
const Report = struct {
    serial: u64,
    key: []const u8,
    targets: Route,
    deferred: Route = .{},
    reply: ?[]const u8 = null,
    text: ?[]const u8 = null,

    fn free(report: Report, gpa: std.mem.Allocator) void {
        gpa.free(report.key);
        if (report.reply) |reply| gpa.free(reply);
        if (report.text) |text| gpa.free(text);
    }
};

/// A mailbox entry: a command for the node's engine, a child whose completion it receives, or a
/// deferred message, whose closing reminder depends on the node's state when its turn starts.
pub const Mail = union(enum) {
    command: []u8,
    submission: struct { id: []u8, command: []u8, steer: bool },
    completion: Id,
    message: struct { prompt: []u8, id: u64, peer: bool },

    fn free(m: Mail, gpa: std.mem.Allocator) void {
        switch (m) {
            .command => |c| gpa.free(c),
            .submission => |s| {
                gpa.free(s.id);
                gpa.free(s.command);
            },
            .completion => {},
            .message => |msg| gpa.free(msg.prompt),
        }
    }
};

/// A message whose target has not read it, as the log keeps it. The target's row holds it, and the
/// sender's holds one to the root, which has no row.
const Unread = struct {
    id: u64,
    to: Id,
    prompt: []u8,
    peer: bool,
    /// It joins a running turn, also after a restart.
    urgent: bool,
    state: enum {
        /// It waits in the mail or behind the running turn.
        waiting,
        /// The running turn took it as a steer. A turn that ends without reading it drops it.
        steered,
        /// The running turn read it. The engine reports that before its journal holds it, so the
        /// log keeps the message until the turn ends.
        read,
    } = .waiting,
    /// How many turns dropped it. Each new attempt needs a request id of its own.
    tries: u32 = 0,

    /// The request id of the current attempt.
    fn request(u: Unread, buf: *[48]u8) []const u8 {
        return (if (u.tries == 0)
            std.fmt.bufPrint(buf, message_prefix ++ "{d}", .{u.id})
        else
            std.fmt.bufPrint(buf, message_prefix ++ "{d}~{d}", .{ u.id, u.tries })) catch unreachable;
    }
};

const message_prefix = "agent-message-";

/// The record of a node beside its `core.tree.Node`.
pub const Agent = struct {
    role: []u8 = &.{},
    task: []u8 = &.{},
    /// A host creation receipt belongs to the parent, even after this child closes.
    create_id: []u8 = &.{},
    foreground: bool = false,
    initial: []const Id = &.{},
    reports: std.ArrayList(Report) = .empty,
    conversation: bool = false,
    host_only: bool = false,
    virgin: bool = false,
    schema: []u8 = &.{},
    model: []u8 = &.{},
    /// The id of the provider the node runs on, empty for the root's.
    provider: []u8 = &.{},
    /// The harness on `provider`. Null on the root's provider, where the node runs the root's.
    harness: ?Harness = null,
    /// The spawning turn's hand stays with this node across revisions and restarts.
    hand: []u8 = &.{},
    /// What `spawn_agent` labeled the node, empty without one.
    label: []u8 = &.{},
    thinking: []u8 = &.{},
    session: [32]u8 = @splat('0'),
    mail: std.ArrayList(Mail) = .empty,
    unread: std.ArrayList(Unread) = .empty,
    /// The output accepted in the current turn.
    output: ?[]u8 = null,
    /// The output or error of the last finished revision.
    result: ?[]u8 = null,
    /// The parent holds the result of revisions up to this one.
    received: u32 = 0,
    /// How the last finished revision ended, which its completion prompt names. The node's
    /// status moves on when its next turn starts, which can be before the parent's prompt is
    /// composed.
    outcome: tree.Outcome = .completed,
    /// The revision a `wait_agent` delivered, in a log row written before agents stopped waiting.
    /// A restore counts that revision routed, so its parent does not receive it twice.
    waited: u32 = 0,
    usage: Usage = .{},
    /// The run's failure text, from `run.failed`.
    failure: ?[]u8 = null,
    interrupt: bool = false,
    close: bool = false,
    /// The running turn was sent its cancel.
    cancel_sent: bool = false,
    /// The completions, as child and revision, that went into the running turn as steers the
    /// turn has not read yet. A turn that fails or is cancelled drops its unread steers, so they
    /// go back to the mail.
    steered: std.ArrayList([2]u32) = .empty,
    /// The suffix of the last request id that named this node's completion, or 0 for none. The
    /// parent's journal can still name an earlier one, whose turn ended without reading it.
    attempt: u32 = 0,
    /// The running turn is a host conversation (`hostMessage`): its result stays with the node.
    chat: bool = false,
    /// The turn running is a peer's follow-up to a completed result, which stands if the turn
    /// submits nothing.
    follow_up: bool = false,
    /// The node's parent spawned it in a conversation with the host, so its completions go into
    /// the parent's conversations, not its assigned turns (D-10).
    to_chat: bool = false,

    fn free(a: *Agent, gpa: std.mem.Allocator) void {
        for ([_][]u8{
            a.role, a.task, a.schema, a.model, a.provider, a.thinking, a.hand, a.create_id, a.label,
        }) |s| gpa.free(s);
        for (a.mail.items) |m| m.free(gpa);
        a.mail.deinit(gpa);
        for (a.unread.items) |u| gpa.free(u.prompt);
        a.unread.deinit(gpa);
        gpa.free(a.initial);
        for (a.reports.items) |report| report.free(gpa);
        a.reports.deinit(gpa);
        a.steered.deinit(gpa);
        for ([_]?[]u8{ a.output, a.result, a.failure }) |s| if (s) |b| gpa.free(b);
        a.* = .{};
    }
};

/// A tool's answer: the result text and whether it is an error. Its text lives in the arena the
/// call was given.
pub const Answer = struct { text: []const u8, err: bool = false };

/// What a tool call needs from its host after `call`.
pub const Outcome = union(enum) {
    /// The call is answered.
    answer: Answer,
    /// `interrupt_agent` waits until the node is no longer running or its session stopped. Then
    /// `report` answers it.
    interrupt: Id,
};

/// A node's mail for its engine, from `serve`. Each command is owned by the table's allocator.
pub const Serve = struct {
    cancel: bool = false,
    commands: std.ArrayList([]u8) = .empty,

    pub fn deinit(s: *Serve, gpa: std.mem.Allocator) void {
        for (s.commands.items) |c| gpa.free(c);
        s.commands.deinit(gpa);
    }
};

pub const Table = struct {
    gpa: std.mem.Allocator,
    hooks: Hooks,
    nodes: []tree.Node,
    agents: []Agent,
    state: tree.State,
    resident_limit: u32,
    /// `Config.relative_addressing`.
    relative_addressing: bool,
    /// `Config.harness`.
    harness: Harness,
    /// `Config.labels`.
    labels: []const []const u8,
    messages: u64 = 0,
    backpressure: bool = false,
    /// Two-party message threads, as pairs of node ids with the smaller first.
    threads: std.ArrayList([2]Id) = .empty,
    /// Completion steers that went back to the mail, so each new prompt for them has a request
    /// id the engine has not seen.
    retries: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, config: Config, hooks: Hooks) Error!Table {
        const nodes = try gpa.alloc(tree.Node, config.max_nodes);
        errdefer gpa.free(nodes);
        const agents = try gpa.alloc(Agent, config.max_nodes);
        for (agents) |*a| a.* = .{};
        var state: tree.State = .init(
            nodes,
            .{ .max_depth = config.max_depth, .unread = config.unread },
            std.math.maxInt(u64),
        );
        state.policy = config.policy;
        assert(nodes.len == config.max_nodes);
        assert(agents.len == nodes.len);
        return .{
            .gpa = gpa,
            .hooks = hooks,
            .nodes = nodes,
            .agents = agents,
            .state = state,
            .resident_limit = config.max_nodes,
            .relative_addressing = config.relative_addressing,
            .harness = config.harness,
            .labels = config.labels,
        };
    }

    pub fn deinit(t: *Table) void {
        assert(t.state.count <= t.agents.len);
        assert(t.agents.len == t.nodes.len);
        for (t.agents[0..t.state.count]) |*a| a.free(t.gpa);
        t.threads.deinit(t.gpa);
        t.gpa.free(t.agents);
        t.gpa.free(t.nodes);
    }

    /// The directory counts identities. Only live work counts against the host's slot budget.
    fn reserve(t: *Table, id: Id) Error!bool {
        if (id < t.nodes.len) return true;
        // Use the SDK's largest supported tree as the bound on the identity directory.
        if (id >= 100_001) return false;
        const size: u32 = @intCast(@min(100_001, @max(id + 1, t.nodes.len * 2)));
        const nodes = try t.gpa.alloc(tree.Node, size);
        errdefer t.gpa.free(nodes);
        const agents = try t.gpa.alloc(Agent, size);
        errdefer t.gpa.free(agents);
        if (t.hooks.reserve) |grow| try grow(t.hooks.ctx, size);
        assert(size > id);
        assert(t.state.count <= t.nodes.len);
        @memcpy(nodes[0..t.state.count], t.nodes[0..t.state.count]);
        @memcpy(agents[0..t.state.count], t.agents[0..t.state.count]);
        @memset(agents[t.state.count..], .{});
        t.gpa.free(t.nodes);
        t.gpa.free(t.agents);
        t.nodes = nodes;
        t.state.nodes = nodes;
        t.agents = agents;
        return true;
    }

    fn residentCount(t: *Table) u32 {
        var count: u32 = 1;
        for (t.nodes[1..t.state.count], t.agents[1..t.state.count]) |n, a| {
            if (a.create_id.len == 0 or (!n.parked and n.status != .closed)) count += 1;
        }
        return count;
    }

    fn full(t: *Table) bool {
        return t.state.count >= t.resident_limit and t.residentCount() >= t.resident_limit;
    }

    fn wakeRefusal(t: *Table, id: Id) ?tree.Refusal {
        if (id >= t.state.count or !t.nodes[id].parked) return null;
        if (t.full()) return .full;
        if (t.state.atCapacity(t.nodes[id].depth)) return .capacity;
        return null;
    }

    /// Appends `mail` to node `id`'s mailbox and wakes its host for it. False when the host has
    /// no drive for it.
    pub fn post(t: *Table, id: Id, mail: Mail) Error!bool {
        try t.agents[id].mail.append(t.gpa, mail);
        assert(t.agents[id].mail.items.len > 0);
        if (t.nodes[id].status == .closing or t.nodes[id].status == .closed) return true;
        t.nodes[id].parked = false;
        return t.hooks.post(t.hooks.ctx, id);
    }

    /// Sends the host's `prompt` to child `id`, a conversation with that child alone: an idle
    /// child starts a turn on it whose result is not delivered to its parent, and a running one
    /// reads it after its turn, or now with `steer`. A steer into a turn the parent assigned
    /// joins that turn, whose result goes to the parent as any other (E3). The prompt carries no
    /// `submit_result` reminder. Returns why the tree refused, as for a message from the host:
    /// an unknown, unstarted, closing, or closed node, a full mailbox, or `self` for the root,
    /// whose session the host sends to instead.
    pub fn hostMessage(t: *Table, id: Id, prompt: []const u8, steer: bool) Error!?tree.Refusal {
        return t.submit(id, prompt, steer, null, null);
    }

    /// A stable host id survives queuing. Only the tree adds the D-9 conversation marker.
    pub fn submit(
        t: *Table,
        id: Id,
        prompt: []const u8,
        steer: bool,
        request: ?[]const u8,
        completion: ?Completion,
    ) Error!?tree.Refusal {
        if (id == 0) return .self;
        if (id >= t.state.count) return .unknown;
        const node = t.nodes[id];
        const target = &t.agents[id];
        if (node.status == .closing or node.status == .closed) return .closing;
        if (node.status == .pending) return .not_started;
        const route = resolve(node.parent, completion orelse .host) orelse return .unknown;
        if (!t.reachable(route)) return .unknown;
        if (route.len != 0) {
            if (steer or request == null) return .unknown;
            if (std.mem.indexOfScalar(Id, route.slice(), id) != null) return .self;
            if (target.reports.items.len >= t.state.limits.unread) return .unread_full;
        }
        if (t.wakeRefusal(id)) |r| return r;
        // A turn the parent assigned runs, so the steer joins it through the tree, as an urgent
        // `send_agent_message` does.
        const assigned = node.status == .running;
        const now = steer and (assigned or target.chat);
        if (assigned and steer) switch (tree.step(
            &t.state,
            .{ .message = .{ .from = tree.host, .to = id } },
        )) {
            .admit => _ = tree.step(
                &t.state,
                .{ .read = .{ .node = id, .pending = &.{t.messages + 1} } },
            ),
            .refused => |r| return r,
            else => unreachable,
        };
        if (!now or request != null) {
            // A conversation waits in the mail, bounded as a node's unread messages are (E2).
            var queued: u32 = 0;
            for (target.mail.items) |m| switch (m) {
                .submission => queued += 1,
                else => {},
            };
            if (queued >= t.state.limits.unread) return .unread_full;
        }
        if (request == null) {
            t.messages += 1;
            t.save(id);
        }
        if (route.len == 0) return t.submitCommand(id, prompt, now, request);
        const key = try t.gpa.print("host-message-id-{s}", .{request.?});
        try t.track(id, key, route);
        errdefer target.reports.pop().?.free(t.gpa);
        if (try t.submitCommand(id, prompt, now, request)) |reason| {
            target.reports.pop().?.free(t.gpa);
            return reason;
        }
        t.save(id);
        return null;
    }

    fn submitCommand(
        t: *Table,
        id: Id,
        prompt: []const u8,
        now: bool,
        key: ?[]const u8,
    ) Error!?tree.Refusal {
        const a = &t.agents[id];
        const gpa = t.gpa;
        const request = if (key) |k| try gpa.print("host-message-id-{s}", .{k}) else try gpa.print("host-message-{d}", .{t.messages});
        errdefer gpa.free(request);
        const context = try agentContext(gpa, a.model, a.thinking);
        defer gpa.free(context);
        const text = try gpa.print("{s}{s}", .{ prompt, context });
        defer gpa.free(text);
        const command = try std.json.Stringify.valueAlloc(gpa, .{
            .type = "send",
            .request_id = request,
            .text = text,
            .steer = now,
        }, .{});
        errdefer gpa.free(command);
        if (!try t.post(id, .{ .submission = .{ .id = request, .command = command, .steer = now } })) {
            a.mail.pop().?.free(gpa);
            return .full;
        }
        return null;
    }

    /// A withdrawn command never reached an engine. Once served, only that engine may cancel it.
    pub fn withdraw(t: *Table, id: Id, key: []const u8) bool {
        if (id == 0 or id >= t.state.count) return false;
        const mail = &t.agents[id].mail;
        for (mail.items, 0..) |item, i| {
            if (item != .submission) continue;
            const prefix = "host-message-id-";
            if (!std.mem.startsWith(u8, item.submission.id, prefix)) continue;
            if (!std.mem.eql(u8, item.submission.id[prefix.len..], key)) continue;
            if (t.reportIndex(id, item.submission.id)) |index| {
                t.agents[id].reports.orderedRemove(index).free(t.gpa);
                t.save(id);
            }
            mail.orderedRemove(i).free(t.gpa);
            return true;
        }
        return false;
    }

    // The serial belongs to the tree, not to a caller's reusable request namespace.
    fn track(t: *Table, id: Id, key: []const u8, route: Route) Error!void {
        errdefer t.gpa.free(key);
        assert(route.len != 0);
        assert(id != 0);
        t.messages += 1;
        try t.agents[id].reports.append(t.gpa, .{
            .serial = t.messages,
            .key = key,
            .targets = route,
        });
    }

    fn reportIndex(t: *Table, id: Id, key: []const u8) ?u32 {
        for (t.agents[id].reports.items, 0..) |notice, i| {
            if (notice.text == null and std.mem.eql(u8, notice.key, key)) return @intCast(i);
        }
        return null;
    }

    const report_prefix = "host-message-notice-";

    fn receipt(buf: *[64]u8, id: Id, serial: u64) []const u8 {
        return std.fmt.bufPrint(buf, report_prefix ++ "{d}.{d}.", .{ id, serial }) catch unreachable;
    }

    // Deliver as a private turn. A recipient's reply never starts another notice.
    fn deliverReport(t: *Table, id: Id, index: u32, to: Id) Error!void {
        assert(id != to);
        assert(to < t.state.count);
        const notice = &t.agents[id].reports.items[index];
        var buf: [64]u8 = undefined;
        if (t.nodes[to].status == .closed or t.nodes[to].status == .closing)
            return t.acknowledge(to, receipt(&buf, id, notice.serial));
        if (t.wakeRefusal(to) != null or t.agents[to].mail.items.len >= t.state.limits.unread) {
            notice.deferred.add(to);
            t.backpressure = true;
            return;
        }
        const key = try t.gpa.dupe(u8, receipt(&buf, id, notice.serial));
        errdefer t.gpa.free(key);
        const command = try std.json.Stringify.valueAlloc(t.gpa, .{
            .type = "send",
            .request_id = key,
            .text = notice.text.?,
            .steer = false,
        }, .{});
        errdefer t.gpa.free(command);
        const mail: Mail = .{ .submission = .{ .id = key, .command = command, .steer = false } };
        if (!try t.post(to, mail)) t.agents[to].mail.pop().?.free(t.gpa);
    }

    // A parked recipient can take the slot the sender just released. The persisted targets
    // include both queued and deferred deliveries, so a restart needs no second queue.
    fn resumeReports(t: *Table) void {
        if (!t.backpressure) return;
        t.backpressure = false;
        for (t.agents[1..t.state.count], 1..) |*a, id| {
            var i: u32 = @intCast(a.reports.items.len);
            while (i > 0) {
                i -= 1;
                const pending = a.reports.items[i].deferred;
                a.reports.items[i].deferred.len = 0;
                for (pending.slice()) |to| t.deliverReport(@intCast(id), i, to) catch continue;
            }
        }
    }

    fn acknowledge(t: *Table, to: Id, key: []const u8) void {
        var parts = std.mem.splitScalar(u8, key[report_prefix.len..], '.');
        const id = std.fmt.parseUnsigned(Id, parts.next() orelse return, 10) catch return;
        if (id == 0 or id >= t.state.count) return;
        const reports = &t.agents[id].reports;
        for (reports.items, 0..) |*notice, i| {
            var buf: [64]u8 = undefined;
            if (notice.text == null or !std.mem.eql(u8, key, receipt(&buf, id, notice.serial))) continue;
            const route = &notice.targets;
            const index = std.mem.indexOfScalar(Id, route.slice(), to) orelse return;
            route.len -= 1;
            route.ids[index] = route.ids[route.len];
            if (route.len == 0) reports.orderedRemove(i).free(t.gpa);
            t.save(id);
            return;
        }
    }

    // Parse only non-streamed events of a child with outstanding reports. A private prompt
    // on that same child must never supply another request's result.
    fn reportEvent(t: *Table, id: Id, event: []const u8) Error!void {
        const a = &t.agents[id];
        if (a.reports.items.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(t.gpa);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(
            Value,
            arena.allocator(),
            event,
            .{ .parse_numbers = false },
        ) catch return;
        if (value != .object) return;
        const key = stringField(value.object, "request_id") orelse return;
        const index = t.reportIndex(id, key) orelse return;
        const notice = &a.reports.items[index];
        const kind = stringField(value.object, "type") orelse return;
        if (std.mem.eql(u8, kind, "assistant.message")) {
            const payload = value.object.get("payload") orelse return;
            if (payload != .object) return;
            const reply = try t.gpa.dupe(u8, stringField(payload.object, "text") orelse return);
            if (notice.reply) |previous| t.gpa.free(previous);
            notice.reply = reply;
            return;
        }
        const failed = std.mem.eql(u8, kind, "run.failed");
        if (!failed and !std.mem.eql(u8, kind, "run.completed")) return;
        const assigned = !a.conversation and std.mem.eql(u8, key, "agent-task");
        const output = if (assigned) a.output else notice.reply;
        // Zeptos owns this notice, as it owns the parent completion text.
        notice.text = if (failed or (assigned and output == null))
            try t.gpa.print("Agent {d} failed to complete its request.", .{id})
        else
            try t.gpa.print("Agent {d} completed with this result:\n{s}", .{ id, output orelse "" });
        if (notice.reply) |reply| t.gpa.free(reply);
        notice.reply = null;
        // The host commits this row before it serves the recipient's mailbox.
        try t.saveRow(id);
        const targets = notice.targets;
        for (targets.slice()) |to| try t.deliverReport(id, index, to);
    }

    const UnreadAt = struct { holder: Id, index: u32 };

    /// Where the log keeps the unread message `message_id` to `to`, or null once `to` read it.
    fn unreadAt(t: *const Table, to: Id, message_id: u64) ?UnreadAt {
        const first: Id = if (to == 0) 1 else to;
        const end: Id = if (to == 0) t.state.count else to + 1;
        for (t.agents[first..end], first..) |*a, holder| for (a.unread.items, 0..) |u, i| {
            if (u.id == message_id and u.to == to)
                return .{ .holder = @intCast(holder), .index = @intCast(i) };
        };
        return null;
    }

    /// The unread message to `to` that `request` names, or null for another request.
    fn unreadOf(t: *Table, to: Id, request: []const u8) ?*Unread {
        if (!std.mem.startsWith(u8, request, message_prefix)) return null;
        const digits = request[message_prefix.len .. std.mem.indexOfScalar(u8, request, '~') orelse
            request.len];
        const message_id = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
        const at = t.unreadAt(to, message_id) orelse return null;
        return &t.agents[at.holder].unread.items[at.index];
    }

    /// The running turn of `to` ended, and its journal holds what it read. The log drops those
    /// messages, and the ones that the turn took and did not read go back to the mail.
    fn endMessages(t: *Table, to: Id) void {
        const first: Id = if (to == 0) 1 else to;
        const end: Id = if (to == 0) t.state.count else to + 1;
        for (t.agents[first..end], first..) |*a, holder| {
            var changed = false;
            var kept: u32 = 0;
            for (a.unread.items) |held| {
                var u = held;
                if (u.to == to and u.state != .waiting) {
                    changed = true;
                    if (u.state == .read) {
                        t.gpa.free(u.prompt);
                        continue;
                    }
                    u.state = .waiting;
                    u.tries += 1;
                    t.postUnread(u, false) catch {};
                }
                a.unread.items[kept] = u;
                kept += 1;
            }
            a.unread.items.len = kept;
            if (changed) t.save(@intCast(holder));
        }
    }

    /// Puts a message that its target has not read into the target's mail. With `joins` it goes into
    /// the target's running turn, with the reminder of a completion.
    fn postUnread(t: *Table, u: Unread, joins: bool) Error!void {
        const gpa = t.gpa;
        if (!joins) {
            const prompt = try gpa.dupe(u8, u.prompt);
            errdefer gpa.free(prompt);
            _ = try t.post(u.to, .{ .message = .{ .prompt = prompt, .id = u.id, .peer = u.peer } });
            return;
        }
        const target = &t.agents[u.to];
        const context = try agentContext(gpa, target.model, target.thinking);
        defer gpa.free(context);
        const text = try gpa.print("{s}\n\n{s}{s}", .{ u.prompt, completion_reminder, context });
        defer gpa.free(text);
        var buf: [48]u8 = undefined;
        const command = try std.json.Stringify.valueAlloc(
            gpa,
            .{ .type = "send", .request_id = u.request(&buf), .text = text, .steer = true },
            .{},
        );
        errdefer gpa.free(command);
        _ = try t.post(u.to, .{ .command = command });
    }

    /// The running turn of `to` took the steer that `request` names.
    fn takeSteer(t: *Table, to: Id, request: []const u8) void {
        if (t.unreadOf(to, request)) |u| {
            if (u.state == .waiting) u.state = .steered;
            return;
        }
        for (t.nodes[1..t.state.count], 1..) |n, child| {
            if (n.parent != to or !holdsCompletion(request, @intCast(child), n.revision, 0)) continue;
            t.agents[to].steered.append(t.gpa, .{ @intCast(child), n.revision }) catch {};
        }
    }

    /// Node `id`'s state as a log row.
    fn save(t: *Table, id: Id) void {
        t.saveRow(id) catch return;
    }

    fn saveRow(t: *Table, id: Id) Error!void {
        assert(id < t.state.count);
        assert(t.state.count <= t.nodes.len);
        const a = &t.agents[id];
        const n = t.nodes[id];
        var out: std.Io.Writer.Allocating = .init(t.gpa);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        (struct {
            fn write(
                j: *std.json.Stringify,
                tr: *Table,
                ag: *const Agent,
                node: tree.Node,
                at: Id,
            ) std.Io.Writer.Error!void {
                try j.beginObject();
                inline for (.{
                    .{ "node", at },
                    .{ "parent", node.parent },
                    .{ "revision", node.revision },
                    .{ "received", ag.received },
                    .{ "waited", ag.waited },
                    .{ "turns", ag.usage.turns },
                    .{ "input_tokens", ag.usage.input },
                    .{ "output_tokens", ag.usage.output },
                    .{ "messages", tr.messages },
                }) |field| {
                    try j.objectField(field[0]);
                    try j.write(@as(u64, field[1]));
                }
                const session: []const u8 = &ag.session;
                inline for (.{
                    .{ "status", @tagName(node.status) },
                    .{ "outcome", @tagName(ag.outcome) },
                    .{ "role", ag.role },
                    .{ "task", ag.task },
                    .{ "schema", ag.schema },
                    .{ "model", ag.model },
                    .{ "thinking", ag.thinking },
                }) |field| {
                    try j.objectField(field[0]);
                    try j.write(@as([]const u8, field[1]));
                }
                if (ag.harness) |harness| {
                    try j.objectField("agent");
                    try j.write(.{
                        .session = session,
                        .provider = ag.provider,
                        .harness = @tagName(harness),
                    });
                } else {
                    try j.objectField("session");
                    try j.write(session);
                }
                inline for (.{
                    .{ "result", ag.result },
                    .{ "output", ag.output },
                }) |field| if (field[1]) |text| {
                    try j.objectField(field[0]);
                    try j.write(@as([]const u8, text));
                };
                // Written only when set, so a row of any other node is unchanged.
                if (ag.create_id.len != 0) {
                    try j.objectField("create_id");
                    try j.write(ag.create_id);
                    try j.objectField("foreground");
                    try j.write(ag.foreground);
                    try j.objectField("initial");
                    try j.write(ag.initial);
                    if (node.parked) {
                        try j.objectField("idle");
                        try j.write(true);
                    }
                }
                inline for (.{ "conversation", "host_only", "virgin" }) |field| {
                    if (@field(ag, field)) {
                        try j.objectField(field);
                        try j.write(true);
                    }
                }
                if (ag.attempt != 0) {
                    try j.objectField("attempt");
                    try j.write(ag.attempt);
                }
                if (ag.reports.items.len != 0) {
                    try j.objectField("reports");
                    try j.beginArray();
                    for (ag.reports.items) |notice| try j.write(.{
                        .serial = notice.serial,
                        .key = notice.key,
                        .targets = notice.targets.slice(),
                        .text = notice.text,
                    });
                    try j.endArray();
                }
                if (ag.unread.items.len != 0) {
                    try j.objectField("unread");
                    try j.beginArray();
                    for (ag.unread.items) |u| try j.write(.{
                        .id = u.id,
                        .to = u.to,
                        .prompt = @as([]const u8, u.prompt),
                        .peer = u.peer,
                        .urgent = u.urgent,
                        .tries = u.tries,
                    });
                    try j.endArray();
                }
                if (ag.hand.len != 0) {
                    try j.objectField("hand");
                    try j.write(ag.hand);
                }
                if (ag.label.len != 0) {
                    try j.objectField("label");
                    try j.write(ag.label);
                }
                if (ag.to_chat) {
                    try j.objectField("to_chat");
                    try j.write(true);
                }
                try j.endObject();
            }
        }).write(&s, t, a, n, id) catch return error.OutOfMemory;
        // A failed row leaves the tree running on what memory holds, as a failed sync of the
        // root's journal fails only the run that needed it.
        t.hooks.save(t.hooks.ctx, out.written());
    }

    fn readRoute(value: Value, id: Id) error{Corrupt}!Route {
        if (value != .array or value.array.items.len > max_targets) return error.Corrupt;
        var route: Route = .{};
        for (value.array.items) |item| {
            const to = intOf(item) orelse return error.Corrupt;
            if (to == id) return error.Corrupt;
            route.add(to);
        }
        return route;
    }

    fn readReports(t: *Table, id: Id, parent: Id, row: std.json.ObjectMap) error{ Corrupt, OutOfMemory }!void {
        const a = &t.agents[id];
        if (a.create_id.len != 0) {
            a.foreground = if (row.get("foreground")) |v| switch (v) {
                .bool => v.bool,
                else => return error.Corrupt,
            } else a.conversation or std.mem.eql(u8, a.create_id, "agent-retained");
            if (row.get("initial")) |value| {
                const route = try readRoute(value, id);
                a.initial = try t.gpa.dupe(Id, route.slice());
            } else if (!a.host_only) a.initial = try t.gpa.dupe(Id, &.{parent});
        }
        const reports = row.get("reports") orelse return;
        if (reports != .array or reports.array.items.len > t.state.limits.unread) return error.Corrupt;
        for (reports.array.items) |item| {
            if (item != .object) return error.Corrupt;
            const fields = item.object;
            const route = try readRoute(fields.get("targets") orelse return error.Corrupt, id);
            const serial = wideField(fields, "serial");
            const key = stringField(fields, "key") orelse return error.Corrupt;
            if (route.len == 0 or serial == 0 or serial > t.messages) return error.Corrupt;
            const notice = try a.reports.addOne(t.gpa);
            notice.* = .{ .serial = serial, .targets = route, .key = "" };
            notice.key = try t.gpa.dupe(u8, key);
            if (stringField(fields, "text")) |text| notice.text = try t.gpa.dupe(u8, text);
        }
    }

    fn readUnread(t: *Table, id: Id, row: std.json.ObjectMap) error{ Corrupt, OutOfMemory }!void {
        const saved = row.get("unread") orelse return;
        if (saved != .array) return error.Corrupt;
        for (saved.array.items) |item| {
            if (item != .object) return error.Corrupt;
            const fields = item.object;
            const message_id = wideField(fields, "id");
            const to = intField(fields, "to") orelse return error.Corrupt;
            if (message_id == 0 or message_id > t.messages or (to != 0 and to != id))
                return error.Corrupt;
            const prompt = stringField(fields, "prompt") orelse return error.Corrupt;
            const u = try t.agents[id].unread.addOne(t.gpa);
            u.* = .{
                .id = message_id,
                .to = to,
                .prompt = &.{},
                .peer = boolField(fields, "peer"),
                .urgent = boolField(fields, "urgent"),
                .tries = intField(fields, "tries") orelse 0,
            };
            u.prompt = try t.gpa.dupe(u8, prompt);
        }
    }

    /// Posts each message that its target's journal does not hold or whose turn dropped it, in the
    /// order they were sent (E2).
    fn restoreUnread(
        t: *Table,
        ctx: anytype,
        comptime journal: fn (@TypeOf(ctx), Id, *std.ArrayList([]u8)) void,
    ) Error!void {
        const gpa = t.gpa;
        var waiting: std.ArrayList(Unread) = .empty;
        defer waiting.deinit(gpa);
        for (t.agents[1..t.state.count]) |a| try waiting.appendSlice(gpa, a.unread.items);
        std.sort.insertion(Unread, waiting.items, {}, struct {
            fn before(_: void, a: Unread, b: Unread) bool {
                return if (a.to == b.to) a.id < b.id else a.to < b.to;
            }
        }.before);
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| gpa.free(e);
            entries.deinit(gpa);
        }
        var loaded: Id = tree.none;
        for (waiting.items) |u| {
            if (loaded != u.to) {
                for (entries.items) |e| gpa.free(e);
                entries.clearRetainingCapacity();
                journal(ctx, u.to, &entries);
                loaded = u.to;
            }
            var buf: [48]u8 = undefined;
            const request = u.request(&buf);
            const at = t.unreadAt(u.to, u.id).?;
            const saved = &t.agents[at.holder].unread.items[at.index];
            const taken: Taken = if (t.nodes[u.to].status == .closed)
                .held
            else
                takenBy(@ptrCast(entries.items), RequestKey{ .request = request });
            switch (taken) {
                .held => {
                    gpa.free(t.agents[at.holder].unread.orderedRemove(at.index).prompt);
                    t.save(at.holder);
                    continue;
                },
                // The engine takes the steer up again, and its turn can still drop it.
                .steered => {
                    saved.state = .steered;
                    continue;
                },
                .dropped => {
                    saved.tries += 1;
                    t.save(at.holder);
                },
                .absent => {},
            }
            const joins = u.urgent and u.to != 0 and t.nodes[u.to].status == .running;
            // The core counts a message that waits for a turn of its own.
            if (!joins) _ = tree.step(&t.state, .{ .message = .{ .from = tree.host, .to = u.to } });
            try t.postUnread(saved.*, joins);
        }
    }

    /// Rebuilds the table from the log's rows before any child runs, then routes each completion
    /// a parent's journal does not hold (E3). `journal` returns a node's journal entries, the
    /// root's included, into `entries`. Returns how many nodes it restored.
    pub fn restore(
        t: *Table,
        rows: []const []const u8,
        ctx: anytype,
        comptime journal: fn (@TypeOf(ctx), Id, *std.ArrayList([]u8)) void,
    ) error{ OutOfMemory, Corrupt }!void {
        const gpa = t.gpa;
        // A row is read as a JSON value, the parse the agent tools already use, so restoring
        // adds no parser of its own. Strings stay as the host held them, and `result` and
        // `output` keep their JSON text.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        for (rows) |bytes| {
            _ = arena_state.reset(.retain_capacity);
            const value = std.json.parseFromSliceLeaky(
                Value,
                arena_state.allocator(),
                bytes,
                .{ .parse_numbers = false },
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Corrupt,
            };
            if (value != .object) return error.Corrupt;
            const row = value.object;
            const id = intField(row, "node") orelse return error.Corrupt;
            const parent = intField(row, "parent") orelse return error.Corrupt;
            const status = std.meta.stringToEnum(
                tree.Status,
                stringField(row, "status") orelse "",
            ) orelse return error.Corrupt;
            // Only a node on another provider than the root's has `agent`.
            const own: ?std.json.ObjectMap = if (row.get("agent")) |v| switch (v) {
                .object => |fields| fields,
                else => return error.Corrupt,
            } else null;
            const session = stringField(own orelse row, "session") orelse "";
            if (id == 0 or id > t.state.count or parent >= id or session.len != 32)
                return error.Corrupt;
            if (id == t.state.count and !try t.reserve(id)) return error.Corrupt;
            t.messages = @max(t.messages, wideField(row, "messages"));
            const a = &t.agents[id];
            a.free(gpa);
            a.* = .{
                .received = intField(row, "received") orelse 0,
                // A row written before outcomes were kept names the outcome in its status.
                .outcome = std.meta.stringToEnum(
                    tree.Outcome,
                    stringField(row, "outcome") orelse @tagName(status),
                ) orelse .completed,
                .waited = intField(row, "waited") orelse 0,
                .usage = .{
                    .turns = intField(row, "turns") orelse 0,
                    .input = wideField(row, "input_tokens"),
                    .output = wideField(row, "output_tokens"),
                },
                .to_chat = if (row.get("to_chat")) |v| v == .bool and v.bool else false,
            };
            inline for (.{ "conversation", "host_only", "virgin" }) |field| {
                if (row.get(field)) |v| {
                    if (v != .bool) return error.Corrupt;
                    @field(a, field) = v.bool;
                }
            }
            inline for (.{ "role", "task", "schema", "model", "thinking", "hand", "create_id", "label" }) |name| @field(
                a,
                name,
            ) = try gpa.dupe(u8, stringField(row, name) orelse "");
            @memcpy(&a.session, session);
            if (own) |fields| {
                const provider = stringField(fields, "provider") orelse "";
                if (provider.len == 0) return error.Corrupt;
                a.harness = std.meta.stringToEnum(
                    Harness,
                    stringField(fields, "harness") orelse "",
                ) orelse return error.Corrupt;
                a.provider = try gpa.dupe(u8, provider);
            }
            a.attempt = intField(row, "attempt") orelse 0;
            t.retries = @max(t.retries, a.attempt);
            try t.readReports(id, parent, row);
            try t.readUnread(id, row);
            if (stringField(row, "result")) |r| a.result = try gpa.dupe(u8, r);
            if (stringField(row, "output")) |o| a.output = try gpa.dupe(u8, o);
            // E1: a node keeps its parent and depth, and the counter never goes back.
            t.nodes[id] = .{
                .parent = parent,
                .depth = t.nodes[parent].depth + 1,
                .status = status,
                .parked = a.create_id.len != 0 and terminal(status) and
                    if (row.get("idle")) |v| v == .bool and v.bool else false,
                .revision = intField(row, "revision") orelse 0,
            };
            t.state.count = @max(t.state.count, id + 1);
        }
        assert(t.state.count <= t.nodes.len);
        for (t.nodes[1..t.state.count]) |*n| {
            // A process that died while closing a subtree stopped every node in it.
            if (n.status == .closing) n.status = .closed;
            if (n.status != .closed) t.nodes[n.parent].live += 1;
        }
        // The log may hold more residents than the limit, which only admits spawns and prompts: a
        // completion wakes its idle parent past it (E3), and a host may reopen with a lower one.
        assert(t.nodes[0].live < t.state.count);
        var entries: std.ArrayList([]u8) = .empty;
        defer {
            for (entries.items) |e| gpa.free(e);
            entries.deinit(gpa);
        }
        var loaded: Id = tree.none;
        for (1..t.state.count) |i| {
            const id: Id = @intCast(i);
            const n = t.nodes[id];
            const a = &t.agents[id];
            // Acknowledgement can remove the last target and its report.
            var remaining = a.reports.items.len;
            while (remaining != 0) {
                remaining -= 1;
                const notice = a.reports.items[remaining];
                var buf: [64]u8 = undefined;
                const key = receipt(&buf, id, notice.serial);
                for (notice.targets.slice()) |to| {
                    if (to >= t.state.count) return error.Corrupt;
                    if (notice.text == null) continue;
                    if (t.nodes[to].status == .closed) {
                        t.acknowledge(to, key);
                        continue;
                    }
                    if (loaded != to) {
                        for (entries.items) |e| gpa.free(e);
                        entries.clearRetainingCapacity();
                        journal(ctx, to, &entries);
                        loaded = to;
                    }
                    for (entries.items) |entry| {
                        if (std.mem.indexOf(u8, entry, key) != null) {
                            t.acknowledge(to, key);
                            break;
                        }
                    } else try t.deliverReport(id, @intCast(remaining), to);
                }
            }
            if (n.status == .closed or n.revision == 0) continue;
            // A `wait_agent` in a log written before agents stopped waiting took the completion
            // and answered with it. A prompt counts only once the parent's journal holds its key,
            // since `received` is set as the prompt is composed.
            if (a.waited >= n.revision) {
                t.nodes[id].routed = n.revision;
                continue;
            }
            const revision = switch (tree.step(&t.state, .{ .recover = id })) {
                .route => |r| r,
                else => continue,
            };
            if (loaded != n.parent) {
                for (entries.items) |e| gpa.free(e);
                entries.clearRetainingCapacity();
                journal(ctx, n.parent, &entries);
                loaded = n.parent;
            }
            const key: CompletionKey = .{ .node = id, .revision = revision, .attempt = a.attempt };
            const taken = takenBy(@ptrCast(entries.items), key);
            // The turn that took it ended without reading it, so the next prompt needs a new id.
            if (taken == .dropped) {
                t.retries += 1;
                a.attempt = t.retries;
                t.save(id);
            }
            switch (tree.step(
                &t.state,
                .{
                    .deliver = .{
                        .node = id,
                        .known = taken == .steered or taken == .held,
                    },
                },
            )) {
                .admit => _ = try t.post(n.parent, .{ .completion = id }),
                .existing => {
                    a.received = revision;
                    // The engine takes the steer up again, and its turn can still drop it.
                    if (taken == .steered)
                        try t.agents[n.parent].steered.append(gpa, .{ id, revision });
                },
                else => continue,
            }
            _ = tree.step(&t.state, .{ .routed = .{ .node = id, .revision = revision } });
        }
        try t.restoreUnread(ctx, journal);
    }

    /// Closes `node`'s subtree for `caller`, leaves first (E5), stopping each node's session
    /// through the host, and appends each node it stops to `stopped` in that order, the order
    /// the close reports.
    pub fn closeSubtree(
        t: *Table,
        caller: Id,
        node: Id,
        stopped: ?*std.ArrayList(Id),
    ) Error!?tree.Refusal {
        // Only the host may remove a retained thread, including through an ancestor close.
        if (caller != tree.host and node < t.state.count) {
            for (t.agents[1..t.state.count], 1..) |a, i| {
                if (a.create_id.len == 0 or t.nodes[i].status == .closed) continue;
                if (i == node or t.state.isAncestor(node, @intCast(i))) return .unauthorized;
            }
        }
        switch (tree.step(&t.state, .{ .close = .{ .caller = caller, .node = node } })) {
            .refused => |r| return r,
            .close => {},
            else => unreachable,
        }
        // Every node of the subtree is closing before the first one stops. The native host's stop
        // waits with its lock released, and a parent whose `interrupt_agent` ends on a child that
        // is stopping must not go on to finish a turn, which the close does not report
        // (`tests/golden/claude-direct-agents-subtree`).
        defer t.resumeReports();
        for (1..t.state.count) |i| {
            var at: Id = @intCast(i);
            while (at != node and at != 0) at = t.nodes[at].parent;
            if (at == node) t.agents[i].close = true;
        }
        // Each pass stops a node the table never stopped before, so the table's length bounds
        // the passes, nested closes in the stop hook included.
        for (0..t.nodes.len + 1) |_| switch (tree.step(&t.state, .stop_next)) {
            .stop => |id| {
                // E5: leaves first, so a node stops only after every child of it closed.
                std.debug.assert(t.nodes[id].live == 0);
                std.debug.assert(t.nodes[id].status == .closing);
                t.agents[id].close = true;
                t.hooks.stop(t.hooks.ctx, id);
                const a = &t.agents[id];
                // Messages dropped with the node have nobody left to tell: their senders got
                // `queued` receipts, since a send is answered before delivery.
                // A closed node runs no more turns, so it keeps no buffers, only its record.
                for (a.mail.items) |m| m.free(t.gpa);
                a.mail.clearAndFree(t.gpa);
                a.steered.clearAndFree(t.gpa);
                // The log drops its own unread messages too. One that it sent to the root stays.
                var i: u32 = @intCast(a.unread.items.len);
                while (i > 0) {
                    i -= 1;
                    if (a.unread.items[i].to == id) t.gpa.free(a.unread.orderedRemove(i).prompt);
                }
                assert(a.mail.items.len == 0);
                _ = tree.step(&t.state, .{ .stopped = id });
                t.save(id);
                if (stopped) |out| try out.append(t.gpa, id);
            },
            else => return null,
        };
        unreachable;
    }

    /// The `send` of child `id`'s task, the agent prompt, owned by the table's allocator.
    pub fn taskCommand(t: *Table, id: Id) Error![]u8 {
        const a = &t.agents[id];
        if (a.conversation) return std.json.Stringify.valueAlloc(t.gpa, .{
            .type = "send",
            .request_id = "agent-task",
            .text = a.task,
        }, .{});
        const context = try agentContext(t.gpa, a.model, a.thinking);
        defer t.gpa.free(context);
        const prompt = try t.gpa.print(
            "{s}{d}{s}{s}\n\n{s}{s}{s}",
            .{
                agent_prompt_head,
                id,
                agent_prompt_tail,
                a.task,
                completion_instructions,
                a.schema,
                context,
            },
        );
        defer t.gpa.free(prompt);
        assert(prompt.len > a.task.len);
        const command = try std.json.Stringify.valueAlloc(
            t.gpa,
            .{ .type = "send", .request_id = "agent-task", .text = prompt },
            .{},
        );
        assert(std.mem.startsWith(u8, command, "{\"type\":\"send\""));
        return command;
    }

    /// A child's settings commands, written to `w`, each followed by a NUL byte: the root's
    /// `settings` (without its closing brace) with the child's session id and journaling, then
    /// its model and effort. An empty effort replaces the root's with the model's own. An agent
    /// that moved back to the root's provider needs that. A child always journals, since its journal is what a parked engine
    /// resumes from.
    pub fn writeSettings(
        t: *Table,
        w: *std.Io.Writer,
        id: Id,
        root_settings: []const u8,
    ) std.Io.Writer.Error!void {
        const a = &t.agents[id];
        try w.print(
            "{s},\"session_id\":\"{s}\",\"journal\":true}}\x00",
            .{ root_settings, &a.session },
        );
        try std.json.Stringify.value(
            .{
                .type = "settings",
                .model = a.model,
                .effort = a.thinking,
                .default_hand = if (a.hand.len == 0) null else a.hand,
            },
            .{ .emit_null_optional_fields = false },
            w,
        );
        try w.writeByte(0);
    }

    /// The node's session failed with `text`: its turn finishes as failed and it closes.
    pub fn fail(t: *Table, id: Id, text: []const u8) void {
        const a = &t.agents[id];
        if (a.failure == null) a.failure = t.gpa.dupe(u8, text) catch null;
        if (t.nodes[id].status == .running) t.finish(id);
        a.close = true;
        assert(t.nodes[id].status != .running);
    }

    /// A restored child whose journal is empty but whose node runs died before its journal took
    /// the task, so the task goes first in its mail again.
    pub fn retask(t: *Table, id: Id) Error!void {
        const a = &t.agents[id];
        if (t.nodes[id].status != .running and !(a.virgin and a.task.len != 0)) return;
        const command = try t.taskCommand(id);
        errdefer t.gpa.free(command);
        try t.agents[id].mail.insert(t.gpa, 0, .{ .command = command });
        assert(t.agents[id].mail.items[0] == .command);
    }

    /// The child's engine went idle: its turn finished as completed, interrupted, or failed, and
    /// the completion goes to its parent (E3).
    pub fn finish(t: *Table, id: Id) void {
        const gpa = t.gpa;
        const a = &t.agents[id];
        // A follow-up that submits nothing keeps the result it followed.
        const kept = a.follow_up and a.output == null and !a.interrupt;
        a.follow_up = false;
        const outcome: tree.Outcome = if (a.interrupt) .interrupted else if (a.output != null or
            kept) .completed else .failed;
        a.interrupt = false;
        a.cancel_sent = false;
        if (kept) a.output = a.result;
        if (a.result) |r| if (!kept) gpa.free(r);
        a.result = switch (outcome) {
            .completed => a.output,
            .interrupted => null,
            .failed => a.failure orelse (gpa.dupe(u8, missing_result) catch null),
        };
        if (outcome != .failed) if (a.failure) |f| gpa.free(f);
        if (outcome != .completed) if (a.output) |o| gpa.free(o);
        a.output = null;
        a.failure = null;
        a.outcome = outcome;
        // An interrupted turn keeps no result, and a completed one keeps the output it took.
        if (outcome == .interrupted) assert(a.result == null);
        assert(!a.interrupt);
        const plan = tree.step(&t.state, .{ .finish = .{ .node = id, .outcome = outcome } });
        // The row holds the revision before the parent can read it (E3), since the parent acts
        // on its mail only after the host's lock is released.
        defer t.save(id);
        if (plan != .route) return;
        const node = t.nodes[id];
        t.nodes[id].parked = a.create_id.len != 0 and a.mail.items.len == 0;
        if (a.host_only) {
            a.waited = node.revision;
            _ = tree.step(&t.state, .{ .routed = .{ .node = id, .revision = node.revision } });
            return;
        }
        switch (tree.step(&t.state, .{ .deliver = .{ .node = id, .known = false } })) {
            .admit => {},
            else => return,
        }
        a.waited = 0;
        _ = t.post(node.parent, .{ .completion = id }) catch {};
        _ = tree.step(&t.state, .{ .routed = .{ .node = id, .revision = node.revision } });
    }

    /// Reads a run event of child `id`'s engine: a turn's start reopens a finished node, and its
    /// end finishes it (E3). A child's completion is recorded when its turn ends, so a
    /// message queued behind the turn starts a new revision after it. Other events are ignored.
    pub fn onRun(t: *Table, id: Id, event: []const u8) void {
        t.onTurn(id, event);
        t.reportEvent(id, event) catch {};
        // The type follows the request id and the seq, and only a run's start and end matter.
        const head = event[0..@min(event.len, 512)];
        const started = std.mem.indexOf(u8, head, "\"type\":\"run.started\"") != null;
        const completed = std.mem.indexOf(u8, head, "\"type\":\"run.completed\"") != null;
        const failed = std.mem.indexOf(u8, head, "\"type\":\"run.failed\"") != null;
        if (!started and !completed and !failed) return;
        defer t.resumeReports();
        const a = &t.agents[id];
        // A host conversation's turn carries its request id from start to end, and its result
        // stays with the node (`hostMessage`).
        const chat = std.mem.indexOf(u8, head, "\"request_id\":\"host-message-") != null or
            (a.conversation and std.mem.indexOf(u8, head, "\"request_id\":\"agent-task\"") != null);
        if (started) {
            a.virgin = false;
            if (!terminal(t.nodes[id].status)) return;
            if (chat) {
                a.chat = true;
                return;
            }
            // A completion from a child reaches the node as host mail, which the core does not
            // count, so its turn reads a host message.
            if (t.nodes[id].unread == 0) _ = tree.step(
                &t.state,
                .{ .message = .{ .from = tree.host, .to = id } },
            );
            _ = tree.step(&t.state, .{ .read = .{ .node = id, .pending = &.{0} } });
            t.save(id);
            return;
        }
        // The event parse scratch lives on the caller's stack, not in every record.
        var scratch: [16 << 10]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const String = core.json.String;
        const Uint = core.json.Uint;
        const Run = struct { payload: struct { usage: ?struct { input_tokens: Uint(
            u64,
        ), output_tokens: Uint(
            u64,
        ) } = null, status: ?String = null, @"error": ?struct { message: String } = null } };
        const run = (core.json.parse(
            Run,
            fba.allocator(),
            event,
        ) catch Run{ .payload = .{} }).payload;
        if (a.close) return;
        const status = if (run.status) |st| st.value else "";
        const cancelled = failed and std.mem.eql(u8, status, "cancelled");
        if (chat) {
            a.chat = false;
            t.nodes[id].parked = a.create_id.len != 0 and a.mail.items.len == 0;
            if (a.output) |o| t.gpa.free(o);
            if (a.failure) |f| t.gpa.free(f);
            a.output = null;
            a.failure = null;
            if (!cancelled) {
                a.usage.turns += 1;
                if (run.usage) |u| {
                    a.usage.input += u.input_tokens.value;
                    a.usage.output += u.output_tokens.value;
                }
            }
            t.save(id);
            return;
        }
        // A host that lost the end of a turn reads it from the journal after the row that ended it.
        if (terminal(t.nodes[id].status)) return;
        if (cancelled and !a.interrupt) return;
        if (!cancelled) {
            a.usage.turns += 1;
            if (run.usage) |u| {
                a.usage.input += u.input_tokens.value;
                a.usage.output += u.output_tokens.value;
            }
        }
        if (failed and !cancelled and a.failure == null) a.failure = t.gpa.dupe(
            u8,
            if (run.@"error") |m| m.message.value else "failed",
        ) catch null;
        t.finish(id);
    }

    /// Reads a run event of node `id`'s engine for the completions steered into its turn: a
    /// `run.steered` of a completion prompt means the turn read it, and a turn that fails or is
    /// cancelled drops the steers it had not read, so those completions go back to the mail.
    /// `onRun` calls it, and a host whose root's events do not reach `onRun` calls it for the
    /// root.
    pub fn onTurn(t: *Table, id: Id, event: []const u8) void {
        if (id == 0) t.resumeReports();
        const a = &t.agents[id];
        const head = event[0..@min(event.len, 256)];
        const prefix = "\"request_id\":\"" ++ report_prefix;
        if (std.mem.indexOf(u8, head, "\"type\":\"run.started\"") != null) {
            if (std.mem.indexOf(u8, head, prefix)) |start| {
                const key = head[start + prefix.len - report_prefix.len ..];
                t.acknowledge(id, key[0 .. std.mem.indexOfScalar(u8, key, '"') orelse return]);
            }
            const message_key = "\"request_id\":\"" ++ message_prefix;
            if (std.mem.indexOf(u8, head, message_key)) |start| {
                const key = head[start + message_key.len - message_prefix.len ..];
                if (t.unreadOf(id, key[0 .. std.mem.indexOfScalar(u8, key, '"') orelse return])) |u|
                    u.state = .read;
            }
        }
        if (std.mem.indexOf(u8, head, "\"type\":\"run.failed\"") != null or
            std.mem.indexOf(u8, head, "\"type\":\"run.completed\"") != null) t.endMessages(id);
        // A turn that takes no more steers queues the request instead, which then has no `result`.
        if (std.mem.indexOf(u8, event, "\"type\":\"result\",") != null) {
            if (std.mem.indexOf(u8, event, "\"steered\":true") == null) return;
            const key = "\"request_id\":\"";
            const start = (std.mem.indexOf(u8, event, key) orelse return) + key.len;
            const end = std.mem.indexOfScalarPos(u8, event, start, '"') orelse return;
            return t.takeSteer(id, event[start..end]);
        }
        const steered_event = std.mem.indexOf(u8, head, "\"type\":\"run.steered\"") != null;
        if (a.steered.items.len == 0 and !steered_event) return;
        if (steered_event) {
            var scratch: [1024]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&scratch);
            const Steered = struct { payload: struct { message_id: core.json.String } };
            const steered = core.json.parse(Steered, fba.allocator(), event) catch return;
            const request = steered.payload.message_id.value;
            if (t.unreadOf(id, request)) |u| u.state = .read;
            // The steers the turn has not read move down over the ones it read.
            const before = a.steered.items.len;
            var kept: [][2]u32 = a.steered.items[0..0];
            for (a.steered.items) |key| {
                if (holdsCompletion(request, key[0], key[1], 0)) continue;
                kept.len += 1;
                kept[kept.len - 1] = key;
            }
            a.steered.items.len = kept.len;
            assert(a.steered.items.len <= before);
            return;
        }
        if (std.mem.indexOf(
            u8,
            head,
            "\"type\":\"run.completed\"",
        ) != null) return a.steered.clearRetainingCapacity();
        if (std.mem.indexOf(u8, head, "\"type\":\"run.failed\"") == null) return;
        t.retries += 1;
        // A child that finished again since went to the mail then, with its latest result.
        for (a.steered.items) |key| if (t.nodes[key[0]].revision == key[1]) {
            t.agents[key[0]].attempt = t.retries;
            t.save(key[0]);
            _ = t.post(id, .{ .completion = key[0] }) catch {};
        };
        a.steered.clearRetainingCapacity();
        assert(a.steered.items.len == 0);
    }

    /// Moves node `id`'s mail into commands for its engine. `idle` says its engine runs no turn.
    /// The completions in the mail go as one prompt, steered into a running turn or starting
    /// one. A close or an interrupt cancels the running turn once.
    pub fn serve(t: *Table, id: Id, idle: bool) Error!Serve {
        const gpa = t.gpa;
        var out: Serve = .{};
        errdefer out.deinit(gpa);
        const a = &t.agents[id];
        // One cancel per turn: a journaled engine stores the cancel's outcome before it goes
        // idle, so the drive must go on to the store, not send the cancel again.
        if (idle) a.cancel_sent = false;
        out.cancel = (a.close or a.interrupt) and !idle and !a.cancel_sent;
        if (out.cancel) a.cancel_sent = true;
        // A closing node starts nothing more, and its mail is dropped when it stops.
        if (a.close) return out;
        var completions: std.ArrayList(Id) = .empty;
        defer completions.deinit(gpa);
        var chats: std.ArrayList(Id) = .empty;
        defer chats.deinit(gpa);
        // The mail that waits moves down over the mail this serve takes.
        const before = a.mail.items.len;
        var kept: []Mail = a.mail.items[0..0];
        // Deferred messages wait until the engine is idle, so each starts a turn of its own after
        // the running one.
        for (a.mail.items) |m| switch (m) {
            .command => |c| try out.commands.append(gpa, c),
            .submission => |s| if ((idle and out.commands.items.len == 0) or s.steer) {
                try out.commands.append(gpa, s.command);
                gpa.free(s.id);
            } else {
                kept.len += 1;
                kept[kept.len - 1] = m;
            },
            // A child that finished again before its parent read the first is listed once, with
            // its latest revision, which is the result its record holds.
            // A host conversation takes no completions, so they wait for the turn after it. A
            // child spawned in a conversation answers into one instead, so it waits out an
            // assigned turn (D-10).
            .completion => |child| if (!idle and (a.chat != t.agents[child].to_chat)) {
                kept.len += 1;
                kept[kept.len - 1] = m;
            } else {
                const ids = if (t.agents[child].to_chat) &chats else &completions;
                if (std.mem.indexOfScalar(Id, ids.items, child) == null) try ids.append(gpa, child);
            },
            // A message to the root goes as a completion does: steered into a running turn, or
            // starting one, as the bare prompt.
            .message => |msg| if (id == 0 and (idle or !a.cancel_sent)) {
                defer gpa.free(msg.prompt);
                _ = tree.step(&t.state, .{ .read = .{ .node = 0, .pending = &.{msg.id} } });
                var request_buffer: [48]u8 = undefined;
                const at = t.unreadAt(0, msg.id).?;
                const request = t.agents[at.holder].unread.items[at.index].request(&request_buffer);
                try out.commands.append(
                    gpa,
                    try std.json.Stringify.valueAlloc(
                        gpa,
                        .{
                            .type = "send",
                            .request_id = request,
                            .text = msg.prompt,
                            .steer = !idle,
                        },
                        .{},
                    ),
                );
            } else if (idle) {
                defer gpa.free(msg.prompt);
                // A peer's message to a completed node asks for a
                // new submission only if the result changes.
                const follow_up = msg.peer and t.nodes[id].status == .completed;
                if (follow_up) a.follow_up = true;
                const context = try agentContext(gpa, a.model, a.thinking);
                defer gpa.free(context);
                const text = try gpa.print(
                    "{s}\n\n{s}{s}",
                    .{
                        msg.prompt,
                        if (follow_up) follow_up_reminder else completion_reminder,
                        context,
                    },
                );
                defer gpa.free(text);
                var request_buffer: [48]u8 = undefined;
                const at = t.unreadAt(id, msg.id).?;
                const request = t.agents[at.holder].unread.items[at.index].request(&request_buffer);
                try out.commands.append(
                    gpa,
                    try std.json.Stringify.valueAlloc(
                        gpa,
                        .{ .type = "send", .request_id = request, .text = text },
                        .{},
                    ),
                );
            } else {
                kept.len += 1;
                kept[kept.len - 1] = m;
            },
        };
        a.mail.items.len = kept.len;
        assert(a.mail.items.len <= before);
        // Each child joins one prompt at most, however often its mail named it.
        assert(completions.items.len + chats.items.len <= before);
        for ([_][]const Id{
            completions.items,
            chats.items,
        }, [_]bool{ false, true }) |ids, chat| if (ids.len > 0) {
            const text = try t.completionPrompt(ids);
            defer gpa.free(text);
            // The request id is the completions' keys, `agent-completion-N.R+N.R`, which the
            // parent's journal keeps with the turn, so a restore finds them (E3). A completion for
            // a conversation adds the `host-message-` prefix, so the turn it starts is one (D-10).
            var request: std.Io.Writer.Allocating = .init(gpa);
            defer request.deinit();
            request.writer.writeAll(
                if (chat) "host-message-agent-completion-" else "agent-completion-",
            ) catch return error.OutOfMemory;
            for (ids, 0..) |child, i| {
                request.writer.print(
                    "{s}{d}.{d}",
                    .{ if (i == 0) "" else "+", child, t.nodes[child].revision },
                ) catch return error.OutOfMemory;
                t.agents[child].attempt = t.retries;
                t.save(child);
            }
            if (t.retries > 0) request.writer.print(
                "~{d}",
                .{t.retries},
            ) catch return error.OutOfMemory;
            // A running turn reads them at its next model call, since a completion steers into a
            // running parent turn. A turn sent its cancel takes no steers, so the request
            // queues and starts the next turn, as one does for a turn that no longer takes them.
            const steer = !idle and !a.cancel_sent;
            try out.commands.append(
                gpa,
                try std.json.Stringify.valueAlloc(
                    gpa,
                    .{
                        .type = "send",
                        .request_id = request.written(),
                        .text = text,
                        .steer = steer,
                    },
                    .{},
                ),
            );
        };
        if (out.cancel) assert(a.cancel_sent);
        // A private turn leaves the assigned status unchanged. Clear the durable idle marker
        // before its journal can accept work, even if the process dies before run.started.
        if (idle and out.commands.items.len != 0 and a.create_id.len != 0 and
            terminal(t.nodes[id].status)) try t.saveRow(id);
        return out;
    }

    /// The caller's defaults for a spawned child, and the 16 random bytes of its session id.
    pub const Context = struct {
        model: []const u8,
        /// Empty when the caller runs on the API's default, which its child then does too.
        effort: []const u8,
        random: [16]u8,
        hand: []const u8 = "",
        options: ChildOptions = .{},
        route: Route = .{},
        /// Where a `spawn_agent` call puts its child. Only that tool reads it.
        place: Place = .parent,
        /// The child's label, one of `Config.labels` or empty.
        label: []const u8 = "",
    };

    pub const Target = union(enum) { host, parent, node: Id };
    pub const Completion = union(enum) { host, parent, node: Id, many: []const Target };

    /// Both tool calls and SDK commands borrow the parsed recipients from the call arena.
    pub fn parseTargets(arena: std.mem.Allocator, value: Value) ?Completion {
        const values = if (value == .array) value.array.items else &[_]Value{value};
        if (values.len == 0 or values.len > max_targets) return null;
        const targets = arena.alloc(Target, values.len) catch return null;
        for (values, targets) |v, *item| item.* = switch (v) {
            .integer, .number_string => .{ .node = intOf(v) orelse return null },
            .string => if (std.mem.eql(u8, v.string, "parent"))
                .parent
            else if (std.mem.eql(u8, v.string, "host"))
                .host
            else
                return null,
            else => return null,
        };
        return .{ .many = targets };
    }

    fn resolve(parent: Id, completion: Completion) ?Route {
        var route: Route = .{};
        switch (completion) {
            .host => {},
            .parent => route.add(parent),
            .node => |id| route.add(id),
            .many => |targets| {
                if (targets.len == 0 or targets.len > max_targets) return null;
                for (targets) |target| switch (target) {
                    .host => {},
                    .parent => route.add(parent),
                    .node => |id| route.add(id),
                };
            },
        }
        std.sort.insertion(Id, route.ids[0..route.len], {}, std.sort.asc(Id));
        return route;
    }

    fn reachable(t: *Table, route: Route) bool {
        for (route.slice()) |id| {
            if (id >= t.state.count) return false;
            if (t.nodes[id].status == .closed or t.nodes[id].status == .closing) return false;
        }
        return true;
    }

    pub const ChildOptions = struct {
        mode: enum { foreground, background } = .background,
        completion: ?Completion = null,
        model: ?[]const u8 = null,
        /// Null keeps the parent's provider. Another one needs `model`.
        provider: ?Placement = null,
        hand: ?[]const u8 = null,
    };

    /// A provider by its id, empty for the root's, and the harness that runs the child's model
    /// there, which counts only when the provider is not the parent's.
    pub const Placement = struct { id: []const u8, harness: Harness };

    /// Where the host puts the child of a `spawn_agent` call, which names a provider by its id and
    /// whose models only the host knows.
    pub const Place = union(enum) {
        /// The parent's provider, which the call named or left out.
        parent,
        /// Another provider.
        other: Placement,
        /// The call names a provider that the tool does not list.
        unknown,
        /// The call names another provider and no model.
        no_model,
        /// The named provider does not run the model for agents of this tree.
        unserved,
        /// The call names no provider, and its model belongs to this one, not to the parent's. The
        /// tree never guesses who pays.
        elsewhere: []const u8,
    };

    /// The provider and the model that a `spawn_agent` call names, for the host to place.
    pub const Named = struct { provider: ?[]const u8 = null, model: ?[]const u8 = null };

    /// Reads what the call's input names. Input that is no JSON names nothing, and `call` refuses it.
    pub fn named(arena: std.mem.Allocator, input_bytes: []const u8) error{OutOfMemory}!Named {
        const input = std.json.parseFromSliceLeaky(
            Value,
            arena,
            input_bytes,
            .{ .parse_numbers = false },
        ) catch |err| switch (err) {
            // A provider that went unread would put the child on the caller's.
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
        if (input != .object) return .{};
        return .{
            .provider = stringField(input.object, "provider"),
            .model = stringField(input.object, "model"),
        };
    }

    /// The harness node `id` runs.
    pub fn harnessOf(t: *const Table, id: Id) Harness {
        assert(id < t.state.count);
        const a = &t.agents[id];
        assert((a.harness == null) == (a.provider.len == 0));
        return a.harness orelse t.harness;
    }

    pub fn retain(t: *Table, id: Id) error{ UnknownChild, ChildRefused, OutOfMemory }!void {
        if (id == 0 or id >= t.state.count) return error.UnknownChild;
        const n = &t.nodes[id];
        if (n.status == .closed or n.status == .closing) return error.ChildRefused;
        const a = &t.agents[id];
        if (a.foreground) return;
        if (a.create_id.len != 0) {
            a.foreground = true;
            errdefer a.foreground = false;
            return t.saveRow(id);
        }
        // Host creation keys cannot use the agent prefix. Keep the original assignment route.
        a.create_id = try t.gpa.dupe(u8, "agent-retained");
        a.foreground = true;
        n.parked = terminal(n.status) and !a.chat and a.mail.items.len == 0;
        errdefer {
            t.gpa.free(a.create_id);
            a.create_id = &.{};
            a.foreground = false;
            n.parked = false;
        }
        try t.saveRow(id);
    }

    /// Answers a call of agent tool `name` by node `caller`, with `input` the JSON the model
    /// sent. Text lives in `arena`.
    pub fn call(
        t: *Table,
        arena: std.mem.Allocator,
        caller: Id,
        name: []const u8,
        input_bytes: []const u8,
        context: Context,
    ) Error!Outcome {
        const input = std.json.parseFromSliceLeaky(
            Value,
            arena,
            input_bytes,
            .{ .parse_numbers = false },
        ) catch return .{
            .answer = .{ .text = "The tool call input was not valid JSON.", .err = true },
        };
        if (input != .object) return .{
            .answer = .{ .text = "The tool call input was not a JSON object.", .err = true },
        };
        const Tool = enum {
            submit_result,
            spawn_agent,
            send_agent_message,
            list_agents,
            interrupt_agent,
            close_agent,
        };
        const tool = std.meta.stringToEnum(
            Tool,
            name,
        ) orelse return .{ .answer = .{ .text = "unknown agent tool", .err = true } };
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        const result: Result = switch (tool) {
            .submit_result => try t.submitResult(arena, caller, input.object),
            .spawn_agent => try t.spawn(arena, caller, input.object, w, context),
            .send_agent_message => try t.message(arena, caller, input.object, w),
            .list_agents => try t.list(caller, input.object, w),
            .interrupt_agent => return t.interrupt(caller, input.object, w),
            .close_agent => try t.close(caller, input.object, w),
        };
        return .{ .answer = switch (result) {
            .ok => .{ .text = out.written() },
            .text => |text| .{ .text = text },
            .err => |text| .{ .text = text, .err = true },
        } };
    }

    const Result = union(enum) { ok, text: []const u8, err: []const u8 };

    fn submitResult(
        t: *Table,
        arena: std.mem.Allocator,
        caller: Id,
        input: std.json.ObjectMap,
    ) Error!Result {
        if (caller == 0) return .{
            .err = "submit_result is for agents the root started. The root answers in assistant " ++
                "text.",
        };
        // A host conversation's result goes to the host, not the parent.
        if (t.agents[caller].chat) return .{
            .err = "submit_result is not open in a conversation with the host; answer as " ++
                "assistant text.",
        };
        const output = input.get("output") orelse return .{ .err = "submit_result needs output" };
        const schema_text = t.agents[caller].schema;
        const schema = std.json.parseFromSliceLeaky(
            Value,
            arena,
            schema_text,
            .{ .parse_numbers = false },
        ) catch return .{ .err = "the output schema is not valid JSON" };
        var accepted = output;
        var errors: std.ArrayList(u8) = .empty;
        var count: u32 = 0;
        if (!try validate(arena, schema, output, "", "", &errors, &count)) decoded: {
            // A string holding JSON that matches is decoded once. The xAI and Chat Completions
            // forms of the tool take a number, a boolean, or null only this way.
            if (output == .string) if (std.json.parseFromSliceLeaky(
                Value,
                arena,
                output.string,
                .{ .parse_numbers = false },
            )) |inner| {
                var ignored: std.ArrayList(u8) = .empty;
                var none: u32 = 0;
                if (try validate(arena, schema, inner, "", "", &ignored, &none)) {
                    accepted = inner;
                    break :decoded;
                }
            } else |_| {};
            return .{
                .err = try arena.print(
                    "the output does not match the required schema. Fix it and call " ++
                        "submit_result again in this turn without repeating side effects.{s} " ++
                        "required schema: {s}.",
                    .{ errors.items, schema_text },
                ),
            };
        }
        const bytes = try std.json.Stringify.valueAlloc(t.gpa, accepted, .{});
        assert(bytes.len > 0);
        const a = &t.agents[caller];
        if (a.output) |o| t.gpa.free(o);
        a.output = bytes;
        t.save(caller);
        return .{
            .text = "{\"accepted\":true,\"status\":\"accepted\",\"durable\":true,\"next\":\"The " ++
                "submitted output is the result. End with one short sentence and no tool calls.\"}",
        };
    }

    fn spawn(
        t: *Table,
        arena: std.mem.Allocator,
        caller: Id,
        input: std.json.ObjectMap,
        w: *std.Io.Writer,
        context: Context,
    ) Error!Result {
        var defaults = context;
        if (input.get("mode")) |v| {
            if (v != .string) return .{ .err = "mode must be foreground or background" };
            defaults.options.mode = std.meta.stringToEnum(@TypeOf(defaults.options.mode), v.string) orelse
                return .{ .err = "mode must be foreground or background" };
        }
        const foreground = defaults.options.mode == .foreground;
        const prompt = stringField(input, "prompt") orelse if (input.contains("prompt"))
            return .{ .err = "prompt must be a string" }
        else
            "";
        if (input.contains("role") or input.contains("task"))
            return .{ .err = "Use prompt instead of role and task." };
        if (!foreground and prompt.len == 0) return .{ .err = "A background agent needs a prompt." };
        const completion: Completion = if (input.get("completion")) |v|
            parseTargets(arena, v) orelse return .{ .err = invalid_completion }
        else if (prompt.len == 0) .host else .parent;
        defaults.route = resolve(caller, completion) orelse return .{ .err = invalid_completion };
        if (prompt.len == 0 and defaults.route.len != 0)
            return .{ .err = "A child without a prompt has no result to report." };
        // The core checks the parent at spawn (E5). Only an explicit route can add peers.
        if (input.contains("completion") and !t.reachable(defaults.route))
            return .{ .err = invalid_completion };
        if (stringField(input, "harness")) |harness| if (!std.mem.eql(
            u8,
            harness,
            @tagName(t.harnessOf(caller)),
        )) return .{
            .err = try arena.print(
                "harness {s} is not served for agents; omit it to inherit {s}",
                .{ harness, @tagName(t.harnessOf(caller)) },
            ),
        };
        const provider = stringField(input, "provider") orelse if (input.contains("provider"))
            return .{ .err = "provider must be a string" }
        else
            "";
        const model = stringField(input, "model") orelse "";
        switch (context.place) {
            .parent => {},
            .other => |place| defaults.options.provider = place,
            .unknown => return .{ .err = try arena.print(
                "provider {s} is not one that spawn_agent lists",
                .{provider},
            ) },
            .no_model => return .{ .err = try arena.print(
                "Name a model of provider {s}. Yours does not run there.",
                .{provider},
            ) },
            .unserved => return .{ .err = try arena.print(
                "provider {s} does not run {s} for agents here",
                .{ provider, model },
            ) },
            .elsewhere => |id| return .{ .err = try arena.print(
                "{s} is a model of provider {s}. Set provider to run the child there.",
                .{ model, id },
            ) },
        }
        if (input.get("label")) |v| {
            if (v != .string) return .{ .err = "label must be a string" };
            for (t.labels) |label| {
                if (std.mem.eql(u8, label, v.string)) break;
            } else return .{ .err = try arena.print(
                "label {s} is not one that spawn_agent lists",
                .{v.string},
            ) };
            defaults.label = v.string;
        }
        // Agent budgets are not served, so a budget is refused before the child exists.
        if (input.get("budget_usd")) |budget| if (budget != .null)
            return .{
                .err = "budget_usd is not offered here: this host does not meter what agents spend",
            };
        const schema: []const u8 = if (input.get("output_contract")) |contract| switch (contract) {
            .null => "{\"type\":\"string\"}",
            else => if (foreground)
                return .{ .err = "Only background agents take output_contract." }
            else
                contractSchema(arena, contract) catch |err| return .{ .err = switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Duplicate => "duplicate output_contract field name",
                    error.EmptyEnum => "output_contract string_enum requires at least one value",
                    error.Invalid => "output_contract is not a valid contract node",
                } },
        } else "{\"type\":\"string\"}";
        defaults.model = stringField(input, "model") orelse context.model;
        // An agent without an effort runs on its model's default, and so do the agents it starts.
        const inherited = if (caller == 0) context.effort else t.agents[caller].thinking;
        // An effort of the parent's model may not exist on another provider's.
        const fallback = if (context.place == .other) "" else inherited;
        defaults.effort = stringField(input, "thinking") orelse fallback;
        const key = if (foreground) "agent-foreground" else "";
        const id = switch (try t.startChild(caller, prompt, schema, defaults, key)) {
            .created => |id| id,
            .refused => |r| return .{ .err = try refusal(w, r, caller) },
            .failed => return .{ .err = "the host cannot start another agent session" },
        };
        var s: std.json.Stringify = .{ .writer = w };
        writeStart(&s, &t.agents[id], id, t.harnessOf(id)) catch return error.OutOfMemory;
        return .ok;
    }

    pub const Creation = union(enum) { created: Id, refused: tree.Refusal, failed };

    /// The stored row is both the creation receipt and the task to resume before journal entry one.
    pub fn createChild(
        t: *Table,
        parent: Id,
        key: []const u8,
        prompt: []const u8,
        context: Context,
    ) error{ OutOfMemory, Conflict, InvalidCommand, UnknownChild }!Creation {
        if (parent >= t.state.count) return error.UnknownChild;
        const options = context.options;
        const foreground = options.mode == .foreground;
        const fallback: Completion = if (prompt.len == 0) .host else .parent;
        const route = resolve(parent, options.completion orelse fallback) orelse return error.InvalidCommand;
        if (prompt.len == 0 and (!foreground or route.len != 0)) return error.InvalidCommand;
        if (key.len == 0 or key.len > 96 or
            std.mem.startsWith(u8, key, "agent-") or std.mem.startsWith(u8, key, "host-message-"))
            return error.InvalidCommand;
        for (key) |c| if (c < 32 or c == 127) return error.InvalidCommand;
        for ([_][]const u8{ key, prompt }) |s| if (!std.unicode.utf8ValidateSlice(s))
            return error.InvalidCommand;
        if (options.model) |m| if (m.len == 0 or !std.unicode.utf8ValidateSlice(m))
            return error.InvalidCommand;
        // A model of one provider means nothing on another, so a change of provider names both.
        const moves = if (options.provider) |p|
            !std.mem.eql(u8, p.id, t.agents[parent].provider)
        else
            false;
        if (moves and options.model == null) return error.InvalidCommand;
        for (t.agents[1..t.state.count], 1..) |a, i| {
            if (t.nodes[i].parent != parent or !std.mem.eql(u8, key, a.create_id)) continue;
            if (foreground != a.conversation) return error.Conflict;
            if (options.provider) |p| if (!std.mem.eql(u8, p.id, a.provider)) return error.Conflict;
            if (!std.mem.eql(Id, route.slice(), a.initial)) return error.Conflict;
            if (options.model) |m| if (!std.mem.eql(u8, m, a.model)) return error.Conflict;
            if (options.hand) |h| if (!std.mem.eql(u8, h, a.hand)) return error.Conflict;
            if (!std.mem.eql(u8, prompt, a.task)) return error.Conflict;
            return .{ .created = @intCast(i) };
        }
        var defaults = context;
        if (t.nodes[parent].status == .closed or t.nodes[parent].status == .closing)
            return .{ .refused = .not_running };
        if (!t.reachable(route)) return error.UnknownChild;
        defaults.route = route;
        if (parent != 0) {
            defaults.model = t.agents[parent].model;
            defaults.effort = t.agents[parent].thinking;
        }
        // An effort of the parent's model may not exist on the child's.
        if (moves) defaults.effort = "" else defaults.options.provider = null;
        return t.startChild(parent, prompt, "{\"type\":\"string\"}", defaults, key);
    }

    fn startChild(
        t: *Table,
        caller: Id,
        task: []const u8,
        schema: []const u8,
        context: Context,
        key: []const u8,
    ) Error!Creation {
        const gpa = t.gpa;
        // D-10 applies only to a model call in a host conversation. Host tasks report normally.
        const chat = key.len == 0 and caller != 0 and t.agents[caller].chat;
        if (t.full() or !try t.reserve(t.state.count)) return .{ .refused = .full };
        const id = switch (tree.step(
            &t.state,
            .{
                .spawn = .{
                    .caller = if (chat or key.len != 0) tree.host else caller,
                    .parent = caller,
                    .grant = 0,
                },
            },
        )) {
            .created => |id| id,
            .refused => |r| return .{ .refused = r },
            else => unreachable,
        };
        // A new node takes the next id, below the table's bound, and never the root's.
        assert(id != 0);
        assert(id < t.state.count);
        const a = &t.agents[id];
        const conversation = context.options.mode == .foreground;
        const recipients = context.route.slice();
        const parent_only = recipients.len == 1 and recipients[0] == caller;
        a.* = .{
            .to_chat = chat,
            .foreground = conversation,
            .conversation = conversation,
            .virgin = conversation,
            .host_only = conversation or !parent_only,
        };
        var published = false;
        errdefer if (!published) {
            // A zero grant reserves only the next id and one live child on the parent.
            a.free(gpa);
            t.nodes[caller].live -= 1;
            t.state.count -= 1;
        };
        a.create_id = try gpa.dupe(u8, key);
        if (key.len != 0) a.initial = try gpa.dupe(Id, recipients);
        if (a.host_only and recipients.len != 0)
            try t.track(id, try gpa.dupe(u8, "agent-task"), context.route);
        a.task = try gpa.dupe(u8, task);
        a.schema = try gpa.dupe(u8, schema);
        a.model = try gpa.dupe(u8, context.options.model orelse context.model);
        const above = &t.agents[caller];
        const place: Placement = context.options.provider orelse
            .{ .id = above.provider, .harness = t.harnessOf(caller) };
        a.provider = try gpa.dupe(u8, place.id);
        a.harness = if (place.id.len == 0) null else place.harness;
        const inherited = if (caller == 0) context.hand else t.agents[caller].hand;
        a.hand = try gpa.dupe(u8, context.options.hand orelse inherited);
        a.thinking = try gpa.dupe(u8, context.effort);
        a.label = try gpa.dupe(u8, context.label);
        a.session = std.fmt.bytesToHex(context.random, .lower);
        if (task.len != 0) {
            try a.mail.ensureUnusedCapacity(gpa, 1);
            a.mail.appendAssumeCapacity(.{ .command = try t.taskCommand(id) });
        }
        if (a.conversation) {
            t.nodes[id].status = .completed;
            t.nodes[id].parked = task.len == 0;
        } else _ = tree.step(&t.state, .{ .start = id });
        if (key.len != 0) try t.saveRow(id);
        published = true;
        if (t.nodes[id].parked) return .{ .created = id };
        const posted = t.hooks.post(t.hooks.ctx, id);
        if (key.len == 0) t.save(id);
        if (!posted) {
            // No drive runs and none starts, so the node closes before anyone sees it run.
            _ = try t.closeSubtree(tree.host, id, null);
            return .failed;
        }
        return .{ .created = id };
    }

    /// What a prompt's receipt says of its result, in zeptos's own words. A result starts a private
    /// turn (`deliverReport`), so it never reaches a caller that waits for it inside its turn.
    const receipt_own = "The result starts a new turn of yours after this turn ends. End this " ++
        "turn to receive it. It cannot arrive while you wait or poll.";
    const receipt_other = "The result does not come to you. Set completion to parent on a prompt " ++
        "whose result you need.";

    const invalid_completion = "Use host, parent or an open agent ID, alone or in a list of 1 to 16.";

    fn message(
        t: *Table,
        arena: std.mem.Allocator,
        caller: Id,
        input: std.json.ObjectMap,
        w: *std.Io.Writer,
    ) Error!Result {
        const gpa = t.gpa;
        const to = intField(input, "agent_id") orelse parent: {
            // D-7: `"parent"` names the caller's parent.
            const relative = t.relative_addressing and std.mem.eql(
                u8,
                stringField(input, "agent_id") orelse "",
                "parent",
            );
            if (!relative) return .{ .err = "send_agent_message needs agent_id" };
            if (caller == 0) return .{ .err = "the root agent has no parent" };
            break :parent t.nodes[caller].parent;
        };
        if (input.contains("prompt")) {
            if (input.contains("message") or input.contains("purpose") or
                input.contains("priority") or input.contains("in_reply_to"))
                return .{ .err = "Send either a prompt or a coordination message." };
            if (to == 0 or to >= t.state.count or t.nodes[to].parent != caller)
                return .{ .err = "Send a prompt only to your own child." };
            const prompt = stringField(input, "prompt") orelse "";
            if (prompt.len == 0) return .{ .err = "Provide a nonempty prompt." };
            const route: Completion = if (input.get("completion")) |v|
                parseTargets(arena, v) orelse return .{ .err = invalid_completion }
            else
                .host;
            const recipients = resolve(caller, route) orelse return .{ .err = invalid_completion };
            const key = if (recipients.len == 0) null else try arena.print(
                "agent-prompt-{d}",
                .{t.messages + 1},
            );
            if (try t.submit(to, prompt, false, key, route)) |r|
                return .{ .err = try refusal(w, r, to) };
            const own = std.mem.indexOfScalar(Id, recipients.slice(), caller) != null;
            return .{ .text = try arena.print(
                "{{\"agent_id\":{d},\"status\":\"queued\",\"next\":\"{s}\"}}",
                .{ to, if (own) receipt_own else receipt_other },
            ) };
        }
        if (input.contains("completion")) return .{ .err = "Use completion with prompt." };
        const body = stringField(
            input,
            "message",
        ) orelse return .{ .err = "send_agent_message needs message" };
        const urgent = std.mem.eql(u8, stringField(input, "priority") orelse "deferred", "urgent");
        const purpose = stringField(input, "purpose") orelse "coordinate";
        const Purpose = enum { delegate, coordinate, finding, question, reply };
        const kind = std.meta.stringToEnum(
            Purpose,
            purpose,
        ) orelse return .{ .err = "unknown message purpose" };
        // A delegate message replaces a task, so only a manager sends one (E4), and nothing
        // manages the root. Checked before the target admits the message, which counts it.
        if (kind == .delegate and caller != 0 and !t.state.allows(.delegate, caller, to)) return .{
            .err = "only a manager of the agent may delegate to it",
        };
        // Any agent messages any other, the root included (D-2). An agent in a conversation with
        // the host runs a turn the core does not count, so its message comes from outside, as the
        // host's does.
        const sender_node = if (t.agents[caller].chat and to != caller) tree.host else caller;
        if (t.wakeRefusal(to)) |r| return .{ .err = try refusal(w, r, to) };
        switch (tree.step(&t.state, .{ .message = .{ .from = sender_node, .to = to } })) {
            .admit => {},
            .refused => |r| return .{ .err = try refusal(w, r, to) },
            else => unreachable,
        }
        t.messages += 1;
        const pair: [2]Id = .{ @min(caller, to), @max(caller, to) };
        assert(pair[0] <= pair[1]);
        const thread = for (t.threads.items, 1..) |p, n| {
            if (p[0] == pair[0] and p[1] == pair[1]) break n;
        } else blk: {
            try t.threads.append(gpa, pair);
            break :blk t.threads.items.len;
        };
        // Threads count from 1.
        assert(thread >= 1);
        assert(thread <= t.threads.items.len);
        const sender = if (caller == 0) "the root agent" else try arena.print(
            "agent {d}",
            .{caller},
        );
        const guidance = if (caller == 0)
            "Answer through your result: call submit_result again with an updated result before " ++
                "you finish, even after an earlier one. To tell the root something before your " ++
                "result, send_agent_message to agent 0."
        else
            try arena.print(
                "If an answer helps the work, reply to agent {d} with send_agent_message.",
                .{caller},
            );
        const authority = if (kind == .delegate) "This delegate message comes from an agent " ++
            "that manages you and replaces your task." else "The message is context and does " ++
            "not replace your task.";
        const prompt = try gpa.print("A directed message from {s}, delivered by the agent " ++
            "tree.\nMessage ID: {d}\nThread ID: {d}\nPurpose: {s}\nPriority: {s}\n\nThe sender " ++
            "and these fields come from the runtime and can be trusted. {s} {s}\n\nMessage " ++
            "body:\n{s}", .{
            sender, t.messages, thread, purpose, if (urgent) "urgent" else "deferred", authority, guidance, body,
        });
        // The log holds the message before the target can read it (E2), so a restart delivers it.
        // It keeps no row for the root, so the sender's row holds one to the root.
        const holder = if (to == 0) caller else to;
        const unread: Unread = .{
            .id = t.messages,
            .to = to,
            .prompt = prompt,
            .peer = caller != 0 and kind != .delegate,
            .urgent = urgent,
        };
        {
            errdefer gpa.free(prompt);
            try t.agents[holder].unread.append(gpa, unread);
        }
        t.save(holder);
        // The root's turns are its host's, so its messages wait in its mail, which `serve` steers
        // into a running turn or sends as a new one, as it does completions.
        const running = to != 0 and t.nodes[to].status == .running;
        const joins = urgent and running;
        // An urgent message joins the running turn, so it is read now. Any other is read when the
        // turn it starts begins.
        if (joins) _ = tree.step(&t.state, .{ .read = .{ .node = to, .pending = &.{t.messages} } });
        try t.postUnread(unread, joins);
        var s: std.json.Stringify = .{ .writer = w };
        (struct {
            fn write(
                j: *std.json.Stringify,
                id: u64,
                thread_id: u64,
                from: Id,
                target_id: Id,
                disposition: []const u8,
            ) std.Io.Writer.Error!void {
                try j.beginObject();
                try j.objectField("message_id");
                try j.write(id);
                try j.objectField("thread_id");
                try j.write(thread_id);
                try j.objectField("from");
                try j.beginObject();
                try j.objectField("kind");
                if (from == 0) try j.write("root") else {
                    try j.write("agent");
                    try j.objectField("agent_id");
                    try j.write(from);
                }
                try j.endObject();
                try j.objectField("to_agent_id");
                try j.write(target_id);
                try j.objectField("disposition");
                try j.write(disposition);
                try j.endObject();
            }
        }).write(
            &s,
            t.messages,
            thread,
            caller,
            to,
            if (to == 0) "delivered" else if (!running) "started" else if (urgent) "steered" else "queued",
        ) catch return error.OutOfMemory;
        return .ok;
    }

    fn list(t: *Table, caller: Id, input: std.json.ObjectMap, w: *std.Io.Writer) Error!Result {
        const completed = boolField(input, "include_completed");
        const self_too = boolField(input, "include_self");
        const after = intField(input, "after_agent_id") orelse 0;
        var limit = intField(input, "limit") orelse std.math.maxInt(u32);
        // D-7: only the agents at this relation to the caller.
        const kin: ?[2]u32 = if (!t.relative_addressing) null else if (input.get(
            "relation",
        )) |v| kin: {
            const bad: Result = .{ .err = "relation needs up and down" };
            if (v != .object) return bad;
            break :kin .{
                intField(v.object, "up") orelse return bad,
                intField(v.object, "down") orelse return bad,
            };
        } else null;
        assert(t.state.count >= 1);
        var s: std.json.Stringify = .{ .writer = w };
        s.beginObject() catch return error.OutOfMemory;
        s.objectField("agents") catch return error.OutOfMemory;
        s.beginArray() catch return error.OutOfMemory;
        // The root is listed first, as agent 0, so any agent can find and message it (D-2). The
        // caller with `include_self` is listed whatever its status, since a conversation with the
        // host runs while its status reads completed.
        for (0..t.state.count) |i| {
            const id: Id = @intCast(i);
            if ((id <= after and !(id == 0 and input.get(
                "after_agent_id",
            ) == null)) or limit == 0) continue;
            if (id == caller and !self_too) continue;
            const status = t.nodes[id].status;
            if (!completed and id != caller and status != .pending and status != .running and
                status != .interrupted) continue;
            if (kin) |k| {
                const r = t.state.relation(caller, id);
                if (r.up != k[0] or r.down != k[1]) continue;
            }
            limit -= 1;
            t.writeEntry(
                &s,
                caller,
                id,
                .{ .access = true, .kin = true },
            ) catch return error.OutOfMemory;
        }
        s.endArray() catch return error.OutOfMemory;
        s.endObject() catch return error.OutOfMemory;
        return .ok;
    }

    /// The `interrupt_agent` of `caller` on `id` that `call` blocked still waits: `id` runs and
    /// the caller was not told to close. A closing caller stops waiting, so a close never waits
    /// on a caller that waits on the closer (`src/sim/tree.zig`).
    pub fn interrupting(t: *const Table, caller: Id, id: Id) bool {
        return t.nodes[id].status == .running and !t.agents[caller].close;
    }

    fn interrupt(
        t: *Table,
        caller: Id,
        input: std.json.ObjectMap,
        w: *std.Io.Writer,
    ) Error!Outcome {
        const id = intField(
            input,
            "agent_id",
        ) orelse return .{ .answer = .{ .text = "interrupt_agent needs agent_id", .err = true } };
        switch (tree.step(&t.state, .{ .interrupt = .{ .caller = caller, .node = id } })) {
            .interrupt => {},
            .refused => |r| return .{
                .answer = .{
                    // The caller runs, since it called, so it is the target that is idle.
                    .text = if (r == .not_running) "the agent is not in a turn" else try refusal(w, r, id),
                    .err = true,
                },
            },
            else => unreachable,
        }
        // The core admits an interrupt only of a known node that runs.
        assert(id < t.state.count);
        assert(t.nodes[id].status == .running);
        t.agents[id].interrupt = true;
        t.hooks.kick(t.hooks.ctx, id);
        return .{ .interrupt = id };
    }

    fn close(t: *Table, caller: Id, input: std.json.ObjectMap, w: *std.Io.Writer) Error!Result {
        const id = intField(
            input,
            "agent_id",
        ) orelse return .{ .err = "close_agent needs agent_id" };
        var stopped: std.ArrayList(Id) = .empty;
        defer stopped.deinit(t.gpa);
        if (try t.closeSubtree(caller, id, &stopped)) |r| return .{ .err = try refusal(w, r, id) };
        // A close that went ahead stopped at least the node it names.
        assert(stopped.items.len > 0);
        assert(t.nodes[id].status == .closed);
        var s: std.json.Stringify = .{ .writer = w };
        s.beginObject() catch return error.OutOfMemory;
        s.objectField("agents") catch return error.OutOfMemory;
        s.beginArray() catch return error.OutOfMemory;
        for (stopped.items) |n| t.writeEntry(
            &s,
            caller,
            n,
            .{ .usage = true },
        ) catch return error.OutOfMemory;
        s.endArray() catch return error.OutOfMemory;
        s.endObject() catch return error.OutOfMemory;
        return .ok;
    }

    /// `{"agents":[entry]}` for node `id` as `caller` sees it, the answer to an interrupt once it
    /// took effect, in `arena`.
    pub fn report(t: *Table, arena: std.mem.Allocator, caller: Id, id: Id) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var s: std.json.Stringify = .{ .writer = &out.writer };
        s.beginObject() catch return error.OutOfMemory;
        s.objectField("agents") catch return error.OutOfMemory;
        s.beginArray() catch return error.OutOfMemory;
        t.writeEntry(&s, caller, id, .{ .usage = true }) catch return error.OutOfMemory;
        s.endArray() catch return error.OutOfMemory;
        s.endObject() catch return error.OutOfMemory;
        return out.written();
    }

    /// Writes the directory entry for `id` as `caller` sees it.
    fn writeEntry(
        t: *Table,
        s: *std.json.Stringify,
        caller: Id,
        id: Id,
        options: EntryOptions,
    ) std.Io.Writer.Error!void {
        assert(t.state.count <= t.nodes.len);
        const a = &t.agents[id];
        const node = t.nodes[id];
        try s.beginObject();
        try s.objectField("agent_id");
        try s.write(id);
        try s.objectField("mode");
        try s.write(if (id == 0 or a.foreground) "foreground" else "background");
        if (a.label.len != 0) {
            try s.objectField("label");
            try s.write(a.label);
        }
        try s.objectField("prompt");
        try s.write(a.task);
        try s.objectField("parent_agent_id");
        if (id == 0 or node.parent == 0) try s.write(null) else try s.write(node.parent);
        try s.objectField("status");
        try s.beginObject();
        try s.objectField("state");
        try s.write(@tagName(node.status));
        // A list shows every output, and a stop or an interrupt only one the caller has not
        // received.
        if (node.status == .completed and (options.access or
            a.received < node.revision)) if (a.result) |r|
        {
            try s.objectField("output");
            try s.beginWriteRaw();
            try s.writer.writeAll(r);
            s.endWriteRaw();
        };
        if (node.status == .failed) if (a.result) |r| {
            try s.objectField("error");
            try s.write(r);
        };
        try s.endObject();
        if (options.access) {
            try s.objectField("can_message");
            try s.write(
                caller != id and node.status != .pending and node.status != .closing and
                    node.status != .closed,
            );
            try s.objectField("can_manage");
            const open = node.status != .closing and node.status != .closed;
            // `can_manage` is one flag, so it is set when the policy allows any action.
            const manages = for (std.enums.values(tree.Action)) |action| {
                if (t.state.allows(action, caller, id)) break true;
            } else false;
            try s.write(open and manages);
        }
        try s.objectField("model");
        try s.beginObject();
        try s.objectField("backend");
        try s.write(@tagName(t.harnessOf(id)));
        try s.objectField("model");
        try s.write(a.model);
        try s.endObject();
        try s.objectField("thinking");
        try s.write(a.thinking);
        try s.objectField("reasoning_mode");
        try s.write("standard");
        if (options.usage and a.usage.turns > 0) {
            try s.objectField("usage");
            try s.beginObject();
            inline for (.{
                .{ "completed_turns", a.usage.turns },
                .{ "input_tokens", a.usage.input },
                .{ "cached_input_tokens", 0 },
                .{ "cache_write_input_tokens", 0 },
                .{ "output_tokens", a.usage.output },
                .{ "reasoning_output_tokens", 0 },
                .{ "unpriced_turns", a.usage.turns },
            }) |field| {
                try s.objectField(field[0]);
                try s.write(field[1]);
            }
            try s.endObject();
        }
        if (options.kin) {
            // D-6: the entry ends with the node's depth and its relation to the caller.
            const r = t.state.relation(caller, id);
            try s.objectField("depth");
            try s.write(node.depth);
            try s.objectField("relation");
            try s.beginObject();
            try s.objectField("up");
            try s.write(r.up);
            try s.objectField("down");
            try s.write(r.down);
            try s.endObject();
        }
        try s.endObject();
    }

    /// The completion prompt for one child, or the batch prompt for several.
    fn completionPrompt(t: *Table, ids: []const Id) error{OutOfMemory}![]u8 {
        assert(ids.len > 0);
        for (ids) |id| assert(id != 0);
        const gpa = t.gpa;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        if (ids.len == 1) {
            const id = ids[0];
            const a = t.agents[id];
            const result = a.result orelse "";
            (switch (a.outcome) {
                .failed => w.print(
                    "Agent {d} failed: {s}\n\nDecide whether to retry, recover, or report the " ++
                        "failure, finish the remaining work, and answer the user. Do not repeat " ++
                        "side effects the agent already caused.\n\n",
                    .{ id, result },
                ),
                .completed => w.print(
                    "Agent {d} completed with this result:\n{s}\n\nUse the fields the next step " ++
                        "needs, check or integrate them, finish the remaining work, and answer " ++
                        "the user. Do not just repeat the result.\n\n",
                    .{ id, result },
                ),
                .interrupted => w.print(
                    "Agent {d} stopped before it finished. Call list_agents with " ++
                        "include_completed=true to inspect agent {d}, then resume it with a " ++
                        "message, replace it, or go on without it, and answer the user.\n\n",
                    .{ id, id },
                ),
            }) catch return error.OutOfMemory;
        } else {
            w.print("{d} agents finished:\n", .{ids.len}) catch return error.OutOfMemory;
            for (ids) |id| {
                const result = t.agents[id].result orelse "";
                (switch (t.agents[id].outcome) {
                    .failed => w.print("Agent {d} failed: {s}\n", .{ id, result }),
                    .completed => w.print("Agent {d} completed: {s}\n", .{ id, result }),
                    .interrupted => w.print("Agent {d} stopped before it finished.\n", .{id}),
                }) catch return error.OutOfMemory;
            }
            w.writeAll(
                "\nUse the fields the next step needs and check or integrate them. Retry, " ++
                    "recover, or report a failed agent. For an interrupted one, call " ++
                    "list_agents with include_completed=true, then resume it with a message, " ++
                    "replace it, or go on without it. Finish the remaining work and answer the " ++
                    "user, without just repeating the results or the side effects the agents " ++
                    "already caused.\n\n",
            ) catch return error.OutOfMemory;
        }
        const last = ids[ids.len - 1];
        w.print(
            "<agent_completion agent_id=\"{d}\" status=\"{t}\" />",
            .{ last, t.agents[last].outcome },
        ) catch return error.OutOfMemory;
        for (ids) |id| t.agents[id].received = t.nodes[id].revision;
        return out.toOwnedSlice();
    }
};

const missing_result = "the agent\'s turn ended without an accepted submit_result call. Check " ++
    "what it did before choosing a recovery. A final answer in text is not a result, and the " ++
    "task\'s side effects should not run again.";

fn terminal(status: tree.Status) bool {
    return status != .pending and status != .running;
}

const EntryOptions = struct { access: bool = false, kin: bool = false, usage: bool = true };

fn writeStart(
    s: *std.json.Stringify,
    a: *const Agent,
    id: Id,
    harness: Harness,
) std.Io.Writer.Error!void {
    // Only a spawned child starts, and nothing closed it yet.
    assert(id != 0);
    assert(!a.close);
    try s.beginObject();
    try s.objectField("agent_id");
    try s.write(id);
    try s.objectField("session_id");
    try s.write(@as([]const u8, &a.session));
    try s.objectField("mode");
    try s.write(if (a.foreground) "foreground" else "background");
    try s.objectField("status");
    try s.beginObject();
    try s.objectField("state");
    try s.write(if (a.virgin and a.task.len == 0) "waiting" else "running");
    try s.endObject();
    try s.objectField("model");
    try s.beginObject();
    try s.objectField("backend");
    try s.write(@tagName(harness));
    try s.objectField("model");
    try s.write(a.model);
    try s.endObject();
    try s.objectField("thinking");
    try s.write(a.thinking);
    try s.objectField("reasoning_mode");
    try s.write("standard");
    try s.endObject();
}

/// The error text for a refusal of an action on `id`.
fn refusal(w: *std.Io.Writer, r: tree.Refusal, id: Id) error{OutOfMemory}![]const u8 {
    // The writer holds nothing yet, so its buffer is the refusal alone.
    assert(w.buffered().len == 0);
    if (r == .unknown) {
        w.print("unknown agent_id {d}", .{id}) catch return error.OutOfMemory;
        return w.buffered();
    }
    const text = refusalText(r);
    assert(text.len > 0);
    return text;
}

fn refusalText(r: tree.Refusal) []const u8 {
    return switch (r) {
        .unknown => "unknown agent_id",
        .unauthorized => "only the agent's ancestors manage it",
        .not_running => "the caller is not in a turn",
        .too_deep => "the task tree is at its depth limit, so do the work directly",
        .over_budget => "the agent budget is spent",
        .capacity => "too many agents run at this depth; wait for one to finish",
        .full => "the task tree is full",
        .not_started => "the agent has not started",
        .closing => "the agent is closing or closed",
        .unread_full => "the agent holds 64 unread messages; wait for it to read them",
        .self => "an agent cannot message or manage itself",
        .busy => "the agent is busy",
    };
}

/// What a node's journal says of a prompt that the tree sent to the node.
const Taken = enum {
    /// The journal does not hold it.
    absent,
    /// The open turn holds it as a steer and has not read it.
    steered,
    /// The turn that held it as a steer ended without reading it.
    dropped,
    /// The model read it, or the engine holds it for a turn of its own.
    held,
};

/// Reads the records of a node's journal in order for the prompt that `key` finds. A restarted
/// engine reads them by the same rule (`Engine.restore`).
fn takenBy(entries: []const []const u8, key: anytype) Taken {
    const Type = core.journal.Type;
    var taken: Taken = .absent;
    for (entries) |entry| {
        const kind = if (entry.len < 16) 0xff else entry[12];
        switch (kind) {
            // The text of a model or a tool can name any request.
            @backingInt(Type.result), @backingInt(Type.interrupted) => continue,
            @backingInt(Type.finished), @backingInt(Type.cancelling) => {
                if (taken == .steered) taken = .dropped;
                continue;
            },
            // The first model call names the turn's own request, and a later one reads the steers.
            @backingInt(Type.intent) => if (std.mem.readInt(u32, entry[8..12], .little) != 0) {
                if (entry[13] == @backingInt(core.journal.Kind.model) and taken == .steered)
                    taken = .held;
                continue;
            },
            else => {},
        }
        if (!key.in(entry)) continue;
        const steered = kind == core.journal.request_record and entry[13] == 0;
        taken = if (steered) .steered else .held;
    }
    return taken;
}

/// Finds a request id in a journal entry. The entry holds it as a field, its length and its bytes, so
/// a prompt that names the same id does not match.
const RequestKey = struct {
    request: []const u8,

    fn in(key: RequestKey, entry: []const u8) bool {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, entry, at, key.request)) |start| {
            at = start + key.request.len;
            if (start >= 4 and std.mem.readInt(u32, entry[start - 4 ..][0..4], .little) == key.request.len)
                return true;
        }
        return false;
    }
};

/// Finds a completion's key in a journal entry (E3's `known`).
const CompletionKey = struct {
    node: Id,
    revision: u32,
    /// 0 finds any attempt, as a log written before rows held one needs.
    attempt: u32,

    fn in(key: CompletionKey, entry: []const u8) bool {
        return holdsCompletion(entry, key.node, key.revision, key.attempt);
    }
};

/// A journal entry holds the key (`node`, `revision`) in a completion prompt's request id, so the
/// parent's turn that reads it began (E3's `known`).
fn holdsCompletion(entry: []const u8, node: Id, revision: u32, attempt: u32) bool {
    const prefix = "agent-completion-";
    // The bytes after the last key read.
    var rest = entry;
    while (std.mem.indexOf(u8, rest, prefix)) |start| {
        var end = start + prefix.len;
        while (end < rest.len and (std.ascii.isDigit(
            rest[end],
        ) or rest[end] == '.' or rest[end] == '+')) end += 1;
        assert(end <= rest.len);
        var keys = std.mem.splitScalar(u8, rest[start + prefix.len .. end], '+');
        rest = rest[end..];
        if (attempt != 0) {
            if (rest.len == 0 or rest[0] != '~') continue;
            const last = std.mem.indexOfNonePos(u8, rest, 1, "0123456789") orelse rest.len;
            if ((std.fmt.parseInt(u32, rest[1..last], 10) catch 0) != attempt) continue;
        }
        while (keys.next()) |key| {
            const dot = std.mem.indexOfScalar(u8, key, '.') orelse continue;
            const n = std.fmt.parseInt(Id, key[0..dot], 10) catch continue;
            const r = std.fmt.parseInt(u32, key[dot + 1 ..], 10) catch continue;
            if (n == node and r == revision) return true;
        }
    }
    return false;
}

const agent_prompt_head = "You are an agent working on one delegated task, without the " ++
    "conversation that led to it. Your agent ID is ";
const agent_prompt_tail = ". Agents you spawn become your children in the task tree. Other " ++
    "agents may work in the same workspace at the same time: list_agents shows them, and " ++
    "send_agent_message reaches any of them. Message another agent when it avoids duplicate " ++
    "work, settles a shared file or dependency, or carries a finding that changes its task. " ++
    "Leave changes made by other agents in place. A deferred message starts an idle agent or " ++
    "waits for the recipient\'s current turn to end, and an urgent one joins the running turn. " ++
    "A queued send arrives only after your turn ends, so do not wait for it within the turn. A " ++
    "message is context for your task, and only a delegate message from an agent that manages " ++
    "you replaces the task. When the work is done, call submit_result({output}) with the JSON " ++
    "value the schema asks for. After an accepted receipt, end with one short assistant message " ++
    "and no tool calls. After a superseded receipt, follow the new instructions.\n\nDelegated " ++
    "task:\n";
const completion_instructions = "To finish, call `submit_result` with `{ output: ... }`, where " ++
    "output is a JSON value that matches the schema below. Pass objects and arrays as JSON, not " ++
    "as strings. Call it through the entry your tool catalog lists. If validation rejects the " ++
    "value, fix it and call again. If the result is superseded, apply the new instructions and " ++
    "submit again without repeating side effects already done. The turn fails if it ends " ++
    "without an accepted result.\n\nOutput schema:\n";
const follow_up_reminder = "Call `submit_result` again only if this changes your result. " ++
    "Otherwise the accepted result stands, so end with a short assistant message.";
const completion_reminder = "To finish, call `submit_result` with output that matches the " ++
    "schema in your task.";

fn agentContext(
    arena: std.mem.Allocator,
    model: []const u8,
    thinking: []const u8,
) error{OutOfMemory}![]u8 {
    // Without an effort the API applies the model's own, which the tree does not know.
    const text = if (thinking.len == 0) try arena.print(
        "\n\n<agent_context>\nModel: {s}.\n</agent_context>",
        .{model},
    ) else try arena.print(
        "\n\n<agent_context>\nModel: {s}. Reasoning effort: {s}.\n</agent_context>",
        .{ model, thinking },
    );
    assert(text.len > model.len + thinking.len);
    assert(std.mem.endsWith(u8, text, "</agent_context>"));
    return text;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = object.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolField(object: std.json.ObjectMap, name: []const u8) bool {
    const v = object.get(name) orelse return false;
    return v == .bool and v.bool;
}

fn intField(object: std.json.ObjectMap, name: []const u8) ?u32 {
    return intOf(object.get(name) orelse return null);
}

/// A count of tokens or messages, 0 when absent.
fn wideField(object: std.json.ObjectMap, name: []const u8) u64 {
    const v = object.get(name) orelse return 0;
    return if (v == .number_string) std.fmt.parseUnsigned(u64, v.number_string, 10) catch 0 else 0;
}

fn intOf(v: Value) ?u32 {
    return switch (v) {
        .number_string => |s| std.fmt.parseUnsigned(u32, s, 10) catch null,
        .integer => |i| std.math.cast(u32, i),
        else => null,
    };
}

/// The JSON Schema built from an output contract, with object fields sorted by name.
fn contractSchema(
    arena: std.mem.Allocator,
    node: Value,
) error{ OutOfMemory, Duplicate, EmptyEnum, Invalid }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeContract(arena, &out.writer, node);
    // Every contract node writes a schema object, or `true` for `any`.
    assert(out.written().len > 0);
    assert(std.mem.indexOfScalar(u8, "{t", out.written()[0]) != null);
    return out.written();
}

fn writeContract(
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    node: Value,
) error{ OutOfMemory, Duplicate, EmptyEnum, Invalid }!void {
    if (node != .object) return error.Invalid;
    const kind = stringField(node.object, "kind") orelse return error.Invalid;
    const Kind = enum { object, array, string, string_enum, integer, number, boolean, null, any };
    const write = struct {
        fn all(out: *std.Io.Writer, bytes: []const u8) error{OutOfMemory}!void {
            out.writeAll(bytes) catch return error.OutOfMemory;
        }
    }.all;
    switch (std.meta.stringToEnum(Kind, kind) orelse return error.Invalid) {
        .object => {
            const fields = node.object.get("fields") orelse return error.Invalid;
            if (fields != .array) return error.Invalid;
            const items = fields.array.items;
            if (items.len > std.math.maxInt(u32)) return error.Invalid;
            const order = try arena.alloc(u32, items.len);
            for (order, 0..) |*o, i| {
                o.* = @intCast(i);
                if (items[i] != .object or stringField(
                    items[i].object,
                    "name",
                ) == null) return error.Invalid;
            }
            std.mem.sort(u32, order, items, struct {
                fn less(list: []const Value, a: u32, b: u32) bool {
                    return std.mem.lessThan(
                        u8,
                        list[a].object.get("name").?.string,
                        list[b].object.get("name").?.string,
                    );
                }
            }.less);
            for (order[@min(1, order.len)..], order[0..order.len -| 1]) |b, a| if (std.mem.eql(
                u8,
                items[a].object.get("name").?.string,
                items[b].object.get("name").?.string,
            )) return error.Duplicate;
            try write(w, "{\"type\":\"object\",\"properties\":{");
            for (order, 0..) |i, n| {
                if (n > 0) try write(w, ",");
                std.json.Stringify.encodeJsonString(
                    items[i].object.get("name").?.string,
                    .{},
                    w,
                ) catch return error.OutOfMemory;
                try write(w, ":");
                try writeContract(
                    arena,
                    w,
                    items[i].object.get("schema") orelse return error.Invalid,
                );
            }
            try write(w, "},\"required\":[");
            var first = true;
            for (order) |i| if (boolField(items[i].object, "required")) {
                if (!first) try write(w, ",");
                first = false;
                std.json.Stringify.encodeJsonString(
                    items[i].object.get("name").?.string,
                    .{},
                    w,
                ) catch return error.OutOfMemory;
            };
            try write(w, "],\"additionalProperties\":false}");
        },
        .array => {
            try write(w, "{\"type\":\"array\",\"items\":");
            try writeContract(arena, w, node.object.get("items") orelse return error.Invalid);
            try write(w, "}");
        },
        .string_enum => {
            const values = node.object.get("values") orelse return error.Invalid;
            if (values != .array) return error.Invalid;
            if (values.array.items.len == 0) return error.EmptyEnum;
            try write(w, "{\"type\":\"string\",\"enum\":");
            std.json.Stringify.value(values, .{}, w) catch return error.OutOfMemory;
            try write(w, "}");
        },
        .any => try write(w, "true"),
        inline .string, .integer, .number, .boolean, .null => |k| try write(
            w,
            "{\"type\":\"" ++ @tagName(k) ++ "\"}",
        ),
    }
}

/// Checks `value` against the schema subset `contractSchema` builds and appends each failure as
/// ` instance {path}: schema {path}.`, at most four. Returns whether it holds.
fn validate(
    arena: std.mem.Allocator,
    schema: Value,
    value: Value,
    at: []const u8,
    schema_at: []const u8,
    errors: *std.ArrayList(u8),
    count: *u32,
) error{OutOfMemory}!bool {
    // The first failure counted also wrote its line.
    if (count.* > 0) assert(errors.items.len > 0);
    if (schema == .bool) return schema.bool;
    if (schema != .object) return true;
    const fail = struct {
        fn add(
            a: std.mem.Allocator,
            list: *std.ArrayList(u8),
            n: *u32,
            instance: []const u8,
            path: []const u8,
            keyword: []const u8,
        ) error{OutOfMemory}!bool {
            if (n.* < 4) {
                const line = try a.print(
                    " instance {s}: schema {s}/{s}.",
                    .{ instance, path, keyword },
                );
                try list.appendSlice(a, line);
            }
            n.* += 1;
            return false;
        }
    }.add;
    if (stringField(schema.object, "type")) |kind| {
        const ok = if (std.mem.eql(
            u8,
            kind,
            "object",
        )) value == .object else if (std.mem.eql(
            u8,
            kind,
            "array",
        )) value == .array else if (std.mem.eql(
            u8,
            kind,
            "string",
        )) value == .string else if (std.mem.eql(
            u8,
            kind,
            "boolean",
        )) value == .bool else if (std.mem.eql(
            u8,
            kind,
            "null",
        )) value == .null else if (std.mem.eql(
            u8,
            kind,
            "number",
        )) value == .number_string or value == .integer or value == .float else if (std.mem.eql(
            u8,
            kind,
            "integer",
        )) isInteger(value) else true;
        if (!ok) return fail(arena, errors, count, at, schema_at, "type");
    }
    var holds = true;
    if (schema.object.get("enum")) |values| if (values == .array) {
        const found = for (values.array.items) |v| {
            if (v == .string and value == .string and std.mem.eql(
                u8,
                v.string,
                value.string,
            )) break true;
        } else false;
        if (!found) holds = try fail(arena, errors, count, at, schema_at, "enum");
    };
    if (value == .object) {
        if (schema.object.get("properties")) |props| if (props == .object) {
            var it = props.object.iterator();
            while (it.next()) |entry| if (value.object.get(entry.key_ptr.*)) |member| {
                const inner_at = try arena.print("{s}/{s}", .{ at, entry.key_ptr.* });
                const inner_schema = try arena.print(
                    "{s}/properties/{s}",
                    .{ schema_at, entry.key_ptr.* },
                );
                holds = try validate(
                    arena,
                    entry.value_ptr.*,
                    member,
                    inner_at,
                    inner_schema,
                    errors,
                    count,
                ) and holds;
            };
        };
        if (schema.object.get(
            "required",
        )) |required| if (required == .array) for (required.array.items) |name| {
            if (name == .string and value.object.get(name.string) == null) holds = try fail(
                arena,
                errors,
                count,
                at,
                schema_at,
                "required",
            );
        };
        if (schema.object.get("additionalProperties")) |extra| if (extra == .bool and !extra.bool) {
            const props = schema.object.get("properties");
            var it = value.object.iterator();
            while (it.next()) |entry| {
                const known = if (props) |p| p == .object and p.object.get(
                    entry.key_ptr.*,
                ) != null else false;
                if (!known) holds = try fail(
                    arena,
                    errors,
                    count,
                    at,
                    schema_at,
                    "additionalProperties",
                );
            }
        };
    }
    if (value == .array) if (schema.object.get("items")) |items| {
        for (value.array.items, 0..) |member, i| {
            const inner_at = try arena.print("{s}/{d}", .{ at, i });
            holds = try validate(
                arena,
                items,
                member,
                inner_at,
                try arena.print("{s}/items", .{schema_at}),
                errors,
                count,
            ) and holds;
        }
    };
    return holds;
}

fn isInteger(value: Value) bool {
    return switch (value) {
        .integer => true,
        .number_string => |s| std.mem.indexOfAny(
            u8,
            s,
            ".eE",
        ) == null or (std.fmt.parseFloat(f64, s) catch return false) == @trunc(
            std.fmt.parseFloat(f64, s) catch return false,
        ),
        else => false,
    };
}

test "contract schemas sort fields by name and validation names the failing paths" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Expected bytes written by hand from the rules in `contractSchema`: `zeta` sorts after
    // `alpha`, and only required fields are listed.
    const contract = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"kind":"object","fields":[{"name":"zeta","schema":{"kind":"array","items":{"kind":"integer"}},"required":true},{"name":"alpha","schema":{"kind":"string_enum","values":["a","b"]},"required":false}]}
    , .{ .parse_numbers = false });
    const schema_text = try contractSchema(arena, contract);
    try std.testing.expectEqualStrings(
        \\{"type":"object","properties":{"alpha":{"type":"string","enum":["a","b"]},"zeta":{"type":"array","items":{"type":"integer"}}},"required":["zeta"],"additionalProperties":false}
    , schema_text);
    const schema = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        schema_text,
        .{ .parse_numbers = false },
    );
    const cases = [_]struct { value: []const u8, holds: bool, errors: []const u8 }{
        .{ .value = "{\"zeta\":[1,2]}", .holds = true, .errors = "" },
        .{
            .value = "{\"zeta\":[1,2.5],\"alpha\":\"c\"}",
            .holds = false,
            .errors = " instance /alpha: schema /properties/alpha/enum. instance /zeta/1: " ++
                "schema /properties/zeta/items/type.",
        },
        .{
            .value = "{\"extra\":true}",
            .holds = false,
            .errors = " instance : schema /required. instance : schema /additionalProperties.",
        },
        .{ .value = "\"text\"", .holds = false, .errors = " instance : schema /type." },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(
            Value,
            arena,
            case.value,
            .{ .parse_numbers = false },
        );
        var errors: std.ArrayList(u8) = .empty;
        var count: u32 = 0;
        try std.testing.expectEqual(
            case.holds,
            try validate(arena, schema, value, "", "", &errors, &count),
        );
        try std.testing.expectEqualStrings(case.errors, errors.items);
    }
}

test "a restore routes again only the completions whose keys the parent's journal lacks" {
    // E3 across a restart: the root's journal names keys in completion request ids. Node 11 and
    // revision 10 sit beside node 1 and revision 1, so a prefix match would be wrong.
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"completed\",\"revision\":1,\"session\":\"00000000" ++
            "000000000000000000000001\",\"result\":\"\\\"a\\\"\"}",
        "{\"node\":2,\"parent\":0,\"status\":\"completed\",\"revision\":1,\"session\":\"00000000" ++
            "000000000000000000000002\",\"result\":\"\\\"b\\\"\"}",
        "{\"node\":3,\"parent\":2,\"status\":\"completed\",\"revision\":2,\"waited\":2,\"session" ++
            "\":\"00000000000000000000000000000003\"}",
    };
    const cases = [_]struct { entries: []const []const u8, owed: []const Id }{
        .{ .entries = &.{"\x05agent-completion-2.1+1.1\x00text"}, .owed = &.{} },
        .{ .entries = &.{ "agent-completion-11.1+1.10", "agent-completion-2.1" }, .owed = &.{1} },
        .{ .entries = &.{}, .owed = &.{ 1, 2 } },
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        /// The root's journal is the case's, and no child has one.
        fn journal(root: []const []const u8, id: Id, entries: *std.ArrayList([]u8)) void {
            if (id != 0) return;
            for (root) |e| entries.append(
                std.testing.allocator,
                std.testing.allocator.dupe(u8, e) catch unreachable,
            ) catch unreachable;
        }
    };
    for (cases) |case| {
        var t: Table = try .init(
            gpa,
            .{ .max_depth = 2 },
            .{
                .ctx = null,
                .post = Host.post,
                .kick = Host.none,
                .stop = Host.none,
                .save = Host.save,
            },
        );
        defer t.deinit();
        try t.restore(&rows, case.entries, Host.journal);
        var owed: std.ArrayList(Id) = .empty;
        defer owed.deinit(gpa);
        for (t.agents[0].mail.items) |m| try owed.append(gpa, m.completion);
        try std.testing.expectEqualSlices(Id, case.owed, owed.items);
        // Node 3's row is from a log written while agents waited: a `wait_agent` took its
        // completion, so its parent owes it nothing.
        try std.testing.expectEqual(0, t.agents[2].mail.items.len);
        try std.testing.expectEqual(4, t.state.count);
        try std.testing.expectEqual(2, t.nodes[3].depth);
    }
}

test "a restore sends an urgent message into the running turn unless the journal holds its request" {
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"messages\":1,\"session\":\"00000000" ++
            "000000000000000000000001\",\"unread\":[{\"id\":1,\"to\":1,\"prompt\":\"stop\"," ++
            "\"peer\":true,\"urgent\":true,\"tries\":0}]}",
    };
    // A queued request's record: the type byte 4, its kind 2, then its id and its text as fields.
    const head = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x02\x00\x00";
    const cases = [_]struct { entry: []const u8, sent: bool }{
        .{ .entry = head ++ "\x0f\x00\x00\x00agent-message-1\x04\x00\x00\x00stop", .sent = false },
        // A longer id, and a prompt that names the message.
        .{ .entry = head ++ "\x10\x00\x00\x00agent-message-11\x04\x00\x00\x00stop", .sent = true },
        .{ .entry = head ++ "\x02\x00\x00\x00r1\x13\x00\x00\x00see agent-message-1", .sent = true },
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(entry: []const u8, _: Id, entries: *std.ArrayList([]u8)) void {
            entries.append(
                std.testing.allocator,
                std.testing.allocator.dupe(u8, entry) catch unreachable,
            ) catch unreachable;
        }
    };
    for (cases) |case| {
        var t: Table = try .init(
            gpa,
            .{ .max_depth = 2 },
            .{
                .ctx = null,
                .post = Host.post,
                .kick = Host.none,
                .stop = Host.none,
                .save = Host.save,
            },
        );
        defer t.deinit();
        try t.restore(&rows, case.entry, Host.journal);
        var mail = try t.serve(1, false);
        defer mail.deinit(gpa);
        try std.testing.expectEqual(@intFromBool(case.sent), mail.commands.items.len);
        for (mail.commands.items) |command| {
            try std.testing.expect(std.mem.indexOf(u8, command, "\"agent-message-1\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, command, "\"steer\":true") != null);
        }
    }
}

test {
    std.testing.refAllDecls(Table);
}

test "a completion steers into its parent's running turn, and a child that finishes twice before the parent reads it is listed once, with its outcome" {
    // A child's completion goes to a parent that runs as a steer into its running turn, and to
    // an idle parent as a send that starts a turn. Found by
    // `src/sim/tree.zig` (seed 1): the root's prompt listed child 1 once per finish,
    // `agent-completion-1.2+1.2`, both with the latest result.
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000001\"}",
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(_: []const []const u8, _: Id, _: *std.ArrayList([]u8)) void {}
    };
    var t: Table = try .init(
        gpa,
        .{ .max_depth = 2 },
        .{
            .ctx = null,
            .post = Host.post,
            .kick = Host.none,
            .stop = Host.none,
            .save = Host.save,
        },
    );
    defer t.deinit();
    const none: []const []const u8 = &.{};
    try t.restore(&rows, none, Host.journal);
    t.onRun(
        1,
        "{\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{\"stat" ++
            "us\":\"completed\"}}",
    );
    // The root is in a turn, so the completion is steered into it.
    var busy = try t.serve(0, false);
    defer busy.deinit(gpa);
    try std.testing.expectEqual(1, busy.commands.items.len);
    const steered = try std.json.parseFromSlice(
        struct { type: []const u8, request_id: []const u8, steer: bool },
        gpa,
        busy.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer steered.deinit();
    try std.testing.expectEqualStrings("send", steered.value.type);
    try std.testing.expectEqualStrings("agent-completion-1.1", steered.value.request_id);
    try std.testing.expect(steered.value.steer);
    try std.testing.expectEqual(0, t.agents[0].mail.items.len);
    // Revisions 2 and 3 end before the idle root reads either, so the prompt that starts its
    // next turn lists the child once, at revision 3.
    for ([_][2][]const u8{ .{ "3", "4" }, .{ "5", "6" } }, 1..) |seqs, n| {
        var started: [128]u8 = undefined;
        var completed: [160]u8 = undefined;
        t.onRun(
            1,
            try std.fmt.bufPrint(
                &started,
                "{{\"request_id\":\"agent-message-{d}\",\"seq\":{s},\"type\":\"run.started\",\"p" ++
                    "ayload\":{{}}}}",
                .{ n, seqs[0] },
            ),
        );
        t.onRun(
            1,
            try std.fmt.bufPrint(
                &completed,
                "{{\"request_id\":\"agent-message-{d}\",\"seq\":{s},\"type\":\"run.completed\"," ++
                    "\"payload\":{{\"status\":\"completed\"}}}}",
                .{ n, seqs[1] },
            ),
        );
    }
    // A fourth turn starts before the root reads revision 3, which still failed: the child
    // submitted nothing. The prompt names that outcome, not the running status.
    t.onRun(
        1,
        "{\"request_id\":\"agent-message-3\",\"seq\":7,\"type\":\"run.started\",\"payload\":{}}",
    );
    var idle = try t.serve(0, true);
    defer idle.deinit(gpa);
    try std.testing.expectEqual(1, idle.commands.items.len);
    const started = try std.json.parseFromSlice(
        struct { request_id: []const u8, text: []const u8, steer: bool },
        gpa,
        idle.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer started.deinit();
    try std.testing.expectEqualStrings("agent-completion-1.3", started.value.request_id);
    try std.testing.expect(!started.value.steer);
    try std.testing.expect(std.mem.indexOf(u8, started.value.text, "agents finished") == null);
    try std.testing.expect(std.mem.startsWith(u8, started.value.text, "Agent 1 failed: "));
    try std.testing.expect(
        std.mem.endsWith(
            u8,
            started.value.text,
            "<agent_completion agent_id=\"1\" status=\"failed\" />",
        ),
    );
}

test "a host conversation with a child stays with the child, and a host steer into an assigned turn joins it" {
    // A turn the host starts on a child is a conversation with that child: its prompt carries no
    // `submit_result` reminder and its end routes nothing to the parent. A host steer into a
    // turn the parent assigned joins that turn, whose result still goes to the parent.
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000001\"}",
        "{\"node\":2,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000002\"}",
        "{\"node\":3,\"parent\":1,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000003\"}",
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(_: []const []const u8, _: Id, _: *std.ArrayList([]u8)) void {}
    };
    const Send = struct { request_id: []const u8, text: []const u8, steer: bool = false };
    var t: Table = try .init(
        gpa,
        .{ .max_depth = 2 },
        .{
            .ctx = null,
            .post = Host.post,
            .kick = Host.none,
            .stop = Host.none,
            .save = Host.save,
        },
    );
    defer t.deinit();
    const none: []const []const u8 = &.{};
    try t.restore(&rows, none, Host.journal);
    t.onRun(
        1,
        "{\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{\"stat" ++
            "us\":\"completed\"}}",
    );
    var first = try t.serve(0, true);
    defer first.deinit(gpa);
    try std.testing.expectEqual(1, first.commands.items.len);

    // The idle child starts a conversation turn on the host's message.
    try std.testing.expectEqual(null, try t.hostMessage(1, "hello", false));
    var chat = try t.serve(1, true);
    defer chat.deinit(gpa);
    try std.testing.expectEqual(1, chat.commands.items.len);
    const sent = try std.json.parseFromSlice(
        Send,
        gpa,
        chat.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer sent.deinit();
    try std.testing.expectEqualStrings("host-message-1", sent.value.request_id);
    try std.testing.expect(std.mem.startsWith(u8, sent.value.text, "hello\n\n<agent_context>"));
    try std.testing.expect(std.mem.indexOf(u8, sent.value.text, "submit_result") == null);
    t.onRun(
        1,
        "{\"protocol_version\":1,\"request_id\":\"host-message-1\",\"seq\":3,\"type\":\"run.star" ++
            "ted\",\"payload\":{}}",
    );
    try std.testing.expectEqual(.failed, t.nodes[1].status);
    // Child 3's completion waits for the turn after the conversation.
    t.onRun(
        3,
        "{\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{\"stat" ++
            "us\":\"completed\"}}",
    );
    var held = try t.serve(1, false);
    defer held.deinit(gpa);
    try std.testing.expectEqual(0, held.commands.items.len);
    // A steer reaches the conversation turn with no reminder either.
    try std.testing.expectEqual(null, try t.hostMessage(1, "and more", true));
    var steer = try t.serve(1, false);
    defer steer.deinit(gpa);
    try std.testing.expectEqual(1, steer.commands.items.len);
    const steered = try std.json.parseFromSlice(
        Send,
        gpa,
        steer.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer steered.deinit();
    try std.testing.expectEqualStrings("host-message-2", steered.value.request_id);
    try std.testing.expect(
        std.mem.startsWith(u8, steered.value.text, "and more\n\n<agent_context>"),
    );
    try std.testing.expect(std.mem.indexOf(u8, steered.value.text, "submit_result") == null);
    try std.testing.expect(steered.value.steer);
    t.onRun(
        1,
        "{\"protocol_version\":1,\"request_id\":\"host-message-1\",\"seq\":4,\"type\":\"run.comp" ++
            "leted\",\"payload\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":7,\"outpu" ++
            "t_tokens\":3}}}",
    );
    try std.testing.expectEqual(.failed, t.nodes[1].status);
    try std.testing.expectEqual(1, t.nodes[1].revision);
    try std.testing.expectEqual(10, t.agents[1].usage.input + t.agents[1].usage.output);
    var quiet = try t.serve(0, true);
    defer quiet.deinit(gpa);
    try std.testing.expectEqual(0, quiet.commands.items.len);
    var after = try t.serve(1, true);
    defer after.deinit(gpa);
    try std.testing.expectEqual(1, after.commands.items.len);
    const next = try std.json.parseFromSlice(
        Send,
        gpa,
        after.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer next.deinit();
    try std.testing.expectEqualStrings("agent-completion-3.1", next.value.request_id);

    // A steer into child 2's assigned turn joins it, and the turn's end goes to the root.
    try std.testing.expectEqual(null, try t.hostMessage(2, "hurry", true));
    var join = try t.serve(2, false);
    defer join.deinit(gpa);
    try std.testing.expectEqual(1, join.commands.items.len);
    const joined = try std.json.parseFromSlice(
        Send,
        gpa,
        join.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer joined.deinit();
    try std.testing.expect(std.mem.startsWith(u8, joined.value.text, "hurry\n\n<agent_context>"));
    try std.testing.expect(std.mem.indexOf(u8, joined.value.text, "submit_result") == null);
    try std.testing.expect(joined.value.steer);
    t.onRun(
        2,
        "{\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{\"stat" ++
            "us\":\"completed\"}}",
    );
    var routed = try t.serve(0, true);
    defer routed.deinit(gpa);
    try std.testing.expectEqual(1, routed.commands.items.len);
    const completion = try std.json.parseFromSlice(
        Send,
        gpa,
        routed.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer completion.deinit();
    try std.testing.expectEqualStrings("agent-completion-2.1", completion.value.request_id);
}

test "any agent messages any other, the root included, and the root is listed as agent 0" {
    // Agent 3 is the root's grandchild, agent 2 its uncle, and agent 4 its cousin. Every send is
    // admitted, a message to the root reaches its mail and starts or steers a root turn with
    // request id `agent-message-N`, and list_agents names the root first.
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000001\"}",
        "{\"node\":2,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000002\"}",
        "{\"node\":3,\"parent\":1,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000003\"}",
        "{\"node\":4,\"parent\":2,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000004\"}",
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(_: []const []const u8, _: Id, _: *std.ArrayList([]u8)) void {}
    };
    const Send = struct { request_id: []const u8, text: []const u8, steer: bool = false };
    var t: Table = try .init(
        gpa,
        .{ .max_depth = 2 },
        .{
            .ctx = null,
            .post = Host.post,
            .kick = Host.none,
            .stop = Host.none,
            .save = Host.save,
        },
    );
    defer t.deinit();
    const none: []const []const u8 = &.{};
    try t.restore(&rows, none, Host.journal);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: Table.Context = .{ .model = "m", .effort = "medium", .random = @splat(0) };
    for ([_]Id{ 0, 2, 4 }) |to| {
        const input = try arena.print("{{\"agent_id\":{d},\"message\":\"hi\"}}", .{to});
        const out = try t.call(arena, 3, "send_agent_message", input, context);
        try std.testing.expect(!out.answer.err);
        try std.testing.expect(
            std.mem.indexOf(
                u8,
                out.answer.text,
                try arena.print("\"to_agent_id\":{d}", .{to}),
            ) != null,
        );
    }
    // A delegate message to the root is refused before the root counts it.
    const delegate = try t.call(
        arena,
        3,
        "send_agent_message",
        "{\"agent_id\":0,\"message\":\"do it\",\"purpose\":\"delegate\"}",
        context,
    );
    try std.testing.expect(delegate.answer.err);
    try std.testing.expectEqual(1, t.nodes[0].unread);
    // An idle root starts a turn on the message, the bare prompt.
    var idle = try t.serve(0, true);
    defer idle.deinit(gpa);
    try std.testing.expectEqual(1, idle.commands.items.len);
    const started = try std.json.parseFromSlice(
        Send,
        gpa,
        idle.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer started.deinit();
    try std.testing.expectEqualStrings("agent-message-1", started.value.request_id);
    try std.testing.expect(!started.value.steer);
    try std.testing.expect(std.mem.endsWith(u8, started.value.text, "Message body:\nhi"));
    try std.testing.expectEqual(0, t.nodes[0].unread);
    // A running root reads the next one at its next step.
    _ = try t.call(
        arena,
        4,
        "send_agent_message",
        "{\"agent_id\":0,\"message\":\"again\"}",
        context,
    );
    var busy = try t.serve(0, false);
    defer busy.deinit(gpa);
    try std.testing.expectEqual(1, busy.commands.items.len);
    const steered = try std.json.parseFromSlice(
        Send,
        gpa,
        busy.commands.items[0],
        .{ .ignore_unknown_fields = true },
    );
    defer steered.deinit();
    try std.testing.expectEqualStrings("agent-message-4", steered.value.request_id);
    try std.testing.expect(steered.value.steer);
    // `list_agents` names the root first, and a caller whose status reads completed, as in a
    // conversation with the host, still lists itself with include_self.
    t.onRun(
        3,
        "{\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.completed\",\"payload\":{\"stat" ++
            "us\":\"completed\"}}",
    );
    t.onRun(
        3,
        "{\"protocol_version\":1,\"request_id\":\"host-message-9\",\"seq\":3,\"type\":\"run.star" ++
            "ted\",\"payload\":{}}",
    );
    const listed = try t.call(arena, 3, "list_agents", "{\"include_self\":true}", context);
    const List = struct {
        agents: []const struct {
            agent_id: u32,
            mode: []const u8,
            parent_agent_id: ?u32,
            can_message: bool,
        },
    };
    const list = try std.json.parseFromSliceLeaky(
        List,
        arena,
        listed.answer.text,
        .{ .ignore_unknown_fields = true },
    );
    try std.testing.expectEqual(5, list.agents.len);
    try std.testing.expectEqual(0, list.agents[0].agent_id);
    try std.testing.expectEqualStrings("foreground", list.agents[0].mode);
    try std.testing.expectEqual(null, list.agents[0].parent_agent_id);
    try std.testing.expect(list.agents[0].can_message);
    try std.testing.expectEqual(3, list.agents[3].agent_id);
    // The conversation's sender messages the root too, though the core does not count its turn.
    const chat = try t.call(
        arena,
        3,
        "send_agent_message",
        "{\"agent_id\":0,\"message\":\"hi from the chat\"}",
        context,
    );
    try std.testing.expect(!chat.answer.err);
}

test "a closed agent holds its record's strings and nothing else" {
    // 1,000 agents each run, submit, report to the root, and close. What the table still holds
    // beyond its slots, allocated at init, is each closed agent's prompt, schema, model,
    // thinking, and result: 5 + 17 + 1 + 6 + 6 = 35 bytes here. Anything a turn left behind,
    // such as a mailbox's capacity, would show as more per agent. The count starts after the
    // first agent closes, since the root's live mailbox keeps the capacity its first turn grew.
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const gpa = counting.allocator();
    const n = 1000;
    var t: Table = try .init(gpa, .{
        .max_depth = 1,
        .max_nodes = n + 1,
    }, .{ .ctx = null, .post = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
    }.post, .kick = struct {
        fn none(_: ?*anyopaque, _: Id) void {}
    }.none, .stop = struct {
        fn none(_: ?*anyopaque, _: Id) void {}
    }.none, .save = struct {
        fn save(_: ?*anyopaque, _: []const u8) void {}
    }.save });
    defer t.deinit();
    var base: u64 = 0;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const context: Table.Context = .{ .model = "m", .effort = "medium", .random = @splat(0) };
    for (1..n + 1) |i| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const id: Id = @intCast(i);
        try std.testing.expect(
            !(try t.call(
                arena,
                0,
                "spawn_agent",
                "{\"prompt\":\"do it\"}",
                context,
            )).answer.err,
        );
        var served = try t.serve(id, true);
        served.deinit(gpa);
        try std.testing.expect(
            !(try t.call(arena, id, "submit_result", "{\"output\":\"done\"}", context)).answer.err,
        );
        t.onRun(
            id,
            "{\"protocol_version\":1,\"request_id\":\"agent-task\",\"seq\":2,\"type\":\"run.comp" ++
                "leted\",\"payload\":{\"status\":\"completed\"}}",
        );
        var root = try t.serve(0, true);
        try std.testing.expectEqual(1, root.commands.items.len);
        root.deinit(gpa);
        const close = try arena.print("{{\"agent_id\":{d}}}", .{id});
        try std.testing.expect(!(try t.call(arena, 0, "close_agent", close, context)).answer.err);
        try std.testing.expectEqual(.closed, t.nodes[id].status);
        if (i == 1) base = counting.allocated_bytes - counting.freed_bytes;
    }
    const held = counting.allocated_bytes - counting.freed_bytes - base;
    try std.testing.expectEqual(@as(u64, 35 * (n - 1)), held);
}

test "a turn a parent ends while its closing child stops is not counted in the close report" {
    // The native host's stop waits with its lock released, so the lead can end a turn while the
    // sleeper stops. The close reports the closed lead without usage
    // (`tests/golden/claude-direct-agents-subtree`).
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000001\"}",
        "{\"node\":2,\"parent\":1,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000002\"}",
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(_: []const []const u8, _: Id, _: *std.ArrayList([]u8)) void {}
        /// While the sleeper stops, the lead's turn ends, as its wait on the stopping sleeper
        /// returned.
        fn stop(ctx: ?*anyopaque, id: Id) void {
            const t: *Table = @ptrCast(@alignCast(ctx.?));
            if (id == 2) t.onRun(
                1,
                "{\"request_id\":\"agent-task\",\"seq\":3,\"type\":\"run.completed\",\"payload\"" ++
                    ":{\"status\":\"completed\",\"usage\":{\"input_tokens\":90,\"output_tokens\"" ++
                    ":43}}}",
            );
        }
    };
    var t: Table = try .init(
        gpa,
        .{ .max_depth = 2 },
        .{
            .ctx = null,
            .post = Host.post,
            .kick = Host.none,
            .stop = Host.stop,
            .save = Host.save,
        },
    );
    defer t.deinit();
    t.hooks.ctx = &t;
    const none: []const []const u8 = &.{};
    try t.restore(&rows, none, Host.journal);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const outcome = try t.call(
        arena.allocator(),
        0,
        "close_agent",
        "{\"agent_id\":1}",
        .{ .model = "m", .effort = "medium", .random = @splat(0) },
    );
    const text = outcome.answer.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"agent_id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "usage") == null);
}

test "an interrupt wait ends when its caller is closed, while its target still runs" {
    // The hosts waited while the target ran, so a closer that waited on the caller's stop and a
    // caller that waited on the closer's turn waited on each other.
    const gpa = std.testing.allocator;
    const rows = [_][]const u8{
        "{\"node\":1,\"parent\":0,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000001\"}",
        "{\"node\":2,\"parent\":1,\"status\":\"running\",\"session\":\"0000000000000000000000000" ++
            "0000002\"}",
    };
    const Host = struct {
        fn post(_: ?*anyopaque, _: Id) bool {
            return true;
        }
        fn none(_: ?*anyopaque, _: Id) void {}
        fn save(_: ?*anyopaque, _: []const u8) void {}
        fn journal(_: []const []const u8, _: Id, _: *std.ArrayList([]u8)) void {}
    };
    var t: Table = try .init(
        gpa,
        .{ .max_depth = 2 },
        .{
            .ctx = null,
            .post = Host.post,
            .kick = Host.none,
            .stop = Host.none,
            .save = Host.save,
        },
    );
    defer t.deinit();
    const none: []const []const u8 = &.{};
    try t.restore(&rows, none, Host.journal);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const context: Table.Context = .{ .model = "m", .effort = "medium", .random = @splat(0) };
    _ = try t.call(arena.allocator(), 2, "interrupt_agent", "{\"agent_id\":1}", context);
    try std.testing.expect(t.interrupting(2, 1));
    _ = try t.call(arena.allocator(), 1, "close_agent", "{\"agent_id\":2}", context);
    try std.testing.expectEqual(.running, t.nodes[1].status);
    try std.testing.expect(!t.interrupting(2, 1));
}
