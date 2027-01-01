//! A deterministic `std.Io` for simulations: every task the code under test starts runs as a
//! fiber on one thread, and a seeded scheduler picks which runs next at each `Io` call, so a
//! seed fixes the interleaving and replays it. Time is virtual: `now` reads the sim's clock,
//! and a sleep or a timeout moves the clock forward only when every task waits, so a 40 s
//! deadline costs no wall time and fires at the same point on every run.
//!
//! Supported: `async` and `concurrent` (each a fiber), futures and groups with cancelation,
//! futexes, so `Mutex`, `Condition`, and the rest of `std.Io`'s synchronization, `sleep`, `now`,
//! seeded `random`, in-memory pipes (`pipe`) and TCP sockets on 127.0.0.1 (`netListenIp`,
//! `netConnectIp`, `netAccept`), and `fileLock` on real files as a retried `fileTryLock`, so
//! two tasks that lock one file wait on each other instead of blocking the thread. Every other
//! file and directory call goes to a real `std.Io.Threaded`, whose calls do not block on other
//! tasks. Processes, name lookups, and batches are not served and panic, since a sim that needs
//! them would not be deterministic.
//!
//! Faults a world turns on: `stepClock` moves one process's wall clock, as an NTP step or the
//! skew between two machines does, while the monotonic clocks (`awake`, `boot`) stay on virtual
//! time. `file_faults` makes a share of file reads fail with `InputOutput` and of file writes
//! and renames with `NoSpaceLeft`, as a failing or full disk does. `pause` stops one process for a
//! while, which keeps what it holds, and `unlocked` names a process without `flock`.
//!
//! When every task waits and no timer is set, the code under test deadlocked: `deadlock` holds
//! the tasks' count, and the sim panics with the seed so the run can be replayed.
//!
//! Model: TigerBeetle's VOPR (`docs/internals/vopr.md` at a2a3c706) stubs every source of
//! nondeterminism behind one seed. The fibers use `std.Io.fiber.contextSwitch`, and a fiber
//! starts as `std.Io.Uring`'s tasks do (`AsyncClosure.entry`, `mainIdleEntry` in Zig 0.17.1).
const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const fiber = std.Io.fiber;
const Alignment = std.mem.Alignment;

comptime {
    if (!fiber.supported) @compileError(
        "the sim's Io needs std.Io.fiber, which this architecture lacks",
    );
}

/// Each fiber's stack. The host code under test keeps buffers of tens of KiB on the stack.
const stack_bytes = 1 << 20;
/// The virtual clock starts at 2026-11-21T00:00:00Z, so real-time stamps read as a real date.
const epoch_ns: i96 = 1_795_219_200 * std.time.ns_per_s;

const Fiber = struct {
    context: fiber.Context = undefined,
    stack: []align(16) u8 = &.{},
    state: enum { ready, running, blocked, done } = .ready,
    /// Set while blocked in a futex wait, a sleep, or a pipe read.
    futex: ?*const u32 = null,
    wake_at: ?i96 = null,
    timed_out: bool = false,
    /// A `futexWake` ended the last block, so the fiber owes the wake to its caller.
    woken: bool = false,
    cancel: enum { none, requested, acknowledged } = .none,
    protection: Io.CancelProtection = .unblocked,
    /// Waits for this fiber to end, in `await` or a group's `await`.
    awaiter: ?*Fiber = null,
    group: ?*Io.Group = null,
    start: ?*const fn (context: *const anyopaque, result: *anyopaque) void = null,
    group_start: ?*const fn (context: *const anyopaque) void = null,
    context_bytes: []align(16) u8 = &.{},
    result_bytes: []align(16) u8 = &.{},
    /// The simulated process the task belongs to, which `killProcess` ends together.
    process: u32 = 0,
    sim: *Sim,
};

/// One direction of a pipe or a socket: bytes written and not yet read.
const Channel = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// The writer closed, so a read past the bytes ends the stream.
    closed: bool = false,
    /// The reader closed, so a write breaks the pipe.
    gone: bool = false,
    /// Readers wait on this word, which each write and close bumps.
    seq: u32 = 0,
    /// When the bytes written last reach the reader, in virtual nanoseconds.
    ready_at: i96 = 0,
    /// The most bytes it holds. A write into a full pipe waits for its reader.
    capacity: u32 = std.math.maxInt(u32),
    /// Writers wait on this word, which each read and close bumps.
    room: u32 = 0,
    /// The longest write it takes whole or not at all: `PIPE_BUF` for a pipe, 0 for a socket.
    atomic: u32 = 0,
};

/// A program that a process the sim starts runs, with the ends of its stdin and stdout pipes.
pub const Program = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        io: Io,
        argv: []const []const u8,
        stdin: Io.File,
        stdout: Io.File,
    ) void,
    /// The most bytes each pipe holds, 64 KiB on Linux.
    pipe_bytes: u32 = 64 << 10,
};

/// The least `PIPE_BUF` that POSIX allows, and that of macOS. Linux has 4,096.
const pipe_atomic_bytes = 512;

/// The first id of a spawned process, past every id a kernel gives (Linux's `pid_max` is at most
/// 2^22), so a direct `std.posix.kill` on one finds no process.
const first_child = 1 << 30;

/// A sim handle: a pipe end, a socket, or a listener.
const Endpoint = union(enum) {
    read: *Channel,
    write: *Channel,
    socket: struct { in: *Channel, out: *Channel },
    /// `signal` is a channel only for its `seq`, which accepts wait on: the endpoint list moves
    /// as it grows, so a futex word cannot live in it.
    listener: struct { port: u16, pending: std.ArrayList(i32) = .empty, signal: *Channel },
    closed,
};

pub const Move = enum { open, write, sync };

pub const Sim = struct {
    backing: Io.Threaded,
    gpa: std.mem.Allocator,
    seed: u64,
    rng: std.Random.DefaultPrng,
    /// Virtual nanoseconds since `epoch_ns`.
    clock: i96 = 0,
    main: Fiber,
    current: *Fiber,
    ready: std.ArrayList(*Fiber) = .empty,
    /// Every fiber that is not done and not ready: blocked or waiting on a timer.
    blocked: std.ArrayList(*Fiber) = .empty,
    /// The process a task started by `concurrent` belongs to, when nonzero. Otherwise it joins
    /// its starter's.
    spawning: u32 = 0,
    /// The real files and directories each process holds open, which `killProcess` closes.
    handles: std.AutoHashMapUnmanaged(std.posix.fd_t, struct { process: u32, dir: bool }) = .empty,
    /// Every fiber not yet destroyed, which `deinit` destroys: one killed, or one that ended
    /// with nothing awaiting it.
    fibers: std.ArrayList(*Fiber) = .empty,
    /// The stacks of fibers that ended, which `spawn` takes first. A brain that redials for a whole
    /// run starts thousands of tasks, and a stack for each took 5.7 GB.
    stacks: std.ArrayList([]align(16) u8) = .empty,
    /// The task list of every group with tasks, which `deinit` frees for a killed process.
    groups: std.ArrayList(*GroupList) = .empty,
    endpoints: std.ArrayList(Endpoint) = .empty,
    /// The process that opened each endpoint, by index.
    endpoint_owners: std.ArrayList(u32) = .empty,
    /// The handle of each endpoint, by index: a real socket that is never connected, so a
    /// direct `setsockopt` on it succeeds, as `hand.zig` sets TCP_NODELAY, and no real file
    /// takes its number while the endpoint is open.
    endpoint_fds: std.ArrayList(std.posix.fd_t) = .empty,
    /// The open endpoint of each handle.
    by_handle: std.AutoHashMapUnmanaged(std.posix.fd_t, u32) = .empty,
    channels: std.ArrayList(*Channel) = .empty,
    /// Out of 256, how often an `Io` call lets another task run first.
    preempt: u8 = 64,
    /// The most virtual milliseconds bytes written to a pipe or socket take to reach its
    /// reader, as a network's latency. Each write takes a seeded share of it.
    latency_ms: u32 = 0,
    /// The most virtual milliseconds a file call waits before it runs, as a busy disk or a
    /// descheduled process. A call that waits leaves a window in virtual time where another
    /// process's calls run, as on a real machine. Each preemption point waits a seeded share.
    stall_ms: u32 = 0,
    /// Each process's wall clock offset from virtual time, in ns, which `stepClock` moves.
    clock_offsets: std.AutoHashMapUnmanaged(u32, i96) = .empty,
    /// When each paused process runs again, in virtual ns, which `pause` sets.
    pauses: std.AutoHashMapUnmanaged(u32, i96) = .empty,
    /// The process whose `flock` calls succeed and lock nothing, as in a runtime without `flock`.
    /// 0 for none.
    unlocked: u32 = 0,
    /// Hears the path of each file that a process opens, and the first bytes of each positional
    /// write, and each sync of a directory.
    moved: ?struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, u32, Move, []const u8) void,
    } = null,
    /// Out of 256, how often a process's file read fails with `InputOutput`, and its file write
    /// or rename with `NoSpaceLeft`. 0 for none.
    file_faults: u8 = 0,
    /// The most bytes a socket opened from now on holds each way, as a kernel's send buffer does.
    socket_bytes: u32 = std.math.maxInt(u32),
    /// What `std.process.spawn` starts, or null when the world starts no process.
    program: ?Program = null,
    /// The task of each spawned process, by its id less `first_child`.
    children: std.ArrayList(Io.Future(void)) = .empty,
    /// How often each task count was found deadlocked, which `run` reports.
    deadlock: ?u32 = null,
    vtable: Io.VTable = undefined,

    /// A sim on `gpa` whose schedule and randomness come from `seed`. Call `deinit` when done.
    pub fn init(sim: *Sim, gpa: std.mem.Allocator, seed: u64) void {
        sim.* = .{
            .backing = .init_single_threaded,
            .gpa = gpa,
            .seed = seed,
            .rng = .init(seed),
            .main = .{ .state = .running, .sim = sim },
            .current = undefined,
        };
        sim.current = &sim.main;
        var vtable = sim.backing.io().vtable.*;
        // Every call the sim does not serve goes to the real `Threaded` after a preemption
        // point, so a world's file steps interleave as two processes' do.
        inline for (comptime std.meta.fieldNames(Io.VTable)) |field| @field(
            vtable,
            field,
        ) = Delegate.of(field);
        inline for (.{
            "async",               "concurrent",           "await",                 "cancel",         "groupAsync",
            "groupConcurrent",     "groupAwait",           "groupCancel",           "recancel",       "swapCancelProtection",
            "checkCancel",         "futexWait",            "futexWaitUncancelable", "futexWake",      "operate",
            "batchAwaitAsync",     "batchAwaitConcurrent", "batchCancel",           "fileClose",      "fileLock",
            "now",                 "sleep",                "random",                "randomSecure",   "netListenIp",
            "netAccept",           "netConnectIp",         "netClose",              "netShutdown",    "processSpawn",
            "netLookup",           "netBindIp",            "netListenUnix",         "netConnectUnix", "netSocketCreatePair",
            "dirOpenDir",          "dirCreateDirPathOpen", "dirCreateFile",         "dirOpenFile",    "dirClose",
            "fileWritePositional", "fileSetLength",        "fileReadPositional",    "dirRename",      "fileSync",
            "fileTryLock",         "childWait",            "childKill",
        }) |name| @field(vtable, name) = @field(Impl, name);
        sim.vtable = vtable;
    }

    pub fn deinit(sim: *Sim) void {
        std.debug.assert(sim.current == &sim.main);
        while (sim.fibers.items.len > 0) sim.destroy(sim.fibers.items[sim.fibers.items.len - 1]);
        sim.fibers.deinit(sim.gpa);
        for (sim.stacks.items) |stack| sim.gpa.free(stack);
        sim.stacks.deinit(sim.gpa);
        for (sim.groups.items) |l| {
            l.deinit(sim.gpa);
            sim.gpa.destroy(l);
        }
        sim.groups.deinit(sim.gpa);
        // What a task left open closes with the sim, as with the end of a process.
        var it = sim.handles.iterator();
        const vtable = sim.backing.io().vtable;
        while (it.next()) |h| {
            if (h.value_ptr.dir) vtable.dirClose(
                &sim.backing,
                &.{.{ .handle = h.key_ptr.* }},
            ) else vtable.fileClose(
                &sim.backing,
                &.{.{ .handle = h.key_ptr.*, .flags = .{ .nonblocking = false } }},
            );
        }
        sim.handles.deinit(sim.gpa);
        sim.ready.deinit(sim.gpa);
        sim.blocked.deinit(sim.gpa);
        for (sim.endpoints.items) |*e| if (e.* == .listener) e.listener.pending.deinit(sim.gpa);
        sim.endpoints.deinit(sim.gpa);
        sim.endpoint_owners.deinit(sim.gpa);
        var open_fds = sim.by_handle.keyIterator();
        while (open_fds.next()) |fd| closeFd(fd.*);
        sim.by_handle.deinit(sim.gpa);
        sim.endpoint_fds.deinit(sim.gpa);
        for (sim.channels.items) |c| {
            c.bytes.deinit(sim.gpa);
            sim.gpa.destroy(c);
        }
        sim.channels.deinit(sim.gpa);
        sim.children.deinit(sim.gpa);
        sim.clock_offsets.deinit(sim.gpa);
        sim.pauses.deinit(sim.gpa);
    }

    /// Stops process `process` for `ms` of virtual time, as SIGSTOP or a suspended machine does.
    /// It keeps its files, locks, and sockets, and its timers fire once it runs again. A process
    /// that pauses itself stops at its next file call. A second pause replaces the first, so a
    /// short one wakes the process.
    pub fn pause(sim: *Sim, process: u32, ms: u32) error{OutOfMemory}!void {
        std.debug.assert(process != 0);
        const until = sim.clock + @as(i96, ms) * std.time.ns_per_ms;
        const before = try sim.pauses.fetchPut(sim.gpa, process, until) orelse return;
        for (sim.blocked.items) |f| if (f.process == process and f.wake_at == before.value) {
            f.wake_at = until;
        };
    }

    /// A ready fiber of a process that is not paused, or null.
    fn takeReady(sim: *Sim) ?*Fiber {
        if (sim.ready.items.len == 0) return null;
        const first = sim.random().uintLessThan(u64, sim.ready.items.len);
        if (sim.pauses.count() == 0) return sim.ready.swapRemove(first);
        for (0..sim.ready.items.len) |k| {
            const i = (first + k) % sim.ready.items.len;
            const until = sim.pauses.get(sim.ready.items[i].process) orelse sim.clock;
            if (until <= sim.clock) return sim.ready.swapRemove(i);
        }
        return null;
    }

    /// Moves process `process`'s wall clock by `delta_ns`, forward or back. Its monotonic clocks
    /// keep virtual time.
    pub fn stepClock(sim: *Sim, process: u32, delta_ns: i96) error{OutOfMemory}!void {
        const slot = try sim.clock_offsets.getOrPut(sim.gpa, process);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += delta_ns;
    }

    /// The running task's wall clock offset from virtual time.
    fn offset(sim: *const Sim) i96 {
        return sim.clock_offsets.get(sim.current.process) orelse 0;
    }

    /// Whether this file call fails, with `file_faults`. The main task's calls never fail.
    fn fault(sim: *Sim) bool {
        if (sim.file_faults == 0 or sim.current == &sim.main) return false;
        return sim.random().int(u8) < sim.file_faults;
    }

    pub fn io(sim: *Sim) Io {
        return .{ .userdata = &sim.backing, .vtable = &sim.vtable };
    }

    fn of(userdata: ?*anyopaque) *Sim {
        const backing: *Io.Threaded = @ptrCast(@alignCast(userdata.?));
        return @alignCast(@fieldParentPtr("backing", backing));
    }

    fn random(sim: *Sim) std.Random {
        return sim.rng.random();
    }

    /// A pipe: bytes written to `out` are read from `in`, in order.
    pub fn pipe(sim: *Sim) error{OutOfMemory}!struct { in: Io.File, out: Io.File } {
        const c = try sim.channel();
        const in = try sim.endpoint(.{ .read = c });
        const out = try sim.endpoint(.{ .write = c });
        return .{
            .in = .{ .handle = in, .flags = .{ .nonblocking = false } },
            .out = .{ .handle = out, .flags = .{ .nonblocking = false } },
        };
    }

    /// Waits until the holder of the pipe end `in` reads bytes from it, or `ms` pass. The caller then
    /// runs beside the reader, before or after the reader's next call.
    pub fn awaitRead(sim: *Sim, in: Io.File, ms: u32) void {
        const c = sim.lookup(in.handle).?.read;
        std.debug.assert(sim.current != &sim.main);
        sim.block(&c.room, sim.clock + @as(i96, ms) * std.time.ns_per_ms);
    }

    /// The bytes a pipe takes at its write end `out` before a write waits.
    pub fn roomOf(sim: *Sim, out: Io.File) u32 {
        const c = sim.lookup(out.handle).?.write;
        std.debug.assert(c.bytes.items.len <= c.capacity);
        return @intCast(c.capacity - c.bytes.items.len);
    }

    /// Starts `function` as a task of simulated process `process`, as `Io.concurrent` does.
    pub fn spawnProcess(
        sim: *Sim,
        process: u32,
        function: anytype,
        args: std.meta.ArgsTuple(@TypeOf(function)),
    ) Io.ConcurrentError!Io.Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
        std.debug.assert(process != 0);
        sim.spawning = process;
        defer sim.spawning = 0;
        return sim.io().concurrent(function, args);
    }

    /// Ends process `process` as a crash does: each of its tasks stops at the `Io` call where it
    /// waits, and none of its code runs again, not even its defers. The files and directories it
    /// held close, which releases its `flock` locks as process exit does. The caller must not
    /// await or cancel the process's futures.
    pub fn killProcess(sim: *Sim, process: u32) void {
        std.debug.assert(process != 0 and sim.current.process != process);
        for ([_]*std.ArrayList(*Fiber){ &sim.ready, &sim.blocked }) |list| {
            var i: u32 = 0;
            while (i < list.items.len) {
                const f = list.items[i];
                if (f.process != process) {
                    i += 1;
                    continue;
                }
                // A group task belongs to the process that started the group, as its awaiter
                // does, so the whole group dies here and its list waits for `deinit`.
                std.debug.assert(f.state != .done);
                _ = list.swapRemove(i);
                f.state = .done;
            }
        }
        for (sim.endpoint_owners.items, 0..) |owner, i| if (owner == process and
            sim.endpoints.items[i] != .closed) Impl.closeEndpoint(sim, sim.endpoint_fds.items[i]);
        var closing: std.ArrayList(std.posix.fd_t) = .empty;
        defer closing.deinit(sim.gpa);
        var it = sim.handles.iterator();
        while (it.next()) |h| if (h.value_ptr.process == process) closing.append(
            sim.gpa,
            h.key_ptr.*,
        ) catch @panic("sim: out of memory");
        const vtable = sim.backing.io().vtable;
        for (closing.items) |handle| {
            const held = sim.handles.fetchRemove(handle).?.value;
            if (held.dir) vtable.dirClose(
                &sim.backing,
                &.{.{ .handle = handle }},
            ) else vtable.fileClose(
                &sim.backing,
                &.{.{ .handle = handle, .flags = .{ .nonblocking = false } }},
            );
        }
    }

    /// How many spawned processes still run.
    pub fn running(sim: *const Sim) u32 {
        var count: u32 = 0;
        for (sim.children.items) |child| count += @intFromBool(!finished(child));
        return count;
    }

    /// Whether the task behind `future` has returned, so an await does not wait.
    pub fn finished(future: anytype) bool {
        const f: *Fiber = @ptrCast(@alignCast(future.any_future orelse return true));
        return f.state == .done;
    }

    /// Runs until every task but the caller's waits, so a world can settle before it checks.
    pub fn settle(sim: *Sim) void {
        while (sim.ready.items.len > 0) sim.yieldNow();
    }

    /// The virtual time since the sim started.
    pub fn elapsed(sim: *const Sim) Io.Duration {
        return .{ .nanoseconds = sim.clock };
    }

    fn channel(sim: *Sim) error{OutOfMemory}!*Channel {
        const c = try sim.gpa.create(Channel);
        errdefer sim.gpa.destroy(c);
        c.* = .{};
        try sim.channels.append(sim.gpa, c);
        return c;
    }

    fn endpoint(sim: *Sim, e: Endpoint) error{OutOfMemory}!i32 {
        // macOS refuses `SOCK_CLOEXEC` in the type with EPROTONOSUPPORT, so the flag is set after.
        const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (std.posix.errno(rc) != .SUCCESS) return error.OutOfMemory;
        const fd: std.posix.fd_t = @intCast(rc);
        errdefer closeFd(fd);
        _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
        try sim.endpoint_owners.ensureUnusedCapacity(sim.gpa, 1);
        try sim.endpoint_fds.ensureUnusedCapacity(sim.gpa, 1);
        try sim.endpoints.ensureUnusedCapacity(sim.gpa, 1);
        try sim.by_handle.put(sim.gpa, fd, @intCast(sim.endpoints.items.len));
        sim.endpoint_owners.appendAssumeCapacity(
            if (sim.spawning != 0) sim.spawning else sim.current.process,
        );
        sim.endpoint_fds.appendAssumeCapacity(fd);
        sim.endpoints.appendAssumeCapacity(e);
        return fd;
    }

    fn lookup(sim: *Sim, handle: i32) ?*Endpoint {
        const i = sim.by_handle.get(handle) orelse return null;
        return &sim.endpoints.items[i];
    }

    fn destroy(sim: *Sim, f: *Fiber) void {
        _ = sim.fibers.swapRemove(std.mem.indexOfScalar(*Fiber, sim.fibers.items, f).?);
        if (f.stack.len > 0) sim.gpa.free(f.stack);
        sim.gpa.free(f.context_bytes);
        sim.gpa.free(f.result_bytes);
        sim.gpa.destroy(f);
    }

    /// Switches from the running fiber to `next`.
    fn switchTo(sim: *Sim, next: *Fiber) void {
        const prev = sim.current;
        if (prev == next) {
            next.state = .running;
            return;
        }
        sim.current = next;
        next.state = .running;
        const s: fiber.Switch = .{ .old = &prev.context, .new = &next.context };
        _ = fiber.contextSwitch(&s);
    }

    /// The running fiber gives way: another ready fiber runs, or time moves on to the next
    /// timer. The caller has already set its state and queued itself where it waits.
    fn schedule(sim: *Sim) void {
        while (true) {
            if (sim.takeReady()) |next| return sim.switchTo(next);
            // Every task waits: the earliest timer fires, or the earliest pause ends.
            var earliest: ?i96 = null;
            var paused = sim.pauses.valueIterator();
            while (paused.next()) |until| if (until.* > sim.clock) {
                earliest = if (earliest) |e| @min(e, until.*) else until.*;
            };
            for (sim.blocked.items) |f| if (f.wake_at) |at| {
                earliest = if (earliest) |e| @min(e, at) else at;
            };
            const at = earliest orelse {
                sim.deadlock = @intCast(sim.blocked.items.len);
                std.debug.panic(
                    "sim: seed {d}: every task waits and no timer is set, a deadlock of {d} " ++
                        "tasks at {d} ms",
                    .{ sim.seed, sim.blocked.items.len, @divTrunc(sim.clock, std.time.ns_per_ms) },
                );
            };
            sim.clock = @max(sim.clock, at);
            var i: u32 = 0;
            while (i < sim.blocked.items.len) {
                const f = sim.blocked.items[i];
                if (f.wake_at != null and f.wake_at.? <= sim.clock) {
                    f.timed_out = true;
                    sim.wake(f);
                } else i += 1;
            }
        }
    }

    /// Readies up to `max_waiters` tasks blocked on `ptr`. Never switches tasks, so the sim's
    /// own code calls it between steps that must not interleave.
    fn wakeAddress(sim: *Sim, ptr: *const u32, max_waiters: u32) void {
        var woken: u32 = 0;
        var i: u32 = 0;
        while (i < sim.blocked.items.len and woken < max_waiters) {
            const f = sim.blocked.items[i];
            if (f.futex == ptr) {
                f.woken = true;
                sim.wake(f);
                woken += 1;
            } else i += 1;
        }
    }

    /// Moves a blocked fiber to the ready list.
    fn wake(sim: *Sim, f: *Fiber) void {
        const i = std.mem.indexOfScalar(*Fiber, sim.blocked.items, f) orelse return;
        _ = sim.blocked.swapRemove(i);
        f.futex = null;
        f.wake_at = null;
        f.state = .ready;
        sim.ready.append(sim.gpa, f) catch @panic("sim: out of memory");
    }

    /// Blocks the running fiber until a wake, its deadline, or a cancel.
    fn block(sim: *Sim, futex: ?*const u32, wake_at: ?i96) void {
        const f = sim.current;
        f.state = .blocked;
        f.futex = futex;
        f.wake_at = wake_at;
        f.timed_out = false;
        f.woken = false;
        sim.blocked.append(sim.gpa, f) catch @panic("sim: out of memory");
        sim.schedule();
    }

    /// A preemption point for a file call: maybe another task runs first, or the call stalls.
    fn maybeStall(sim: *Sim) void {
        while (sim.pauses.get(sim.current.process)) |until| {
            if (until <= sim.clock) break;
            const protection = sim.current.protection;
            sim.current.protection = .blocked;
            defer sim.current.protection = protection;
            sim.block(null, until);
        }
        if (sim.stall_ms == 0 or sim.current == &sim.main or sim.random().int(
            u8,
        ) >= sim.preempt) return sim.maybeYield();
        const at = sim.clock + @as(
            i96,
            sim.random().uintAtMost(u32, sim.stall_ms),
        ) * std.time.ns_per_ms;
        const protection = sim.current.protection;
        sim.current.protection = .blocked;
        defer sim.current.protection = protection;
        while (sim.clock < at) sim.block(null, at);
    }

    /// A preemption point: maybe another ready fiber runs first.
    fn maybeYield(sim: *Sim) void {
        if (sim.ready.items.len == 0) return;
        if (sim.random().int(u8) >= sim.preempt) return;
        sim.yieldNow();
    }

    fn yieldNow(sim: *Sim) void {
        const f = sim.current;
        f.state = .ready;
        sim.ready.append(sim.gpa, f) catch @panic("sim: out of memory");
        sim.schedule();
    }

    /// A pending cancel of the running fiber, which the caller returns as `error.Canceled`.
    fn takeCancel(sim: *Sim) bool {
        const f = sim.current;
        if (f.protection == .blocked or f.cancel != .requested) return false;
        f.cancel = .acknowledged;
        return true;
    }

    fn requestCancel(sim: *Sim, f: *Fiber) void {
        if (f.state == .done or f.cancel != .none) return;
        f.cancel = .requested;
        // A cancelable wait ends now. An uncancelable one sees it when it next checks.
        if (f.state == .blocked and f.protection == .unblocked) sim.wake(f);
    }

    fn deadline(sim: *Sim, timeout: Io.Timeout) ?i96 {
        return switch (timeout) {
            .none => null,
            .duration => |d| sim.clock + @max(0, d.raw.nanoseconds),
            .deadline => |d| if (d.clock == .real)
                d.raw.nanoseconds - epoch_ns - sim.offset()
            else
                d.raw.nanoseconds,
        };
    }

    fn spawn(
        sim: *Sim,
        result_len: u32,
        result_align: Alignment,
        context: []const u8,
        context_align: Alignment,
    ) error{OutOfMemory}!*Fiber {
        const f = try sim.gpa.create(Fiber);
        errdefer sim.gpa.destroy(f);
        f.* = .{
            .sim = sim,
            .process = if (sim.spawning != 0) sim.spawning else sim.current.process,
        };
        // `fiberMain` returns each stack without an allocation, so room for all comes first.
        try sim.stacks.ensureUnusedCapacity(sim.gpa, sim.fibers.items.len + 1);
        f.stack = sim.stacks.pop() orelse try sim.gpa.alignedAlloc(u8, .@"16", stack_bytes);
        errdefer sim.gpa.free(f.stack);
        f.context_bytes = try sim.gpa.alignedAlloc(u8, .@"16", @max(context.len, 1));
        errdefer sim.gpa.free(f.context_bytes);
        std.debug.assert(
            context_align.compare(.lte, .@"16") and result_align.compare(.lte, .@"16"),
        );
        @memcpy(f.context_bytes[0..context.len], context);
        f.result_bytes = try sim.gpa.alignedAlloc(u8, .@"16", @max(result_len, 1));
        const top = @intFromPtr(f.stack.ptr) + f.stack.len;
        // A zero return address ends a stack trace at the fiber's first frame. Without it, the
        // unwinder that `SafeAllocator` runs on each free in Debug read past the stack on macOS,
        // faulted, and the fault handler waited on the unwinder's own lock.
        @as(*usize, @ptrFromInt(top - 8)).* = 0;
        f.context = switch (builtin.cpu.arch) {
            // As if a call pushed a return address, as `std.Io.Uring` starts a fiber.
            .x86_64 => .{ .rsp = top - 8, .rbp = @intFromPtr(f), .rip = @intFromPtr(&entry) },
            .aarch64 => .{ .sp = top, .fp = @intFromPtr(f), .pc = @intFromPtr(&entry) },
            .riscv64 => .{ .sp = top, .fp = @intFromPtr(f), .pc = @intFromPtr(&entry) },
            else => unreachable,
        };
        try sim.fibers.ensureUnusedCapacity(sim.gpa, 1);
        try sim.ready.append(sim.gpa, f);
        sim.fibers.appendAssumeCapacity(f);
        return f;
    }

    /// A new fiber's first instructions: its `Fiber` pointer is in the frame pointer, as
    /// `std.Io.Uring` passes the event loop to `mainIdle`.
    fn entry() callconv(.naked) void {
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile (
                \\ movq %%rbp, %%rdi
                \\ xor %%ebp, %%ebp
                \\ jmp %[main:P]
                :
                : [main] "X" (&fiberMain),
            ),
            .aarch64 => asm volatile (
                \\ mov x0, fp
                \\ mov fp, #0
                \\ mov lr, #0
                \\ b %[main]
                :
                : [main] "X" (&fiberMain),
            ),
            .riscv64 => asm volatile (
                \\ mv a0, fp
                \\ mv fp, zero
                \\ mv ra, zero
                \\ tail %[main]@plt
                :
                : [main] "X" (&fiberMain),
            ),
            else => unreachable,
        }
    }

    fn fiberMain(f: *Fiber) callconv(.withStackAlign(.c, 16)) noreturn {
        const sim = f.sim;
        if (f.start) |start| start(
            f.context_bytes.ptr,
            f.result_bytes.ptr,
        ) else f.group_start.?(f.context_bytes.ptr);
        f.state = .done;
        if (f.awaiter) |a| sim.wake(a);
        // A group's await wakes once its last task ends.
        if (f.group) |g| groupWake(sim, g);
        // Only a later `spawn` takes the stack, after `schedule` leaves it for good.
        sim.stacks.appendAssumeCapacity(f.stack);
        f.stack = &.{};
        sim.schedule();
        unreachable;
    }

    /// Group tasks are tracked by a list behind `group.token`, owned by the sim.
    const GroupList = std.ArrayList(*Fiber);

    fn groupList(g: *Io.Group) ?*GroupList {
        return @ptrCast(@alignCast(g.token.load(.monotonic)));
    }

    fn groupWake(sim: *Sim, g: *Io.Group) void {
        const list = groupList(g) orelse return;
        for (list.items) |t| if (t.state != .done) return;
        if (g.state != 0) {
            const waiter: *Fiber = @ptrFromInt(g.state);
            g.state = 0;
            sim.wake(waiter);
        }
    }
};

/// A fresh directory name under `/tmp` for one run of sim `name`, in `buffer`. Each run of a
/// sim binary takes its own, so the build runs a sim and its mutants at once.
pub fn scratch(io: Io, buffer: []u8, name: []const u8) []const u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bufPrint(buffer, "/tmp/zeptos-sim-{s}-{x}", .{ name, bytes }) catch unreachable;
}

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}

/// A vtable entry that yields, then calls the real `Threaded`'s entry of the same name.
const Delegate = struct {
    fn of(comptime name: []const u8) @FieldType(Io.VTable, name) {
        const F = @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn";
        const P = F.param_types;
        const R = F.return_type.?;
        const base = struct {
            fn call(userdata: ?*anyopaque) @FieldType(Io.VTable, name) {
                const sim = Sim.of(userdata);
                sim.maybeStall();
                return @field(sim.backing.io().vtable.*, name);
            }
        };
        return switch (P.len) {
            1 => &struct {
                fn f(a: P[0].?) R {
                    return base.call(a)(a);
                }
            }.f,
            2 => &struct {
                fn f(a: P[0].?, b: P[1].?) R {
                    return base.call(a)(a, b);
                }
            }.f,
            3 => &struct {
                fn f(a: P[0].?, b: P[1].?, c: P[2].?) R {
                    return base.call(a)(a, b, c);
                }
            }.f,
            4 => &struct {
                fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?) R {
                    return base.call(a)(a, b, c, d);
                }
            }.f,
            5 => &struct {
                fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?) R {
                    return base.call(a)(a, b, c, d, e);
                }
            }.f,
            6 => &struct {
                fn f(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, g: P[5].?) R {
                    return base.call(a)(a, b, c, d, e, g);
                }
            }.f,
            7 => &struct {
                fn f(
                    a: P[0].?,
                    b: P[1].?,
                    c: P[2].?,
                    d: P[3].?,
                    e: P[4].?,
                    g: P[5].?,
                    h: P[6].?,
                ) R {
                    return base.call(a)(a, b, c, d, e, g, h);
                }
            }.f,
            else => @compileError("sim: no delegate for " ++ name),
        };
    }
};

/// The vtable entries the sim serves itself. Each takes the backing `Threaded` as userdata.
const Impl = struct {
    fn async(
        userdata: ?*anyopaque,
        result: []u8,
        result_align: Alignment,
        context: []const u8,
        context_align: Alignment,
        start: *const fn (*const anyopaque, *anyopaque) void,
    ) ?*Io.AnyFuture {
        return concurrent(userdata, result.len, result_align, context, context_align, start) catch {
            start(context.ptr, result.ptr);
            return null;
        };
    }

    fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_align: Alignment,
        context: []const u8,
        context_align: Alignment,
        start: *const fn (*const anyopaque, *anyopaque) void,
    ) Io.ConcurrentError!*Io.AnyFuture {
        const sim = Sim.of(userdata);
        // A future's result is a value on a fiber's stack, far below 4 GiB.
        const f = sim.spawn(
            @intCast(result_len),
            result_align,
            context,
            context_align,
        ) catch return error.ConcurrencyUnavailable;
        f.start = start;
        // `spawning` names the process of the task just made, so a task or socket another
        // fiber makes while this one yields stays in its own process.
        const spawning = sim.spawning;
        sim.spawning = 0;
        sim.maybeYield();
        sim.spawning = spawning;
        return @ptrCast(f);
    }

    fn await(
        userdata: ?*anyopaque,
        any: *Io.AnyFuture,
        result: []u8,
        result_align: Alignment,
    ) void {
        _ = result_align;
        const sim = Sim.of(userdata);
        const f: *Fiber = @ptrCast(@alignCast(any));
        while (f.state != .done) {
            f.awaiter = sim.current;
            const protection = sim.current.protection;
            // An await is not a cancelation point.
            sim.current.protection = .blocked;
            sim.block(null, null);
            sim.current.protection = protection;
        }
        @memcpy(result, f.result_bytes[0..result.len]);
        sim.destroy(f);
    }

    fn cancel(
        userdata: ?*anyopaque,
        any: *Io.AnyFuture,
        result: []u8,
        result_align: Alignment,
    ) void {
        const sim = Sim.of(userdata);
        sim.requestCancel(@ptrCast(@alignCast(any)));
        await(userdata, any, result, result_align);
    }

    fn groupAsync(
        userdata: ?*anyopaque,
        g: *Io.Group,
        context: []const u8,
        context_align: Alignment,
        start: *const fn (*const anyopaque) void,
    ) void {
        groupConcurrent(userdata, g, context, context_align, start) catch start(context.ptr);
    }

    fn groupConcurrent(
        userdata: ?*anyopaque,
        g: *Io.Group,
        context: []const u8,
        context_align: Alignment,
        start: *const fn (*const anyopaque) void,
    ) Io.ConcurrentError!void {
        const sim = Sim.of(userdata);
        const list = Sim.groupList(g) orelse list: {
            sim.groups.ensureUnusedCapacity(sim.gpa, 1) catch return error.ConcurrencyUnavailable;
            const l = sim.gpa.create(Sim.GroupList) catch return error.ConcurrencyUnavailable;
            l.* = .empty;
            sim.groups.appendAssumeCapacity(l);
            g.token.store(l, .monotonic);
            break :list l;
        };
        list.ensureUnusedCapacity(sim.gpa, 1) catch return error.ConcurrencyUnavailable;
        const f = sim.spawn(
            0,
            .@"1",
            context,
            context_align,
        ) catch return error.ConcurrencyUnavailable;
        f.group_start = start;
        f.group = g;
        list.appendAssumeCapacity(f);
        sim.maybeYield();
    }

    fn groupAwait(userdata: ?*anyopaque, g: *Io.Group, token: *anyopaque) Io.Cancelable!void {
        const sim = Sim.of(userdata);
        const list: *Sim.GroupList = @ptrCast(@alignCast(token));
        while (true) {
            const pending = for (list.items) |t| {
                if (t.state != .done) break true;
            } else false;
            if (!pending) break;
            g.state = @intFromPtr(sim.current);
            sim.block(null, null);
            if (g.state != 0 and sim.takeCancel()) {
                // A canceled await cancels the group's tasks and still waits for them.
                for (list.items) |t| sim.requestCancel(t);
                groupCancel(userdata, g, token);
                return error.Canceled;
            }
        }
        for (list.items) |t| sim.destroy(t);
        _ = sim.groups.swapRemove(std.mem.indexOfScalar(*Sim.GroupList, sim.groups.items, list).?);
        list.deinit(sim.gpa);
        sim.gpa.destroy(list);
        g.token.store(null, .monotonic);
        g.state = 0;
    }

    fn groupCancel(userdata: ?*anyopaque, g: *Io.Group, token: *anyopaque) void {
        const sim = Sim.of(userdata);
        const list: *Sim.GroupList = @ptrCast(@alignCast(token));
        for (list.items) |t| sim.requestCancel(t);
        const protection = sim.current.protection;
        sim.current.protection = .blocked;
        defer sim.current.protection = protection;
        groupAwait(userdata, g, token) catch unreachable;
    }

    fn recancel(userdata: ?*anyopaque) void {
        const f = Sim.of(userdata).current;
        if (f.cancel == .acknowledged) f.cancel = .requested;
    }

    fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const f = Sim.of(userdata).current;
        const old = f.protection;
        f.protection = new;
        return old;
    }

    fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
        const sim = Sim.of(userdata);
        sim.maybeYield();
        if (sim.takeCancel()) return error.Canceled;
    }

    fn futexWait(
        userdata: ?*anyopaque,
        ptr: *const u32,
        expected: u32,
        timeout: Io.Timeout,
    ) Io.Cancelable!void {
        const sim = Sim.of(userdata);
        if (sim.takeCancel()) return error.Canceled;
        if (@atomicLoad(u32, ptr, .monotonic) != expected) return;
        sim.block(ptr, sim.deadline(timeout));
        // A wake that arrived before the cancel ends the wait without an error, and the cancel
        // stays pending, as on `std.Io.Threaded`. A waiter that dropped its wake would leave the
        // other waiters of a free mutex asleep.
        if (sim.current.woken) return;
        if (sim.takeCancel()) return error.Canceled;
    }

    fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const sim = Sim.of(userdata);
        if (@atomicLoad(u32, ptr, .monotonic) != expected) return;
        const protection = sim.current.protection;
        sim.current.protection = .blocked;
        defer sim.current.protection = protection;
        sim.block(ptr, null);
    }

    fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        const sim = Sim.of(userdata);
        sim.wakeAddress(ptr, max_waiters);
        sim.maybeYield();
    }

    fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        switch (op) {
            .file_read_streaming => |o| if (sim.lookup(o.file.handle)) |e| {
                const c = switch (e.*) {
                    .read => |c| c,
                    .socket => |s| s.in,
                    else => return .{ .file_read_streaming = error.NotOpenForReading },
                };
                return .{ .file_read_streaming = readChannel(
                    sim,
                    c,
                    o.data,
                ) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.EndOfStream => error.EndOfStream,
                } };
            } else if (sim.fault()) return .{ .file_read_streaming = error.InputOutput },
            .file_write_streaming => |o| if (sim.lookup(o.file.handle)) |e| {
                const c = switch (e.*) {
                    .write => |c| c,
                    .socket => |s| s.out,
                    else => return .{ .file_write_streaming = error.NotOpenForWriting },
                };
                return .{
                    .file_write_streaming = writeChannel(
                        sim,
                        c,
                        o.header,
                        o.data,
                        o.splat,
                    ) catch |err| switch (err) {
                        error.Broken => error.BrokenPipe,
                        error.Canceled => return error.Canceled,
                    },
                };
            } else {
                if (sim.fault()) return .{ .file_write_streaming = error.NoSpaceLeft };
                const result = try sim.backing.io().vtable.operate(&sim.backing, op);
                stamp(sim, o.file);
                return result;
            },
            .net_read => |o| if (sim.lookup(o.socket_handle)) |e| {
                if (e.* != .socket) return .{ .net_read = error.SocketUnconnected };
                const n = readChannel(sim, e.socket.in, o.data) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.EndOfStream => 0,
                };
                return .{ .net_read = .{ .data_len = n } };
            },
            .net_write => |o| if (sim.lookup(o.socket_handle)) |e| {
                if (e.* != .socket) return .{ .net_write = error.SocketUnconnected };
                return .{
                    .net_write = writeChannel(
                        sim,
                        e.socket.out,
                        o.header,
                        o.data,
                        o.splat,
                    ) catch |err| switch (err) {
                        error.Broken => error.ConnectionResetByPeer,
                        error.Canceled => return error.Canceled,
                    },
                };
            },
            else => {},
        }
        return sim.backing.io().vtable.operate(&sim.backing, op);
    }

    /// Stamps a file the sim changed with the virtual time, so an age read from `mtime`, as a
    /// stale lock check does, compares with `now` on one clock.
    fn stamp(sim: *Sim, file: Io.File) void {
        const t: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = epoch_ns + sim.clock } };
        sim.backing.io().vtable.fileSetTimestamps(
            &sim.backing,
            file,
            .{ .access_timestamp = t, .modify_timestamp = t },
        ) catch {};
    }

    fn fileWritePositional(
        userdata: ?*anyopaque,
        file: Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) Io.File.WritePositionalError!usize {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        if (sim.fault()) return error.NoSpaceLeft;
        const n = try sim.backing.io().vtable.fileWritePositional(
            &sim.backing,
            file,
            header,
            data,
            splat,
            offset,
        );
        stamp(sim, file);
        if (sim.moved) |m| m.call(
            m.ctx,
            sim.current.process,
            .write,
            if (header.len > 0) header[0..@min(n, header.len)] else data[0][0..@min(n, data[0].len)],
        );
        return n;
    }

    fn fileReadPositional(
        userdata: ?*anyopaque,
        file: Io.File,
        data: []const []u8,
        offset_bytes: u64,
    ) Io.File.ReadPositionalError!usize {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        if (sim.fault()) return error.InputOutput;
        return sim.backing.io().vtable.fileReadPositional(&sim.backing, file, data, offset_bytes);
    }

    fn dirRename(
        userdata: ?*anyopaque,
        old_dir: Io.Dir,
        old_sub_path: []const u8,
        new_dir: Io.Dir,
        new_sub_path: []const u8,
    ) Io.Dir.RenameError!void {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        if (sim.fault()) return error.NoSpaceLeft;
        return sim.backing.io().vtable.dirRename(
            &sim.backing,
            old_dir,
            old_sub_path,
            new_dir,
            new_sub_path,
        );
    }

    /// Reports a directory's sync, which puts the names in it on the drive.
    fn fileSync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const sim = Sim.of(userdata);
        try file.sync(sim.backing.io());
        const stat = file.stat(sim.backing.io()) catch return error.InputOutput;
        if (stat.kind != .directory) return;
        if (sim.moved) |m| m.call(m.ctx, sim.current.process, .sync, "");
    }

    fn fileSetLength(
        userdata: ?*anyopaque,
        file: Io.File,
        length: u64,
    ) Io.File.SetLengthError!void {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        try sim.backing.io().vtable.fileSetLength(&sim.backing, file, length);
        stamp(sim, file);
    }

    fn readChannel(
        sim: *Sim,
        c: *Channel,
        data: []const []u8,
    ) error{ Canceled, EndOfStream }!u64 {
        while (c.bytes.items.len == 0) {
            if (c.closed) return error.EndOfStream;
            if (sim.takeCancel()) return error.Canceled;
            sim.block(&c.seq, null);
            if (sim.takeCancel()) return error.Canceled;
        }
        // Written bytes arrive after their latency.
        while (sim.clock < c.ready_at) {
            sim.block(null, c.ready_at);
            if (sim.takeCancel()) return error.Canceled;
        }
        // A read takes a seeded share of what waits, so a reader meets every split.
        const take = 1 + sim.random().uintLessThan(u64, c.bytes.items.len);
        var n: u64 = 0;
        for (data) |buf| {
            const k = @min(buf.len, take - n);
            @memcpy(buf[0..k], c.bytes.items[n..][0..k]);
            n += k;
            if (n == take) break;
        }
        std.debug.assert(n <= take);
        c.bytes.replaceRangeAssumeCapacity(0, n, &.{});
        c.room +%= 1;
        sim.wakeAddress(&c.room, std.math.maxInt(u32));
        return n;
    }

    fn dataBytes(data: []const []const u8, splat: u64) u64 {
        var n: u64 = 0;
        for (data, 0..) |d, i| n += d.len * if (i == data.len - 1) splat else 1;
        return n;
    }

    fn writeChannel(
        sim: *Sim,
        c: *Channel,
        header: []const u8,
        data: []const []const u8,
        splat: u64,
    ) error{ Broken, Canceled }!u64 {
        // A write with a bound can block, so it ends on a cancel before its first byte.
        if (c.capacity < std.math.maxInt(u32) and sim.takeCancel()) return error.Canceled;
        const length = header.len + dataBytes(data, splat);
        const least = if (length <= c.atomic) @max(length, 1) else 1;
        while (c.bytes.items.len + least > c.capacity) {
            if (c.gone or c.closed) return error.Broken;
            if (sim.takeCancel()) return error.Canceled;
            sim.block(&c.room, null);
            if (sim.takeCancel()) return error.Canceled;
        }
        if (c.gone or c.closed) return error.Broken;
        const left = c.capacity - c.bytes.items.len;
        if (length > left) {
            // A pipe takes what fits, and the writer comes back with the rest.
            const first = if (header.len > 0) header else for (data) |d| {
                if (d.len > 0) break d;
            } else unreachable;
            const n = @min(left, first.len);
            return writeChannel(sim, c, first[0..n], &.{""}, 1);
        }
        var n: u64 = 0;
        c.bytes.appendSlice(sim.gpa, header) catch @panic("sim: out of memory");
        n += header.len;
        for (data, 0..) |d, i| {
            const times = if (i == data.len - 1) splat else 1;
            for (0..times) |_| c.bytes.appendSlice(sim.gpa, d) catch @panic("sim: out of memory");
            n += d.len * times;
        }
        if (sim.latency_ms > 0) c.ready_at = @max(
            c.ready_at,
            sim.clock + @as(i96, sim.random().uintAtMost(u32, sim.latency_ms)) * std.time.ns_per_ms,
        );
        c.seq +%= 1;
        sim.wakeAddress(&c.seq, std.math.maxInt(u32));
        return n;
    }

    fn closeEndpoint(sim: *Sim, handle: i32) void {
        const e = sim.lookup(handle).?;
        switch (e.*) {
            .read => |c| {
                c.gone = true;
                c.room +%= 1;
                sim.wakeAddress(&c.room, std.math.maxInt(u32));
            },
            .write => |c| {
                c.closed = true;
                c.seq +%= 1;
                sim.wakeAddress(&c.seq, std.math.maxInt(u32));
            },
            .socket => |s| {
                s.in.gone = true;
                s.out.closed = true;
                s.out.seq +%= 1;
                sim.wakeAddress(&s.out.seq, std.math.maxInt(u32));
                // The peer may block on a full buffer that no one reads now.
                s.in.room +%= 1;
                sim.wakeAddress(&s.in.room, std.math.maxInt(u32));
            },
            .listener => |*l| l.pending.deinit(sim.gpa),
            .closed => {},
        }
        e.* = .closed;
        _ = sim.by_handle.remove(handle);
        closeFd(handle);
    }

    fn fileClose(userdata: ?*anyopaque, files: []const Io.File) void {
        const sim = Sim.of(userdata);
        for (files) |file| {
            if (sim.lookup(file.handle) != null) {
                closeEndpoint(sim, file.handle);
                continue;
            }
            _ = sim.handles.remove(file.handle);
            sim.backing.io().vtable.fileClose(&sim.backing, &.{file});
        }
    }

    fn dirClose(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
        const sim = Sim.of(userdata);
        for (dirs) |dir| _ = sim.handles.remove(dir.handle);
        sim.backing.io().vtable.dirClose(&sim.backing, dirs);
    }

    fn held(sim: *Sim, handle: std.posix.fd_t, dir: bool) void {
        sim.handles.put(
            sim.gpa,
            handle,
            .{ .process = sim.current.process, .dir = dir },
        ) catch @panic("sim: out of memory");
    }

    fn dirOpenDir(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        options: Io.Dir.OpenOptions,
    ) Io.Dir.OpenError!Io.Dir {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        const opened = try sim.backing.io().vtable.dirOpenDir(&sim.backing, dir, path, options);
        held(sim, opened.handle, true);
        return opened;
    }

    fn dirCreateDirPathOpen(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        permissions: Io.Dir.Permissions,
        options: Io.Dir.OpenOptions,
    ) Io.Dir.CreateDirPathOpenError!Io.Dir {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        const opened = try sim.backing.io().vtable.dirCreateDirPathOpen(
            &sim.backing,
            dir,
            path,
            permissions,
            options,
        );
        held(sim, opened.handle, true);
        return opened;
    }

    fn dirCreateFile(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        options: Io.Dir.CreateFileOptions,
    ) Io.File.OpenError!Io.File {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        const opened = try sim.backing.io().vtable.dirCreateFile(&sim.backing, dir, path, options);
        held(sim, opened.handle, false);
        stamp(sim, opened);
        return opened;
    }

    fn dirOpenFile(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        options: Io.Dir.OpenFileOptions,
    ) Io.File.OpenError!Io.File {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        const opened = try sim.backing.io().vtable.dirOpenFile(&sim.backing, dir, path, options);
        held(sim, opened.handle, false);
        if (sim.moved) |m| m.call(m.ctx, sim.current.process, .open, path);
        return opened;
    }

    /// `flock` blocks the thread, which would stop every task, so the sim retries the
    /// non-blocking lock and lets other tasks run between tries.
    fn fileTryLock(
        userdata: ?*anyopaque,
        file: Io.File,
        lock: Io.File.Lock,
    ) Io.File.LockError!bool {
        const sim = Sim.of(userdata);
        sim.maybeStall();
        if (sim.unlocked != 0 and sim.current.process == sim.unlocked) return true;
        return sim.backing.io().vtable.fileTryLock(&sim.backing, file, lock);
    }

    fn fileLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!void {
        const sim = Sim.of(userdata);
        while (!try sim.backing.io().vtable.fileTryLock(&sim.backing, file, lock)) {
            if (sim.takeCancel()) return error.Canceled;
            sim.block(null, sim.clock + std.time.ns_per_ms);
        }
    }

    fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        const sim = Sim.of(userdata);
        return .{
            .nanoseconds = if (clock == .real) epoch_ns + sim.clock + sim.offset() else sim.clock,
        };
    }

    fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const sim = Sim.of(userdata);
        if (sim.takeCancel()) return error.Canceled;
        const at = sim.deadline(timeout) orelse {
            sim.block(null, null);
            if (sim.takeCancel()) return error.Canceled;
            return;
        };
        while (sim.clock < at) {
            sim.block(null, at);
            if (sim.takeCancel()) return error.Canceled;
        }
    }

    fn random(userdata: ?*anyopaque, buffer: []u8) void {
        Sim.of(userdata).random().bytes(buffer);
    }

    fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        Sim.of(userdata).random().bytes(buffer);
    }

    fn netListenIp(
        userdata: ?*anyopaque,
        address: *const Io.net.IpAddress,
        options: Io.net.IpAddress.ListenOptions,
    ) Io.net.IpAddress.ListenError!Io.net.Socket {
        _ = options;
        const sim = Sim.of(userdata);
        var port = address.getPort();
        if (port == 0) port = @intCast(40_000 + sim.endpoints.items.len);
        var bound = address.*;
        bound.setPort(port);
        const signal = sim.channel() catch return error.SystemResources;
        const handle = sim.endpoint(
            .{ .listener = .{ .port = port, .signal = signal } },
        ) catch return error.SystemResources;
        return .{ .handle = handle, .address = bound };
    }

    fn netAccept(
        userdata: ?*anyopaque,
        server: Io.net.Socket.Handle,
        options: Io.net.Server.AcceptOptions,
    ) Io.net.Server.AcceptError!Io.net.Socket {
        _ = options;
        const sim = Sim.of(userdata);
        while (true) {
            const e = sim.lookup(server) orelse return error.SocketNotListening;
            if (e.* != .listener) return error.SocketNotListening;
            if (e.listener.pending.items.len > 0) {
                const handle = e.listener.pending.orderedRemove(0);
                return .{ .handle = handle, .address = .{ .ip4 = .loopback(e.listener.port) } };
            }
            if (sim.takeCancel()) return error.Canceled;
            sim.block(&e.listener.signal.seq, null);
            if (sim.takeCancel()) return error.Canceled;
        }
    }

    fn netConnectIp(
        userdata: ?*anyopaque,
        address: *const Io.net.IpAddress,
        options: Io.net.IpAddress.ConnectOptions,
    ) Io.net.IpAddress.ConnectError!Io.net.Socket {
        _ = options;
        const sim = Sim.of(userdata);
        sim.maybeYield();
        const port = address.getPort();
        for (sim.endpoints.items, 0..) |*e, i| if (e.* == .listener and e.listener.port == port) {
            const up = sim.channel() catch return error.SystemResources;
            const down = sim.channel() catch return error.SystemResources;
            up.capacity = sim.socket_bytes;
            down.capacity = sim.socket_bytes;
            const client = sim.endpoint(
                .{ .socket = .{ .in = down, .out = up } },
            ) catch return error.SystemResources;
            const server = sim.endpoint(
                .{ .socket = .{ .in = up, .out = down } },
            ) catch return error.SystemResources;
            // The accepted end belongs to the listener's process.
            sim.endpoint_owners.items[sim.by_handle.get(server).?] = sim.endpoint_owners.items[i];
            // `endpoint` may have moved the list.
            const listener = &sim.endpoints.items[i].listener;
            listener.pending.append(sim.gpa, server) catch return error.SystemResources;
            listener.signal.seq +%= 1;
            sim.wakeAddress(&listener.signal.seq, std.math.maxInt(u32));
            return .{ .handle = client, .address = address.* };
        };
        return error.ConnectionRefused;
    }

    fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const sim = Sim.of(userdata);
        for (sockets) |s| {
            if (sim.lookup(s.handle) != null) closeEndpoint(
                sim,
                s.handle,
            ) else sim.backing.io().vtable.netClose(&sim.backing, &.{s});
        }
    }

    fn netShutdown(
        userdata: ?*anyopaque,
        handle: Io.net.Socket.Handle,
        how: Io.net.ShutdownHow,
    ) Io.net.ShutdownError!void {
        const sim = Sim.of(userdata);
        const e = sim.lookup(
            handle,
        ) orelse return sim.backing.io().vtable.netShutdown(&sim.backing, handle, how);
        if (e.* != .socket) return;
        if (how != .send) {
            e.socket.in.gone = true;
            // A read blocked on this socket ends, as `shutdown` ends it on a real one.
            e.socket.in.closed = true;
            e.socket.in.seq +%= 1;
            sim.wakeAddress(&e.socket.in.seq, std.math.maxInt(u32));
        }
        if (how != .recv) {
            e.socket.out.closed = true;
            e.socket.out.seq +%= 1;
            sim.wakeAddress(&e.socket.out.seq, std.math.maxInt(u32));
        }
    }

    fn unsupported(comptime name: []const u8) noreturn {
        @panic("sim: " ++ name ++ " is not served by the sim's Io");
    }

    fn batchAwaitAsync(_: ?*anyopaque, _: *Io.Batch) Io.Cancelable!void {
        unsupported("batchAwaitAsync");
    }
    fn batchAwaitConcurrent(
        _: ?*anyopaque,
        _: *Io.Batch,
        _: Io.Timeout,
    ) Io.Batch.AwaitConcurrentError!void {
        unsupported("batchAwaitConcurrent");
    }
    fn batchCancel(_: ?*anyopaque, _: *Io.Batch) void {
        unsupported("batchCancel");
    }
    /// Starts `program` as a process of its own, with a pipe for its stdin and its stdout.
    fn processSpawn(
        userdata: ?*anyopaque,
        options: std.process.SpawnOptions,
    ) std.process.SpawnError!std.process.Child {
        const sim = Sim.of(userdata);
        const program = sim.program orelse unsupported("processSpawn");
        std.debug.assert(options.stdin == .pipe and options.stdout == .pipe);
        try sim.children.ensureUnusedCapacity(sim.gpa, 1);
        const process: u32 = @intCast(first_child + sim.children.items.len);
        var channels: [2]*Channel = undefined;
        for (&channels) |*c| {
            c.* = try sim.channel();
            c.*.capacity = program.pipe_bytes;
            c.*.atomic = @min(pipe_atomic_bytes, program.pipe_bytes);
        }
        const stdin = try sim.endpoint(.{ .write = channels[0] });
        const stdout = try sim.endpoint(.{ .read = channels[1] });
        sim.spawning = process;
        defer sim.spawning = 0;
        const child_in = try sim.endpoint(.{ .read = channels[0] });
        const child_out = try sim.endpoint(.{ .write = channels[1] });
        const main = sim.io().concurrent(
            childMain,
            .{ sim, program, options.argv, pipeEnd(child_in), pipeEnd(child_out) },
        ) catch return error.SystemResources;
        sim.children.appendAssumeCapacity(main);
        return .{
            .id = @intCast(process),
            .thread_handle = {},
            .stdin = pipeEnd(stdin),
            .stdout = pipeEnd(stdout),
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
    }

    fn pipeEnd(handle: std.posix.fd_t) Io.File {
        return .{ .handle = handle, .flags = .{ .nonblocking = false } };
    }

    /// Runs the program, then closes its pipes as the end of a process does.
    fn childMain(
        sim: *Sim,
        program: Program,
        argv: []const []const u8,
        stdin: Io.File,
        stdout: Io.File,
    ) void {
        program.run(program.ctx, sim.io(), argv, stdin, stdout);
        for ([_]Io.File{ stdin, stdout }) |f| {
            if (sim.lookup(f.handle) != null) closeEndpoint(sim, f.handle);
        }
    }

    /// The task of `child`, which must be running or unreaped.
    fn childTask(sim: *Sim, child: *const std.process.Child) Io.Future(void) {
        const id: u32 = @intCast(child.id.?);
        std.debug.assert(id >= first_child);
        return sim.children.items[id - first_child];
    }

    /// Closes the parent's pipe ends and forgets the process, as `Threaded` does when a wait or a
    /// kill returns, canceled or not.
    fn reap(sim: *Sim, child: *std.process.Child) void {
        for ([_]*?Io.File{ &child.stdin, &child.stdout }) |end| {
            if (end.*) |f| closeEndpoint(sim, f.handle);
            end.* = null;
        }
        child.id = null;
    }

    fn childWait(
        userdata: ?*anyopaque,
        child: *std.process.Child,
    ) std.process.Child.WaitError!std.process.Child.Term {
        const sim = Sim.of(userdata);
        defer reap(sim, child);
        const main = childTask(sim, child);
        while (!Sim.finished(main)) {
            if (sim.takeCancel()) return error.Canceled;
            // Nothing wakes a waiter when a process ends, so it looks again each millisecond.
            sim.block(null, sim.clock + std.time.ns_per_ms);
            if (sim.takeCancel()) return error.Canceled;
        }
        return .{ .exited = 0 };
    }

    fn childKill(userdata: ?*anyopaque, child: *std.process.Child) void {
        const sim = Sim.of(userdata);
        if (!Sim.finished(childTask(sim, child))) sim.killProcess(@intCast(child.id.?));
        reap(sim, child);
    }
    /// Only IP literals and `localhost` resolve, so no lookup leaves the sim.
    fn netLookup(
        userdata: ?*anyopaque,
        host: Io.net.HostName,
        resolved: *Io.Queue(Io.net.HostName.LookupResult),
        options: Io.net.HostName.LookupOptions,
    ) Io.net.HostName.LookupError!void {
        const io = Sim.of(userdata).io();
        defer resolved.close(io);
        const address: Io.net.IpAddress = if (std.mem.eql(u8, host.bytes, "localhost"))
            .{ .ip4 = .loopback(options.port) }
        else
            Io.net.IpAddress.parse(host.bytes, options.port) catch return error.UnknownHostName;
        resolved.putOne(io, .{ .address = address }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }
    fn netBindIp(
        _: ?*anyopaque,
        _: *const Io.net.IpAddress,
        _: Io.net.IpAddress.BindOptions,
    ) Io.net.IpAddress.BindError!Io.net.Socket {
        unsupported("netBindIp");
    }
    fn netListenUnix(
        _: ?*anyopaque,
        _: *const Io.net.UnixAddress,
        _: Io.net.UnixAddress.ListenOptions,
    ) Io.net.UnixAddress.ListenError!Io.net.Socket.Handle {
        unsupported("netListenUnix");
    }
    fn netConnectUnix(
        _: ?*anyopaque,
        _: *const Io.net.UnixAddress,
    ) Io.net.UnixAddress.ConnectError!Io.net.Socket.Handle {
        unsupported("netConnectUnix");
    }
    fn netSocketCreatePair(
        _: ?*anyopaque,
        _: Io.net.Socket.CreatePairOptions,
    ) Io.net.Socket.CreatePairError![2]Io.net.Socket {
        unsupported("netSocketCreatePair");
    }
};

test "tasks interleave by seed, a mutex and a condition hand off work, and time is virtual" {
    // Two producers push their ids under a mutex and signal a consumer, which sleeps 30 s of
    // virtual time between takes. The order differs between seeds and repeats for one seed.
    const Run = struct {
        fn order(seed: u64) ![6]u8 {
            var sim: Sim = undefined;
            sim.init(std.testing.allocator, seed);
            defer sim.deinit();
            const io = sim.io();
            const Shared = struct {
                mutex: Io.Mutex = .init,
                cond: Io.Condition = .init,
                items: [6]u8 = undefined,
                len: u8 = 0,
                fn produce(s: *@This(), io_: Io, id: u8) void {
                    for (0..3) |_| {
                        s.mutex.lockUncancelable(io_);
                        s.items[s.len] = id;
                        s.len += 1;
                        s.cond.signal(io_);
                        s.mutex.unlock(io_);
                        io_.sleep(.fromMilliseconds(10), .awake) catch {};
                    }
                }
            };
            var shared: Shared = .{};
            var group: Io.Group = .init;
            group.concurrent(io, Shared.produce, .{ &shared, io, 'a' }) catch unreachable;
            group.concurrent(io, Shared.produce, .{ &shared, io, 'b' }) catch unreachable;
            shared.mutex.lockUncancelable(io);
            while (shared.len < 6) shared.cond.waitUncancelable(io, &shared.mutex);
            shared.mutex.unlock(io);
            try io.sleep(.fromSeconds(30), .awake);
            try group.await(io);
            try std.testing.expect(sim.elapsed().nanoseconds >= 30 * std.time.ns_per_s);
            return shared.items;
        }
    };
    const first = try Run.order(1);
    try std.testing.expectEqualSlices(u8, &first, &(try Run.order(1)));
    var differs = false;
    for (2..40) |seed| differs = differs or !std.mem.eql(u8, &first, &(try Run.order(seed)));
    try std.testing.expect(differs);
}

test "a cancel after an unlock woke its waiter leaves the mutex to the next waiter" {
    // Both tasks wait for the mutex, the unlock wakes one of them, and the cancel reaches that
    // one before it runs. `preempt` is 0, so no other order exists. A waiter that returned
    // `error.Canceled` there lost the wake, and the other waited forever.
    const Waiter = struct {
        fn hold(mutex: *Io.Mutex, io: Io, held: *u32) void {
            mutex.lock(io) catch return;
            defer mutex.unlock(io);
            held.* += 1;
        }
    };
    var sim: Sim = undefined;
    sim.init(std.testing.allocator, 1);
    defer sim.deinit();
    sim.preempt = 0;
    const io = sim.io();
    var mutex: Io.Mutex = .init;
    var held: u32 = 0;
    mutex.lockUncancelable(io);
    var first = try io.concurrent(Waiter.hold, .{ &mutex, io, &held });
    try io.sleep(.fromMilliseconds(1), .awake);
    var second = try io.concurrent(Waiter.hold, .{ &mutex, io, &held });
    try io.sleep(.fromMilliseconds(1), .awake);
    mutex.unlock(io);
    first.cancel(io);
    second.await(io);
    try std.testing.expectEqual(2, held);
    try std.testing.expect(mutex.tryLock());
}

test "a pipe carries bytes in order at seeded splits, ends at close, and a cancel ends a read" {
    var sim: Sim = undefined;
    sim.init(std.testing.allocator, 7);
    defer sim.deinit();
    const io = sim.io();
    const p = try sim.pipe();
    const Reader = struct {
        fn all(in: Io.File, io_: Io, out: *std.ArrayList(u8)) !void {
            var buf: [5]u8 = undefined;
            while (true) {
                var bufs = [_][]u8{&buf};
                const n = in.readStreaming(io_, &bufs) catch |err| switch (err) {
                    error.EndOfStream => return,
                    else => return err,
                };
                try out.appendSlice(std.testing.allocator, buf[0..n]);
            }
        }
        fn forever(in: Io.File, io_: Io) Io.Cancelable!void {
            var buf: [1]u8 = undefined;
            var bufs = [_][]u8{&buf};
            _ = in.readStreaming(io_, &bufs) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    var reader = try io.concurrent(Reader.all, .{ p.in, io, &got });
    try p.out.writeStreamingAll(io, "hello, ");
    try p.out.writeStreamingAll(io, "world");
    p.out.close(io);
    try reader.await(io);
    try std.testing.expectEqualStrings("hello, world", got.items);
    const q = try sim.pipe();
    var stuck = try io.concurrent(Reader.forever, .{ q.in, io });
    try std.testing.expectError(error.Canceled, stuck.cancel(io));
}
