//! Code Mode cells in a Zembed sandbox, the only cell runtime of `zeptos` and the Zig SDK. `default`
//! builds a sandbox with JavaScript, files under `/workspace`, a shell, and Python for each
//! engine's cells at their first operation, from the host's runtime image if it has one, and
//! answers the engine's cell operations (`bindings/zig/host/cell.zig`), on cells that `Runtime.js.spawn`
//! starts with manual timers, since the engine times them. Each `Cell.next` runs the sandbox's
//! timers and returns with only the engine's calls pending, so one pass is one report. A waiting
//! cell's snapshot is Zembed's, and a thaw restores it, so a resumed session runs no call again.
//! A cell whose waits carry snapshots runs deterministic, and each snapshot pass adds the answers
//! `Cell.takeAnswers` moved out (`"answers"`), with the cell's seed and start time on its first
//! (`"deterministic"`). A thaw that carries the source and the answers replays the cell with
//! its original run ID when the snapshot does not restore or is missing.
//! `bindings/ts/src/internal/Cell.ts` writes the same reports from the TypeScript sandbox.
//! A sandbox with `plugin.Sandbox.files` mounts them read-only at `/workspace` (`Seeded`), as
//! the TypeScript sandbox does. Unlike TypeScript, the Zig SDK refuses more than
//! `plugin.Sandbox.max_files` files and a path named twice, which a slice can hold.
//! Checked against Zembed `6818f0cd` (`bindings/zig/sdk/root.zig`, `Checkpoint.compatible` and `nameRun`).
const std = @import("std");
const core = @import("core");
const host = @import("host");
const zembed = @import("zembed");
const Fs = zembed.Runtime.Filesystem;
const Changes = zembed.Runtime.Files.Changes;

/// Zembed's runtime images, built on the realm and library this sandbox links, so an image from
/// `images.build` passes the sandbox's check. A host passes one as `plugin.Sandbox.image`.
pub const images = zembed.images;

/// The cell runtime that builds a sandbox for each engine's cells, whose cells take the image
/// and the limits of `Cells`.
pub const default: host.cell.Cells.Runtime = .{
    .ctx = null,
    .open = open,
    .run = run,
    .cancel = cancel,
    .close = close,
};

/// The largest snapshot a waiting cell reports, as zembed's `Cell.max_snapshot_bytes`.
const max_snapshot_bytes = 8 << 20;

/// The read-only mount whose edits a delegated command takes as its base and returns as its
/// changes. The cells start in it.
const mount = "/workspace";

/// The calls the sandbox cannot run, which go to a workspace with the mount's base
/// (`src/workspace/delegate`). Zembed yields `py.command` only for a script `py.spawn`
/// starts, and a Code Mode cell runs `tools.py.exec`, which never yields, so only
/// `sh.command` reaches here.
fn delegated(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "sh.command");
}

/// An empty backend at revision "0" under `mount`: every file lives in the overlay, so a
/// checkpoint carries it.
const empty: Fs.Backend = .{
    .read = emptyRead,
    .list = emptyList,
    .stat = emptyStat,
    .version = emptyVersion,
};

fn emptyRead(_: ?*anyopaque, _: []const u8, _: *std.Io.Writer) Fs.Failure!void {
    return error.NotFound;
}

fn emptyList(
    _: ?*anyopaque,
    path: []const u8,
    _: *Fs.Entries,
) Fs.Failure!void {
    if (!std.mem.eql(u8, path, "/")) return error.NotFound;
}

fn emptyStat(_: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
    if (!std.mem.eql(u8, path, "/")) return error.NotFound;
    return .{ .kind = .directory };
}

fn emptyVersion(_: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
    out.writeAll("0") catch return error.Storage;
}

const File = host.cell.Cells.File;

/// The indices of `files` in byte order of their paths, in `gpa`, which the caller frees.
fn sorted(gpa: std.mem.Allocator, files: []const File) error{OutOfMemory}![]u32 {
    std.debug.assert(files.len <= std.math.maxInt(u32));
    const order = try gpa.alloc(u32, files.len);
    for (order, 0..) |*index, i| index.* = @intCast(i);
    std.sort.pdq(u32, order, files, struct {
        fn less(context: []const File, a: u32, b: u32) bool {
            return std.mem.order(u8, context[a].path, context[b].path) == .lt;
        }
    }.less);
    std.debug.assert(order.len == files.len);
    return order;
}

/// Whether `path` is an absolute path under `mount` with no empty, `.`, or `..` part.
fn wellFormed(path: []const u8) bool {
    std.debug.assert(mount[0] == '/');
    if (!std.mem.startsWith(u8, path, mount ++ "/")) return false;
    var parts = std.mem.splitScalar(u8, path[mount.len + 1 ..], '/');
    while (parts.next()) |part| {
        const dots = std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..");
        if (part.len == 0 or dots) return false;
    }
    return true;
}

/// Whether `path` lies below the directory `dir`, as `dir/...`.
fn below(path: []const u8, dir: []const u8) bool {
    std.debug.assert(dir.len > 0);
    std.debug.assert(dir[dir.len - 1] != '/');
    return path.len > dir.len + 1 and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// The TypeScript declaration of the sandbox every cell runs in: `tools.js`, `tools.py`,
/// `tools.sh`, and `tools.fs`, from Zembed's shared renderer, byte for byte what TypeScript's
/// `sandbox.declarations()` returns. The session sends it as `sandbox_tools`, so a model
/// without a workspace learns the sandbox's tools. The caller owns the bytes.
pub fn declaration(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = zembed.declarations.write(arena.allocator(), .{
        .js = true,
        .py = true,
        .sh = true,
        .fs = true,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Only a custom tool's schema can be invalid, and this grants none.
        error.InvalidSchema => unreachable,
    };
    std.debug.assert(text.len > 0);
    std.debug.assert(std.mem.startsWith(u8, text, "declare const tools: {"));
    return gpa.dupe(u8, text);
}

/// The first path of `files` in byte order that the sandbox cannot hold, or null: one that is
/// not well formed, one named before, or one below a path seeded as a file. This is the path
/// `bindings/ts/src/internal/Cell.ts` names, as its walk in the same order finds it. A path
/// named twice is Zig's own refusal, since a TypeScript record holds each key once.
pub fn refused(gpa: std.mem.Allocator, files: []const File) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(files.len <= std.math.maxInt(u32));
    const order = try sorted(gpa, files);
    defer gpa.free(order);
    for (order, 0..) |index, i| {
        const path = files[index].path;
        if (!wellFormed(path)) return path;
        // A file sorts before every path below it, so only an earlier path conflicts.
        for (order[0..i]) |earlier| {
            const file = files[earlier].path;
            if (std.mem.eql(u8, file, path) or below(path, file)) return path;
        }
    }
    std.debug.assert(order.len == files.len);
    return null;
}

/// A read-only backend under `mount` that serves the seeded files at their paths below it,
/// whose directories their paths imply, as `bindings/ts/src/internal/Cell.ts` serves them.
/// Every stat reports mtime 0, so a replay lists the same. Its revision is the lowercase hex
/// SHA-256 of each file in path order: the path, a zero byte, the length in decimal, a zero
/// byte, the bytes. `refused` passed the files.
const Seeded = struct {
    files: []const File,
    /// The indices of `files` in byte order of their paths, so the files below one directory
    /// lie in one run.
    order: []u32,
    version: [64]u8,

    fn backend(self: *Seeded) Fs.Backend {
        std.debug.assert(self.files.len > 0);
        std.debug.assert(self.order.len == self.files.len);
        return .{
            .context = self,
            .read = seededRead,
            .list = seededList,
            .stat = seededStat,
            .version = seededVersion,
        };
    }

    /// The seeded file at mount-relative `path`, or null.
    fn file(self: *const Seeded, path: []const u8) ?File {
        std.debug.assert(path.len > 0);
        std.debug.assert(path[0] == '/');
        for (self.files) |f| if (std.mem.eql(u8, f.path[mount.len..], path)) return f;
        return null;
    }

    /// Whether mount-relative `path` is the root or a directory some seeded file lies below.
    fn directory(self: *const Seeded, path: []const u8) bool {
        std.debug.assert(path.len > 0);
        std.debug.assert(path[0] == '/');
        if (std.mem.eql(u8, path, "/")) return true;
        for (self.files) |f| if (below(f.path[mount.len..], path)) return true;
        return false;
    }
};

fn openSeeded(gpa: std.mem.Allocator, files: []const File) error{OutOfMemory}!*Seeded {
    std.debug.assert(files.len > 0);
    const seeded = try gpa.create(Seeded);
    errdefer gpa.destroy(seeded);
    const order = try sorted(gpa, files);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (order) |index| {
        var length: [20]u8 = undefined;
        hash.update(files[index].path);
        hash.update(&.{0});
        hash.update(std.fmt.bufPrint(&length, "{d}", .{files[index].data.len}) catch unreachable);
        hash.update(&.{0});
        hash.update(files[index].data);
    }
    seeded.* = .{
        .files = files,
        .order = order,
        .version = std.fmt.bytesToHex(hash.finalResult(), .lower),
    };
    std.debug.assert(seeded.order.len == files.len);
    return seeded;
}

fn seededRead(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Fs.Failure!void {
    const seeded: *Seeded = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(seeded.files.len > 0);
    const f = seeded.file(path) orelse return error.NotFound;
    out.writeAll(f.data) catch return error.Storage;
}

fn seededList(ctx: ?*anyopaque, path: []const u8, entries: *Fs.Entries) Fs.Failure!void {
    const seeded: *Seeded = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(seeded.files.len > 0);
    if (!seeded.directory(path)) return error.NotFound;
    const dir = if (std.mem.eql(u8, path, "/")) "" else path;
    // Paths with one prefix lie in one run of the order, so a child repeats only in a row.
    var last: []const u8 = "";
    for (seeded.order) |index| {
        const relative = seeded.files[index].path[mount.len..];
        if (!std.mem.startsWith(u8, relative, dir) or relative.len <= dir.len + 1) continue;
        if (relative[dir.len] != '/') continue;
        const rest = relative[dir.len + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, '/');
        const name = rest[0 .. end orelse rest.len];
        if (std.mem.eql(u8, name, last)) continue;
        try entries.add(name, if (end == null) .file else .directory);
        last = name;
    }
}

fn seededStat(ctx: ?*anyopaque, path: []const u8) Fs.Failure!Fs.Stat {
    const seeded: *Seeded = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(seeded.files.len > 0);
    if (seeded.file(path)) |f| return .{ .kind = .file, .size = f.data.len, .mtime = 0 };
    if (seeded.directory(path)) return .{ .kind = .directory, .mtime = 0 };
    return error.NotFound;
}

fn seededVersion(ctx: ?*anyopaque, out: *std.Io.Writer) Fs.Failure!void {
    const seeded: *Seeded = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(seeded.files.len > 0);
    out.writeAll(&seeded.version) catch return error.Storage;
}

/// One engine's running cells, by the id the engine gives them, and the sandbox they run in.
const State = struct {
    gpa: std.mem.Allocator,
    /// The clock that starts a deterministic cell, moves it at each answer, and that `Date` reads. A
    /// second clock would run behind the start, and a loop that waits for a time would never end.
    io: std.Io,
    sandbox: *zembed.Runtime,
    cells: std.ArrayList(*Running) = .empty,
    /// The backend's state when the sandbox starts with files, else null for `empty`.
    seeded: ?*Seeded = null,
};

fn wallMs(ctx: ?*anyopaque) f64 {
    const state: *const State = @ptrCast(@alignCast(ctx.?));
    return @floatFromInt(std.Io.Clock.real.now(state.io).toMilliseconds());
}

fn monotonicMs(ctx: ?*anyopaque) f64 {
    const state: *const State = @ptrCast(@alignCast(ctx.?));
    const ns: f64 = @floatFromInt(std.Io.Clock.awake.now(state.io).nanoseconds);
    return ns / std.time.ns_per_ms;
}

/// A running cell, the op that last drove it, and how many outputs its reports carried. The
/// cell's result holds every output, so its end reports only those no pass did. The result's
/// stores repeat the last value of each key, which the engine takes as is.
const Running = struct {
    id: []u8,
    cell: zembed.Cell,
    op: u64,
    reported: u32 = 0,
    /// The cell records its answers, which each snapshot pass reports.
    deterministic: bool = false,
    /// The seed and start time of a fresh deterministic cell, which its first report carries
    /// once, or null.
    started: ?Started = null,
};

/// A deterministic cell's seed and start time in Unix milliseconds, as the engine journals them.
const Started = struct {
    seed: core.json.Uint(u64),
    started_at: core.json.Uint(u64),
    run_id: ?core.json.String = null,
};

/// One answer as a report and a replay write it: a tool call or a timer, then its value or its
/// message, then the clock it moved the cell to. A run of clock reads holds only `clock`, each
/// pair a reading in Unix milliseconds and the number of reads that returned it.
const Answer = struct {
    id: core.json.Uint(u32) = .{ .value = 0 },
    clock: []const []const core.json.Uint(u64) = &.{},
    tool: ?core.json.String = null,
    input: core.json.Raw = .{},
    omitted: bool = false,
    timer: ?core.json.Uint(u32) = null,
    value: core.json.Raw = .{},
    message: ?core.json.String = null,
    now: ?core.json.Uint(u64) = null,
};

/// A cell operation's payload, as the engine writes it.
const Request = struct {
    slot: core.json.String,
    source: ?core.json.String = null,
    context: ?core.json.String = null,
    thaw: ?core.json.String = null,
    snapshot: bool = false,
    call: ?core.json.Uint(u32) = null,
    value: core.json.Raw = .{},
    failed: bool = false,
    /// A replay's seed and start time, as the cell's first report carried them.
    deterministic: ?Started = null,
    /// A replay's answers, in the order the cell's reports carried them.
    answers: ?[]const Answer = null,
};

/// The context of a start, as the engine writes it (`empty_context` in zembed's cell).
const Start = struct {
    stored: []const struct { key: core.json.String, value: core.json.String } = &.{},
    room: core.json.Uint(u32) = .{ .value = 1 << 20 },
    all_tools: core.json.Raw = .{},
};

fn open(
    ctx: ?*anyopaque,
    gpa: std.mem.Allocator,
    io: std.Io,
    limits: host.cell.Cells.Limits,
) error{ OutOfMemory, Unavailable }!*anyopaque {
    std.debug.assert(ctx == null);
    const state = try gpa.create(State);
    errdefer gpa.destroy(state);
    const sandbox = try gpa.create(zembed.Runtime);
    errdefer gpa.destroy(sandbox);
    // A zero budget takes the ceiling. The first 10,000 fuel precede the first check.
    const max_fuel = 10_000_000_000;
    const checks: u64 = @min(limits.max_checks, max_fuel / 10_000 - 1);
    // Edits live in memory over a read-only mount of the seeded files, so a cell's checkpoint
    // carries them and a delegated command's changes land with `fs.apply`. Every action leaves
    // through the engine.
    const seeded: ?*Seeded = if (limits.files.len == 0) null else try openSeeded(gpa, limits.files);
    errdefer if (seeded) |s| {
        gpa.free(s.order);
        gpa.destroy(s);
    };
    sandbox.* = zembed.Runtime.create(gpa, io, .{
        .cwd = mount,
        .tools = &.{
            zembed.javascript(.{ .typescript = false, .image = limits.image }),
            zembed.fs(.{ .mounts = &.{.{
                .path = mount,
                .backend = if (seeded) |s| s.backend() else empty,
            }} }),
            zembed.sh(),
            zembed.python(),
        },
        .clock = .{ .context = state, .wall = wallMs, .monotonic = monotonicMs },
        .limits = .{
            .fuel = if (checks == 0) max_fuel else (checks + 1) * 10_000,
            .memory_bytes = @intCast(@min(limits.memory_bytes, std.math.maxInt(u32))),
        },
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unavailable,
    };
    state.* = .{ .gpa = gpa, .io = io, .sandbox = sandbox, .seeded = seeded };
    std.debug.assert(state.cells.items.len == 0);
    return state;
}

fn close(raw: *anyopaque) void {
    const state: *State = @ptrCast(@alignCast(raw));
    while (state.cells.items.len > 0) drop(state, state.cells.items.len - 1);
    state.cells.deinit(state.gpa);
    const gpa = state.gpa;
    state.sandbox.deinit();
    gpa.destroy(state.sandbox);
    // The sandbox reads the backend until its `deinit`, so the backend's state goes after it.
    if (state.seeded) |s| {
        gpa.free(s.order);
        gpa.destroy(s);
    }
    gpa.destroy(state);
}

fn cancel(raw: *anyopaque, op: u64) void {
    const state: *State = @ptrCast(@alignCast(raw));
    for (state.cells.items, 0..) |running, i| if (running.op == op) return drop(state, i);
}

fn drop(state: *State, index: usize) void {
    std.debug.assert(index < state.cells.items.len);
    const running = state.cells.orderedRemove(index);
    running.cell.deinit();
    state.gpa.free(running.id);
    state.gpa.destroy(running);
}

fn find(state: *State, id: []const u8) ?usize {
    for (state.cells.items, 0..) |running, i| if (std.mem.eql(u8, running.id, id)) return i;
    return null;
}

/// The text of a sandbox error, by its name, that ends a cell. A report past Zembed's 16 MiB
/// report cap (`JavaScriptOptions.max_report_bytes`) gets words, and others their names.
fn reason(name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(!std.mem.eql(u8, name, "OutOfMemory"));
    if (std.mem.eql(u8, name, "ReportLimit")) return "the cell's report passed 16 MiB";
    if (std.mem.eql(u8, name, "Diverged")) return "the cell did not replay: it made other calls " ++
        "than the journal holds";
    return name;
}

/// Whether memory ran out. The report's writers fail for nothing else. A cell ends at its first error, so
/// one that is `Closed` had no memory for the answers that `takeAnswers` owed.
fn ranOut(err: anyerror) bool { // tidy: vtable
    return err == error.OutOfMemory or err == error.WriteFailed or err == error.Closed;
}

fn failed(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!host.cell.Cells.Reply {
    const report = try arena.print("{{\"error\":{f}}}", .{std.json.fmt(text, .{})});
    return .{ .status = 2, .report = report };
}

fn run(
    raw: *anyopaque,
    arena: std.mem.Allocator,
    op: u64,
    payload: []const u8,
) error{OutOfMemory}!host.cell.Cells.Reply {
    const state: *State = @ptrCast(@alignCast(raw));
    const request = core.json.parse(Request, arena, payload) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => failed(arena, "the cell operation is not JSON"),
    };
    const id = request.slot.value;
    const fresh = request.source != null or request.thaw != null;
    if (fresh) {
        if (find(state, id)) |i| drop(state, i);
        const begun = start(state, arena, request) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return failed(arena, reason(@errorName(err)));
        };
        const running = state.gpa.create(Running) catch {
            var dropped = begun.cell;
            dropped.deinit();
            return error.OutOfMemory;
        };
        running.* = .{
            .id = undefined,
            .cell = begun.cell,
            .op = op,
            .reported = begun.reported,
            .deterministic = request.snapshot,
            .started = begun.started,
        };
        running.id = state.gpa.dupe(u8, id) catch {
            running.cell.deinit();
            state.gpa.destroy(running);
            return error.OutOfMemory;
        };
        state.cells.append(state.gpa, running) catch {
            running.cell.deinit();
            state.gpa.free(running.id);
            state.gpa.destroy(running);
            return error.OutOfMemory;
        };
    }
    const index = find(state, id) orelse return failed(arena, "the cell is not running");
    const running = state.cells.items[index];
    running.op = op;
    if (!fresh) answer(state, running, arena, request) catch |err| {
        drop(state, index);
        if (ranOut(err)) return error.OutOfMemory;
        return failed(arena, reason(@errorName(err)));
    };
    // A replay clears the events of the run it repeats, as a restore has none, so both report
    // every pending call.
    return pass(state, arena, running, .{
        .snapshot = request.snapshot,
        .thawed = request.thaw != null or request.deterministic != null,
    }) catch |err| {
        if (find(state, id)) |i| drop(state, i);
        if (ranOut(err)) return error.OutOfMemory;
        return failed(arena, reason(@errorName(err)));
    };
}

/// A started cell, and the seed and start time its first report carries when it is fresh and
/// deterministic.
const Begun = struct { cell: zembed.Cell, started: ?Started = null, reported: u32 = 0 };

fn restore(state: *State, arena: std.mem.Allocator, thaw: []const u8) !Begun {
    const decoder = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(thaw));
    try decoder.decode(bytes, thaw);
    // A checkpoint retains prior output. Legacy heap snapshots did not.
    const js = state.sandbox.js;
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], "ZC01"))
        return .{ .cell = try js.restore(bytes) };
    return .{
        .cell = try js.restoreCheckpoint(bytes[8..], &.{}),
        .reported = std.mem.readInt(u32, bytes[4..8], .little),
    };
}

/// A new cell from the thaw's snapshot, or from the start's source and context. A thaw that does
/// not restore, or carries no snapshot, replays the source with its answers when it has them.
fn start(state: *State, arena: std.mem.Allocator, request: Request) !Begun {
    const js = state.sandbox.js;
    if (request.thaw) |thaw| {
        if (restore(state, arena, thaw.value)) |begun| return begun else |err| {
            if (request.source == null) return err;
            switch (err) {
                error.IncompatibleFormat,
                error.IncompatibleSpecVersion,
                error.IncompatibleFingerprint,
                error.InvalidSnapshot,
                error.StaleSnapshot,
                => {},
                else => return err,
            }
        }
    }
    // Even a cut before the first answer must not draw a new operation ID.
    if (request.answers != null) {
        const recorded = request.deterministic orelse return error.Diverged;
        if (recorded.run_id == null) return error.Diverged;
    }
    const context = if (request.context) |c| c.value else "{\"stored\":[],\"room\":1048576}";
    const parsed = try core.json.parse(Start, arena, context);
    const stored = try arena.alloc(zembed.Stored, parsed.stored.len);
    for (stored, parsed.stored) |*entry, item| entry.* = .{
        .key = item.key.value,
        .value = item.value.value,
    };
    // A replay repeats the run its first report started, and a fresh cell draws its own.
    const started: ?Started = if (!request.snapshot) null else request.deterministic orelse fresh: {
        var bytes: [8]u8 = undefined;
        state.io.random(&bytes);
        // A seed below 2^53 is a whole JavaScript number, so the TypeScript host reads it back.
        const seed = (std.mem.readInt(u64, &bytes, .little) >> 11) | 1;
        const now = std.Io.Clock.real.now(state.io).toMilliseconds();
        break :fresh .{
            .seed = .{ .value = seed },
            .started_at = .{ .value = @intCast(now) },
            .run_id = .{ .value = try arena.dupe(u8, &host.uuid(state.io)) },
        };
    };
    const recorded = request.answers orelse &.{};
    const answers = try arena.alloc(zembed.Cell.Answered, recorded.len);
    for (answers, recorded) |*to, from| to.* = try answered(arena, from);
    const run_id = if (started) |s| s.run_id else null;
    var cell = try js.spawn(request.source.?.value, .{
        .id = if (run_id) |id| id.value else null,
        .all_tools = if (parsed.all_tools.bytes.len > 0) parsed.all_tools.bytes else "[]",
        .stored = stored,
        .storage_bytes = parsed.room.value,
        .timers = .manual,
        .deterministic = if (started) |s| .{
            .seed = s.seed.value,
            .started_at = @floatFromInt(s.started_at.value),
        } else null,
        .answers = answers,
    });
    if (request.deterministic == null) return .{ .cell = cell, .started = started };
    // The journal holds the replayed answers, so the next report carries only new ones.
    var replayed = cell.takeAnswers();
    replayed.deinit();
    return .{ .cell = cell };
}

/// Zembed's answer for one a report carried. A clock run's readings go to `arena`.
fn answered(arena: std.mem.Allocator, from: Answer) !zembed.Cell.Answered {
    if (from.clock.len > 0) {
        const readings = try arena.alloc(zembed.Cell.Reading, from.clock.len);
        for (readings, from.clock) |*to, pair| {
            // A pair of another length is not a reading the hosts wrote, so the replay diverges.
            if (pair.len != 2) return error.Diverged;
            to.* = .{
                .ms = @floatFromInt(pair[0].value),
                .count = std.math.cast(u32, pair[1].value) orelse return error.Diverged,
            };
        }
        std.debug.assert(readings.len == from.clock.len);
        return .{ .clock = readings };
    }
    if (from.tool == null and from.timer == null) return error.Diverged;
    const call: zembed.Call = .{
        .id = from.id.value,
        .tool = if (from.tool) |t| t.value else "setTimeout",
        .input = if (from.input.bytes.len > 0) from.input.bytes else "null",
        .omitted = from.omitted,
        .timer_ms = if (from.timer) |t| t.value else null,
    };
    return .{
        .call = call,
        .value = if (from.value.bytes.len > 0) from.value.bytes else "null",
        .message = if (from.message) |m| m.value else null,
        .now = if (from.now) |n| @floatFromInt(n.value) else null,
    };
}

/// Settles the call the answer names. The engine writes a failure's value as a string. A
/// deterministic cell's clock moves to the wall clock first, which its answer records.
fn answer(
    state: *State,
    running: *Running,
    arena: std.mem.Allocator,
    request: Request,
) !void {
    const call = if (request.call) |c| c.value else 0;
    var value = if (request.value.bytes.len > 0) request.value.bytes else "null";
    const now: ?f64 = if (running.deterministic)
        @floatFromInt(std.Io.Clock.real.now(state.io).toMilliseconds())
    else
        null;
    // A delegated command's changes land before the cell reads its result, so the cell never
    // sees a result whose files it lacks.
    if (!request.failed and delegatedCall(running, call)) switch (try land(state, arena, value)) {
        .resolve => |result| value = result,
        .reject => |message| return running.cell.reject(.{ .id = call, .message = message, .now = now }),
    };
    if (!request.failed) return running.cell.resolve(.{ .id = call, .value = value, .now = now });
    const message = std.json.parseFromSliceLeaky([]const u8, arena, value, .{}) catch value;
    try running.cell.reject(.{ .id = call, .message = message, .now = now });
}

const Pass = struct { snapshot: bool, thawed: bool };

/// The report of one pass of the cell's loop, or of the cell's end, which drops it.
fn pass(
    state: *State,
    arena: std.mem.Allocator,
    running: *Running,
    options: Pass,
) !host.cell.Cells.Reply {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const next = try running.cell.next();
    const view = next orelse return finish(state, arena, running);
    try w.writeAll("{\"calls\":[");
    var first = true;
    // Every delegated call of one pass starts from the files as they stand now.
    const base: ?[]const u8 = for (view.pending) |call| {
        if (delegated(call.tool)) break try writeBase(state, arena);
    } else null;
    if (options.thawed) {
        // After a thaw the engine needs every pending call, as the bundled cell's `waiting`.
        for (view.pending) |call| try writeCall(w, arena, call, &first, base);
    } else for (view.events) |event| switch (event) {
        // A supplied call settled inside the loop, so only the engine's are still pending.
        .call => |call| if (pending(view.pending, call.id)) try writeCall(w, arena, call, &first, base),
        else => {},
    };
    try w.writeAll("],\"cleared\":[");
    first = true;
    for (view.events) |event| switch (event) {
        .cleared => |id| {
            try w.print("{s}{d}", .{ if (first) "" else ",", id });
            first = false;
        },
        else => {},
    };
    try w.writeAll("],\"output\":[");
    first = true;
    for (view.events) |event| switch (event) {
        .output => |item| {
            try writeOutput(w, item, &first);
            running.reported += 1;
        },
        else => {},
    };
    try w.writeAll("],\"stores\":[");
    first = true;
    for (view.events) |event| switch (event) {
        .store => |entry| try writeStore(w, entry, &first),
        else => {},
    };
    try w.writeByte(']');
    for (view.events) |event| if (event == .yield) {
        try w.writeAll(",\"yield\":true");
        break;
    };
    if (options.snapshot and running.deterministic) try writeAnswers(w, running);
    try w.writeByte('}');
    if (!options.snapshot) return .{ .status = 0, .report = out.written() };
    return .{
        .status = 0,
        .report = out.written(),
        .snapshot = try checkpoint(state, arena, running),
    };
}

/// The journal owns the replay even if the checkpoint exceeds the snapshot budget. ZC01 adds
/// the count of outputs already sent to the engine, which a restored result includes again.
fn checkpoint(state: *State, arena: std.mem.Allocator, running: *Running) !?[]const u8 {
    const saved = running.cell.checkpoint() catch |err| return switch (err) {
        error.Limit => null,
        else => err,
    };
    defer state.gpa.free(saved);
    if (saved.len + 8 > max_snapshot_bytes) return null;
    const bytes = try arena.alloc(u8, saved.len + 8);
    @memcpy(bytes[0..4], "ZC01");
    std.mem.writeInt(u32, bytes[4..8], running.reported, .little);
    @memcpy(bytes[8..], saved);
    const encoder = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
    const text = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(text, bytes);
}

/// The report of the cell's end: the output its passes did not carry, its stores, and its error.
fn finish(state: *State, arena: std.mem.Allocator, running: *Running) !host.cell.Cells.Reply {
    var diagnostics: zembed.Diagnostics = .init(arena);
    var result = running.cell.result(&diagnostics);
    defer if (result) |*r| r.deinit() else |_| {};
    if (result) |_| {} else |err| if (err == error.OutOfMemory) return err;
    const output, const stored = if (result) |r| .{ r.output, r.stored } else |_| .{
        diagnostics.output,
        diagnostics.stored,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"calls\":[],\"cleared\":[],\"output\":[");
    var first = true;
    for (output[@min(running.reported, output.len)..]) |item| try writeOutput(w, item, &first);
    try w.writeAll("],\"stores\":[");
    first = true;
    for (stored) |entry| try writeStore(w, entry, &first);
    try w.writeByte(']');
    const error_text: ?[]const u8 = if (result) |_| null else |err| switch (err) {
        error.Failed => if (diagnostics.failure) |f| f.stack orelse f.message else "failed",
        // The bundled cell's texts for the same limits (`src/cell/cell.zig` in zembed).
        error.Limited => if (diagnostics.limit == .memory_bytes)
            "out of memory"
        else
            "the cell ran past its step budget",
        error.Denied => try arena.print("{s} is not granted", .{diagnostics.tool orelse "a tool"}),
        else => @errorName(err),
    };
    if (error_text) |text| try w.print(",\"error\":{f}", .{std.json.fmt(text, .{})});
    try w.writeByte('}');
    if (find(state, running.id)) |i| drop(state, i);
    return .{ .status = if (error_text == null) 1 else 2, .report = out.written() };
}

/// The answers the cell settled since its last snapshot pass, and its seed and start time on its
/// first, as `bindings/ts/src/internal/Cell.ts` writes them, byte for byte.
fn writeAnswers(w: *std.Io.Writer, running: *Running) !void {
    std.debug.assert(running.deterministic);
    if (running.started) |s| try w.print(
        ",\"deterministic\":{{\"seed\":{d},\"started_at\":{d},\"run_id\":\"{s}\"}}",
        .{ s.seed.value, s.started_at.value, s.run_id.?.value },
    );
    running.started = null;
    var taken = running.cell.takeAnswers();
    defer taken.deinit();
    try w.writeAll(",\"answers\":[");
    for (taken.items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        if (item.clock.len > 0) {
            try w.writeAll("{\"clock\":[");
            for (item.clock, 0..) |reading, r| {
                if (r > 0) try w.writeByte(',');
                try w.print("[{d},{d}]", .{ @as(u64, @intFromFloat(reading.ms)), reading.count });
            }
            try w.writeAll("]}");
            continue;
        }
        try w.print("{{\"id\":{d}", .{item.call.id});
        if (item.call.timer_ms) |ms| try w.print(",\"timer\":{d}", .{ms}) else {
            try w.print(",\"tool\":{f},\"input\":{s}", .{
                std.json.fmt(item.call.tool, .{}),
                item.call.input,
            });
            if (item.call.omitted) try w.writeAll(",\"omitted\":true");
        }
        if (item.message) |m| try w.print(",\"message\":{f}", .{std.json.fmt(m, .{})}) else {
            try w.print(",\"value\":{s}", .{item.value});
        }
        if (item.now) |n| try w.print(",\"now\":{d}", .{@as(u64, @intFromFloat(n))});
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn pending(calls: []const zembed.Call, id: u32) bool {
    for (calls) |call| if (call.id == id) return true;
    return false;
}

/// A call as the engine's report names it: a timer as `setTimeout` with its delay, and a
/// delegated call with the mount's `base` and path in its input.
fn writeCall(
    w: *std.Io.Writer,
    arena: std.mem.Allocator,
    call: zembed.Call,
    first: *bool,
    base: ?[]const u8,
) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    if (call.timer_ms) |ms| return w.print(
        "{{\"id\":{d},\"input\":\"{d}\",\"timer\":true,\"tool\":\"setTimeout\"}}",
        .{ call.id, ms },
    );
    var input = call.input;
    if (delegated(call.tool) and base != null) {
        std.debug.assert(std.mem.endsWith(u8, input, "}"));
        input = try std.mem.concat(arena, u8, &.{
            input[0 .. input.len - 1],
            ",\"base\":",
            base.?,
            ",\"mount\":\"" ++ mount ++ "\"}",
        });
    }
    try w.print("{{\"id\":{d},\"input\":{f}{s},\"operation_id\":{f},\"tool\":{f}}}", .{
        call.id,
        std.json.fmt(input, .{}),
        if (call.omitted) ",\"omitted\":true" else "",
        std.json.fmt(call.operation_id, .{}),
        std.json.fmt(call.tool, .{}),
    });
}

/// Writes `item` as the engine's report names it. Audio counts toward the result's outputs but
/// writes nothing, since Codex's cell report has no audio item.
fn writeOutput(w: *std.Io.Writer, item: zembed.Output, first: *bool) !void {
    if (item == .audio) return;
    if (!first.*) try w.writeByte(',');
    first.* = false;
    switch (item) {
        .audio => unreachable,
        .text => |text| try w.print("{{\"text\":{f}}}", .{std.json.fmt(text, .{})}),
        .image => |image| try w.print("{{\"detail\":{f},\"image_url\":{f}}}", .{
            std.json.fmt(image.detail, .{}),
            std.json.fmt(image.data_url, .{}),
        }),
    }
}

fn writeStore(w: *std.Io.Writer, entry: zembed.Stored, first: *bool) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try w.print("{{\"key\":{f},\"value\":{f}}}", .{
        std.json.fmt(entry.key, .{}),
        std.json.fmt(entry.value, .{}),
    });
}

/// Whether call `id` of the cell is a delegated call it waits on.
fn delegatedCall(running: *Running, id: u32) bool {
    for (running.cell.state().pending) |call| if (call.id == id) return delegated(call.tool);
    return false;
}

/// A delegated command's reply as it travels (`src/workspace/delegate`).
const Reply = struct {
    status: core.json.Uint(u8) = .{ .value = 0 },
    stdout: core.json.String = .{ .value = "" },
    stderr: core.json.String = .{ .value = "" },
    base: WireChanges = .{},
    changes: WireChanges = .{},
};

/// Changes as they travel, each file's bytes in base64.
const WireChanges = struct {
    files: []const struct {
        path: core.json.String,
        data: core.json.String,
        mode: core.json.Uint(u32) = .{ .value = 0o644 },
    } = &.{},
    directories: []const core.json.String = &.{},
    deleted: []const core.json.String = &.{},
    links: []const struct { path: core.json.String, target: core.json.String } = &.{},
    modes: []const struct { path: core.json.String, mode: core.json.Uint(u32) } = &.{},
    moved: []const struct { from: core.json.String, to: core.json.String } = &.{},
    version: ?core.json.String = null,
};

const Landed = union(enum) { resolve: []const u8, reject: []const u8 };

/// Applies a delegated command's changes against the base it started from, all or none, and
/// returns the cell's answer: the command's result, or the paths that block the apply. A
/// path the command left as the base keeps a newer edit of the cell (Zembed D4).
fn land(state: *State, arena: std.mem.Allocator, value: []const u8) !Landed {
    std.debug.assert(value.len > 0);
    // The engine passes a text that is not JSON as a string.
    const text = std.json.parseFromSliceLeaky([]const u8, arena, value, .{}) catch value;
    const reply = core.json.parse(Reply, arena, text) catch
        return .{ .reject = "the delegated command's reply holds no changes" };
    const applied = state.sandbox.fs.apply(arena, mount, .{
        .changes = try decodeChanges(arena, reply.changes),
        .base = try decodeChanges(arena, reply.base),
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .reject = try arena.print("the delegated command's changes did not apply: {t}", .{err}) },
    };
    if (applied.status == .conflict) {
        const paths = try std.mem.join(arena, ", ", applied.paths);
        return .{ .reject = try arena.print("the sandbox changed {s} after the command started, " ++
            "so none of its changes applied", .{if (paths.len > 0) paths else "the mount's revision"}) };
    }
    std.debug.assert(applied.status == .committed);
    return .{ .resolve = try arena.print("{{\"status\":{d},\"stdout\":{f},\"stderr\":{f}}}", .{
        reply.status.value,
        std.json.fmt(reply.stdout.value, .{}),
        std.json.fmt(reply.stderr.value, .{}),
    }) };
}

/// Zembed's changes from their wire form, each file's bytes decoded into `arena`.
fn decodeChanges(arena: std.mem.Allocator, wire: WireChanges) !Changes {
    const decoder = std.base64.standard.Decoder;
    const files = try arena.alloc(Changes.File, wire.files.len);
    for (files, wire.files) |*to, from| {
        const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(from.data.value) catch return error.InvalidChanges);
        decoder.decode(bytes, from.data.value) catch return error.InvalidChanges;
        to.* = .{ .path = from.path.value, .data = bytes, .mode = from.mode.value };
    }
    const links = try arena.alloc(Changes.Link, wire.links.len);
    for (links, wire.links) |*to, from| to.* = .{ .path = from.path.value, .target = from.target.value };
    const modes = try arena.alloc(Changes.Mode, wire.modes.len);
    for (modes, wire.modes) |*to, from| to.* = .{ .path = from.path.value, .mode = from.mode.value };
    const moved = try arena.alloc(Changes.Move, wire.moved.len);
    for (moved, wire.moved) |*to, from| to.* = .{ .from = from.from.value, .to = from.to.value };
    std.debug.assert(files.len == wire.files.len);
    return .{
        .files = files,
        .directories = try strings(arena, wire.directories),
        .deleted = try strings(arena, wire.deleted),
        .links = links,
        .modes = modes,
        .moved = moved,
        .version = if (wire.version) |v| v.value else null,
    };
}

fn strings(arena: std.mem.Allocator, wire: []const core.json.String) ![]const []const u8 {
    const out = try arena.alloc([]const u8, wire.len);
    for (out, wire) |*to, from| to.* = from.value;
    return out;
}

/// The mount's edits as the wire writes them, the base of every delegated call of a pass.
fn writeBase(state: *State, arena: std.mem.Allocator) ![]const u8 {
    const changes = try state.sandbox.fs.changes(arena, mount);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const encoder = std.base64.standard.Encoder;
    try w.writeAll("{\"files\":[");
    for (changes.files, 0..) |file, i| {
        const data = try arena.alloc(u8, encoder.calcSize(file.data.len));
        try w.print("{s}{{\"path\":{f},\"data\":\"{s}\",\"mode\":{d}}}", .{
            if (i > 0) "," else "",
            std.json.fmt(file.path, .{}),
            encoder.encode(data, file.data),
            file.mode,
        });
    }
    try w.print("],\"directories\":{f},\"deleted\":{f},\"links\":{f},\"modes\":{f},\"moved\":{f}", .{
        std.json.fmt(changes.directories, .{}),
        std.json.fmt(changes.deleted, .{}),
        std.json.fmt(changes.links, .{}),
        std.json.fmt(changes.modes, .{}),
        std.json.fmt(changes.moved, .{}),
    });
    if (changes.version) |v| try w.print(",\"version\":{f}", .{std.json.fmt(v, .{})});
    try w.writeByte('}');
    std.debug.assert(out.written().len >= 2);
    return out.written();
}
