//! Reads committed event pages for Session and Store, as bindings/ts/src/internal/History.ts.
//! A store alone lacks the tree's numeric node id, so its events use the local agent id zero.
const std = @import("std");
const event_mod = @import("event.zig");
const Event = event_mod.Event;

pub const History = struct {
    events: []const Event,
    has_more: bool,
    /// The number of committed rows consumed. Wire seqs start at zero.
    next: u32,
    /// A legacy child journal predates the log.
    partial: bool,
};

pub const Options = struct {
    session_id: []const u8,
    after: u32 = 0,
    limit: u32 = 100,
};

pub const Error = error{ InvalidCommand, InvalidEvent, OutOfMemory, StoreUnavailable };

/// Copies a committed page into `arena`. A null agent means the caller has no tree.
pub fn page(store: anytype, arena: std.mem.Allocator, options: Options, agent: ?u32) Error!History {
    if (options.limit == 0 or options.limit > 500) return error.InvalidCommand;
    const scope = try arena.print("log/{s}", .{options.session_id});
    const rows = store.read(store.ctx, scope, options.after, options.limit + 1, arena) catch |err|
        return storeError(err);
    const events = try arena.alloc(Event, @min(rows.len, options.limit));
    // Only a named child prompt has an admission. A root may use the same prefix verbatim.
    const child = if (agent) |id| id != 0 else admissions: {
        const name = try arena.print("child/{s}", .{options.session_id});
        const entries = store.read(store.ctx, name, 0, 1, arena) catch |err| return storeError(err);
        break :admissions entries.len != 0;
    };
    for (events, rows[0..events.len]) |*event, row| {
        event.* = try event_mod.parse(arena, row);
        if (child) mapChild(event, agent orelse 0);
    }
    const partial = if (agent == 0) false else marker: {
        const name = try arena.print("partial/{s}", .{options.session_id});
        const flags = store.read(store.ctx, name, 0, 1, arena) catch |err| return storeError(err);
        break :marker flags.len != 0;
    };
    std.debug.assert(events.len <= options.limit);
    std.debug.assert(events.len <= rows.len);
    return .{
        .events = events,
        .has_more = rows.len > events.len,
        .next = std.math.add(u32, options.after, @intCast(events.len)) catch
            return error.StoreUnavailable,
        .partial = partial,
    };
}

pub fn storeError(
    err: error{ OutOfMemory, Conflict, Unavailable },
) error{ OutOfMemory, StoreUnavailable } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.StoreUnavailable;
}

pub const child_prefix = "host-message-id-";

pub fn publicId(id: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, id, child_prefix)) id[child_prefix.len..] else id;
}

pub fn mapChild(event: *Event, id: u32) void {
    std.debug.assert(event.agent == 0);
    event.agent = id;
    event.request_id = publicId(event.request_id);
    switch (event.payload) {
        .input_accepted => |*p| if (p.steer) |steer_id| {
            p.steer = publicId(steer_id);
        },
        .input_blocked => |*p| p.steer = publicId(p.steer),
        .run_steered => |*p| p.message_id = publicId(p.message_id),
        else => {},
    }
}
