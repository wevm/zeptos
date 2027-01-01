//! Trajectories: a session's events folded into one Harbor ATIF-v1.8 trajectory, as
//! `zeptos exec --trajectory` writes one, through the same fold (`bindings/zig/host/trajectory.zig`, which
//! states the step rules and what the trajectory leaves out). An event whose
//! `agent` is above 0, which `Session.Options.child_events` adds, goes to that agent's
//! trajectory, which `write` embeds in `subagent_trajectories` as `agent-N`.
//!
//! Differences from the TypeScript package, which the languages force: TypeScript's
//! `Trajectory.from` takes every event at once, with the agents' events from the session's
//! `child` listeners, and returns the ATIF object. Zig takes each event as `next` returns it and
//! writes the JSON document.
const std = @import("std");
const core = @import("core");
const host = @import("host");
const Event = @import("event.zig").Event;

const Fold = host.trajectory.Trajectory;

pub const Trajectory = struct {
    gpa: std.mem.Allocator,
    root: Fold,
    /// Agent N's fold at index N - 1, null for an agent with no events yet.
    agents: std.ArrayList(?*Fold) = .empty,

    pub const Error = error{ OutOfMemory, WriteFailed };

    pub fn init(gpa: std.mem.Allocator) Trajectory {
        return .{ .gpa = gpa, .root = .init(gpa) };
    }

    pub fn deinit(self: *Trajectory) void {
        for (self.agents.items) |slot| if (slot) |t| {
            t.deinit();
            self.gpa.destroy(t);
        };
        self.agents.deinit(self.gpa);
        self.root.deinit();
    }

    /// Folds `event` into the trajectory of the agent that published it. Its slices are copied.
    pub fn add(self: *Trajectory, event: Event) Error!void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const wire = try fields(arena.allocator(), event) orelse return;
        const fold = if (event.agent == 0) &self.root else fold: {
            while (self.agents.items.len < event.agent) try self.agents.append(self.gpa, null);
            std.debug.assert(self.agents.items.len >= event.agent);
            const slot = &self.agents.items[event.agent - 1];
            if (slot.* == null) {
                const t = try self.gpa.create(Fold);
                t.* = .init(self.gpa);
                slot.* = t;
            }
            std.debug.assert(slot.* != null);
            break :fold slot.*.?;
        };
        fold.add(wire) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Every string `fields` writes is valid JSON, so the fold's parse of it succeeds.
            else => unreachable,
        };
    }

    /// Writes the trajectory as one JSON document and a newline. `session_id` and `version`, the
    /// host's own, name the session and the agent's version.
    pub fn write(
        self: *const Trajectory,
        out: *std.Io.Writer,
        session_id: []const u8,
        version: []const u8,
    ) Error!void {
        self.root.write(
            out,
            session_id,
            version,
            self.agents.items,
        ) catch |err| return switch (err) {
            error.WriteFailed => error.WriteFailed,
            else => unreachable,
        };
    }
};

/// The fields of `event` the fold reads, as `zeptos` parses them from the wire, or null for an event
/// the fold skips. JSON values are written back to text, since the fold reads them raw.
fn fields(arena: std.mem.Allocator, event: Event) error{OutOfMemory}!?host.trajectory.Event {
    const S = core.json.String;
    const U = core.json.Uint;
    var e: host.trajectory.Event = .{ .type = undefined, .payload = .{} };
    const p = &e.payload;
    switch (event.payload) {
        .input_accepted => |i| {
            e.type = .{ .value = "input.accepted" };
            p.kind = S{ .value = if (i.steer != null) "steer" else "prompt" };
            p.input = S{ .value = i.input };
        },
        .run_started => |r| {
            e.type = .{ .value = "run.started" };
            p.model = S{ .value = r.model };
        },
        .assistant_message => |m| {
            e.type = .{ .value = "assistant.message" };
            p.text = S{ .value = m.text };
            p.model_call_index = U(u32){ .value = m.model_call_index };
        },
        .tool_call => |c| {
            // ATIF lists the calls the model made, and a cell's own calls are its `exec`'s.
            if (c.parent_call_id != null) return null;
            e.type = .{ .value = "tool.call" };
            p.call_id = S{ .value = c.call_id };
            p.tool = S{ .value = c.tool };
            p.model_call_index = U(u32){ .value = c.model_call_index };
            p.arguments = .{ .bytes = try std.json.Stringify.valueAlloc(arena, c.arguments, .{}) };
        },
        .tool_result => |r| {
            if (r.parent_call_id != null) return null;
            e.type = .{ .value = "tool.result" };
            p.call_id = S{ .value = r.call_id };
            p.tool = S{ .value = r.tool };
            p.status = .{
                .bytes = try std.json.Stringify.valueAlloc(arena, @tagName(r.status), .{}),
            };
            p.result = .{ .bytes = try std.json.Stringify.valueAlloc(arena, r.result, .{}) };
        },
        .model_compaction_completed => e.type = .{ .value = "model.compaction.completed" },
        .run_completed => |r| {
            e.type = .{ .value = "run.completed" };
            p.usage = .{
                .input_tokens = .{ .value = r.usage.input_tokens },
                .output_tokens = .{ .value = r.usage.output_tokens },
            };
        },
        else => return null,
    }
    // Every event the fold reads has its type set above.
    std.debug.assert(e.type.value.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, e.type.value, ' ') == null);
    return e;
}
