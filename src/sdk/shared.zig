//! A session that several devices share (`specs/009-follow`), opened with `Client.share` on a
//! client with a `remote` store. After the TypeScript package's `Session.create` on such a client
//! (`bindings/ts/src/Session.ts`). The session reads this device's copy of the log in the client's
//! `store`, keeps each input there until the log shows it, and follows the turns that another
//! process runs. While the device has a provider and no process holds the session's lease, an
//! ordinary `Session` on the remote store, the brain, runs beside it.
//!
//! Tasks: the caller's thread reads the copy and keeps inputs. One task syncs, one follows each
//! remote scope, one hears the live deltas, and one drives the brain. So the client's plugin
//! tools, hooks, and `permit` run on the brain's thread, not the caller's.
//!
//! Differences from TypeScript, which the language forces: `share` is a call of its own, since a
//! Zig `Session` holds an engine and a TypeScript one may not. `next` returns null while nothing
//! is new, and `listen` waits. A store without `follow` is read once a second.
const std = @import("std");
const inbox_log = @import("inbox");
const remote_mod = @import("remote");
const Channel = @import("channel.zig").Channel;
const Client = @import("client.zig").Client;
const Session = @import("session.zig").Session;
const Store = @import("store.zig").Store;
const event_mod = @import("event.zig");
const files = @import("files.zig");
const follow = @import("follow.zig");
const inbox = @import("inbox.zig");
const live = @import("live.zig");
const pages = @import("history.zig");
const uuid = @import("session.zig").uuid;

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Event = event_mod.Event;
const Request = Session.Request;

/// The longest any task waits without a look at the clock, since a lease ends without a row.
const tick_ms = 1000;
/// How long a cancel, a steer, or a move waits for a brain that answers it.
const answer_ms = 30_000;
/// The live messages that wait for `next`, of which a slow caller loses the oldest.
const max_live = 1024;

pub const Shared = struct {
    gpa: Allocator,
    io: std.Io,
    client: *const Client,
    /// The session's id. It may name an agent, whose prompts keep the ids that `child().send` gave.
    id: []const u8,
    /// The topic of its live deltas.
    topic: []const u8,
    /// Ids, messages, and results. Grows by one entry for each request.
    data: std.heap.ArenaAllocator,
    /// The event `next` returned last.
    scratch: std.heap.ArenaAllocator,
    local: Guarded,
    remote: Store,
    channel: ?Channel,
    options: Session.Options,

    // The caller's side.
    reader: follow.Follower,
    requests: std.StringArrayHashMapUnmanaged(Request) = .empty,
    /// The inputs that wait, by their id in the pending list.
    waiting: std.AutoArrayHashMapUnmanaged(u32, Pending) = .empty,
    /// The last message of the open turn, and the requests the log named, with how many whole
    /// messages each has.
    message: std.ArrayList(u8) = .empty,
    written: std.StringHashMapUnmanaged(u32) = .empty,
    /// Rows of the log and live deltas that `next` has not returned, each owned.
    ready: std.ArrayList(Item) = .empty,
    ready_head: u32 = 0,
    subscriber: live.Subscriber,
    lost: bool = false,
    seen: u64 = 0,
    read_at: u64 = 0,

    // The sync's side.
    follower: follow.Follower,
    observed: Observed,
    brain: ?*Brain = null,
    tasks: std.Io.Group = .init,

    // Between them, under `mutex`.
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    changes: u64 = 1,
    stopping: bool = false,
    current: State = .{},
    lives: std.ArrayList([]u8) = .empty,
    /// How far the sync read each remote scope, where its stream starts.
    reached: [2]u32 = @splat(0),
    syncing: bool = false,

    const Item = struct { bytes: []u8, live: bool };

    /// An input this device keeps until the session's log shows it.
    pub const Pending = struct {
        request_id: []const u8,
        prompt: []const u8,
        steer: bool,
        /// The metadata sent with the prompt, as JSON.
        meta: ?[]const u8 = null,
    };

    pub const State = struct {
        /// Whether this process syncs and read the remote store to its end.
        online: bool = false,
        /// Whether the session's brain runs in this process.
        leading: bool = false,
        /// Why no brain can open on this device, which then only follows.
        failure: ?(Client.InitError || Session.OpenError || std.Io.ConcurrentError) = null,
    };

    pub const OpenError = follow.Error || error{
        /// The client has no `store` or no `remote`.
        NoStore,
        /// The client's `store` or `remote` has no `append_fenced`. A process that lost its lease
        /// could then still write there (`specs/009-follow` F7).
        InvalidStore,
        InvalidCommand,
        /// The device cannot start the tasks that sync.
        ConcurrencyUnavailable,
    };

    pub const Error = follow.Error || error{
        /// The log holds a row that is no event.
        InvalidEvent,
        /// 64 inputs wait already (F8).
        PendingFull,
        /// The prompt is longer than the 16 MiB that a server takes, or its attachments hold more
        /// than 22 MiB together.
        TooLarge,
        /// An attachment is not base64.
        InvalidCommand,
        RequestNotFound,
        /// The session has no such agent.
        UnknownChild,
        /// The agent takes no more prompts.
        ChildRefused,
        /// The agent has another prompt under the same `request_id`.
        Conflict,
        /// No brain answered in time, or the server refused the command.
        RemoteUnavailable,
        Canceled,
    };

    /// Opens session `options.id` of a client with a `remote`. Reads what the device holds, also
    /// without a network, and starts to sync. `options` sets up the brain that this device runs.
    /// Its slices and the client must outlive the session.
    pub fn open(client: *const Client, options: Session.Options) OpenError!*Shared {
        const store = client.options.store orelse return error.NoStore;
        const shared = client.options.remote orelse return error.NoStore;
        const gpa = client.gpa;
        const s = try gpa.create(Shared);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .io = client.io,
            .client = client,
            .id = undefined,
            .topic = undefined,
            .data = .init(gpa),
            .scratch = .init(gpa),
            .local = .{ .inner = store, .io = client.io },
            .remote = shared,
            .channel = client.options.channel,
            .options = options,
            .reader = undefined,
            .subscriber = .init(gpa),
            .follower = undefined,
            .observed = .{ .shared = s },
        };
        errdefer s.free();
        const data = s.data.allocator();
        s.id = if (options.id) |id| try data.dupe(u8, id) else id: {
            const id = uuid(client.io);
            break :id try data.dupe(u8, &id);
        };
        s.topic = try live.topicOf(data, s.id);
        if (shared.session) |scope| s.remote = scope(shared.ctx, s.id, data) catch
            return error.OutOfMemory;
        if (store.append_fenced == null or s.remote.append_fenced == null)
            return error.InvalidStore;
        s.reader = try .init(gpa, client.io, s.followOptions(.{
            .ctx = s,
            .log = readLog,
            .pending = readPending,
        }, null));
        errdefer s.reader.deinit();
        if (s.lost) return error.OutOfMemory;
        s.dropReady();
        const mine: ?follow.Brain = if (options.inbox == false or
            client.options.providers.len == 0) null else .{
            .ctx = s,
            .open = openBrain,
            .admit = admit,
            .running = running,
            .close = closeBrain,
        };
        const view: follow.View = .{ .ctx = s, .log = stirLog, .pending = stirPending };
        s.follower = try .init(gpa, client.io, s.followOptions(view, mine));
        errdefer s.follower.deinit();
        errdefer s.stop();
        try s.tasks.concurrent(s.io, sync, .{s});
        if (s.remote.follow != null) {
            try s.tasks.concurrent(s.io, stream, .{ s, .log });
            try s.tasks.concurrent(s.io, stream, .{ s, .inbox });
        }
        if (s.channel != null) try s.tasks.concurrent(s.io, hearLive, .{s});
        return s;
    }

    fn followOptions(s: *Shared, view: follow.View, brain: ?follow.Brain) follow.Options {
        return .{
            .id = s.id,
            .local = s.local.store(),
            .remote = s.remote,
            .view = view,
            .brain = brain,
        };
    }

    /// Stops the sync and the brain, whose lease passes on, and frees the session. Inputs that
    /// wait stay on the device, and go out once it opens the session again.
    pub fn deinit(s: *Shared) void {
        s.stop();
        s.follower.deinit();
        s.reader.deinit();
        assert(s.brain == null);
        s.free();
        s.gpa.destroy(s);
    }

    fn stop(s: *Shared) void {
        s.mutex.lockUncancelable(s.io);
        s.stopping = true;
        s.stirLocked();
        s.mutex.unlock(s.io);
        s.tasks.cancel(s.io);
    }

    fn dropReady(s: *Shared) void {
        for (s.ready.items[s.ready_head..]) |item| s.gpa.free(item.bytes);
        s.ready.clearRetainingCapacity();
        s.ready_head = 0;
    }

    fn free(s: *Shared) void {
        s.dropReady();
        s.ready.deinit(s.gpa);
        for (s.lives.items) |bytes| s.gpa.free(bytes);
        s.lives.deinit(s.gpa);
        s.observed.deinit();
        s.subscriber.deinit();
        s.requests.deinit(s.gpa);
        s.waiting.deinit(s.gpa);
        s.written.deinit(s.gpa);
        s.message.deinit(s.gpa);
        s.scratch.deinit();
        s.data.deinit();
    }

    // The caller's thread.

    /// Keeps a prompt on this device and returns it as `pending`, before the network hears of it.
    /// It goes to the session's brain once one can be reached, also after a restart, and runs
    /// once. Sending an id the session has returns that request.
    pub fn send(s: *Shared, options: Session.SendOptions) Error!Request {
        try s.poll();
        if (options.request_id) |id| {
            if (s.requests.get(id)) |request| return request;
            // The prefix marks the prompts of agents, whose names a device reads without it.
            if (s.ofAgent() and std.mem.startsWith(u8, id, pages.child_prefix))
                return error.InvalidCommand;
        }
        const data = s.data.allocator();
        const random = uuid(s.io);
        const id = try data.dupe(u8, options.request_id orelse &random);
        const command = std.json.Stringify.valueAlloc(data, .{
            .type = "send",
            .request_id = id,
            .text = options.prompt,
            .steer = options.steer,
            .hand = options.hand,
            .attachments = s.keepFiles(options.attachments) catch |err| switch (err) {
                error.Conflict, error.Unavailable => return error.StoreUnavailable,
                else => |e| return e,
            },
            .meta = options.meta,
        }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
        if (!try s.reader.keep(command)) return error.PendingFull;
        s.stir();
        if (s.lost) return error.OutOfMemory;
        return s.requests.get(id).?;
    }

    fn keepFiles(s: *Shared, list: []const Session.Attachment) files.KeepError![]const files.Named {
        // The command names each file by its digest, and the bytes go up ahead of it.
        return files.keep(s.data.allocator(), s.local.store(), s.id, list);
    }

    /// A file that a prompt named, as base64 in `arena`, by the `sha256` of an `input_accepted`
    /// event's attachment. The first call copies it from the remote store to this device's, and a
    /// copy that was cut goes on where it stopped. Null when neither store holds the whole file,
    /// such as while another device still sends it.
    pub fn file(s: *Shared, arena: Allocator, sha256: []const u8) Error!?[]const u8 {
        const local = s.local.store();
        return s.fileOf(arena, local, sha256) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Conflict => error.StoreUnavailable,
            error.Unavailable => error.RemoteUnavailable,
        };
    }

    fn fileOf(
        s: *Shared,
        arena: Allocator,
        local: Store,
        sha256: []const u8,
    ) Store.Error!?[]const u8 {
        if (try files.load(arena, local, s.id, sha256)) |data| return data;
        try files.copy(s.gpa, s.remote, local, s.id, sha256);
        return files.load(arena, local, s.id, sha256);
    }

    /// Reads up to 500 events of this device's copy of the log into `arena`, from row `after`.
    pub fn history(
        s: *Shared,
        arena: Allocator,
        options: struct { after: u32 = 0, limit: u32 = 100 },
    ) pages.Error!pages.History {
        const page = try pages.page(s.local.store(), arena, .{
            .session_id = s.id,
            .after = options.after,
            .limit = options.limit,
        }, 0);
        const events = try arena.dupe(Event, page.events);
        if (s.ofAgent()) for (events) |*event| pages.mapChild(event, 0);
        return .{
            .events = events,
            .has_more = page.has_more,
            .next = page.next,
            .partial = page.partial,
        };
    }

    /// Whether the log is an agent's, whose prompts it names with a prefix. A device follows an agent
    /// with `inbox = false`, and a lead may use the prefix in a name of its own.
    fn ofAgent(s: *const Shared) bool {
        return s.options.inbox == false;
    }

    /// The next event of the log since `share`, or a live delta of the turn that runs, or null
    /// while nothing is new. `history` reads the events before. The event lives until the next
    /// call.
    pub fn next(s: *Shared) Error!?Event {
        _ = s.scratch.reset(.retain_capacity);
        while (true) {
            if (s.ready_head == s.ready.items.len) try s.poll();
            if (s.ready_head == s.ready.items.len) return null;
            const item = s.ready.items[s.ready_head];
            s.ready_head += 1;
            defer s.gpa.free(item.bytes);
            const bytes = try s.scratch.allocator().dupe(u8, item.bytes);
            var event = event_mod.parse(s.scratch.allocator(), bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEvent => return error.InvalidEvent,
            };
            if (s.ofAgent()) pages.mapChild(&event, 0);
            event.live = item.live;
            return event;
        }
    }

    /// The next event. Waits for one.
    pub fn listen(s: *Shared) Error!Event {
        while (true) {
            if (try s.next()) |event| return event;
            try s.pause(s.seen, tick_ms);
        }
    }

    /// Waits until request `request_id` ends, and returns it. Drops the events on the way.
    pub fn wait(s: *Shared, request_id: []const u8) Error!Request {
        try s.poll();
        while (true) {
            const request = s.requests.get(request_id) orelse return error.RequestNotFound;
            if (request.result != null) return request;
            if (try s.next() != null) continue;
            // A refused input ends without an event.
            if (s.requests.get(request_id).?.result == null) try s.pause(s.seen, tick_ms);
        }
    }

    /// Returns the request `request_id`, or null when this device knows none.
    pub fn get(s: *const Shared, request_id: []const u8) ?Request {
        return s.requests.get(request_id);
    }

    /// The inputs that wait for the log, oldest first, allocated in `arena`.
    pub fn pending(s: *Shared, arena: Allocator) Error![]const Pending {
        try s.poll();
        var inputs: std.ArrayList(Pending) = .empty;
        for (s.waiting.values()) |input| {
            if (!s.written.contains(input.request_id)) try inputs.append(arena, input);
        }
        return inputs.items;
    }

    /// Whether this device is online, and whether it runs the session.
    pub fn state(s: *Shared) State {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.current;
    }

    /// Cancels a request, whichever process runs it, and returns it as of now. `wait` returns it
    /// once it ended. A `pending` one that this device never tried to send ends at once, also
    /// without a network. Otherwise waits first until a brain holds it.
    pub fn cancel(s: *Shared, request_id: []const u8) Error!Request {
        return s.cancelWith(.{ .request_id = request_id });
    }

    pub const CancelOptions = struct {
        /// Whether the next prompt tells the model that the turn was interrupted.
        note: bool = true,
        request_id: []const u8,
    };

    /// `cancel` with the options of `Session.cancel`.
    pub fn cancelWith(s: *Shared, options: CancelOptions) Error!Request {
        const request_id = options.request_id;
        try s.poll();
        if (try s.reader.withdraw(request_id)) {
            s.stir();
            if (s.lost) return error.OutOfMemory;
            return s.requests.get(request_id).?;
        }
        const command = .{ .type = "cancel", .request_id = request_id, .note = options.note };
        _ = try s.ask(request_id, command) orelse {};
        return s.requests.get(request_id).?;
    }

    /// Steers a queued request into the running turn, whichever process runs it.
    pub fn steer(s: *Shared, request_id: []const u8) Error!Session.SteerResult {
        const command = .{ .type = "steer", .request_id = request_id };
        return switch (try s.ask(request_id, command) orelse return .not_queued) {
            .steered => .steered,
            .not_running => .not_running,
            .queue_full => .queue_full,
            else => .not_queued,
        };
    }

    /// Moves a queued request right before another queued one, or to the back.
    pub fn move(s: *Shared, options: Session.MoveOptions) Error!Session.MoveResult {
        const answer = try s.ask(options.request_id, .{
            .type = "move",
            .request_id = options.request_id,
            .before = options.before,
        });
        return if (answer == .moved) .moved else .not_queued;
    }

    /// Replaces the prompt of a queued request.
    pub fn replace(s: *Shared, options: Session.ReplaceOptions) Error!Session.ReplaceResult {
        const answer = try s.ask(options.request_id, .{
            .type = "replace",
            .request_id = options.request_id,
            .edit_id = options.edit_id,
            .text = options.prompt,
        }) orelse return .not_queued;
        return switch (answer) {
            .replaced => .replaced,
            .conflict => .conflict,
            else => .not_queued,
        };
    }

    /// Switches the model for the requests that start after this call, whichever process runs the
    /// session. The device needs a network.
    pub fn settings(s: *Shared, options: struct { model: []const u8 }) Error!void {
        const command = .{ .type = "switch", .model = options.model };
        const answer = try s.ask(null, command) orelse unreachable;
        return switch (answer) {
            .switched => {},
            .invalid_command => error.InvalidCommand,
            else => error.RemoteUnavailable,
        };
    }

    /// The session's agents, by their ids in its tree.
    pub fn child(s: *Shared) Children {
        return .{ .shared = s };
    }

    pub const Children = struct {
        shared: *Shared,

        pub const SendOptions = struct {
            id: u32,
            prompt: []const u8,
            /// Null generates a UUID. Reuse an id to retry the same request.
            request_id: ?[]const u8 = null,
            /// A steer joins the agent's current turn.
            steer: bool = false,
        };

        /// Sends a prompt to an agent, whichever process runs the session, and returns it as
        /// `queued`. The device needs a network. `Client.share` with the agent's session id and
        /// `inbox` false follows the turn.
        pub fn send(self: Children, options: SendOptions) Error!Request {
            const s = self.shared;
            const data = s.data.allocator();
            const id = try data.dupe(u8, options.request_id orelse &uuid(s.io));
            if (!Session.validChildId(id) or options.prompt.len == 0 or
                !std.unicode.utf8ValidateSlice(options.prompt)) return error.InvalidCommand;
            const answer = try s.ask(null, .{
                .type = "agent",
                .agent = options.id,
                .request_id = id,
                .steer = options.steer,
                .text = options.prompt,
            }) orelse unreachable;
            return switch (answer) {
                .sent => .{ .id = id, .status = .queued },
                .conflict => error.Conflict,
                .unknown_agent => error.UnknownChild,
                .closing, .refused, .unread_full => error.ChildRefused,
                .invalid_command => error.InvalidCommand,
                else => error.RemoteUnavailable,
            };
        }
    };

    /// Sends a command to the process that runs the session. Null once `request_id`, the request it
    /// names, ended.
    fn ask(s: *Shared, request_id: ?[]const u8, command: anytype) Error!?inbox.Answer {
        var bytes: std.Io.Writer.Allocating = .init(s.gpa);
        defer bytes.deinit();
        std.json.Stringify.value(
            command,
            .{ .emit_null_optional_fields = false },
            &bytes.writer,
        ) catch return error.OutOfMemory;
        const until = boot(s.io) + answer_ms;
        while (boot(s.io) < until) {
            try s.poll();
            const ready = if (request_id) |id| ready: {
                const request = s.requests.get(id) orelse return error.RequestNotFound;
                if (request.result != null) return null;
                // The brain knows no pending request, so its input goes there first.
                break :ready request.status != .pending;
            } else true;
            if (ready) {
                const answer = if (s.remote.send != null)
                    try s.tell(bytes.written(), until)
                else
                    inbox.deliver(s.gpa, s.io, s.remote, .{
                        .session_id = s.id,
                        .limit = 64,
                        .command = bytes.written(),
                    }) catch |err| switch (err) {
                        error.StoreUnavailable => .unowned,
                        error.Canceled => return error.Canceled,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                switch (answer) {
                    // No process runs the session, so the server is asked for a brain.
                    .unowned, .withdrawn, .lost, .inbox_full, .busy => if (s.remote.wake) |wake|
                        wake(s.remote.ctx, s.id),
                    else => return answer,
                }
            }
            try s.pause(s.seen, 200);
        }
        return error.RemoteUnavailable;
    }

    /// Queues a command through the server, which starts a brain for it, and reads the inbox until
    /// its answer. `unowned` when a call failed on the way, since each command may go out again.
    fn tell(s: *Shared, command: []const u8, until: u64) Error!inbox.Answer {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const remote = s.remote;
        const sent = remote.send.?(remote.ctx, s.id, command, 0, a) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else .unowned;
        // The answer names the message by the count of rows up to it.
        const seq = switch (sent) {
            .queued => |position| position + 1,
            .full => return .inbox_full,
            .refused => return error.RemoteUnavailable,
        };
        const scope = try a.print("inbox/{s}", .{s.id});
        const Row = struct { answer: ?u32 = null, text: []const u8 = "" };
        var from = seq;
        var wait_ms: u32 = 1;
        while (boot(s.io) < until) {
            const rows = remote.read(remote.ctx, scope, from, 256, a) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else .unowned;
            from += @intCast(rows.len);
            for (rows) |text| {
                const row = std.json.parseFromSliceLeaky(Row, a, text, .{
                    .ignore_unknown_fields = true,
                }) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
                if (row.answer == seq) return inbox.Answer.parse(row.text);
            }
            try s.io.sleep(.fromMilliseconds(wait_ms), .awake);
            wait_ms = @min(wait_ms * 2, 100);
        }
        return .unowned;
    }

    /// Reads what the sync or another process of the device wrote since the last call.
    fn poll(s: *Shared) Error!void {
        if (s.ready_head == s.ready.items.len) {
            s.ready.clearRetainingCapacity();
            s.ready_head = 0;
        }
        s.mutex.lockUncancelable(s.io);
        const changes = s.changes;
        var lives = s.lives;
        s.lives = .empty;
        s.mutex.unlock(s.io);
        defer {
            for (lives.items) |bytes| s.gpa.free(bytes);
            lives.deinit(s.gpa);
        }
        // Another process of the device writes to the same store without a sign here.
        const due = boot(s.io) >= s.read_at;
        if (changes == s.seen and !due) return;
        s.read_at = boot(s.io) + tick_ms;
        // The deltas first, since the log may hold their whole message by now.
        for (lives.items) |bytes| try s.hear(bytes);
        try s.reader.poll();
        s.seen = changes;
        if (s.lost) return error.OutOfMemory;
    }

    /// Keeps the deltas of a live message whose text the log does not hold yet.
    fn hear(s: *Shared, bytes: []const u8) error{OutOfMemory}!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        for (try s.subscriber.heard(arena.allocator(), bytes)) |event| {
            const index = switch (event.payload) {
                .assistant_delta => |p| p.model_call_index,
                .tool_input_delta => |p| p.model_call_index,
                else => unreachable,
            };
            if (index < s.written.get(event.request_id) orelse 0) continue;
            if (s.requests.get(event.request_id)) |request| if (request.result != null) continue;
            const wire = try live.wire(s.gpa, event);
            errdefer s.gpa.free(wire);
            try s.ready.append(s.gpa, .{ .bytes = wire, .live = true });
        }
    }

    // The reader's view, on the caller's thread.

    fn readLog(ctx: ?*anyopaque, rows: []const []const u8, _: u32) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        for (rows) |row| s.keepRow(row) catch {
            s.lost = true;
            return;
        };
    }

    fn keepRow(s: *Shared, row: []const u8) error{OutOfMemory}!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        if (event_mod.parse(arena.allocator(), row)) |stored| {
            var event = stored;
            if (s.ofAgent()) pages.mapChild(&event, 0);
            try s.track(event);
        } else |err| {
            // `next` reports the row.
            if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        const copy = try s.gpa.dupe(u8, row);
        errdefer s.gpa.free(copy);
        try s.ready.append(s.gpa, .{ .bytes = copy, .live = false });
    }

    /// Follows one event of the log.
    fn track(s: *Shared, event: Event) error{OutOfMemory}!void {
        const data = s.data.allocator();
        const id = s.requests.getKey(event.request_id) orelse try data.dupe(u8, event.request_id);
        const whole = try s.written.getOrPutValue(s.gpa, id, 0);
        switch (event.payload) {
            .assistant_message => |p| {
                s.message.clearRetainingCapacity();
                try s.message.appendSlice(s.gpa, p.text);
                whole.value_ptr.* = p.model_call_index + 1;
            },
            .input_accepted => |p| if (p.steer) |steered| {
                const key = s.requests.getKey(steered) orelse try data.dupe(u8, steered);
                try s.written.put(s.gpa, key, 0);
            },
            else => {},
        }
        if (try Session.ended(data, event, s.message.items)) |request| {
            if (event.payload != .result) {
                s.message.clearRetainingCapacity();
                s.subscriber.finish();
            }
            try s.requests.put(s.gpa, id, request);
            return;
        }
        if (s.requests.get(id)) |request| if (request.result != null) return;
        const status: Session.RequestStatus =
            if (event.payload == .queued) .queued else .running;
        try s.requests.put(s.gpa, id, .{ .id = id, .status = status });
    }

    fn readPending(ctx: ?*anyopaque, row: []const u8, position: u32) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        s.trackPending(row, position + 1) catch {
            s.lost = true;
        };
    }

    fn trackPending(s: *Shared, row: []const u8, id: u32) error{OutOfMemory}!void {
        const Add = struct {
            request_id: []const u8,
            text: []const u8,
            steer: bool = false,
            meta: ?std.json.Value = null,
        };
        const Row = struct {
            add: ?Add = null,
            drop: ?u32 = null,
            refuse: ?u32 = null,
            code: []const u8 = "",
        };
        const data = s.data.allocator();
        const read = std.json.parseFromSliceLeaky(Row, data, row, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
        if (read.add) |add| {
            const meta = if (add.meta) |meta|
                std.json.Stringify.valueAlloc(data, meta, .{}) catch return error.OutOfMemory
            else
                null;
            try s.waiting.put(s.gpa, id, .{
                .request_id = add.request_id,
                .prompt = add.text,
                .steer = add.steer,
                .meta = meta,
            });
            const known = try s.requests.getOrPut(s.gpa, add.request_id);
            if (!known.found_existing)
                known.value_ptr.* = .{ .id = add.request_id, .status = .pending };
            return;
        }
        const gone = read.drop orelse read.refuse orelse return;
        const input = s.waiting.get(gone) orelse return;
        _ = s.waiting.orderedRemove(gone);
        if (read.refuse == null) return;
        const withdrawn = std.mem.eql(u8, read.code, "withdrawn");
        try s.requests.put(s.gpa, input.request_id, .{
            .id = input.request_id,
            .status = if (withdrawn) .cancelled else .failed,
            .result = .{ .err = if (withdrawn) "cancelled" else read.code },
        });
    }

    // Between the tasks.

    fn stir(s: *Shared) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.stirLocked();
    }

    fn stirLocked(s: *Shared) void {
        s.changes += 1;
        s.changed.broadcast(s.io);
    }

    fn stirLog(ctx: ?*anyopaque, _: []const []const u8, _: u32) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        s.stir();
    }

    fn stirPending(ctx: ?*anyopaque, _: []const u8, _: u32) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        s.stir();
    }

    fn stirMail(ctx: ?*anyopaque) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        s.stir();
    }

    /// The changes so far, or null once the session stops.
    fn counted(s: *Shared) ?u64 {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return if (s.stopping) null else s.changes;
    }

    /// Waits for a change after the first `since`, at most `ms`.
    fn pause(s: *Shared, since: u64, ms: u64) error{Canceled}!void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.stopping or s.changes != since) return;
        const until: std.Io.Timeout = .{ .deadline = .fromNow(s.io, .{
            .raw = .fromMilliseconds(@intCast(ms)),
            .clock = .awake,
        }) };
        s.changed.waitTimeout(s.io, &s.mutex, until) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }

    // The sync.

    fn sync(s: *Shared) std.Io.Cancelable!void {
        while (s.counted()) |since| {
            // A device store that fails is read again at the next tick.
            s.follower.step() catch {};
            s.note();
            if (s.follower.busy) continue;
            try s.pause(since, tick_ms);
        }
    }

    /// Publishes what the other tasks and the caller read of the sync.
    fn note(s: *Shared) void {
        const f = &s.follower;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.reached = .{ f.device.state.copied, f.device.log.length };
        const online = f.online();
        const begins = f.owner != null and !s.syncing;
        s.syncing = f.owner != null;
        // The caller waits for these, and the sync must not wake itself without an end.
        if (!begins and online == s.current.online and f.leading == s.current.leading) return;
        s.current.online = online;
        s.current.leading = f.leading;
        s.stirLocked();
    }

    /// Follows one remote scope while this process syncs.
    fn stream(s: *Shared, source: follow.Source) std.Io.Cancelable!void {
        var heard: Heard = .{ .shared = s, .source = source };
        var scope_buffer: [512]u8 = undefined;
        const scope = std.fmt.bufPrint(&scope_buffer, "{t}/{s}", .{ source, s.id }) catch return;
        var attempt: u6 = 0;
        while (s.counted()) |since| {
            const from = from: {
                s.mutex.lockUncancelable(s.io);
                defer s.mutex.unlock(s.io);
                break :from if (s.syncing) s.reached[@backingInt(source)] else null;
            } orelse {
                try s.pause(since, tick_ms);
                continue;
            };
            heard.stood = false;
            const listener: Store.Listener = .{ .ctx = &heard, .heard = Heard.rows };
            s.remote.follow.?(s.remote.ctx, scope, from, listener) catch {};
            if (heard.stood) attempt = 0;
            s.follower.stand(source, false);
            if (source == .inbox) s.observed.stand(false);
            s.stir();
            try s.backoff(attempt);
            attempt +|= 1;
        }
    }

    const Heard = struct {
        shared: *Shared,
        source: follow.Source,
        stood: bool = false,

        fn rows(ctx: ?*anyopaque, batch: []const []const u8, from: u32) void {
            const heard: *Heard = @ptrCast(@alignCast(ctx.?));
            const s = heard.shared;
            if (heard.source == .inbox) s.observed.join(batch, from);
            if (!heard.stood) {
                heard.stood = true;
                s.follower.stand(heard.source, true);
                if (heard.source == .inbox) s.observed.stand(true);
            } else if (batch.len == 0) return;
            // Rows that find no memory are read again, as after a gap.
            s.follower.deliver(heard.source, .{ .from = from, .rows = batch }) catch
                s.follower.stand(heard.source, true);
            s.stir();
        }
    };

    /// Hears the live deltas that the process with the brain publishes.
    fn hearLive(s: *Shared) std.Io.Cancelable!void {
        const channel = s.channel.?;
        var attempt: u6 = 0;
        while (s.counted() != null) {
            const listener: Channel.Listener = .{ .ctx = s, .heard = keepLive };
            channel.subscribe(channel.ctx, s.topic, listener) catch {};
            try s.backoff(attempt);
            attempt = @min(attempt + 1, 5);
        }
    }

    fn keepLive(ctx: ?*anyopaque, data: []const u8) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        // This device's own brain keeps its deltas itself.
        if (s.current.leading) return;
        s.keepLiveLocked(data);
    }

    fn keepLiveLocked(s: *Shared, data: []const u8) void {
        if (s.lives.items.len >= max_live) s.gpa.free(s.lives.orderedRemove(0));
        // A lost message is a gap, which the whole message ends.
        const copy = s.gpa.dupe(u8, data) catch return;
        s.lives.append(s.gpa, copy) catch return s.gpa.free(copy);
        s.stirLocked();
    }

    /// Waits 100 ms doubled for each attempt, up to 5 s, less a random half.
    fn backoff(s: *Shared, attempt: u6) std.Io.Cancelable!void {
        const most: u64 = @min(5000, @as(u64, 100) << @min(attempt, 6));
        var bytes: [4]u8 = undefined;
        s.io.random(&bytes);
        const ms = most / 2 + std.mem.readInt(u32, &bytes, .little) % (most / 2);
        try s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
    }

    // The brain, whose calls the follower makes on the sync's task.

    fn openBrain(ctx: ?*anyopaque) bool {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        assert(s.brain == null);
        s.brain = Brain.start(s) catch |err| {
            switch (err) {
                // Another process runs the session, or the network is away.
                error.LeaseHeld, error.StoreUnavailable, error.OutOfMemory => {},
                else => {
                    // Each later try would fail the same way, so the device only follows.
                    s.follower.options.brain = null;
                    s.mutex.lockUncancelable(s.io);
                    defer s.mutex.unlock(s.io);
                    s.current.failure = err;
                    s.stirLocked();
                },
            }
            return false;
        };
        return true;
    }

    fn admit(ctx: ?*anyopaque, command: []const u8, after: u32) follow.Admission {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        const brain = s.brain.?;
        const asked = brain.mailbox.ask(command, after) catch return .waiting;
        const answer = asked orelse return .waiting;
        return switch (answer) {
            .queued, .steered, .existing => .admitted,
            .out_of_memory => .waiting,
            else => .{ .refused = answer.text(&brain.word) },
        };
    }

    fn running(ctx: ?*anyopaque) bool {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        if (!s.brain.?.ended.load(.acquire)) return true;
        s.brain.?.stop();
        s.brain = null;
        return false;
    }

    fn closeBrain(ctx: ?*anyopaque) void {
        const s: *Shared = @ptrCast(@alignCast(ctx.?));
        const brain = s.brain orelse return;
        brain.stop();
        s.brain = null;
    }
};

/// An ordinary session on the remote store, and the task that drives it.
const Brain = struct {
    shared: *Shared,
    client: Client,
    session: *Session,
    mailbox: inbox.Mailbox,
    publisher: live.Publisher,
    task: std.Io.Future(void),
    ended: std.atomic.Value(bool) = .init(false),
    /// The word of the last refusal.
    word: [32]u8 = undefined,

    fn start(s: *Shared) !*Brain {
        const gpa = s.gpa;
        const b = try gpa.create(Brain);
        errdefer gpa.destroy(b);
        b.* = .{
            .shared = s,
            .client = try s.client.fork(s.observed.store()),
            .session = undefined,
            .mailbox = .init(gpa, s.io, .{ .ctx = s, .heard = Shared.stirMail }),
            .publisher = undefined,
            .task = undefined,
        };
        errdefer b.client.deinit();
        errdefer b.mailbox.deinit();
        b.publisher = try .init(gpa, s.io);
        errdefer b.publisher.deinit();
        var settings = s.options;
        settings.id = s.id;
        settings.inbox = true;
        settings.mailbox = &b.mailbox;
        // An agent's text goes to the devices that follow its session.
        if (s.channel != null) settings.child_events = true;
        b.session = try b.client.session(settings);
        errdefer b.session.deinit();
        b.task = try s.io.concurrent(run, .{b});
        return b;
    }

    /// Stops the session where it is. Its lease passes on, and the next brain resumes the turn.
    fn stop(b: *Brain) void {
        b.mailbox.stop();
        b.task.cancel(b.shared.io);
        b.session.deinit();
        b.publisher.deinit();
        b.mailbox.deinit();
        b.client.deinit();
        b.shared.gpa.destroy(b);
    }

    fn run(b: *Brain) void {
        const s = b.shared;
        defer {
            b.ended.store(true, .release);
            s.stir();
        }
        while (!b.mailbox.stopped()) {
            const since = s.counted() orelse return;
            const event = b.session.next() catch return orelse {
                s.pause(since, tick_ms) catch return;
                continue;
            };
            b.publish(event) catch {};
        }
    }

    /// Reports a live delta here and to the other devices.
    fn publish(b: *Brain, event: Event) error{OutOfMemory}!void {
        const message = (try b.publisher.message(event) orelse return).bytes;
        const s = b.shared;
        defer s.gpa.free(message);
        if (event.agent == 0) {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            s.keepLiveLocked(message);
        }
        const channel = s.channel orelse return;
        if (event.agent == 0) return channel.publish(channel.ctx, s.topic, message);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const agent = b.session.child().sessionId(event.agent) catch return;
        channel.publish(channel.ctx, try live.topicOf(arena.allocator(), agent), message);
    }
};

/// The remote store as this device's brain uses it. Rows that landed reach the follower at once,
/// and while the inbox's stream stands, the brain reads new rows from it and not over the network.
const Observed = struct {
    shared: *Shared,
    mutex: std.Io.Mutex = .init,
    /// Rows of the inbox from position `base`, while `current`.
    base: u32 = 0,
    rows: std.ArrayList([]u8) = .empty,
    standing: bool = false,
    /// No row is known to be missing after `rows`.
    current: bool = false,
    /// Counts what showed a missing row, so a read that began before one is not whole.
    gaps: u32 = 0,

    fn store(o: *Observed) Store {
        return .{
            .ctx = o,
            .append = append,
            .append_fenced = appendFenced,
            .read = read,
            .max_row_bytes = o.shared.remote.max_row_bytes,
        };
    }

    fn deinit(o: *Observed) void {
        o.clear();
        o.rows.deinit(o.shared.gpa);
    }

    fn clear(o: *Observed) void {
        for (o.rows.items) |row| o.shared.gpa.free(row);
        o.rows.clearRetainingCapacity();
        o.gap();
    }

    fn gap(o: *Observed) void {
        o.current = false;
        o.gaps +%= 1;
    }

    fn stand(o: *Observed, standing: bool) void {
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        o.standing = standing;
        // A stream that starts may start past a row, so the next read crosses the network.
        o.gap();
    }

    /// Rows of the inbox from position `from`, which the stream or this device's brain read.
    fn join(o: *Observed, batch: []const []const u8, from: u32) void {
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        o.joinLocked(batch, from) catch o.clear();
    }

    fn joinLocked(o: *Observed, batch: []const []const u8, from: u32) error{OutOfMemory}!void {
        const gpa = o.shared.gpa;
        const end = o.base + @as(u32, @intCast(o.rows.items.len));
        if (from > end) {
            o.clear();
            return;
        }
        if (end - from >= batch.len) return;
        for (batch[end - from ..]) |row| {
            const copy = try gpa.dupe(u8, row);
            errdefer gpa.free(copy);
            try o.rows.append(gpa, copy);
        }
    }

    fn isInbox(o: *const Observed, scope: []const u8) bool {
        const kind = "inbox/";
        return std.mem.startsWith(u8, scope, kind) and
            std.mem.eql(u8, scope[kind.len..], o.shared.id);
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const o: *Observed = @ptrCast(@alignCast(ctx.?));
        const s = o.shared;
        // A store without a server has nobody else to list the session.
        var length: u32 = 0;
        if (expected == 0 and s.remote.send == null and o.isInbox(scope))
            try follow.index(s.gpa, s.io, s.remote, .{ .length = &length, .ids = &.{s.id} });
        s.remote.append(s.remote.ctx, scope, expected, rows) catch |err|
            return o.missed(scope, err);
        o.landed(scope, rows, expected);
    }

    fn appendFenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const o: *Observed = @ptrCast(@alignCast(ctx.?));
        const remote = o.shared.remote;
        remote.append_fenced.?(remote.ctx, scope, expected, rows, fence) catch |err|
            return o.missed(scope, err);
        o.landed(scope, rows, expected);
    }

    /// A conflict says that rows this process has not heard of landed, so the next read of the
    /// inbox crosses the network.
    fn missed(o: *Observed, scope: []const u8, err: Store.Error) Store.Error {
        if (!o.isInbox(scope)) return err;
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        o.gap();
        return err;
    }

    fn landed(o: *Observed, scope: []const u8, rows: []const []const u8, at: u32) void {
        const s = o.shared;
        const source: follow.Source = if (o.isInbox(scope))
            .inbox
        else if (std.mem.startsWith(u8, scope, "log/") and
            std.mem.eql(u8, scope["log/".len..], s.id)) .log else return;
        if (source == .inbox) o.join(rows, at);
        // Without memory for the copy, the follower reads the rows as after a gap.
        s.follower.deliver(source, .{ .from = at, .rows = rows }) catch
            s.follower.stand(source, false);
        s.stir();
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const o: *Observed = @ptrCast(@alignCast(ctx.?));
        const s = o.shared;
        if (!o.isInbox(scope)) return s.remote.read(s.remote.ctx, scope, from, limit, arena);
        if (try o.cached(from, limit, arena)) |rows| return rows;
        const gaps = o.counted();
        const rows = try s.remote.read(s.remote.ctx, scope, from, limit, arena);
        // A probe of one row says nothing about the rows after it.
        const whole = rows.len < limit;
        if (limit > 1) try o.refresh(rows, .{ .from = from, .whole = whole, .gaps = gaps });
        return rows;
    }

    fn counted(o: *Observed) u32 {
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        return o.gaps;
    }

    fn cached(o: *Observed, from: u32, limit: u32, arena: Allocator) Store.Error!?[][]const u8 {
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        const count: u32 = @intCast(o.rows.items.len);
        if (!o.standing or !o.current or from < o.base or from > o.base + count) return null;
        // The owner reads on, so the rows before its position are done.
        const done = from - o.base;
        for (o.rows.items[0..done]) |row| o.shared.gpa.free(row);
        o.rows.replaceRangeAssumeCapacity(0, done, &.{});
        o.base = from;
        const rows = try arena.alloc([]const u8, @min(count - done, limit));
        for (rows, o.rows.items[0..rows.len]) |*copy, row| copy.* = try arena.dupe(u8, row);
        return rows;
    }

    /// Starts the kept rows again from a read over the network.
    fn refresh(
        o: *Observed,
        rows: []const []const u8,
        at: struct { from: u32, whole: bool, gaps: u32 },
    ) error{OutOfMemory}!void {
        o.mutex.lockUncancelable(o.shared.io);
        defer o.mutex.unlock(o.shared.io);
        const whole = at.whole and at.gaps == o.gaps;
        const end = at.from + @as(u32, @intCast(rows.len));
        // The stream may have brought later rows while this read was on its way.
        const kept = o.base + @as(u32, @intCast(o.rows.items.len));
        if (at.from < o.base or at.from > kept or kept < end) {
            o.clear();
            o.base = at.from;
            errdefer o.clear();
            try o.joinLocked(rows, at.from);
        }
        o.current = whole;
    }
};

/// The device's store behind a mutex, since the caller and the sync use it from two threads.
const Guarded = struct {
    inner: Store,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    fn store(g: *Guarded) Store {
        return .{
            .ctx = g,
            .append = append,
            .append_fenced = appendFenced,
            .read = read,
        };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) Store.Error!void {
        const g: *Guarded = @ptrCast(@alignCast(ctx.?));
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        return g.inner.append(g.inner.ctx, scope, expected, rows);
    }

    fn appendFenced(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
        fence: Store.Fence,
    ) Store.Error!void {
        const g: *Guarded = @ptrCast(@alignCast(ctx.?));
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        return g.inner.append_fenced.?(g.inner.ctx, scope, expected, rows, fence);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: Allocator,
    ) Store.Error![]const []const u8 {
        const g: *Guarded = @ptrCast(@alignCast(ctx.?));
        g.mutex.lockUncancelable(g.io);
        defer g.mutex.unlock(g.io);
        return g.inner.read(g.inner.ctx, scope, from, limit, arena);
    }
};

fn boot(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.boot.now(io).toMilliseconds()));
}
