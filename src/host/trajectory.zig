//! `zeptos exec --trajectory <path>` and the Zig SDK's `Trajectory`: a session's events folded into one
//! Harbor ATIF-v1.8
//! trajectory (harbor-framework/harbor `rfcs/0001-trajectory-format.md`, models in
//! `src/harbor/models/trajectories`, Harbor 0.27.0).
//!
//! The step rules: a prompt is a user step and a steer one with `extra.steering`. Each assistant
//! message opens an agent step. A tool call joins the agent step of its model call, by
//! `model_call_index`, and otherwise opens one with an empty message. This keeps one agent step
//! per model reply, as ATIF's step object describes. A result goes to the step that holds its
//! call, and a compaction is a system step. A call's arguments that are not an object are
//! wrapped as `{"value": ...}`.
//!
//! Steps have no timestamps and no per-step metrics, since events carry neither. `final_metrics`
//! sums the token usage of every `run.completed`. A compaction step says only that the context
//! was compacted, since `model.compaction.completed` carries no summary.
//!
//! Each agent of the tree is embedded in the root's `subagent_trajectories` with
//! `trajectory_id` `agent-N`, nested agents too, since a reference resolves against the root's
//! array. The result of the `spawn_agent` call that started an agent refers to it through
//! `subagent_trajectory_ref`, read from the result's `agent_id`.
const std = @import("std");
const core = @import("core");

const String = core.json.String;
const Uint = core.json.Uint;
const Raw = core.json.Raw;

/// The fields of an event line that `zeptos exec` reads, both to print it and to fold it into a
/// trajectory. One parse serves both, since each parsed type adds its own code to the binary.
pub const Event = struct {
    type: String,
    payload: struct {
        kind: ?String = null,
        input: ?String = null,
        text: ?String = null,
        model: ?String = null,
        call_id: ?String = null,
        model_call_index: ?Uint(u32) = null,
        tool: ?String = null,
        arguments: Raw = .{},
        status: Raw = .{},
        result: Raw = .{},
        usage: ?struct { input_tokens: Uint(u64), output_tokens: Uint(u64) } = null,
        @"error": ?struct { message: String } = null,
    },
};

const Call = struct { id: []const u8, name: []const u8, arguments: []const u8 };
/// `agent` names the agent a `spawn_agent` call started, whose trajectory the result refers to.
const Result = struct {
    call_id: []const u8,
    content: []const u8,
    status: ?[]const u8,
    agent: ?u32 = null,
};
const Step = struct {
    source: enum { user, agent, system },
    message: []const u8,
    steering: bool = false,
    /// The model call an agent step came from, which its later tool calls share.
    model_call: ?u32 = null,
    calls: std.ArrayList(Call) = .empty,
    results: std.ArrayList(Result) = .empty,
};

/// Every string a step holds lives in `arena`, so the event buffers it was read from may be
/// reused. The trajectory grows with the session's steps and their text, which the session's
/// own transcript bounds.
pub const Trajectory = struct {
    arena: std.heap.ArenaAllocator,
    steps: std.ArrayList(Step) = .empty,
    /// The agent step of the current turn's latest model call, which that call's tool calls join.
    /// A step count, which the session's transcript bounds far below 2^32.
    open: ?u32 = null,
    model: ?[]const u8 = null,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Trajectory {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Trajectory) void {
        self.arena.deinit();
    }

    /// Folds one event, as `Event` reads it, into the steps. Events of other types are skipped.
    pub fn add(self: *Trajectory, e: Event) !void {
        const a = self.arena.allocator();
        // A tool result may be larger than the host's parse buffer, so its text decodes here.
        var scratch: std.heap.ArenaAllocator = .init(self.arena.child_allocator);
        defer scratch.deinit();
        const p = e.payload;
        const kind = e.type.value;
        const call: ?u32 = if (p.model_call_index) |i| i.value else null;
        if (self.open) |i| std.debug.assert(i < self.steps.items.len);
        if (self.open) |i| std.debug.assert(self.steps.items[i].source == .agent);
        if (std.mem.eql(u8, kind, "input.accepted")) {
            self.open = null;
            const steer = if (p.kind) |k| std.mem.eql(u8, k.value, "steer") else false;
            try self.steps.append(
                a,
                .{
                    .source = .user,
                    .message = try a.dupe(u8, if (p.input) |i| i.value else ""),
                    .steering = steer,
                },
            );
        } else if (std.mem.eql(u8, kind, "run.started")) {
            if (self.model == null) if (p.model) |m| {
                self.model = try a.dupe(u8, m.value);
            };
        } else if (std.mem.eql(u8, kind, "assistant.message")) {
            try self.steps.append(
                a,
                .{
                    .source = .agent,
                    .message = try a.dupe(u8, if (p.text) |t| t.value else ""),
                    .model_call = call,
                },
            );
            self.open = @intCast(self.steps.items.len - 1);
        } else if (std.mem.eql(u8, kind, "tool.call")) {
            const at = if (self.open) |i| (if (call != null and
                self.steps.items[i].model_call == call) i else null) else null;
            const index = at orelse blk: {
                try self.steps.append(a, .{ .source = .agent, .message = "", .model_call = call });
                break :blk @as(u32, @intCast(self.steps.items.len - 1));
            };
            std.debug.assert(index < self.steps.items.len);
            self.open = index;
            const raw = std.mem.trim(u8, p.arguments.bytes, " \t\r\n");
            const arguments = if (raw.len > 0 and raw[0] == '{') try a.dupe(
                u8,
                raw,
            ) else try std.mem.concat(
                a,
                u8,
                &.{ "{\"value\":", if (raw.len == 0) "null" else raw, "}" },
            );
            try self.steps.items[index].calls.append(a, .{
                .id = try a.dupe(u8, if (p.call_id) |c| c.value else ""),
                .name = try a.dupe(u8, if (p.tool) |t| t.value else "unknown"),
                .arguments = arguments,
            });
        } else if (std.mem.eql(u8, kind, "tool.result")) {
            const id = if (p.call_id) |c| c.value else return;
            // A result whose call no step holds is skipped.
            const index = find: for (self.steps.items, 0..) |step, i| {
                for (step.calls.items) |c| if (std.mem.eql(u8, c.id, id)) break :find i;
            } else return;
            const content = try text(scratch.allocator(), p.result.bytes);
            // `spawn_agent` answers with the new agent's id (`agent_id`).
            const spawned = p.tool != null and std.mem.eql(u8, p.tool.?.value, "spawn_agent");
            const agent = if (spawned) agentId(content) else null;
            try self.steps.items[index].results.append(a, .{
                .call_id = try a.dupe(u8, id),
                .content = try a.dupe(u8, content),
                .status = if (p.status.bytes.len == 0) null else try a.dupe(
                    u8,
                    try text(scratch.allocator(), p.status.bytes),
                ),
                .agent = agent,
            });
        } else if (std.mem.eql(u8, kind, "model.compaction.completed")) {
            self.open = null;
            try self.steps.append(a, .{ .source = .system, .message = "Context compacted." });
        } else if (std.mem.eql(u8, kind, "run.completed")) {
            if (p.usage) |u| {
                self.prompt_tokens += u.input_tokens.value;
                self.completion_tokens += u.output_tokens.value;
            }
        }
    }

    /// Writes the trajectory as one JSON document and a newline, with each agent of the tree
    /// embedded in `subagent_trajectories` as `agent-N`. The root's totals include its agents'
    /// totals. Strings go through one escaping function rather than
    /// `std.json.Stringify`'s writer per value type, which added about 1 KB to `zeptos`.
    /// `agents` holds agent N's trajectory at index N - 1, null for an agent with no events.
    pub fn write(
        self: *const Trajectory,
        out: *std.Io.Writer,
        session_id: []const u8,
        version: []const u8,
        agents: []const ?*Trajectory,
    ) !void {
        try self.object(out, session_id, version, null, agents);
        try out.writeByte('\n');
    }

    fn object(
        self: *const Trajectory,
        out: *std.Io.Writer,
        session_id: []const u8,
        version: []const u8,
        agent: ?u32,
        agents: []const ?*Trajectory,
    ) !void {
        // An agent's trajectory embeds no others: the root's holds every agent of the tree.
        if (agent != null) std.debug.assert(agents.len == 0);
        if (agent) |id| std.debug.assert(id > 0);
        try out.writeAll("{\"schema_version\":\"ATIF-v1.8\",\"session_id\":");
        try string(out, session_id);
        if (agent) |id| try out.print(",\"trajectory_id\":\"agent-{d}\"", .{id});
        try out.writeAll(",\"agent\":{\"name\":\"zeptos\",\"version\":");
        try string(out, version);
        if (self.model) |m| {
            try out.writeAll(",\"model_name\":");
            try string(out, m);
        }
        try out.writeAll("},\"steps\":[");
        for (self.steps.items, 1..) |step, id| {
            if (id > 1) try out.writeByte(',');
            try out.print("{{\"step_id\":{d},\"source\":\"{s}\"", .{ id, @tagName(step.source) });
            if (step.source == .agent) if (self.model) |m| {
                try out.writeAll(",\"model_name\":");
                try string(out, m);
            };
            try out.writeAll(",\"message\":");
            try string(out, step.message);
            if (step.calls.items.len > 0) {
                try out.writeAll(",\"tool_calls\":[");
                for (step.calls.items, 0..) |call, i| {
                    if (i > 0) try out.writeByte(',');
                    try out.writeAll("{\"tool_call_id\":");
                    try string(out, call.id);
                    try out.writeAll(",\"function_name\":");
                    try string(out, call.name);
                    try out.writeAll(",\"arguments\":");
                    try out.writeAll(call.arguments);
                    try out.writeByte('}');
                }
                try out.writeByte(']');
            }
            if (step.results.items.len > 0) {
                try out.writeAll(",\"observation\":{\"results\":[");
                for (step.results.items, 0..) |result, i| {
                    if (i > 0) try out.writeByte(',');
                    try out.writeAll("{\"source_call_id\":");
                    try string(out, result.call_id);
                    try out.writeAll(",\"content\":");
                    try string(out, result.content);
                    if (result.agent) |spawned| {
                        try out.print(
                            ",\"subagent_trajectory_ref\":[{{\"trajectory_id\":\"agent-{d}\",\"s" ++
                                "ession_id\":",
                            .{spawned},
                        );
                        try string(out, session_id);
                        try out.writeAll("}]");
                    }
                    if (result.status) |status| {
                        try out.writeAll(",\"extra\":{\"status\":");
                        try string(out, status);
                        try out.writeByte('}');
                    }
                    try out.writeByte('}');
                }
                try out.writeAll("]}");
            }
            if (step.steering) try out.writeAll(",\"extra\":{\"steering\":true}");
            try out.writeByte('}');
        }
        var prompt = self.prompt_tokens;
        var completion = self.completion_tokens;
        var embedded: u32 = 0;
        for (agents) |slot| if (slot) |t| {
            prompt += t.prompt_tokens;
            completion += t.completion_tokens;
            embedded += 1;
        };
        try out.print(
            "],\"final_metrics\":{{\"total_prompt_tokens\":{d},\"total_completion_tokens\":{d}," ++
                "\"total_steps\":{d}}}",
            .{ prompt, completion, self.steps.items.len },
        );
        std.debug.assert(embedded <= agents.len);
        if (embedded > 0) {
            try out.writeAll(",\"subagent_trajectories\":[");
            var first = true;
            for (agents, 1..) |slot, id| if (slot) |t| {
                if (!first) try out.writeByte(',');
                first = false;
                // The tree numbers its agents with `u32` ids.
                try t.object(out, session_id, version, @intCast(id), &.{});
            };
            try out.writeByte(']');
        }
        try out.writeByte('}');
    }
};

/// A quoted JSON string.
fn string(out: *std.Io.Writer, bytes: []const u8) !void {
    try std.json.Stringify.encodeJsonString(bytes, .{}, out);
}

/// The `agent_id` of a `spawn_agent` result, which the engine writes as plain digits.
fn agentId(content: []const u8) ?u32 {
    const key = "\"agent_id\":";
    const at = std.mem.indexOf(u8, content, key) orelse return null;
    const digits = content[at + key.len ..];
    const end = std.mem.indexOfNone(u8, digits, "0123456789") orelse digits.len;
    return std.fmt.parseUnsigned(u32, digits[0..end], 10) catch null;
}

/// A JSON string value's text, or the value's own bytes when it is not a string.
fn text(scratch: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0 or raw[0] != '"') return raw;
    return (try core.json.parse(String, scratch, raw)).value;
}
