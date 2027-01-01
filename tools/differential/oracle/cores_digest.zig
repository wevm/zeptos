//! The digests of `src/core/digest.zig`.
const std = @import("std");
const digest = @import("core").digest;
const cores = @import("probe_cores.zig");

export fn probe_digest(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const seed = s.int(u64);
    const a = s.text();
    const b = s.text();
    try w.writeAll(&digest.sha256(&.{ a, b }));
    try w.print("{d} {d}", .{ digest.xxh64(a, seed), digest.xxh64(b, 0) });
}
