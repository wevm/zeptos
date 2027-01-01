//! The native host's Code Mode cells: it answers the engine's `cell` operations through a cell
//! runtime, the Zembed sandbox in `bindings/zig/sdk/sandbox.zig`, which runs the cells in process. The
//! runtime opens its state at the first operation, so a session that never runs a cell builds no
//! sandbox. A cell's nested calls run between its operations. Each report gets `"now"`, the
//! host's monotonic clock in milliseconds, the clock its `wait` answers carry (`specs/007-cells`).
//! A waiting cell's snapshot, which a request with `"snapshot":true` asks for, follows its report
//! after a newline, as base64 text. The runtime is a vtable so that `bindings/zig/host` names no Zembed
//! type, since the hand-built simulation checks compile the host without Zembed.
const std = @import("std");
const engine = @import("engine");

pub const Cells = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    runtime: Runtime,
    /// The sandbox's image and each cell's limits, which a runtime that builds its own sandbox
    /// applies.
    limits: Limits = .{},
    /// The runtime's state for these cells, opened at their first operation.
    state: ?*anyopaque = null,

    /// The limits of each cell of a sandbox the runtime builds: interrupt checks in all its runs
    /// (0 for the sandbox ceiling) and the most bytes its heap may hold. `image` is the runtime
    /// image every cell starts from, or null for the sandbox's own, borrowed from the host for
    /// the life of these cells. `files` are the files `/workspace` starts with, borrowed the
    /// same way.
    pub const Limits = struct {
        max_checks: u64 = 1_000_000,
        memory_bytes: u64 = 64 << 20,
        image: ?[]const u8 = null,
        files: []const File = &.{},
        /// The cells run in the sandbox of the session's hand (`cell_steps.zig`). `run` then fails
        /// each operation, so none falls back to this process.
        on_hand: bool = false,
    };

    /// A file the sandbox starts with: its absolute path under `/workspace`, such as
    /// `/workspace/parts/bass.txt`, and its bytes.
    pub const File = struct { path: []const u8, data: []const u8 };

    /// A runtime that answers the cell operations. Each `Cells` opens its own state, so a tree's
    /// children share a runtime and not their cells.
    pub const Runtime = struct {
        ctx: ?*anyopaque,
        /// The state of one engine's cells, which the other functions take.
        open: *const fn (
            ctx: ?*anyopaque,
            gpa: std.mem.Allocator,
            io: std.Io,
            limits: Limits,
        ) error{ OutOfMemory, Unavailable }!*anyopaque,
        /// Answers operation `op`: the report without `"now"`, in `arena`, and the snapshot it
        /// asked for, as base64.
        run: *const fn (
            state: *anyopaque,
            arena: std.mem.Allocator,
            op: u64,
            payload: []const u8,
        ) error{OutOfMemory}!Reply,
        /// Drops the cell of operation `op`.
        cancel: *const fn (state: *anyopaque, op: u64) void,
        /// Drops every cell and frees the state.
        close: *const fn (state: *anyopaque) void,
    };

    /// A runtime's answer to one operation.
    pub const Reply = struct { status: u32, report: []const u8, snapshot: ?[]const u8 = null };

    pub fn deinit(self: *Cells) void {
        if (self.state) |state| self.runtime.close(state);
        self.* = undefined;
    }

    /// Answers cell operation `op` with payload `payload`.
    pub fn perform(
        self: *Cells,
        e: *engine.Engine,
        op: u64,
        payload: []const u8,
    ) engine.Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const answer = try self.run(arena.allocator(), op, payload);
        try e.complete(op, answer.status, answer.report);
    }

    /// Runs cell operation `op` with payload `payload`: its status and its report, a JSON object
    /// with `"now"` first in it, in `arena`. A runtime that fails gives status 2 and the reason.
    pub fn run(
        self: *Cells,
        arena: std.mem.Allocator,
        op: u64,
        payload: []const u8,
    ) error{OutOfMemory}!struct { status: u32, report: []const u8 } {
        if (self.limits.on_hand) return .{
            .status = 2,
            .report = try stamp(self.io, arena, "{\"error\":\"This session has no hand to run cells.\"}"),
        };
        const state = self.state orelse opened: {
            const state = self.runtime.open(self.runtime.ctx, self.gpa, self.io, self.limits) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unavailable => return .{
                        .status = 2,
                        .report = try stamp(self.io, arena, "{\"error\":\"the cell could not open\"}"),
                    },
                };
            self.state = state;
            break :opened state;
        };
        const answer = try self.runtime.run(state, arena, op, payload);
        std.debug.assert(answer.status <= 2);
        const stamped = try stamp(self.io, arena, answer.report);
        const snapshot = answer.snapshot orelse
            return .{ .status = answer.status, .report = stamped };
        const report = try arena.print("{s}\n{s}", .{ stamped, snapshot });
        return .{ .status = answer.status, .report = report };
    }

    /// `report`, a JSON object, with `"now"` first in it.
    pub fn stamp(
        io: std.Io,
        arena: std.mem.Allocator,
        report: []const u8,
    ) error{OutOfMemory}![]const u8 {
        std.debug.assert(report.len >= 2);
        std.debug.assert(report[0] == '{');
        const now: u64 = @intCast(std.Io.Timestamp.now(io, .awake).toMilliseconds());
        return arena.print(
            "{{\"now\":{d}{s}{s}",
            .{ now, if (report.len > 2) "," else "", report[1..] },
        );
    }

    /// Drops the cell of operation `op`, which the engine stopped waiting for.
    pub fn cancel(self: *Cells, op: u64) void {
        if (self.state) |state| self.runtime.cancel(state, op);
    }
};
