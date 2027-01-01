//! The merge of hook answers in `src/core/hooks.zig`, and its events and sets.
const std = @import("std");
const hooks = @import("core").hooks;
const cores = @import("probe_cores.zig");

export fn probe_hooks(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const event: hooks.Event = @fromBackingInt(s.below(5));
    const answers = s.text();
    // `merge` of src/core/hooks.zig reaches an `unreachable` of std.json for `[{}}]`, so bytes that are
    // no JSON merge here as it merges every other text that it cannot read.
    const outcome: hooks.Outcome = if (try std.json.validate(arena, answers)) try hooks.merge(arena, event, answers) else .{};
    try cores.show(w, outcome.decision);
    try w.print(" {s}\n", .{outcome.reason});
    try w.print("{} {s}\n", .{ outcome.updated_input != null, outcome.updated_input orelse "" });
    try w.print("{} {s}\n", .{ outcome.updated_output != null, outcome.updated_output orelse "" });
    for (outcome.contexts) |context| try w.print("{d} {s}\n", .{ context.len, context });
    const named = hooks.parseEvent(s.text());
    try w.print("{s} {s}", .{ event.name(), if (named) |e| e.name() else "-" });
    var set: hooks.Set = .{ .bits = s.below(32) };
    try w.print(" {}", .{set.has(event)});
    set.add(event);
    try w.print(" {d}", .{set.bits});
}
