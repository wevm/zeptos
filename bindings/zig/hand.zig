//! Both sides of a hand behind the C library, with the names the host, the SDK, the CLI and the
//! simulations use. `zs_*` decides for the hand (blood/capi/hand_server.c), and `zh_*` for the
//! brain (blood/capi/hand.c and blood/capi/hand_native.c). The host owns each connection, its tasks
//! and the workspace.
//!
//! What crosses as JSON is read and written with `core.json`, which passes bytes that are no UTF-8
//! on as they are, as the library does. A call that returns nothing ran out of memory.
const std = @import("std");
const json = @import("core").json;

const Writer = std.Io.Writer;

/// The largest frame that a hand reads, which its catalog names.
pub const max_frame_bytes = 1 << 20;

/// The reply of a call that a cancel stopped.
pub const call_cancelled = "the call or its session was cancelled while it ran; its outcome is " ++
    "unknown and it was not retried";

/// What a request came to: its JSON value, or the message of its refusal.
pub const Result = union(enum) { ok: []const u8, err: []const u8 };

// The hand's side.

/// The rules of `zeptos hand --pricing`.
pub const pricing = struct {
    /// A rules file that reads, as its text.
    pub const Pricing = struct {
        text: []const u8,

        /// Checks `text`, which the rules borrow. An error's message lives in `arena`.
        pub fn parse(
            arena: std.mem.Allocator,
            text: []const u8,
        ) error{OutOfMemory}!union(enum) { ok: Pricing, err: []const u8 } {
            const result = zs_server_pricing_error(text.ptr, size(text)) orelse
                return error.OutOfMemory;
            defer zs_result_free(result);
            if (zs_result_kind(result) == 1) return .{ .ok = .{ .text = text } };
            return .{ .err = try arena.dupe(u8, serverText(result)) };
        }
    };
};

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
    /// The host runs Code Mode cells, so the catalog leaves out `tools_only`.
    cells: bool = false,
    /// The host runs the operations of cells whose engine the brain runs (`Call.cell`).
    steps: bool = false,
    /// The bytes of kept replies the hand holds at most.
    max_kept_bytes: u64 = 16 * max_frame_bytes,
};

/// A call or `Notices` wait the host runs on its own task.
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
    /// The flags of the request that shape the run and the reply.
    flags: Flags = .{},
    /// Set for an operation on the cells whose engine the brain runs.
    cell: ?CellOp = null,

    pub const Flags = struct {
        compact: bool = false,
        output_prefix: bool = false,
        resumable: bool = false,
        fresh: bool = false,
    };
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
/// operations in `cell` in order, and answers each through `cellAnswer`.
pub const Action = struct {
    send: []const []const u8 = &.{},
    start: ?Call = null,
    stop: []const u64 = &.{},
    after: ?[]const u8 = null,
    cell: []const cells.Op = &.{},
};

pub const cells = struct {
    /// An operation of a Code Mode cell.
    pub const Op = struct {
        id: u64,
        kind: enum { cell, tool, wait, cancel },
        /// For `cancel`: the operation to stop.
        stream: u64 = 0,
        /// For `cell`: the request for the cell runtime. For `wait`: the milliseconds.
        payload: []const u8 = "",
        /// For `tool`: the nested call, which the host runs as it runs a `Call`.
        call: ?Call = null,
    };
};

/// How a call ended, which `finish` turns into its reply.
pub const Ran = union(enum) {
    /// The tool's text, whether it failed, and the background notices that joined it.
    output: struct { text: []const u8, is_error: bool, notices: []const []const u8 = &.{} },
    /// A `Notices` wait's notices and whether a task still runs.
    notices: struct { notices: []const []const u8, busy: bool },
    /// A cell operation's answer.
    cell: Result,
    /// A cancel stopped the call before it ended.
    cancelled,
};

/// A hand's decisions. What a function returns lives in its `arena`.
pub const Server = struct {
    gpa: std.mem.Allocator,
    handle: *ServerHandle,

    pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Server {
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        writeOptions(&out.writer, options) catch return error.OutOfMemory;
        const text = out.written();
        // The rules read already, so only memory can run out.
        const handle = zs_server_open(text.ptr, size(text)) orelse return error.OutOfMemory;
        return .{ .gpa = gpa, .handle = handle };
    }

    pub fn deinit(s: *Server) void {
        zs_server_close(s.handle);
        s.* = undefined;
    }

    /// The `catalog` frame the hand sends first on each connection.
    pub fn catalog(s: *Server, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return serverCopy(arena, zs_server_catalog(s.handle));
    }

    /// What to do with one text frame from the brain.
    pub fn receive(
        s: *Server,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}!Action {
        return readAction(arena, zs_server_receive(s.handle, text.ptr, size(text)));
    }

    /// The reply of `call`, which ended as `ran`.
    pub fn finish(
        s: *Server,
        arena: std.mem.Allocator,
        call: Call,
        ran: Ran,
    ) error{OutOfMemory}![]const u8 {
        var out: Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        writeCall(&out.writer, call) catch return error.OutOfMemory;
        const named = out.written().len;
        writeRan(&out.writer, ran) catch return error.OutOfMemory;
        const ended = out.written()[named..];
        return serverCopy(
            arena,
            zs_server_finish(s.handle, out.written().ptr, @intCast(named), ended.ptr, size(ended)),
        );
    }

    /// `text` as it goes to the wire: a reply or update to a quoted request carries its charge.
    pub fn stamp(
        s: *Server,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}![]const u8 {
        return serverCopy(arena, zs_server_stamp(s.handle, text.ptr, size(text)));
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
        var digits: [20]u8 = undefined;
        const id = std.fmt.bufPrint(&digits, "{d}", .{op}) catch unreachable;
        return readAction(
            arena,
            zs_server_cell_answer(s.handle, id.ptr, size(id), status, bytes.ptr, size(bytes)),
        );
    }

    /// The connection ended, and the host carries out the operations, which stop what the cells
    /// ran.
    pub fn disconnected(s: *Server, arena: std.mem.Allocator) error{OutOfMemory}![]const cells.Op {
        return (try readAction(arena, zs_server_disconnected(s.handle))).cell;
    }
};

fn writeOptions(w: *Writer, o: Options) Writer.Error!void {
    try w.writeAll("{\"name\":");
    try writeText(w, o.name);
    inline for (.{ "workspace", "platform", "os_version", "shell", "runtime_id" }) |name|
        try writeMember(w, name, @field(o, name));
    if (o.pricing) |rules| try writeMember(w, "pricing", rules.text);
    try w.print(",\"is_git\":{},\"cells\":{},\"steps\":{},\"kept_bytes\":{d}}}", .{
        o.is_git,
        o.cells,
        o.steps,
        o.max_kept_bytes,
    });
}

/// Writes what the reply needs of a call.
fn writeCall(w: *Writer, call: Call) Writer.Error!void {
    try w.print("{{\"id\":\"{d}\"", .{call.id});
    inline for (.{ "session", "turn", "call_id", "name", "input", "model" }) |name|
        try writeMember(w, name, @field(call, name));
    const f = call.flags;
    try w.print(",\"compact\":{},\"output_prefix\":{},\"resumable\":{}}}", .{
        f.compact,
        f.output_prefix,
        f.resumable,
    });
}

fn writeRan(w: *Writer, ran: Ran) Writer.Error!void {
    switch (ran) {
        .output => |o| {
            try w.print("{{\"is_error\":{}", .{o.is_error});
            try writeMember(w, "output", o.text);
            try writeList(w, o.notices);
        },
        .notices => |n| {
            try w.print("{{\"busy\":{}", .{n.busy});
            try writeList(w, n.notices);
        },
        .cell => |result| {
            try w.writeAll("{\"cancelled\":false");
            switch (result) {
                .ok => |value| try writeMember(w, "value", value),
                .err => |message| try writeMember(w, "refused", message),
            }
        },
        .cancelled => try w.writeAll("{\"cancelled\":true"),
    }
    try w.writeByte('}');
}

fn writeList(w: *Writer, notices: []const []const u8) Writer.Error!void {
    try w.writeAll(",\"notices\":[");
    for (notices, 0..) |text, i| {
        if (i > 0) try w.writeByte(',');
        try writeText(w, text);
    }
    try w.writeByte(']');
}

fn writeMember(w: *Writer, name: []const u8, value: []const u8) Writer.Error!void {
    try w.print(",\"{s}\":", .{name});
    try writeText(w, value);
}

fn writeText(w: *Writer, text: []const u8) Writer.Error!void {
    return std.json.Stringify.encodeJsonString(text, .{}, w);
}

/// The JSON of an action (blood/hand/action.blood), whose ids are decimal strings.
const Wire = struct {
    send: []const json.String,
    start: ?WireCall,
    stop: []const json.String,
    after: ?json.String,
    cell: []const struct {
        id: json.String,
        kind: json.String,
        stream: json.String,
        payload: json.String,
        call: ?WireCall = null,
    },

    const WireCall = struct {
        id: json.String,
        session: json.String,
        turn: json.String,
        call_id: json.String,
        name: json.String,
        input: json.String,
        notices_ms: ?json.Uint(u64),
        budget: ?json.String,
        model: json.String,
        background: bool,
        compact: bool,
        output_prefix: bool,
        resumable: bool,
        fresh: bool,
        cell: ?WireCell = null,

        fn read(w: WireCall) Call {
            return .{
                .id = number(w.id),
                .session = w.session.value,
                .turn = w.turn.value,
                .call_id = w.call_id.value,
                .name = w.name.value,
                .input = w.input.value,
                .notices_ms = if (w.notices_ms) |ms| ms.value else null,
                .budget = if (w.budget) |tokens| number(tokens) else std.math.maxInt(u64),
                .model = w.model.value,
                .background = w.background,
                .flags = .{
                    .compact = w.compact,
                    .output_prefix = w.output_prefix,
                    .resumable = w.resumable,
                    .fresh = w.fresh,
                },
                .cell = if (w.cell) |cell| cell.read() else null,
            };
        }
    };

    const WireCell = struct {
        kind: json.String,
        run: json.String,
        op: ?json.String,
        at: json.String,
        max_checks: json.String,
        memory_bytes: json.String,
        data: json.String,
        more: bool,

        fn read(w: WireCell) CellOp {
            const op = if (w.op) |id| number(id) else null;
            const Does = std.meta.Tag(@FieldType(CellOp, "does"));
            return .{
                .run = number(w.run),
                .does = switch (std.meta.stringToEnum(Does, w.kind.value).?) {
                    .step => .{ .step = .{
                        .op = op.?,
                        .at = number(w.at),
                        .data = w.data.value,
                        .more = w.more,
                        .max_checks = number(w.max_checks),
                        .memory_bytes = number(w.memory_bytes),
                    } },
                    .read => .{ .read = .{ .op = op.?, .at = number(w.at) } },
                    .drop => .{ .drop = op },
                },
            };
        }
    };
};

/// The library writes each number that it passes as a string.
fn number(text: json.String) u64 {
    return std.fmt.parseInt(u64, text.value, 10) catch unreachable;
}

fn readAction(arena: std.mem.Allocator, result: ?*ServerResult) error{OutOfMemory}!Action {
    const text = try serverCopy(arena, result);
    const wire = json.parse(Wire, arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    const send = try arena.alloc([]const u8, wire.send.len);
    for (wire.send, send) |from, *to| to.* = from.value;
    const stop = try arena.alloc(u64, wire.stop.len);
    for (wire.stop, stop) |from, *to| to.* = number(from);
    const ops = try arena.alloc(cells.Op, wire.cell.len);
    for (wire.cell, ops) |from, *to| to.* = .{
        .id = number(from.id),
        .kind = std.meta.stringToEnum(@FieldType(cells.Op, "kind"), from.kind.value).?,
        .stream = number(from.stream),
        .payload = from.payload.value,
        .call = if (from.call) |call| call.read() else null,
    };
    return .{
        .send = send,
        .start = if (wire.start) |call| call.read() else null,
        .stop = stop,
        .after = if (wire.after) |frame| frame.value else null,
        .cell = ops,
    };
}

// The brain's side.

/// The ledger of a brain's requests (`specs/011-hands`, H1 to H6 and H9). A request has a slot, and
/// the host reports what happens to it and asks for the next move. The caller guards it with a
/// lock.
pub const Ledger = struct {
    handle: *LedgerHandle,
    /// The number of the open connection, raised by each connect, or 0 while none stands.
    link: u32 = 0,
    /// The runtime that the last catalog named.
    runtime: u64 = 0,

    /// What the brain does next for a request, in the order of `zh_ledger_step`'s numbers.
    pub const Move = enum(u32) {
        /// Wait.
        none,
        /// The request moved on without a frame, so ask again.
        again,
        /// Write the request's row.
        record,
        /// Write its `request` frame.
        send,
        /// Write a `resume` frame that names it.
        resume_call,
        /// Write its reply's row.
        store,
        /// Write an `ack` frame that names it.
        ack,
        /// The outcome is the reply's value.
        value,
        /// The hand never received the request.
        not_dispatched,
        /// The outcome is unknown.
        unknown,
    };

    const Event = enum(u32) {
        act,
        clear,
        admit,
        connected,
        dropped,
        recorded,
        reply,
        stored,
        deadline,
    };

    pub fn open(calls: u32) error{OutOfMemory}!Ledger {
        return .{ .handle = zh_ledger_open(calls) orelse return error.OutOfMemory };
    }

    pub fn close(l: *Ledger) void {
        zh_ledger_close(l.handle);
        l.* = undefined;
    }

    /// Returns the next move of request `x`.
    pub fn act(l: *Ledger, x: u32) Move {
        return l.step(.act, x, 0);
    }

    /// Frees slot `x`, whose request ended.
    pub fn clear(l: *Ledger, x: u32) void {
        _ = l.step(.clear, x, 0);
    }

    /// The journal holds request `x`, which takes a free slot.
    pub fn admit(l: *Ledger, x: u32) void {
        _ = l.step(.admit, x, 0);
    }

    /// The hand connected, and its catalog names `runtime`.
    pub fn connected(l: *Ledger, runtime: u64) void {
        _ = l.step(.connected, 0, runtime);
        l.runtime = runtime;
        l.link = zh_ledger_link(l.handle);
    }

    pub fn dropped(l: *Ledger) void {
        _ = l.step(.dropped, 0, 0);
        l.link = 0;
    }

    /// The row of request `x` is written.
    pub fn recorded(l: *Ledger, x: u32) void {
        _ = l.step(.recorded, x, 0);
    }

    /// The reply to request `x` arrived, and `received` is false when the hand never had the
    /// request. Returns whether the brain waited for it.
    pub fn reply(l: *Ledger, x: u32, received: bool) bool {
        return l.step(.reply, x, @intFromBool(!received)) == .store;
    }

    /// The row of the reply to `x` is written.
    pub fn stored(l: *Ledger, x: u32) void {
        _ = l.step(.stored, x, 0);
    }

    /// Request `x` passed its deadline, so its outcome is unknown if it went out.
    pub fn deadline(l: *Ledger, x: u32) void {
        _ = l.step(.deadline, x, 0);
    }

    fn step(l: *Ledger, event: Event, x: u32, value: u64) Move {
        return @fromBackingInt(zh_ledger_step(l.handle, @backingInt(event), x, value));
    }
};

/// A text of the library, which the caller frees.
pub const Text = struct {
    result: *BrainResult,

    pub fn bytes(t: Text) []const u8 {
        return brainText(t.result);
    }

    pub fn deinit(t: Text) void {
        zh_result_free(t.result);
    }

    fn of(result: ?*BrainResult) error{OutOfMemory}!Text {
        return .{ .result = result orelse return error.OutOfMemory };
    }
};

/// What a brain asks a hand to do. The library writes the operation with the flags of its request.
pub const Operation = union(enum) {
    /// A tool call.
    call: Brain,
    /// An `exec` or `wait` call, which the hand runs as a cell with calls to `host_tools`.
    cell: Brain,
    /// A piece of one cell operation of the brain's engine, whose last piece runs it on the hand.
    cell_step: struct {
        session_id: []const u8,
        /// Names the brain's cells, so a step from a brain that restarted finds none of the old.
        run: u64,
        op: u64,
        /// Where `data` starts in the operation's payload.
        at: u64,
        data: []const u8,
        more: bool,
        max_checks: u64,
        memory_bytes: u64,
    },
    /// Asks for the piece at byte `at` of an operation's report.
    cell_read: struct { session_id: []const u8, run: u64, op: u64, at: u64 },
    /// Drops the cell that operation `op` last drove, or with null every cell of the session.
    cell_drop: struct { session_id: []const u8, run: u64, op: ?u64 },
    /// Ends the turn of the session it names.
    cancel_turn: []const u8,

    pub const Brain = struct {
        /// The harness of the session, which decides the budget and the tools the hand may run.
        harness: []const u8 = "codex",
        model: []const u8,
        session_id: []const u8,
        call_id: []const u8,
        /// The session's turn, from 1.
        turn: u32 = 1,
        host_context: []const u8 = "",
        name: []const u8,
        /// The tool input's JSON.
        input: []const u8,
        host_tools: []const []const u8 = &.{},
    };

    /// Returns the `request` frame with id `id`. `fresh` says that the session has no past.
    pub fn frame(
        operation: Operation,
        id: u64,
        flags: struct { resumable: bool = false, fresh: bool = false },
    ) error{OutOfMemory}!Text {
        const fresh: u32 = @intFromBool(flags.fresh);
        const bits = fresh << 1 | @intFromBool(flags.resumable);
        return .of(switch (operation) {
            .call => |c| zh_call(
                id,
                bits,
                c.harness.ptr,
                size(c.harness),
                c.model.ptr,
                size(c.model),
                c.session_id.ptr,
                size(c.session_id),
                c.call_id.ptr,
                size(c.call_id),
                c.turn,
                c.host_context.ptr,
                size(c.host_context),
                c.name.ptr,
                size(c.name),
                c.input.ptr,
                size(c.input),
            ),
            .cell => |c| cell: {
                const gpa = std.heap.smp_allocator;
                const tools = try std.mem.join(gpa, "\n", c.host_tools);
                defer gpa.free(tools);
                break :cell zh_cell(
                    id,
                    bits,
                    c.harness.ptr,
                    size(c.harness),
                    c.model.ptr,
                    size(c.model),
                    c.session_id.ptr,
                    size(c.session_id),
                    c.call_id.ptr,
                    size(c.call_id),
                    c.turn,
                    c.host_context.ptr,
                    size(c.host_context),
                    c.name.ptr,
                    size(c.name),
                    c.input.ptr,
                    size(c.input),
                    tools.ptr,
                    size(tools),
                );
            },
            .cell_step => |s| zh_cell_step(
                id,
                bits,
                s.session_id.ptr,
                size(s.session_id),
                s.run,
                s.op,
                s.at,
                s.data.ptr,
                size(s.data),
                @intFromBool(s.more),
                s.max_checks,
                s.memory_bytes,
            ),
            .cell_read => |r| zh_cell_read(
                id,
                bits,
                r.session_id.ptr,
                size(r.session_id),
                r.run,
                r.op,
                r.at,
            ),
            .cell_drop => |d| zh_cell_drop(
                id,
                d.session_id.ptr,
                size(d.session_id),
                d.run,
                d.op orelse 0,
            ),
            .cancel_turn => |s| zh_cancel_turn(id, bits, s.ptr, size(s)),
        });
    }
};

/// The frame that settles the replies to `ids`.
pub fn ack(ids: []const u64) error{OutOfMemory}!Text {
    return .of(zh_ack(ids.ptr, @intCast(ids.len)));
}

/// The frame that asks for the outcome of the requests `ids` after a drop.
pub fn resumeFrame(ids: []const u64) error{OutOfMemory}!Text {
    return .of(zh_resume(ids.ptr, @intCast(ids.len)));
}

/// The frame that answers callback `id` with the host tool's text.
pub fn callbackResult(id: u64, failed: bool, text: []const u8) error{OutOfMemory}!Text {
    return .of(zh_callback_result(id, @intFromBool(failed), text.ptr, size(text)));
}

pub const Catalog = struct {
    name: ?[]const u8,
    workspace: ?[]const u8,
    /// Names the hand's process, so another one shows a restart.
    runtime_id: ?[]const u8,
    tools: u32,
    /// The hand keeps a reply until its ack, and answers `resume`.
    resumable: bool,
    /// The hand runs Code Mode cells.
    cells: bool,
};

/// A frame of the hand, as the brain reads it.
pub const Frame = union(enum) {
    /// One that the brain skips.
    other,
    /// `received` is false when the hand never had the request.
    reply: struct { id: u64, result: Result, received: bool },
    /// A cell's call to the brain's host tool `name`, whose input is JSON.
    callback: Callback,
    catalog: Catalog,

    pub const Callback = struct {
        id: u64,
        name: []const u8,
        input: []const u8,
        call_id: []const u8,
    };

    /// Reads one frame, in `arena`.
    pub fn read(arena: std.mem.Allocator, text: []const u8) error{ BadFrame, OutOfMemory }!Frame {
        const result = zh_read(text.ptr, size(text)) orelse return error.OutOfMemory;
        defer zh_result_free(result);
        const id = zh_result_id(result);
        const held = try arena.dupe(u8, brainText(result));
        switch (zh_result_kind(result)) {
            0 => return .other,
            1 => return .{ .reply = .{ .id = id, .result = .{ .ok = held }, .received = true } },
            2 => return .{ .reply = .{
                .id = id,
                .result = .{ .err = held },
                .received = zh_result_value(result) == 0,
            } },
            3 => {
                const c = try parsed(struct {
                    name: json.String,
                    input: json.String,
                    call_id: json.String,
                }, arena, held);
                return .{ .callback = .{
                    .id = id,
                    .name = c.name.value,
                    .input = c.input.value,
                    .call_id = c.call_id.value,
                } };
            },
            4 => {
                const c = try parsed(struct {
                    name: ?json.String = null,
                    workspace: ?json.String = null,
                    runtime_id: ?json.String = null,
                    tools: json.Uint(u32),
                    resumable: bool,
                    cells: bool,
                }, arena, held);
                return .{ .catalog = .{
                    .name = if (c.name) |t| t.value else null,
                    .workspace = if (c.workspace) |t| t.value else null,
                    .runtime_id = if (c.runtime_id) |t| t.value else null,
                    .tools = c.tools.value,
                    .resumable = c.resumable,
                    .cells = c.cells,
                } };
            },
            else => return error.BadFrame,
        }
    }

    /// Reads JSON that the library wrote, so only memory can run out.
    fn parsed(comptime T: type, arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!T {
        return json.parse(T, arena, text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }
};

/// A tool's output as the model reads it: its text, or the JSON array of its content blocks.
pub const Output = struct {
    output: []const u8,
    success: bool,

    /// Rebuilds the output that the value of a reply holds, in `arena`.
    pub fn read(arena: std.mem.Allocator, value: []const u8) error{ BadFrame, OutOfMemory }!Output {
        const result = zh_output(value.ptr, size(value)) orelse return error.OutOfMemory;
        defer zh_result_free(result);
        if (zh_result_kind(result) != 0) return error.BadFrame;
        return .{
            .output = try arena.dupe(u8, brainText(result)),
            .success = zh_result_error(result) == 0,
        };
    }
};

/// RFC 6455 framing for the connection between a brain and a hand. The host pushes the bytes it
/// reads, takes whole messages, and writes the frames. The socket holds the unread input and the
/// fragments of a message within one bound.
pub const Socket = struct {
    handle: *SocketHandle,
    /// The last message, which the next call frees.
    last: ?*BrainResult = null,

    pub const Opcode = enum(u32) { text = 1, binary = 2, close = 8, ping = 9, pong = 10 };

    /// Which end this is. A server reads masked frames, and a client unmasked ones.
    pub const Role = enum(u32) { client = 0, server = 1 };

    /// A message, and a frame that the host writes before it reads again. Both live until the next
    /// call.
    pub const Next = struct {
        /// Null when the socket needs more bytes.
        kind: ?Opcode,
        bytes: []const u8,
        owed: ?struct { opcode: Opcode, payload: []const u8 },
    };

    pub fn open(role: Role, limit: u32) error{OutOfMemory}!Socket {
        const handle = zh_socket_open(@backingInt(role), limit) orelse
            return error.OutOfMemory;
        return .{ .handle = handle };
    }

    pub fn deinit(s: *Socket) void {
        if (s.last) |result| zh_result_free(result);
        zh_socket_close(s.handle);
        s.* = undefined;
    }

    /// Returns how many bytes it took. The rest fits after `next` returned a message.
    pub fn push(s: *Socket, bytes: []const u8) u32 {
        return zh_socket_push(s.handle, bytes.ptr, size(bytes));
    }

    pub fn next(s: *Socket) error{ Broken, OutOfMemory }!Next {
        if (s.last) |result| zh_result_free(result);
        s.last = zh_socket_next(s.handle);
        const result = s.last orelse return error.OutOfMemory;
        const kind = zh_result_kind(result);
        if (kind == 255) return error.Broken;
        const owed = zh_result_value(result);
        return .{
            .kind = if (kind == 0) null else @fromBackingInt(kind),
            .bytes = brainText(result),
            .owed = if (owed == 0) null else .{
                .opcode = @fromBackingInt(owed),
                .payload = brainExtra(result),
            },
        };
    }

    /// Whether the peer may end its input now, after the closing handshake.
    pub fn ended(s: *const Socket) bool {
        return zh_socket_ended(s.handle) != 0;
    }

    /// Records that the host sends a close. Returns false when one went out already.
    pub fn sendClose(s: *Socket) bool {
        return zh_socket_bye(s.handle) != 0;
    }

    /// A whole frame around `payload`. A client passes the key that masks it, and a server null.
    pub fn frame(opcode: Opcode, payload: []const u8, key: ?[4]u8) error{OutOfMemory}!Text {
        const at: ?[*]const u8 = if (key) |*k| k else null;
        return .of(zh_socket_frame(@backingInt(opcode), at, payload.ptr, size(payload)));
    }

    /// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key`.
    pub fn acceptKey(key: []const u8) error{OutOfMemory}![28]u8 {
        const text: Text = try .of(zh_socket_accept(key.ptr, size(key)));
        defer text.deinit();
        return text.bytes()[0..28].*;
    }
};

/// The `run_on_hand` tool: a command the model sends to another hand than the one that runs its
/// turn, with the files of the turn's workspace (`specs/017-offload`).
pub const offload = struct {
    pub const tool_name = "run_on_hand";

    /// A hand the model can name, with what it reads about it.
    pub const Described = struct { id: []const u8, description: []const u8 };

    /// The tool's description and its input's JSON Schema, in `arena`.
    pub fn definition(
        arena: std.mem.Allocator,
        hands: []const Described,
    ) error{OutOfMemory}!struct { description: []const u8, input_schema: []const u8 } {
        var out: Writer.Allocating = .init(arena);
        const w = &out.writer;
        for (hands, 0..) |hand, i| writeDescribed(w, hand, i == 0) catch return error.OutOfMemory;
        w.writeByte(']') catch return error.OutOfMemory;
        const list = out.written();
        const result = zh_offload_tool(list.ptr, size(list)) orelse return error.OutOfMemory;
        defer zh_result_free(result);
        return .{
            .description = try arena.dupe(u8, brainText(result)),
            .input_schema = try arena.dupe(u8, brainExtra(result)),
        };
    }

    fn writeDescribed(w: *Writer, hand: Described, first: bool) Writer.Error!void {
        try w.writeAll(if (first) "[{\"id\":" else ",{\"id\":");
        try writeText(w, hand.id);
        try writeMember(w, "description", hand.description);
        try w.writeByte('}');
    }

    /// The turn's hand, or the one that the model named.
    pub const Side = enum(u32) { here = 1, there = 2 };

    /// What the host does next, in the arena of the call that returned it.
    pub const Step = union(enum) {
        /// Run `sh.command` with this input on the hand of `side`, and pass its reply to `next`.
        call: struct { side: Side, input: []const u8 },
        /// The result the model reads.
        done: struct { text: []const u8, is_error: bool },

        fn of(arena: std.mem.Allocator, result: ?*BrainResult) error{OutOfMemory}!Step {
            const r = result orelse return error.OutOfMemory;
            defer zh_result_free(r);
            const text = try arena.dupe(u8, brainText(r));
            const kind = zh_result_kind(r);
            if (kind != 0) return .{ .call = .{ .side = @fromBackingInt(kind), .input = text } };
            return .{ .done = .{ .text = text, .is_error = zh_result_error(r) != 0 } };
        }
    };

    /// One call: `target`, then `start` once, then `next` with the reply of each step until one is
    /// done.
    pub const Run = struct {
        handle: *OffloadHandle,

        /// `input` is the model's, `own` the id of the turn's hand, and `key` a random number.
        pub fn open(input: []const u8, own: []const u8, key: u64) error{OutOfMemory}!Run {
            return .{ .handle = zh_offload_open(input.ptr, size(input), own.ptr, size(own), key) orelse
                return error.OutOfMemory };
        }

        pub fn close(c: Run) void {
            zh_offload_close(c.handle);
        }

        /// The id of the hand to reach, or the text that refuses the call, in `arena`.
        pub fn target(c: Run, arena: std.mem.Allocator) error{OutOfMemory}!Result {
            const result = zh_offload_hand(c.handle) orelse return error.OutOfMemory;
            defer zh_result_free(result);
            const text = try arena.dupe(u8, brainText(result));
            return if (zh_result_error(result) != 0) .{ .err = text } else .{ .ok = text };
        }

        /// The first step between the workspaces `here` and `there`, or the refusal when `there` is
        /// null, since no hand has the name.
        pub fn start(
            c: Run,
            arena: std.mem.Allocator,
            here: []const u8,
            there: ?[]const u8,
        ) error{OutOfMemory}!Step {
            const other = there orelse "";
            return .of(arena, zh_offload_start(
                c.handle,
                @intFromBool(there != null),
                here.ptr,
                size(here),
                other.ptr,
                size(other),
            ));
        }

        /// The step after the one that returned `reply`.
        pub fn next(
            c: Run,
            arena: std.mem.Allocator,
            reply: []const u8,
            failed: bool,
        ) error{OutOfMemory}!Step {
            return .of(arena, zh_offload_next(
                c.handle,
                @intFromBool(failed),
                reply.ptr,
                size(reply),
            ));
        }
    };
};

/// The length of an argument, which the library bounds by `u32`.
fn size(bytes: []const u8) u32 {
    return @intCast(bytes.len);
}

fn serverText(result: *const ServerResult) []const u8 {
    return zs_result_ptr(result)[0..zs_result_len(result)];
}

fn serverCopy(arena: std.mem.Allocator, result: ?*ServerResult) error{OutOfMemory}![]const u8 {
    const r = result orelse return error.OutOfMemory;
    defer zs_result_free(r);
    return arena.dupe(u8, serverText(r));
}

fn brainText(result: *const BrainResult) []const u8 {
    return zh_result_ptr(result)[0..zh_result_len(result)];
}

fn brainExtra(result: *const BrainResult) []const u8 {
    return zh_result_extra_ptr(result).?[0..zh_result_extra_len(result)];
}

const ServerHandle = opaque {};
const ServerResult = opaque {};
const LedgerHandle = opaque {};
const SocketHandle = opaque {};
const OffloadHandle = opaque {};
const BrainResult = opaque {};

extern fn zs_server_open([*]const u8, u32) ?*ServerHandle;
extern fn zs_server_close(*ServerHandle) void;
extern fn zs_server_pricing_error([*]const u8, u32) ?*ServerResult;
extern fn zs_server_catalog(*ServerHandle) ?*ServerResult;
extern fn zs_server_receive(*ServerHandle, [*]const u8, u32) ?*ServerResult;
extern fn zs_server_finish(*ServerHandle, [*]const u8, u32, [*]const u8, u32) ?*ServerResult;
extern fn zs_server_stamp(*ServerHandle, [*]const u8, u32) ?*ServerResult;
extern fn zs_server_cell_answer(*ServerHandle, [*]const u8, u32, u32, [*]const u8, u32) ?*ServerResult;
extern fn zs_server_disconnected(*ServerHandle) ?*ServerResult;
extern fn zs_result_kind(*const ServerResult) u32;
extern fn zs_result_ptr(*const ServerResult) [*]const u8;
extern fn zs_result_len(*const ServerResult) u32;
extern fn zs_result_free(*ServerResult) void;

extern fn zh_ledger_open(u32) ?*LedgerHandle;
extern fn zh_ledger_close(*LedgerHandle) void;
extern fn zh_ledger_step(*LedgerHandle, u32, u32, u64) u32;
extern fn zh_ledger_link(*const LedgerHandle) u32;
extern fn zh_call(u64, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_cell(u64, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_cell_step(u64, u32, [*]const u8, u32, u64, u64, u64, [*]const u8, u32, u32, u64, u64) ?*BrainResult;
extern fn zh_cell_read(u64, u32, [*]const u8, u32, u64, u64, u64) ?*BrainResult;
extern fn zh_cell_drop(u64, [*]const u8, u32, u64, u64) ?*BrainResult;
extern fn zh_cancel_turn(u64, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_callback_result(u64, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_ack([*]const u64, u32) ?*BrainResult;
extern fn zh_resume([*]const u64, u32) ?*BrainResult;
extern fn zh_read([*]const u8, u32) ?*BrainResult;
extern fn zh_output([*]const u8, u32) ?*BrainResult;
extern fn zh_socket_open(u32, u32) ?*SocketHandle;
extern fn zh_socket_close(*SocketHandle) void;
extern fn zh_socket_push(*SocketHandle, [*]const u8, u32) u32;
extern fn zh_socket_next(*SocketHandle) ?*BrainResult;
extern fn zh_socket_ended(*const SocketHandle) u32;
extern fn zh_socket_bye(*SocketHandle) u32;
extern fn zh_socket_frame(u32, ?[*]const u8, [*]const u8, u32) ?*BrainResult;
extern fn zh_socket_accept([*]const u8, u32) ?*BrainResult;
extern fn zh_offload_tool([*]const u8, u32) ?*BrainResult;
extern fn zh_offload_open([*]const u8, u32, [*]const u8, u32, u64) ?*OffloadHandle;
extern fn zh_offload_close(*OffloadHandle) void;
extern fn zh_offload_hand(*const OffloadHandle) ?*BrainResult;
extern fn zh_offload_start(*OffloadHandle, u32, [*]const u8, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_offload_next(*OffloadHandle, u32, [*]const u8, u32) ?*BrainResult;
extern fn zh_result_kind(*const BrainResult) u32;
extern fn zh_result_value(*const BrainResult) u32;
extern fn zh_result_error(*const BrainResult) u32;
extern fn zh_result_id(*const BrainResult) u64;
extern fn zh_result_ptr(*const BrainResult) [*]const u8;
extern fn zh_result_len(*const BrainResult) u32;
extern fn zh_result_extra_ptr(*const BrainResult) ?[*]const u8;
extern fn zh_result_extra_len(*const BrainResult) u32;
extern fn zh_result_free(*BrainResult) void;
