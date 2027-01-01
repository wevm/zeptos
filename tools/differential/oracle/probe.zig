//! What the oracle probes share. A probe is a Wasm module of Zig code without an ABI of its own, for
//! the differential calls (tools/differential/main.ts). Each name of `Kind` becomes one export
//! `probe_NAME(json) -> result`, whose argument is an object with the fields of `Input`.
const std = @import("std");

pub const gpa = @import("wasm_heap").allocator(512 << 10);

const Result = struct { text: []u8 };

/// Exports `handle(arena, kind, input)` once for each name of `Kind`. An answer of null is a null result.
pub fn exportAll(
    comptime Kind: type,
    comptime Input: type,
    comptime handle: fn (std.mem.Allocator, Kind, Input) anyerror!?[]const u8,
) void {
    for (std.enums.values(Kind)) |kind| {
        const one = struct {
            fn call(at: [*]const u8, len: u32) callconv(.c) ?*Result {
                var arena_state: std.heap.ArenaAllocator = .init(gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const input = std.json.parseFromSliceLeaky(Input, arena, at[0..len], .{
                    .ignore_unknown_fields = true,
                }) catch @panic("the input does not read");
                const text = (handle(arena, kind, input) catch @panic("the call failed")) orelse return null;
                const r = gpa.create(Result) catch return null;
                r.* = .{ .text = gpa.dupe(u8, text) catch return null };
                return r;
            }
        };
        @export(&one.call, .{ .name = "probe_" ++ @tagName(kind) });
    }
    @export(&allocate, .{ .name = "probe_allocate" });
    @export(&free, .{ .name = "probe_free" });
    @export(&resultPtr, .{ .name = "probe_result_ptr" });
    @export(&resultLen, .{ .name = "probe_result_len" });
    @export(&resultFree, .{ .name = "probe_result_free" });
}

fn allocate(len: u32) callconv(.c) ?[*]u8 {
    return (gpa.alloc(u8, len) catch return null).ptr;
}

fn free(at: [*]u8, len: u32) callconv(.c) void {
    gpa.free(at[0..len]);
}

fn resultPtr(r: *const Result) callconv(.c) [*]const u8 {
    return r.text.ptr;
}

fn resultLen(r: *const Result) callconv(.c) u32 {
    return @intCast(r.text.len);
}

fn resultFree(r: *Result) callconv(.c) void {
    gpa.free(r.text);
    gpa.destroy(r);
}
