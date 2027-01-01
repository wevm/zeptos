//! The types of the C boundary in `bindings/zig/engine.zig` against `src/abi.golden`, which the other bindings
//! follow too. `src/capi/engine.c` asserts the same layout for the library.
const std = @import("std");
const engine = @import("engine");

/// The ABI as text: every exported type's size, alignment, and field offsets, and every status
/// and operation code. `abi.golden` holds the committed copy.
fn describe(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    std.debug.assert(out.items.len == 0);
    inline for (.{ engine.OpHeader, engine.Limits }) |T| {
        const info = @typeInfo(T).@"struct";
        try out.print(
            allocator,
            "{s} size={d} align={d}\n",
            .{ shortName(T), @sizeOf(T), @alignOf(T) },
        );
        inline for (info.field_names, info.field_types) |name, F| try out.print(
            allocator,
            "  {s} offset={d} size={d}\n",
            .{ name, @offsetOf(T, name), @sizeOf(F) },
        );
    }
    inline for (.{ engine.Status, engine.OpKind }) |E| {
        const info = @typeInfo(E).@"enum";
        inline for (info.field_names, info.field_values) |name, value| try out.print(
            allocator,
            "{s}.{s}={d}\n",
            .{ shortName(E), name, value },
        );
    }
    const defaults: engine.Limits = .{};
    inline for (@typeInfo(engine.Limits).@"struct".field_names) |name| try out.print(
        allocator,
        "default {s}={d}\n",
        .{ name, @field(defaults, name) },
    );
    std.debug.assert(out.items.len > 0);
    std.debug.assert(out.items[out.items.len - 1] == '\n');
}

fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const short = full[(std.mem.lastIndexOfScalar(u8, full, '.') orelse return full) + 1 ..];
    std.debug.assert(short.len > 0);
    std.debug.assert(std.mem.indexOfScalar(u8, short, '.') == null);
    return short;
}

const testing = std.testing;

test "the ABI matches the committed golden" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try describe(&out, testing.allocator);
    try testing.expectEqualStrings(@embedFile("abi.golden"), out.items);
}
