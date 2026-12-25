//! An allocator for a program with many more threads than processors, such as the store server,
//! which runs each connection and each session on a thread of its own.
//!
//! After `std.heap.SmpAllocator` in Zig 0.17.1, with its size classes, free lists, and slabs. That
//! one has a slot for each processor and spins while every slot is taken. A thread that waits for
//! the kernel inside a slot then keeps all the others spinning: with 100 sessions on 4 processors,
//! 85% of the server's time went there. `std.heap.SafeAllocator`, the `init.gpa` of a ReleaseSafe
//! program, spins the same way, also below `init.io`, which allocates each task. Here a thread
//! keeps one of 64 slots and sleeps until it is free.
//!
//! Bounds: an allocation above 32 KiB is mapped and unmapped on its own. Freed memory below stays
//! for the next allocation of its class in any slot, so the heap holds the most that was in use at
//! once, and less than one 64 KiB slab for each slot and class.
const std = @import("std");

const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;
const PageAllocator = std.heap.PageAllocator;
const assert = std.debug.assert;

const slot_count = 64;
const slab_bytes: usize = @max(std.heap.page_size_max, 64 << 10);
/// A free block holds the address of the next.
const min_class = std.math.log2(@sizeOf(usize));
const class_count = std.math.log2(slab_bytes) - min_class;

/// The slot of this thread, and one, or 0 before its first allocation.
threadlocal var own: u32 = 0;

/// Serves an `std.Io.Threaded` of the program's own as well as the program:
///
/// ```zig
/// var threaded: std.Io.Threaded = undefined;
/// var heap: zeptos.Heap = .init(threaded.io());
/// threaded = .init(heap.allocator(), .{ .environ = init.minimal.environ });
/// ```
pub const Heap = struct {
    io: std.Io,
    slots: [slot_count]Slot = @splat(.{}),
    threads: std.atomic.Value(u32) = .init(0),

    const Slot = struct {
        /// Keeps two slots off one cache line.
        mutex: std.Io.Mutex align(std.atomic.cache_line) = .init,
        /// The first free block of each class.
        free: [class_count]usize = @splat(0),
        /// The next block never used in each class's slab.
        fresh: [class_count]usize = @splat(0),

        fn pop(slot: *Slot, class: usize) ?usize {
            const block = slot.free[class];
            if (block == 0) return null;
            slot.free[class] = @as(*const usize, @ptrFromInt(block)).*;
            return block;
        }
    };

    /// `io` puts a thread to sleep. Nothing is allocated yet, so it may be initialized after.
    pub fn init(io: std.Io) Heap {
        return .{ .io = io };
    }

    /// The heap must stay where it is while the allocator is in use.
    pub fn allocator(heap: *Heap) Allocator {
        return .{ .ptr = heap, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn slotOf(heap: *Heap) *Slot {
        if (own == 0) own = heap.threads.fetchAdd(1, .monotonic) % slot_count + 1;
        assert(own <= slot_count);
        return &heap.slots[own - 1];
    }

    fn classOf(len: usize, alignment: Alignment) usize {
        const bits = @bitSizeOf(usize) - @clz(len - 1);
        return @max(bits, @backingInt(alignment), min_class) - min_class;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const heap: *Heap = @ptrCast(@alignCast(ctx));
        const class = classOf(len, alignment);
        if (class >= class_count) return PageAllocator.map(len, alignment);
        const size = @as(usize, 1) << @intCast(class + min_class);
        const slot = heap.slotOf();
        {
            slot.mutex.lockUncancelable(heap.io);
            defer slot.mutex.unlock(heap.io);
            if (slot.pop(class)) |block| return @ptrFromInt(block);
            const fresh = slot.fresh[class];
            if (fresh % slab_bytes != 0) {
                slot.fresh[class] = fresh + size;
                return @ptrFromInt(fresh);
            }
        }
        // Another thread may free what this one allocates, so its slot is looked at first.
        for (&heap.slots) |*other| {
            if (!other.mutex.tryLock()) continue;
            defer other.mutex.unlock(heap.io);
            if (other.pop(class)) |block| return @ptrFromInt(block);
        }
        // The kernel maps the slab while no thread waits.
        const slab = PageAllocator.map(slab_bytes, .fromByteUnits(slab_bytes)) orelse return null;
        assert(@intFromPtr(slab) % slab_bytes == 0);
        const first = @intFromPtr(slab);
        slot.mutex.lockUncancelable(heap.io);
        defer slot.mutex.unlock(heap.io);
        if (slot.fresh[class] % slab_bytes == 0) {
            slot.fresh[class] = first + size;
            return slab;
        }
        // Another thread of the slot mapped one meanwhile, so this one's blocks are free ones.
        var block = first + size;
        while (block < first + slab_bytes) : (block += size) {
            @as(*usize, @ptrFromInt(block)).* = slot.free[class];
            slot.free[class] = block;
        }
        return slab;
    }

    fn resize(
        _: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        len: usize,
        _: usize,
    ) bool {
        const class = classOf(memory.len, alignment);
        const next = classOf(len, alignment);
        if (class < class_count or next < class_count) return class == next;
        return PageAllocator.realloc(memory, alignment, len, false) != null;
    }

    fn remap(
        _: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        len: usize,
        _: usize,
    ) ?[*]u8 {
        const class = classOf(memory.len, alignment);
        const next = classOf(len, alignment);
        if (class < class_count or next < class_count)
            return if (class == next) memory.ptr else null;
        return PageAllocator.realloc(memory, alignment, len, true);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
        const heap: *Heap = @ptrCast(@alignCast(ctx));
        const class = classOf(memory.len, alignment);
        if (class >= class_count) return PageAllocator.unmap(@alignCast(memory));
        const block: *usize = @ptrCast(@alignCast(memory.ptr));
        const slot = heap.slotOf();
        slot.mutex.lockUncancelable(heap.io);
        defer slot.mutex.unlock(heap.io);
        block.* = slot.free[class];
        slot.free[class] = @intFromPtr(block);
    }
};
