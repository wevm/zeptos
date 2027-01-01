//! The prices of `bindings/zig/core/price.zig`.
const std = @import("std");
const core = @import("core");
const price = core.price;
const cores = @import("probe_cores.zig");

export fn probe_price(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn body(_: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const text = s.text();
    var buffer: [64]u8 = undefined;
    var out: core.json.Out = .init(&buffer);
    try price.write(&out, s.int(u64));
    try w.writeAll(out.written());
    const p = price.Price.parse(text) orelse return w.writeAll(" none");
    while (s.more()) {
        const usage: core.protocol.anthropic_messages.Usage =
            .{ .input_tokens = s.int(u64), .output_tokens = s.int(u64), .cache_read_tokens = s.int(u64), .cache_write_tokens = s.int(u64) };
        try w.print(" {d}", .{p.of(usage)});
    }
}
