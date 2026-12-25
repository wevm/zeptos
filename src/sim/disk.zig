//! The drive under the store simulations (`store.zig`, `files.zig`): a `std.Io` that keeps a model
//! of the drive beside the real files. The model holds what each file has on the drive, and which
//! file each name points to there. It also holds which new directories have a name there. The real
//! files are the page cache.
//!
//! A power loss replaces each file with what the drive could hold: the synced bytes, with each
//! page of an unsynced write kept or lost on its own, and the length of either. So a cut
//! write comes back cut short, extended with zeros, or with its pages out of order, as ext4 and
//! XFS allow. A new name or a rename without a directory sync may be lost.
//!
//! A sync that fails writes nothing, and the page cache then counts the pages as clean, as Linux
//! does (Rebello et al., "Can Applications Recover from fsync Failures?", 2020). A later sync
//! succeeds without them until a write makes them dirty again.
const std = @import("std");

const Io = std.Io;
const assert = std.debug.assert;

/// The names one simulation tracks.
const max_names = 4;

/// What the drive and the page cache hold of one file.
const Inode = struct {
    /// The bytes on the drive.
    durable: []u8 = &.{},
    /// The page cache's bytes once the file lost its name to a rename, which the real file no
    /// longer shows.
    orphan: ?[]u8 = null,
    /// Pages that a failed sync left clean in the cache and unwritten on the drive.
    skipped: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,

    fn deinit(n: *Inode, gpa: std.mem.Allocator) void {
        gpa.free(n.durable);
        if (n.orphan) |b| gpa.free(b);
        n.skipped.deinit(gpa);
    }
};

/// A directory made through the drive, whose name a power loss takes back until its parent syncs.
const Made = struct { path: []u8, parent: u64, durable: bool = false };

/// The drive's model. Its `Io` passes every call to the real one, records what reaches the drive,
/// and injects the faults.
pub const Disk = struct {
    gpa: std.mem.Allocator,
    real: Io,
    dir: Io.Dir = undefined,
    vtable: Io.VTable,
    inodes: std.AutoHashMapUnmanaged(u64, Inode) = .empty,
    /// The bytes of a page, which a power loss keeps or loses on its own. Smaller than a drive's,
    /// so a small write covers several and their edges fall anywhere in a record.
    page: u64,
    /// The names of the files under test.
    names: []const []const u8,
    /// The inode each name pointed to at the last sync of the directory.
    named: [max_names]?u64 = @splat(null),
    made: std.ArrayList(Made) = .empty,
    /// When above 0, the operation that brings it to 0 kills the process: the operation fails, a
    /// write after a part of its bytes, and so does every later one.
    die_in: u32 = 0,
    dead: bool = false,
    /// When above 0, the sync that brings it to 0 fails and commits nothing.
    fail_sync_in: u32 = 0,
    /// Whether the process dies as that sync fails, before it can undo its write.
    sync_kills: bool = false,
    /// The bytes a full disk still takes, or null for a disk with room.
    room: ?u64 = null,
    rng: std.Random = undefined,
    /// Whether a power loss loses one page of each file's unsynced bytes and keeps the rest.
    lose_one: bool = false,
    /// Directory syncs of this seed.
    real_syncs: u32 = 0,
    /// Mutating operations since `ops` was last set to 0.
    ops: u32 = 0,

    pub const Options = struct { real: Io, names: []const []const u8, page: u64 };

    pub fn init(gpa: std.mem.Allocator, options: Options) Disk {
        assert(options.names.len > 0);
        assert(options.names.len <= max_names);
        assert(options.page > 0);
        const real = options.real;
        var vtable = real.vtable.*;
        vtable.fileSync = sync;
        vtable.dirRename = rename;
        vtable.fileWritePositional = write;
        vtable.fileSetLength = setLength;
        vtable.dirCreateFile = createFile;
        vtable.dirCreateDir = createDir;
        return .{
            .gpa = gpa,
            .real = real,
            .names = options.names,
            .page = options.page,
            .vtable = vtable,
        };
    }

    pub fn deinit(d: *Disk) void {
        d.clear();
        d.inodes.deinit(d.gpa);
        for (d.made.items) |m| d.gpa.free(m.path);
        d.made.deinit(d.gpa);
    }

    fn clear(d: *Disk) void {
        var it = d.inodes.valueIterator();
        while (it.next()) |n| n.deinit(d.gpa);
        d.inodes.clearRetainingCapacity();
    }

    /// Ends every fault, as a restarted process on a disk with room does.
    pub fn restart(d: *Disk) void {
        d.die_in = 0;
        d.dead = false;
        d.fail_sync_in = 0;
        d.sync_kills = false;
        d.room = null;
    }

    pub fn io(d: *Disk) Io {
        return .{ .userdata = d, .vtable = &d.vtable };
    }

    fn of(userdata: ?*anyopaque) *Disk {
        return @ptrCast(@alignCast(userdata));
    }

    /// Counts one mutating operation. True when the process dies in it.
    fn dies(d: *Disk) bool {
        if (d.dead) return true;
        d.ops += 1;
        if (d.die_in == 0) return false;
        d.die_in -= 1;
        d.dead = d.die_in == 0;
        return d.dead;
    }

    fn readAll(d: *Disk, file: Io.File) ![]u8 {
        const size = try file.length(d.real);
        const bytes = try d.gpa.alloc(u8, @intCast(size));
        errdefer d.gpa.free(bytes);
        _ = try file.readPositionalAll(d.real, bytes, 0);
        return bytes;
    }

    /// The page cache's bytes of file `ino`, or null when none of `names` points to it.
    fn readNamed(d: *Disk, ino: u64) !?[]u8 {
        for (d.names) |name| {
            if (d.current(name) != ino) continue;
            const file = try d.dir.openFile(d.real, name, .{});
            defer file.close(d.real);
            return try d.readAll(file);
        }
        return null;
    }

    fn inode(d: *Disk, ino: u64) *Inode {
        const slot = d.inodes.getOrPut(d.gpa, ino) catch @panic("out of memory");
        if (!slot.found_existing) slot.value_ptr.* = .{};
        return slot.value_ptr;
    }

    fn inodeOf(d: *Disk, file: Io.File) *Inode {
        return d.inode((file.stat(d.real) catch unreachable).inode);
    }

    /// The inode `name` points to in the page cache, or null.
    fn current(d: *Disk, name: []const u8) ?u64 {
        const stat = d.dir.statFile(d.real, name, .{}) catch return null;
        return stat.inode;
    }

    fn createFile(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        options: Io.Dir.CreateFileOptions,
    ) Io.File.OpenError!Io.File {
        const d = of(userdata);
        if (d.dies()) return error.SystemResources;
        const file = try d.real.vtable.dirCreateFile(d.real.userdata, dir, path, options);
        // Every page of a truncated file is written again before a sync counts on it.
        if (options.truncate) d.inodeOf(file).skipped.clearRetainingCapacity();
        return file;
    }

    fn createDir(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        permissions: Io.Dir.Permissions,
    ) Io.Dir.CreateDirError!void {
        const d = of(userdata);
        if (d.dies()) return error.SystemResources;
        const parent = std.fs.path.dirname(path) orelse ".";
        const holder = dir.statFile(d.real, parent, .{}) catch return error.FileNotFound;
        try dir.createDir(d.real, path, permissions);
        const copy = d.gpa.dupe(u8, path) catch return error.SystemResources;
        d.made.append(d.gpa, .{ .path = copy, .parent = holder.inode }) catch
            return error.SystemResources;
    }

    fn write(
        userdata: ?*anyopaque,
        file: Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) Io.File.WritePositionalError!usize {
        const d = of(userdata);
        assert(data.len > 0);
        assert(splat == 1);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(d.gpa);
        bytes.appendSlice(d.gpa, header) catch return error.SystemResources;
        for (data) |part| bytes.appendSlice(d.gpa, part) catch return error.SystemResources;
        const killed = !d.dead and bytes.items.len > 0 and d.dies();
        if (d.dead and !killed) return error.InputOutput;
        const most = if (d.room) |left| @min(left, bytes.items.len) else bytes.items.len;
        // A kernel may take any part of a write, and the caller writes the rest.
        const n = if (killed)
            d.rng.uintAtMost(u64, most)
        else if (most > 0 and d.rng.uintLessThan(u8, 4) == 0)
            1 + d.rng.uintLessThan(u64, most)
        else
            most;
        if (n > 0) {
            file.writePositionalAll(d.real, bytes.items[0..@intCast(n)], offset) catch
                return error.InputOutput;
            const node = d.inodeOf(file);
            var at = offset / d.page;
            while (at * d.page < offset + n) : (at += 1) _ = node.skipped.swapRemove(at);
        }
        if (d.room) |*left| left.* -= n;
        if (killed) return error.InputOutput;
        if (n == 0 and bytes.items.len > 0) return error.NoSpaceLeft;
        return @intCast(n);
    }

    fn setLength(userdata: ?*anyopaque, file: Io.File, length: u64) Io.File.SetLengthError!void {
        const d = of(userdata);
        if (d.dies()) return error.InputOutput;
        return file.setLength(d.real, length);
    }

    fn sync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        const d = of(userdata);
        if (d.dies()) return error.InputOutput;
        const stat = file.stat(d.real) catch return error.InputOutput;
        const fails = d.fail_sync_in == 1;
        d.fail_sync_in -|= 1;
        if (fails and d.sync_kills) d.dead = true;
        if (stat.kind == .directory) {
            if (fails) return error.InputOutput;
            // The real sync too, which refuses a handle a directory sync cannot use. Each one waits
            // for a real drive, so only the first few of a seed run.
            if (d.real_syncs < 4) try d.real.vtable.fileSync(d.real.userdata, file);
            d.real_syncs +|= 1;
            for (d.made.items) |*m| m.durable = m.durable or m.parent == stat.inode;
            const own = d.dir.stat(d.real) catch return error.InputOutput;
            if (own.inode != stat.inode) return;
            for (d.names, d.named[0..d.names.len]) |name, *ino| ino.* = d.current(name);
            return;
        }
        // A file open only for writing is read through its name.
        const cached = (d.readNamed(stat.inode) catch null) orelse
            d.readAll(file) catch return error.InputOutput;
        const node = d.inode(stat.inode);
        if (fails) {
            defer d.gpa.free(cached);
            var at: u64 = 0;
            while (at * d.page < cached.len) : (at += 1) {
                const from = at * d.page;
                const to = @min(from + d.page, cached.len);
                if (to <= node.durable.len and
                    std.mem.eql(u8, cached[from..to], node.durable[from..to])) continue;
                node.skipped.put(d.gpa, at, {}) catch return error.InputOutput;
            }
            return error.InputOutput;
        }
        // The pages that a failed sync left clean stay as the drive has them.
        for (node.skipped.keys()) |at| for (at * d.page..(at + 1) * d.page) |i| {
            if (i >= cached.len) break;
            cached[i] = if (i < node.durable.len) node.durable[i] else 0;
        };
        d.gpa.free(node.durable);
        node.durable = cached;
    }

    fn rename(
        userdata: ?*anyopaque,
        old_dir: Io.Dir,
        old: []const u8,
        new_dir: Io.Dir,
        new: []const u8,
    ) Io.Dir.RenameError!void {
        const d = of(userdata);
        if (d.dies()) return error.SystemResources;
        // The file the rename unlinks keeps its cached bytes until a power loss decides.
        if (new_dir.openFile(d.real, new, .{})) |f| {
            defer f.close(d.real);
            const node = d.inodeOf(f);
            if (node.orphan) |b| d.gpa.free(b);
            node.orphan = d.readAll(f) catch unreachable;
        } else |_| {}
        return old_dir.rename(old, new_dir, new, d.real);
    }

    /// Records the file `name` as it is now as durable, after the sim changed it by hand.
    pub fn settle(d: *Disk, name: []const u8) !void {
        const f = try d.dir.openFile(d.real, name, .{});
        defer f.close(d.real);
        const ino = (try f.stat(d.real)).inode;
        const node = d.inode(ino);
        const bytes = try d.readAll(f);
        d.gpa.free(node.durable);
        node.durable = bytes;
        node.skipped.clearRetainingCapacity();
        for (d.names, d.named[0..d.names.len]) |known, *slot| {
            if (std.mem.eql(u8, known, name)) slot.* = ino;
        }
    }

    /// The bytes the drive may hold of file `ino` after a power loss.
    fn image(d: *Disk, ino: u64, rng: std.Random) ![]u8 {
        const node = d.inode(ino);
        const cached = try d.readNamed(ino) orelse
            try d.gpa.dupe(u8, node.orphan orelse node.durable);
        defer d.gpa.free(cached);
        const lost: ?u64 = if (d.lose_one) d.unsynced(node.durable, cached) else null;
        const len = if (lost == null and rng.boolean()) node.durable.len else cached.len;
        const out = try d.gpa.alloc(u8, len);
        var at: u64 = 0;
        while (at < len) : (at += d.page) {
            const written = if (lost) |one| at != one else rng.boolean();
            for (at..@min(at + d.page, len)) |i| {
                const old = if (i < node.durable.len) node.durable[i] else 0;
                out[i] = if (written and i < cached.len) cached[i] else old;
            }
        }
        return out;
    }

    /// Where a random page starts that differs between a file's bytes on the drive and in the page
    /// cache, or null when none does.
    fn unsynced(d: *Disk, durable: []const u8, cached: []const u8) ?u64 {
        var found: ?u64 = null;
        var count: u32 = 0;
        var at: u64 = 0;
        while (at < cached.len) : (at += d.page) {
            const to = @min(at + d.page, cached.len);
            const kept = to <= durable.len and std.mem.eql(u8, durable[at..to], cached[at..to]);
            if (kept) continue;
            count += 1;
            if (d.rng.uintLessThan(u32, count) == 0) found = at;
        }
        return found;
    }

    /// Takes back directories whose names the drive may lack, each with what it holds.
    fn loseDirectories(d: *Disk, rng: std.Random) void {
        for (d.made.items) |*m| {
            // One whose name reached the drive stays, unless its parent went.
            const held = if (d.dir.statFile(d.real, m.path, .{})) |_| true else |_| false;
            if (!m.durable and held and rng.boolean())
                Io.Dir.cwd().deleteTree(d.real, m.path) catch unreachable;
        }
        for (d.made.items) |m| d.gpa.free(m.path);
        d.made.clearRetainingCapacity();
    }

    /// Replaces each file under test with what the drive holds after a power loss.
    pub fn powerLoss(d: *Disk, rng: std.Random) !void {
        d.restart();
        d.loseDirectories(rng);
        var images: [max_names]?[]u8 = @splat(null);
        defer for (images) |bytes| if (bytes) |b| d.gpa.free(b);
        for (d.names, d.named[0..d.names.len], images[0..d.names.len]) |name, named, *slot| {
            // A new name or a rename that no directory sync followed may have reached the drive.
            const ino = if (rng.boolean()) named else d.current(name) orelse named;
            if (ino) |i| slot.* = try d.image(i, rng);
        }
        d.clear();
        d.named = @splat(null);
        for (d.names, images[0..d.names.len]) |name, bytes| {
            d.dir.deleteFile(d.real, name) catch {};
            if (bytes) |b| {
                try d.dir.writeFile(d.real, .{ .sub_path = name, .data = b });
                try d.settle(name);
            }
        }
    }
};
