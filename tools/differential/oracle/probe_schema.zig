//! The Zig schema checker behind a Wasm module, for the differential calls of
//! `tools/differential/probe_schema.ts`. Build it from the repository root with
//! `tools/differential/oracle/build.sh probe_schema OUT.wasm`. `tools/differential/probes/probe_schema.c` lists the exports.
const std = @import("std");
const schema = @import("schema");

const gpa = @import("wasm_heap").allocator(512 << 10);

const Result = struct { text: []const u8 };

export fn zs_allocate(len: u32) ?[*]u8 {
    return (gpa.alloc(u8, @max(len, 1)) catch return null).ptr;
}

export fn zs_free(ptr: ?[*]u8, len: u32) void {
    if (ptr) |p| gpa.free(p[0..@max(len, 1)]);
}

export fn zs_result_ptr(result: *const Result) [*]const u8 {
    return result.text.ptr;
}

export fn zs_result_len(result: *const Result) u32 {
    return @intCast(result.text.len);
}

export fn zs_result_free(result: *Result) void {
    gpa.free(result.text);
    gpa.destroy(result);
}

fn give(bytes: []const u8) ?*Result {
    const result = gpa.create(Result) catch return null;
    result.text = gpa.dupe(u8, bytes) catch return null;
    return result;
}

export fn zs_check(bytes: [*]const u8, len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    schema.check(arena_state.allocator(), bytes[0..len]) catch |err| return give(@errorName(err));
    return give("good");
}

/// Applies a schema to a value, unless `check` refuses it, as the engine does.
export fn zs_validate(bytes: [*]const u8, len: u32, value: [*]const u8, value_len: u32) ?*Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    schema.check(arena, bytes[0..len]) catch |err| return give(@errorName(err));
    var out: std.ArrayList(u8) = .empty;
    const holds = schema.validate(arena, bytes[0..len], value[0..value_len], &out) catch |err|
        return give(@errorName(err));
    out.insertSlice(arena, 0, if (holds) "holds " else "fails ") catch return null;
    return give(out.items);
}
