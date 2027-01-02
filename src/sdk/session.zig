//! Sessions: one agent conversation on one engine. After the TypeScript package's `Session`
//! (`bindings/ts/src/Session.ts`), with `send`, `steer`, `replace`, `wait`, `get`, `cancel`,
//! `compact`, and `settings`. A request
//! sent while another runs waits in the engine's queue and starts after the requests before it,
//! or with `steer` goes into the running turn. TypeScript pushes
//! events to listeners while the event loop performs the engine's operations. Zig has no event
//! loop to borrow, so `next` performs the operations and returns each event as the engine
//! publishes it. `wait` does the same and drops the events. One thread makes every call to a
//! session. While `next` or `wait` runs there, another thread sends its commands through the
//! client's `inbox` or `Options.mailbox`: a direct `cancel` frees the request that `next` still
//! sends. Operations run one at a time, except
//! that the workspace's Bash commands of one batch run together on `host.drive.Calls`, as `zeptos`
//! runs them, while plugin tools run on the calling thread. A tool that `waits` runs on a task of its
//! own instead (`HostCalls`), where TypeScript and Swift run every tool beside the loop. A `cancel`
//! stops the commands and waiting tools of its request, and `close` stops every one.
//!
//! The workspace serves background Bash as `zeptos` does, through the same code in
//! `src/host/drive.zig`: notices of ended or stalled tasks go to the engine before each tool
//! answer, a hold waits until one was pushed or no background task is busy, and the end of each
//! request reaps what still runs. `next` blocks during a hold, as it does during a tool call,
//! so a hold lasts at most until the latest background limit. With an inbox, it serves the inbox
//! and renews the lease every 100 ms meanwhile, so a `cancel` sent there ends the request.
//!
//! With the client's `store`, the engine journals the session and each `store` operation appends
//! a row to `journal/<id>`: every `store` queued at once goes in one `append`, then each is
//! answered in order. With `eager_calls` and an inbox, a turn's first hooks answer before that append,
//! where the TypeScript and Swift hosts run them beside it and hold the answer until it lands
//! (`specs/006-journal/README.md`). Opening a session with the id of one in the store resumes it:
//! `get` can inspect the restored queue before the first `next` or command drives replay.
//!
//! With `max_depth`, the host and the model start agents, served by the same
//! `host.tree` as `zeptos exec --max-depth`. Each agent runs on a thread of its own, and a completion
//! goes to the session as a turn of its own once the running one ends, so `next` blocks while an
//! agent runs and returns null only once none does. With a store, the tree keeps its rows in
//! `tree/<id>` and each agent journals to `journal/<agent session>`, the rows the TypeScript
//! package writes, so a session opened again restores the tree as `zeptos exec --resume` does, from
//! either binding's rows. The agents append from their threads, so every store call of the
//! session takes one mutex. `history` pages the committed `log/<id>` rows. The host admits
//! named prompts in `child/<id>` before dispatch. A restart never dispatches an admission:
//! only the engine can resume work from its journal, as in `bindings/ts/src/Session.ts`.
const std = @import("std");
const engine = @import("engine");
const host = @import("host");
const sandbox = @import("sandbox");
const Client = @import("client.zig").Client;
const Provider = @import("provider.zig").Provider;
const catalog = @import("core").catalog;
const event_mod = @import("event.zig");
const pages = @import("history.zig");
const plugin = @import("plugin.zig");
const Store = @import("store.zig").Store;
const Tree = @import("tree.zig").Tree;
const Trajectory = @import("trajectory.zig").Trajectory;
const Voice = @import("voice.zig").Voice;
const files = @import("files.zig");
const inbox = @import("inbox.zig");
const hooks = @import("hooks.zig");

const Event = event_mod.Event;

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: *const Client,
    /// The session id, which the harness sends to the provider.
    id: []const u8,
    status: Status = .open,
    /// The engine's sink could not keep an event or an operation, so the session closes at its
    /// next call and returns `error.OutOfMemory`, as a refused journal append closes it. A
    /// session opened on the same store resumes the request.
    lost: bool = false,
    engine: *engine.Engine,
    net: host.net.Net,
    /// A subscription login authorizes the requests, so the engine shapes them for it.
    plan: bool = false,
    /// The id of the client's provider the session opened on.
    provider: []const u8 = "",
    /// Its index in the client's providers, and what the session runs on it.
    provider_at: u32 = 0,
    harness: Harness = .claude,
    /// The caller set the context window, so a model switch keeps it.
    window_set: bool = false,
    /// The provider and harness the session opened on, which its agents keep unless their
    /// creation names another provider.
    opened: Opened,
    /// What the agents on other providers take from them.
    places: Places = .{},
    workspace: ?host.workspace.Workspace,
    /// The session reads the rules and skills of the workspace and the user.
    rules: bool = false,
    /// Every harness of the session lists the same skills.
    shared_skills: bool = false,
    /// Request ids, results, and the environment facts. Grows by one entry per request.
    data: std.heap.ArenaAllocator,
    requests: std.StringArrayHashMapUnmanaged(Request) = .empty,
    running: ?[]const u8 = null,
    /// The last assistant message of the running request, the text its result answers.
    message: std.ArrayList(u8) = .empty,
    /// Operations the engine asked for, in order, each payload owned.
    ops: std.ArrayList(Op) = .empty,
    op_head: u32 = 0,
    /// The workspace calls that run, those of a batch together.
    calls: host.drive.Calls = .{},
    remote: host.drive.Remote = .{},
    host_calls: HostCalls = .{},
    /// The id of `hand` when it is a named one, borrowed from the client.
    selected: []const u8 = "",
    timers: host.drive.Timers = .{},
    /// The model call that crosses the network beside its journal record, or beside the inbox.
    model: host.drive.Model = .{},
    /// The engine's `hold` that waits for a background task's notice, answered from `next`'s loop
    /// so the inbox and the lease are served meanwhile, as during a tool call.
    held: ?u64 = null,
    /// Events the engine published and `next` has not returned, each owned.
    events: std.ArrayList([]u8) = .empty,
    event_head: u32 = 0,
    /// How many of `events` the log holds.
    event_logged: u32 = 0,
    /// The request of the log's last turn as the session opened, and the model that ran it.
    prior: Prior = .{},
    /// The event `next` returned last, and what parsing it allocated. Both live until the next
    /// call of `next`, `wait`, or `deinit`.
    current: ?[]u8 = null,
    scratch: std.heap.ArenaAllocator,
    /// The journal's scope in the client's store, `journal/<id>`, and how many rows it holds.
    scope: []const u8 = "",
    journal_rows: u32 = 0,
    /// The event log's scope, `log/<id>`, one wire event per row as the TypeScript package
    /// keeps it, and how many rows it holds. `next` appends each event it returns, except a live
    /// delta, which takes no seq.
    log_scope: []const u8 = "",
    log_rows: u32 = 0,
    /// The store refused a log row, so later events go unwritten.
    log_failed: bool = false,
    /// With a lease, the model the session opened on, the one it runs, and how many rows
    /// `model/<id>` holds. Its last row names the model that a switch chose, for the process that
    /// opens the session next.
    opened_model: []const u8 = "",
    kept_model: []const u8 = "",
    model_rows: u32 = 0,
    /// The agent tree, with `max_depth` above 0. Its children run on threads of their own.
    agents: ?*host.tree.Tree = null,
    /// The hand the calls run on, with the hand plugin, and what each call tells it.
    hand: ?*host.hand.Hand = null,
    /// Only the selected hand runs calls. The session owns each connection until close.
    attached: std.StringHashMapUnmanaged(*host.hand.Hand) = .empty,
    attach_mutex: std.Io.Mutex = .init,
    default_hand: ?[]const u8 = null,
    workdir: []const u8 = "",
    /// The agents' events since `next` last took them, from the agents' threads, each owned.
    child_mutex: std.Io.Mutex = .init,
    child_lost: std.atomic.Value(bool) = .init(false),
    child_events: std.ArrayList(ChildEvent) = .empty,
    publish_children: bool,
    on_history: ?HistoryListener,
    children: std.AutoHashMapUnmanaged(u32, *ChildState) = .empty,
    /// The agents' events `next` took and has not returned, each owned.
    child_ready: std.ArrayList(ChildEvent) = .empty,
    child_head: u32 = 0,
    hand_context: host.drive.HandContext = .{},
    host_context: [36]u8 = undefined,
    /// The session's lease and inbox in the store, with `inbox`.
    owner: ?inbox.Owner = null,
    /// The client's store behind `locked`'s mutex, null without one. The session and its agents
    /// reach the store only through it, since each agent appends from its own thread.
    store: ?Store = null,
    locked: Locked = undefined,
    /// The agent tree's log, `tree/<id>`, with a store and `max_depth`: one row per change of a
    /// node, as the TypeScript package keeps it, from which a session opened again restores
    /// the tree.
    tree_log: ?host.journal.Journal = null,
    /// The Code Mode cells, when the session runs Code Mode.
    cells: ?host.cell.Cells = null,
    /// The events `next` returned, folded, with the client's `plugins.trajectory`.
    folded: ?Trajectory = null,
    /// `Options.deadline_ms`, and whether `next` already asked the engine to yield for it.
    deadline_ms: ?i64 = null,
    mailbox: ?*inbox.Mailbox = null,
    yield_sent: bool = false,
    /// What a server's host reads of the session while `next` runs, also while a call lasts.
    pulse: ?Pulse = null,

    /// `next` runs `call` on its thread once `every_ms` passed since the last time. Needs `inbox`,
    /// whose waits end every 100 ms.
    pub const Pulse = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque) void,
        every_ms: u32,
        at: std.Io.Clock.Timestamp,

        /// Runs `call` now, and next `every_ms` from now.
        pub fn beat(p: *Pulse, io: std.Io) void {
            p.at = .fromNow(io, .{ .raw = .fromMilliseconds(p.every_ms), .clock = .awake });
            p.call(p.ctx);
        }

        fn due(p: *const Pulse, io: std.Io) bool {
            return std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, p.at);
        }
    };

    const Op = host.drive.Queue.Pending;
    const ChildEvent = struct { agent: u32, bytes: []u8 };

    const Prior = struct { id: []const u8 = "", model: []const u8 = "" };

    /// The calls of tools that wait (`plugin.Tool.waits`). Each runs on a task of its own, so `next`
    /// reads the inbox, renews the lease, and stops the call on a cancel meanwhile.
    const HostCalls = struct {
        /// In the order the engine asked for them. Past `host.drive.max_running`, one starts once
        /// another ends.
        jobs: std.ArrayList(*Job) = .empty,
        /// Set as each call ends.
        ended: std.Io.Event = .unset,

        const Job = struct {
            session: *Session,
            arena: std.heap.ArenaAllocator,
            id: u64,
            route: Client.Route,
            call: plugin.ToolCall,
            done: std.atomic.Value(bool) = .init(false),
            task: ?std.Io.Future(Ended) = null,

            const Ended = error{ OutOfMemory, Canceled }!plugin.Result;

            fn run(job: *Job) Ended {
                defer {
                    job.done.store(true, .release);
                    job.session.host_calls.ended.set(job.session.io);
                }
                return job.session.runPluginTool(job.route, job.call);
            }

            fn free(job: *Job) void {
                if (job.task) |*task| _ = task.cancel(job.session.io) catch {};
                job.arena.deinit();
                job.session.gpa.destroy(job);
            }
        };

        fn busy(self: *const HostCalls) bool {
            return self.jobs.items.len > 0;
        }

        /// Queues the call of operation `op`, which `payload` holds.
        fn start(self: *HostCalls, session: *Session, route: Client.Route, op: Op) Error!void {
            const job = try session.gpa.create(Job);
            job.* = .{
                .session = session,
                .arena = .init(session.gpa),
                .id = op.header.id,
                .route = route,
                .call = undefined,
            };
            errdefer job.free();
            const arena = job.arena.allocator();
            const request = try arena.dupe(u8, session.running orelse "");
            const payload = try arena.dupe(u8, op.payload);
            // `perform` read the same payload, so only memory can run out here.
            job.call = parseCall(arena, payload, request, session.id) catch
                return error.OutOfMemory;
            try self.jobs.append(session.gpa, job);
            self.launch();
        }

        fn launch(self: *HostCalls) void {
            for (self.jobs.items, 0..) |job, i| {
                if (i == host.drive.max_running) return;
                if (job.task != null) continue;
                const io = job.session.io;
                // Without a free thread, `async` runs the call here, as a tool that does not wait.
                job.task = io.concurrent(Job.run, .{job}) catch io.async(Job.run, .{job});
            }
        }

        /// Answers each call that ended. Returns whether one did.
        fn finishEnded(self: *HostCalls, session: *Session) Error!bool {
            var any = false;
            var i: u32 = 0;
            while (i < self.jobs.items.len) {
                const job = self.jobs.items[i];
                if (!job.done.load(.acquire)) {
                    i += 1;
                    continue;
                }
                any = true;
                defer self.stop(job.id);
                // Nobody canceled the task, so a tool that returns `Canceled` failed by itself.
                const result = job.task.?.await(session.io) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.Canceled => plugin.Result{ .text = @errorName(err), .is_error = true },
                };
                job.task = null;
                if (session.workspace) |*w| _ = try host.drive.pushNotices(session.engine, w);
                try session.engine.complete(job.id, @intFromBool(result.is_error), result.text);
            }
            return any;
        }

        /// Waits until a call ends or `until` passes.
        fn wait(self: *HostCalls, io: std.Io, until: ?std.Io.Clock.Timestamp) void {
            std.debug.assert(self.busy());
            self.ended.reset();
            for (self.jobs.items) |job| if (job.done.load(.acquire)) return;
            const timeout: std.Io.Timeout = if (until) |t| .{ .deadline = t } else .none;
            self.ended.waitTimeout(io, timeout) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => io.recancel(),
            };
        }

        /// Stops the call of operation `id`, if one runs, and returns once its tool did.
        fn stop(self: *HostCalls, id: u64) void {
            for (self.jobs.items, 0..) |job, i| {
                if (job.id != id) continue;
                _ = self.jobs.orderedRemove(i);
                if (!self.busy()) self.jobs.clearAndFree(job.session.gpa);
                job.free();
                return self.launch();
            }
        }

        fn stopAll(self: *HostCalls) void {
            // From the last, so no call that waits for room starts.
            while (self.jobs.pop()) |job| {
                if (!self.busy()) self.jobs.clearAndFree(job.session.gpa);
                job.free();
            }
        }
    };

    /// A store whose calls take one mutex, and the same store as the host tree's journals see it.
    const Locked = struct {
        inner: Store,
        tree_count: ?u32 = null,
        fence: ?Store.Fence = null,
        rejected: std.atomic.Value(bool) = .init(false),
        gpa: std.mem.Allocator,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        /// When the lease's margin passes, on the owner's clock, while a call that the lease fences
        /// runs. A store call that lasts longer than that ends without an answer.
        until: std.atomic.Value(u64) = .init(unbounded),
        /// The `until` that ended a store call, after which each other call fails at once.
        cut: std.atomic.Value(u64) = .init(unbounded),
        /// How long a call may take that starts past `until`, as after a machine slept.
        grace_ms: u32 = 0,

        const unbounded = std.math.maxInt(u64);

        /// Whether a store call outlasted the term that still stands.
        fn silent(self: *const Locked) bool {
            const cut = self.cut.load(.acquire);
            return cut != unbounded and cut == self.until.load(.acquire);
        }

        /// Calls the store, and gives up once the lease's margin passes, as its owner must stop
        /// what runs before another process may take the lease. The row may land all the same.
        fn call(
            self: *Locked,
            comptime function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            const until = self.until.load(.acquire);
            if (until == unbounded) return @call(.auto, function, args);
            if (self.silent()) return error.Unavailable;
            const now = inbox.monotonic(self.io);
            const left = if (now < until) until - now else self.grace_ms;
            return host.login.within(self.io, left, function, args) orelse {
                self.cut.store(until, .release);
                return error.Unavailable;
            };
        }

        fn store(self: *Locked) Store {
            return .{ .ctx = self, .append = lockedAppend, .read = read };
        }

        fn lockedAppend(
            ctx: ?*anyopaque,
            scope: []const u8,
            expected: u32,
            rows: []const []const u8,
        ) Store.Error!void {
            const self: *Locked = @ptrCast(@alignCast(ctx.?));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.fence) |guard| if (!std.mem.eql(u8, scope, guard.scope)) {
                if (self.rejected.load(.acquire)) return error.Conflict;
                self.call(sendFenced, .{ self.inner, scope, expected, rows, guard }) catch |err| {
                    if (err == error.Conflict) self.rejected.store(true, .release);
                    return err;
                };
                return;
            };
            return self.call(sendRows, .{ self.inner, scope, expected, rows });
        }

        fn sendFenced(
            inner: Store,
            scope: []const u8,
            expected: u32,
            rows: []const []const u8,
            guard: Store.Fence,
        ) Store.Error!void {
            return inner.append_fenced.?(inner.ctx, scope, expected, rows, guard);
        }

        fn sendRows(
            inner: Store,
            scope: []const u8,
            expected: u32,
            rows: []const []const u8,
        ) Store.Error!void {
            return inner.append(inner.ctx, scope, expected, rows);
        }

        fn readRows(
            inner: Store,
            scope: []const u8,
            from: u32,
            limit: u32,
            arena: std.mem.Allocator,
        ) Store.Error![]const []const u8 {
            return inner.read(inner.ctx, scope, from, limit, arena);
        }

        fn read(
            ctx: ?*anyopaque,
            scope: []const u8,
            from: u32,
            limit: u32,
            arena: std.mem.Allocator,
        ) Store.Error![]const []const u8 {
            const self: *Locked = @ptrCast(@alignCast(ctx.?));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.call(readRows, .{ self.inner, scope, from, limit, arena });
        }

        /// The store as the agent tree's journals use it. A child's `journal/<session>` holds each
        /// record in base64, as the session's journal does, and `tree/<id>` holds the tree's JSON
        /// rows as they are, the rows the TypeScript package writes to both.
        fn journal(self: *Locked) host.journal.Store {
            return .{ .ctx = self, .append = journalAppend, .load = journalLoad };
        }

        fn journalAppend(
            ctx: ?*anyopaque,
            scope: []const u8,
            expected: u32,
            entries: []const []const u8,
        ) bool {
            const self: *Locked = @ptrCast(@alignCast(ctx.?));
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const rows = if (std.mem.startsWith(u8, scope, "journal/")) rows: {
                const encoder = std.base64.standard.Encoder;
                const rows = arena.allocator().alloc([]const u8, entries.len) catch return false;
                for (rows, entries) |*row, entry| row.* = encoder.encode(
                    arena.allocator().alloc(u8, encoder.calcSize(entry.len)) catch return false,
                    entry,
                );
                break :rows rows;
            } else entries;
            lockedAppend(self, scope, expected, rows) catch return false;
            return true;
        }

        fn journalLoad(
            ctx: ?*anyopaque,
            scope: []const u8,
            gpa: std.mem.Allocator,
            entries: *std.ArrayList([]u8),
        ) bool {
            const self: *Locked = @ptrCast(@alignCast(ctx.?));
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const rows = rows: {
                if (std.mem.startsWith(u8, scope, "tree/")) {
                    if (self.inner.tree_snapshot) |load| {
                        const snapshot = load(self.inner.ctx, scope, arena.allocator()) catch return false;
                        if (snapshot) |s| {
                            self.tree_count = s.count;
                            break :rows s.rows;
                        }
                    }
                }
                break :rows readAll(self.store(), scope, arena.allocator()) catch return false;
            };
            const decode = std.mem.startsWith(u8, scope, "journal/");
            const first = entries.items.len;
            for (rows) |row| {
                const entry = (if (decode) decoded: {
                    const decoder = std.base64.standard.Decoder;
                    const bytes = gpa.alloc(
                        u8,
                        decoder.calcSizeForSlice(row) catch break :decoded null,
                    ) catch break :decoded null;
                    decoder.decode(bytes, row) catch {
                        gpa.free(bytes);
                        break :decoded null;
                    };
                    break :decoded bytes;
                } else gpa.dupe(u8, row) catch null) orelse {
                    for (entries.items[first..]) |e| gpa.free(e);
                    entries.shrinkRetainingCapacity(first);
                    return false;
                };
                entries.append(gpa, entry) catch {
                    gpa.free(entry);
                    for (entries.items[first..]) |e| gpa.free(e);
                    entries.shrinkRetainingCapacity(first);
                    return false;
                };
            }
            return true;
        }
    };

    /// What the engine sends the model, picked with `Options.harness`.
    pub const Harness = engine.Harness;

    /// A session's lifecycle: open from `open` until `close`.
    pub const Status = enum { open, closed };

    /// A prompt sent to the session, and how it ended. Its slices live as long as the session.
    pub const Request = struct {
        /// The id the request was sent with.
        id: []const u8,
        status: RequestStatus,
        /// How the request ended, once it did.
        result: ?Result = null,
        /// The request ended `cancelled` because its prompt went into the running turn. The
        /// TypeScript package carries it as `result.steered`, since its `Result` is an object.
        steered: bool = false,
    };

    pub const RequestStatus = enum {
        /// Kept on this device, on a session from `Client.share`, and not yet in its log.
        pending,
        queued,
        running,
        completed,
        cancelled,
        failed,

        /// The request has not ended.
        fn open(status: RequestStatus) bool {
            return status == .pending or status == .queued or status == .running;
        }
    };

    /// What `steer` did.
    pub const SteerResult = enum {
        /// The prompt went into the running turn, now or before.
        steered,
        /// The request is not queued.
        not_queued,
        /// No running turn takes steers, so the request stays queued.
        not_running,
        /// The running turn holds 64 unread steers, so the request stays queued.
        queue_full,
    };

    pub const Result = union(enum) {
        /// What the request answered: the text of its last assistant message, and its
        /// structured output as JSON when the session asked for one and the model gave it.
        ok: struct {
            message: []const u8,
            model: []const u8,
            usage: event_mod.Usage,
            output: ?[]const u8 = null,
        },
        /// Why the request failed or was cancelled.
        err: []const u8,
    };

    /// Context compaction.
    pub const Compaction = struct {
        /// The context window, in tokens. The `claude` harness compacts once a request's estimate
        /// reaches it less 33,000 tokens, the `codex` and `gemini` harnesses at 90% of it, and
        /// the `generic` and `grok` harnesses at 80%. Null keeps the window the provider lists for
        /// the model or the Claude model's, and none for other models.
        window_tokens: ?u64 = null,
    };

    pub const CompactResult = enum {
        compacted,
        /// A request is queued or running, so nothing was compacted.
        busy,
    };

    pub const Options = struct {
        /// Context compaction. Null keeps the client's.
        compaction: ?Compaction = null,
        /// Default hand id, required with multiple hands. Children keep their spawning turn's hand.
        hand: ?[]const u8 = null,
        /// The session id. Null makes a random one.
        id: ?[]const u8 = null,
        /// The model the agent runs. Null keeps the engine's, `claude-opus-5-5`.
        model: ?[]const u8 = null,
        /// `claude` sends Claude Code's prompt and tools, `plain` the prompt alone, `codex`
        /// Codex CLI's prompt and tools as Responses requests, for `providers.openai`,
        /// `generic` Codex CLI's prompt and tools as Chat Completions requests, for
        /// `providers.openaiCompatible`, and `gemini` zeptos's own prompt and shell tool as
        /// Interactions requests, for `providers.google`. Null takes the harness the provider
        /// names for the model, such as `generic` on `providers.groq` and `codex` on
        /// `providers.openai`. `grok` sends zeptos's own prompt and tools as xAI Responses
        /// requests, and is the default of `providers.xai`. It calls its tools directly and offers
        /// no hand or background task.
        harness: ?Harness = null,
        /// The system prompt in place of the harness's: Claude Code's on `claude`, Codex CLI's
        /// base prompt on `codex` and `generic`, and zeptos's own on `grok` and `gemini`. The harness keeps
        /// its wire format, Code Mode texts, and summary prompt. A Claude subscription refuses
        /// it, since it expects Claude Code's prompt. Null keeps the harness's. TypeScript's
        /// `system` is the same.
        system: ?[]const u8 = null,
        /// The most tokens one model response may hold. Null keeps the engine's, 32,768.
        max_tokens: ?u32 = null,
        /// The reasoning effort the model spends, as Claude Code's `--effort` and Codex CLI's
        /// `model_reasoning_effort` set it: `output_config.effort` on the claude harness,
        /// `reasoning.effort` on codex, and `reasoning_effort` on generic, so the provider decides
        /// which levels a model takes. Agents the model starts use it unless it names another.
        /// Null keeps each harness's default for the model, and on generic the provider's.
        /// TypeScript's `effort` option is the same.
        effort: ?Effort = null,
        /// A JSON Schema, as JSON, that each request's answer follows, as Claude Code's
        /// `--json-schema` and Codex CLI's `--output-schema` ask for one. The claude harness offers
        /// it as the `StructuredOutput` tool and checks each call, and the codex harness sends it
        /// as the strict `text.format`. The answer arrives as `output` in each request's result.
        /// TypeScript's `outputSchema` option is the same.
        output_schema: ?[]const u8 = null,
        /// How the model calls its tools, as `zeptos exec --orchestration`. `code_mode` offers `exec`
        /// and `wait`, and the model calls each tool from a JavaScript cell in a Zembed sandbox
        /// as `tools.<name>(input)`, plugin tools included. `direct` offers each tool itself.
        /// Null takes Code Mode where it runs: the claude or codex harness with the workspace
        /// plugin or the default codeMode plugin, else direct calls. Asked for by the client's
        /// codeMode plugin or here without a workspace, its cells call only the plugin tools.
        /// With `max_depth`, every agent runs Code Mode in cells of its own and calls the agent
        /// tools from its cells. TypeScript's `orchestration` option is the same.
        orchestration: ?Orchestration = null,
        /// The id of the provider that serves the model. Null picks the client's first.
        provider: ?[]const u8 = null,
        /// How many levels deep the host and the model may start agents. Each
        /// agent is a session of its own, on a thread of its own, running the workspace's tools
        /// in the same root, on its parent's harness and provider unless `Children.create`
        /// names another provider. A plain agent gets only the agent tools. 0 offers none, as the
        /// TypeScript package's default.
        max_depth: u8 = 0,
        /// The resident agent limit, from 1 to 100,000. Idle and closed host threads retain
        /// their ids without counting against this limit. The directory holds up to 100,000 ids.
        max_agents: u32 = 255,
        /// The most agent sessions that drive at once, each on a thread, not counting those
        /// blocked in `interrupt_agent`. The rest wait their turn in arrival order.
        max_drives: u32 = 64,
        /// Who may interrupt, close, delegate to, or set the budget of whom, by kinship.
        /// The default admits strict ancestors only. A rule never admits a node itself or
        /// one of its ancestors. TypeScript's `policy` option takes the same rules.
        policy: Tree.Policy = .{},
        /// The agent tools also address by kinship: `send_agent_message` takes `"parent"`, and
        /// `list_agents` takes a `relation` of `up` and `down` steps, as `Tree.relation` counts
        /// them. Off, they take neither. TypeScript's `relativeAddressing` option is the same.
        relative_addressing: bool = false,
        /// Labels that the model may give an agent it starts, as `label` in `spawn_agent`. Say in
        /// `system` what each one means. `Tree.Node.label` returns it. At most 16, each of 1 to 64
        /// bytes. TypeScript's `agentLabels` option is the same.
        agent_labels: []const []const u8 = &.{},
        /// Stable resource and API version for recovery, for example `room/42/v1`.
        resource_id: ?[]const u8 = null,
        /// `next` also returns every event of every agent's engine, as it publishes them, each
        /// with `agent` set to the agent's id. TypeScript's `child` listeners receive the same.
        child_events: bool = false,
        /// Each call a Code Mode cell makes also sends `tool_call` and `tool_result`, with its
        /// `exec` call's id as `parent_call_id`, for the session and its agents. False reports a
        /// cell as one `exec` call. TypeScript's `nestedEvents` option is the same.
        nested_events: bool = true,
        /// Reports committed rows on the session thread, including rows drained at close.
        on_history: ?HistoryListener = null,
        /// Hold the session's lease in the client's store, and run the messages that
        /// `inbox.send` queues from any process sharing the store, as `zeptos exec` serves `zeptos send`.
        /// `next` and `wait` serve them and renew the lease, and the session closes once another
        /// process takes it. Null holds it whenever the client has a `store`, so two processes
        /// never run one session at once. True needs the client's `store`.
        inbox: ?bool = null,
        /// How long the lease lasts unless `next` or `wait` renews it, in ms.
        lease_ms: u32 = inbox.default_lease_ms,
        /// A Unix time in ms. Once `next` or `wait` runs past it, the session yields as `yield`
        /// does: the running request stops at its next safe point and the session closes. Needs
        /// the client's `store`, and no `max_depth`. TypeScript's `deadline` option is the same.
        deadline_ms: ?i64 = null,
        /// Commands that another thread of this process sends the session. `next` runs them.
        /// Borrowed, and needs `inbox`. TypeScript has one thread and needs none.
        mailbox: ?*inbox.Mailbox = null,
    };

    /// How the model calls its tools.
    pub const Orchestration = enum { code_mode, direct };

    /// A reasoning effort level.
    pub const Effort = enum { high, low, max, medium, minimal, none, xhigh };

    pub const OpenError = engine.Error || error{
        /// The client has no providers.
        NoProvider,
        /// `provider` names no provider of the client.
        UnknownProvider,
        /// The provider serves many models, and `model` names none.
        NoModel,
        /// The provider does not serve the protocol `harness` speaks.
        HarnessUnavailable,
        /// The workspace root cannot be resolved.
        InvalidRoot,
        /// The client's store cannot be read.
        StoreUnavailable,
        /// `max_depth` is above 0 without the workspace plugin.
        AgentsUnavailable,
        /// The provider's `plan` names no login this build reads.
        NoLogin,
        /// The session cannot use a hand, or the default id is missing or unknown.
        HandUnavailable,
        /// Code Mode is asked for, by `orchestration` or a client's codeMode plugin, without the
        /// claude or codex harness.
        CodeModeUnavailable,
        /// With `inbox`, another process holds the session's lease. Send to it with
        /// `inbox.send`.
        LeaseHeld,
    } || HandError;

    /// Why the hand plugin's hand could not be attached, as `host.hand` names it.
    pub const HandError = error{
        InvalidUrl,
        InvalidHeader,
        ConnectFailed,
        Refused,
        Dropped,
        BadFrame,
        TimedOut,
        Canceled,
    };

    pub const Error = engine.Error || error{
        /// The client has no hand with this id.
        HandUnavailable,
        /// The session is closed.
        Closed,
        /// The session has no request with the id.
        RequestNotFound,
        /// The engine published bytes that are not one of its events.
        InvalidEvent,
        /// The summary call of `compact` failed or was cancelled. History is as it was.
        CompactionFailed,
        /// The session has no agent with the id.
        UnknownChild,
        /// The agent takes no more prompts, such as a closed one.
        ChildRefused,
        /// `provider` names no provider of the client.
        UnknownProvider,
        /// The provider does not serve the model on a harness of this build.
        HarnessUnavailable,
        /// With `inbox`, the client's store cannot be read or written.
        StoreUnavailable,
    };

    fn attach(
        self: *Session,
        target: plugin.Hand,
    ) (HandError || error{OutOfMemory})!*host.hand.Hand {
        const address: ?host.hand.Address = if (target.url) |url| .{
            .url = url,
            .token = target.token,
            .headers = target.headers,
            .ca_file = target.ca_file,
        } else null;
        const h = if (target.workspace) |workspace|
            host.hand.Hand.lazy(
                self.gpa,
                self.io,
                .{
                    .address = address,
                    .command = target.command,
                    .environ = self.client.options.environ_map,
                    .idle_ms = target.idle_ms,
                    .workspace = workspace,
                },
            )
        else if (target.command) |line|
            host.hand.Hand.spawn(
                self.gpa,
                self.io,
                line,
                self.client.options.environ_map,
                host.hand.handshake_ms,
            )
        else
            host.hand.Hand.dial(
                self.gpa,
                self.io,
                address orelse return error.InvalidUrl,
                host.hand.handshake_ms,
            );
        const attached = h catch |err| return switch (err) {
            error.NotDispatched, error.Backlog => error.Dropped,
            else => |e| e,
        };
        attached.allowed_tools = target.allowed_tools;
        return attached;
    }

    /// The hand of the agent whose session, or whose ancestor's below the root, is `agent`. Null
    /// is the root. The shell sets the name that the command reads.
    fn attachFor(
        self: *Session,
        target: plugin.Hand,
        agent: ?*const [32]u8,
    ) (HandError || error{OutOfMemory})!*host.hand.Hand {
        std.debug.assert(target.scope == .isolate);
        const name = "ZEPTOS_AGENT_SESSION";
        const line = if (agent) |id|
            try self.gpa.print("export {s}={s}\n{s}", .{ name, id, target.command.? })
        else
            try self.gpa.print("unset {s}\n{s}", .{ name, target.command.? });
        defer self.gpa.free(line);
        var own = target;
        own.command = line;
        return self.attach(own);
    }

    /// Runs on an agent's drive thread. A parked hand touches no state of the session.
    fn agentHand(ctx: *anyopaque, agent: *const [32]u8) error{OutOfMemory}!?*host.hand.Hand {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const target = self.client.workspace.?.workspace.?.hand.?;
        return self.attachFor(target, agent) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// What an agent's window and price are read from.
    const Opened = struct {
        provider: *const Provider,
        harness: Harness,
        /// The caller set the window, which every agent keeps.
        window_set: bool,

        fn known(ctx: *const anyopaque, model: []const u8) host.tree.Known {
            const self: *const Opened = @ptrCast(@alignCast(ctx));
            const target = Target.of(self.provider, model, self.harness) catch return .{};
            return .{
                .window = if (self.window_set) 0 else target.context_window,
                .price = self.provider.price(model),
            };
        }
    };

    /// What agents on other providers than the session's take from them. The session's caller, or
    /// the drive thread of the agent that starts one, adds a place before an agent needs it.
    const Places = struct {
        mutex: std.Io.Mutex = .init,
        list: std.ArrayList(*Place) = .empty,
        /// The settings an agent on another provider shares with the session.
        options: Options = .{},
        facts: ?host.environment.Environment = null,
    };

    /// One provider on one harness.
    const Place = struct {
        id: []const u8,
        opened: Opened,
        profile: host.tree.Profile,
    };

    /// Where `Children.create` puts a child on provider `id`, whose place it adds.
    fn placementOf(
        self: *Session,
        id: []const u8,
        model: ?[]const u8,
    ) Error!host.tree.Tree.Placement {
        const root = self.opened.harness;
        const provider = for (self.client.options.providers) |*p| {
            if (std.mem.eql(u8, p.id, id)) break p;
        } else return error.UnknownProvider;
        if (provider == self.opened.provider) return .{ .id = "", .harness = treeHarness(root) };
        // Without a model the child has to stay on its parent's provider, which the tree checks.
        const named = model orelse return .{ .id = id, .harness = treeHarness(root) };
        const harness = try self.agentHarness(provider, named);
        try self.addPlace(id, named, harness);
        return .{ .id = id, .harness = treeHarness(harness) };
    }

    /// The harness that runs an agent on `model` of a provider other than the session's, or why
    /// none does.
    fn agentHarness(
        self: *const Session,
        provider: *const Provider,
        model: []const u8,
    ) error{ HandUnavailable, HarnessUnavailable, InvalidCommand }!Harness {
        const target = Target.of(provider, model, null) catch return error.HarnessUnavailable;
        const served = switch (target.harness) {
            inline else => |harness| comptime engine.serves(harness),
        };
        if (!served) return error.HarnessUnavailable;
        const hands = self.hand != null or self.default_hand != null;
        if (hands and target.harness == .plain) return error.HandUnavailable;
        // A Claude subscription expects Claude Code's prompt.
        if (provider.plan != null and target.harness == .claude and
            self.places.options.system != null) return error.InvalidCommand;
        return target.harness;
    }

    /// A provider that `spawn_agent` lists, as `agent_providers` in the engine's settings.
    const AgentProvider = struct { id: []const u8, models: []const []const u8 };

    /// The providers that agents on `own`, which runs `harness`, may start agents on, `own` first,
    /// in `arena`. Empty without another one, so a session on one provider sends what it always
    /// did.
    fn agentProviders(
        self: *const Session,
        arena: std.mem.Allocator,
        own: *const Provider,
        harness: Harness,
    ) error{OutOfMemory}![]const AgentProvider {
        var list: std.ArrayList(AgentProvider) = .empty;
        try list.append(arena, .{ .id = own.id, .models = try self.agentModels(arena, own, harness) });
        for (self.client.options.providers) |*p| {
            if (std.mem.eql(u8, p.id, own.id)) continue;
            // The session's provider keeps its harness for every agent that comes back to it.
            const on: ?Harness = if (p == self.opened.provider) self.opened.harness else null;
            const models = try self.agentModels(arena, p, on);
            // A provider that lists no models is there when its default harness runs agents.
            const unlisted = models.len == 0 and (try p.models(arena)).len == 0;
            if (on == null and models.len == 0 and
                (!unlisted or std.meta.isError(self.agentHarness(p, "")))) continue;
            try list.append(arena, .{ .id = p.id, .models = models });
        }
        return if (list.items.len > 1) list.items else &.{};
    }

    /// The models that `provider` lists and agents can run, on `harness` when it is given.
    fn agentModels(
        self: *const Session,
        arena: std.mem.Allocator,
        provider: *const Provider,
        harness: ?Harness,
    ) error{OutOfMemory}![]const []const u8 {
        var kept: std.ArrayList([]const u8) = .empty;
        for (try provider.models(arena)) |model| {
            const runs = if (harness) |h| same: {
                const target = Target.of(provider, model, null) catch break :same false;
                // Without a definition the provider serves every model on the caller's harness.
                break :same provider.definition == null or
                    protocolOf(target.harness) == protocolOf(h);
            } else !std.meta.isError(self.agentHarness(provider, model));
            if (runs) try kept.append(arena, model);
        }
        return kept.items;
    }

    fn protocolOf(harness: Harness) catalog.Protocol {
        return switch (harness) {
            inline else => |named| @field(catalog.Harness, @tagName(named)).protocol(),
        };
    }

    /// Places the child of a `spawn_agent` call of an agent on provider `own`, empty for the
    /// session's. Runs on the caller's drive thread.
    fn placeChild(
        ctx: *anyopaque,
        own: []const u8,
        named: host.tree.Tree.Named,
    ) error{OutOfMemory}!host.tree.Tree.Place {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const from = if (own.len == 0) self.opened.provider.id else own;
        const providers = self.client.options.providers;
        const id = named.provider orelse {
            const model = named.model orelse return .parent;
            for (providers) |*p| if (std.mem.eql(u8, p.id, from) and p.lists(model)) return .parent;
            for (providers) |*p| if (!std.mem.eql(u8, p.id, from) and p.lists(model)) {
                const runs = p == self.opened.provider or
                    !std.meta.isError(self.agentHarness(p, model));
                if (runs) return .{ .elsewhere = p.id };
            };
            return .parent;
        };
        if (std.mem.eql(u8, id, from)) return .parent;
        const provider = for (providers) |*p| {
            if (std.mem.eql(u8, p.id, id)) break p;
        } else return .unknown;
        const model = named.model orelse return .no_model;
        const place = self.placementOf(provider.id, model) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .unserved,
        };
        return .{ .other = place };
    }

    fn treeHarness(harness: Harness) @FieldType(host.tree.Profile, "harness") {
        return switch (harness) {
            inline else => |named| @field(
                @FieldType(host.tree.Profile, "harness"),
                @tagName(named),
            ),
        };
    }

    /// Adds what an agent on provider `id` and `harness` takes from it, once. A provider that the
    /// client no longer has refuses every request, so an agent that a store restored on it ends
    /// its turn with that error and goes on once a client has the provider again.
    fn addPlace(
        self: *Session,
        id: []const u8,
        model: []const u8,
        harness: Harness,
    ) error{OutOfMemory}!void {
        std.debug.assert(id.len > 0);
        // An agent's drive thread adds the place of the agent it starts.
        self.places.mutex.lockUncancelable(self.io);
        defer self.places.mutex.unlock(self.io);
        for (self.places.list.items) |place|
            if (place.opened.harness == harness and std.mem.eql(u8, place.id, id)) return;
        const data = self.data.allocator();
        const providers = self.client.options.providers;
        const at: ?usize = for (providers, 0..) |p, i| {
            if (std.mem.eql(u8, p.id, id)) break i;
        } else null;
        const name = try data.dupe(u8, id);
        const provider: *const Provider = if (at) |i| &providers[i] else missing: {
            const message = try data.print(
                "The client has no provider named {s}, which this agent runs on.",
                .{id},
            );
            const answer = try data.create(Missing);
            answer.* = .{ .gpa = self.gpa, .refusal = try std.json.Stringify.valueAlloc(data, .{
                .type = "error",
                .@"error" = .{ .type = "invalid_request_error", .message = message },
            }, .{}) };
            const missing = try data.create(Provider);
            missing.* = .{
                .id = name,
                .base_url = "missing://provider",
                .api_key = "",
                .transport = .{ .ctx = answer, .request = Missing.request },
            };
            break :missing missing;
        };
        // A provider may have stopped serving the harness, which its own answer then says.
        const target = Target.of(provider, model, harness) catch Target{
            .net = .{ .base_url = provider.base_url, .api_key = provider.api_key },
            .harness = harness,
        };
        const limiter = provider.limiter orelse if (at) |i| &self.client.limiters[i] else held: {
            const own = try data.create(host.net.Limiter);
            own.* = .{};
            break :held own;
        };
        var options = self.places.options;
        options.harness = harness;
        const code = harness == .claude or harness == .codex;
        const place = try data.create(Place);
        place.* = .{
            .id = name,
            .opened = .{ .provider = provider, .harness = harness, .window_set = false },
            .profile = .{
                .provider = target.net,
                .login = loginOf(provider),
                .limiter = limiter,
                .harness = treeHarness(harness),
                .settings = try self.agentSettings(try self.sharedSettings(
                    options,
                    self.places.facts.?,
                    .{
                        .provider = try identityOf(data, provider.*),
                        .plan = provider.plan != null,
                        .code_mode = self.cells != null and code,
                        .agents = try self.agentProviders(data, provider, harness),
                    },
                )),
                .models = .{ .ctx = &place.opened, .of = Opened.known },
            },
        };
        try self.places.list.append(data, place);
    }

    fn profileOf(
        ctx: *anyopaque,
        id: []const u8,
        harness: @FieldType(host.tree.Profile, "harness"),
    ) error{OutOfMemory}!*const host.tree.Profile {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.places.mutex.lockUncancelable(self.io);
        defer self.places.mutex.unlock(self.io);
        for (self.places.list.items) |place|
            if (place.profile.harness == harness and std.mem.eql(u8, place.id, id))
                return &place.profile;
        // `placementOf` and the restore add every place before an agent runs on it.
        unreachable;
    }

    /// Answers each request to a provider that the client no longer has.
    const Missing = struct {
        gpa: std.mem.Allocator,
        refusal: []const u8,

        const Body = struct {
            gpa: std.mem.Allocator,
            reader: std.Io.Reader,

            fn close(ctx: ?*anyopaque) void {
                const body: *Body = @ptrCast(@alignCast(ctx.?));
                body.gpa.destroy(body);
            }
        };

        fn request(
            ctx: ?*anyopaque,
            _: host.net.Transport.Request,
        ) host.net.Transport.Error!host.net.Transport.Response {
            const missing: *Missing = @ptrCast(@alignCast(ctx.?));
            const body = missing.gpa.create(Body) catch return error.RequestFailed;
            body.* = .{ .gpa = missing.gpa, .reader = .fixed(missing.refusal) };
            return .{ .status = 400, .body = &body.reader, .ctx = body, .close = Body.close };
        }
    };

    fn loginOf(provider: *const Provider) ?host.login.Source {
        const plan = provider.plan orelse return null;
        return .{
            .home = plan.home,
            .name = if (plan.kind == .claude) "claude.json" else "chatgpt.json",
            .issuer = if (plan.kind == .claude) host.login.claude else host.login.chatgpt,
        };
    }

    /// Where a session sends a model's requests, and the harness that writes them.
    const Target = struct {
        net: host.net.Provider,
        harness: Harness,
        /// The model's window in tokens, or 0 when the provider does not say.
        context_window: u32 = 0,

        /// A provider that `Provider.define` made picks by its model, which it therefore needs.
        fn of(
            provider: *const Provider,
            model: ?[]const u8,
            harness: ?Harness,
        ) error{ NoModel, HarnessUnavailable }!Target {
            var target: Target = .{
                .net = .{
                    .base_url = provider.base_url,
                    .api_key = provider.api_key,
                    .bearer = provider.bearer,
                    .key_header = provider.key_header,
                    .transport = provider.transport,
                },
                .harness = harness orelse switch (provider.harness) {
                    inline else => |named| @field(Harness, @tagName(named)),
                },
            };
            if (provider.definition == null) return target;
            const wanted: ?catalog.Harness = if (harness) |h| switch (h) {
                inline else => |named| @field(catalog.Harness, @tagName(named)),
            } else null;
            const route = provider.route(
                model orelse return error.NoModel,
                wanted,
            ) orelse return error.HarnessUnavailable;
            target.net.base_url = route.base_url;
            target.net.base_path = route.path;
            target.net.bearer = route.harness.protocol().bearer();
            target.net.key_header = route.harness.protocol().keyHeader();
            target.context_window = route.context_window;
            target.harness = switch (route.harness) {
                inline else => |named| @field(Harness, @tagName(named)),
            };
            return target;
        }
    };

    /// Opens a session of `client` on its own engine. Its slices are copied.
    pub fn open(client: *const Client, given: Options) OpenError!*Session {
        const gpa = client.gpa;
        const io = client.io;
        const providers = client.options.providers;
        if (providers.len == 0) return error.NoProvider;
        const at = if (given.provider) |id| (for (providers, 0..) |p, i| {
            if (std.mem.eql(u8, p.id, id)) break i;
        } else return error.UnknownProvider) else 0;
        const provider = providers[at];
        const runs = try Target.of(&provider, given.model, given.harness);
        var options = given;
        options.harness = runs.harness;
        // A window the caller set stays through a model switch.
        const window_set = if (given.compaction orelse client.options.compaction) |c|
            c.window_tokens != null
        else
            false;
        if (client.picks() and (options.deadline_ms != null or
            (client.hands.count() > 1 and options.hand == null))) return error.HandUnavailable;
        if (options.hand != null and !client.picks()) return error.HandUnavailable;
        const workspace = if (options.hand) |id|
            client.hands.get(id) orelse return error.HandUnavailable
        else if (client.workspace) |p| p.workspace else null;
        if (options.max_depth > 0 and client.workspace == null) return error.AgentsUnavailable;
        if (options.max_agents == 0 or options.max_agents > 100_000 or
            options.max_drives == 0) return error.InvalidCommand;
        const leased = options.inbox orelse (client.options.store != null);
        if (leased and (client.options.store == null or
            options.lease_ms < 3)) return error.InvalidCommand;
        if (options.mailbox != null and !leased) return error.InvalidCommand;
        // A yield needs the journal, and an agent tree holds state outside it.
        if (options.deadline_ms != null and (client.options.store == null or
            options.max_depth > 0)) return error.InvalidCommand;
        // The sandbox's files are checked even when Code Mode is only the default, as the
        // TypeScript package's `Session.create` refuses them with `InvalidOptionError`.
        if (client.sandbox) |s| {
            if (s.files.len > plugin.Sandbox.max_files) return error.InvalidCommand;
            if (try sandbox.refused(gpa, s.files) != null) return error.InvalidCommand;
        }
        const hand_target: ?plugin.Hand = if (workspace) |w| w.hand else null;
        // The plain harness has no tools for a hand to run. The hand's frames live beside the codex
        // family.
        if (hand_target != null and (!engine.serves(.codex) or options.harness == .plain))
            return error.HandUnavailable;
        // Code Mode runs on the codex and claude harnesses, as in `zeptos`, and its cells call the
        // plugin tools as nested tools.
        const code_harness = (options.harness == .codex and engine.serves(
            .codex,
        )) or (options.harness == .claude and engine.serves(.claude));
        // The default codeMode plugin runs Code Mode without a workspace too, and never refuses.
        const code_fits = code_harness and
            (client.workspace != null or client.code_mode == .default);
        const orchestration = options.orchestration orelse
            if (client.code_mode == .requested) Orchestration.code_mode else null;
        // One place for every turn's cells, whichever hand it selects.
        const on_hand = hand_target != null and hand_target.?.cells == .hand;
        if (client.picks()) {
            var named = client.hands.valueIterator();
            while (named.next()) |w| if ((w.hand.?.cells == .hand) != on_hand)
                return error.HandUnavailable;
        }
        if (on_hand) if (client.sandbox) |s| if (s.files.len > 0 or s.image != null)
            return error.HandUnavailable;
        // Asked for, Code Mode runs without a workspace too, and its cells call the plugin tools.
        if (orchestration == .code_mode and !code_harness) return error.CodeModeUnavailable;
        // Code Mode is the default wherever it runs, as in `zeptos exec`. Without a sandbox plugin,
        // the cells run in a sandbox with the default limits and no image.
        const cells: ?host.cell.Cells = if (comptime !engine.serves(
            .codex,
        ) and !engine.serves(.claude)) null else cells: {
            const s = client.sandbox orelse plugin.Sandbox{};
            if (orchestration == .code_mode or (orchestration == null and code_fits))
                break :cells .{
                    .gpa = gpa,
                    .io = io,
                    .runtime = sandbox.default,
                    .limits = .{
                        .max_checks = s.interrupt_checks,
                        .memory_bytes = s.memory_bytes,
                        .image = s.image,
                        .files = s.files,
                        .on_hand = on_hand,
                    },
                };
            break :cells null;
        };
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .client = client,
            .on_history = options.on_history,
            .publish_children = options.child_events,
            .deadline_ms = options.deadline_ms,
            .mailbox = options.mailbox,
            .id = undefined,
            .provider_at = @intCast(at),
            .harness = runs.harness,
            .window_set = window_set,
            .opened = .{ .provider = &providers[at], .harness = runs.harness, .window_set = window_set },
            .engine = undefined,
            .net = net: {
                var net: host.net.Net = .init(
                    gpa,
                    io,
                    runs.net,
                );
                net.deadlines = client.options.deadlines;
                // A throttled answer to one session holds the provider's other sessions too.
                net.limiter = provider.limiter orelse &client.limiters[at];
                break :net net;
            },
            .workspace = null,
            .data = .init(gpa),
            .scratch = .init(gpa),
            .folded = if (client.trajectory) .init(gpa) else null,
        };
        errdefer {
            self.net.deinit();
            self.freeQueues();
        }
        const data = self.data.allocator();
        self.id = if (options.id) |id| try data.dupe(u8, id) else try randomId(data, io);
        self.net.session = self.id;
        self.provider = try identityOf(data, provider);
        // A plan's login authorizes every request, read and refreshed as `zeptos` reads it.
        const login = loginOf(&provider);
        if (login) |source| if (!(self.net.useLogin(source) catch false)) return error.NoLogin;
        self.plan = login != null;

        var empty: std.process.Environ.Map = .init(gpa);
        defer empty.deinit();
        const environ = client.options.environ_map orelse &empty;
        const root = if (workspace) |w| w.root else ".";
        const facts = host.environment.gatherIn(
            data,
            io,
            environ,
            root,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidRoot,
        };
        if (hand_target) |target| {
            self.default_hand = target.id;
            self.workdir = facts.workdir;
            var bytes: [16]u8 = undefined;
            io.random(&bytes);
            const hex = std.fmt.bytesToHex(bytes, .lower);
            _ = std.fmt.bufPrint(
                &self.host_context,
                "{s}-{s}-{s}-{s}-{s}",
                .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] },
            ) catch unreachable;
            const model = try data.dupe(u8, options.model orelse "");
            self.hand_context = .{
                .model = model,
                .session_id = self.id,
                .output_token_budget = @import(
                    "core",
                ).remote.outputTokenBudget(@tagName(options.harness.?), model),
                .host_context = &self.host_context,
                .harness = @tagName(options.harness.?),
                .fresh = true,
            };
            if (target.id == null) self.hand = if (target.scope == .isolate)
                try self.attachFor(target, null)
            else
                try self.attach(target);
        } else if (client.workspace != null) {
            self.workspace = .init(gpa, io, facts.workdir);
            self.workspace.?.environ = client.options.environ_map;
            self.workspace.?.session = self.id;
            self.workspace.?.background = options.harness != .grok;
            self.rules = client.workspace.?.workspace.?.rules;
            self.shared_skills = client.workspace.?.workspace.?.shared_skills;
            const codex = offersCodex(options.harness orelse .claude);
            self.workspace.?.codex = codex;
            if (codex) self.workspace.?.model = try data.dupe(u8, options.model orelse "");
        }
        errdefer if (self.workspace) |*w| w.deinit();
        errdefer self.closeHands();
        self.cells = cells;
        errdefer if (self.cells) |*c| c.deinit();

        self.engine = try engine.Engine.open(
            gpa,
            .{ .model_calls = client.options.limits.model_calls },
            .{ .ctx = self, .op = onOp, .emit = onEmit, .hooks = hookEvents },
        );
        errdefer self.engine.close();
        // Before the settings, whose list of providers depends on the session's own.
        if (options.max_depth > 0) {
            self.places.facts = facts;
            self.places.options = options;
            // `given`'s slices are the caller's. What the lead's model and result alone take stays
            // with it.
            self.places.options.system = if (options.system) |s| try data.dupe(u8, s) else null;
            self.places.options.resource_id =
                if (options.resource_id) |r| try data.dupe(u8, r) else null;
            const labels = try data.alloc([]const u8, options.agent_labels.len);
            for (labels, options.agent_labels) |*kept, label| kept.* = try data.dupe(u8, label);
            self.places.options.agent_labels = labels;
            self.places.options.model = null;
            self.places.options.effort = null;
            self.places.options.max_tokens = null;
            self.places.options.output_schema = null;
            self.places.options.compaction = .{};
        }
        const shared = try self.openSettings(
            options,
            facts,
            Opened.known(&self.opened, options.model orelse engine.default_model),
        );
        if (client.options.store) |whole| {
            // A store over HTTP names the session in each call, also for its agents' scopes.
            const store = if (whole.session) |scope|
                scope(whole.ctx, self.id, data) catch |err| return pages.storeError(err)
            else
                whole;
            self.locked = .{ .inner = store, .gpa = gpa, .io = io };
            self.store = self.locked.store();
            const owner_scope = try data.print("owner/{s}", .{self.id});
            const owner = store.read(store.ctx, owner_scope, 0, 1, data) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.StoreUnavailable,
            };
            if (owner.len != 0) return error.LeaseHeld;
        }
        // The previous owner can still commit until acquisition, so load the tree only after it.
        if (leased) {
            var machine: [192]u8 = undefined;
            const me = inbox.identity(io, &machine);
            self.owner = inbox.Owner.acquire(gpa, io, self.store.?, self.id, .{
                .lease_ms = options.lease_ms,
                .host = me.host,
                .pid = me.pid,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.LeaseHeld => error.LeaseHeld,
                error.StoreUnavailable => error.StoreUnavailable,
            };
            self.locked.grace_ms = options.lease_ms / 4;
            if (self.locked.inner.append_fenced != null) self.locked.fence = .{
                .scope = self.owner.?.scope,
                .owner = self.owner.?.log.me,
            };
        }
        errdefer if (self.owner) |*o| {
            // A turn of an earlier process may be open, so a session that does not open releases
            // nothing (B2). One that closed on a store failure has ended its term.
            if (self.status == .open) o.release(io, .{ .cut = true });
            o.deinit(gpa);
        };
        if (leased) try self.restoreModel(options.model orelse engine.default_model);
        // A tree's rows from an earlier process, owned by `gpa`.
        var tree_rows: std.ArrayList([]u8) = .empty;
        defer {
            for (tree_rows.items) |row| gpa.free(row);
            tree_rows.deinit(gpa);
        }
        if (options.max_depth > 0 and self.store != null) self.tree_log =
            host.journal.Journal.external(
                gpa,
                io,
                self.locked.journal(),
                try data.print("tree/{s}", .{self.id}),
                &tree_rows,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Unavailable => error.StoreUnavailable,
            };
        errdefer if (self.tree_log) |*l| l.deinit();
        if (self.tree_log) |*log| log.count = self.locked.tree_count orelse log.count;
        if (options.max_depth > 0) self.agents = try host.tree.Tree.create(gpa, io, .{
            .crashes = if (self.owner) |*o| o.log.crashes() else 0,
            .root_id = self.id,
            .profile = .{
                // With its transport, so a child of a session on Claude Code runs on it too.
                .provider = .{
                    .base_url = runs.net.base_url,
                    .base_path = runs.net.base_path,
                    .api_key = runs.net.api_key,
                    .bearer = runs.net.bearer,
                    .key_header = runs.net.key_header,
                    .transport = runs.net.transport,
                },
                .login = login,
                .limiter = self.net.limiter.?,
                .harness = treeHarness(options.harness.?),
                .settings = shared,
                .models = .{ .ctx = &self.opened, .of = Opened.known },
            },
            .profiles = .{ .ctx = self, .of = profileOf, .place = placeChild },
            .deadlines = client.options.deadlines,
            .permit = .{ .io = io, .ctx = self, .call = permitAgent },
            .hooks = .{ .ctx = self, .events = agentHooks, .ask = askAgent },
            .workdir = facts.workdir,
            .environ = client.options.environ_map,
            .max_depth = options.max_depth,
            .max_nodes = options.max_agents + 1,
            .max_drives = options.max_drives,
            .policy = options.policy,
            .relative_addressing = options.relative_addressing,
            .labels = self.places.options.agent_labels,
            // Each agent runs cells of its own, on the root's runtime with the root's limits.
            .cells = if (self.cells) |c| .{ .runtime = c.runtime, .limits = c.limits } else null,
            .events = .{
                .ctx = self,
                .claim = if (self.store != null) claimChild else null,
                .call = onChildEvent,
            },
            .store = if (self.store != null) self.locked.journal() else null,
            .log = if (self.tree_log) |*l| l else null,
            .hand = if (self.hand) |h| .{
                .hand = h,
                .context = &self.hand_context,
                .own = if (client.workspace.?.workspace.?.hand.?.scope == .isolate) .{
                    .ctx = self,
                    .attach = agentHand,
                } else null,
            } else null,
            .named = if (self.default_hand != null) .{
                .ctx = self,
                .resolve = resolveHand,
                .context = &self.hand_context,
            } else null,
            .offload = if (client.offload != null) .{ .ctx = self, .resolve = resolveHand } else null,
            .host_tools = .{
                .gpa = gpa,
                .io = io,
                .ctx = self,
                .offers = offersAgent,
                .run = runAgentTool,
            },
        });
        errdefer if (self.agents) |t| t.destroy();
        if (self.agents) |t| if (self.workspace) |*w| t.watchRoot(w);
        if (self.store) |store| {
            self.scope = try data.print("journal/{s}", .{self.id});
            self.log_scope = try data.print("log/{s}", .{self.id});
            try self.restoreRequests(store);
            // A saved tree comes back with its ids and results before the root resumes, and each
            // open child resumes from its journal, as `zeptos exec --resume` restores one.
            if (tree_rows.items.len > 0) {
                var root_entries: std.ArrayList([]u8) = .empty;
                defer {
                    for (root_entries.items) |entry| gpa.free(entry);
                    root_entries.deinit(gpa);
                }
                if (!Locked.journalLoad(
                    &self.locked,
                    self.scope,
                    gpa,
                    &root_entries,
                )) return error.StoreUnavailable;
                self.agents.?.restore(
                    @ptrCast(tree_rows.items),
                    @ptrCast(root_entries.items),
                ) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Corrupt => error.StoreUnavailable,
                };
                try self.restoreChildren(store);
            }
            try self.resumeFrom(store);
            if (tree_rows.items.len > 0) self.agents.?.resumeChildren();
        }
        return self;
    }

    /// Every row of `scope`, in pages of 256 rows, as the TypeScript package reads its log.
    fn readAll(
        store: Store,
        scope: []const u8,
        arena: std.mem.Allocator,
    ) error{ OutOfMemory, StoreUnavailable }![]const []const u8 {
        var rows: std.ArrayList([]const u8) = .empty;
        while (true) {
            const page = store.read(
                store.ctx,
                scope,
                std.math.cast(u32, rows.items.len) orelse return error.StoreUnavailable,
                256,
                arena,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Conflict, error.Unavailable => error.StoreUnavailable,
            };
            try rows.appendSlice(arena, page);
            if (page.len < 256) return rows.items;
        }
    }

    /// A row of `model/<id>`: the model that the session switched to, `over` the one it opened on.
    const Switch = struct { model: []const u8, over: []const u8 };

    /// Takes back the model that an earlier process switched to, unless the caller names another
    /// one since.
    fn restoreModel(self: *Session, over: []const u8) OpenError!void {
        std.debug.assert(self.owner != null);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        self.opened_model = try self.data.allocator().dupe(u8, over);
        self.kept_model = self.opened_model;
        const rows = try readAll(self.store.?, try a.print("model/{s}", .{self.id}), a);
        self.model_rows = std.math.cast(u32, rows.len) orelse return error.StoreUnavailable;
        if (rows.len == 0) return;
        const row = std.json.parseFromSliceLeaky(Switch, a, rows[rows.len - 1], .{
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        if (!std.mem.eql(u8, row.over, over)) return self.writeModel(over);
        self.switchModel(row.model) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // A provider that no longer serves the model leaves the session on the caller's.
            error.HarnessUnavailable => {},
            else => error.StoreUnavailable,
        };
        self.kept_model = try self.data.allocator().dupe(u8, row.model);
    }

    /// Keeps the model that a session with a lease switched to. A store that refuses the row closes
    /// the session, as a refused append of its log does.
    fn keepModel(self: *Session, model: []const u8) Error!void {
        // A host may set its model again and again.
        if (self.owner == null or std.mem.eql(u8, model, self.kept_model)) return;
        self.writeModel(model) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StoreUnavailable => {
                self.close();
                return error.Closed;
            },
        };
        self.kept_model = try self.data.allocator().dupe(u8, model);
    }

    /// Closes nothing, since a session that is still opening frees what it holds itself.
    fn writeModel(
        self: *Session,
        model: []const u8,
    ) error{ OutOfMemory, StoreUnavailable }!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const kept: Switch = .{ .model = model, .over = self.opened_model };
        const row = try std.json.Stringify.valueAlloc(a, kept, .{});
        const store = self.store.?;
        const scope = try a.print("model/{s}", .{self.id});
        store.append(store.ctx, scope, self.model_rows, &.{row}) catch
            return error.StoreUnavailable;
        self.model_rows += 1;
    }

    /// Takes back the requests the log ended, so a send of one of their ids returns it and
    /// `wait` returns it. An open one comes back only when the engine resumes it, which emits
    /// `running`.
    fn restoreRequests(self: *Session, store: Store) OpenError!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rows = try readAll(store, self.log_scope, arena.allocator());
        self.log_rows = std.math.cast(u32, rows.len) orelse return error.StoreUnavailable;
        var message: []const u8 = "";
        var prior: Prior = .{};
        const data = self.data.allocator();
        for (rows) |row| {
            const event = event_mod.parse(arena.allocator(), row) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidEvent => error.StoreUnavailable,
            };
            if (event.payload == .assistant_message) message = event.payload.assistant_message.text;
            if (event.payload == .run_started) prior = .{
                .id = event.request_id,
                .model = event.payload.run_started.model,
            };
            const request = try ended(data, event, message) orelse continue;
            if (event.payload != .result) message = "";
            try self.requests.put(self.gpa, request.id, request);
        }
        self.prior = .{
            .id = try data.dupe(u8, prior.id),
            .model = try data.dupe(u8, prior.model),
        };
        // A turn whose end the log lost keeps its message for the end the engine reports.
        self.message.clearRetainingCapacity();
        try self.message.appendSlice(self.gpa, message);
    }

    /// The request that `event` ended, copied into `data`, or null for another event.
    pub fn ended(
        data: std.mem.Allocator,
        event: Event,
        message: []const u8,
    ) error{OutOfMemory}!?Request {
        return switch (event.payload) {
            .result => |p| .{
                .id = try data.dupe(u8, event.request_id),
                .status = .cancelled,
                .result = .{ .err = "cancelled" },
                .steered = p.steered,
            },
            .run_completed => |p| .{
                .id = try data.dupe(u8, event.request_id),
                .status = .completed,
                .result = .{ .ok = .{
                    .message = try data.dupe(u8, message),
                    .model = try data.dupe(u8, p.model),
                    .usage = p.usage,
                    .output = if (p.output) |o| try data.dupe(u8, o) else null,
                } },
            },
            .run_failed => |p| .{
                .id = try data.dupe(u8, event.request_id),
                .status = if (p.status == .cancelled) .cancelled else .failed,
                .result = .{ .err = try data.dupe(u8, p.message) },
            },
            else => null,
        };
    }

    /// Hands the journal's rows to the engine, which restores the session from them, its events
    /// numbered after the log's.
    fn resumeFrom(self: *Session, store: Store) OpenError!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rows = try readAll(store, self.scope, arena.allocator());
        self.journal_rows = std.math.cast(u32, rows.len) orelse return error.StoreUnavailable;
        if (rows.len == 0) return;
        var bytes: std.Io.Writer.Allocating = .init(self.gpa);
        defer bytes.deinit();
        const w = &bytes.writer;
        w.writeAll("{\"type\":\"resume\",\"entries\":[") catch return error.OutOfMemory;
        // Each row is already the record in base64, the form the `resume` command takes. A row
        // that is not would end the command's JSON early, so it is refused.
        for (rows, 0..) |row, i| {
            if (std.mem.indexOfNone(
                u8,
                row,
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=",
            ) != null) return error.StoreUnavailable;
            w.print("{s}\"{s}\"", .{ if (i == 0) "" else ",", row }) catch return error.OutOfMemory;
        }
        const crashes = if (self.owner) |*o| o.log.crashes() else 0;
        w.print("],\"crashes\":{d},\"seq\":{d}}}", .{ crashes, self.log_rows }) catch
            return error.OutOfMemory;
        if (self.workspace) |*workspace| workspace.tools.resumed = true;
        self.hand_context.fresh = false;
        try self.engine.command(bytes.written());
        try self.reportEnds();
        const inbox_state = &self.engine.inbox;
        if (inbox_state.turn != .idle) {
            const id = try self.data.allocator().dupe(u8, self.engine.request_id);
            try self.requests.put(self.gpa, id, .{ .id = id, .status = .running });
            self.running = id;
        }
        for (inbox_state.queue[0..inbox_state.queued]) |index| {
            const request = self.engine.requests.items[index];
            std.debug.assert(request.state == .queued);
            const id = try self.data.allocator().dupe(u8, request.id);
            try self.requests.put(self.gpa, id, .{ .id = id, .status = .queued });
        }
    }

    /// Reports each end that the journal holds and the log lost with the process, so the log
    /// ends every request (J15). A request's log can lag its admission, and only the restored queue
    /// decides what can run.
    fn reportEnds(self: *Session) OpenError!void {
        for (self.engine.requests.items, 0..) |request, known| {
            // The end of a turn, and of a request that failed before its turn stored a record, names
            // how it ended. Any other request here was cancelled.
            const ran = request.failure.len > 0 or
                if (self.engine.last_end) |end| end.known == known else false;
            if (!ran and request.state != .dequeued and request.state != .steered) continue;
            if (self.requests.contains(request.id)) continue;
            const id = try self.data.allocator().dupe(u8, request.id);
            // A turn's end carries its result, which `wait` reads once the log holds it.
            try self.requests.put(self.gpa, id, if (ran) .{ .id = id, .status = .running } else .{
                .id = id,
                .status = .cancelled,
                .result = .{ .err = "cancelled" },
                .steered = request.state == .steered,
            });
            const report = try std.json.Stringify.valueAlloc(
                self.gpa,
                .{
                    .type = "report",
                    .request_id = id,
                    .model = if (std.mem.eql(u8, self.prior.id, id)) self.prior.model else null,
                },
                .{ .emit_null_optional_fields = false },
            );
            defer self.gpa.free(report);
            try self.engine.command(report);
        }
    }

    /// Closes the engine and frees the session. A running request stops where it is.
    pub fn deinit(self: *Session) void {
        const gpa = self.gpa;
        self.close();
        if (self.tree_log) |*l| l.deinit();
        self.net.deinit();
        if (self.workspace) |*w| w.deinit();
        if (comptime engine.serves(
            .codex,
        ) or engine.serves(.claude)) if (self.cells) |*c| c.deinit();
        if (self.owner) |*o| o.deinit(gpa);
        self.freeQueues();
        gpa.destroy(self);
    }

    /// Frees what the session queued and keeps, also when `open` fails after the engine resumed a
    /// turn, whose events and operations no caller ever takes.
    fn freeQueues(self: *Session) void {
        const gpa = self.gpa;
        std.debug.assert(self.op_head <= self.ops.items.len);
        std.debug.assert(self.event_head <= self.events.items.len);
        for (self.ops.items[self.op_head..]) |op| op.free(gpa);
        self.ops.deinit(gpa);
        for (self.events.items[self.event_head..]) |bytes| gpa.free(bytes);
        self.events.deinit(gpa);
        for (self.child_events.items) |c| gpa.free(c.bytes);
        self.child_events.deinit(gpa);
        for (self.child_ready.items[self.child_head..]) |c| gpa.free(c.bytes);
        self.child_ready.deinit(gpa);
        if (self.current) |bytes| gpa.free(bytes);
        if (self.folded) |*t| t.deinit();
        self.message.deinit(gpa);
        self.requests.deinit(gpa);
        self.data.deinit();
        self.scratch.deinit();
    }

    /// Closes the engine and stops the workspace commands that run. Later actions return
    /// `error.Closed`, and `get` still reads requests.
    pub fn close(self: *Session) void {
        self.stop(self.running != null or self.anyQueued());
    }

    /// Closes the engine and ends the lease's term. With `cut`, a turn may be open.
    fn stop(self: *Session, cut: bool) void {
        if (self.status == .closed) return;
        self.status = .closed;
        self.model.ditch(self.gpa);
        self.drainStores();
        self.remote.stopAll();
        self.host_calls.stopAll();
        if (self.workspace) |*w| self.calls.stopAll(w);
        // Every agent stops before the engine whose tool calls they answer goes.
        if (self.on_history != null and self.store != null) self.indexChildren() catch {};
        if (self.agents) |t| t.destroy();
        self.agents = null;
        if (self.on_history != null and self.store != null) {
            self.release();
            while (self.nextChild() catch null) |_| self.release();
        }
        if (self.owner) |*o| o.release(self.io, .{ .cut = cut });
        self.closeHands();
        if (engine.Engine.trace_dir) |dir| self.writeTrace(dir);
        self.engine.close();
    }

    /// Closes the session and releases its lease once no turn is open, no agent runs, and no
    /// message waits. Returns false when the session must go on, as `next` then runs it. For a
    /// server that runs a session only while it has work, as TypeScript's `retire`.
    pub fn retire(self: *Session) Error!bool {
        if (self.status == .closed) return true;
        const owner = if (self.owner) |*o| o else return error.InvalidCommand;
        if (self.running != null or self.anyQueued()) return false;
        if (self.op_head < self.ops.items.len or self.event_head < self.events.items.len or
            self.model.flight != null) return false;
        const quit = owner.quit(self.io) catch |err| switch (err) {
            // Another process runs the session now, so this one is over.
            error.LeaseLost => true,
            else => |e| return e,
        };
        if (!quit) return false;
        self.close();
        return true;
    }

    fn closeHands(self: *Session) void {
        if (self.cells) |c| if (c.limits.on_hand) self.dropCells();
        // A selected hand is one of `attached`.
        if (self.default_hand == null) if (self.hand) |h| h.close();
        var hands = self.attached.valueIterator();
        while (hands.next()) |h| h.*.close();
        self.attached.deinit(self.gpa);
        self.hand = null;
    }

    /// Ends the session's cells in the sandbox of each hand it reached.
    fn dropCells(self: *Session) void {
        if (self.default_hand == null) {
            if (self.hand) |h| h.tell(.{ .cell_drop = .{
                .session_id = self.id,
                .run = h.cell_run,
                .op = null,
            } });
            return;
        }
        var hands = self.attached.valueIterator();
        while (hands.next()) |h| h.*.tell(.{ .cell_drop = .{
            .session_id = self.id,
            .run = h.*.cell_run,
            .op = null,
        } });
    }

    /// A trace build writes the engine's records to `<dir>/<id>-<uuid>.ndjson` for
    /// `tools/tracecheck.zig`, after a first line that names the session and its workspace.
    fn writeTrace(self: *Session, dir: []const u8) void {
        std.debug.assert(engine.Engine.trace_dir != null);
        std.debug.assert(dir.len > 0);
        const root = if (self.workspace) |*w| w.root else "";
        const head = self.gpa.print(
            "{{\"core\":\"meta\",\"session\":{f},\"root\":{f}}}\n",
            .{ std.json.fmt(self.id, .{}), std.json.fmt(root, .{}) },
        ) catch return;
        defer self.gpa.free(head);
        const id = uuid(self.io);
        const path = self.gpa.print("{s}/{s}-{s}.ndjson", .{ dir, self.id, id }) catch return;
        defer self.gpa.free(path);
        // An agent's id holds slashes, and each trace is one file in `dir`.
        std.mem.replaceScalar(u8, path[dir.len + 1 ..], '/', '_');
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, dir) catch return;
        const out = cwd.createFile(self.io, path, .{}) catch return;
        defer out.close(self.io);
        var buffer: [4096]u8 = undefined;
        var writer = out.writerStreaming(self.io, &buffer);
        writer.interface.writeAll(head) catch return;
        writer.interface.writeAll(self.engine.trace_log.items) catch return;
        writer.interface.flush() catch return;
    }

    /// The session's children, the agents its model started, as TypeScript's `session.child`.
    pub fn child(self: *Session) Children {
        return .{ .session = self };
    }

    /// The trajectory of the events `next` returned since the session opened, with the client's
    /// `plugins.trajectory`, else null. TypeScript's `session.trajectory.get` folds the whole log
    /// in the store, since a TypeScript store holds it, where a Zig store holds only the journal.
    pub fn trajectory(self: *const Session) ?*const Trajectory {
        return if (self.folded) |*t| t else null;
    }

    fn fold(self: *Session, event: event_mod.Event) error{OutOfMemory}!void {
        const t = if (self.folded) |*t| t else return;
        t.add(event) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // `add` writes nothing.
            error.WriteFailed => unreachable,
        };
    }

    /// Creates a voice in front of the session, through `options.provider`, GPT-Live by default.
    /// Same as `Voice.open`, and TypeScript's `session.voice.create` from the `voice()` plugin.
    /// Free it with `deinit`.
    pub fn voice(self: *Session, options: Voice.Options) error{OutOfMemory}!*Voice {
        return Voice.open(self.gpa, self, options);
    }

    pub const HistoryOptions = struct {
        after: u32 = 0,
        limit: u32 = 100,
    };

    pub const History = pages.History;

    pub const HistoryNotice = struct { id: u32, session_id: []const u8, through: u32 };
    pub const HistoryListener = struct {
        ctx: ?*anyopaque = null,
        call: *const fn (?*anyopaque, HistoryNotice) void,
    };

    /// Reads up to 500 committed root events after the cursor, copied into `arena`.
    pub fn history(
        self: *Session,
        arena: std.mem.Allocator,
        options: HistoryOptions,
    ) Error!History {
        if (self.status == .closed) return error.Closed;
        const store = self.store orelse return error.InvalidCommand;
        return pages.page(store, arena, .{
            .session_id = self.id,
            .after = options.after,
            .limit = options.limit,
        }, 0);
    }

    const storeError = pages.storeError;

    fn notifyHistory(self: *Session, id: u32, session_id: []const u8, through: u32) void {
        const listener = self.on_history orelse return;
        listener.call(listener.ctx, .{ .id = id, .session_id = session_id, .through = through });
    }

    const child_prefix = pages.child_prefix;

    pub fn validChildId(id: []const u8) bool {
        if (id.len == 0 or id.len > 96 or !std.unicode.utf8ValidateSlice(id)) return false;
        if (std.mem.startsWith(u8, id, "agent-")) return false;
        if (std.mem.startsWith(u8, id, "host-message-")) return false;
        for (id) |byte| if (byte < 32 or byte == 127) return false;
        return true;
    }

    const mapChild = pages.mapChild;

    /// The agent tree at this moment, root first. Empty of children without `max_depth`.
    pub fn tree(self: *Session, gpa: std.mem.Allocator) error{OutOfMemory}!Tree {
        const root = self.treeRoot();
        if (self.agents) |t| return Tree.snapshot(gpa, t, root);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const nodes = try arena.allocator().alloc(Tree.Node, 1);
        nodes[0] = .{
            .id = 0,
            .session_id = try arena.allocator().dupe(u8, self.id),
            .parent_id = null,
            .depth = 0,
            .status = .running,
            .mode = .foreground,
            .prompt = "",
            .provider = try arena.allocator().dupe(u8, root.provider),
            .model = try arena.allocator().dupe(u8, root.model),
            .harness = self.harness,
        };
        const records = try arena.allocator().alloc(@import("core").tree.Node, 1);
        records[0] = .{ .status = .running };
        return .{ .arena = arena, .nodes = nodes, .records = records };
    }

    fn treeRoot(self: *const Session) Tree.Root {
        std.debug.assert(self.provider_at < self.client.options.providers.len);
        return .{
            .provider = self.client.options.providers[self.provider_at].id,
            .model = self.engine.model,
            .opened = self.opened.provider.id,
        };
    }

    // Admissions share the TypeScript wire shape: a string, node number or list of either.
    const Route = struct {
        targets: []const Tree.Recipient = &.{.host},

        fn valid(self: Route, host_only: bool) bool {
            if (self.targets.len == 0 or self.targets.len > 16) return false;
            if (host_only) for (self.targets) |target| {
                if (target != .host) return false;
            };
            return true;
        }

        fn from(completion: Tree.Completion, single: *[1]Tree.Recipient) Route {
            single[0] = switch (completion) {
                .many => |targets| return .{ .targets = targets },
                .node => |id| .{ .node = id },
                .parent => .parent,
                .host => .host,
            };
            return .{ .targets = single };
        }

        fn eql(self: Route, other: Route) bool {
            if (self.targets.len != other.targets.len) return false;
            for (self.targets, other.targets) |a, b| if (!std.meta.eql(a, b)) return false;
            return true;
        }

        fn parse(data: std.mem.Allocator, value: std.json.Value) ChildState.RestoreError!Route {
            const values: []const std.json.Value = if (value == .array)
                value.array.items
            else
                &.{value};
            if (values.len == 0 or values.len > 16) return error.StoreUnavailable;
            const targets = try data.alloc(Tree.Recipient, values.len);
            for (targets, values) |*target, v| target.* = switch (v) {
                .integer => |id| .{
                    .node = std.math.cast(u32, id) orelse return error.StoreUnavailable,
                },
                .string => |s| name: {
                    if (std.mem.eql(u8, s, "host")) break :name .host;
                    if (std.mem.eql(u8, s, "parent")) break :name .parent;
                    return error.StoreUnavailable;
                },
                else => return error.StoreUnavailable,
            };
            return .{ .targets = targets };
        }

        pub fn jsonStringify(self: Route, writer: *std.json.Stringify) !void {
            std.debug.assert(self.targets.len > 0);
            std.debug.assert(self.targets.len <= 16);
            if (self.targets.len > 1) try writer.beginArray();
            for (self.targets) |target| switch (target) {
                .node => |id| try writer.write(id),
                .parent, .host => try writer.write(@tagName(target)),
            };
            if (self.targets.len > 1) try writer.endArray();
        }
    };

    const ChildRequest = struct {
        request: Request,
        prompt: ?[]const u8 = null,
        route: Route = .{},
        steer: bool = false,
        refused: ?[]const u8 = null,

        fn unknown(id: []const u8) Request {
            return .{ .id = id, .status = .failed, .result = .{ .err = lost_error } };
        }

        fn withdraw(self: *ChildRequest) void {
            self.request = .{
                .id = self.request.id,
                .status = .cancelled,
                .result = .{ .err = "cancelled" },
            };
        }
    };

    /// Only the session thread mutates this index. Child threads publish committed events.
    const ChildState = struct {
        session_id: []const u8,
        scope: []const u8,
        /// Null defers the request index. A model wake may queue events during replay.
        replayed: ?u32 = 0,
        count: u32 = 0,
        requests: std.StringHashMapUnmanaged(ChildRequest) = .empty,
        /// At most one turn runs per child. A queued request's result leaves its text intact.
        message: std.ArrayList(u8) = .empty,

        fn entry(
            self: *ChildState,
            data: std.mem.Allocator,
            id: []const u8,
        ) error{OutOfMemory}!*ChildRequest {
            if (self.requests.getPtr(id)) |held| return held;
            const key = try data.dupe(u8, id);
            try self.requests.put(data, key, .{ .request = ChildRequest.unknown(key) });
            return self.requests.getPtr(key).?;
        }

        fn observe(
            self: *ChildState,
            data: std.mem.Allocator,
            event: Event,
        ) error{OutOfMemory}!void {
            std.debug.assert(event.agent != 0);
            const held = try self.entry(data, event.request_id);
            switch (event.payload) {
                .assistant_message => |p| {
                    self.message.clearRetainingCapacity();
                    try self.message.appendSlice(data, p.text);
                },
                .running, .queued, .run_started => held.request = .{
                    .id = held.request.id,
                    .status = if (event.payload == .queued) .queued else .running,
                },
                else => if (try ended(data, event, self.message.items)) |request| {
                    held.request = request;
                    if (event.payload != .result) self.message.clearRetainingCapacity();
                },
            }
        }

        fn append(self: *ChildState, session: *Session, row: anytype) Error!void {
            const store = session.store orelse return;
            errdefer session.close();
            if (self.count == std.math.maxInt(u32)) return error.Closed;
            const bytes = try std.json.Stringify.valueAlloc(session.gpa, row, .{});
            defer session.gpa.free(bytes);
            store.append(store.ctx, self.scope, self.count, &.{bytes}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Closed,
            };
            self.count += 1;
        }

        const RestoreError = error{ OutOfMemory, StoreUnavailable };

        fn restore(self: *ChildState, session: *Session, store: Store, id: u32) RestoreError!void {
            var scratch: std.heap.ArenaAllocator = .init(session.gpa);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const data = session.data.allocator();
            const rows = try readAll(store, self.scope, arena);
            self.count = std.math.cast(u32, rows.len) orelse return error.StoreUnavailable;
            const Row = struct {
                request_id: []const u8,
                prompt: ?[]const u8 = null,
                completion: std.json.Value = .{ .string = "host" },
                steer: ?bool = null,
                cancelled: bool = false,
                refused: ?[]const u8 = null,
            };
            for (rows) |row| {
                const r = std.json.parseFromSliceLeaky(Row, arena, row, .{}) catch |err|
                    return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.StoreUnavailable,
                    };
                if (!validChildId(r.request_id)) return error.StoreUnavailable;
                const held = try self.entry(data, r.request_id);
                if (r.prompt) |prompt| {
                    if (held.prompt != null or r.refused != null or r.cancelled)
                        return error.StoreUnavailable;
                    held.prompt = try data.dupe(u8, prompt);
                    held.steer = r.steer orelse return error.StoreUnavailable;
                    held.route = try Route.parse(data, r.completion);
                    if (!held.route.valid(held.steer)) return error.StoreUnavailable;
                } else {
                    if (held.prompt == null or r.cancelled == (r.refused != null))
                        return error.StoreUnavailable;
                    if (r.cancelled) held.withdraw() else {
                        held.refused = try data.dupe(u8, r.refused.?);
                    }
                }
            }
            var unended: ?host.tree.Unended = null;
            errdefer host.tree.Unended.deinit(&unended, session.gpa);
            const cursor = try self.restoreLog(session, store, .{ .id = id, .unended = &unended });
            if (self.replayed == null) {
                // These children ended idle. Any open turn belongs to a concurrent wake,
                // whose drive owns the cursor and will publish its remaining events.
                self.replayed = cursor;
                host.tree.Unended.deinit(&unended, session.gpa);
                return;
            }
            if (cursor == 0) {
                const journal = try arena.print("journal/{s}", .{self.session_id});
                const marker = try arena.print("partial/{s}", .{self.session_id});
                const prior = store.read(store.ctx, journal, 0, 1, arena) catch |e| return storeError(e);
                const flags = store.read(store.ctx, marker, 0, 1, arena) catch |e| return storeError(e);
                if (prior.len != 0 and flags.len == 0)
                    store.append(store.ctx, marker, 0, &.{"true"}) catch |e| return storeError(e);
            }
            // The child's engine resumes the turn that the log left open, or logs its end. Never
            // resend an admission.
            const resumes = session.agents.?.restoreCursor(id, cursor, unended);
            const kept = if (resumes) pages.publicId(unended.?.request_id) else "";
            var it = self.requests.valueIterator();
            while (it.next()) |held| if (held.request.status.open()) {
                if (std.mem.eql(u8, held.request.id, kept)) continue;
                held.request = ChildRequest.unknown(held.request.id);
            };
        }

        fn restoreLog(
            self: *ChildState,
            session: *Session,
            store: Store,
            node: struct { id: u32, unended: *?host.tree.Unended },
        ) RestoreError!u32 {
            var scratch = std.heap.ArenaAllocator.init(session.gpa);
            defer scratch.deinit();
            const arena = scratch.allocator();
            var cursor: u32 = 0;
            while (true) {
                _ = scratch.reset(.retain_capacity);
                const scope = try arena.print("log/{s}", .{self.session_id});
                const rows = store.read(store.ctx, scope, cursor, 256, arena) catch |e|
                    return storeError(e);
                if (rows.len == 0) return cursor;
                for (rows) |row| {
                    var event = event_mod.parse(arena, row) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.InvalidEvent => error.StoreUnavailable,
                    };
                    mapChild(&event, node.id);
                    try self.observe(session.data.allocator(), event);
                    try host.tree.Unended.read(node.unended, session.gpa, row);
                    cursor = std.math.add(u32, cursor, 1) catch return error.StoreUnavailable;
                }
            }
        }
    };

    fn indexChildren(self: *Session) error{OutOfMemory}!void {
        const t = self.agents orelse return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const infos = try t.snapshot(scratch.allocator());
        const data = self.data.allocator();
        for (infos[1..], 1..) |info, i| {
            const id: u32 = @intCast(i);
            if (self.children.contains(id)) continue;
            const harness: Harness = switch (info.harness) {
                inline else => |named| @field(Harness, @tagName(named)),
            };
            if (info.provider.len > 0) try self.addPlace(info.provider, info.model, harness);
            const state = try data.create(ChildState);
            state.* = .{
                .session_id = try data.dupe(u8, info.session),
                .scope = try data.print("child/{s}", .{info.session}),
            };
            try self.children.put(data, id, state);
        }
    }

    fn restoreChildren(self: *Session, store: Store) OpenError!void {
        try self.indexChildren();
        var it = self.children.iterator();
        while (it.next()) |item| {
            const id = item.key_ptr.*;
            const node = item.value_ptr.*;
            if (self.agents.?.idle(id)) {
                node.replayed = null;
                continue;
            }
            try node.restore(self, store, id);
        }
    }

    /// A session's children, whether the host or `spawn_agent` started them.
    pub const Children = struct {
        session: *Session,

        pub const CreateOptions = struct {
            /// The parent node. The root has id 0.
            parent_id: u32 = 0,
            /// A stable creation id within the parent. Null generates a UUID.
            request_id: ?[]const u8 = null,
            /// A foreground child may wait for its first prompt.
            prompt: []const u8 = "",
            mode: Tree.Mode = .background,
            /// Defaults to the parent for an initial prompt, otherwise the host.
            completion: ?Tree.Completion = null,
            /// Null keeps the parent's model.
            model: ?[]const u8 = null,
            /// The id of the client's provider that serves the child, on the harness that the
            /// provider names for `model`. Null keeps the parent's. Another provider needs
            /// `model`, and the child then runs at its model's own effort.
            provider: ?[]const u8 = null,
            hand: ?[]const u8 = null,
        };

        /// Keep a model-created child without changing its identity or completion route.
        pub fn retain(self: Children, id: u32) Error!void {
            const s = self.session;
            if (s.status == .closed) return error.Closed;
            try s.checkLost();
            const t = s.agents orelse return error.UnknownChild;
            t.retain(id) catch |err| {
                if (err == error.Closed) s.close();
                return err;
            };
        }

        /// Starts a child that only the host may close. The returned snapshot lives in `arena`.
        /// Retrying a creation returns the same node, even after restart. A different prompt
        /// for that id under the same parent returns `error.Conflict`.
        pub fn create(
            self: Children,
            arena: std.mem.Allocator,
            options: CreateOptions,
        ) Error!Tree.Node {
            const s = self.session;
            if (s.status == .closed) return error.Closed;
            try s.checkLost();
            const t = s.agents orelse return error.ChildRefused;
            if (options.hand) |h| if (!s.selects(h)) return error.HandUnavailable;
            const id = t.createChild(
                options.parent_id,
                options.request_id orelse &uuid(s.io),
                options.prompt,
                s.engine,
                s.default_hand orelse "",
                .{
                    .mode = options.mode,
                    .completion = options.completion,
                    .model = options.model,
                    .provider = if (options.provider) |provider|
                        try s.placementOf(provider, options.model)
                    else
                        null,
                    .hand = options.hand,
                },
            ) catch |err| {
                if (err == error.Closed) s.close();
                return err;
            };
            std.debug.assert(id != 0);
            const nodes = try self.list(arena, .{ .after = id - 1, .limit = 1 });
            std.debug.assert(nodes.len == 1);
            std.debug.assert(nodes[0].id == id);
            return nodes[0];
        }

        /// The session id of agent `id`, under which a device that shares the store follows it, or
        /// this session's own for 0. It lives as long as the session.
        pub fn sessionId(self: Children, id: u32) Error![]const u8 {
            if (id == 0) return self.session.id;
            return (try self.lookup(id)).session_id;
        }

        fn lookup(self: Children, id: u32) Error!*ChildState {
            const s = self.session;
            if (s.status == .closed) return error.Closed;
            try s.checkLost();
            if (id == 0) return error.UnknownChild;
            if (s.children.get(id)) |value| return value;
            try s.indexChildren();
            return s.children.get(id) orelse error.UnknownChild;
        }

        fn state(self: Children, id: u32) Error!*ChildState {
            const node = try self.lookup(id);
            if (node.replayed == null) {
                // A failed read must not leave a partial request index for a retry.
                var loaded = node.*;
                try loaded.restore(self.session, self.session.store.?, id);
                node.* = loaded;
            }
            return node;
        }

        pub const ChildHistoryOptions = struct {
            id: u32,
            after: u32 = 0,
            limit: u32 = 100,
        };

        /// Reads a child's committed events from spawn, even after the child closes.
        pub fn history(
            self: Children,
            arena: std.mem.Allocator,
            options: ChildHistoryOptions,
        ) Error!History {
            const node = try self.lookup(options.id);
            const store = self.session.store orelse return error.InvalidCommand;
            return pages.page(store, arena, .{
                .session_id = node.session_id,
                .after = options.after,
                .limit = options.limit,
            }, options.id);
        }

        pub const ChildSendOptions = struct {
            id: u32,
            prompt: []const u8,
            /// Null generates a UUID. Reuse an id to retry the same request.
            request_id: ?[]const u8 = null,
            /// A steer joins the current turn without changing its recipients.
            steer: bool = false,
            /// Defaults to the host. A steer accepts only the host.
            completion: ?Tree.Completion = null,
        };

        /// Admits a request once. Retries must match its prompt, steer flag and recipients.
        pub fn send(self: Children, options: ChildSendOptions) Error!Request {
            const s = self.session;
            const id = options.request_id orelse &uuid(s.io);
            var single: [1]Tree.Recipient = undefined;
            const route = Route.from(options.completion orelse .host, &single);
            if (!route.valid(options.steer)) return error.InvalidCommand;
            if (!validChildId(id) or options.prompt.len == 0 or
                !std.unicode.utf8ValidateSlice(options.prompt))
                return error.InvalidCommand;
            const node = try self.state(options.id);
            const data = s.data.allocator();
            const held = try node.entry(data, id);
            if (held.prompt) |prompt| {
                if (!std.mem.eql(u8, prompt, options.prompt) or held.steer != options.steer or
                    !held.route.eql(route))
                    return error.Conflict;
                if (held.refused != null) return error.ChildRefused;
                return held.request;
            }
            held.route = .{ .targets = try data.dupe(Tree.Recipient, route.targets) };
            held.prompt = try data.dupe(u8, options.prompt);
            held.steer = options.steer;
            try node.append(s, .{
                .request_id = id,
                .completion = route,
                .prompt = options.prompt,
                .steer = options.steer,
            });
            if (try s.agents.?.submit(
                options.id,
                options.prompt,
                options.steer,
                id,
                options.completion,
            )) |refusal| {
                const reason = try data.dupe(u8, @tagName(refusal));
                std.mem.replaceScalar(u8, reason, '_', '-');
                held.refused = reason;
                try node.append(s, .{ .request_id = id, .refused = reason });
                return error.ChildRefused;
            }
            held.request = .{ .id = held.request.id, .status = .queued };
            return held.request;
        }

        pub const RequestOptions = struct { id: u32, request_id: []const u8 };

        /// Reads a request as of the last event the session processed, including assigned turns.
        pub fn get(self: Children, options: RequestOptions) Error!?Request {
            const node = try self.state(options.id);
            const held = node.requests.get(options.request_id) orelse return null;
            return if (held.refused == null) held.request else null;
        }

        /// Runs the session until this request ends. A lost admission never runs again.
        pub fn wait(self: Children, options: RequestOptions) Error!Request {
            var request = try self.get(options) orelse return error.RequestNotFound;
            // The caller may borrow an event's id, which the next poll frees.
            const target: RequestOptions = .{ .id = options.id, .request_id = request.id };
            while (request.status.open()) {
                const event = try self.session.nextEvent(true);
                request = try self.get(target) orelse return error.RequestNotFound;
                if (event == null and request.status.open()) {
                    const node = try self.state(options.id);
                    request = ChildRequest.unknown(request.id);
                    node.requests.getPtr(request.id).?.request = request;
                }
            }
            return request;
        }

        /// Withdraws a queued submission or directs cancellation to its exact engine request.
        pub fn cancel(self: Children, options: RequestOptions) Error!?Request {
            const request = try self.get(options) orelse return null;
            if (!request.status.open()) return request;
            const node = try self.state(options.id);
            const held = node.requests.getPtr(request.id).?;
            var buffer: [child_prefix.len + 96]u8 = undefined;
            const internal = if (held.prompt != null) std.fmt.bufPrint(
                &buffer,
                child_prefix ++ "{s}",
                .{request.id},
            ) catch unreachable else request.id;
            if (try self.session.agents.?.cancelRequest(options.id, internal)) {
                try node.append(self.session, .{ .request_id = request.id, .cancelled = true });
                held.withdraw();
            }
            return held.request;
        }

        pub const ListOptions = struct {
            /// Skip ids up to and including this id.
            after: u32 = 0,
            /// The deepest children listed, counted from the session. Null lists every depth.
            depth: ?u8 = null,
            /// Return at most 1 to 500 children. Null lists every match.
            limit: ?u32 = null,
        };

        /// The children below the session in id order, so each comes after its parent, copied
        /// into `arena`.
        pub fn list(
            self: Children,
            arena: std.mem.Allocator,
            options: ListOptions,
        ) error{ OutOfMemory, InvalidCommand }![]Tree.Node {
            if (options.limit) |limit| if (limit == 0 or limit > 500) return error.InvalidCommand;
            const t = self.session.agents orelse return &.{};
            const infos = try t.page(
                arena,
                options.after +| 1,
                options.limit orelse std.math.maxInt(u32),
                options.depth orelse std.math.maxInt(u8),
            );
            const nodes = try arena.alloc(Tree.Node, infos.len);
            for (infos, nodes) |info, *node| node.* = Tree.nodeOf(info, self.session.treeRoot());
            return nodes;
        }

        /// Closes child `id` and the children below it, leaves first, and returns once each
        /// stopped. A closed child runs no more turns. Closing it again does nothing.
        pub fn close(self: Children, id: u32) Error!void {
            const t = self.session.agents orelse return error.UnknownChild;
            const refusal = try t.closeNode(id) orelse return;
            return switch (refusal) {
                .closing => {},
                else => error.UnknownChild,
            };
        }
    };

    pub const SendOptions = struct {
        /// The named hand for this turn only. Null selects the session default.
        hand: ?[]const u8 = null,
        /// The prompt's text.
        prompt: []const u8,
        /// The request's id, unique within the session. Null makes a random one.
        request_id: ?[]const u8 = null,
        /// Steer the request into the running request, which reads it at its next model call,
        /// instead of queueing it. It ends `cancelled` with `steered`, and runs on its own when
        /// no request runs.
        steer: bool = false,
        /// Images and PDFs the model reads with the prompt, before its text. At most 20.
        attachments: []const Attachment = &.{},
        /// The app's own data on the prompt, such as who sent it: a JSON object of at most 4 KiB.
        /// The model never reads it, and the request's `input_accepted` event carries it.
        meta: ?std.json.Value = null,
    };

    /// A file sent with a prompt.
    pub const Attachment = struct {
        /// `image/png`, `image/jpeg`, `image/gif`, `image/webp`, or `application/pdf`.
        media_type: []const u8,
        /// The file's bytes as standard base64 with padding.
        data: []const u8,
        /// The file's name, which a PDF sends to the model. May be empty.
        name: []const u8 = "",
    };

    /// Sends a request. It starts on the next `next` or `wait` when nothing runs, and otherwise
    /// waits as `queued` until the requests before it end. Sending an id the session already has
    /// returns that request, and with `steer` steers it. Returns the request as sent. Returns
    /// `error.QueueFull` once 16 requests wait, and `error.InvalidCommand` for an attachment of
    /// another media type, data that is not base64, more than 20 attachments, or other `meta`.
    pub fn send(self: *Session, options: SendOptions) Error!Request {
        if (self.status == .closed) return error.Closed;
        if (options.hand) |id| if (!self.selects(id)) return error.HandUnavailable;
        if (options.request_id) |id| if (self.requests.get(id)) |sent| {
            if (options.steer and sent.status == .queued) _ = try self.steer(id);
            return self.requests.get(id).?;
        };
        const data = self.data.allocator();
        const id = if (options.request_id) |id| try data.dupe(
            u8,
            id,
        ) else try randomId(data, self.io);
        try self.requests.ensureUnusedCapacity(self.gpa, 1);
        // An id the engine holds from the journal and the log never ended is a request that ended
        // in an earlier process whose log lost its last events. The engine answers its resend with
        // no events, so it ends here with its outcome unknown, as in the TypeScript package.
        if (self.engine.knows(id)) {
            const lost: Request = .{ .id = id, .status = .failed, .result = .{ .err = lost_error } };
            self.requests.putAssumeCapacity(id, lost);
            std.debug.assert(!lost.status.open());
            return lost;
        }
        // The engine runs one request at a time, so the request waits behind any other.
        const starts = self.running == null and !self.anyQueued();
        try self.command(.{
            .type = "send",
            .request_id = id,
            .text = options.prompt,
            .steer = options.steer,
            .hand = options.hand,
            .attachments = options.attachments,
            .meta = options.meta,
        });
        const request: Request = .{ .id = id, .status = if (starts) .running else .queued };
        self.requests.putAssumeCapacity(id, request);
        if (starts) self.running = id;
        return request;
    }

    /// The error of a request whose outcome the log lost, the text the TypeScript package reports.
    const lost_error = "the event log lost the outcome of this request";

    /// Steers the queued request `request_id` into the running request, which reads its prompt
    /// at its next model call. The steered request ends `cancelled` with `steered`, which `next`
    /// and `wait` report. Steering it again returns `steered`.
    pub fn steer(self: *Session, request_id: []const u8) Error!SteerResult {
        if (self.status == .closed) return error.Closed;
        self.command(
            .{ .type = "steer", .request_id = request_id },
        ) catch |err| return switch (err) {
            error.NotQueued => .not_queued,
            error.NotRunning => .not_running,
            error.QueueFull => .queue_full,
            else => err,
        };
        return .steered;
    }

    pub const MoveOptions = struct {
        /// The queued request to move.
        request_id: []const u8,
        /// The queued request it starts right before. Null puts it at the back.
        before: ?[]const u8 = null,
    };

    pub const MoveResult = enum {
        moved,
        /// The request, or the one it goes before, is not queued.
        not_queued,
    };

    /// Moves a queued request right before another queued one, or to the back, so it starts in
    /// that place. The same move again changes nothing, so retrying it is safe. A restart keeps
    /// the order.
    pub fn move(self: *Session, options: MoveOptions) Error!MoveResult {
        if (self.status == .closed) return error.Closed;
        self.command(
            .{ .type = "move", .request_id = options.request_id, .before = options.before },
        ) catch |err| return switch (err) {
            error.NotQueued => .not_queued,
            else => err,
        };
        return .moved;
    }

    pub const ReplaceOptions = struct {
        /// The host's id for the edit, which makes retrying it safe.
        edit_id: []const u8,
        /// The new prompt.
        prompt: []const u8,
        /// The queued request to edit.
        request_id: []const u8,
    };

    pub const ReplaceResult = enum {
        replaced,
        /// The request is not queued.
        not_queued,
        /// The edit id was applied before with another prompt.
        conflict,
    };

    /// Replaces the prompt of a queued request. Applying the same `edit_id` again is a no-op,
    /// and applying it with another prompt is a conflict.
    pub fn replace(self: *Session, options: ReplaceOptions) Error!ReplaceResult {
        if (self.status == .closed) return error.Closed;
        self.command(
            .{
                .type = "replace",
                .request_id = options.request_id,
                .edit_id = options.edit_id,
                .text = options.prompt,
            },
        ) catch |err| return switch (err) {
            error.NotQueued => .not_queued,
            error.Conflict => .conflict,
            else => err,
        };
        return .replaced;
    }

    fn anyQueued(self: *const Session) bool {
        for (self.requests.values()) |request| if (request.status == .queued) return true;
        return false;
    }

    /// Performs the engine's operations until it publishes an event, and returns the event.
    /// Returns null once the engine waits for nothing. The event lives until the next call. A
    /// journal append that fails stops the engine with its request open, as a crash does, so the
    /// session closes and this returns `error.Closed`. A session opened on the same store resumes
    /// the request. An event log append that fails closes the session the same way, and so does
    /// the cancelation of the task that calls it.
    ///
    /// After `yield`, or once `Options.deadline_ms` passed, it returns the events up to the
    /// running request's `run_yielded` or end, then closes the session and returns null.
    pub fn next(self: *Session) Error!?Event {
        return self.nextEvent(false);
    }

    fn nextEvent(self: *Session, waiting_child: bool) Error!?Event {
        if (self.status == .closed) return error.Closed;
        if (self.engine.stopped and !self.engine.yielded) {
            self.close();
            return error.Closed;
        }
        self.release();
        while (true) {
            // Every wait of a canceled task ends at once, so a turn that went on would spin.
            self.io.checkCancel() catch {
                self.close();
                self.io.recancel();
                return error.Closed;
            };
            if (self.pulse) |*pulse| if (pulse.due(self.io)) {
                pulse.beat(self.io);
                if (self.status == .closed) return error.Closed;
            };
            try self.checkLost();
            try self.checkDeadline();
            self.boundStore();
            std.debug.assert(self.event_head <= self.events.items.len);
            std.debug.assert(self.op_head <= self.ops.items.len);
            if (self.event_head < self.events.items.len) {
                const bytes = self.events.items[self.event_head];
                self.event_head += 1;
                self.current = bytes;
                errdefer self.close();
                if (self.event_logged < self.event_head) {
                    if (self.store != null) try self.commitRoot(bytes);
                    self.event_logged = self.event_head;
                }
                var event = try event_mod.parse(self.scratch.allocator(), bytes);
                event.live = self.client.stream != null and event.payload.delta();
                try self.track(event);
                try self.fold(event);
                return event;
            }
            self.events.clearRetainingCapacity();
            self.event_head = 0;
            self.event_logged = 0;
            // A yield stopped the engine, and every record it made is stored.
            if (self.engine.yielded) {
                self.close();
                return null;
            }
            // So did a record it had no memory for, and its turn stays open for another session.
            if (self.engine.stopped) {
                self.close();
                return error.Closed;
            }
            if (try self.serveInbox(true)) continue;
            const next_child = self.nextChild() catch |err| {
                self.close();
                return err;
            };
            if (next_child) |event| {
                if (self.publish_children) try self.fold(event);
                if (self.publish_children or waiting_child) return event;
                self.release();
                continue;
            }
            // The root's mail: a completion starts a turn once the engine is idle.
            if (self.agents) |t| if (try t.root().serve(self.engine) > 0) continue;
            _ = self.engine.poll();
            if (self.events.items.len != 0) continue;
            if (self.engine.stopped and !self.engine.yielded) continue;
            if (self.op_head == self.ops.items.len) {
                self.ops.clearRetainingCapacity();
                self.op_head = 0;
                if (self.model.flight != null) {
                    if (self.owner != null and !self.model.landed()) continue;
                    try self.model.land(self.gpa, self.engine);
                    continue;
                }
                if (try self.timers.fireDue(self.engine, self.io)) continue;
                if (try self.host_calls.finishEnded(self)) continue;
                if (comptime engine.serves(.codex)) if (self.remote.busy()) {
                    const until = self.callDeadline();
                    if (self.owner) |*owner| {
                        self.fence() catch |err| return self.ownerFailed(err);
                        self.remote.lease.store(@intCast(owner.dispatchUntil()), .release);
                    }
                    try self.remote.finish(self.engine, until);
                    continue;
                };
                if (self.held) |id| {
                    const w = &self.workspace.?;
                    if (try host.drive.pushNotices(self.engine, w) > 0 or !w.busy()) {
                        self.held = null;
                        try self.engine.complete(id, 0, "");
                        continue;
                    }
                    const until = self.callDeadline();
                    _ = w.waitForNotice(if (until) |t| .{ .deadline = t } else .none);
                    continue;
                }
                // Calls run only on the workspace.
                if (self.calls.len > 0) {
                    try self.calls.finishFirst(
                        self.engine,
                        &self.workspace.?,
                        self.callDeadline(),
                    );
                    continue;
                }
                if (self.host_calls.busy()) {
                    self.host_calls.wait(self.io, self.callDeadline());
                    continue;
                }
                if (self.timers.len > 0) {
                    // A retry can wait for minutes, longer than a pulse may.
                    try self.timers.sleep(self.io, self.pulse != null);
                    continue;
                }
                // While an agent runs, its completion may start another turn, as `zeptos exec`
                // waits for it.
                // With an inbox, it serves the inbox and renews the lease every 100 ms meanwhile,
                // so a prompt or a cancel sent there does not wait for the agents to end.
                if (self.agents) |t| switch (t.awaitRootUntil(
                    self.callDeadline(),
                )) {
                    .woke, .timeout => continue,
                    .idle => {},
                };
                try self.checkLost();
                // A message queued meanwhile runs before `next` reports the engine idle.
                if (try self.serveInbox(false)) continue;
                return null;
            }
            if (self.owner != null and
                !self.model.ready(&self.net, &self.ops, self.op_head)) continue;
            const op = self.ops.items[self.op_head];
            self.op_head += 1;
            defer op.free(self.gpa);
            // An operation that ran out of memory is lost to the engine, which would wait for it
            // forever, so the session closes as after a lost event.
            self.perform(op) catch |err| {
                if (err == error.OutOfMemory) self.close();
                return err;
            };
        }
    }

    /// Runs the request `request_id` until it ends, and returns it. Events it publishes on the
    /// way are dropped.
    pub fn wait(self: *Session, request_id: []const u8) Error!Request {
        // A closed session has no engine, and TypeScript's `wait` rejects on one too. `get` still
        // returns its requests.
        if (self.status == .closed) return error.Closed;
        // A request the engine resumed is known before `next` reports its `running`, as
        // TypeScript's `create` reports it before it returns.
        const known = self.requests.get(
            request_id,
        ) orelse if (self.engine.knows(request_id)) null else return error.RequestNotFound;
        if (known) |request| if (!request.status.open()) return request;
        while (try self.next()) |_| {
            if (self.requests.get(request_id)) |request| if (!request.status.open()) break;
        }
        const request = self.requests.get(request_id) orelse return error.RequestNotFound;
        // A yield closed the session with the request open, as TypeScript's `wait` rejects.
        if (request.status.open() and self.status == .closed) return error.Closed;
        return request;
    }

    /// Stops the session at a safe point and closes it, as TypeScript's `yield` does. The
    /// running request stops before its next model call after the first this process sent,
    /// once no tool call, cell, or steer is open, or at its end. No queued request starts.
    /// Every record is stored, so a session opened on the same store continues the request
    /// without a repeated model call or an interrupted tool call. Runs until then, and drops
    /// the events on the way. Returns `error.InvalidCommand` without the client's `store` or with
    /// `max_depth`.
    pub fn yield(self: *Session) Error!void {
        if (self.status == .closed) return error.Closed;
        if (!self.yield_sent) try self.command(.{ .type = "yield" });
        self.yield_sent = true;
        while (try self.next()) |_| {}
    }

    /// Asks the engine to yield once `Options.deadline_ms` passed.
    fn checkDeadline(self: *Session) Error!void {
        const deadline = self.deadline_ms orelse return;
        if (self.yield_sent) return;
        const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        if (now < deadline) return;
        self.yield_sent = true;
        try self.command(.{ .type = "yield" });
    }

    /// Returns the request `request_id`, or null when the session has none. With a store, the
    /// session holds the requests its log ended in earlier processes too.
    pub fn get(self: *const Session, request_id: []const u8) ?Request {
        return self.requests.get(request_id);
    }

    pub const CancelOptions = struct {
        /// Whether the next prompt tells the model that the turn was interrupted. False suits a
        /// turn that the host ends itself, such as one whose question the next prompt answers.
        note: bool = true,
        /// The request to cancel. Null cancels every queued and running request.
        request_id: ?[]const u8 = null,
    };

    /// Cancels the request `request_id` and returns it, or null when the session has none.
    /// Without an id, cancels every queued request and then the running one, and returns the
    /// running one, or null when none runs. The TypeScript package returns every request it
    /// cancelled, which a Zig caller reads with `get`. A running request ends `cancelled` at the
    /// engine's next step, and a queued one leaves the queue at once. `next` and `wait` report
    /// both. Until an interrupted turn's named hand confirms the workspace, cancellation of
    /// that turn returns `error.Busy`.
    pub fn cancel(self: *Session, options: CancelOptions) Error!?Request {
        if (self.status == .closed) return error.Closed;
        const id = options.request_id orelse {
            // The queued requests first, so none starts when the running one ends.
            for (self.requests.values()) |request| if (request.status == .queued) {
                _ = try self.cancel(.{ .note = options.note, .request_id = request.id });
            };
            const running = self.running orelse return null;
            return self.cancel(.{ .note = options.note, .request_id = running });
        };
        const request = self.requests.get(id) orelse return null;
        if (!request.status.open()) return request;
        try self.prepareCancel();
        // The engine may have ended it already, with its events not yet returned by `next`.
        self.command(.{
            .type = "cancel",
            .request_id = id,
            .note = options.note,
        }) catch |err| switch (err) {
            error.NotQueued => {},
            else => return err,
        };
        return self.requests.get(id);
    }

    // A stop needs the interrupted turn's journal open (J12). Polling at session open would
    // pass the first yield check before the caller can request a yield (J13).
    fn prepareCancel(self: *Session) Error!void {
        if (self.engine.phase != .queued) return;
        _ = self.engine.poll();
        try self.checkLost();
    }

    /// Compacts the conversation into a summary the model continues from, and returns `.busy`
    /// without compacting while a request is queued or
    /// running, as the TypeScript package does. Runs until the compaction ends, and drops its
    /// events. Returns `error.CompactionFailed` when the summary call fails.
    pub fn compact(self: *Session) Error!CompactResult {
        if (self.status == .closed) return error.Closed;
        const random = uuid(self.io);
        const id: []const u8 = &random;
        self.command(.{ .type = "compact", .request_id = id }) catch |err| return switch (err) {
            error.Busy => .busy,
            // History holds nothing to summarize besides an earlier summary.
            error.NoRun => .compacted,
            else => err,
        };
        while (try self.next()) |event| {
            if (!std.mem.eql(u8, event.request_id, id)) continue;
            switch (event.payload) {
                .model_compaction_completed => {
                    // The run ends after its journal write, as TypeScript's `compact` awaits
                    // `state.writing`, so a later `send` starts at once instead of queueing.
                    while (self.engine.manual) _ = try self.next() orelse break;
                    return .compacted;
                },
                .model_compaction_failed => return error.CompactionFailed,
                else => {},
            }
        }
        return error.CompactionFailed;
    }

    pub const SettingsOptions = struct {
        /// The model the requests that start after this call run. Null keeps the current one.
        model: ?[]const u8 = null,
        /// The harness the requests after this call run, with `model`, which it requires.
        /// Null keeps the current one.
        harness: ?Harness = null,
        /// The id of the client's provider that serves `harness`. Null keeps the current one.
        provider: ?[]const u8 = null,
    };

    /// Changes settings for the requests that start after this call. A running request keeps
    /// its model to its end, and a queued one starts on the new model. History, the journal,
    /// and the queue stay. On the `claude` harness, the next prompt carries the environment
    /// message again, naming the new model.
    ///
    /// Another `harness` or `provider` needs an idle session and returns `error.Busy` otherwise,
    /// since a running turn's requests carry what only its provider may read. History,
    /// written in the old harness's wire shape, becomes one message that holds its transcript,
    /// without reasoning or images, and a journaled session stores it in one checkpoint. A
    /// session reopened on that store names the new harness, since the old one's resume returns
    /// `error.Conflict`. A session with hands, agents, hooks, structured output, or Code Mode
    /// switches only to a harness that offers them. TypeScript's `session.settings` takes the
    /// model only.
    ///
    /// A session that holds a lease keeps the model of a switch without `harness` in its store. It
    /// reopens on that model while its `model` option stays the same.
    pub const SettingsError = Error || error{
        /// The provider's `plan` names no login this build reads.
        NoLogin,
    };

    pub fn settings(self: *Session, options: SettingsOptions) SettingsError!void {
        if (self.status == .closed) return error.Closed;
        const harness = options.harness orelse {
            if (options.provider != null) return error.InvalidCommand;
            const model = options.model orelse return;
            try self.switchModel(model);
            return self.keepModel(model);
        };
        const model = options.model orelse return error.InvalidCommand;
        const hands = self.hand != null or self.default_hand != null;
        if (hands and harness == .plain) return error.HandUnavailable;
        var net: ?host.net.Net = null;
        var identity: ?[]const u8 = null;
        var plan = self.plan;
        const providers = self.client.options.providers;
        const at = if (options.provider) |id| (for (providers, 0..) |p, i| {
            if (std.mem.eql(u8, p.id, id)) break i;
        } else return error.UnknownProvider) else self.provider_at;
        const provider = &providers[at];
        const target = try self.targetOf(provider, model, harness);
        // A provider that serves several protocols may serve each at its own base URL.
        if (options.provider != null or (provider.definition != null and harness != self.harness)) {
            if (self.engine.phase != .idle) return error.Busy;
            identity = try identityOf(self.data.allocator(), provider.*);
            net = .init(self.gpa, self.io, target.net);
            net.?.session = self.id;
            net.?.deadlines = self.client.options.deadlines;
            net.?.limiter = provider.limiter orelse &self.client.limiters[at];
            plan = provider.plan != null;
            if (provider.plan) |p| if (!(net.?.useLogin(.{
                .home = p.home,
                .name = if (p.kind == .claude) "claude.json" else "chatgpt.json",
                .issuer = if (p.kind == .claude) host.login.claude else host.login.chatgpt,
            }) catch false)) {
                net.?.deinit();
                return error.NoLogin;
            };
        }
        errdefer if (net) |*n| n.deinit();
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rules = try self.loadRules(arena.allocator(), harness);
        try self.command(.{
            .type = "switch",
            .model = model,
            .harness = @tagName(harness),
            .provider = identity,
            .context_window_tokens = self.windowOf(target),
            .price = provider.price(model),
            .instructions = rules.instructions,
            .skills = rules.skills,
        });
        // A login shapes each request, so the engine learns whether the new provider has one.
        if (plan != self.plan) try self.command(.{ .type = "settings", .plan = plan });
        if (net) |n| {
            self.net.deinit();
            self.net = n;
            self.plan = plan;
        }
        if (self.workspace) |*w| {
            w.codex = offersCodex(harness);
            w.background = harness != .grok;
            if (w.codex) w.model = try self.data.allocator().dupe(u8, model);
        }
        if (hands) {
            self.hand_context.harness = @tagName(harness);
            self.hand_context.output_token_budget = @import(
                "core",
            ).remote.outputTokenBudget(@tagName(harness), model);
        }
        self.harness = harness;
        self.provider_at = @intCast(at);
    }

    fn switchModel(self: *Session, model: []const u8) SettingsError!void {
        const provider = &self.client.options.providers[self.provider_at];
        // The session stays on its base URL, so the model must be one that harness serves.
        const target = try self.targetOf(provider, model, self.harness);
        return self.command(.{
            .type = "switch",
            .model = model,
            .context_window_tokens = self.windowOf(target),
            .price = provider.price(model),
        });
    }

    /// Where `model` runs on `provider`, for a switch.
    fn targetOf(
        self: *const Session,
        provider: *const Provider,
        model: []const u8,
        harness: Harness,
    ) SettingsError!Target {
        std.debug.assert(self.provider_at < self.client.options.providers.len);
        return Target.of(provider, model, harness) catch |err| switch (err) {
            error.HarnessUnavailable => error.HarnessUnavailable,
            // `model` is not null.
            error.NoModel => unreachable,
        };
    }

    /// The window a switch names: none when the caller set one, which every model keeps, and 0 for
    /// a model whose window the provider does not know, which drops the last model's.
    fn windowOf(self: *const Session, target: Target) ?u32 {
        if (self.window_set) return null;
        return target.context_window;
    }

    /// The name the engine knows `provider` by, which decides whose reasoning a request may hold:
    /// its id and its base URL, since every server of `openaiCompatible` has the same id.
    fn identityOf(arena: std.mem.Allocator, provider: Provider) error{OutOfMemory}![]const u8 {
        std.debug.assert(provider.id.len > 0);
        return arena.print("{s} {s}", .{ provider.id, provider.base_url });
    }

    /// The rules and skills `harness` sends, in `arena`, or none when the session reads none.
    fn loadRules(
        self: *Session,
        arena: std.mem.Allocator,
        harness: Harness,
    ) error{OutOfMemory}!host.workspace.rules.Rules {
        std.debug.assert(!self.rules or self.workspace != null);
        if (!self.rules) return .{};
        return self.workspace.?.loadRules(arena, switch (harness) {
            .claude => .claude,
            .codex => .codex,
            // The grok and gemini harnesses' texts are zeptos's own, so they read the same files.
            .generic, .grok, .gemini => .generic,
            .plain => return .{},
        }, self.shared_skills);
    }

    /// Sends the session's settings, and returns those an agent's session shares: without the
    /// closing brace, the session id, the journal flag, or the plugin tools that agents cannot call.
    /// They live as long as the session.
    fn openSettings(
        self: *Session,
        options: Options,
        facts: host.environment.Environment,
        known: host.tree.Known,
    ) engine.Error![]const u8 {
        const prefix = try self.sharedSettings(options, facts, .{
            .provider = self.provider,
            .plan = self.plan,
            .code_mode = self.cells != null,
            .agents = if (options.max_depth == 0) &.{} else try self.agentProviders(
                self.data.allocator(),
                self.opened.provider,
                self.opened.harness,
            ),
        });
        var bytes: std.Io.Writer.Allocating = .init(self.gpa);
        defer bytes.deinit();
        writeOwn(&bytes.writer, self, prefix, known) catch return error.OutOfMemory;
        try self.engine.command(bytes.written());
        return self.agentSettings(prefix);
    }

    /// `shared` with the plugin tools that an agent's own loop runs: those that `agents` marks, and
    /// `run_on_hand`.
    fn agentSettings(self: *Session, shared: []const u8) error{OutOfMemory}![]const u8 {
        var bytes: std.Io.Writer.Allocating = .init(self.gpa);
        defer bytes.deinit();
        bytes.writer.writeAll(shared) catch return error.OutOfMemory;
        writeTools(&bytes.writer, self.client, .agents) catch return error.OutOfMemory;
        if (bytes.written().len == shared.len) return shared;
        return self.data.allocator().dupe(u8, bytes.written());
    }

    /// What a node's settings name of its provider.
    const On = struct {
        /// `identityOf` the provider.
        provider: []const u8,
        plan: bool,
        code_mode: bool,
        /// What `spawn_agent` lists. Empty leaves its `provider` out.
        agents: []const AgentProvider = &.{},
    };

    /// The settings that the nodes on one provider and `options.harness` share.
    fn sharedSettings(
        self: *Session,
        options: Options,
        facts: host.environment.Environment,
        on: On,
    ) error{OutOfMemory}![]const u8 {
        // A model without a workspace learns the sandbox's tools from their declaration.
        const workspace = self.workspace != null or self.hand != null or self.default_hand != null;
        const declared: ?[]u8 = if (comptime !engine.serves(.codex) and !engine.serves(.claude))
            null
        else if (self.cells != null and !workspace) try sandbox.declaration(self.gpa) else null;
        defer if (declared) |d| self.gpa.free(d);
        var shared: std.Io.Writer.Allocating = .init(self.gpa);
        defer shared.deinit();
        writeSettings(&shared.writer, self, options, facts, declared, on) catch
            return error.OutOfMemory;
        shared.writer.undo(1);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rules = try self.loadRules(arena.allocator(), options.harness.?);
        if (rules.instructions.len + rules.skills.len > 0) {
            const text = std.json.Stringify.valueAlloc(arena.allocator(), rules, .{}) catch
                return error.OutOfMemory;
            std.debug.assert(text[0] == '{');
            shared.writer.print(",{s}", .{text[1 .. text.len - 1]}) catch return error.OutOfMemory;
        }
        return self.data.allocator().dupe(u8, shared.written());
    }

    /// The settings only this session has, after `prefix`.
    fn writeOwn(
        w: *std.Io.Writer,
        self: *const Session,
        prefix: []const u8,
        known: host.tree.Known,
    ) std.Io.Writer.Error!void {
        try w.writeAll(prefix);
        // Each agent takes the window and the price of its own model.
        if (known.window > 0) try w.print(",\"context_window_tokens\":{d}", .{known.window});
        if (known.price.len > 0) try w.print(",\"price\":{f}", .{std.json.fmt(known.price, .{})});
        if (self.default_hand) |name| {
            try w.writeAll(",\"default_hand\":");
            try std.json.Stringify.value(name, .{}, w);
        }
        try w.writeAll(",\"session_id\":");
        try std.json.Stringify.value(self.id, .{}, w);
        if (self.client.options.store != null) try w.writeAll(",\"journal\":true");
        try writeTools(w, self.client, .session);
        try w.writeByte('}');
    }

    const Callers = enum { session, agents };

    /// Writes the plugin tools that `callers` can call and the MCP servers that serve them, each
    /// after a comma. Nothing without one.
    fn writeTools(
        w: *std.Io.Writer,
        client: *const Client,
        callers: Callers,
    ) std.Io.Writer.Error!void {
        var tools = false;
        // In plugin order, then the defaults that joined, as the model sees them.
        for (client.routes.items) |r| {
            if (callers == .agents and !client.sharesTool(r)) continue;
            try w.writeAll(if (tools) "," else ",\"tools\":[");
            tools = true;
            var json: std.json.Stringify = .{ .writer = w };
            try writeTool(&json, r.name, r.tool);
        }
        if (tools) try w.writeByte(']');
        var servers = false;
        for ([_][]const plugin.Plugin{
            client.options.plugins,
            client.options.defaults,
        }) |list| for (list) |p| for (p.servers) |server| {
            if (callers == .agents) for (client.routes.items) |r| {
                if (r.tool.agents and std.mem.eql(u8, r.tool.server, server.name)) break;
            } else continue;
            try w.writeAll(if (servers) "," else ",\"servers\":[");
            servers = true;
            var json: std.json.Stringify = .{ .writer = w };
            try json.beginObject();
            try json.objectField("name");
            try json.write(server.name);
            try json.objectField("instructions");
            try json.write(server.instructions);
            try json.endObject();
        };
        if (servers) try w.writeByte(']');
    }

    /// Writes `tool` as the model sees it, under `name`.
    fn writeTool(
        json: *std.json.Stringify,
        name: []const u8,
        tool: *const plugin.Tool,
    ) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("name");
        try json.write(name);
        try json.objectField("description");
        try json.write(tool.description);
        // The schema goes to the engine as the host wrote it.
        try json.objectField("input_schema");
        try json.beginWriteRaw();
        try json.writer.writeAll(tool.input_schema);
        json.endWriteRaw();
        try json.objectField("effect");
        try json.write(@tagName(tool.effect));
        if (tool.waits) {
            try json.objectField("waits");
            try json.write(true);
        }
        if (tool.server.len > 0) {
            try json.objectField("server");
            try json.write(tool.server);
        }
        try json.endObject();
    }

    fn writeSettings(
        w: *std.Io.Writer,
        self: *const Session,
        options: Options,
        facts: host.environment.Environment,
        declared: ?[]const u8,
        on: On,
    ) std.Io.Writer.Error!void {
        const client = self.client.options;
        var json: std.json.Stringify = .{
            .writer = w,
            .options = .{ .emit_null_optional_fields = false },
        };
        try json.beginObject();
        // Null options keep the engine's defaults.
        try put(&json, "type", "settings");
        try put(&json, "harness", @tagName(options.harness.?));
        try put(&json, "model", options.model);
        try put(&json, "provider", on.provider);
        if (on.plan) try put(&json, "plan", true);
        try put(&json, "system", options.system);
        try put(&json, "max_tokens", options.max_tokens);
        if (options.effort) |effort| try put(&json, "effort", @tagName(effort));
        if (options.output_schema) |schema| {
            try json.objectField("output_schema");
            try json.beginWriteRaw();
            try json.writer.writeAll(schema);
            json.endWriteRaw();
        }
        try put(&json, "permission_mode", @tagName(client.permission_mode));
        // R3: the retry jitter's seed, from entropy unless the client fixes it.
        try put(&json, "retry_seed", client.retry_seed orelse seed: {
            var bytes: [4]u8 = undefined;
            self.io.random(&bytes);
            break :seed std.mem.readInt(u32, &bytes, .little);
        });
        try put(&json, "parallel_tools", client.parallel_tools);
        if (client.eager_calls) try put(&json, "eager_calls", true);
        try put(&json, "date", facts.date);
        try put(&json, "timezone", facts.timezone);
        if (options.max_depth > 0) try put(&json, "max_depth", options.max_depth);
        if (options.relative_addressing) try put(&json, "relative_addressing", true);
        if (options.agent_labels.len > 0) try put(&json, "agent_labels", options.agent_labels);
        if (on.agents.len > 0) try put(&json, "agent_providers", on.agents);
        if (options.resource_id) |id| try put(&json, "resource_id", id);
        if (on.code_mode) try put(&json, "orchestration", "code-mode");
        if (self.client.stream) |s| {
            try put(&json, "live_deltas", true);
            try put(&json, "tool_input_deltas", s.tool_input);
        }
        if (options.nested_events) try put(&json, "nested_events", true);
        if (options.compaction orelse client.compaction) |c| try put(
            &json,
            "context_window_tokens",
            c.window_tokens,
        );
        // The environment the harness describes is the workspace's, so a session without one
        // keeps the engine's defaults, and its harness offers none of its own tools, which
        // nothing could run, as the TypeScript package does.
        if (self.workspace != null or self.hand != null or self.default_hand != null) {
            inline for (.{ "is_git", "os_version", "platform", "shell" }) |name| try put(
                &json,
                name,
                @field(facts, name),
            );
            // The model works in the hand's workspace, so the environment names that directory.
            try put(
                &json,
                "workdir",
                if (self.hand) |h| h.workspace orelse facts.workdir else facts.workdir,
            );
        } else {
            try put(&json, "harness_tools", false);
            try put(&json, "sandbox_tools", declared);
        }
        // The hands summary comes from the hand's catalog, which a lazy hand has not sent.
        if (self.hand) |h| if (h.name.len > 0) {
            try put(&json, "hand_name", h.name);
            try put(&json, "hand_workspace", h.workspace);
            try put(&json, "hand_tools", h.tools);
        };
        try json.endObject();
    }

    /// Writes one field of a command, or nothing for a null value.
    fn put(json: *std.json.Stringify, name: []const u8, value: anytype) std.Io.Writer.Error!void {
        if (@typeInfo(@TypeOf(value)) == .optional) {
            if (value) |v| try put(json, name, v);
            return;
        }
        try json.objectField(name);
        try json.write(value);
    }

    fn command(self: *Session, value: anytype) Error!void {
        // The engine stopped with its turn open, so the session is over once `next` runs.
        if (self.engine.stopped) return error.Closed;
        var bytes: std.Io.Writer.Allocating = .init(self.gpa);
        defer bytes.deinit();
        std.json.Stringify.value(value, .{}, &bytes.writer) catch return error.OutOfMemory;
        try self.engine.command(bytes.written());
        // The engine publishes what the command decided before the next command arrives, as the
        // TypeScript bridge polls after each command (`bindings/ts/src/internal/Engine.ts`), so
        // a request sent first is accepted before one sent after it is queued. The operations
        // it asks for wait for `next`.
        _ = self.engine.poll();
        try self.checkLost();
        // Commit queue decisions without driving a model call or consuming the caller's events.
        if (self.store != null) _ = try self.flushStores();
    }

    /// Closes the session once its sink lost an event or an operation.
    fn checkLost(self: *Session) error{ OutOfMemory, Closed }!void {
        if (self.store != null and self.locked.rejected.load(.acquire)) {
            self.close();
            return error.Closed;
        }
        if (self.agents) |t| if (t.historyFailed()) {
            self.close();
            return error.Closed;
        };
        if (!self.lost and !self.child_lost.load(.acquire)) return;
        self.close();
        return error.OutOfMemory;
    }

    /// Renews the lease and runs the messages the owner claims, each answered as `zeptos exec`
    /// answers them (`src/host/inbox.zig`). With `due`, reads the inbox at most every 100 ms.
    /// Returns whether it ran one.
    fn serveInbox(self: *Session, due: bool) Error!bool {
        const owner = if (self.owner) |*o| o else return false;
        var ran = false;
        if (self.mailbox) |mailbox| {
            if (mailbox.stopped()) return error.Closed;
            while (mailbox.take(owner.claimed)) |bytes| : (ran = true) {
                const answer = try self.answerFor(bytes, false);
                _ = self.engine.poll();
                try self.checkLost();
                _ = try self.flushStores();
                mailbox.reply(answer);
            }
        }
        while (true) {
            // A renewal moves the deadline of the reads after it.
            self.fence() catch |err| return self.ownerFailed(err);
            const polled = owner.poll(self.io, due and !ran) catch |err| return self.ownerFailed(err);
            const claim = polled orelse return ran;
            var word: [32]u8 = undefined;
            const answer = (try self.answerFor(claim.command, true)).text(&word);
            _ = self.engine.poll();
            try self.checkLost();
            _ = try self.flushStores();
            owner.answer(claim, answer) catch |err| return self.ownerFailed(err);
            ran = true;
        }
    }

    /// Another process took the lease, so the session closes before its next operation and
    /// stops the calls that run, as after a refused journal append (X1).
    /// So does a store that stayed silent until the lease's margin.
    fn ownerFailed(self: *Session, err: inbox.OwnerError) Error {
        const lost = err == error.StoreUnavailable and self.locked.silent();
        return switch (if (lost) error.LeaseLost else err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StoreUnavailable => error.StoreUnavailable,
            error.LeaseLost => {
                self.close();
                return error.Closed;
            },
        };
    }

    /// Runs one message's command and returns its answer. `claimed` is false for one from the
    /// mailbox, which the inbox's log holds no claim of.
    fn answerFor(self: *Session, command_bytes: []const u8, claimed: bool) Error!inbox.Answer {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const Head = struct { type: []const u8, request_id: ?[]const u8 = null, agent: ?u32 =
            null,
            text: []const u8 = "", steer: bool = false, model: []const u8 = "" };
        const head = std.json.parseFromSliceLeaky(
            Head,
            arena.allocator(),
            command_bytes,
            .{ .ignore_unknown_fields = true },
        ) catch return .invalid_command;
        const Type = enum { send, steer, cancel, replace, move, agent, @"switch" };
        const kind = std.meta.stringToEnum(Type, head.type) orelse return .invalid_command;
        if (kind == .@"switch") {
            if (claimed) _ = self.owner.?.existing(false);
            self.settings(.{ .model = head.model }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Closed => error.Closed,
                else => .invalid_command,
            };
            return .switched;
        }
        if (kind == .agent) {
            if (claimed) _ = self.owner.?.existing(false);
            const agent = head.agent orelse return .invalid_command;
            const t = self.agents orelse return .unknown_agent;
            if (head.request_id) |id| {
                _ = self.child().send(.{
                    .id = agent,
                    .prompt = head.text,
                    .steer = head.steer,
                    .request_id = id,
                }) catch |err| return switch (err) {
                    error.UnknownChild => .unknown_agent,
                    error.Conflict => .conflict,
                    error.InvalidCommand => .invalid_command,
                    error.ChildRefused => refused: {
                        const reason = self.children.get(agent).?.requests.get(id).?.refused.?;
                        if (std.mem.eql(u8, reason, "closing")) break :refused .closing;
                        if (std.mem.eql(u8, reason, "unread-full")) break :refused .unread_full;
                        break :refused .refused;
                    },
                    else => return err,
                };
                return .sent;
            }
            const refusal = try t.message(agent, head.text, head.steer) orelse return .sent;
            return switch (refusal) {
                .unknown, .self => .unknown_agent,
                .closing => .closing,
                .unread_full => .unread_full,
                else => .refused,
            };
        }
        // X6: a send that names a request the session holds is answered with it.
        const known = kind == .send and head.request_id != null and self.engine.knows(
            head.request_id.?,
        );
        if (if (claimed) self.owner.?.existing(known) else known) return .existing;
        if (kind == .cancel) try self.prepareCancel();
        const command_text = if (kind != .send) command_bytes else switch (try self.filled(
            arena.allocator(),
            command_bytes,
        )) {
            .command => |filled_text| filled_text,
            .refused => |word| return switch (word) {
                .invalid_command => .invalid_command,
                .too_large => .too_large,
            },
        };
        self.engine.command(command_text) catch |err| return switch (err) {
            error.QueueFull => .queue_full,
            error.NotQueued => .not_queued,
            error.NotRunning => .not_running,
            error.Conflict => .conflict,
            error.Busy => .busy,
            error.OutOfMemory => .out_of_memory,
            else => .invalid_command,
        };
        return switch (kind) {
            // A send with `steer` is steered into the running turn, or queued without one.
            .send => for (self.engine.requests.items) |request| {
                if (std.mem.eql(
                    u8,
                    request.id,
                    head.request_id.?,
                )) break if (request.state == .steered) .steered else .queued;
            } else .queued,
            .steer => .steered,
            .cancel => .cancelled,
            .replace => .replaced,
            .move => .moved,
            .agent, .@"switch" => unreachable,
        };
    }

    /// A command with the data of its prompt's files. A store that does not answer closes the
    /// session, as a refused append does, so the next process reads the claimed message again.
    fn filled(self: *Session, arena: std.mem.Allocator, bytes: []const u8) Error!files.Filled {
        var store = self.store.?;
        store.max_row_bytes = self.client.options.store.?.max_row_bytes;
        return files.fill(arena, store, self.id, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.close();
            return error.Closed;
        };
    }

    /// A file that a prompt of a shared session named, as base64 in `arena`, by the `sha256` of an
    /// `input_accepted` event's attachment. Null for one that the session's store does not hold,
    /// such as a file of a prompt that this session's own `send` took.
    pub fn file(self: *Session, arena: std.mem.Allocator, sha256: []const u8) Error!?[]const u8 {
        const store = self.store orelse return null;
        return files.load(arena, store, self.id, sha256) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
    }

    /// Points the codex tools at the model of the running request, which `settings` may have
    /// changed since the session opened. Earlier names stay in `data`, since a running call
    /// may still read one, so each switch keeps one name until the session ends.
    fn followModel(self: *Session) error{OutOfMemory}!void {
        const model = self.engine.model;
        if (self.hand != null and !std.mem.eql(u8, self.hand_context.model, model)) {
            self.hand_context.model = try self.data.allocator().dupe(u8, model);
            self.hand_context.output_token_budget = @import(
                "core",
            ).remote.outputTokenBudget(self.hand_context.harness, model);
        }
        if (self.workspace) |*w| if (w.codex and !std.mem.eql(u8, w.model, model)) {
            w.model = try self.data.allocator().dupe(u8, model);
        };
    }

    /// Frees the event `next` returned last.
    fn release(self: *Session) void {
        if (self.current) |bytes| self.gpa.free(bytes);
        self.current = null;
        _ = self.scratch.reset(.retain_capacity);
    }

    /// Keeps each request's status and result in step with its events.
    fn track(self: *Session, event: Event) Error!void {
        switch (event.payload) {
            .assistant_message => |p| {
                self.message.clearRetainingCapacity();
                try self.message.appendSlice(self.gpa, p.text);
            },
            .running, .run_started => {
                const request = self.requests.getPtr(event.request_id) orelse resumed: {
                    // A request a crash cut off starts again from the store, and an agent's
                    // completion starts one, both without a send.
                    const id = try self.data.allocator().dupe(u8, event.request_id);
                    try self.requests.put(self.gpa, id, .{ .id = id, .status = .running });
                    break :resumed self.requests.getPtr(id).?;
                };
                request.status = .running;
                self.running = request.id;
            },
            .result => |p| {
                // A request another process queued through the inbox ends here without a send,
                // as TypeScript's `Session` records it from the log.
                const request = self.requests.getPtr(event.request_id) orelse queued: {
                    const id = try self.data.allocator().dupe(u8, event.request_id);
                    try self.requests.put(self.gpa, id, .{ .id = id, .status = .cancelled });
                    break :queued self.requests.getPtr(id).?;
                };
                request.status = .cancelled;
                request.result = .{ .err = "cancelled" };
                request.steered = p.steered;
            },
            .run_completed, .run_failed => {
                const request = self.requests.getPtr(event.request_id) orelse return;
                const data = self.data.allocator();
                switch (event.payload) {
                    .run_completed => |p| {
                        request.status = .completed;
                        request.result = .{
                            .ok = .{
                                .message = try data.dupe(u8, self.message.items),
                                .model = try data.dupe(u8, p.model),
                                .usage = p.usage,
                                .output = if (p.output) |o| try data.dupe(u8, o) else null,
                            },
                        };
                    },
                    .run_failed => |p| {
                        request.status = if (p.status == .cancelled) .cancelled else .failed;
                        request.result = .{ .err = try data.dupe(u8, p.message) };
                    },
                    else => unreachable,
                }
                self.message.clearRetainingCapacity();
                if (self.running) |id| if (std.mem.eql(u8, id, event.request_id)) {
                    self.running = null;
                };
                // The end of a request, completed, failed, or cancelled,
                // stops its background tasks without a notice, as `zeptos exec` does at its end.
                if (self.workspace) |*w| w.reap();
                self.host_calls.stopAll();
                // Each turn ends on its hand with `CancelTurn`, so the hand counts the next turn.
                if (self.hand) |h| {
                    self.remote.stopAll();
                    self.remote.dropCells(h, self.id);
                    try h.endTurn(self.id);
                    // The hands `run_on_hand` reached end the turn too.
                    try self.endOffloads();
                    if (self.default_hand != null) self.hand = null;
                    // The tree's children read the turn from their threads when they open.
                    @atomicStore(
                        u32,
                        &self.hand_context.turn,
                        self.hand_context.turn + 1,
                        .monotonic,
                    );
                }
            },
            else => {},
        }
    }

    /// Asks the client's listeners for a hook operation and answers with what they returned.
    fn runHooks(self: *Session, op: Op) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const answer = try self.client.listeners.ask(
            arena.allocator(),
            .{ .session_id = self.id },
            op.payload,
        );
        return self.engine.complete(op.header.id, 0, answer);
    }

    /// `Sink.hooks` for the lead's engine.
    fn hookEvents(ctx: ?*anyopaque) u8 {
        const self: *const Session = @ptrCast(@alignCast(ctx.?));
        return self.client.listeners.events(false);
    }

    /// `host.drive.Hooks.events` for the session's agents.
    fn agentHooks(ctx: *anyopaque) u8 {
        const self: *const Session = @ptrCast(@alignCast(ctx));
        return self.client.listeners.events(true);
    }

    /// `host.drive.Hooks.ask`, from the thread that drives the agent.
    fn askAgent(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent: u32,
        payload: []const u8,
    ) error{OutOfMemory}![]const u8 {
        const self: *const Session = @ptrCast(@alignCast(ctx));
        std.debug.assert(agent != 0);
        const from: hooks.Origin = .{ .session_id = self.id, .agent_id = agent };
        return self.client.listeners.ask(arena, from, payload);
    }

    fn selectHand(self: *Session, op: Op) Error!void {
        std.debug.assert(op.header.kind == .select_hand);
        if (host.drive.cancelled(self.ops.items[self.op_head..], op.header.id)) return;
        self.hand = null;
        const h = try resolveHand(self, op.payload) orelse
            return self.engine.complete(op.header.id, 1, "Unknown hand");
        self.hand = h;
        self.selected = self.client.hands.getKey(op.payload).?;
        try self.engine.complete(op.header.id, 0, h.workspace orelse self.workdir);
    }

    /// Whether a turn can run on the hand `id`.
    fn selects(self: *const Session, id: []const u8) bool {
        return self.default_hand != null and self.client.hands.contains(id);
    }

    // A restored child and its parent can need the same connection before either attaches.
    fn resolveHand(ctx: *anyopaque, name: []const u8) error{OutOfMemory}!?*host.hand.Hand {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const w = self.client.hands.get(name) orelse return null;
        std.debug.assert(self.workspace == null);
        self.attach_mutex.lockUncancelable(self.io);
        defer self.attach_mutex.unlock(self.io);
        if (self.attached.get(name)) |h| return h;
        const target = w.hand.?;
        try self.attached.ensureUnusedCapacity(self.gpa, 1);
        const h = self.attach(target) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.Canceled) self.io.recancel();
            return null;
        };
        self.attached.putAssumeCapacityNoClobber(target.id.?, h);
        return h;
    }

    fn perform(self: *Session, op: Op) Error!void {
        switch (op.header.kind) {
            .select_hand => try self.selectHand(op),
            .fetch, .read, .close => {
                op.check();
                try self.model.land(self.gpa, self.engine);
                try self.net.perform(self.engine, op.header, op.payload);
            },
            .hook => try self.runHooks(op),
            .tool, .permit => {
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const call = parseCall(
                    arena.allocator(),
                    op.payload,
                    self.running orelse "",
                    self.id,
                ) catch |err|
                    return self.engine.complete(op.header.id, 1, try host.drive.callText(err));
                if (op.header.kind == .permit) {
                    const permit = self.client.options.permit orelse
                        return self.engine.complete(op.header.id, 1, no_permit);
                    const reason = permit.call(
                        permit.ctx,
                        call,
                    ) orelse return self.engine.complete(op.header.id, 0, "");
                    return self.engine.complete(op.header.id, 1, reason);
                }
                if (host.drive.cancelled(self.ops.items[self.op_head..], op.header.id)) return;
                self.fence() catch |err| return self.ownerFailed(err);
                if (self.owner) |*owner|
                    self.remote.lease.store(@intCast(owner.dispatchUntil()), .release);
                if (self.agents) |t| if (host.drive.agentTool(op.payload)) {
                    const reply = try t.root().call(self.engine, arena.allocator(), op.payload);
                    // An agent whose log refused a row did not answer, so the call stays open.
                    try self.checkLost();
                    _ = try self.flushStores();
                    return self.engine.complete(op.header.id, @intFromBool(reply.err), reply.text);
                };
                if (comptime engine.serves(.codex)) if (self.client.offloads(call.name))
                    return self.offload(op);
                if (self.client.route(call.name)) |r| {
                    if (r.tool.waits) return self.host_calls.start(self, r, op);
                    // A tool that a cancelation cut has no result yet, so its call stays open.
                    const result = self.runPluginTool(r, call) catch |err| switch (err) {
                        error.Canceled => return self.io.recancel(),
                        error.OutOfMemory => |e| return e,
                    };
                    // A background task that ended during the call is written after its results.
                    if (self.workspace) |*w| _ = try host.drive.pushNotices(self.engine, w);
                    return self.engine.complete(
                        op.header.id,
                        @intFromBool(result.is_error),
                        result.text,
                    );
                }
                try self.followModel();
                if (comptime engine.serves(.codex)) if (self.hand) |h| {
                    h.beginTurn();
                    return host.drive.handOp(
                        self.engine,
                        h,
                        self.hand_context,
                        op.header,
                        op.payload,
                        if (op.header.flags == engine.cell_flag)
                            try self.hostTools(call.arena)
                        else
                            null,
                        &self.remote,
                    );
                };
                const w = if (self.workspace) |*w| w else return self.engine.complete(
                    op.header.id,
                    1,
                    try call.arena.print("No tool named {s} is available.", .{call.name}),
                );
                // Workspace calls of a batch run together, as `zeptos` runs them
                // (`src/host/drive.zig`).
                if (self.calls.len == host.drive.max_running) try self.calls.finishFirst(
                    self.engine,
                    w,
                    null,
                );
                try self.calls.startCall(
                    self.engine,
                    w,
                    op.header.id,
                    call.name,
                    call.input,
                    call.call_id,
                );
            },
            .cancel => {
                // The engine drops a late answer to a cancelled hold.
                if (self.held == op.header.stream) self.held = null;
                self.timers.cancel(op.header.stream);
                self.remote.stop(op.header.stream);
                self.host_calls.stop(op.header.stream);
                if (self.workspace) |*w| self.calls.stop(w, op.header.stream);
                if (comptime engine.serves(
                    .codex,
                ) or engine.serves(.claude)) if (self.cells) |*c| c.cancel(op.header.stream);
                if (comptime engine.serves(.codex)) if (self.hand) |h|
                    self.remote.dropCell(h, self.id, op.header.stream);
            },
            // Plugin tools run no background work, so only the workspace can have a notice.
            .hold => {
                std.debug.assert(self.held == null);
                // `next`'s loop pushes the notices and answers it.
                if (self.workspace != null) {
                    self.held = op.header.id;
                    return;
                }
                try self.engine.complete(op.header.id, 0, "");
            },
            // A `cancel` between `next` calls, such as after the retrying event, drops the timer.
            .wait => try self.timers.arm(
                self.engine,
                self.io,
                op.header,
                op.payload,
                self.ops.items[self.op_head..],
            ),
            .store => try self.append(op),
            .cell => if (comptime !engine.serves(
                .codex,
            ) and !engine.serves(
                .claude,
            )) unreachable else if (self.cells) |*c| {
                if (comptime engine.serves(.codex)) if (c.limits.on_hand) if (self.hand) |h| {
                    const later = self.ops.items[self.op_head..];
                    if (host.drive.cancelled(later, op.header.id)) return;
                    self.fence() catch |err| return self.ownerFailed(err);
                    if (self.owner) |*owner|
                        self.remote.lease.store(@intCast(owner.dispatchUntil()), .release);
                    try self.followModel();
                    h.beginTurn();
                    const at = op.header.id;
                    return self.remote.startCell(h, self.hand_context, at, op.payload, c.limits);
                };
                try c.perform(self.engine, op.header.id, op.payload);
            } else try self.engine.complete(
                op.header.id,
                2,
                "{\"error\":\"This host runs no cells.\"}",
            ),
        }
    }

    /// Runs a `run_on_hand` call beside the turn's other calls, so a cancel stops it.
    fn offload(self: *Session, op: Op) Error!void {
        const h = self.hand orelse
            return self.engine.complete(op.header.id, 1, "This turn has no hand.");
        try self.followModel();
        h.beginTurn();
        return host.drive.offloadOp(self.engine, h, self.hand_context, op.header, op.payload, .{
            .ctx = self,
            .resolve = resolveHand,
            .own = self.selected,
        }, &self.remote);
    }

    /// Ends the turn on each hand it reached besides its own.
    fn endOffloads(self: *Session) error{OutOfMemory}!void {
        if (self.client.offload == null) return;
        var used: std.ArrayList(*host.hand.Hand) = .empty;
        defer used.deinit(self.gpa);
        {
            // An agent that outlives the turn can attach a hand meanwhile.
            self.attach_mutex.lockUncancelable(self.io);
            defer self.attach_mutex.unlock(self.io);
            var hands = self.attached.valueIterator();
            while (hands.next()) |h| if (h.*.inTurn()) try used.append(self.gpa, h.*);
        }
        for (used.items) |h| try h.endTurn(self.id);
    }

    /// The plugin tools a cell on the hand calls through callbacks, in plugin order, or null
    /// without any.
    fn hostTools(self: *Session, arena: std.mem.Allocator) error{OutOfMemory}!?host.hand.HostTools {
        if (self.client.tools.count() == 0) return null;
        var names: std.ArrayList([]const u8) = .empty;
        for (self.client.routes.items) |r| try names.append(arena, r.name);
        return .{ .names = names.items, .ctx = self, .run = runHostTool };
    }

    /// Runs one callback's plugin tool as a direct call runs it.
    fn runHostTool(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    ) error{OutOfMemory}!host.hand.HostResult {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const result = self.runPluginTool(
            self.client.route(name).?,
            .{
                .call_id = call_id,
                .name = name,
                .input = input,
                .request_id = self.running orelse "",
                .session_id = self.id,
                .arena = arena,
            },
        ) catch |err| switch (err) {
            error.Canceled => {
                self.io.recancel();
                return .{ .text = @errorName(err), .failed = true };
            },
            error.OutOfMemory => |e| return e,
        };
        return .{ .text = result.text, .failed = result.is_error };
    }

    /// `host.drive.HostTools.offers`. `run_on_hand` runs on the hands instead.
    fn offersAgent(ctx: *anyopaque, name: []const u8) bool {
        const self: *const Session = @ptrCast(@alignCast(ctx));
        const r = self.client.route(name) orelse return false;
        return r.tool.agents;
    }

    const no_permit = "No permit handler is configured, so this call was denied.";

    /// `host.drive.Permit.call`, on a task of the agent's loop.
    fn permitAgent(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        session_id: []const u8,
        call: host.drive.Call,
    ) ?[]const u8 {
        const self: *const Session = @ptrCast(@alignCast(ctx));
        const permit = self.client.options.permit orelse return no_permit;
        return permit.call(permit.ctx, .{
            .call_id = call.id,
            .operation_id = call.operation_id,
            .name = call.name,
            .input = call.input,
            .request_id = "",
            .session_id = session_id,
            .arena = arena,
        });
    }

    /// `host.drive.HostTools.run`, on a task of the agent's loop.
    fn runAgentTool(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        session_id: []const u8,
        payload: []const u8,
    ) error{ OutOfMemory, Canceled }!host.drive.HostTools.Result {
        const self: *Session = @ptrCast(@alignCast(ctx));
        // The agent's loop read the same payload, so only memory can run out here.
        const call = parseCall(arena, payload, "", session_id) catch return error.OutOfMemory;
        const result = try self.runPluginTool(self.client.route(call.name).?, call);
        return .{ .text = result.text, .failed = result.is_error };
    }

    /// Runs a plugin's tool. An MCP tool's result goes to the engine as the envelope
    /// `{"result":<CallToolResult>,"wall_us":N}`, with the call's wall time.
    fn runPluginTool(
        self: *Session,
        r: Client.Route,
        call: plugin.ToolCall,
    ) error{ OutOfMemory, Canceled }!plugin.Result {
        const run = r.run();
        const server = r.tool.server;
        var guarded = call;
        if (self.owner) |*o| guarded.fence = .{ .scope = o.scope, .owner = o.log.me };
        const start = std.Io.Timestamp.now(self.io, .awake);
        const result = run.call(run.ctx, guarded) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => plugin.Result{ .text = @errorName(err), .is_error = true },
        };
        if (server.len == 0 or result.is_error) return result;
        const wall_ns = start.durationTo(std.Io.Timestamp.now(self.io, .awake)).toNanoseconds();
        const wall_us: u64 = @intCast(@max(@divTrunc(wall_ns, 1000), 0));
        const text = try call.arena.print(
            "{{\"result\":{s},\"wall_us\":{d}}}",
            .{ result.text, wall_us },
        );
        std.debug.assert(text.len > result.text.len);
        return .{ .text = text };
    }

    /// Neither normal delivery nor the close drain can publish past a failed append.
    fn commitRoot(self: *Session, bytes: []const u8) error{ Closed, OutOfMemory }!void {
        if (self.client.stream != null and isDelta(bytes)) return;
        return self.commitRows(&.{bytes});
    }

    /// Appends `rows` to the root's log in one `append`.
    fn commitRows(self: *Session, rows: []const []const u8) error{ Closed, OutOfMemory }!void {
        std.debug.assert(rows.len > 0);
        const store = self.store.?;
        errdefer self.log_failed = true;
        if (self.log_rows > std.math.maxInt(u32) - rows.len) return error.Closed;
        store.append(store.ctx, self.log_scope, self.log_rows, rows) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Closed;
        // A listener hears each row.
        for (rows) |_| {
            self.log_rows += 1;
            self.notifyHistory(0, self.id, self.log_rows);
        }
    }

    /// Stores the journal records the engine asked to store before the session closes, and logs
    /// the events their answers publish, as TypeScript's `dispose` drains its engine. A cancel's
    /// records then hold, and a turn's other operations stop where they are.
    fn drainStores(self: *Session) void {
        if (self.store == null) return;
        while (true) {
            if (!self.log_failed) self.logEvents() catch {};
            for (self.events.items[self.event_head..]) |bytes| self.gpa.free(bytes);
            self.events.clearRetainingCapacity();
            self.event_head = 0;
            self.event_logged = 0;
            // J15: a checkpoint drops the records that a lost end is read back from.
            if (self.log_failed) return;
            if (!(self.flushStores() catch return)) return;
            _ = self.engine.poll();
        }
    }

    /// Logs the events that wait for `next`. A checkpoint drops the records that a lost end is read
    /// back from, so no journal record lands before the end of the turn before it (J15).
    fn logEvents(self: *Session) error{ Closed, OutOfMemory }!void {
        std.debug.assert(self.event_logged <= self.events.items.len);
        self.event_logged = @max(self.event_logged, self.event_head);
        // An event with no row stops the close drain too, even for want of memory.
        errdefer self.log_failed = true;
        var rows: std.ArrayList([]const u8) = .empty;
        defer rows.deinit(self.gpa);
        for (self.events.items[self.event_logged..]) |bytes| {
            if (self.client.stream != null and isDelta(bytes)) continue;
            try rows.append(self.gpa, bytes);
        }
        if (rows.items.len > 0) try self.commitRows(rows.items);
        self.event_logged = @intCast(self.events.items.len);
    }

    fn flushStores(self: *Session) Error!bool {
        for (self.ops.items[self.op_head..], self.op_head..) |op, i| {
            if (op.header.kind != .store) continue;
            const first = self.ops.orderedRemove(i);
            defer first.free(self.gpa);
            try self.append(first);
            return true;
        }
        return false;
    }

    /// Whether wire event `bytes` is a delta, which takes no row of the log.
    fn isDelta(bytes: []const u8) bool {
        // A tool's arguments can contain their own type field.
        const at = std.mem.indexOf(u8, bytes, "\"type\":\"") orelse return false;
        const kind = bytes[at + "\"type\":\"".len ..];
        return std.mem.startsWith(u8, kind, "assistant.delta\"") or
            std.mem.startsWith(u8, kind, "tool.input.delta\"");
    }

    /// Appends `first` and every later `store` queued with it to the journal in one `append`,
    /// then answers each in order.
    fn append(self: *Session, first: Op) Error!void {
        const store = self.store orelse return self.engine.complete(
            first.header.id,
            1,
            "This session keeps no journal.",
        );
        var batch: std.ArrayList(Op) = .empty;
        defer {
            if (batch.items.len > 1) for (batch.items[1..]) |op| op.free(self.gpa);
            batch.deinit(self.gpa);
        }
        try batch.append(self.gpa, first);
        try self.hookEarly();
        var i = self.op_head;
        while (i < self.ops.items.len) {
            if (self.ops.items[i].header.kind != .store) {
                i += 1;
                continue;
            }
            try batch.ensureUnusedCapacity(self.gpa, 1);
            batch.appendAssumeCapacity(self.ops.orderedRemove(i));
        }
        // Each row is the record in base64, as the TypeScript package writes it, so either binding
        // resumes the other's journal.
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const rows = try arena.allocator().alloc([]const u8, batch.items.len);
        const encoder = std.base64.standard.Encoder;
        for (rows, batch.items) |*row, op| {
            op.check();
            row.* = encoder.encode(
                try arena.allocator().alloc(u8, encoder.calcSize(op.payload.len)),
                op.payload,
            );
            if (self.owner) |*o| o.storing(op.payload[0..16]);
        }
        // X1: the records land only inside the lease's term, and the engine acts on them only
        // when the term still holds once they landed. A record that landed after another
        // process took over makes its next append conflict.
        const failure: ?[]const u8 = failure: {
            self.fence() catch |err| break :failure @errorName(err);
            // Before the log's append, which a call that waits for no record does not wait for.
            self.launch();
            self.logEvents() catch |err| break :failure @errorName(err);
            store.append(
                store.ctx,
                self.scope,
                self.journal_rows,
                rows,
            ) catch |err| break :failure @errorName(err);
            break :failure null;
        };
        if (failure == null) self.journal_rows += @intCast(rows.len);
        const lost = failure == null and std.meta.isError(self.fence());
        if (failure == null and !lost) for (batch.items) |op| self.remote.committed(op.header.stream);
        for (batch.items) |op| try self.engine.complete(
            op.header.id,
            @intFromBool(failure != null or lost),
            if (lost) "LeaseLost" else failure orelse "",
        );
        // The engine stopped with its request open, as after a crash, so the session closes, and
        // one opened on the same store resumes the request.
        if (failure != null or lost) {
            self.stop(true);
            return error.Closed;
        }
    }

    /// With `eager_calls`, the hooks that open a shared session's turn answer before the append they
    /// wait behind, so the model call after them departs beside it and one append takes every
    /// record. `Start` in `specs/006-journal/tla/Context.tla` waits for no record either. The hooks
    /// of a prompt sent during a turn wait, since `specs/015-hooks` has the round's results stored
    /// by then. Without an owner, a slow hook would block `send`.
    fn hookEarly(self: *Session) Error!void {
        if (!self.client.options.eager_calls or self.owner == null) return;
        // SessionStart, then UserPromptSubmit.
        for (0..2) |_| {
            // A closing session starts nothing new.
            if (self.status == .closed) return;
            const at = for (self.ops.items[self.op_head..], self.op_head..) |op, i| {
                if (op.header.kind != .store) break i;
            } else return;
            const op = self.ops.items[at];
            if (op.header.kind != .hook or !hooks.beforePrompt(op.payload)) return;
            if (self.engine.asked_len > 0) return;
            // The append refuses its records when another process took the lease.
            self.fence() catch return;
            _ = self.ops.orderedRemove(at);
            defer op.free(self.gpa);
            try self.runHooks(op);
        }
    }

    /// With `eager_calls`, sends the model call that waits behind a journal append on a task of
    /// its own, so both cross the network at once. The engine reads the call's answer in turn.
    fn launch(self: *Session) void {
        if (self.client.options.eager_calls) self.model.depart(&self.net, &self.ops, self.op_head);
    }

    /// When a wait for a running call ends at the latest, so the inbox is read, and a waiting tool
    /// that ended meanwhile is answered.
    fn callDeadline(self: *const Session) ?std.Io.Clock.Timestamp {
        const listens = self.owner != null or self.host_calls.busy();
        return host.drive.callDeadline(self.io, &self.timers, listens);
    }

    /// While a call runs that the lease fences, no store call outlasts the lease's margin (X1).
    fn boundStore(self: *Session) void {
        const owner = if (self.owner) |*o| o else return;
        const works = self.calls.len > 0 or self.agents != null or self.remote.busy() or
            self.host_calls.busy() or
            (if (self.workspace) |*w| w.busy() else false);
        const until = if (works and !owner.lost) owner.dispatchUntil() else Locked.unbounded;
        self.locked.until.store(until, .release);
    }

    /// The lease's fence, with `inbox`: an error once this process no longer holds the lease.
    fn fence(self: *Session) inbox.OwnerError!void {
        if (self.owner) |*o| try o.hold(self.io);
        self.boundStore();
    }

    fn onOp(ctx: ?*anyopaque, header: *const engine.OpHeader, payload: []const u8) void {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        // The sink cannot fail or call back into the engine, so the operation waits here.
        self.ops.ensureUnusedCapacity(self.gpa, 1) catch {
            self.lost = true;
            return;
        };
        host.drive.Queue.Pending.dropClosed(self.gpa, &self.ops, self.op_head, header);
        self.model.dropClosed(self.gpa, header);
        self.ops.appendAssumeCapacity(Op.take(self.gpa, header, payload) catch {
            self.lost = true;
            return;
        });
    }

    /// An agent's event, in the order its engine published it, or null when none waits.
    fn nextChild(self: *Session) Error!?Event {
        if (self.child_head == self.child_ready.items.len) {
            self.child_ready.clearRetainingCapacity();
            self.child_head = 0;
            self.child_mutex.lockUncancelable(self.io);
            defer self.child_mutex.unlock(self.io);
            std.mem.swap(std.ArrayList(ChildEvent), &self.child_ready, &self.child_events);
        }
        std.debug.assert(self.child_head <= self.child_ready.items.len);
        if (self.child_head == self.child_ready.items.len) return null;
        const c = self.child_ready.items[self.child_head];
        self.child_head += 1;
        self.current = c.bytes;
        var event = try event_mod.parse(self.scratch.allocator(), c.bytes);
        mapChild(&event, c.agent);
        event.live = self.client.stream != null and event.payload.delta();
        if (!event.live) {
            if (!self.children.contains(c.agent)) try self.indexChildren();
            const node = self.children.get(c.agent) orelse return error.UnknownChild;
            // A deferred index reads this event from the log. Publish its notice either way.
            if (node.replayed) |through| {
                if (event.seq >= through) try node.observe(self.data.allocator(), event);
            }
            if (self.store != null)
                self.notifyHistory(c.agent, node.session_id, @intCast(event.seq + 1));
        }
        return event;
    }

    fn claimChild(ctx: ?*anyopaque, id: *const [32]u8) bool {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        const store = self.store.?;
        const scope = "owner/".* ++ id.*;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const owners = store.read(store.ctx, &scope, 0, 2, arena) catch return false;
        if (owners.len == 0) {
            const row = std.json.Stringify.valueAlloc(arena, self.id, .{}) catch return false;
            store.append(store.ctx, &scope, 0, &.{row}) catch return false;
            return true;
        }
        if (owners.len != 1) return false;
        const owner_id = std.json.parseFromSliceLeaky([]const u8, arena, owners[0], .{}) catch
            return false;
        return std.mem.eql(u8, owner_id, self.id);
    }

    /// Appends an agent's event to the log of its session `id`. False when the store refuses it.
    fn commitChild(self: *Session, id: *const [32]u8, rows: *u32, bytes: []const u8) bool {
        if (rows.* == std.math.maxInt(u32)) return false;
        const store = self.store.?;
        const scope = "log/".* ++ id.*;
        store.append(store.ctx, &scope, rows.*, &.{bytes}) catch return false;
        rows.* += 1;
        return true;
    }

    /// An agent's engine published `bytes`, on that agent's thread. The first event since `next`
    /// last took them wakes the session if it waits on the tree. False when the store refuses it.
    fn onChildEvent(
        ctx: ?*anyopaque,
        agent: u32,
        id: *const [32]u8,
        rows: *u32,
        bytes: []const u8,
    ) bool {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        const stored = self.store != null and !(self.client.stream != null and isDelta(bytes));
        const published = self.publish_children or !isDelta(bytes) or
            (self.on_history != null and self.client.stream == null);
        if (!stored and !published) return true;
        const copy = event_mod.stamp(self.gpa, self.io, bytes) catch {
            self.child_lost.store(true, .release);
            // A later event must not follow a gap in the stored log.
            return !stored;
        };
        if (stored and !self.commitChild(id, rows, copy)) {
            self.gpa.free(copy);
            return false;
        }
        if (!published) {
            self.gpa.free(copy);
            return true;
        }
        self.child_mutex.lockUncancelable(self.io);
        const first = self.child_events.items.len == 0;
        self.child_events.append(self.gpa, .{ .agent = agent, .bytes = copy }) catch {
            self.child_mutex.unlock(self.io);
            self.gpa.free(copy);
            self.child_lost.store(true, .release);
            return true;
        };
        self.child_mutex.unlock(self.io);
        if (first) self.agents.?.notify();
        return true;
    }

    fn onEmit(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        if (self.agents) |t| t.root().event(bytes);
        self.events.ensureUnusedCapacity(self.gpa, 1) catch {
            self.lost = true;
            return;
        };
        const copy = event_mod.stamp(self.gpa, self.io, bytes) catch {
            self.lost = true;
            return;
        };
        self.events.appendAssumeCapacity(copy);
    }
};

/// Adds the session and request to the native host's call, without reserializing the input.
fn parseCall(
    arena: std.mem.Allocator,
    payload: []const u8,
    request_id: []const u8,
    session_id: []const u8,
) host.drive.CallError!plugin.ToolCall {
    const call = try host.drive.parseCall(arena, payload);
    return .{
        .call_id = call.id,
        .operation_id = call.operation_id,
        .name = call.name,
        .input = call.input,
        .request_id = request_id,
        .session_id = session_id,
        .arena = arena,
    };
}

/// Whether the harness's workspace tools are the codex catalog's (`src/workspace/codex.zig`).
fn offersCodex(harness: Session.Harness) bool {
    return switch (harness) {
        .claude, .plain, .grok => false,
        .codex, .generic, .gemini => true,
    };
}

fn randomId(arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}![]const u8 {
    return arena.dupe(u8, &uuid(io));
}

pub const uuid = host.uuid;
