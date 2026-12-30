//! The date in the tests. Each session tells the model today's date in UTC, so a run that passes
//! midnight holds two dates, and two runs of one session on either side of it name different ones.
//!
//! - `undated` replaces the dates that a run just ended can hold, and no other, so a comparison
//!   reads the same at any time of day and still finds a wrong date.
//! - `before` and `pass` put midnight at a chosen point of a run, so a test reproduces it at any
//!   time of day.
const std = @import("std");

/// The longest a run may have started before `undated` reads the clock. A scenario ends within
/// its 120 s watchdog, and `eventRow` allows an event the same ten minutes.
const run_max = 10 * std.time.ns_per_min;

/// `text` with the date of now and of ten minutes ago read as `<date>`.
pub fn undated(
    arena: std.mem.Allocator,
    io: std.Io,
    text: []const u8,
) error{OutOfMemory}![]const u8 {
    const now = std.Io.Clock.real.now(io).nanoseconds;
    std.debug.assert(now > run_max);
    var out = text;
    for ([_]i96{ now - run_max, now }) |at| {
        var buffer: [10]u8 = undefined;
        const date = dateOf(&buffer, at);
        if (std.mem.indexOf(u8, out, date) == null) continue;
        out = try std.mem.replaceOwned(u8, arena, out, date, "<date>");
    }
    return out;
}

/// The UTC date of `at`, in nanoseconds since the Unix epoch, as `YYYY-MM-DD`.
fn dateOf(buffer: *[10]u8, at: i96) []const u8 {
    std.debug.assert(at >= 0);
    const seconds: u64 = @intCast(@divFloor(at, std.time.ns_per_s));
    const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(
        buffer,
        "{d:0>4}-{d:0>2}-{d:0>2}",
        .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 },
    ) catch unreachable;
}

/// The clock that `before` returns. A process has one, since an `Io`'s vtable holds no state.
const Clock = struct {
    var inner: *const std.Io.VTable = undefined;
    var patched: std.Io.VTable = undefined;
    /// The next midnight in UTC, in nanoseconds since the Unix epoch.
    var midnight: i96 = 0;
    /// How far the clock runs ahead, in nanoseconds. It holds until `passed`.
    var ahead: i96 = 0;
    var passed: std.atomic.Value(bool) = .init(false);

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        const at = inner.now(userdata, clock);
        if (clock != .real) return at;
        // The clock stands still, so midnight comes where the test puts it on a slow machine too.
        if (!passed.load(.acquire)) return .{ .nanoseconds = midnight - std.time.ns_per_ms };
        return .{ .nanoseconds = at.nanoseconds + ahead };
    }
};

/// `io` with its wall clock at the last millisecond before the next midnight in UTC, until `pass`.
/// Its other clocks run on. No task may use the `Io` of an earlier call.
pub fn before(io: std.Io) std.Io {
    std.debug.assert(io.vtable != &Clock.patched);
    Clock.inner = io.vtable;
    Clock.patched = io.vtable.*;
    Clock.patched.now = Clock.now;
    const now = std.Io.Clock.real.now(io).nanoseconds;
    Clock.midnight = (@divFloor(now, std.time.ns_per_day) + 1) * std.time.ns_per_day;
    Clock.passed.store(false, .release);
    std.debug.assert(Clock.midnight > now);
    return .{ .userdata = io.userdata, .vtable = &Clock.patched };
}

/// Midnight comes on `io`, and its wall clock runs on from there. Without effect on an `Io` that
/// `before` did not return.
pub fn pass(io: std.Io) void {
    if (io.vtable != &Clock.patched) return;
    std.debug.assert(!Clock.passed.load(.acquire));
    Clock.ahead = Clock.midnight - Clock.inner.now(io.userdata, .real).nanoseconds;
    Clock.passed.store(true, .release);
}
