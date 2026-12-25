//! The allocator of every wasm module: std's `BrkAllocator` (Zig 0.17.1,
//! `lib/std/heap/BrkAllocator.zig`, MIT) with one change. std grows linear memory by one 64 KB
//! page whenever a size class needs a page, and the host's next read of `memory.buffer` builds a
//! new `ArrayBuffer` over the whole memory. JavaScriptCore counts each one as an oversized
//! allocation, so a first turn on Bun crossed its 8 MB eden limit and collected in the middle of
//! the turn. This heap grows memory by at least `grow_bytes` and hands out pages from that
//! reserve, so a turn sees one or two memory sizes instead of one per page. Pages a host never
//! touches stay out of its resident set. JavaScriptCore counts the grow too, so each module picks
//! a step near the memory one turn needs.
const std = @import("std");
const math = std.math;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

/// One page of std's size classes, and the unit memory grows by.
const page_size = 64 * 1024;

/// Because of storing free list pointers, the minimum size class is 3.
const min_class = math.log2(math.ceilPowerOfTwoAssert(usize, 1 + @sizeOf(usize)));
const size_class_count = math.log2(page_size) - min_class;
/// Class k holds slots of 2^k pages.
const big_size_class_count = math.log2(math.maxInt(usize) / page_size) + 1;

/// The heap over `Memory`, which grows linear memory by at least `grow_bytes`: `grow(pages)`
/// returns the old size in pages, or -1. Wasm builds use `Wasm`, and tests a fixed buffer.
fn Heap(comptime Memory: type, comptime grow_bytes: u32) type {
    comptime std.debug.assert(grow_bytes % page_size == 0);
    return struct {
        const Self = @This();

        next_addrs: [size_class_count]usize = @splat(0),
        frees: [size_class_count]usize = @splat(0),
        big_frees: [big_size_class_count]usize = @splat(0),
        /// Grown memory not yet handed out, `[reserve, reserve_end)`.
        reserve: usize = 0,
        reserve_end: usize = 0,
        memory: Memory = .{},

        const vtable: Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn allocator(self: *Self) Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            _ = ra;
            const self: *Self = @ptrCast(@alignCast(ctx));
            // Make room for the freelist next pointer.
            const actual_len = @max(len +| @sizeOf(usize), alignment.toByteUnits());
            const slot_size = math.ceilPowerOfTwo(usize, actual_len) catch return null;
            std.debug.assert(slot_size >= actual_len);
            const class = math.log2(slot_size) - min_class;
            if (class < size_class_count) {
                const top = self.frees[class];
                if (top != 0) {
                    const node: *usize = @ptrFromInt(top + (slot_size - @sizeOf(usize)));
                    self.frees[class] = node.*;
                    return @ptrFromInt(top);
                }
                const next = self.next_addrs[class];
                if (next % page_size == 0) {
                    const addr = self.allocBigPages(1);
                    if (addr == 0) return null;
                    self.next_addrs[class] = addr + slot_size;
                    return @ptrFromInt(addr);
                }
                self.next_addrs[class] = next + slot_size;
                return @ptrFromInt(next);
            }
            const addr = self.allocBigPages(bigPagesNeeded(actual_len));
            if (addr == 0) return null;
            return @ptrFromInt(addr);
        }

        fn resize(
            ctx: *anyopaque,
            buf: []u8,
            alignment: Alignment,
            new_len: usize,
            ra: usize,
        ) bool {
            _ = ctx;
            _ = ra;
            // No slot moves between size classes, but the bytes up to the next power of two are
            // free.
            const buf_align = alignment.toByteUnits();
            const old_actual_len = @max(buf.len + @sizeOf(usize), buf_align);
            const new_actual_len = @max(new_len +| @sizeOf(usize), buf_align);
            const old_slot = math.ceilPowerOfTwoAssert(usize, old_actual_len);
            if (math.log2(old_slot) - min_class < size_class_count) {
                const new_slot = math.ceilPowerOfTwo(usize, new_actual_len) catch return false;
                return old_slot == new_slot;
            }
            const old_pages = math.ceilPowerOfTwoAssert(usize, bigPagesNeeded(old_actual_len));
            const new_pages = math.ceilPowerOfTwo(
                usize,
                bigPagesNeeded(new_actual_len),
            ) catch return false;
            return old_pages == new_pages;
        }

        fn remap(
            ctx: *anyopaque,
            buf: []u8,
            alignment: Alignment,
            new_len: usize,
            ra: usize,
        ) ?[*]u8 {
            return if (resize(ctx, buf, alignment, new_len, ra)) buf.ptr else null;
        }

        fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
            _ = ra;
            const self: *Self = @ptrCast(@alignCast(ctx));
            const actual_len = @max(buf.len + @sizeOf(usize), alignment.toByteUnits());
            const slot_size = math.ceilPowerOfTwoAssert(usize, actual_len);
            const class = math.log2(slot_size) - min_class;
            const addr = @intFromPtr(buf.ptr);
            if (class < size_class_count) {
                const node: *usize = @ptrFromInt(addr + (slot_size - @sizeOf(usize)));
                node.* = self.frees[class];
                self.frees[class] = addr;
                return;
            }
            const pages = math.ceilPowerOfTwoAssert(usize, bigPagesNeeded(actual_len));
            const node: *usize = @ptrFromInt(addr + (pages * page_size - @sizeOf(usize)));
            const big_class = math.log2(pages);
            node.* = self.big_frees[big_class];
            self.big_frees[big_class] = addr;
        }

        fn allocBigPages(self: *Self, n: usize) usize {
            const pages = math.ceilPowerOfTwoAssert(usize, n);
            const class = math.log2(pages);
            const top = self.big_frees[class];
            if (top != 0) {
                const node: *usize = @ptrFromInt(top + (pages * page_size - @sizeOf(usize)));
                self.big_frees[class] = node.*;
                return top;
            }

            const bytes = pages * page_size;
            if (self.reserve_end - self.reserve < bytes) {
                // The rest of the reserve, smaller than one slot of this class, joins the new pages
                // when
                // they adjoin it and is dropped when something else grew memory in between.
                const grow = @max(bytes, grow_bytes);
                // A grow past 2^32 pages cannot succeed, so it fails as the memory would.
                const old = self.memory.grow(math.cast(u32, grow / page_size) orelse return 0);
                if (old == -1) return 0;
                const start = @as(usize, @intCast(old)) * page_size;
                if (start != self.reserve_end) self.reserve = start;
                self.reserve_end = start + grow;
            }
            std.debug.assert(self.reserve_end - self.reserve >= bytes);
            const addr = self.reserve;
            self.reserve += bytes;
            std.debug.assert(addr % page_size == 0);
            return addr;
        }
    };
}

inline fn bigPagesNeeded(byte_count: usize) usize {
    return (byte_count + (page_size + (@sizeOf(usize) - 1))) / page_size;
}

/// Linear memory 0 of a wasm module.
const Wasm = struct {
    fn grow(_: *Wasm, pages: u32) i64 {
        return @wasmMemoryGrow(0, pages);
    }
};

/// The allocator of a wasm module, in place of `std.heap.wasm_allocator`, growing memory by at
/// least `grow_bytes` at a time. A module calls it with one value, so it has one heap.
pub fn allocator(comptime grow_bytes: u32) Allocator {
    // The Swift binding links the same modules natively (src/swift.zig), where no linear memory
    // grows and std's thread-safe heap serves every module.
    if (comptime !@import("builtin").cpu.arch.isWasm()) return std.heap.smp_allocator;
    const Global = struct {
        var heap: Heap(Wasm, grow_bytes) = .{};
    };
    return Global.heap.allocator();
}

/// A memory of 64 pages in a test buffer that counts its grows, with addresses as offsets plus
/// the buffer's address so slots are real memory.
const TestMemory = struct {
    var bytes: [64 * page_size]u8 align(page_size) = undefined;
    pages: u32 = 1,
    grows: u32 = 0,

    fn grow(self: *TestMemory, pages: u32) i64 {
        if (self.pages + pages > 64) return -1;
        const old = self.pages;
        self.pages += pages;
        self.grows += 1;
        return @intCast(@intFromPtr(&bytes) / page_size + old);
    }
};

test "the heap grows memory in steps of grow_bytes and keeps every slot apart" {
    var heap: Heap(TestMemory, 1 << 20) = .{};
    const gpa = heap.allocator();

    // 400 small slots in seven size classes and one big slot take 14 pages of 64 KB. std's
    // BrkAllocator grows once per page, so a step of one page reads as 14 grows here.
    var slots: [400][]u8 = undefined;
    for (&slots, 0..) |*slot, i| {
        slot.* = try gpa.alloc(u8, 16 + (i % 7) * 300);
        @memset(slot.*, @truncate(i));
    }
    const big = try gpa.alloc(u8, 3 * page_size);
    @memset(big, 0xAB);
    try std.testing.expectEqual(1, heap.memory.grows);

    // Every slot keeps its bytes, so no two slots overlap.
    for (slots, 0..) |slot, i| for (slot) |b| try std.testing.expectEqual(@as(u8, @truncate(i)), b);
    for (big) |b| try std.testing.expectEqual(0xAB, b);

    // A freed slot is reused without growing.
    gpa.free(big);
    const again = try gpa.alloc(u8, 3 * page_size);
    try std.testing.expectEqual(big.ptr, again.ptr);

    // A big slot larger than the reserve left grows once, by the slot.
    const huge = try gpa.alloc(u8, 20 * page_size);
    @memset(huge, 1);
    try std.testing.expectEqual(2, heap.memory.grows);
    for (slots, 0..) |slot, i| for (slot) |b| try std.testing.expectEqual(@as(u8, @truncate(i)), b);

    // Memory that cannot grow fails the allocation.
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 64 * page_size));
}
