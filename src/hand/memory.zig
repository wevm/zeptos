//! What a hand remembers of the requests it answered: the replies it keeps for a `resume`, the ids
//! whose reply it dropped, and the ranges that older ids collapse into. Every part is bounded, and
//! no bound makes a request that ran read as one the hand never received. Pure but for the
//! allocator: no I/O and no clock.
//!
//! Proof: `specs/011-hands/lean/Memory.lean`, for any bounds and any order of requests, replies and
//! acks. Laws: `specs/011-hands/README.md` (H2, H3 and H5 on the hand's side).
const std = @import("std");
const assert = std.debug.assert;

/// A request as the hand keeps its reply: the hash of the session its operation names, empty
/// for an operation that names none, and the request id. Two brains draw their ids at random, so
/// the session keeps one session's request from reading another's reply under the same id.
pub const Key = struct { session: u64, id: u64 };

pub const Options = struct {
    /// Replies kept for a `resume` at most. The oldest goes first past this or past
    /// `max_kept_bytes`. A brain holds an unacked reply for each call it runs, at most the 16 that
    /// run at once, and one more for each ack a drop lost.
    max_kept: u32 = 256,
    /// Requests that ran and whose reply is not kept, each with an entry of its own, at most. Past
    /// this the oldest is forgotten, and `Memory.forgotten` covers its id. The ranges of forgotten
    /// ids have the same bound.
    max_dropped: u32 = 4096,
    /// The bytes of kept replies at most. The newest reply stays whatever its size.
    max_kept_bytes: u64,
};

/// What the hand answers for a request id it may have seen.
pub const Answer = union(enum) {
    /// The kept reply, valid until the next change of the memory.
    reply: []const u8,
    /// The call still runs, and its end answers.
    runs,
    /// The request ran and the bounds dropped its reply.
    not_kept,
    /// The request ran and was sent without `resumable`.
    not_resumable,
    /// The hand never ran it.
    fresh,
};

/// Adjacent ids from one attachment collapse to one interval. A fresh attachment can start
/// below any earlier id, so a single high-water mark cannot decide a literal repeat.
const Range = struct {
    first: u128,
    last: u128,

    fn number(key: Key) u128 {
        return (@as(u128, key.session) << 64) | key.id;
    }
};

pub const Memory = struct {
    gpa: std.mem.Allocator,
    options: Options,
    /// Replies kept until the brain acks them, oldest first. They outlive a connection, so a brain
    /// that reconnects can `resume` them.
    retained: std.AutoArrayHashMapUnmanaged(Key, []u8) = .empty,
    /// The bytes of `retained`'s replies.
    retained_bytes: u64 = 0,
    /// The requests that ran and whose reply is not kept, oldest first. True for one the bounds
    /// dropped, and false for one sent without `resumable`.
    dropped: std.AutoArrayHashMapUnmanaged(Key, bool) = .empty,
    /// The highest id of a request that `dropped` forgot past `max_dropped`. A `resume` of an id
    /// at or below it answers `not_kept`, never `fresh`, since the hand may have run it.
    forgotten: u64 = 0,
    /// Only resumable requests reserve ids past eviction. The ranges are in ascending order.
    expired: std.ArrayList(Range) = .empty,

    /// A memory with its two bounded tables reserved, so `drop` never allocates.
    pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Memory {
        assert(options.max_kept > 0);
        assert(options.max_dropped > 0);
        var m: Memory = .{ .gpa = gpa, .options = options };
        errdefer m.deinit();
        try m.dropped.ensureTotalCapacity(gpa, options.max_dropped);
        // `expire` adds a range before it joins two.
        try m.expired.ensureTotalCapacityPrecise(gpa, options.max_dropped + 1);
        return m;
    }

    pub fn deinit(m: *Memory) void {
        for (m.retained.values()) |v| m.gpa.free(v);
        m.retained.deinit(m.gpa);
        m.dropped.deinit(m.gpa);
        m.expired.deinit(m.gpa);
    }

    /// Keeps a copy of `text` as the reply to request `key` until the brain acks it, when the
    /// request was `resumable`. No other reply is kept, and its request is remembered as dropped.
    /// Past the bounds, the oldest kept replies are dropped, never the one just kept, and their
    /// requests answer `not_kept` from then on.
    pub fn keep(m: *Memory, key: Key, text: []const u8, resumable: bool) error{OutOfMemory}!void {
        const o = m.options;
        if (!resumable) return m.drop(key, false);
        try m.retained.ensureUnusedCapacity(m.gpa, 1);
        const copy = try m.gpa.dupe(u8, text);
        errdefer comptime unreachable;
        m.forget(key);
        m.retained.putAssumeCapacity(key, copy);
        m.retained_bytes += copy.len;
        while (m.retained.count() > 1 and (m.retained.count() > o.max_kept or
            m.retained_bytes > o.max_kept_bytes))
        {
            const oldest = m.retained.keys()[0];
            m.forget(oldest);
            m.drop(oldest, true);
        }
        assert(m.retained.count() <= o.max_kept);
        assert(m.dropped.count() <= o.max_dropped);
    }

    /// Frees the reply under each id in every session, since an ack names ids only.
    pub fn acked(m: *Memory, ids: []const u64) void {
        for (ids) |id| {
            var i: u32 = 0;
            while (i < m.retained.count()) {
                const key = m.retained.keys()[i];
                if (key.id == id) m.forget(key) else i += 1;
            }
        }
    }

    /// The answer to a request under `key`: a repeated id is the same request sent again, so its
    /// kept or dropped reply answers it, and a call that still `runs` answers it when it ends. One
    /// sent without `resumable` reserves no id, so a repeat of one is fresh.
    pub fn repeated(m: *const Memory, key: Key, runs: bool) Answer {
        if (m.retained.get(key)) |kept| return .{ .reply = kept };
        if (m.dropped.get(key)) |resumable| if (resumable) return .not_kept;
        if (runs) return .runs;
        const id = Range.number(key);
        for (m.expired.items) |range| {
            if (id < range.first) break;
            if (id <= range.last) return .not_kept;
        }
        return .fresh;
    }

    /// The answer to a `resume` of `id`, which names no session, so a kept reply answers it only
    /// when one session holds that id. H3: an id the hand may have run is never `fresh`.
    pub fn resumed(m: *const Memory, id: u64, runs: bool) Answer {
        var kept: ?[]const u8 = null;
        for (m.retained.keys(), m.retained.values()) |key, value| if (key.id == id) {
            if (kept != null) return .not_kept;
            kept = value;
        };
        if (kept) |text| return .{ .reply = text };
        for (m.dropped.keys(), m.dropped.values()) |key, resumable| {
            if (key.id == id) return if (resumable) .not_kept else .not_resumable;
        }
        if (runs) return .runs;
        return if (id <= m.forgotten) .not_kept else .fresh;
    }

    /// Remembers request `key`, which ran and whose reply is not kept. It never fails, so a call
    /// whose reply found no memory is remembered too. The oldest is forgotten first, and
    /// `forgotten` covers its id, so a `resume` of it still answers `not_kept`.
    pub fn drop(m: *Memory, key: Key, resumable: bool) void {
        assert(m.dropped.capacity() >= m.options.max_dropped);
        if (m.dropped.count() == m.options.max_dropped) {
            const oldest = m.dropped.keys()[0];
            m.forgotten = @max(m.forgotten, oldest.id);
            if (m.dropped.values()[0]) m.expire(oldest);
            m.dropped.orderedRemoveAt(0);
        }
        m.dropped.putAssumeCapacity(key, resumable);
        assert(m.dropped.count() <= m.options.max_dropped);
    }

    /// Keep exact ranges until even the ranges fill. Then close the smallest gap, preferring
    /// a possible refusal to a second execution. No unacknowledged id ever leaves the set.
    fn expire(m: *Memory, key: Key) void {
        const id = Range.number(key);
        const ranges = &m.expired;
        const max = m.options.max_dropped;
        assert(ranges.items.len <= max);
        var at: u32 = 0;
        while (at < ranges.items.len and ranges.items[at].last < id) at += 1;
        if (at < ranges.items.len and ranges.items[at].first <= id) return;
        const left = at > 0 and ranges.items[at - 1].last + 1 == id;
        const right = at < ranges.items.len and ranges.items[at].first - 1 == id;
        if (left) {
            ranges.items[at - 1].last = if (right) ranges.orderedRemove(at).last else id;
        } else if (right) {
            ranges.items[at].first = id;
        } else {
            ranges.insertAssumeCapacity(at, .{ .first = id, .last = id });
        }
        if (ranges.items.len <= max) return;
        assert(ranges.items.len == max + 1);
        var best: u32 = 1;
        for (ranges.items[1..], 1..) |range, i| {
            if (range.first - ranges.items[i - 1].last <
                ranges.items[best].first - ranges.items[best - 1].last) best = @intCast(i);
        }
        ranges.items[best - 1].last = ranges.orderedRemove(best).last;
    }

    /// Frees the kept reply to request `key`, if any, keeping the others in their order.
    fn forget(m: *Memory, key: Key) void {
        const kv = m.retained.fetchOrderedRemove(key) orelse return;
        assert(m.retained_bytes >= kv.value.len);
        m.retained_bytes -= kv.value.len;
        m.gpa.free(kv.value);
        if (m.retained.count() == 0) assert(m.retained_bytes == 0);
    }
};
