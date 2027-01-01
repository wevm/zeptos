//! The Code Mode cell loop, shared by every place a cell runs: the engine runs it for cells beside
//! the brain, and a hand runs it for the cells a brain sends it. It composes `core.cells`, the
//! live cells of a turn (`specs/007-cells`, C1 to C11), with `core.codemode`, the observation text
//! and the values nested calls return, and talks to its host only through a `Sink`. It sends `cell`
//! operations to the cell runtime (`src/cell`), nested calls as `tool` operations, timers as
//! `wait` operations, and cancels, and the host answers each through `answer`. An `exec` or `wait`
//! call's result goes to `Sink.result`, a JSON string or a JSON array of content items, the same
//! bytes wherever the loop runs.
//!
//! The behavior is the engine's, unchanged by the move: yields and their grace, the store, timers
//! as `wait` operations, preemption by a steer, and the turn's end. Each rule cites its oracle
//! where it is defined. No I/O, no clock, and no entropy: the host's clock arrives in `wait`
//! answers and in cell reports (`"now"`). It allocates from `gpa` per call.
const std = @import("std");
const core = @import("core");
const json = core.json;
const cells = core.cells;
const claude = core.harness.claude;
pub const mcp_result = @import("mcp_result.zig");

/// The operations the loop sends.
pub const Kind = enum { cell, tool, wait, cancel };

/// Where the loop's operations and results go.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Sends an operation and returns its id, unique among the host's operations. `stream` names
    /// the operation a `cancel` stops or the slot that issued a `tool`, and is 0 otherwise.
    send: *const fn (ctx: *anyopaque, kind: Kind, stream: u64, payload: []const u8) u64,
    /// The result of `exec` or `wait` call `call`, a JSON string or array. The bytes live only
    /// during the call.
    result: *const fn (ctx: *anyopaque, call: u16, ok: bool, out: []const u8) void,
    /// Exec call `call` started a cell in slot `slot`, at once or after it waited (C11).
    started: ?*const fn (ctx: *anyopaque, slot: u8, call: u16) void = null,
    /// Commit this cell's writes in settlement order, even when no observer waits for it.
    writes: ?*const fn (ctx: *anyopaque, entries: []const Stored) void = null,
    /// A nested call ended. It comes before the `cancel` of a call the loop stops, and never for
    /// a timer.
    ended: ?*const fn (ctx: *anyopaque, call: Ended) void = null,
};

/// How a nested call ended. The bytes live only during the call.
pub const Ended = struct {
    /// Its operation.
    op: u64,
    /// Its cell's `exec` call id, and its number in the cell.
    call_id: []const u8,
    n: u32,
    name: []const u8,
    status: enum { completed, failed, cancelled },
    /// The host's answer, or an MCP tool's `CallToolResult`. Empty for a cancelled call.
    result: []const u8 = "",
};

/// A nested call the host runs: its id in the cell, its operation, its name, its input's
/// `description`, and when it started. A `timer` is a `setTimeout`, whose operation is a `wait`,
/// and which no status or summary lists.
const NestedCall = struct {
    n: u32,
    op: u64,
    name: []u8,
    description: ?[]u8,
    started_ms: u64,
    timer: bool = false,
};

/// An `exec` call that waits for a slot (C11): its index, its id and code, owned, its yield, and
/// when it started on the host's clock.
const Waiting = struct {
    index: u16,
    call_id: []const u8,
    code: []const u8,
    yield_ms: ?u64,
    now: u64,
};

pub const Error = error{OutOfMemory};

/// Cell yields (`specs/007-cells`): an `exec` yields after 30 s on the codex harness and 10 s on
/// the claude harness, a `wait` after 10 s, a yield of 10 s or more gets 1 s of grace, and a `wait`
/// holds up to 5 s while nothing is reported.
const exec_yield_ms = 30_000;
const claude_exec_yield_ms = 10_000;
const wait_yield_ms = 10_000;
const quiet_ms = 5_000;

fn graced(ms: u64) u64 {
    return if (ms >= 10_000) ms + 1_000 else ms;
}

/// The host's clock in a `wait` answer, milliseconds as decimal digits, or 0.
pub fn clock(bytes: []const u8) u64 {
    return std.fmt.parseInt(u64, bytes, 10) catch 0;
}

/// Names a cell may call. On the claude harness they are the tools `exec`'s description declares
/// (`claude.nested_names`). On the codex harness they are the tools Codex CLI's description
/// declares (`codex/code-tools.json`), the hand tools, and the namespaced tools Codex declares when
/// it has them. With `agents`, the cells of either harness also reach the agent tools
/// (`claude.agent_names`), which the description declares then. A loop's host tools
/// (`Loop.host_names`) come after these, and any
/// other name is refused with `TOOL_NOT_AVAILABLE`. `sh.command` passes on either harness.
pub fn nestedTool(claude_harness: bool, agents: bool, name: []const u8) bool {
    // A command the brain's sandbox cannot run goes to the workspace on either harness, as
    // Zembed's shell yields it (`src/workspace/delegate.zig`).
    if (std.mem.eql(u8, name, "sh.command")) return true;
    const names = [_][]const u8{
        "apply_patch",
        "exec_command",
        "hands",
        "runners",
        "image_gen__imagegen",
        "web__run",
    };
    for (if (claude_harness) &claude.nested_names else &names) |known| if (std.mem.eql(
        u8,
        known,
        name,
    )) return true;
    if (agents) for (claude.agent_names) |known| if (std.mem.eql(
        u8,
        known,
        name,
    )) return true;
    return false;
}

/// A stored value: its key and its JSON text, owned.
pub const Stored = struct { hand: []u8 = &.{}, key: []u8, value: []u8 };

/// One item of a report's `output`: a text, or an image's data URL and detail.
const OutputItem = struct {
    text: ?json.String = null,
    image_url: ?json.String = null,
    detail: ?json.String = null,
};

/// A cell's report after a cell operation, as `onReport` reads it.
const Report = struct {
    calls: []const struct {
        id: json.Uint(u32),
        tool: json.String,
        input: json.String,
        operation_id: ?json.String = null,
        timer: bool = false,
    } = &.{},
    cleared: []const json.Uint(u32) = &.{},
    output: []const OutputItem = &.{},
    stores: []const struct { key: json.String, value: json.String } = &.{},
    yield: bool = false,
    @"error": ?json.String = null,
    now: ?json.Uint(u64) = null,
    /// A deterministic cell's answers since its last snapshot pass, a JSON array.
    answers: json.Raw = .{},
    /// A fresh deterministic cell's seed and start time, on its first report.
    deterministic: json.Raw = .{},
};

/// The most UTF-16 code units of keys and values a session stores, the `room` of
/// `empty_context` in zembed's `src/cell/cell.zig`. Codex sets no bound.
pub const stored_units = 1 << 20;

fn freeStored(gpa: std.mem.Allocator, list: *std.ArrayList(Stored)) void {
    for (list.items) |entry| {
        gpa.free(entry.hand);
        gpa.free(entry.key);
        gpa.free(entry.value);
    }
    list.deinit(gpa);
}

/// A cell's pending writes and the session's committed values use the same replacement order.
fn putStored(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(Stored),
    hand: []const u8,
    key: []const u8,
    value: []const u8,
) error{OutOfMemory}!void {
    const data = try gpa.dupe(u8, value);
    errdefer gpa.free(data);
    for (list.items) |*entry| {
        if (!std.mem.eql(u8, entry.hand, hand) or !std.mem.eql(u8, entry.key, key)) continue;
        gpa.free(entry.value);
        entry.value = data;
        return;
    }
    try list.ensureUnusedCapacity(gpa, 1);
    const scope = try gpa.dupe(u8, hand);
    errdefer gpa.free(scope);
    list.appendAssumeCapacity(.{ .hand = scope, .key = try gpa.dupe(u8, key), .value = data });
}

fn utf16Units(text: []const u8) u64 {
    const units: u64 = std.unicode.calcUtf16LeLen(text) catch text.len;
    // UTF-8 needs at least one byte for each UTF-16 code unit.
    std.debug.assert(units <= text.len);
    return units;
}

fn appendJsonString(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    try list.ensureUnusedCapacity(gpa, text.len * 6 + 2);
    var out: json.Out = .{ .buffer = list.allocatedSlice(), .len = @intCast(list.items.len) };
    out.string(text) catch unreachable;
    list.items.len = out.len;
}

/// What the loop keeps for each slot of `core.cells`: the bytes and operations the core's counts
/// stand for.
const Cell = struct {
    /// The `exec` call's id, owned, which names the cell to the host and its nested calls.
    call_id: []u8 = &.{},
    /// The last cell operation, which names the cell to the host when it is cancelled.
    op: u64 = 0,
    /// The observer's timer.
    timer: u64 = 0,
    /// When the observer's call started and the latest time the host reported, on its clock.
    observed_at: u64 = 0,
    now: u64 = 0,
    /// The observer's yield time and quiet time, in milliseconds. A quiet time no longer than
    /// the yield time is none.
    yield_ms: u64 = 0,
    quiet_ms: u64 = 0,
    obs: core.codemode.Observation = .{},
    /// The nested calls the host runs.
    nested: std.ArrayList(NestedCall) = .empty,
    /// Settled calls not sent to the cell yet, each a cell operation payload, owned.
    resolves: std.ArrayList([]u8) = .empty,
    /// An ended cell's script error, owned, for the `wait` that takes its end.
    failure: ?[]u8 = null,
    /// The cell's `store` writes, kept until the cell completes or fails, as Codex applies a
    /// cell's writes with its result (`code-mode-runtime/src/runtime/mod.rs:329-333`).
    stores: std.ArrayList(Stored) = .empty,
    /// The snapshot of the cell's latest wait as base64 text, owned, or empty. The engine takes
    /// it into the intent of the wait's first nested call (`specs/006-journal` J10).
    snapshot: []u8 = &.{},
    /// With no answers to replay, spawn emits the first wait's output again.
    thawing: bool = false,
    /// The cell's start operation with the seed and start time its first report carried, owned,
    /// or empty once the engine took it into the cell's first nested intent. A restart replays
    /// it when the snapshot does not thaw (J10).
    start: []u8 = &.{},
    /// The answers the cell's reports carried since the engine last took them, each a JSON
    /// object, joined by commas, which a replay settles in order.
    answers: std.ArrayList(u8) = .empty,
};

pub const Loop = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    /// A hand can serve several sessions through one runtime. A brain has its own runtime.
    serial: u64 = 0,
    /// The claude harness's texts and yields, else the codex harness's.
    claude: bool = false,
    /// The session may have agents, so its cells reach the agent tools.
    agents: bool = false,
    /// The harness offers its own tools, so its cells reach them. Off, a cell reaches only the
    /// host's tools.
    harness_tools: bool = true,
    /// The host's tools, borrowed, which a cell calls by each one's global name
    /// (`core.declaration`), as the `exec` description declares them. Each nested call names the
    /// tool as the host defined it.
    host_names: []const []const u8 = &.{},
    /// Each host tool's MCP server, or empty, at the index of its name in `host_names`. A cell
    /// gets an MCP tool's answer as its `CallToolResult` (`mcp_result`).
    host_servers: []const []const u8 = &.{},
    /// Whether each host tool lasts until its work ends, at the index of its name in `host_names`.
    /// An observer holds while its cell runs such a call, so the model never polls for it.
    host_waits: []const bool = &.{},
    /// Frames an MCP tool's answer (`mcp_result.frame`). The engine sets it only in a build that
    /// serves MCP tools, so a build without them links no framing code.
    frame: ?*const fn (
        std.mem.Allocator,
        mcp_result.Form,
        []const u8,
        []const u8,
    ) mcp_result.Error!mcp_result.Framed = null,
    /// The `ALL_TOOLS` entries a new cell sees, a JSON array, borrowed, or empty for none.
    all_tools: []const u8 = "",
    /// The live cells of the turn (`core.cells`), and the loop's side of each.
    state: cells.State = .{},
    data: [cells.max_cells]Cell = @splat(.{}),
    /// The session's values that cells `store`, each `{key, value}` with the value as JSON
    /// text, owned, in the order each key was first stored. They live as long as the loop, as
    /// Codex keeps them for its session.
    stored: std.ArrayList(Stored) = .empty,
    /// The selected hand, borrowed from the engine for this turn. All hands share one cap.
    hand: []const u8 = "",
    /// UTF-16 code units of the keys and values in `stored`, at most `stored_units`.
    stored_used: u64 = 0,
    /// Builds operation payloads.
    segment: std.ArrayList(u8) = .empty,
    /// The `exec` calls that wait for a slot, oldest first (C11). A reply's calls bound them.
    waiting: std.ArrayList(Waiting) = .empty,
    /// Cells with an id below this one ran in a process that crashed, and are gone unless a
    /// restart thawed them. 0 when the loop's host never restarted a turn.
    lost_below: u32 = 0,
    /// Each cell operation asks the host for the cell's snapshot at its waits, which the engine
    /// journals so a restart can thaw the cell (`specs/006-journal` J10).
    snapshots: bool = false,

    pub fn deinit(self: *Loop) void {
        for (&self.data) |*cell| self.freeCell(cell);
        self.dropWaiting();
        self.clearStored();
        self.segment.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn clearStored(self: *Loop) void {
        freeStored(self.gpa, &self.stored);
        self.stored = .empty;
        self.stored_used = 0;
    }

    /// Runs `exec` or `wait` call `index`, whose id is `call_id` and whose input is `input`, which
    /// started at `now` on the host's clock: an `exec` starts a cell, and a `wait` takes,
    /// terminates, or observes the cell it names. Another name is a tool `exec` declares, which
    /// is not a top-level tool. A codex `exec`'s input is its freeform text as a JSON string.
    pub fn call(
        self: *Loop,
        index: u16,
        name: []const u8,
        call_id: []const u8,
        input: []const u8,
        now: u64,
    ) Error!void {
        try self.run(index, name, call_id, input, now);
        try self.pump();
    }

    fn run(
        self: *Loop,
        index: u16,
        name: []const u8,
        call_id: []const u8,
        input: []const u8,
        now: u64,
    ) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var message: []const u8 = "";
        if (!std.mem.eql(u8, name, "exec") and !std.mem.eql(u8, name, "wait")) {
            // A name `exec` declares is not a top-level tool.
            const how = if (std.mem.indexOfScalar(
                u8,
                name,
                '-',
            ) != null or (name.len > 0 and std.ascii.isDigit(name[0])))
                try a.print("use the `tools` entry the exec description names for {s}", .{name})
            else
                try a.print("`await tools.{s}(...)`", .{name});
            const text = try a.print(
                "{s} is not a top-level tool, and nothing ran. The top-level tools are exec and " ++
                    "wait. Call {s} inside exec through the global tools object: {s}.",
                .{ name, name, how },
            );
            return self.textResult(index, text);
        }
        if (std.mem.eql(u8, name, "exec")) {
            const source = (if (self.claude)
                // Claude sends `{code, yield_time_ms, max_output_tokens}`, and an argument error
                // is the call's error text, before any cell runs.
                core.codemode.parseExecArguments(a, input, &message)
            else
                core.codemode.parseSource(
                    a,
                    (json.parse(json.String, a, input) catch return error.OutOfMemory).value,
                    &message,
                )) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Refused => return self.refuse(index, message),
                error.Invalid => return self.textResult(index, message),
            };
            const plan = cells.step(&self.state, .{ .exec = index });
            switch (plan.result) {
                .full => return self.refuseFull(index),
                .queued => {
                    const owned_id = try self.gpa.dupe(u8, call_id);
                    errdefer self.gpa.free(owned_id);
                    const code = try self.gpa.dupe(u8, source.code);
                    errdefer self.gpa.free(code);
                    try self.waiting.append(self.gpa, .{
                        .index = index,
                        .call_id = owned_id,
                        .code = code,
                        .yield_ms = source.yield_ms,
                        .now = now,
                    });
                    return;
                },
                else => {},
            }
            return self.startCell(plan.slot, .{
                .index = index,
                .call_id = call_id,
                .code = source.code,
                .yield_ms = source.yield_ms,
                .now = now,
            });
        }
        const arguments = core.codemode.parseWait(a, input, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return self.refuse(index, message),
        };
        // An id past u32 names no cell, since ids count up from 1.
        const plan = cells.step(
            &self.state,
            .{
                .wait = .{
                    .call = index,
                    .id = std.math.cast(u32, arguments.id) orelse 0,
                    .terminate = arguments.terminate,
                },
            },
        );
        const cell = &self.data[plan.slot];
        switch (plan.result) {
            // Zeptos's own text for a cell a crash cut off (J10). Codex CLI has no journal.
            .not_found => try self.refuse(index, if (arguments.id > 0 and
                arguments.id < self.lost_below)
                try a.print(
                    "exec cell {d} was lost when the host restarted, and it does not run again",
                    .{arguments.id},
                )
            else
                try a.print("exec cell {d} not found", .{arguments.id})),
            .observed => try self.refuse(
                index,
                try a.print("exec cell {d} already has an active observer", .{arguments.id}),
            ),
            .ended => try self.endCell(
                plan.slot,
                index,
                if (cell.failure) |f| .{ .failed = f } else .completed,
                0,
            ),
            .terminated => {
                self.cancelOp(cell.op);
                try self.endCell(plan.slot, index, .terminated, 0);
            },
            .none => {
                std.debug.assert(plan.timer == .yield);
                cell.observed_at = now;
                cell.now = @max(cell.now, now);
                cell.yield_ms = graced(arguments.yield_ms orelse wait_yield_ms);
                cell.quiet_ms = @max(cell.yield_ms, quiet_ms);
                cell.timer = self.sendTimer(cell.yield_ms);
            },
            .yielded, .full, .queued => unreachable,
        }
    }

    /// What a restart knows of a cell a crash cut off, from the journal (J10).
    pub const Cut = struct {
        /// The cell's id.
        id: u32,
        /// The `exec` call id that names the cell's nested calls.
        call_id: []const u8,
        /// Base64 text a host wrote at one of the cell's waits, or empty.
        snapshot: []const u8 = "",
        /// The cell's start operation with its seed and start time, or empty.
        start: []const u8 = "",
        /// The answers the cell settled before that wait, a JSON array, or empty for none.
        answers: []const u8 = "",
        /// The cell's `pendingOutput` at that wait, or empty.
        output: []const u8 = "",
    };

    /// Resumes cell `cut.id`, which a crash cut off: the host thaws it from its snapshot, or,
    /// when the snapshot is missing or does not thaw, replays its start with its answers. The
    /// cell runs on unobserved, and its first report lists every call it waits on. Returns its
    /// slot, or null when the turn's cells are at their limit and the cell stays lost (C8).
    pub fn thaw(self: *Loop, cut: Cut) Error!?u8 {
        std.debug.assert(cut.id != 0);
        std.debug.assert(cut.snapshot.len > 0 or cut.start.len > 0);
        const id = cut.id;
        const snapshot = cut.snapshot;
        const output = cut.output;
        self.segment.clearRetainingCapacity();
        if (cut.start.len > 0) {
            // The start ends in `}`, and its `id` is the `exec` call id.
            try self.segment.appendSlice(self.gpa, cut.start[0 .. cut.start.len - 1]);
            try self.segment.print(self.gpa, ",\"answers\":{s}", .{
                if (cut.answers.len > 0) cut.answers else "[]",
            });
        } else {
            try self.segment.appendSlice(self.gpa, "{\"id\":");
            try appendJsonString(self.gpa, &self.segment, cut.call_id);
        }
        if (snapshot.len > 0) try self.segment.print(self.gpa, ",\"thaw\":\"{s}\"", .{snapshot});
        try self.segment.append(self.gpa, '}');
        const owned_id = try self.gpa.dupe(u8, cut.call_id);
        const plan = cells.step(&self.state, .{ .thaw = id });
        if (plan.result == .full) {
            self.gpa.free(owned_id);
            return null;
        }
        std.debug.assert(plan.start);
        self.data[plan.slot] = .{
            .call_id = owned_id,
            .thawing = true,
            .obs = .{ .item_type = if (self.claude) "text" else "input_text" },
        };
        if (output.len > 0) try self.addOutput(&self.data[plan.slot], output);
        try self.sendCell(plan.slot);
        return plan.slot;
    }

    /// Adds a report's `output` JSON array to the cell's observation. Bytes that do not parse
    /// add nothing, since the engine stored them from `pendingOutput`.
    fn addOutput(self: *Loop, cell: *Cell, output: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const items = json.parse([]const OutputItem, arena.allocator(), output) catch return;
        std.debug.assert(output.len > 0);
        for (items) |item| try (if (item.image_url) |url|
            cell.obs.image(self.gpa, url.value, if (item.detail) |d| d.value else "high")
        else
            cell.obs.text(self.gpa, if (item.text) |t| t.value else ""));
    }

    /// Slot `slot`'s output since its last observer, owned, as a report's `output` JSON array,
    /// or empty when it has none. `thaw` restores it, since the cell sent it before its snapshot.
    pub fn pendingOutput(self: *Loop, slot: u8) Error![]u8 {
        std.debug.assert(slot < cells.max_cells);
        const obs = &self.data[slot].obs;
        if (obs.items.items.len == 0) return &.{};
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        for (obs.items.items, 0..) |item, i| {
            try out.append(self.gpa, if (i == 0) '[' else ',');
            const image = std.mem.indexOfScalar(u32, obs.images.items, @intCast(i)) != null;
            // An image item's text is its detail, a newline, and its URL.
            const cut = if (image) std.mem.indexOfScalar(u8, item.items, '\n') else null;
            if (cut) |at| {
                try out.appendSlice(self.gpa, "{\"image_url\":");
                try appendJsonString(self.gpa, &out, item.items[at + 1 ..]);
                try out.appendSlice(self.gpa, ",\"detail\":");
                try appendJsonString(self.gpa, &out, item.items[0..at]);
            } else {
                try out.appendSlice(self.gpa, "{\"text\":");
                try appendJsonString(self.gpa, &out, item.items);
            }
            try out.append(self.gpa, '}');
        }
        try out.append(self.gpa, ']');
        std.debug.assert(out.items.len > 2);
        return out.toOwnedSlice(self.gpa);
    }

    /// Takes the snapshot of slot `slot`'s latest wait, owned by the caller, or empty when the
    /// cell has none or an earlier call took it.
    pub fn takeSnapshot(self: *Loop, slot: u8) []u8 {
        std.debug.assert(slot < cells.max_cells);
        std.debug.assert(self.state.slots[slot].id != 0);
        const snapshot = self.data[slot].snapshot;
        self.data[slot].snapshot = &.{};
        return snapshot;
    }

    /// The replay of slot `slot`'s cell that its next nested intent carries (J10): the answers
    /// its reports carried since the last take, as a JSON array, and its start the first time.
    /// Each slice is owned by the caller, or empty.
    pub fn takeReplay(self: *Loop, slot: u8) Error!struct { answers: []u8, start: []u8 } {
        std.debug.assert(slot < cells.max_cells);
        std.debug.assert(self.state.slots[slot].id != 0);
        const cell = &self.data[slot];
        const answers: []u8 = if (cell.answers.items.len == 0) &.{} else answers: {
            const out = try self.gpa.alloc(u8, cell.answers.items.len + 2);
            out[0] = '[';
            @memcpy(out[1 .. out.len - 1], cell.answers.items);
            out[out.len - 1] = ']';
            break :answers out;
        };
        cell.answers.clearRetainingCapacity();
        const start = cell.start;
        cell.start = &.{};
        return .{ .answers = answers, .start = start };
    }

    /// Keeps a report's answers, and splices a fresh cell's seed and start time into its start
    /// before the engine journals it.
    fn keepAnswers(self: *Loop, cell: *Cell, report: Report) Error!void {
        const items = report.answers.bytes;
        // An array of objects: `[` and `]` around the items, which `[]` has none of. The parse
        // checked the report is JSON, so a value of another kind is the only other case.
        if (items.len > 2 and items[0] == '[') {
            if (cell.answers.items.len > 0) try cell.answers.append(self.gpa, ',');
            try cell.answers.appendSlice(self.gpa, items[1 .. items.len - 1]);
        }
        const deterministic = report.deterministic.bytes;
        if (deterministic.len == 0 or cell.start.len == 0) return;
        std.debug.assert(cell.start[cell.start.len - 1] == '}');
        const start = try std.mem.concat(self.gpa, u8, &.{
            cell.start[0 .. cell.start.len - 1],
            ",\"deterministic\":",
            deterministic,
            "}",
        });
        self.gpa.free(cell.start);
        cell.start = start;
    }

    /// Routes an answer to the cell it belongs to: a cell operation's report, an observer's
    /// timer, or a nested call. Returns false when no live cell sent operation `id`.
    pub fn answer(self: *Loop, id: u64, status: u32, bytes: []const u8) Error!bool {
        const routed = try self.route(id, status, bytes);
        if (routed) try self.pump();
        return routed;
    }

    fn route(self: *Loop, id: u64, status: u32, bytes: []const u8) Error!bool {
        for (&self.data, self.state.slots, 0..) |*cell, slot, s| {
            if (slot.id == 0) continue;
            if (cell.op == id and slot.busy) {
                try self.onReport(@intCast(s), status, bytes);
                return true;
            }
            if (cell.timer == id) {
                cell.timer = 0;
                try self.onFired(@intCast(s), clock(bytes));
                return true;
            }
            for (cell.nested.items, 0..) |nested, n| if (nested.op == id) {
                try self.onNestedAnswer(@intCast(s), @intCast(n), status, bytes);
                return true;
            };
        }
        return false;
    }

    /// A steer yields every observed cell at once, as Codex's `InstantInterrupt`, on by default,
    /// preempts an `exec` or `wait` observer when user input arrives
    /// (`core/src/session/input_queue.rs:322-342`, `code-mode-protocol/src/session.rs:190-205` at
    /// openai/codex `c376cf73`). The cells run on, and the next model call reads the steer.
    pub fn preempt(self: *Loop) Error!void {
        for (&self.data, 0..) |*cell, s| {
            const slot = self.state.slots[s];
            if (slot.id == 0 or slot.observer == cells.no_call or !slot.timer) continue;
            self.cancelOp(cell.timer);
            cell.timer = 0;
            try self.carryCell(
                @intCast(s),
                cells.step(&self.state, .{ .fired = .{ .slot = @intCast(s) } }),
            );
        }
        try self.pump();
    }

    /// The observer that call `index` holds takes the running status now, as if its timer fired,
    /// so another call can observe the cell. A waiting `exec` call leaves the line and never
    /// starts its cell. A call that observes no cell changes nothing.
    pub fn release(self: *Loop, index: u16) Error!void {
        for (self.waiting.items, 0..) |w, i| if (w.index == index) {
            const gone = self.waiting.orderedRemove(i);
            self.gpa.free(gone.call_id);
            self.gpa.free(gone.code);
            return self.pump();
        };
        for (&self.data, 0..) |*cell, s| {
            const slot = self.state.slots[s];
            if (slot.id == 0 or slot.observer != index or !slot.timer) continue;
            self.cancelOp(cell.timer);
            cell.timer = 0;
            try self.carryCell(
                @intCast(s),
                cells.step(&self.state, .{ .fired = .{ .slot = @intCast(s) } }),
            );
            return self.pump();
        }
    }

    /// C7: the turn's end drops every cell. The cancel of a cell's last operation tells the host
    /// to drop it, also while it waits on nested calls with no operation open.
    pub fn end(self: *Loop) void {
        // The turn's end cuts the calls that wait, as it cuts every open call.
        self.dropWaiting();
        const plan = cells.step(&self.state, .end);
        for (&self.data, 0..) |*cell, s| {
            if (plan.dropped & (@as(u16, 1) << @intCast(s)) == 0) continue;
            for (cell.nested.items) |*nested| self.cancelNested(cell, nested);
            if (cell.timer != 0) self.cancelOp(cell.timer);
            if (cell.op != 0) self.cancelOp(cell.op);
            self.freeCell(cell);
        }
    }

    /// C11: offers the oldest waiting `exec` call a slot until one waits on: it starts a cell
    /// in a slot an end freed, or is refused once no observed cell is left to free one.
    fn pump(self: *Loop) Error!void {
        while (self.waiting.items.len > 0) {
            const head = self.waiting.items[0];
            const plan = cells.step(&self.state, .{ .next = head.index });
            if (plan.result == .none and !plan.start) return;
            _ = self.waiting.orderedRemove(0);
            defer self.gpa.free(head.call_id);
            defer self.gpa.free(head.code);
            if (plan.start) try self.startCell(plan.slot, head) else {
                std.debug.assert(plan.result == .full);
                try self.refuseFull(head.index);
            }
        }
    }

    fn dropWaiting(self: *Loop) void {
        for (self.waiting.items) |w| {
            self.gpa.free(w.call_id);
            self.gpa.free(w.code);
        }
        self.waiting.clearAndFree(self.gpa);
    }

    /// Starts `exec` call `w` in slot `slot`, which `step` chose: the cell's first operation and
    /// the observer's yield timer. `w`'s bytes stay the caller's.
    fn startCell(self: *Loop, slot: u8, w: Waiting) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const cell = &self.data[slot];
        std.debug.assert(self.state.slots[slot].observer == w.index);
        cell.* = .{
            .observed_at = w.now,
            .now = w.now,
            .yield_ms = graced(
                w.yield_ms orelse if (self.claude) claude_exec_yield_ms else exec_yield_ms,
            ),
            .obs = .{ .item_type = if (self.claude) "text" else "input_text" },
        };
        cell.call_id = try self.gpa.dupe(u8, w.call_id);
        self.segment.clearRetainingCapacity();
        try self.segment.appendSlice(self.gpa, "{\"id\":");
        try appendJsonString(self.gpa, &self.segment, cell.call_id);
        if (self.snapshots) try self.segment.appendSlice(self.gpa, ",\"snapshot\":true");
        try self.segment.appendSlice(self.gpa, ",\"source\":");
        try appendJsonString(self.gpa, &self.segment, w.code);
        try self.segment.appendSlice(self.gpa, ",\"context\":");
        try self.appendContext(arena.allocator());
        try self.segment.append(self.gpa, '}');
        // J10: a journaled cell keeps its start, which a restart replays with its answers.
        if (self.snapshots) cell.start = try self.gpa.dupe(u8, self.segment.items);
        try self.sendCell(slot);
        cell.timer = self.sendTimer(cell.yield_ms);
        if (self.sink.started) |started| started(self.sink.ctx, slot, w.index);
    }

    /// C11: call `index` is refused, since the turn's cells are at their limit and no observed
    /// cell can free a slot before the next reply.
    fn refuseFull(self: *Loop, index: u16) Error!void {
        return self.refuse(
            index,
            std.fmt.comptimePrint(
                "this turn already runs {d} exec cells; end one with `wait` and `terminate: " ++
                    "true` first",
                .{core.cells.max_cells},
            ),
        );
    }

    /// Sends a `wait` of `ms` milliseconds and returns its operation.
    fn sendTimer(self: *Loop, ms: u64) u64 {
        var buffer: [20]u8 = undefined;
        const payload = std.fmt.bufPrint(&buffer, "{d}", .{ms}) catch unreachable;
        return self.sink.send(self.sink.ctx, .wait, 0, payload);
    }

    /// Sends the cell operation in `segment` for slot `slot`.
    fn sendCell(self: *Loop, slot: u8) Error!void {
        // Provider call ids can repeat while an earlier cell is still alive. Only the runtime
        // uses this local key. A replay may assign a different slot to the same durable cell.
        std.debug.assert(self.segment.items[self.segment.items.len - 1] == '}');
        self.segment.items.len -= 1;
        try self.segment.appendSlice(self.gpa, ",\"slot\":\"");
        if (self.serial != 0) try self.segment.print(self.gpa, "{d}/", .{self.serial});
        try self.segment.print(self.gpa, "{d}\"}}", .{slot});
        self.data[slot].op = self.sink.send(self.sink.ctx, .cell, 0, self.segment.items);
    }

    fn cancelOp(self: *Loop, op: u64) void {
        _ = self.sink.send(self.sink.ctx, .cancel, op, &.{});
    }

    /// Stops nested call `nested` of `cell` once.
    fn cancelNested(self: *Loop, cell: *const Cell, nested: *NestedCall) void {
        if (nested.op == 0) return;
        self.reportEnded(cell, nested.*, .cancelled, "");
        self.cancelOp(nested.op);
        nested.op = 0;
    }

    fn reportEnded(
        self: *Loop,
        cell: *const Cell,
        nested: NestedCall,
        status: @FieldType(Ended, "status"),
        result: []const u8,
    ) void {
        std.debug.assert(nested.op != 0);
        const ended = self.sink.ended orelse return;
        if (nested.timer) return;
        ended(self.sink.ctx, .{
            .op = nested.op,
            .call_id = cell.call_id,
            .n = nested.n,
            .name = nested.name,
            .status = status,
            .result = result,
        });
    }

    /// A new cell's context as a JSON string, into `segment`: the session's stored values and the
    /// room left for more (`Cell.start` in zembed's `src/cell/cell.zig`).
    fn appendContext(self: *Loop, a: std.mem.Allocator) Error!void {
        var context: std.ArrayList(u8) = .empty;
        try context.appendSlice(a, "{\"stored\":[");
        var first = true;
        for (self.stored.items) |entry| {
            if (!std.mem.eql(u8, entry.hand, self.hand)) continue;
            if (!first) try context.append(a, ',');
            first = false;
            try context.appendSlice(a, "{\"key\":");
            try appendJsonString(a, &context, entry.key);
            try context.appendSlice(a, ",\"value\":");
            try appendJsonString(a, &context, entry.value);
            try context.append(a, '}');
        }
        try context.print(a, "],\"room\":{d}", .{stored_units - self.stored_used});
        if (self.all_tools.len > 0) try context.print(a, ",\"all_tools\":{s}", .{self.all_tools});
        try context.append(a, '}');
        try appendJsonString(self.gpa, &self.segment, context.items);
    }

    /// Live cells and journal recovery merge in the same order. Parallel writes can together
    /// exceed the cap, in which case only the writes that fit take effect.
    pub fn merge(self: *Loop, hand: []const u8, key: []const u8, value: []const u8) Error!void {
        var old: u64 = 0;
        for (self.stored.items) |s| {
            if (!std.mem.eql(u8, hand, s.hand) or !std.mem.eql(u8, key, s.key)) continue;
            old = utf16Units(hand) + utf16Units(key) + utf16Units(s.value);
            break;
        }
        std.debug.assert(old <= self.stored_used);
        const new = utf16Units(hand) + utf16Units(key) + utf16Units(value);
        if (self.stored_used - old + new > stored_units) return;
        try putStored(self.gpa, &self.stored, hand, key, value);
        self.stored_used = self.stored_used - old + new;
        std.debug.assert(self.stored_used <= stored_units);
    }

    /// Call `index` fails before any cell runs for it.
    fn refuse(self: *Loop, index: u16, message: []const u8) Error!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try core.codemode.failure(self.gpa, &out, "0.0", message);
        self.sink.result(self.sink.ctx, index, false, out.items);
    }

    /// A failed result of call `index` as text: a JSON string, which a resumed turn reads back as
    /// any cell call's result.
    fn textResult(self: *Loop, index: u16, text: []const u8) Error!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        try appendJsonString(self.gpa, &out, text);
        self.sink.result(self.sink.ctx, index, false, out.items);
    }

    /// The cell's report after a cell operation: its text items join the observation, each
    /// nested call goes to the host or, for a name the catalog lacks, settles at once, and an
    /// ended cell's result goes to its observer or waits for a `wait`.
    fn onReport(self: *Loop, slot: u8, status: u32, bytes: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const cell = &self.data[slot];
        // A report JSON holds no raw newline, so one ends it, and the cell's snapshot follows.
        const json_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
        // Even an oversized wait supersedes the last checkpoint. Replay from the tape instead.
        self.gpa.free(cell.snapshot);
        cell.snapshot = &.{};
        if (status == 0 and json_end < bytes.len)
            cell.snapshot = try self.gpa.dupe(u8, bytes[json_end + 1 ..]);
        const parsed: ?Report = json.parse(Report, a, bytes[0..json_end]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const report = parsed orelse Report{};
        if (report.now) |now| cell.now = @max(cell.now, now.value);
        try self.keepAnswers(cell, report);
        const output = if (cell.thawing) &.{} else report.output;
        cell.thawing = false;
        for (output) |item| try (if (item.image_url) |url|
            cell.obs.image(self.gpa, url.value, if (item.detail) |d| d.value else "high")
        else
            cell.obs.text(self.gpa, if (item.text) |t| t.value else ""));
        for (report.stores) |entry| try putStored(
            self.gpa,
            &cell.stores,
            self.hand,
            entry.key.value,
            entry.value.value,
        );
        if (status != 0 or parsed == null) {
            if (parsed != null and cell.stores.items.len != 0) {
                for (cell.stores.items) |entry| try self.merge(entry.hand, entry.key, entry.value);
                if (self.sink.writes) |save| save(self.sink.ctx, cell.stores.items);
            }
            const failure: ?[]const u8 = if (parsed == null) "the cell's host sent a report " ++
                "that is not JSON" else if (status == 1) null else if (report.@"error") |e| e.value else "the cell failed";
            const plan = cells.step(&self.state, .{ .report = .{ .slot = slot, .ended = true } });
            if (plan.abandon) for (cell.nested.items) |*nested| self.cancelNested(cell, nested);
            if (plan.timer == .cancel) self.cancelOp(cell.timer);
            cell.timer = 0;
            if (plan.result == .ended) return self.endCell(
                slot,
                plan.call,
                if (failure) |f| .{ .failed = f } else .completed,
                cell.now -| cell.observed_at,
            );
            // C5: the end waits for a `wait`, which reads the failure then.
            if (failure) |f| cell.failure = try self.gpa.dupe(u8, f);
            return;
        }
        var unavailable: u16 = 0;
        for (report.calls) |nested| {
            const name = nested.tool.value;
            // Codex's `setTimeout` (`code-mode-runtime/src/runtime/timers.rs`): the cell's timer
            // is a host `wait`, whose answer settles the call and runs the callback.
            if (nested.timer) {
                const owned = try self.gpa.dupe(u8, name);
                cell.nested.append(
                    self.gpa,
                    .{
                        .n = nested.id.value,
                        .op = 0,
                        .name = owned,
                        .description = null,
                        .started_ms = cell.now,
                        .timer = true,
                    },
                ) catch |err| {
                    self.gpa.free(owned);
                    return err;
                };
                cell.nested.items[cell.nested.items.len - 1].op = self.sendTimer(
                    std.fmt.parseInt(u64, nested.input.value, 10) catch 0,
                );
                continue;
            }
            const tool = if (self.harness_tools and nestedTool(
                self.claude,
                self.agents,
                name,
            )) name else for (self.host_names, 0..) |host, h| {
                if (core.declaration.isGlobalName(host, name)) break host;
                // An action is `tools.namespace.action`, and an MCP tool stays flat.
                const mcp = h < self.host_servers.len and self.host_servers[h].len > 0;
                if (!mcp and core.declaration.isActionName(host, name)) break host;
            } else {
                const text = try a.print(
                    "TOOL_NOT_AVAILABLE: no tool named \"{s}\" is callable in this cell. The " ++
                        "exec description lists the callable tools.",
                    .{name},
                );
                try self.queueResolve(slot, nested.id.value, null, text, true);
                unavailable += 1;
                continue;
            };
            const Described = struct { description: ?json.String = null };
            const described = json.parse(Described, a, nested.input.value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => Described{},
            };
            const owned = try self.gpa.dupe(u8, tool);
            const description: ?[]u8 = if (described.description) |d| self.gpa.dupe(
                u8,
                d.value,
            ) catch |err| {
                self.gpa.free(owned);
                return err;
            } else null;
            cell.nested.append(
                self.gpa,
                .{
                    .n = nested.id.value,
                    .op = 0,
                    .name = owned,
                    .description = description,
                    .started_ms = cell.now,
                },
            ) catch |err| {
                self.gpa.free(owned);
                if (description) |d| self.gpa.free(d);
                return err;
            };
            self.segment.clearRetainingCapacity();
            try self.segment.appendSlice(self.gpa, "{\"id\":");
            try appendJsonString(self.gpa, &self.segment, cell.call_id);
            self.segment.items.len -= 1;
            try self.segment.print(self.gpa, "/code-{d}\",\"name\":", .{nested.id.value});
            try appendJsonString(self.gpa, &self.segment, tool);
            if (nested.operation_id) |id| {
                try self.segment.appendSlice(self.gpa, ",\"operation_id\":");
                try appendJsonString(self.gpa, &self.segment, id.value);
            }
            try self.segment.print(self.gpa, ",\"input\":{s}}}", .{nested.input.value});
            const op = self.sink.send(self.sink.ctx, .tool, slot, self.segment.items);
            // Without memory for the call the run failed there, and its end dropped the cell.
            if (self.state.slots[slot].id == 0) return;
            cell.nested.items[cell.nested.items.len - 1].op = op;
        }
        // `clearTimeout`: the timer's wait stops, and its call settles with nothing to run.
        for (report.cleared) |id| for (cell.nested.items, 0..) |nested, n| {
            if (!nested.timer or nested.n != id.value) continue;
            self.cancelOp(nested.op);
            self.gpa.free(cell.nested.orderedRemove(n).name);
            try self.queueResolve(slot, id.value, "null", "", false);
            unavailable += 1;
            break;
        };
        try self.carryCell(
            slot,
            cells.step(
                &self.state,
                .{
                    .report = .{
                        .slot = slot,
                        .ended = false,
                        .calls = @intCast(report.calls.len),
                        .output = report.output.len > 0,
                    },
                },
            ),
        );
        // `yield_control()`: the observer takes the running status now, as if its timer fired.
        const now_slot = self.state.slots[slot];
        if (report.yield and now_slot.id != 0 and now_slot.observer != cells.no_call and
            now_slot.timer)
        {
            self.cancelOp(cell.timer);
            cell.timer = 0;
            try self.carryCell(slot, cells.step(&self.state, .{ .fired = .{ .slot = slot } }));
        }
        // A name the catalog lacks, or a cleared timer, settles at once, after the report.
        for (0..unavailable) |_| {
            if (self.state.slots[slot].id == 0) return;
            try self.carryCell(slot, cells.step(&self.state, .{ .settled = slot }));
        }
    }

    /// A nested call's answer, the direct catalog's text: it joins the observation, and its
    /// value, the structured result `core.codemode.structured` reads from the text, settles the
    /// call.
    fn onNestedAnswer(
        self: *Loop,
        slot: u8,
        n: u32,
        status: u32,
        answer_bytes: []const u8,
    ) Error!void {
        const cell = &self.data[slot];
        std.debug.assert(slot < cells.max_cells);
        std.debug.assert(n < cell.nested.items.len);
        const nested = cell.nested.orderedRemove(n);
        defer {
            self.gpa.free(nested.name);
            if (nested.description) |d| self.gpa.free(d);
        }
        if (nested.timer) {
            cell.now = @max(cell.now, clock(answer_bytes));
            try self.queueResolve(slot, nested.n, "null", "", false);
            return self.carryCell(slot, cells.step(&self.state, .{ .settled = slot }));
        }
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const ok = status == 0;
        // A nested call's error has no `<tool_use_error>` wrapper, which the direct catalog's
        // file tools and TaskStop add.
        const bytes = if (self.claude and !ok) unwrapped: {
            const opening = "<tool_use_error>";
            const closing = "</tool_use_error>";
            if (answer_bytes.len < opening.len + closing.len or !std.mem.startsWith(
                u8,
                answer_bytes,
                opening,
            ) or !std.mem.endsWith(u8, answer_bytes, closing)) break :unwrapped answer_bytes;
            break :unwrapped answer_bytes[opening.len .. answer_bytes.len - closing.len];
        } else answer_bytes;
        // An MCP tool's answer is the host's envelope, and the cell gets its `CallToolResult`,
        // also when it reports an error, as Codex CLI resolves it (`tests/oracle/codex/mcp.json`).
        if (ok) if (self.frame) |frame| if (self.serverOf(nested.name)) |server| {
            const framed = frame(arena.allocator(), .cell, server, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidResult => null,
            };
            const text = if (framed) |f| f.json else mcp_result.invalid_text;
            const failed = if (framed) |f| f.is_error else true;
            self.reportEnded(cell, nested, if (failed) .failed else .completed, text);
            try cell.obs.returnedCall(self.gpa, nested.name, framed != null, null, "", text);
            try self.queueResolve(
                slot,
                nested.n,
                if (framed) |f| f.json else null,
                text,
                framed == null,
            );
            return self.carryCell(slot, cells.step(&self.state, .{ .settled = slot }));
        };
        self.reportEnded(cell, nested, if (ok) .completed else .failed, bytes);
        const value = try (if (self.claude) core.codemode.claudeValue(
            arena.allocator(),
            nested.name,
            ok,
            bytes,
        ) else core.codemode.structured(arena.allocator(), nested.name, ok, bytes));
        try cell.obs.returnedCall(self.gpa, nested.name, ok, value.exit_code, value.seconds, bytes);
        try self.queueResolve(slot, nested.n, value.json, bytes, !ok);
        try self.carryCell(slot, cells.step(&self.state, .{ .settled = slot }));
    }

    /// The MCP server of host tool `name`, or null for a tool no server serves.
    fn serverOf(self: *const Loop, name: []const u8) ?[]const u8 {
        for (self.host_names, 0..) |host, i| if (std.mem.eql(u8, host, name)) {
            if (i >= self.host_servers.len or self.host_servers[i].len == 0) return null;
            return self.host_servers[i];
        };
        return null;
    }

    /// Whether `cell` runs a nested call of a host tool that waits.
    fn awaits(self: *const Loop, cell: *const Cell) bool {
        for (cell.nested.items) |nested| {
            if (nested.timer) continue;
            for (self.host_names[0..self.host_waits.len], self.host_waits) |name, waits|
                if (waits and std.mem.eql(u8, name, nested.name)) return true;
        }
        return false;
    }

    /// The observer's timer fired at `now`: with nothing reported and quiet time left the
    /// observer holds for the rest of it, and otherwise it takes the running status.
    fn onFired(self: *Loop, slot: u8, now: u64) Error!void {
        const cell = &self.data[slot];
        cell.now = @max(cell.now, now);
        // The core's timer still runs, so a steer or the script's end finds the observer as before.
        // A yield time of 0 would fire at once again.
        if (self.awaits(cell)) {
            cell.timer = self.sendTimer(@max(cell.yield_ms, wait_yield_ms));
            return;
        }
        const quiet = cell.quiet_ms > cell.yield_ms and !cell.obs.reported();
        const plan = cells.step(&self.state, .{ .fired = .{ .slot = slot, .quiet = quiet } });
        if (plan.timer == .quiet) {
            cell.timer = self.sendTimer((cell.observed_at + cell.quiet_ms) -| cell.now);
            return;
        }
        try self.carryCell(slot, plan);
    }

    /// Carries out a plan for a cell that runs on: the next settled call goes to the cell, a
    /// held observer's timer stops, and a yield goes to the observer.
    fn carryCell(self: *Loop, slot: u8, plan: cells.Plan) Error!void {
        const cell = &self.data[slot];
        if (plan.resolve) {
            const payload = cell.resolves.orderedRemove(0);
            defer self.gpa.free(payload);
            self.segment.clearRetainingCapacity();
            try self.segment.appendSlice(self.gpa, payload);
            try self.sendCell(slot);
        }
        if (plan.timer == .cancel) {
            self.cancelOp(cell.timer);
            cell.timer = 0;
        }
        if (plan.result != .yielded) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var running: std.ArrayList(core.codemode.Running) = .empty;
        for (cell.nested.items) |nested| if (!nested.timer) try running.append(
            arena.allocator(),
            .{
                .name = nested.name,
                .description = nested.description,
                .started_ms = nested.started_ms,
            },
        );
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var buffer: [24]u8 = undefined;
        const wall = core.codemode.seconds(&buffer, cell.now -| cell.observed_at);
        try cell.obs.yield(
            self.gpa,
            &out,
            self.state.slots[slot].id,
            wall,
            running.items,
            cell.now,
        );
        self.sink.result(self.sink.ctx, plan.call, true, out.items);
    }

    /// Queues the settling of nested call `n`: the raw JSON `value`, or `text` as a string.
    fn queueResolve(
        self: *Loop,
        slot: u8,
        n: u32,
        value: ?[]const u8,
        text: []const u8,
        failed: bool,
    ) Error!void {
        const cell = &self.data[slot];
        var payload: std.ArrayList(u8) = .empty;
        errdefer payload.deinit(self.gpa);
        try payload.appendSlice(self.gpa, "{\"id\":");
        try appendJsonString(self.gpa, &payload, cell.call_id);
        if (self.snapshots) try payload.appendSlice(self.gpa, ",\"snapshot\":true");
        try payload.print(self.gpa, ",\"call\":{d},\"value\":", .{n});
        if (value) |v| try payload.appendSlice(
            self.gpa,
            v,
        ) else try appendJsonString(self.gpa, &payload, text);
        try payload.print(self.gpa, ",\"failed\":{}}}", .{failed});
        const owned = try payload.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(owned);
        try cell.resolves.append(self.gpa, owned);
    }

    /// The cell in slot `slot` is gone, and call `index` takes its end, `wall_ms` after the
    /// call started. Nested calls still running are cancelled and named as abandoned.
    fn endCell(
        self: *Loop,
        slot: u8,
        index: u16,
        end_how: core.codemode.End,
        wall_ms: u64,
    ) Error!void {
        const cell = &self.data[slot];
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var names: std.ArrayList([]const u8) = .empty;
        for (cell.nested.items) |*nested| {
            self.cancelNested(cell, nested);
            // A pending timer is dropped silently, as Codex drops its pending timeouts.
            if (!nested.timer) try names.append(arena.allocator(), nested.name);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var buffer: [24]u8 = undefined;
        // The failure may live in the cell, so the output is written before the cell is freed.
        try cell.obs.finish(
            self.gpa,
            &out,
            end_how,
            core.codemode.seconds(&buffer, wall_ms),
            names.items,
        );
        self.freeCell(cell);
        self.sink.result(self.sink.ctx, index, end_how != .failed, out.items);
    }

    fn freeCell(self: *Loop, cell: *Cell) void {
        cell.obs.deinit(self.gpa);
        for (cell.nested.items) |nested| {
            self.gpa.free(nested.name);
            if (nested.description) |d| self.gpa.free(d);
        }
        cell.nested.deinit(self.gpa);
        for (cell.resolves.items) |payload| self.gpa.free(payload);
        cell.resolves.deinit(self.gpa);
        if (cell.failure) |f| self.gpa.free(f);
        freeStored(self.gpa, &cell.stores);
        self.gpa.free(cell.call_id);
        self.gpa.free(cell.snapshot);
        self.gpa.free(cell.start);
        cell.answers.deinit(self.gpa);
        cell.* = .{};
    }
};
