//! A hand's decisions over the hand protocol, with no I/O: what to answer each frame a
//! brain sends, which calls to start or stop, and how each call's output becomes its reply.
//! `zeptos hand` (`src/host/hand_server.zig`) owns the socket or stdio, the tasks, and the workspace,
//! and the Node hand server reaches this file through `zeptos-hand.wasm`, so both send the same
//! bytes.
//!
//! Replies are retained until `ack`, by the session the request names and its id, a retained
//! reply is sent again for a repeated request or a `resume`, past 256 kept replies or 16 MiB the
//! oldest is dropped and its id answers that its outcome is unknown without running again, an id
//! the hand never saw answers `NOT_RECEIVED`, and no id the hand may have run does (H3). The
//! bounds are `memory.zig`'s, which `specs/011-hands/lean/Memory.lean` proves. The session
//! operations answer `{"Ok":null}`, `Capabilities` answers `{"capabilities":[]}`, and `HostInfo`
//! answers with its text. With `cells`, `Execute` and `Wait` run a brain's Code Mode calls in `cells.zig`, and on a
//! tools-only hand they answer with their refusal texts. `Cancel`, `CancelTurn`,
//! and `CancelCall` stop the calls they name with `CALL_CANCELLED` before their own reply. A
//! call's `selected_tools` set its session's tools, a tool left out answers as a failed call, and
//! a new selection is refused while the session's calls run. A reply longer than a brain's buffer,
//! or than the least `max_frame_bytes` a request named, is sent as the error that says so. An `exec_command` reply
//! carries a structured result and process trace, in compact or full form, and a resumable one
//! keeps the full form for a resend. With pricing, each request is screened and each reply
//! stamped as `pricing.zig` states. A successful Write, Edit, or apply_patch adds
//! `{"written": [...]}` to its metadata (`written` below).
//!
//! Design choices are listed in `src/host/hand_server.zig`, which owns the rest of the hand.
//! This file allocates per call from its `gpa` for what outlives a frame and from the caller's
//! arena for what it returns.
const std = @import("std");
const core = @import("core");
const remote = core.remote;
const json = core.json;
const assert = std.debug.assert;
pub const pricing = @import("pricing.zig");
pub const cells = @import("cells.zig");
const memory = @import("memory.zig");

/// The twelve hand tool definitions (`README.md`).
pub const definitions = @embedFile("tools.json");

/// The largest frame the hand reads, advertised as `max_frame_bytes`.
pub const max_frame_bytes = 1 << 20;

/// The longest reply. A brain reads a message and its header into a buffer of `max_frame_bytes`, and
/// one past it ends the connection, so the same reply to the brain's `resume` would end each one
/// after it.
const max_reply_bytes = max_frame_bytes - core.websocket.max_header;

/// Sessions whose selection the hand keeps. A new one past the bound replaces the oldest idle.
const max_sessions = 256;

fn keyOf(session: []const u8, id: u64) memory.Key {
    return .{ .session = std.hash.Wyhash.hash(0, session), .id = id };
}

const not_received = core.hands.not_received;
/// zeptos's own text: the reply to an id whose kept reply the bound dropped. The call ended, so
/// it is not run again, and its reply is gone, so its outcome is unknown.
const not_kept = "the hand dropped this operation's kept reply to bound what it keeps; its " ++
    "outcome is unknown and it was not run again";
/// zeptos's own text: the reply to a `resume` of a request that ran without `resumable`, whose
/// reply the hand never kept. A repeat of that request runs again, since it reserved no id.
const not_resumable = "the hand keeps no reply for an operation sent without resumable, so its " ++
    "outcome is unknown, and it was not run again";
const unreadable_text = "the hand could not read this operation; it was not dispatched";
const no_steps = "this hand has no sandbox for the session's scripts; nothing ran";
const selection_busy = "hand tool selection cannot change while this session runs work; nothing " ++
    "was dispatched";
/// `CALL_CANCELLED`, the reply of a call a cancel stopped.
pub const call_cancelled = "the call or its session was cancelled while it ran; its outcome is " ++
    "unknown and it was not retried";

pub const Options = struct {
    name: []const u8,
    /// The workspace's absolute path, which the catalog advertises.
    workspace: []const u8,
    platform: []const u8,
    os_version: []const u8,
    shell: []const u8,
    is_git: bool,
    /// A random id for this process, which tells a brain the hand restarted.
    runtime_id: []const u8,
    /// The rules that charge for the operations they price.
    pricing: ?pricing.Pricing = null,
    /// The host runs Code Mode cells (`cells.zig`), so the catalog leaves out `tools_only`.
    cells: bool = false,
    /// The host runs the operations of cells whose engine the brain runs (`Call.cell`).
    steps: bool = false,
    /// The bytes of kept replies the hand holds at most. 16 frames of the largest size fit, one
    /// for each call that runs at once.
    max_kept_bytes: u64 = 16 * max_frame_bytes,
};

/// A call or `Notices` wait the host runs on its own task, with its strings in the arena of the
/// `receive` that returned it.
pub const Call = struct {
    id: u64,
    session: []const u8,
    /// Empty when the call names no turn.
    turn: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    input: []const u8 = "{}",
    /// Set for a `Notices` request: how long it waits for a notice while a task runs.
    notices_ms: ?u64 = null,
    /// The call's `output_token_budget`, which cuts an `exec_command` output and is Read's room.
    budget: u64 = std.math.maxInt(u64),
    model: []const u8 = "",
    /// Whether a Bash command may run in the background. False for a session whose selected tools
    /// leave out `TaskStop`, whose model could not stop one, so each command ends at its timeout.
    background: bool = true,
    /// The request's `compact`, `output_prefix`, and `resumable`, which shape the reply.
    flags: core.hands.Flags = .{},
    /// Set for an operation on the cells whose engine the brain runs.
    cell: ?CellOp = null,
};

/// An operation on a cell of the brain's engine, for the cells that `run` names.
pub const CellOp = struct {
    run: u64,
    does: union(enum) {
        step: struct {
            op: u64,
            at: u64,
            /// Base64.
            data: []const u8,
            more: bool,
            max_checks: u64,
            memory_bytes: u64,
        },
        read: struct { op: u64, at: u64 },
        /// The operation whose cell goes, or null for every cell.
        drop: ?u64,
    },
};

/// What the host does with one frame from the brain, in this order: send `send`, start `start`,
/// stop each call in `stop` and wait for its reply, then send `after`. It carries out the cell
/// operations in `cell` in order, and answers each through `cellAnswer` (`cells.zig`).
pub const Action = struct {
    send: []const []const u8 = &.{},
    start: ?Call = null,
    stop: []const u64 = &.{},
    after: ?[]const u8 = null,
    cell: []const cells.Op = &.{},
};

/// How a call ended, which `finish` turns into its reply.
pub const Ran = union(enum) {
    /// The tool's text, whether it failed, and the background notices that joined it.
    output: struct { text: []const u8, is_error: bool, notices: []const []const u8 = &.{} },
    /// A `Notices` wait's notices and whether a task still runs.
    notices: struct { notices: []const []const u8, busy: bool },
    /// A cell operation's answer: the reply's JSON value, or the text of its refusal.
    cell: remote.Result,
    /// A cancel stopped the call before it ended.
    cancelled,
};

/// The reply a call sends, and the one kept for a `resume`, which differ only for a resumable
/// `exec_command` sent in compact form.
pub const Replies = struct { sent: []const u8, kept: []const u8 };

const Running = struct {
    id: u64,
    session: []u8,
    turn: []u8,
    call_id: []u8,
    resumable: bool,
    done: bool = false,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    options: Options,
    /// The replies kept for a `resume` and the ids of the requests that ran without one.
    memory: memory.Memory,
    /// The tools each session's calls may use: the names joined by newlines, or null for every
    /// tool, as a call without `selected_tools` asks.
    selections: std.StringArrayHashMapUnmanaged(?[]u8) = .empty,
    /// The least of `max_reply_bytes` and every `max_frame_bytes` a request named, which bounds
    /// every reply after it for the hand's whole life.
    limit: u64 = max_reply_bytes,
    /// The calls started and not yet reaped, in start order.
    calls: std.ArrayList(Running) = .empty,
    /// One meter lasts the hand's life, so a quote outlives a connection.
    meter: ?pricing.Meter = null,
    /// The `pricing` capability as JSON, owned.
    capability: ?[]u8 = null,
    /// The sessions' Code Mode cells, when the host runs them.
    cell_loops: cells.Cells,

    /// A server for `options`, whose strings outlive it. `cwd` is the workspace without a
    /// trailing slash, against which the pricing rules match paths.
    pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Server {
        var s: Server = .{
            .gpa = gpa,
            .options = options,
            .memory = try .init(gpa, .{ .max_kept_bytes = options.max_kept_bytes }),
            .cell_loops = .{ .gpa = gpa },
        };
        errdefer s.deinit();
        if (options.pricing) |p| {
            s.meter = .{
                .gpa = gpa,
                .pricing = p,
                .cwd = std.mem.trimEnd(u8, options.workspace, "/"),
            };
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            s.capability = try gpa.dupe(u8, try p.capability(arena.allocator()));
        }
        if (options.pricing != null) assert(s.capability != null);
        if (options.pricing == null) assert(s.meter == null);
        return s;
    }

    pub fn deinit(s: *Server) void {
        s.memory.deinit();
        for (s.selections.keys(), s.selections.values()) |k, v| {
            s.gpa.free(k);
            if (v) |names| s.gpa.free(names);
        }
        s.selections.deinit(s.gpa);
        for (s.calls.items) |c| s.freeRunning(c);
        s.calls.deinit(s.gpa);
        s.cell_loops.deinit();
        if (s.meter) |*m| m.deinit();
        if (s.capability) |c| s.gpa.free(c);
    }

    /// The `catalog` frame the hand sends first on each connection, in `arena`.
    pub fn catalog(s: *Server, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const o = s.options;
        const size = definitions.len + 1024 + o.workspace.len * 6 + o.name.len * 6 + o.os_version.len * 6 + o.shell.len * 6 + o.platform.len * 6 + o.runtime_id.len * 6 +
            2 * (if (s.capability) |cap| cap.len else 0);
        var out: json.Out = .init(try arena.alloc(u8, size));
        out.raw("{\"type\":\"catalog\",\"definitions\":[") catch unreachable;
        out.raw(definitions) catch unreachable;
        out.raw("],\"name\":") catch unreachable;
        out.string(o.name) catch unreachable;
        out.raw(",\"workspace\":") catch unreachable;
        out.string(o.workspace) catch unreachable;
        out.raw(",\"runtime_id\":") catch unreachable;
        out.string(o.runtime_id) catch unreachable;
        out.raw(",\"max_frame_bytes\":") catch unreachable;
        out.int(max_frame_bytes) catch unreachable;
        out.raw(
            ",\"resumable\":true,\"tool_selection\":true,\"cancels_calls\":true,\"job_notices\":" ++
                "true,\"environment\":{\"platform\":",
        ) catch unreachable;
        out.string(o.platform) catch unreachable;
        out.raw(",\"os_version\":") catch unreachable;
        out.string(o.os_version) catch unreachable;
        out.raw(",\"shell\":") catch unreachable;
        out.string(o.shell) catch unreachable;
        out.raw(",\"git_repository\":") catch unreachable;
        out.raw(if (o.is_git) "true" else "false") catch unreachable;
        out.byte('}') catch unreachable;
        if (s.capability) |cap| {
            out.raw(",\"capabilities\":[") catch unreachable;
            out.raw(cap) catch unreachable;
            out.byte(']') catch unreachable;
        }
        if (!o.cells) out.raw(",\"tools_only\":true") catch unreachable;
        var text = out.written();
        if (o.pricing) |p| text = try std.mem.concat(
            arena,
            u8,
            &.{ text, ",\"pricing\":", try p.advertised(arena) },
        );
        assert(text.len > definitions.len);
        assert(text[0] == '{');
        return std.mem.concat(arena, u8, &.{ text, "}" });
    }

    /// `text` as it goes to the wire: a reply or update to a quoted request carries its charge,
    /// so a resent reply carries it too.
    pub fn stamp(
        s: *Server,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}![]const u8 {
        const stamped = if (s.meter) |*m| try m.stamp(arena, text) else text;
        // A charge only joins a frame, so the frame never shrinks.
        assert(stamped.len >= text.len);
        return stamped;
    }

    /// The calls of the last connection ended: none of them answers a repeated id any more, as
    /// the native host frees their slots once the connection's calls end. Every cell ends too,
    /// and the host carries out the returned operations, which stop what the cells ran. Their
    /// open requests keep `CALL_CANCELLED` for a `resume`.
    pub fn disconnected(s: *Server, arena: std.mem.Allocator) error{OutOfMemory}![]const cells.Op {
        for (s.calls.items) |c| {
            // H3: a call that never reached `finish`, as when its reply found no memory, may have
            // run, so a `resume` of it reads an unknown outcome and never `NOT_RECEIVED`. Nothing
            // here allocates, or a call left behind would read as one that still runs.
            if (!c.done) s.memory.drop(keyOf(c.session, c.id), c.resumable);
            s.freeRunning(c);
        }
        s.calls.clearRetainingCapacity();
        const ops = (try s.cellStep(
            arena,
            try s.cell_loops.disconnected(arena, &s.selections),
        )).cell;
        assert(s.calls.items.len == 0);
        assert(s.cell_loops.sessions.items.len == 0);
        return ops;
    }

    /// Cell operation `op` ended with `status` and `bytes`: the replies it settles and the
    /// operations that follow.
    pub fn cellAnswer(
        s: *Server,
        arena: std.mem.Allocator,
        op: u64,
        status: u32,
        bytes: []const u8,
    ) error{OutOfMemory}!Action {
        return s.cellStep(arena, try s.cell_loops.answer(arena, &s.selections, op, status, bytes));
    }

    /// `step`'s replies, written and kept, and its operations.
    fn cellStep(s: *Server, arena: std.mem.Allocator, step: cells.Step) error{OutOfMemory}!Action {
        const send = try arena.alloc([]const u8, step.replies.len);
        for (step.replies, send) |r, *frame| {
            frame.* = try s.fit(arena, r.id, switch (r.result) {
                .ok => |text| .{ .ok = text },
                .cancelled => .{ .err = call_cancelled },
            });
            try s.memory.keep(keyOf(r.session, r.id), frame.*, r.flags.resumable);
        }
        assert(send.len == step.replies.len);
        // A reply settles the brain's call, so the callbacks a step makes go out before it.
        const frames = try std.mem.concat(arena, []const u8, &.{ step.frames, send });
        return .{ .send = frames, .cell = step.ops };
    }

    /// What to do with one text frame from the brain. Strings it returns live in `arena`.
    pub fn receive(
        s: *Server,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}!Action {
        // A request that reuses the id of a call that ended finds no call for it.
        s.reap();
        // A request the rules refuse is answered here, before it runs, and is not kept.
        if (s.meter) |*m| if (try m.screen(arena, text)) |refusal| return .{
            .send = try one(arena, refusal),
        };
        const frame = remote.decode(arena, text, max_frame_bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{},
        };
        switch (frame) {
            .request => |r| {
                if (r.flags.max_frame_bytes) |m| s.limit = @min(s.limit, m);
                return s.answer(arena, r.id, r.operation, r.flags);
            },
            .ack => |ids| {
                s.memory.acked(ids);
                return .{};
            },
            // A brain's host tool answers the cell's call that asked for it.
            .callback_result => |r| {
                if (!s.options.cells) return .{};
                const failed = r.result == .err;
                const answer_text = switch (r.result) {
                    .err => |e| e,
                    // The text as a JSON string, or the value's own bytes for any other value.
                    .ok => |v| if (json.parse(
                        json.String,
                        arena,
                        v,
                    )) |str| str.value else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => v,
                    },
                };
                return s.cellStep(
                    arena,
                    try s.cell_loops.callbackAnswer(
                        arena,
                        &s.selections,
                        r.id,
                        failed,
                        answer_text,
                    ),
                );
            },
            .@"resume" => |ids| {
                var send: std.ArrayList([]const u8) = .empty;
                for (ids) |id| try send.append(arena, try s.resumed(arena, id) orelse continue);
                return .{ .send = send.items };
            },
            else => return .{},
        }
    }

    /// The reply of `call`, which ended as `ran`: kept when the request was resumable, and the
    /// call marked done before it goes out, so a brain that answers it finds the session idle.
    pub fn finish(
        s: *Server,
        arena: std.mem.Allocator,
        call: Call,
        ran: Ran,
    ) error{OutOfMemory}![]const u8 {
        const replies = try s.reply(arena, call, ran);
        try s.memory.keep(keyOf(call.session, call.id), replies.kept, call.flags.resumable);
        for (s.calls.items) |*c| if (c.id == call.id and eql(c.session, call.session)) {
            c.done = true;
        };
        return replies.sent;
    }

    /// The answer to `resume` for `id`, or null while a call with that id still runs, which
    /// answers when it ends. H3: an id the hand may have run never answers `NOT_RECEIVED`.
    fn resumed(s: *Server, arena: std.mem.Allocator, id: u64) error{OutOfMemory}!?[]const u8 {
        const running = for (s.calls.items) |c| {
            if (c.id == id) break true;
        } else false;
        return switch (s.memory.resumed(id, running)) {
            .reply => |kept| try arena.dupe(u8, kept),
            .runs => null,
            .not_kept => try s.fit(arena, id, .{ .err = not_kept }),
            .not_resumable => try s.fit(arena, id, .{ .err = not_resumable }),
            .fresh => try s.fit(arena, id, .{ .err = not_received }),
        };
    }

    fn reply(
        s: *Server,
        arena: std.mem.Allocator,
        call: Call,
        ran: Ran,
    ) error{OutOfMemory}!Replies {
        const text = switch (ran) {
            .cancelled => try s.fit(arena, call.id, .{ .err = call_cancelled }),
            .cell => |result| try s.fit(arena, call.id, result),
            .notices => |n| notices: {
                var size = n.notices.len * 4 + 64;
                for (n.notices) |t| size += t.len * 6;
                var out: json.Out = .init(try arena.alloc(u8, size));
                out.raw(
                    if (n.busy) "{\"busy\":true,\"notices\":[" else "{\"busy\":false,\"notices\":[",
                ) catch unreachable;
                for (n.notices, 0..) |t, i| {
                    if (i > 0) out.byte(',') catch unreachable;
                    out.string(t) catch unreachable;
                }
                out.raw("]}") catch unreachable;
                break :notices try s.fit(arena, call.id, .{ .ok = out.written() });
            },
            .output => |o| return s.output(arena, call, o.text, o.is_error, o.notices),
        };
        assert(text.len > 0);
        return .{ .sent = text, .kept = text };
    }

    fn output(
        s: *Server,
        arena: std.mem.Allocator,
        call: Call,
        text: []const u8,
        is_error: bool,
        tail: []const []const u8,
    ) error{OutOfMemory}!Replies {
        // The input bounds the `written` paths, each escaped at most 6 bytes to a byte.
        var size = text.len * 12 + call.input.len * 6 + 512;
        for (tail) |t| size += t.len * 6 + 48;
        if (tail.len == 0 and !is_error and std.mem.eql(
            u8,
            call.name,
            "exec_command",
        )) if (Process.read(text)) |p| {
            // The text before the output splits into `output_prefix` only for a request that asks
            // for both forms and an output to follow it.
            const split = call.flags.compact and call.flags.output_prefix and p.output.len > 0;
            var out: json.Out = .init(try arena.alloc(u8, size));
            p.write(&out, split) catch return error.OutOfMemory;
            const sent = try s.fit(arena, call.id, .{ .ok = out.written() });
            if (!split or !call.flags.resumable) return .{ .sent = sent, .kept = sent };
            var full: json.Out = .init(try arena.alloc(u8, size));
            p.write(&full, false) catch return error.OutOfMemory;
            return .{ .sent = sent, .kept = try s.fit(arena, call.id, .{ .ok = full.written() }) };
        };
        var out: json.Out = .init(try arena.alloc(u8, size));
        out.raw("{\"output\":") catch unreachable;
        if (tail.len == 0) out.string(text) catch unreachable else {
            // Background tasks that ended join the call's output as text blocks after it.
            out.raw("[{\"type\":\"input_text\",\"text\":") catch unreachable;
            out.string(text) catch unreachable;
            for (tail) |t| {
                out.raw("},{\"type\":\"input_text\",\"text\":") catch unreachable;
                out.string(t) catch unreachable;
            }
            out.raw("}]") catch unreachable;
        }
        out.raw(if (is_error) ",\"success\":false" else ",\"success\":true") catch unreachable;
        // An apply_patch that applies carries an empty structured result.
        const applied = !is_error and std.mem.eql(u8, call.name, "apply_patch");
        out.raw(
            if (applied) ",\"structured_result\":{}" else ",\"structured_result\":null",
        ) catch unreachable;
        const paths = if (is_error) &.{} else try written(arena, call.name, call.input);
        if (paths.len == 0) out.raw(",\"metadata\":null") catch unreachable else {
            out.raw(",\"metadata\":{\"written\":[") catch unreachable;
            for (paths, 0..) |path, i| {
                if (i > 0) out.byte(',') catch unreachable;
                out.string(path) catch unreachable;
            }
            out.raw("]}") catch unreachable;
        }
        out.raw(",\"process_trace\":null}") catch unreachable;
        assert(out.written().len > text.len);
        const sent = try s.fit(arena, call.id, .{ .ok = out.written() });
        assert(sent.len > 0);
        return .{ .sent = sent, .kept = sent };
    }

    fn answer(
        s: *Server,
        arena: std.mem.Allocator,
        id: u64,
        operation: []const u8,
        flags: core.hands.Flags,
    ) error{OutOfMemory}!Action {
        const key = keyOf(try sessionOf(arena, operation), id);
        if (try s.repeated(arena, key)) |action| return action;
        const name = tag(operation);
        const unreadable: remote.Result = .{ .err = unreadable_text };
        if (eql(name, "Call") or eql(name, "Notices")) return s.start(arena, key, operation, flags);
        if (eql(name, "CancelCall") or eql(name, "CancelTurn") or eql(name, "Cancel")) {
            const Target = struct { session_id: json.String, turn_id: ?json.String =
                null,
                call_id: ?json.String = null };
            const Cancels = struct { CancelCall: ?Target = null, CancelTurn: ?Target =
                null,
                Cancel: ?Target = null };
            const parsed = json.parse(Cancels, arena, operation) catch null;
            const target = if (parsed) |c| c.CancelCall orelse c.CancelTurn orelse
                c.Cancel else null;
            const t = target orelse return s.answered(arena, key, unreadable, flags);
            const turn = if (t.turn_id) |x| x.value else null;
            const call_id = if (t.call_id) |x| x.value else null;
            const stopped = try s.stopCalls(arena, t.session_id.value, turn, call_id);
            // A cell's requests end before the cancel's own reply, as stopped calls do.
            const ended = try s.cellStep(
                arena,
                try s.cell_loops.cancel(arena, &s.selections, t.session_id.value, turn, call_id),
            );
            const text = try s.fit(arena, id, .{ .ok = "null" });
            try s.memory.keep(key, text, flags.resumable);
            return .{ .send = ended.send, .stop = stopped, .after = text, .cell = ended.cell };
        }
        if (s.options.cells and (eql(name, "Execute") or eql(name, "Wait"))) {
            return switch (try s.cell_loops.request(
                arena,
                &s.selections,
                id,
                flags,
                operation,
                eql(name, "Wait"),
            )) {
                .refused => |message| s.answered(arena, key, .{ .err = message }, flags),
                .step => |step| s.cellStep(arena, step),
            };
        }
        if (try cellOp(arena, name, operation)) |cell| {
            if (!s.options.steps) return s.answered(arena, key, .{ .err = no_steps }, flags);
            return s.started(.{
                .id = id,
                .session = cell.session,
                .flags = flags,
                .cell = cell.op,
            });
        }
        const result: remote.Result = if (eql(name, "Execute"))
            .{
                .err = "this hand runs no scripts; call its tools with hand from a script that " ++
                    "runs elsewhere. Nothing ran.",
            }
        else if (eql(name, "Wait"))
            .{
                .err = "this hand has no cells for the session: it restarted or reconnected " ++
                    "since the cell started, so the cell's outcome is unknown",
            }
        else if (eql(name, "HostInfo"))
            .{ .err = "this hand reports no host information" }
        else if (eql(name, "Capabilities"))
            .{
                .ok = if (s.capability) |cap| try std.mem.concat(
                    arena,
                    u8,
                    &.{ "{\"capabilities\":[", cap, "]}" },
                ) else "{\"capabilities\":[]}",
            }
        else if (eql(name, "RequestCapability")) requested: {
            if (s.capability == null) break :requested .{ .ok = "{\"permission\":\"denied\"}" };
            // The pricing capability is granted, and the hand offers no other.
            const Request = struct { RequestCapability: struct { name: json.String } };
            const wanted = (json.parse(
                Request,
                arena,
                operation,
            ) catch break :requested unreadable).RequestCapability.name.value;
            if (eql(wanted, "pricing")) break :requested .{ .ok = "{\"permission\":\"granted\"}" };
            break :requested .{
                .err = try arena.print("this hand offers no capability named `{s}`", .{wanted}),
            };
        } else .{ .ok = "null" };
        return s.answered(arena, key, result, flags);
    }

    /// The answer to a request whose session and id the hand already holds: a repeated id is the
    /// same request sent again, so its kept or dropped reply answers it, and a call still running
    /// answers it when it ends, so no call runs twice. Null for a new request.
    fn repeated(s: *Server, arena: std.mem.Allocator, key: memory.Key) error{OutOfMemory}!?Action {
        const running = for (s.calls.items) |c| {
            if (std.meta.eql(keyOf(c.session, c.id), key)) break true;
        } else false;
        return switch (s.memory.repeated(key, running)) {
            .reply => |kept| .{ .send = try one(arena, try arena.dupe(u8, kept)) },
            .runs => .{},
            .not_kept => .{
                .send = try one(arena, try s.fit(arena, key.id, .{ .err = not_kept })),
            },
            // A request sent without `resumable` reserves no id, so a repeat of one runs again.
            .not_resumable, .fresh => null,
        };
    }

    /// `result` as the reply to request `key`, kept when the request was resumable and sent now.
    fn answered(
        s: *Server,
        arena: std.mem.Allocator,
        key: memory.Key,
        result: remote.Result,
        flags: core.hands.Flags,
    ) error{OutOfMemory}!Action {
        const text = try s.fit(arena, key.id, result);
        try s.memory.keep(key, text, flags.resumable);
        return .{ .send = try one(arena, text) };
    }

    fn start(
        s: *Server,
        arena: std.mem.Allocator,
        key: memory.Key,
        operation: []const u8,
        flags: core.hands.Flags,
    ) error{OutOfMemory}!Action {
        const unreadable: remote.Result = .{ .err = unreadable_text };
        // The caller, `answer`, sends only these two operations here.
        if (!eql(tag(operation), "Notices")) assert(eql(tag(operation), "Call"));
        if (eql(tag(operation), "Notices")) {
            const Notices = struct {
                Notices: struct {
                    session_id: json.String,
                    yield_time_ms: json.Uint(u63) = .{ .value = 0 },
                },
            };
            const notices = (json.parse(
                Notices,
                arena,
                operation,
            ) catch return s.answered(arena, key, unreadable, flags)).Notices;
            return s.started(
                .{
                    .id = key.id,
                    .session = notices.session_id.value,
                    .input = "",
                    .notices_ms = notices.yield_time_ms.value,
                    .flags = flags,
                },
            );
        }
        const Parsed = struct { Call: struct { name: json.String, input: json.Raw =
            .{},
            context: struct {
                call_id: json.String,
                session_id: json.String,
                turn_id: ?json.String = null,
                output_token_budget: ?json.Uint(u64) = null,
                model: ?json.String = null,
            }, selected_tools: ?[]const json.String = null } };
        const call = (json.parse(
            Parsed,
            arena,
            operation,
        ) catch return s.answered(arena, key, unreadable, flags)).Call;
        const selection: ?[]const u8 = if (call.selected_tools) |names| joined: {
            var out: std.ArrayList(u8) = .empty;
            for (names, 0..) |name, i| {
                if (i > 0) try out.append(arena, '\n');
                try out.appendSlice(arena, name.value);
            }
            break :joined out.items;
        } else null;
        // The hand opens a session with the tools a call selects, refuses a new selection while
        // the session runs work, and answers a tool left out as a failed call.
        if (!try s.select(call.context.session_id.value, selection)) return s.answered(
            arena,
            key,
            .{ .err = selection_busy },
            flags,
        );
        if (selection) |names| if (!permits(names, call.name.value)) {
            var out: json.Out = .init(try arena.alloc(u8, call.name.value.len * 6 + 160));
            out.raw("{\"output\":") catch unreachable;
            out.string(
                try arena.print(
                    "hand tool `{s}` is not permitted for this session",
                    .{call.name.value},
                ),
            ) catch unreachable;
            out.raw(
                ",\"success\":false,\"structured_result\":null,\"metadata\":null,\"process_trace" ++
                    "\":null}",
            ) catch unreachable;
            return s.answered(arena, key, .{ .ok = out.written() }, flags);
        };
        return s.started(.{
            .id = key.id,
            .session = call.context.session_id.value,
            .turn = if (call.context.turn_id) |t| t.value else "",
            .call_id = call.context.call_id.value,
            .name = call.name.value,
            .input = if (call.input.bytes.len > 0) call.input.bytes else "{}",
            .budget = if (call.context.output_token_budget) |b| b.value else std.math.maxInt(u64),
            .model = if (call.context.model) |m| m.value else "",
            .background = if (selection) |names| permits(names, "TaskStop") else true,
            .flags = flags,
        });
    }

    /// Records `call` as running and returns it for the host to start.
    fn started(s: *Server, call: Call) error{OutOfMemory}!Action {
        try s.calls.ensureUnusedCapacity(s.gpa, 1);
        const session = try s.gpa.dupe(u8, call.session);
        errdefer s.gpa.free(session);
        const turn = try s.gpa.dupe(u8, call.turn);
        errdefer s.gpa.free(turn);
        const call_id = try s.gpa.dupe(u8, call.call_id);
        s.calls.appendAssumeCapacity(
            .{
                .id = call.id,
                .session = session,
                .turn = turn,
                .call_id = call_id,
                .resumable = call.flags.resumable,
            },
        );
        return .{ .start = call };
    }

    /// Keeps `selection` as the session's, and false when a different one is kept while the
    /// session's calls run.
    fn select(s: *Server, session_id: []const u8, selection: ?[]const u8) error{OutOfMemory}!bool {
        const map = &s.selections;
        if (map.getPtr(session_id)) |held| {
            const same = if (held.* == null or selection == null) held.* == null and
                selection == null else std.mem.eql(u8, held.*.?, selection.?);
            if (same) return true;
            if (s.runs(session_id)) return false;
            const copy = if (selection) |names| try s.gpa.dupe(u8, names) else null;
            if (held.*) |names| s.gpa.free(names);
            held.* = copy;
            return true;
        }
        if (map.count() >= max_sessions) {
            const idle = for (map.keys(), 0..) |key, i| {
                if (!s.runs(key)) break i;
            } else 0;
            const old = map.keys()[idle];
            if (map.values()[idle]) |names| s.gpa.free(names);
            map.orderedRemoveAt(idle);
            s.gpa.free(old);
        }
        const key = try s.gpa.dupe(u8, session_id);
        errdefer s.gpa.free(key);
        const copy = if (selection) |names| try s.gpa.dupe(u8, names) else null;
        errdefer if (copy) |names| s.gpa.free(names);
        assert(map.count() < max_sessions);
        try map.put(s.gpa, key, copy);
        assert(map.contains(session_id));
        return true;
    }

    /// Whether a call of the session still runs. A call that ended and is not reaped yet does not.
    fn runs(s: *Server, session_id: []const u8) bool {
        for (s.calls.items) |c| if (!c.done and std.mem.eql(u8, c.session, session_id)) return true;
        return false;
    }

    /// Drops the calls that ended.
    fn reap(s: *Server) void {
        const before = s.calls.items.len;
        // From the end, so a removal moves only calls already checked.
        var at = s.calls.items.len;
        while (at > 0) {
            at -= 1;
            if (s.calls.items[at].done) s.freeRunning(s.calls.orderedRemove(at));
        }
        assert(s.calls.items.len <= before);
        for (s.calls.items) |c| assert(!c.done);
    }

    /// The calls of a session, or of its turn, or the one with `call_id`, which the host stops
    /// for `Cancel`, `CancelTurn`, and `CancelCall`.
    fn stopCalls(
        s: *Server,
        arena: std.mem.Allocator,
        session_id: []const u8,
        turn: ?[]const u8,
        call_id: ?[]const u8,
    ) error{OutOfMemory}![]const u64 {
        var ids: std.ArrayList(u64) = .empty;
        const before = s.calls.items.len;
        try ids.ensureTotalCapacity(arena, before);
        // The calls that stay move down over the ones that stop, keeping their start order.
        var kept: []Running = s.calls.items[0..0];
        for (s.calls.items) |c| {
            const hit = std.mem.eql(u8, c.session, session_id) and
                (if (turn) |t| std.mem.eql(u8, c.turn, t) else true) and
                (if (call_id) |x| std.mem.eql(u8, c.call_id, x) else true);
            if (!hit) {
                kept.len += 1;
                kept[kept.len - 1] = c;
                continue;
            }
            ids.appendAssumeCapacity(c.id);
            s.freeRunning(c);
        }
        s.calls.shrinkRetainingCapacity(kept.len);
        assert(ids.items.len + s.calls.items.len == before);
        return ids.items;
    }

    fn freeRunning(s: *Server, c: Running) void {
        s.gpa.free(c.session);
        s.gpa.free(c.turn);
        s.gpa.free(c.call_id);
    }

    /// The reply to `id`, or when it is longer than the brain's `max_frame_bytes`, the error
    /// that says so in its place.
    fn fit(
        s: *Server,
        arena: std.mem.Allocator,
        id: u64,
        result: remote.Result,
    ) error{OutOfMemory}![]const u8 {
        const text = try writeReply(arena, id, result);
        if (text.len <= s.limit) return text;
        return writeReply(
            arena,
            id,
            .{
                .err = try arena.print(
                    "remote frame of {d} bytes exceeds the connection's max_frame_bytes policy " ++
                        "of {d} bytes; the result was not sent",
                    .{ text.len, s.limit },
                ),
            },
        );
    }
};

fn one(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    const list = try arena.alloc([]const u8, 1);
    list[0] = text;
    return list;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The serde tag of an operation: a unit variant is a string, any other an object of one key.
fn tag(operation: []const u8) []const u8 {
    const t = std.mem.trim(u8, operation, " \t\r\n");
    if (t.len == 0 or t[0] != '{') return std.mem.trim(u8, t, "\"");
    const from = (std.mem.indexOfScalar(u8, t, '"') orelse return "") + 1;
    const end = std.mem.indexOfScalarPos(u8, t, from, '"') orelse return "";
    return t[from..end];
}

/// Reads a `CellStep`, `CellRead`, or `CellDrop`, or returns null for any other operation and for
/// one the hand cannot read.
fn cellOp(
    arena: std.mem.Allocator,
    name: []const u8,
    operation: []const u8,
) error{OutOfMemory}!?struct { session: []const u8, op: CellOp } {
    if (!std.mem.startsWith(u8, name, "Cell")) return null;
    const Fields = struct {
        session_id: json.String,
        run: json.Uint(u64),
        op: ?json.Uint(u64) = null,
        at: json.Uint(u64) = .{ .value = 0 },
        data: json.String = .{ .value = "" },
        more: bool = false,
        max_checks: json.Uint(u64) = .{ .value = 0 },
        memory_bytes: json.Uint(u64) = .{ .value = 0 },
    };
    const Operations = struct {
        CellStep: ?Fields = null,
        CellRead: ?Fields = null,
        CellDrop: ?Fields = null,
    };
    const parsed = json.parse(Operations, arena, operation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const f = parsed.CellStep orelse parsed.CellRead orelse parsed.CellDrop orelse return null;
    const op = if (f.op) |o| o.value else null;
    return .{ .session = f.session_id.value, .op = .{
        .run = f.run.value,
        .does = if (parsed.CellStep != null) .{ .step = .{
            .op = op orelse return null,
            .at = f.at.value,
            .data = f.data.value,
            .more = f.more,
            .max_checks = f.max_checks.value,
            .memory_bytes = f.memory_bytes.value,
        } } else if (parsed.CellRead != null)
            .{ .read = .{ .op = op orelse return null, .at = f.at.value } }
        else
            .{ .drop = op },
    } };
}

/// The session an operation names: its `session_id`, or its context's, and empty for an
/// operation that names none or that the hand cannot read. Strings live in `arena`.
fn sessionOf(arena: std.mem.Allocator, operation: []const u8) error{OutOfMemory}![]const u8 {
    const Named = struct { session_id: json.String };
    const InContext = struct { context: Named };
    const Operations = struct {
        Call: ?InContext = null,
        Execute: ?InContext = null,
        Wait: ?InContext = null,
        Notices: ?Named = null,
        Cancel: ?Named = null,
        CancelTurn: ?Named = null,
        CancelCall: ?Named = null,
        CellStep: ?Named = null,
        CellRead: ?Named = null,
        CellDrop: ?Named = null,
    };
    const parsed = json.parse(Operations, arena, operation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    inline for (.{ "Call", "Execute", "Wait" }) |name| {
        if (@field(parsed, name)) |o| return o.context.session_id.value;
    }
    inline for (.{
        "Notices",  "Cancel",   "CancelTurn", "CancelCall",
        "CellStep", "CellRead", "CellDrop",
    }) |name| {
        if (@field(parsed, name)) |o| return o.session_id.value;
    }
    return "";
}

/// Whether a newline-joined selection names `name`.
fn permits(names: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, names, '\n');
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// `{"type":"reply","id":N,"result":{"Ok":value}}` or with `{"Err":"message"}`.
fn writeReply(
    arena: std.mem.Allocator,
    id: u64,
    result: remote.Result,
) error{OutOfMemory}![]const u8 {
    const body = switch (result) {
        .ok => |v| v,
        .err => |e| e,
    };
    var out: json.Out = .init(try arena.alloc(u8, body.len * 6 + 96));
    out.raw("{\"type\":\"reply\",\"id\":") catch unreachable;
    out.int(id) catch unreachable;
    switch (result) {
        .ok => |v| {
            out.raw(",\"result\":{\"Ok\":") catch unreachable;
            out.raw(v) catch unreachable;
        },
        .err => |e| {
            out.raw(",\"result\":{\"Err\":") catch unreachable;
            out.string(e) catch unreachable;
        },
    }
    out.raw("}}") catch unreachable;
    assert(out.written().len > body.len);
    assert(std.mem.startsWith(u8, out.written(), "{\"type\":\"reply\",\"id\":"));
    return out.written();
}

/// The paths a successful call declared it writes, which the hand reports as
/// `{"written": [...]}` metadata: Write's and Edit's `file_path` as given, and every path an
/// apply_patch adds, deletes, updates, or moves to, normalized. They are deduplicated and in
/// byte order.
fn written(
    arena: std.mem.Allocator,
    name: []const u8,
    input: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, name, "Write") or std.mem.eql(u8, name, "Edit")) {
        const parsed = json.parse(
            struct { file_path: ?json.String = null },
            arena,
            input,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        if (parsed.file_path) |p| try paths.append(arena, p.value);
    } else if (std.mem.eql(u8, name, "apply_patch")) {
        // The patch is the input string, or an object's `input`. A call succeeds
        // only when `input` is the object's one key, which the workspace checks.
        const patch = if (json.parse(
            json.String,
            arena,
            input,
        )) |text| text.value else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => (json.parse(struct { input: json.String }, arena, input) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return &.{},
            }).input.value,
        };
        // A hunk header is the only line of a patch that starts with `***`: an added line starts
        // with `+`, and a chunk's lines with a space, `-`, `+`, or `@@`.
        var lines = std.mem.splitScalar(u8, patch, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            for ([_][]const u8{
                "*** Add File: ",
                "*** Delete File: ",
                "*** Update File: ",
                "*** Move to: ",
            }) |marker| {
                if (std.mem.startsWith(u8, line, marker)) try paths.append(
                    arena,
                    try normalize(arena, line[marker.len..]),
                );
            }
        }
    }
    std.sort.insertion([]const u8, paths.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    // The distinct paths, which move down over the repeats.
    var kept: [][]const u8 = paths.items[0..0];
    for (paths.items) |path| {
        if (kept.len > 0 and std.mem.eql(u8, kept[kept.len - 1], path)) continue;
        kept.len += 1;
        kept[kept.len - 1] = path;
    }
    if (kept.len > 1) for (kept[0 .. kept.len - 1], kept[1..]) |before, after| {
        assert(std.mem.lessThan(u8, before, after));
    };
    return kept;
}

/// A path with `.` dropped and each `..` taking off the name before it, as
/// apply_patch normalizes it: a `..` at the root goes, and a leading one stays.
fn normalize(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const rooted = std.mem.startsWith(u8, path, "/");
    var names = std.mem.tokenizeScalar(u8, path, '/');
    while (names.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
                continue;
            }
            if (rooted) continue;
        }
        try parts.append(arena, part);
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items, 0..) |part, i| {
        if (rooted or i > 0) try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (rooted and parts.items.len == 0) try out.append(arena, '/');
    if (rooted) assert(out.items[0] == '/');
    assert(out.items.len <= path.len + 1);
    return out.items;
}

/// The parts of an `exec_command` result, read back from the text the workspace writes
/// (`codexCall` in `src/host/workspace.zig`), so a cell on the brain reads `output` and
/// `exit_code` from the structured result.
const Process = struct {
    chunk: []const u8,
    seconds: []const u8,
    code: []const u8,
    tokens: []const u8,
    head: []const u8,
    output: []const u8,

    fn read(text: []const u8) ?Process {
        var rest = text;
        const chunk = field(&rest, "Chunk ID: ", "\n") orelse return null;
        const seconds = field(&rest, "Wall time: ", " seconds\n") orelse return null;
        const code = field(&rest, "Process exited with code ", "\n") orelse return null;
        const tokens = field(&rest, "Original token count: ", "\n") orelse return null;
        if (!std.mem.startsWith(u8, rest, "Output:\n")) return null;
        const head_len = text.len - rest.len + "Output:\n".len;
        assert(head_len <= text.len);
        assert(std.mem.endsWith(u8, text[0..head_len], "Output:\n"));
        return .{
            .chunk = chunk,
            .seconds = seconds,
            .code = code,
            .tokens = tokens,
            .head = text[0..head_len],
            .output = text[head_len..],
        };
    }

    fn field(rest: *[]const u8, prefix: []const u8, end: []const u8) ?[]const u8 {
        assert(prefix.len > 0);
        assert(end.len > 0);
        if (!std.mem.startsWith(u8, rest.*, prefix)) return null;
        const at = std.mem.indexOf(u8, rest.*[prefix.len..], end) orelse return null;
        const value = rest.*[prefix.len..][0..at];
        rest.* = rest.*[prefix.len + at + end.len ..];
        return value;
    }

    /// The reply for the call, in a fixed key order. Split, it is the compact
    /// form: the trace, the structured result, and the text before its output as
    /// `output_prefix`. Otherwise it is the full form: the whole text as `output`, the
    /// structured result, and the trace last.
    fn write(p: Process, out: *json.Out, split: bool) json.Error!void {
        assert(std.mem.endsWith(u8, p.head, "Output:\n"));
        // The head and the output are adjacent in the text the workspace wrote.
        assert(p.head.ptr + p.head.len == p.output.ptr);
        if (split) {
            try out.raw("{");
            try p.writeTrace(out);
            try out.raw(",\"success\":true,");
            try p.writeStructured(out);
            try out.raw(",\"metadata\":null,\"output_prefix\":");
            try out.string(p.head);
            return out.byte('}');
        }
        try out.raw("{\"output\":");
        // `head` and `output` are adjacent in the text the workspace wrote.
        try out.string(p.head.ptr[0 .. p.head.len + p.output.len]);
        try out.raw(",\"success\":true,");
        try p.writeStructured(out);
        try out.raw(",\"metadata\":null,");
        try p.writeTrace(out);
        try out.byte('}');
    }

    fn writeTrace(p: Process, out: *json.Out) json.Error!void {
        try out.raw("\"process_trace\":{\"exit_code\":");
        try out.raw(p.code);
        try out.raw(",\"session_id\":null,\"original_token_count\":");
        try out.raw(p.tokens);
        try out.raw(",\"output_bytes\":");
        try out.int(p.output.len);
        try out.raw(",\"wall_time_seconds\":");
        try out.raw(p.seconds);
        try out.byte('}');
    }

    fn writeStructured(p: Process, out: *json.Out) json.Error!void {
        try out.raw("\"structured_result\":{\"chunk_id\":");
        try out.string(p.chunk);
        try out.raw(",\"wall_time_seconds\":");
        try out.raw(p.seconds);
        try out.raw(",\"exit_code\":");
        try out.raw(p.code);
        try out.raw(",\"original_token_count\":");
        try out.raw(p.tokens);
        try out.raw(",\"output\":");
        try out.string(p.output);
        try out.byte('}');
    }
};

test {
    _ = pricing;
}
