//! The facts the Claude harness tells the model about the machine: the working directory,
//! whether it or an ancestor holds `.git`, the platform as Node names it, the basename of
//! `$SHELL`, `uname -sr`, and today's date. The codex harness also names the time zone.
const std = @import("std");
const builtin = @import("builtin");

pub const Environment = struct {
    workdir: []const u8,
    is_git: bool,
    platform: []const u8,
    shell: []const u8,
    os_version: []const u8,
    date: []const u8,
    timezone: []const u8,
};

/// The facts for the current directory. Every slice is allocated in `arena`.
pub fn gather(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) !Environment {
    return gatherIn(arena, io, env, ".");
}

/// The facts for `root`, resolved against the current directory. Every slice is allocated in
/// `arena`.
pub fn gatherIn(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    root: []const u8,
) !Environment {
    std.debug.assert(root.len > 0);
    const workdir = try std.Io.Dir.cwd().realPathFileAlloc(io, root, arena);
    std.debug.assert(std.fs.path.isAbsolute(workdir));
    return .{
        .workdir = workdir,
        .is_git = isGit(io, workdir),
        .platform = switch (builtin.os.tag) {
            .macos => "darwin",
            else => @tagName(builtin.os.tag),
        },
        .shell = if (env.get("SHELL")) |shell| std.fs.path.basename(shell) else "bash",
        .os_version = try osVersion(arena),
        .date = try date(arena, io),
        .timezone = try timezone(arena, io, env),
    };
}

/// Whether any ancestor of `workdir`, itself included, holds `.git`.
fn isGit(io: std.Io, workdir: []const u8) bool {
    // The walk ends at the root, since `gatherIn` resolves `workdir` to an absolute path.
    std.debug.assert(std.fs.path.isAbsolute(workdir));
    var dir: ?[]const u8 = workdir;
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/.git", .{d}) catch return false;
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return true else |_| {}
    }
    return false;
}

/// The IANA time zone: `TZ` without a leading colon, else the name after `zoneinfo/` in the
/// `/etc/localtime` link, else `Etc/UTC`. `/etc/timezone` and macOS's own sources are not read.
fn timezone(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("TZ")) |tz| {
        const name = std.mem.trimStart(u8, tz, ":");
        if (name.len > 0) {
            std.debug.assert(name[0] != ':');
            return arena.dupe(u8, name);
        }
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.cwd().readLink(io, "/etc/localtime", &buffer)) |n| {
        std.debug.assert(n <= buffer.len);
        const link = buffer[0..n];
        const marker = "zoneinfo/";
        if (std.mem.lastIndexOf(u8, link, marker)) |at| return arena.dupe(
            u8,
            link[at + marker.len ..],
        );
    } else |_| {}
    return "Etc/UTC";
}

/// `uname -sr`, such as `Linux 6.1.189+`.
fn osVersion(arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const uts = std.posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const release = std.mem.sliceTo(&uts.release, 0);
    return arena.print("{s} {s}", .{ sysname, release });
}

/// Today's date as `YYYY-MM-DD`, in UTC until the host reads the time zone.
fn date(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const now = std.Io.Clock.real.now(io);
    const seconds: u64 = @intCast(@divTrunc(now.toNanoseconds(), std.time.ns_per_s));
    const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    std.debug.assert(month_day.day_index < 31);
    return arena.print(
        "{d:0>4}-{d:0>2}-{d:0>2}",
        .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 },
    );
}

test "the environment of this process has a dated, absolute working directory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELL", "/usr/bin/zsh");
    const facts = try gather(arena.allocator(), std.testing.io, &env);
    try std.testing.expect(std.fs.path.isAbsolute(facts.workdir));
    try std.testing.expectEqualStrings("zsh", facts.shell);
    try std.testing.expectEqual(10, facts.date.len);
    try std.testing.expect(std.mem.startsWith(u8, facts.date, "20"));
    // The repository root holds .git, so the test, run from it, is in a git repository.
    try std.testing.expect(facts.is_git);
}
