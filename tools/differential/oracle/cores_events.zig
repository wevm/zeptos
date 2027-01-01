//! The envelope of each event in `src/core/events.zig`.
const std = @import("std");
const core = @import("core");
const attachments = core.attachments;
const events = core.events;
const cores = @import("probe_cores.zig");

export fn probe_events(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const request = s.text();
    const seq = s.int(u64);
    const kind = s.below(17);
    const a = s.text();
    const b = s.text();
    const c = s.maybe();
    const index = s.int(u32);
    const n = s.int(u64);
    const m = s.int(u64);
    const cost = if (s.flag()) s.int(u64) else null;
    const flag = s.flag();
    const attempt = s.below(100) + 1;
    const status: events.Status = @fromBackingInt(@as(u2, @intCast(s.below(3))));
    const list = try @import("cores_attachments.zig").read(arena, s, w);
    const files = try arena.alloc(u8, attachments.encodedLen(list));
    attachments.encode(list, files);
    const payload: events.Payload = switch (kind) {
        0 => .{ .input_accepted = .{ .session_id = a, .text = b, .steer = c, .files = files, .meta = if (flag) "{\"a\":1}" else "" } },
        1 => .{ .input_blocked = .{ .steer = if (a.len == 0) "s" else a, .reason = b } },
        2 => .{ .run_started = .{ .model = a } },
        3 => .{ .assistant_delta = .{ .model_call_index = index, .text = a } },
        4 => .{ .assistant_message = .{ .model_call_index = index, .text = a } },
        5 => .{ .run_completed = .{ .status = status, .model = a, .input_tokens = n, .output_tokens = m, .cost = cost, .output = if (flag) "[1]" else "" } },
        6 => .{ .run_failed = .{ .status = status, .model = a, .message = b, .code = c } },
        7 => .{ .model_attempt_retrying = .{
            .model_call_index = index,
            .error_class = a,
            .attempt = attempt,
            .next_attempt = attempt + @intFromBool(flag),
            .max_attempts = attempt + 1,
            .delay_ns = n,
            .server_requested_delay = m % 2 == 0,
            .throttled = n % 2 == 0,
            .message = b,
        } },
        8 => .queued,
        9 => .running,
        10 => .{ .result = .{ .steered = flag } },
        11 => .{ .run_steered = .{ .steer_index = index | 1, .instruction_bytes = n, .message_id = a } },
        12 => .{ .model_compaction_started = .{ .after_model_call_index = index, .active_context_tokens = n, .auto_compact_token_limit = m } },
        13 => .{ .model_compaction_completed = .{ .after_model_call_index = index, .usage = .{
            .input_tokens = n,
            .cache_creation_input_tokens = m,
            .cache_read_input_tokens = index,
            .output_tokens = attempt,
        } } },
        14 => .{ .model_compaction_failed = .{ .after_model_call_index = index, .message = a } },
        15 => .{ .tool_input_delta = .{ .model_call_index = index, .call_id = a, .tool = b, .text = c orelse "" } },
        else => .{ .run_yielded = .{ .model_call_index = index } },
    };
    const buffer = try arena.alloc(u8, 8192 + 8 * s.bytes.len);
    var out: core.json.Out = .init(buffer);
    try events.write(&out, request, seq, payload);
    try w.writeAll(out.written());
}
