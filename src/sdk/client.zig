//! Clients: the providers, plugins, and defaults that many sessions share. After the TypeScript
//! package's `Client` (`bindings/ts/src/Client.ts`). A session opens its own engine, network
//! client, and workspace, and borrows the client, which must outlive it. A client with a `store`
//! journals every session there, as a TypeScript client does. TypeScript clients default to a
//! store in memory and also keep each session's events in it, and track their open sessions.
//! Here a client without a store keeps no journal, and the caller owns each session and deinits
//! it.
//!
//! Each session has the client's `plugins`, then each of its `defaults` that they do not replace,
//! by default `plugins.defaults`, the TypeScript package's `zeptos` entrypoint.
const std = @import("std");
const host = @import("host");
const Channel = @import("channel.zig").Channel;
const plugin = @import("plugin.zig");
const plugins = @import("plugins.zig");
const Provider = @import("provider.zig").Provider;
const Session = @import("session.zig").Session;
const Shared = @import("shared.zig").Shared;
const Store = @import("store.zig").Store;
const inboxes = @import("inbox.zig");
const hooks = @import("hooks.zig");
const offload = @import("core").offload;

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    /// Each tool the sessions offer, in plugin order, then the defaults that joined.
    routes: std.ArrayList(Route) = .empty,
    /// The index in `routes` of each tool, by the name the model calls it by.
    tools: std.StringHashMapUnmanaged(u32) = .empty,
    /// The plugin that gives the workspace: the one without a hand id, or the first named hand.
    workspace: ?*const plugin.Plugin = null,
    /// Named hands borrow their ids and targets from the plugins.
    hands: std.StringHashMapUnmanaged(plugin.Workspace) = .empty,
    /// `run_on_hand`, once a hand has a description.
    offload: ?*Offload = null,
    /// How the sessions stream their deltas, from the one plugin that streams.
    stream: ?plugin.Stream = null,
    /// Whether a plugin turns on Code Mode: `requested` from a client plugin, which requires it,
    /// or `default` from a default, which runs it wherever the harness can.
    code_mode: ?CodeMode = null,
    /// The sessions' sandbox, from the one plugin that configures it.
    sandbox: ?plugin.Sandbox = null,
    /// Whether the sessions fold their events into a trajectory, from `plugins.trajectory`.
    trajectory: bool = false,
    /// One limiter per provider, at its index, which the sessions on that provider share.
    limiters: []host.net.Limiter = &.{},
    /// What `on` added. A fork borrows its client's.
    listeners: *hooks.Listeners,
    forked: bool = false,

    pub const Options = struct {
        /// The model vendors the sessions send requests to. A session picks the first unless it
        /// names one.
        providers: []const Provider,
        /// The features every session has, in order.
        plugins: []const plugin.Plugin = &.{},
        /// The features every session has after `plugins`, unless one of `plugins` replaces them:
        /// a plugin replaces a default with its `id`, a workspace, a stream, Code Mode, a
        /// sandbox, or one of its tool names, so `plugins.hand` replaces the default workspace.
        /// `&.{}` gives none.
        defaults: []const plugin.Plugin = &plugins.defaults,
        /// `bypass` runs every tool call without asking, as `zeptos exec` does. `ask` calls
        /// `permit` before each call of a tool whose effect is not `none`.
        permission_mode: PermissionMode = .bypass,
        /// Answers a permit in `ask` mode. Without one, every call is denied.
        permit: ?Permit = null,
        /// Whether the engine runs every tool call of a reply beside the others. Without it, only
        /// consecutive calls of tools whose effect is `none` do.
        parallel_tools: bool = false,
        /// Whether a model call goes out while its journal record is still being saved. It saves one
        /// append of latency on a distant store. A crash in between sends that call again, and
        /// the provider bills both. A tool call always waits for its record.
        eager_calls: bool = false,
        /// Context compaction, unless a session sets its own.
        compaction: ?Session.Compaction = null,
        /// How long a model call may wait to connect, for the response head, between two reads
        /// of the body, and for one whole attempt. TypeScript's `deadlines` has no connect
        /// deadline, since `fetch` exposes no connect step. It also has `toolMs` and `permitMs`,
        /// which this SDK cannot apply: its tools and permits are Zig calls that run to their end
        /// on the session's thread, and Zig cannot stop one from outside. `Mcp.Options.tool_ms`
        /// bounds the calls of MCP tools.
        deadlines: host.net.Deadlines = .{},
        /// The bounds of each session's engine.
        limits: Limits = .{},
        /// The seed of each session's retry jitter. Null draws one from entropy for each session,
        /// so sessions that fail together retry apart (`specs/003-retry` R3).
        retry_seed: ?u32 = null,
        /// The environment Bash commands start from, sanitized, and where the
        /// harness reads `SHELL`. Pass `std.process.Init.environ_map`. Null inherits this
        /// process's environment and reports `bash`.
        environ_map: ?*const std.process.Environ.Map = null,
        /// Where sessions keep their journals, in the scope `journal/<id>`. A session opened with
        /// the id of one in the store resumes it. Null keeps no journal.
        store: ?Store = null,
        /// The store that sessions share with other devices, usually `Remote.store`. `share` opens
        /// a session on it, which keeps its copy in `store`. Both need `append_fenced`.
        remote: ?Store = null,
        /// Carries live deltas between the devices of shared sessions, usually `Remote.channel`.
        /// Null shows a turn that another process runs only as its log grows.
        channel: ?Channel = null,
    };

    /// The tool that runs a command on a described hand, which the session itself serves.
    const Offload = struct {
        arena: std.heap.ArenaAllocator,
        plugin: plugin.Plugin,
        tool: plugin.Tool,
    };

    pub const PermissionMode = enum { bypass, ask };

    /// Who turned on Code Mode: a client plugin (`requested`) or a default (`default`).
    pub const CodeMode = enum { default, requested };

    /// A tool and the plugin that declares it. `name` is the tool's own name, or for a
    /// namespaced plugin `<id>__<name>`, owned by the client.
    pub const Route = struct {
        name: []const u8,
        plugin: *const plugin.Plugin,
        tool: *const plugin.Tool,

        /// The function that runs the tool: its own, else its plugin's.
        pub fn run(self: Route) plugin.Run {
            return self.tool.run orelse self.plugin.run.?;
        }
    };

    /// The bounds of each session's engine, TypeScript's `limits`.
    pub const Limits = struct {
        /// The most model calls in one turn, from 1. The call past it fails the turn with
        /// `run_failed` whose `code` is `model_calls`.
        model_calls: u32 = 500,
    };

    pub const Permit = struct {
        ctx: ?*anyopaque = null,
        /// Returns null to allow the call, or the reason it is denied, which the model reads.
        /// The call's slices and the returned reason live until the answer is sent. An agent's
        /// call has its `session_id` and an empty `request_id`. Each agent asks on a thread of
        /// its own, so with agents it must be safe to call from several threads at once.
        call: *const fn (ctx: ?*anyopaque, call: plugin.ToolCall) ?[]const u8,
    };

    pub const InitError = error{
        OutOfMemory,
        /// Two plugins, or two defaults, share an `id`.
        PluginConflict,
        /// Two tools share a name.
        ToolConflict,
        /// Two plugins give a workspace, and neither are both named hands, nor is one an unnamed
        /// hand and every other a named hand with a description.
        WorkspaceConflict,
        /// A hand id is blank, contains NUL or is not UTF-8.
        InvalidHand,
        /// Two plugins stream.
        StreamConflict,
        /// Two plugins configure Code Mode.
        CodeModeConflict,
        /// Two plugins configure the sandbox.
        SandboxConflict,
        /// A tool has no `run` of its own and its plugin has none.
        MissingRun,
        /// `limits.model_calls` is 0.
        InvalidLimits,
    };

    /// Checks the plugins once for every session. `options` and every slice it holds are
    /// borrowed and must outlive the client.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) InitError!Client {
        const listeners = try gpa.create(hooks.Listeners);
        listeners.* = .{ .gpa = gpa, .io = io };
        var client: Client = .{ .gpa = gpa, .io = io, .options = options, .listeners = listeners };
        errdefer client.deinit();
        if (options.limits.model_calls == 0) return error.InvalidLimits;
        client.limiters = try gpa.alloc(host.net.Limiter, options.providers.len);
        @memset(client.limiters, .{});
        for (options.plugins, 0..) |*p, i| {
            for (options.plugins[0..i]) |earlier| if (sameId(earlier, p.*))
                return error.PluginConflict;
            if (p.workspace != null) try client.addWorkspace(p);
            if (p.stream) |s| {
                if (client.stream != null) return error.StreamConflict;
                client.stream = s;
            }
            if (p.code_mode) {
                if (client.code_mode != null) return error.CodeModeConflict;
                client.code_mode = .requested;
            }
            if (p.sandbox) |s| {
                if (client.sandbox != null) return error.SandboxConflict;
                client.sandbox = s;
            }
            if (p.trajectory) client.trajectory = true;
            for (p.tools) |*tool| try client.addTool(p, tool);
            if (p.tool) |*tool| try client.addTool(p, tool);
        }
        const replaces_workspace = client.workspace != null;
        defaults: for (options.defaults, 0..) |*d, i| {
            for (options.defaults[0..i]) |earlier| if (sameId(earlier, d.*))
                return error.PluginConflict;
            for (d.tools) |tool| if (tool.run == null and d.run == null) return error.MissingRun;
            if (d.tool) |tool| if (client.tools.contains(tool.name)) continue :defaults;
            // A default yields to a plugin with its id or with a slot it fills.
            for (options.plugins) |p| if (sameId(p, d.*)) continue :defaults;
            if (d.workspace != null and replaces_workspace) continue;
            if (d.stream != null and client.stream != null) continue;
            if (d.code_mode and client.code_mode != null) continue;
            if (d.sandbox != null and client.sandbox != null) continue;
            for (d.tools) |tool| if (!d.namespaced and
                client.tools.contains(tool.name)) continue :defaults;

            if (d.workspace != null) try client.addWorkspace(d);
            if (d.stream) |s| client.stream = s;
            if (d.code_mode) client.code_mode = .default;
            if (d.sandbox) |s| client.sandbox = s;
            if (d.trajectory) client.trajectory = true;
            for (d.tools) |*tool| try client.addTool(d, tool);
            if (d.tool) |*tool| try client.addTool(d, tool);
        }
        if (!client.picks()) {
            // Only `run_on_hand` reaches a hand beside the sessions' own, and only by a description.
            var hands = client.hands.valueIterator();
            while (hands.next()) |w| if (w.hand.?.description == null) return error.WorkspaceConflict;
        }
        try client.describeHands();
        // Every tool routes to a function that runs it, and the workspace to a plugin with one.
        if (client.workspace) |w| std.debug.assert(w.workspace != null);
        std.debug.assert(client.tools.count() == client.routes.items.len);
        return client;
    }

    /// Whether each turn runs on a hand that it names. A hand without an id is every turn's own, and
    /// the named ones beside it only take `run_on_hand` calls.
    pub fn picks(self: *const Client) bool {
        const p = self.workspace orelse return false;
        const h = p.workspace.?.hand orelse return false;
        return h.id != null;
    }

    /// Offers `run_on_hand` once two hands exist and one has a description.
    fn describeHands(self: *Client) InitError!void {
        if (self.hands.count() < @as(u32, if (self.picks()) 2 else 1)) return;
        var hands = self.hands.valueIterator();
        while (hands.next()) |w| {
            if (w.hand.?.description != null) break;
        } else return;
        const o = try self.gpa.create(Offload);
        o.arena = .init(self.gpa);
        self.offload = o;
        const arena = o.arena.allocator();
        var described: std.ArrayList(offload.Described) = .empty;
        for ([_][]const plugin.Plugin{ self.options.plugins, self.options.defaults }) |list| {
            for (list) |p| if (p.workspace) |w| if (w.hand) |h| if (h.description) |text| {
                const id = h.id orelse continue;
                try described.append(arena, .{ .id = id, .description = text });
            };
        }
        const definition = try offload.definition(arena, described.items);
        o.plugin = .{ .id = offload.tool_name };
        o.tool = .{
            .name = offload.tool_name,
            .description = definition.description,
            .input_schema = definition.input_schema,
            .run = .{ .call = unserved },
        };
        try self.addTool(&o.plugin, &o.tool);
        std.debug.assert(self.offloads(offload.tool_name));
    }

    /// `Session.perform` serves the tool before a route runs.
    fn unserved(_: ?*anyopaque, _: plugin.ToolCall) anyerror!plugin.Result { // tidy: vtable
        return error.Unserved;
    }

    /// Whether `name` is the client's own `run_on_hand`.
    pub fn offloads(self: *const Client, name: []const u8) bool {
        const o = self.offload orelse return false;
        const r = self.route(name) orelse return false;
        return r.plugin == &o.plugin;
    }

    /// Whether the agents of a session can call the tool of `r`.
    pub fn sharesTool(self: *const Client, r: Route) bool {
        return r.tool.agents or self.offloads(r.name);
    }

    /// Routes `tool` of `p`, by its own name or, for a namespaced plugin, `<id>__<name>`.
    fn addTool(self: *Client, p: *const plugin.Plugin, tool: *const plugin.Tool) InitError!void {
        if (tool.run == null and p.run == null) return error.MissingRun;
        const name = if (!p.namespaced) tool.name else try std.mem.concat(
            self.gpa,
            u8,
            &.{ p.id, "__", tool.name },
        );
        errdefer if (p.namespaced) self.gpa.free(name);
        try self.routes.ensureUnusedCapacity(self.gpa, 1);
        const entry = try self.tools.getOrPut(self.gpa, name);
        if (entry.found_existing) return error.ToolConflict;
        entry.value_ptr.* = @intCast(self.routes.items.len);
        self.routes.appendAssumeCapacity(.{ .name = name, .plugin = p, .tool = tool });
        std.debug.assert(self.routes.items.len == self.tools.count());
    }

    /// The route of the tool the model calls `name`, or null for a tool no plugin declares.
    pub fn route(self: *const Client, name: []const u8) ?Route {
        const index = self.tools.get(name) orelse return null;
        std.debug.assert(index < self.routes.items.len);
        return self.routes.items[index];
    }

    // Compare TypeScript's `hand:<id>` without allocating a prefixed copy in the plugin factory.
    fn sameId(a: plugin.Plugin, b: plugin.Plugin) bool {
        const left = if (a.workspace) |w| w.hand else null;
        const right = if (b.workspace) |w| w.hand else null;
        const x = if (left) |h| h.id else null;
        const y = if (right) |h| h.id else null;
        if (x == null and y == null) return std.mem.eql(u8, a.id, b.id);
        if (x != null and y != null) return std.mem.eql(u8, x.?, y.?);
        const other = if (x != null) b.id else a.id;
        return std.mem.startsWith(u8, other, "hand:") and
            std.mem.eql(u8, other["hand:".len..], x orelse y.?);
    }

    fn addWorkspace(self: *Client, p: *const plugin.Plugin) InitError!void {
        const w = p.workspace.?;
        const name = if (w.hand) |h| h.id else null;
        // Two workspaces go together only as hands, of which one may have no id.
        if (self.workspace) |other| if (w.hand == null or other.workspace.?.hand == null or
            (name == null and !self.picks())) return error.WorkspaceConflict;
        if (name) |id| {
            if (std.mem.trim(u8, id, &std.ascii.whitespace).len == 0 or
                std.mem.indexOfScalar(u8, id, 0) != null or
                !std.unicode.utf8ValidateSlice(id)) return error.InvalidHand;
            const entry = try self.hands.getOrPut(self.gpa, id);
            if (entry.found_existing) return error.PluginConflict;
            entry.value_ptr.* = w;
        }
        if (self.workspace == null or name == null) self.workspace = p;
        std.debug.assert(self.workspace != null);
        std.debug.assert(name == null or self.hands.count() > 0);
    }

    pub fn deinit(self: *Client) void {
        if (!self.forked) {
            self.listeners.deinit();
            self.gpa.destroy(self.listeners);
        }
        self.hands.deinit(self.gpa);
        self.tools.deinit(self.gpa);
        for (self.routes.items) |r| if (r.plugin.namespaced) self.gpa.free(r.name);
        // A route borrows its plugin.
        if (self.offload) |o| {
            o.arena.deinit();
            self.gpa.destroy(o);
        }
        self.routes.deinit(self.gpa);
        self.gpa.free(self.limiters);
        self.* = undefined;
    }

    /// This client on another store, for the brain of a shared session or a server's. A model call
    /// goes out beside its journal record, and deltas stream, so a distant log takes whole
    /// messages. Borrows what this client borrows.
    pub fn fork(self: *const Client, store: Store) InitError!Client {
        var options = self.options;
        options.store = store;
        options.remote = null;
        options.eager_calls = true;
        var client: Client = try .init(self.gpa, self.io, options);
        if (client.stream == null) client.stream = .{};
        client.listeners.deinit();
        self.gpa.destroy(client.listeners);
        client.listeners = self.listeners;
        client.forked = true;
        return client;
    }

    /// Adds a listener for `event`, which each session and agent of the client asks from its next
    /// turn on. Add listeners before a session opens, since a session that resumes a turn asks at
    /// once. TypeScript's `client.on`. The listener's context must outlive the client.
    pub fn on(
        self: *const Client,
        comptime event: hooks.Event,
        listener: hooks.Listener(event),
    ) error{OutOfMemory}!void {
        return self.listeners.add(event, listener);
    }

    /// Removes a listener that `on` added with the same context and function.
    pub fn off(
        self: *const Client,
        comptime event: hooks.Event,
        listener: hooks.Listener(event),
    ) void {
        self.listeners.remove(event, listener);
    }

    /// Opens a session on its own engine. Same as `Session.open`.
    pub fn session(self: *const Client, options: Session.Options) Session.OpenError!*Session {
        return Session.open(self, options);
    }

    /// Opens a session that other devices share through `remote`. Same as `Shared.open`.
    pub fn share(self: *const Client, options: Session.Options) Shared.OpenError!*Shared {
        return Shared.open(self, options);
    }

    /// The inboxes of sessions in the client's store, as TypeScript's `client.inbox`.
    pub fn inbox(self: *const Client) Inbox {
        return .{ .client = self };
    }

    pub const Inbox = struct {
        client: *const Client,

        /// Queues a prompt for the process that holds a session's lease. Same as `inbox.send`.
        pub fn send(self: Inbox, options: inboxes.SendOptions) inboxes.Error!inboxes.Answer {
            return inboxes.send(self.client, options);
        }

        /// Cancels a request of a session another process holds. Same as `inbox.cancel`.
        pub fn cancel(self: Inbox, options: inboxes.RequestOptions) inboxes.Error!inboxes.Answer {
            return inboxes.cancel(self.client, options);
        }

        /// Steers a queued request into a running turn another process holds. Same as
        /// `inbox.steer`.
        pub fn steer(self: Inbox, options: inboxes.RequestOptions) inboxes.Error!inboxes.Answer {
            return inboxes.steer(self.client, options);
        }

        /// Moves a queued request of a session another process holds. Same as `inbox.move`.
        pub fn move(self: Inbox, options: inboxes.MoveOptions) inboxes.Error!inboxes.Answer {
            return inboxes.move(self.client, options);
        }
    };
};
