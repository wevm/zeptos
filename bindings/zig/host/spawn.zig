//! Starts a Bash command for the workspace without copying zeptos's address space. On Linux the
//! child is a `clone(CLONE_VM | CLONE_VFORK)` that sets up its descriptors, group, and directory
//! and calls `execve`, as musl's `posix_spawn` does (`src/process/posix_spawn.c`). Elsewhere it
//! is `std.process.spawn`, one at a time (`plain`).
//!
//! A fork of a process that holds a request near the 32 MiB `request_bytes` copies its page
//! tables and write-protects every page, so the next write to each page faults. `std.Io.Threaded`
//! forks (`spawnPosix`), and a 32-step turn near the request limit took 214,640 minor faults.
//!
//! The child shares memory with this process until `execve`, so it runs only system calls, on
//! a stack of its own, and writes nothing but its failure. Every signal is blocked across the
//! clone. The child resets each caught signal to its default before it restores the mask, so
//! no zeptos handler runs on shared memory. The parent thread waits in the kernel until the child
//! calls `execve` or exits, and other threads run on.
//!
//! Errors match `std.process.spawn`'s: the same error for each errno of `chdir`, `dup2`,
//! `setpgid`, and `execve`, and the same `PATH` search, which keeps the first `AccessDenied`.
const std = @import("std");
const builtin = @import("builtin");

/// The subset of `std.process.SpawnOptions` the clone serves: a path or inherited cwd, an
/// environment map, piped standard streams, and an optional process group. Other options go to
/// `std.process.spawn`.
/// `gpa` holds the child's arguments, environment, and stack until it exec'd.
pub fn spawn(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: std.process.SpawnOptions,
) std.process.SpawnError!std.process.Child {
    if (comptime builtin.os.tag != .linux) return plain(io, options);
    if (!served(options)) return plain(io, options);
    return cloneSpawn(gpa, options);
}

/// Held while a process starts. Descriptors belong to the process, so one lock serves every `Io`.
var starting: std.Io.Mutex = .init;

/// `std.process.spawn`, one at a time outside Linux. macOS has no `pipe2`, so std opens a pipe and
/// then marks it close-on-exec, and a command that another thread starts in between inherits the
/// pipe. A reader of the first command's output then waited until the second command ended. The
/// lock is no cancelation point, so a caller that reads no `error.Canceled` loses none.
pub fn plain(
    io: std.Io,
    options: std.process.SpawnOptions,
) std.process.SpawnError!std.process.Child {
    if (comptime builtin.os.tag == .linux) return std.process.spawn(io, options);
    starting.lockUncancelable(io);
    defer starting.unlock(io);
    return std.process.spawn(io, options);
}

fn served(options: std.process.SpawnOptions) bool {
    if (options.exe != .detect or options.expand_arg0 != .no_expand) return false;
    if (options.environ_map == null) return false;
    if (options.uid != null or options.gid != null) return false;
    if (options.start_suspended or options.request_resource_usage_statistics) return false;
    if (options.inherit_dirs.len > 0 or options.inherit_files.len > 0) return false;
    if (options.progress_node.index != .none) return false;
    if (options.cwd == .dir) return false;
    if (options.argv.len == 0) return false;
    if (std.mem.indexOfScalar(u8, options.argv[0], '/') != null) return false;
    return options.stdin == .pipe and options.stdout == .pipe and options.stderr == .pipe;
}

const linux = std.os.linux;

/// What the child reads, prepared before the clone, and the failure it writes back.
const Plan = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    path: []const u8,
    name: []const u8,
    pgid: ?linux.pid_t,
    /// The child's ends: stdin's read end, then stdout's and stderr's write ends.
    ends: [3]linux.fd_t,
    /// The mask the parent ran with, which the child restores before `execve`.
    mask: linux.sigset_t,
    /// Written by the child when a step fails, read by the parent once the child exec'd or
    /// exited. The clone shares this memory.
    failed: Stage = .none,
    errno: u16 = 0,
};

const Stage = enum(u8) { none, chdir, dup2, setpgid, exec };

/// The child's stack: the PATH buffer and a few frames of system calls.
const stack_bytes = 64 << 10;

fn cloneSpawn(
    gpa: std.mem.Allocator,
    options: std.process.SpawnOptions,
) std.process.SpawnError!std.process.Child {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, 0..) |arg, i| argv[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const env = try options.environ_map.?.createPosixBlock(arena, .{});
    const cwd: ?[*:0]const u8 = switch (options.cwd) {
        .inherit => null,
        .path => |p| (try arena.dupeSentinel(u8, p, 0)).ptr,
        .dir => unreachable,
    };
    const stack = try arena.alignedAlloc(u8, .@"16", stack_bytes);

    const stdin = try pipe();
    errdefer closePair(stdin);
    const stdout = try pipe();
    errdefer closePair(stdout);
    const stderr = try pipe();
    errdefer closePair(stderr);

    var plan: Plan = .{
        .argv = argv.ptr,
        .envp = env.slice.ptr,
        .cwd = cwd,
        .path = options.environ_map.?.get("PATH") orelse "/usr/local/bin:/bin:/usr/bin",
        .name = options.argv[0],
        .pgid = options.pgid,
        .ends = .{ stdin[0], stdout[1], stderr[1] },
        .mask = undefined,
    };
    const all = linux.sigfillset();
    std.debug.assert(linux.sigprocmask(linux.SIG.SETMASK, &all, &plan.mask) == 0);
    const flags: u32 = linux.CLONE.VM | linux.CLONE.VFORK | @as(u32, @backingInt(linux.SIG.CHLD));
    const top = @intFromPtr(stack.ptr) + stack.len;
    const rc = linux.clone(child, top, flags, @intFromPtr(&plan), null, 0, null);
    std.debug.assert(linux.sigprocmask(linux.SIG.SETMASK, &plan.mask, null) == 0);
    const pid: linux.pid_t = switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .AGAIN, .NOMEM => return error.SystemResources,
        else => |e| return std.posix.unexpectedErrno(e),
    };
    std.debug.assert(pid > 0);
    // The child ran its steps and exec'd or exited, so `plan` holds its outcome.
    if (plan.failed != .none) {
        var status: u32 = 0;
        while (linux.errno(linux.wait4(pid, @ptrCast(&status), 0, null)) == .INTR) {}
        return failure(plan.failed, @fromBackingInt(@intCast(plan.errno)));
    }
    for ([_]linux.fd_t{ stdin[0], stdout[1], stderr[1] }) |fd| _ = linux.close(fd);
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = .{ .handle = stdin[1], .flags = .{ .nonblocking = false } },
        .stdout = .{ .handle = stdout[0], .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = stderr[0], .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

fn pipe() std.process.SpawnError![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    switch (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true }))) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        else => |e| return std.posix.unexpectedErrno(e),
    }
    // A host with a standard stream closed gets a pipe end at 0, 1, or 2. The child's `dup2`
    // onto the same number would keep its close-on-exec flag, and one onto another end's number
    // would close that end, so every end moves above 2 first.
    for (&fds, 0..) |*fd, i| if (fd.* < 3) {
        const rc = linux.fcntl(fd.*, linux.F.DUPFD_CLOEXEC, 3);
        if (linux.errno(rc) != .SUCCESS) {
            closePair(fds);
            return switch (linux.errno(rc)) {
                .MFILE => error.ProcessFdQuotaExceeded,
                else => |e| std.posix.unexpectedErrno(e),
            };
        }
        _ = linux.close(fd.*);
        fd.* = @intCast(rc);
        std.debug.assert(fds[i] >= 3);
    };
    std.debug.assert(fds[0] >= 3);
    std.debug.assert(fds[1] >= 3);
    return fds;
}

fn closePair(fds: [2]linux.fd_t) void {
    _ = linux.close(fds[0]);
    _ = linux.close(fds[1]);
}

/// The child, on its own stack with this process's memory. Only system calls: no allocator,
/// no thread-local state, and no write but `plan.failed` and `plan.errno`.
fn child(arg: usize) callconv(.c) u8 {
    const plan: *Plan = @ptrFromInt(arg);
    // A caught signal would run a zeptos handler on shared memory, so each goes back to its default
    // while every signal is still blocked. `execve` keeps ignored signals ignored, as a fork does.
    var sig: u32 = 1;
    while (sig < linux.NSIG) : (sig += 1) {
        if (sig == @backingInt(linux.SIG.KILL) or sig == @backingInt(linux.SIG.STOP)) continue;
        var old: linux.Sigaction = undefined;
        const s: linux.SIG = @fromBackingInt(@intCast(sig));
        if (linux.sigaction(s, null, &old) != 0) continue;
        const handler = old.handler.handler;
        if (handler == linux.SIG.DFL or handler == linux.SIG.IGN) continue;
        const dfl: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.DFL },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        _ = linux.sigaction(s, &dfl, null);
    }
    if (plan.cwd) |cwd| switch (linux.errno(linux.chdir(cwd))) {
        .SUCCESS => {},
        else => |e| bail(plan, .chdir, e),
    };
    for (plan.ends, 0..) |fd, target| while (true) {
        switch (linux.errno(linux.dup2(fd, @intCast(target)))) {
            .SUCCESS => break,
            .BUSY, .INTR => continue,
            else => |e| bail(plan, .dup2, e),
        }
    };
    if (plan.pgid) |pgid| switch (linux.errno(linux.setpgid(0, pgid))) {
        .SUCCESS => {},
        else => |e| bail(plan, .setpgid, e),
    };
    _ = linux.sigprocmask(linux.SIG.SETMASK, &plan.mask, null);
    // The `PATH` search of `std.process.spawn` (`posixExec`): the first `AccessDenied` holds,
    // and otherwise the last `FileNotFound` or `NotDir`.
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    var kept: linux.E = .NOENT;
    var it = std.mem.tokenizeScalar(u8, plan.path, ':');
    while (it.next()) |dir| {
        const len = dir.len + 1 + plan.name.len;
        if (len + 1 > buffer.len) bail(plan, .exec, .NAMETOOLONG);
        @memcpy(buffer[0..dir.len], dir);
        buffer[dir.len] = '/';
        @memcpy(buffer[dir.len + 1 ..][0..plan.name.len], plan.name);
        buffer[len] = 0;
        switch (linux.errno(linux.execve(buffer[0..len :0].ptr, plan.argv, plan.envp))) {
            .ACCES => kept = .ACCES,
            .NOENT, .NOTDIR => |e| if (kept != .ACCES) {
                kept = e;
            },
            else => |e| bail(plan, .exec, e),
        }
    }
    bail(plan, .exec, kept);
}

fn bail(plan: *Plan, stage: Stage, e: linux.E) noreturn {
    plan.errno = @backingInt(e);
    plan.failed = stage;
    linux.exit(127);
}

/// The error `std.process.spawn` returns for `e` at `stage`.
fn failure(stage: Stage, e: linux.E) std.process.SpawnError {
    std.debug.assert(stage != .none);
    std.debug.assert(e != .SUCCESS);
    return switch (stage) {
        .none => unreachable,
        .chdir => switch (e) {
            .ACCES => error.AccessDenied,
            .IO => error.FileSystem,
            .LOOP => error.SymLinkLoop,
            .NAMETOOLONG => error.NameTooLong,
            .NOENT => error.FileNotFound,
            .NOMEM => error.SystemResources,
            .NOTDIR => error.NotDir,
            .ILSEQ => error.BadPathName,
            else => error.Unexpected,
        },
        .dup2 => switch (e) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            else => error.Unexpected,
        },
        .setpgid => switch (e) {
            .ACCES => error.ProcessAlreadyExec,
            .INVAL => error.InvalidProcessGroupId,
            .PERM => error.PermissionDenied,
            else => error.Unexpected,
        },
        .exec => switch (e) {
            .@"2BIG", .NOMEM => error.SystemResources,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NAMETOOLONG => error.NameTooLong,
            .NFILE => error.SystemFdQuotaExceeded,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .INVAL, .NOEXEC => error.InvalidExe,
            .IO, .LOOP => error.FileSystem,
            .ISDIR => error.IsDir,
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .TXTBSY => error.FileBusy,
            else => error.Unexpected,
        },
    };
}
