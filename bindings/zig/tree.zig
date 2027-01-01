//! The agent tree behind the C library's `zt_*`, with the names the host uses. The library holds the
//! table and decides. `Table.nodes` and `Table.agents` are copies of what the host schedules by, which
//! each call that changes the table brings up to date.
//!
//! The host calls with its lock held, and the hooks run inside those calls. `post`, `kick` and `save`
//! must not call the table. `stop` may wait with the lock released while others call it, since the library
//! has no call open then.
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
    /// Node `id` has mail: a child needs a drive, the root a wake. False when nothing can take it.
    post: *const fn (ctx: ?*anyopaque, id: Id) bool,
    /// Node `id` was told to interrupt: stop what its session waits on, such as Bash.
    kick: *const fn (ctx: ?*anyopaque, id: Id) void,
    /// Stops node `id`'s session and returns once it stopped.
    stop: *const fn (ctx: ?*anyopaque, id: Id) void,
    /// Appends a row to the tree's log, before what it records takes effect elsewhere.
    save: *const fn (ctx: ?*anyopaque, row: []const u8) void,
};

pub const Config = struct {
    max_depth: u8,
    policy: tree.Policy = .{},
    /// The most nodes that hold a place, the root included.
    max_nodes: u32 = 256,
    /// The most unread messages a node holds.
    unread: u32 = tree.default_unread,
    relative_addressing: bool = false,
    /// The root's harness, which every node on the root's provider runs.
    harness: Harness = .claude,
    /// The labels that `spawn_agent` takes.
    labels: []const []const u8 = &.{},
};

/// The harnesses, whose values the library takes. A new one goes last.
pub const Harness = enum(u8) { claude, codex, grok, generic, gemini, plain };

pub const Usage = struct { turns: u32 = 0, input: u64 = 0, output: u64 = 0 };

/// An entry of a node's mail, whose text the library keeps.
pub const Mail = union(enum) {
    /// A command, a prompt or a message.
    command: []u8,
    /// A child whose completion the node receives.
    completion: Id,
};

/// What the host reads of a node beside its `core.tree.Node`. The texts but `result` stay as long as the
/// table. `result` and `mail` stay until the next call.
pub const Agent = struct {
    session: [32]u8 = @splat('0'),
    task: []const u8 = "",
    model: []const u8 = "",
    /// The id of the provider the node runs on, empty for the root's.
    provider: []const u8 = "",
    /// The harness on `provider`. Null on the root's provider, where the node runs the root's.
    harness: ?Harness = null,
    hand: []const u8 = "",
    label: []const u8 = "",
    /// The output or error of the last finished revision.
    result: ?[]const u8 = null,
    usage: Usage = .{},
    mail: struct { items: []const Mail = &.{} } = .{},
    foreground: bool = false,
    virgin: bool = false,
    interrupt: bool = false,
    close: bool = false,
    /// The running turn was sent its cancel.
    cancel_sent: bool = false,
    /// The texts are here.
    known: bool = false,
};

/// A tool's answer, whose text lives in the arena the call was given.
pub const Answer = struct { text: []const u8, err: bool = false };

pub const Outcome = union(enum) {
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

/// The most ids a tree hands out, as the library bounds it.
const max_ids = 100_001;

const Handle = opaque {};
const Result = opaque {
    const free = zt_result_free;

    fn text(r: *const Result) []const u8 {
        return zt_result_ptr(r)[0..zt_result_len(r)];
    }
};

extern fn zt_open(max_depth: u32, max_nodes: u32, policy: [*]const u8, policy_len: u32, flags: u32, labels: [*]const u8, labels_len: u32) ?*Handle;
extern fn zt_close(t: *Handle) void;
extern fn zt_result_ptr(r: *const Result) [*]const u8;
extern fn zt_result_len(r: *const Result) u32;
extern fn zt_result_kind(r: *const Result) u32;
extern fn zt_result_error(r: *const Result) u32;
extern fn zt_result_value(r: *const Result) u32;
extern fn zt_result_free(r: *Result) void;
extern fn zt_call(t: *Handle, caller: u32, name: [*]const u8, name_len: u32, input: [*]const u8, input_len: u32, model: [*]const u8, model_len: u32, effort: [*]const u8, effort_len: u32, random: *const [16]u8, hand: [*]const u8, hand_len: u32, place: [*]const u8, place_len: u32) ?*Result;
extern fn zt_create_child(t: *Handle, parent: u32, input: [*]const u8, input_len: u32, model: [*]const u8, model_len: u32, effort: [*]const u8, effort_len: u32, random: *const [16]u8, hand: [*]const u8, hand_len: u32) i32;
extern fn zt_retain(t: *Handle, node: u32) u32;
extern fn zt_report(t: *Handle, caller: u32, node: u32) ?*Result;
extern fn zt_serve(t: *Handle, node: u32, idle: u32) ?*Result;
extern fn zt_run(t: *Handle, node: u32, event: [*]const u8, len: u32) void;
extern fn zt_fail(t: *Handle, node: u32, text: [*]const u8, len: u32) void;
extern fn zt_settings(t: *Handle, node: u32, root: [*]const u8, len: u32) ?*Result;
extern fn zt_retask(t: *Handle, node: u32) u32;
extern fn zt_resumed(t: *Handle, node: u32) void;
extern fn zt_close_node(t: *Handle, node: u32) u32;
extern fn zt_message(t: *Handle, node: u32, prompt: [*]const u8, len: u32, steer: u32) u32;
extern fn zt_submit(t: *Handle, node: u32, prompt: [*]const u8, prompt_len: u32, steer: u32, request: [*]const u8, request_len: u32, completion: [*]const u8, completion_len: u32) u32;
extern fn zt_withdraw(t: *Handle, node: u32, request: [*]const u8, len: u32) u32;

// The library exports these to a native host alone.
extern fn zt_set_host(t: *Handle, host: ?*anyopaque) void;
extern fn zt_get_host(t: *Handle) ?*anyopaque;
extern fn zt_view(t: *Handle) ?*Result;
extern fn zt_record(t: *Handle, node: u32) ?*Result;
extern fn zt_restore_rows(t: *Handle, rows: [*]const u8, len: usize) u32;
extern fn zt_wanted(t: *Handle) ?*Result;
extern fn zt_restore_mail(t: *Handle, journals: [*]const u8, len: usize) u32;
extern fn zt_tell(t: *Handle, node: u32, command: [*]const u8, len: usize) void;
extern fn zt_lose(t: *Handle, node: u32) void;
extern fn zt_limit_unread(t: *Handle, unread: u32) void;

/// The table whose call runs the callback. A table can move between calls, and each call names it.
fn tableOf(t: *Handle) *Table {
    return @ptrCast(@alignCast(zt_get_host(t).?));
}

export fn zt_host_post(handle: *Handle, id: u32) u32 {
    const t = tableOf(handle);
    t.show(id);
    return @intFromBool(t.hooks.post(t.hooks.ctx, id));
}

export fn zt_host_kick(handle: *Handle, id: u32) void {
    const t = tableOf(handle);
    t.hooks.kick(t.hooks.ctx, id);
}

export fn zt_host_stop(handle: *Handle, id: u32) void {
    const t = tableOf(handle);
    t.look() catch oom();
    t.hooks.stop(t.hooks.ctx, id);
    // The host's other calls may have named the table at another address.
    zt_set_host(handle, t);
}

export fn zt_host_save(handle: *Handle, row: [*]const u8, len: u32) void {
    const t = tableOf(handle);
    // A row names its node first.
    const head = "{\"node\":";
    const bytes = row[0..len];
    assert(std.mem.startsWith(u8, bytes, head));
    const end = std.mem.indexOfScalarPos(u8, bytes, head.len, ',').?;
    t.show(std.fmt.parseInt(Id, bytes[head.len..end], 10) catch unreachable);
    t.hooks.save(t.hooks.ctx, bytes);
}

/// The library cannot undo half a call, so a copy that finds no memory ends the process.
fn oom() noreturn {
    @panic("out of memory");
}

pub const Table = struct {
    gpa: std.mem.Allocator,
    hooks: Hooks,
    handle: *Handle,
    nodes: []tree.Node,
    agents: []Agent,
    state: struct { count: u32 = 1 } = .{},
    harness: Harness,
    /// The mail of the last look.
    mail: std.ArrayList(Mail) = .empty,

    pub fn init(gpa: std.mem.Allocator, config: Config, hooks: Hooks) Error!Table {
        const nodes = try gpa.alloc(tree.Node, config.max_nodes);
        errdefer gpa.free(nodes);
        const agents = try gpa.alloc(Agent, config.max_nodes);
        errdefer gpa.free(agents);
        @memset(nodes, .{});
        @memset(agents, .{});
        const p = config.policy;
        var policy: [8]u8 = undefined;
        for ([_]tree.Rule{ p.delegate, p.interrupt, p.close, p.budget }, 0..) |rule, i| {
            policy[2 * i] = rule.max_up;
            policy[2 * i + 1] = rule.max_down;
        }
        const labels = try std.json.Stringify.valueAlloc(gpa, config.labels, .{});
        defer gpa.free(labels);
        const flags = @as(u32, @backingInt(config.harness)) << 1 | @intFromBool(config.relative_addressing);
        const handle = zt_open(config.max_depth, config.max_nodes, &policy, policy.len, flags, labels.ptr, size(labels)) orelse
            return error.OutOfMemory;
        errdefer zt_close(handle);
        if (config.unread != tree.default_unread) zt_limit_unread(handle, config.unread);
        var t: Table = .{ .gpa = gpa, .hooks = hooks, .handle = handle, .nodes = nodes, .agents = agents, .harness = config.harness };
        try t.look();
        return t;
    }

    pub fn deinit(t: *Table) void {
        zt_close(t.handle);
        for (t.agents[0..t.state.count]) |a| {
            for ([_][]const u8{ a.task, a.model, a.provider, a.hand, a.label }) |text| t.gpa.free(text);
            if (a.result) |text| t.gpa.free(text);
        }
        t.mail.deinit(t.gpa);
        t.gpa.free(t.agents);
        t.gpa.free(t.nodes);
    }

    /// Makes room for node `id` in the host's directory and here.
    fn reserve(t: *Table, id: Id) Error!void {
        if (id < t.nodes.len or id >= max_ids) return;
        const len: u32 = @intCast(@min(max_ids, @max(id + 1, t.nodes.len * 2)));
        const nodes = try t.gpa.alloc(tree.Node, len);
        errdefer t.gpa.free(nodes);
        const agents = try t.gpa.alloc(Agent, len);
        errdefer t.gpa.free(agents);
        if (t.hooks.reserve) |grow| try grow(t.hooks.ctx, len);
        @memcpy(nodes[0..t.nodes.len], t.nodes);
        @memcpy(agents[0..t.agents.len], t.agents);
        @memset(nodes[t.nodes.len..], .{});
        @memset(agents[t.agents.len..], .{});
        t.gpa.free(t.nodes);
        t.gpa.free(t.agents);
        t.nodes = nodes;
        t.agents = agents;
    }

    /// The handle for a call, whose callbacks find this table.
    fn enter(t: *Table) *Handle {
        zt_set_host(t.handle, t);
        return t.handle;
    }

    /// The handle for a call that may start a child with the session id of `random`, which the hooks read.
    fn enterSpawn(t: *Table, random: *const [16]u8) Error!*Handle {
        const id = t.state.count;
        try t.reserve(id);
        if (id < t.agents.len) t.agents[id].session = std.fmt.bytesToHex(random.*, .lower);
        return t.enter();
    }

    /// Counts a node that the running call started. Its copy follows when the call ends.
    fn show(t: *Table, id: Id) void {
        assert(id <= t.state.count);
        if (id == t.state.count) t.state.count = id + 1;
    }

    /// Brings the copies up to date.
    fn look(t: *Table) Error!void {
        const r = zt_view(t.handle) orelse return error.OutOfMemory;
        defer r.free();
        var from: Reader = .{ .bytes = r.text() };
        const count = from.int(u32);
        try t.reserve(count - 1);
        // Each slice into `mail` is set once the list has its size.
        t.mail.clearRetainingCapacity();
        for (t.nodes[0..count], t.agents[0..count], 0..) |*n, *a, i| {
            const revision = n.revision;
            n.depth = from.int(u8);
            n.status = @fromBackingInt(from.int(u8));
            const flags = from.int(u8);
            n.parked = flags & 1 != 0;
            a.foreground = flags & 2 != 0;
            a.virgin = flags & 4 != 0;
            a.interrupt = flags & 8 != 0;
            a.close = flags & 16 != 0;
            a.cancel_sent = flags & 32 != 0;
            n.parent = from.int(u32);
            n.unread = from.int(u32);
            n.live = from.int(u32);
            n.revision = from.int(u32);
            n.routed = from.int(u32);
            a.usage.turns = from.int(u32);
            n.grant = from.int(u64);
            n.spent = from.int(u64);
            n.held = from.int(u64);
            a.usage.input = from.int(u64);
            a.usage.output = from.int(u64);
            const len = from.int(u32);
            const start = t.mail.items.len;
            for (0..len) |_| {
                const child = from.int(u32);
                try t.mail.append(t.gpa, if (child == tree.none) .{ .command = &.{} } else .{ .completion = child });
            }
            a.mail.items = t.mail.items[start..];
            if (i != 0 and (!a.known or n.revision != revision)) try t.read(@intCast(i));
        }
        assert(from.bytes.len == 0);
        var end: [*]const Mail = t.mail.items.ptr;
        for (t.agents[0..count]) |*a| {
            a.mail.items = end[0..a.mail.items.len];
            end += a.mail.items.len;
        }
        t.state.count = count;
    }

    /// Reads what node `id` keeps from its start, once, and its last result.
    fn read(t: *Table, id: Id) Error!void {
        const r = zt_record(t.handle, id) orelse return error.OutOfMemory;
        defer r.free();
        var from: Reader = .{ .bytes = r.text() };
        const a = &t.agents[id];
        const new = !a.known;
        a.known = true;
        @memcpy(&a.session, from.text());
        inline for (.{ "task", "model", "provider", "hand", "label" }) |name| {
            const text = from.text();
            if (new and text.len != 0) @field(a, name) = try t.gpa.dupe(u8, text);
        }
        const harness = from.int(u8);
        a.harness = if (harness == 0) null else @fromBackingInt(harness - 1);
        const result = from.text();
        assert(from.bytes.len == 0);
        if (a.result) |old| t.gpa.free(old);
        a.result = null;
        if (result.len != 0) a.result = try t.gpa.dupe(u8, result);
    }

    /// Ends a call that changed the table.
    fn leave(t: *Table) void {
        t.look() catch oom();
    }

    /// Appends the host's command to node `id`'s mail and wakes the host for it.
    pub fn post(t: *Table, id: Id, mail: Mail) Error!bool {
        defer t.leave();
        zt_tell(t.enter(), id, mail.command.ptr, mail.command.len);
        t.gpa.free(mail.command);
        return true;
    }

    /// Sends the host's `prompt` to child `id`, a conversation with that child alone.
    pub fn hostMessage(t: *Table, id: Id, prompt: []const u8, steer: bool) Error!?tree.Refusal {
        defer t.leave();
        return refusal(zt_message(t.enter(), id, prompt.ptr, size(prompt), @intFromBool(steer)));
    }

    /// `hostMessage` under the request id `request`, whose result goes to `completion`.
    pub fn submit(t: *Table, id: Id, prompt: []const u8, steer: bool, request: []const u8, completion: ?Completion) Error!?tree.Refusal {
        var out: std.Io.Writer.Allocating = .init(t.gpa);
        defer out.deinit();
        if (completion) |c| c.write(&out.writer) catch return error.OutOfMemory;
        const targets = out.written();
        defer t.leave();
        return refusal(zt_submit(t.enter(), id, prompt.ptr, size(prompt), @intFromBool(steer), request.ptr, size(request), targets.ptr, size(targets)));
    }

    /// Removes a named prompt that no engine has yet.
    pub fn withdraw(t: *Table, id: Id, key: []const u8) bool {
        defer t.leave();
        return zt_withdraw(t.enter(), id, key.ptr, size(key)) != 0;
    }

    /// Rebuilds the table from the log's rows before any child runs, then routes each completion a
    /// parent's journal does not hold (E3). `journal` returns a node's journal entries, the root's
    /// included, into `entries`.
    pub fn restore(
        t: *Table,
        rows: []const []const u8,
        ctx: anytype,
        comptime journal: fn (@TypeOf(ctx), Id, *std.ArrayList([]u8)) void,
    ) error{ OutOfMemory, Corrupt }!void {
        const gpa = t.gpa;
        var records: std.ArrayList(u8) = .empty;
        defer records.deinit(gpa);
        for (rows) |row| {
            try records.ensureUnusedCapacity(gpa, 4 + row.len);
            records.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, size(row))));
            records.appendSliceAssumeCapacity(row);
        }
        if (zt_restore_rows(t.enter(), records.items.ptr, records.items.len) != 0) return error.Corrupt;
        try t.look();

        const wanted = zt_wanted(t.handle) orelse return error.OutOfMemory;
        defer wanted.free();
        var ids: Reader = .{ .bytes = wanted.text() };
        records.clearRetainingCapacity();
        while (ids.bytes.len != 0) {
            const id = ids.int(u32);
            var entries: std.ArrayList([]u8) = .empty;
            defer {
                for (entries.items) |entry| gpa.free(entry);
                entries.deinit(gpa);
            }
            journal(ctx, id, &entries);
            for (entries.items) |entry| {
                try records.ensureUnusedCapacity(gpa, 8 + entry.len);
                records.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, size(entry) + 4)));
                records.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, id)));
                records.appendSliceAssumeCapacity(entry);
            }
        }
        if (zt_restore_mail(t.enter(), records.items.ptr, records.items.len) != 0) return error.Corrupt;
        try t.look();
    }

    /// Closes `node`'s subtree for the host, leaves first (E5), and waits until each session stopped.
    pub fn closeSubtree(t: *Table, caller: Id, node: Id, stopped: ?*std.ArrayList(Id)) Error!?tree.Refusal {
        // A model closes through `call`, whose answer lists the nodes.
        assert(caller == tree.host);
        assert(stopped == null);
        defer t.leave();
        return refusal(zt_close_node(t.enter(), node));
    }

    /// A child's settings commands, written to `w`, each followed by a NUL byte.
    pub fn writeSettings(t: *Table, w: *std.Io.Writer, id: Id, root_settings: []const u8) std.Io.Writer.Error!void {
        const r = zt_settings(t.handle, id, root_settings.ptr, size(root_settings)) orelse return error.WriteFailed;
        defer r.free();
        return w.writeAll(r.text());
    }

    /// The node's session failed with `text`: its turn finishes as failed and it closes.
    pub fn fail(t: *Table, id: Id, text: []const u8) void {
        defer t.leave();
        zt_fail(t.enter(), id, text.ptr, size(text));
    }

    /// A restored child's journal is empty, so its task goes first in its mail again.
    pub fn retask(t: *Table, id: Id) Error!void {
        defer t.leave();
        _ = zt_retask(t.enter(), id);
    }

    /// A restored child that runs and has no mail ended its turn before the crash, so it finishes on
    /// what the log saved.
    pub fn finish(t: *Table, id: Id) void {
        assert(t.nodes[id].status == .running and t.agents[id].mail.items.len == 0);
        defer t.leave();
        zt_resumed(t.enter(), id);
    }

    /// No drive can run restored child `id`, so it is closed.
    pub fn lose(t: *Table, id: Id) void {
        defer t.leave();
        zt_lose(t.enter(), id);
    }

    /// Reads a run event of child `id`'s engine, or its final assistant text.
    pub fn onRun(t: *Table, id: Id, event: []const u8) void {
        assert(id != 0);
        defer t.leave();
        zt_run(t.enter(), id, event.ptr, size(event));
    }

    /// Reads a run event of the root's engine.
    pub fn onTurn(t: *Table, id: Id, event: []const u8) void {
        assert(id == 0);
        defer t.leave();
        zt_run(t.enter(), id, event.ptr, size(event));
    }

    /// Takes node `id`'s mail as commands for its engine, which is `idle` when it runs no turn.
    pub fn serve(t: *Table, id: Id, idle: bool) Error!Serve {
        defer t.leave();
        const r = zt_serve(t.enter(), id, @intFromBool(idle)) orelse return error.OutOfMemory;
        defer r.free();
        var out: Serve = .{ .cancel = zt_result_kind(r) == 1 };
        errdefer out.deinit(t.gpa);
        var commands = std.mem.tokenizeScalar(u8, r.text(), 0);
        while (commands.next()) |command| {
            try out.commands.ensureUnusedCapacity(t.gpa, 1);
            out.commands.appendAssumeCapacity(try t.gpa.dupe(u8, command));
        }
        return out;
    }

    /// The caller's defaults for a spawned child, and the 16 random bytes of its session id.
    pub const Context = struct {
        model: []const u8,
        /// Empty when the caller runs on the API's default, which its child then does too.
        effort: []const u8,
        random: [16]u8,
        hand: []const u8 = "",
        /// What `createChild` reads.
        options: ChildOptions = .{},
        /// Where a `spawn_agent` call puts its child.
        place: Place = .parent,
    };

    pub const Target = union(enum) {
        host,
        parent,
        node: Id,

        pub fn jsonStringify(target: Target, w: *std.json.Stringify) !void {
            switch (target) {
                .host, .parent => try w.write(@tagName(target)),
                .node => |id| try w.write(id),
            }
        }
    };

    pub const Completion = union(enum) {
        host,
        parent,
        node: Id,
        many: []const Target,

        fn write(completion: Completion, w: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (completion) {
                .host => try std.json.Stringify.value(Target.host, .{}, w),
                .parent => try std.json.Stringify.value(Target.parent, .{}, w),
                .node => |id| try std.json.Stringify.value(Target{ .node = id }, .{}, w),
                .many => |targets| try std.json.Stringify.value(targets, .{}, w),
            }
        }
    };

    pub const ChildOptions = struct {
        mode: enum { foreground, background } = .background,
        completion: ?Completion = null,
        model: ?[]const u8 = null,
        /// Null keeps the parent's provider. Another one needs `model`.
        provider: ?Placement = null,
        hand: ?[]const u8 = null,
    };

    /// A provider by its id, empty for the root's, and the harness that runs the child's model there.
    pub const Placement = struct { id: []const u8, harness: Harness };

    /// Where the host puts the child of a `spawn_agent` call, whose models only the host knows.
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
        /// The call names no provider, and its model belongs to this one, not to the parent's.
        elsewhere: []const u8,
    };

    /// The provider and the model that a `spawn_agent` call names, for the host to place.
    pub const Named = struct { provider: ?[]const u8 = null, model: ?[]const u8 = null };

    /// Reads what the call's input names. Input that is no JSON names nothing, and `call` refuses it.
    pub fn named(arena: std.mem.Allocator, input_bytes: []const u8) error{OutOfMemory}!Named {
        const input = std.json.parseFromSliceLeaky(Value, arena, input_bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
            // A provider that went unread would put the child on the caller's.
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
        if (input != .object) return .{};
        return .{ .provider = string(input.object, "provider"), .model = string(input.object, "model") };
    }

    /// The harness node `id` runs.
    pub fn harnessOf(t: *const Table, id: Id) Harness {
        assert(id < t.state.count);
        return t.agents[id].harness orelse t.harness;
    }

    /// Sets that the host keeps the child for more prompts, as if it had created it.
    pub fn retain(t: *Table, id: Id) error{ UnknownChild, ChildRefused, OutOfMemory }!void {
        defer t.leave();
        return switch (zt_retain(t.enter(), id)) {
            0 => {},
            1 => error.UnknownChild,
            2 => error.ChildRefused,
            else => unreachable,
        };
    }

    /// Answers a call of agent tool `name` by node `caller`, with `input` the JSON the model sent.
    pub fn call(t: *Table, arena: std.mem.Allocator, caller: Id, name: []const u8, input: []const u8, context: Context) Error!Outcome {
        const place: []const u8 = switch (context.place) {
            .parent => "",
            .unknown, .no_model, .unserved => try std.json.Stringify.valueAlloc(arena, .{ .kind = @tagName(context.place) }, .{}),
            .other => |p| try std.json.Stringify.valueAlloc(arena, .{ .kind = "other", .provider = p.id, .harness = @tagName(p.harness) }, .{}),
            .elsewhere => |id| try std.json.Stringify.valueAlloc(arena, .{ .kind = "elsewhere", .provider = id }, .{}),
        };
        const handle = if (std.mem.eql(u8, name, "spawn_agent")) try t.enterSpawn(&context.random) else t.enter();
        defer t.leave();
        const r = zt_call(
            handle,
            caller,
            name.ptr,
            size(name),
            input.ptr,
            size(input),
            context.model.ptr,
            size(context.model),
            context.effort.ptr,
            size(context.effort),
            &context.random,
            context.hand.ptr,
            size(context.hand),
            place.ptr,
            size(place),
        ) orelse return error.OutOfMemory;
        defer r.free();
        if (zt_result_kind(r) == 1) return .{ .interrupt = zt_result_value(r) };
        return .{ .answer = .{ .text = try arena.dupe(u8, r.text()), .err = zt_result_error(r) != 0 } };
    }

    pub const Creation = union(enum) { created: Id, refused: tree.Refusal };

    /// Starts a child of `parent` for the host, or returns the one that `key` names.
    pub fn createChild(
        t: *Table,
        parent: Id,
        key: []const u8,
        prompt: []const u8,
        context: Context,
    ) error{ OutOfMemory, Conflict, InvalidCommand, UnknownChild }!Creation {
        for ([_][]const u8{ key, prompt, context.options.model orelse "", context.options.hand orelse "" }) |text|
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidCommand;
        var out: std.Io.Writer.Allocating = .init(t.gpa);
        defer out.deinit();
        writeChild(&out.writer, key, prompt, context.options) catch return error.OutOfMemory;
        const input = out.written();
        const handle = try t.enterSpawn(&context.random);
        defer t.leave();
        const code = zt_create_child(
            handle,
            parent,
            input.ptr,
            size(input),
            context.model.ptr,
            size(context.model),
            context.effort.ptr,
            size(context.effort),
            &context.random,
            context.hand.ptr,
            size(context.hand),
        );
        return switch (code) {
            -1 => error.Conflict,
            -2 => error.InvalidCommand,
            -3 => error.UnknownChild,
            else => if (code >= 0)
                .{ .created = @intCast(code) }
            else
                .{ .refused = @fromBackingInt(@intCast(-4 - code)) },
        };
    }

    fn writeChild(w: *std.Io.Writer, key: []const u8, prompt: []const u8, options: ChildOptions) std.Io.Writer.Error!void {
        try w.print("{{\"request_id\":{f},\"prompt\":{f},\"mode\":\"{t}\"", .{ std.json.fmt(key, .{}), std.json.fmt(prompt, .{}), options.mode });
        if (options.model) |model| try w.print(",\"model\":{f}", .{std.json.fmt(model, .{})});
        if (options.hand) |hand| try w.print(",\"hand\":{f}", .{std.json.fmt(hand, .{})});
        if (options.provider) |p| try w.print(",\"provider\":{f},\"harness\":\"{t}\"", .{ std.json.fmt(p.id, .{}), p.harness });
        if (options.completion) |completion| {
            try w.writeAll(",\"completion\":");
            try completion.write(w);
        }
        try w.writeByte('}');
    }

    /// Whether the `interrupt_agent` of `caller` on `id` still waits. A closing caller stops waiting, so
    /// a close never waits on a caller that waits on the closer.
    pub fn interrupting(t: *const Table, caller: Id, id: Id) bool {
        return t.nodes[id].status == .running and !t.agents[caller].close;
    }

    /// The answer to an `interrupt_agent` once it took effect, in `arena`.
    pub fn report(t: *Table, arena: std.mem.Allocator, caller: Id, id: Id) Error![]const u8 {
        const r = zt_report(t.handle, caller, id) orelse return error.OutOfMemory;
        defer r.free();
        return arena.dupe(u8, r.text());
    }
};

const Reader = struct {
    bytes: []const u8,

    fn int(r: *Reader, comptime T: type) T {
        defer r.bytes = r.bytes[@sizeOf(T)..];
        return std.mem.readInt(T, r.bytes[0..@sizeOf(T)], .little);
    }

    fn text(r: *Reader) []const u8 {
        const len = r.int(u32);
        defer r.bytes = r.bytes[len..];
        return r.bytes[0..len];
    }
};

/// A length as the library takes it. A text of 4 GiB or more is a bug of the host.
fn size(text: []const u8) u32 {
    return @intCast(text.len);
}

fn refusal(code: u32) ?tree.Refusal {
    return if (code == 0) null else @fromBackingInt(@intCast(code - 1));
}

fn string(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}
