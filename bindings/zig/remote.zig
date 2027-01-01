//! A shared session's device, the files its prompts name and the store server's rules, behind the C
//! library's `zr_*`, with the names the SDK uses. blood/capi/remote.c describes each call.
const std = @import("std");
const inbox = @import("inbox");

const assert = std.debug.assert;

/// The device's number for an input of the pending list.
pub const Id = u64;

const Handle = opaque {};
const Result = opaque {};

extern fn zr_open(me: [*]const u8, len: u32, pending: u32, inbox: u32) ?*Handle;
extern fn zr_close(device: *Handle) void;
extern fn zr_pending_base(row: [*]const u8, len: u32) u32;
extern fn zr_pending_begin(device: *Handle, position: u32) void;
extern fn zr_start(device: *Handle) void;
extern fn zr_pending_length(device: *const Handle) u32;
extern fn zr_pending(device: *Handle, row: [*]const u8, len: u32) u32;
extern fn zr_inbox_begin(device: *Handle, position: u32) void;
extern fn zr_inbox_length(device: *const Handle) u32;
extern fn zr_inbox(device: *Handle, row: [*]const u8, len: u32) u32;
extern fn zr_holder(device: *const Handle, now: u64) inbox.Holder;
extern fn zr_hold(device: *Handle, holding: u32) void;
extern fn zr_copied(device: *Handle, length: u32) void;
extern fn zr_copy_length(device: *const Handle) u32;
extern fn zr_uploaded(device: *Handle, id: u64) void;
extern fn zr_add(device: *const Handle, command: [*]const u8, len: u32, ready: u32) ?*Result;
extern fn zr_withdraw(device: *const Handle, request: [*]const u8, len: u32) ?*Result;
extern fn zr_rows(device: *Handle, from: u32, count: u32) ?*Result;
extern fn zr_show(device: *Handle, row: [*]const u8, len: u32) ?*Result;
extern fn zr_direct(device: *Handle, id: u64) ?*Result;
extern fn zr_deny(device: *Handle, id: u64, code: [*]const u8, len: u32) ?*Result;
extern fn zr_again(device: *const Handle, row: [*]const u8, len: u32) ?*Result;
extern fn zr_next(device: *Handle, now: u64, current: u32) ?*Result;
extern fn zr_file(data: [*]const u8, len: u32) ?*Result;
extern fn zr_files(command: [*]const u8, len: u32) ?*Result;
extern fn zr_route(
    method: [*]const u8,
    method_len: u32,
    path: [*]const u8,
    path_len: u32,
    query: [*]const u8,
    query_len: u32,
) ?*Result;
extern fn zr_route_session(
    method: [*]const u8,
    method_len: u32,
    path: [*]const u8,
    path_len: u32,
    query: [*]const u8,
    query_len: u32,
) u32;
extern fn zr_place(name: [*]const u8, name_len: u32, scope: [*]const u8, scope_len: u32) ?*Result;
extern fn zr_may_read(
    session: [*]const u8,
    session_len: u32,
    scope: [*]const u8,
    scope_len: u32,
) rules.Verdict;
extern fn zr_may_append(
    session: [*]const u8,
    session_len: u32,
    scope: [*]const u8,
    scope_len: u32,
    fence: [*]const u8,
    fence_len: u32,
) rules.Verdict;
extern fn zr_result_kind(result: *const Result) u32;
extern fn zr_result_id(result: *const Result) u64;
extern fn zr_result_value(result: *const Result) u32;
extern fn zr_result_ptr(result: *const Result) [*]const u8;
extern fn zr_result_len(result: *const Result) u32;
extern fn zr_result_free(result: *Result) void;

fn bytesOf(result: *const Result) []const u8 {
    return zr_result_ptr(result)[0..zr_result_len(result)];
}

/// What the host does next. The caller frees `text`.
pub const Plan = struct {
    kind: Kind = .none,
    /// The input that `send`, `admit`, `drop`, `refuse`, `mark` and `upload` name.
    id: Id = 0,
    /// The rows to skip for `copy`, the position to read from for `read`, and the rows of the file
    /// for `upload`.
    value: u32 = 0,
    /// The inbox row of `send`, the command of `admit`, the pending row of `drop`, `refuse`, and
    /// `mark`, and the digest of `upload`.
    text: []u8 = &.{},

    pub const Kind = enum(u8) { none, send, admit, wake, drop, refuse, copy, read, mark, upload };
};

/// Whether a reader of the pending list may start at `row`.
pub fn isPendingBase(_: std.mem.Allocator, row: []const u8) bool {
    return zr_pending_base(row.ptr, @intCast(row.len)) == 1;
}

/// One device's side of a shared session. Every field but `gpa` is read only.
pub const Device = struct {
    /// Owns the texts that a call returns.
    gpa: std.mem.Allocator,
    handle: *Handle,
    /// The session's inbox as this device reads it.
    log: Inbox,
    state: struct {
        /// The rows that the device's copy of the log holds.
        copied: u32 = 0,
    } = .{},
    /// The pending list's rows read, the length the next append names.
    length: u32 = 0,
    /// The host read the stored list to its end.
    started: bool = false,

    /// What `add` answers: the row to append at `length`, which the caller frees, that the list is
    /// full (F8), or that it holds the command's request already.
    pub const Added = union(enum) { row: []u8, full, kept };

    /// The part of the session's inbox that a device's host reads.
    pub const Inbox = struct {
        handle: *Handle,
        /// Rows ingested.
        length: u32 = 0,

        /// Starts at `position`, a row `inbox.isBase` accepts, instead of at 0. Before any row.
        pub fn begin(log: *Inbox, position: u32) void {
            assert(log.length == 0);
            zr_inbox_begin(log.handle, position);
            log.length = zr_inbox_length(log.handle);
            assert(log.length == position);
        }

        pub fn holder(log: *const Inbox, now: u64) inbox.Holder {
            return zr_holder(log.handle, now);
        }
    };

    /// `me` names this process, `pending` is `limits.pending`, and `inbox` is `limits.inbox`.
    pub fn init(
        gpa: std.mem.Allocator,
        me: []const u8,
        limits: struct { pending: u32, inbox: u32 },
    ) error{OutOfMemory}!Device {
        const handle = zr_open(me.ptr, @intCast(me.len), limits.pending, limits.inbox) orelse
            return error.OutOfMemory;
        return .{ .gpa = gpa, .handle = handle, .log = .{ .handle = handle } };
    }

    pub fn deinit(d: *Device) void {
        zr_close(d.handle);
    }

    /// Starts the pending list at `position`, a row `isPendingBase` accepts. Before any row.
    pub fn begin(d: *Device, position: u32) void {
        assert(d.length == 0);
        zr_pending_begin(d.handle, position);
        d.length = zr_pending_length(d.handle);
        assert(d.length == position);
    }

    /// The host read the stored list to its end.
    pub fn start(d: *Device) void {
        assert(!d.started);
        zr_start(d.handle);
        d.started = true;
    }

    /// The pending row that adds `command`. With `ready` the host sends it at once.
    pub fn add(
        d: *const Device,
        command: []const u8,
        ready: bool,
    ) error{ OutOfMemory, TooLarge }!Added {
        // A longer command does not fit the length that the library takes.
        if (command.len > rules.max_append_bytes) return error.TooLarge;
        const result = zr_add(d.handle, command.ptr, @intCast(command.len), @intFromBool(ready)) orelse
            return error.OutOfMemory;
        defer zr_result_free(result);
        return switch (zr_result_kind(result)) {
            0 => .{ .row = try d.gpa.dupe(u8, bytesOf(result)) },
            1 => .full,
            2 => error.TooLarge,
            3 => .kept,
            else => unreachable,
        };
    }

    /// Reads the pending row at position `length`. A row that does not read changes nothing.
    pub fn pending(d: *Device, row: []const u8) error{OutOfMemory}!void {
        if (zr_pending(d.handle, row.ptr, @intCast(row.len)) == 0) return error.OutOfMemory;
        d.length = zr_pending_length(d.handle);
    }

    /// Reads the inbox row at position `log.length`.
    pub fn ingest(d: *Device, row: []const u8) error{OutOfMemory}!void {
        if (zr_inbox(d.handle, row.ptr, @intCast(row.len)) == 0) return error.OutOfMemory;
        d.log.length = zr_inbox_length(d.handle);
    }

    /// This device became the brain, or stopped being it.
    pub fn hold(d: *Device, holding: bool) void {
        zr_hold(d.handle, @intFromBool(holding));
    }

    /// The brain on this device admitted its own input `id`.
    pub fn direct(d: *Device, id: Id) error{OutOfMemory}!Plan {
        return d.planOf(zr_direct(d.handle, id));
    }

    /// The server or the brain on this device refused input `id` for good, with `code`.
    pub fn deny(d: *Device, id: Id, code: []const u8) error{OutOfMemory}!Plan {
        return d.planOf(zr_deny(d.handle, id, code.ptr, @intCast(code.len)));
    }

    /// The row that takes back the input of `request`, or no step once an attempt to send it began.
    pub fn withdraw(d: *const Device, request: []const u8) error{OutOfMemory}!Plan {
        return d.planOf(zr_withdraw(d.handle, request.ptr, @intCast(request.len)));
    }

    /// The device read `count` rows of the log from position `from`: `copy` those after `value`,
    /// `read` again from `value`, or nothing (F6).
    pub fn rows(d: *Device, from: u32, count: u32) Plan {
        return d.planOf(zr_rows(d.handle, from, count)) catch @panic("out of memory");
    }

    /// The device's copy of the log holds `length` rows.
    pub fn copied(d: *Device, length: u32) void {
        zr_copied(d.handle, length);
        d.state.copied = zr_copy_length(d.handle);
        assert(d.state.copied >= length);
    }

    /// The copy holds `row`. Only a device with pending inputs needs to report one.
    pub fn show(d: *Device, row: []const u8) error{OutOfMemory}!Plan {
        return d.planOf(zr_show(d.handle, row.ptr, @intCast(row.len)));
    }

    /// The device's next step at `now`, once it read the inbox to its end. `current`: the copy
    /// holds every row of the log.
    pub fn next(d: *Device, now: u64, current: bool) error{OutOfMemory}!Plan {
        return d.planOf(zr_next(d.handle, now, @intFromBool(current)));
    }

    /// The remote store holds the whole file that the last `upload` of input `id` named.
    pub fn uploaded(d: *Device, id: Id) void {
        zr_uploaded(d.handle, id);
    }

    /// The row of `drop`, `refuse`, or `mark` for the list as it stands, after another process's rows
    /// took its place. No step once the input left the list.
    pub fn again(d: *const Device, row: []const u8) error{OutOfMemory}!Plan {
        return d.planOf(zr_again(d.handle, row.ptr, @intCast(row.len)));
    }

    fn planOf(d: *const Device, result: ?*Result) error{OutOfMemory}!Plan {
        const plan = result orelse return error.OutOfMemory;
        defer zr_result_free(plan);
        return .{
            .kind = @fromBackingInt(@intCast(zr_result_kind(plan))),
            .id = zr_result_id(plan),
            .value = zr_result_value(plan),
            .text = try d.gpa.dupe(u8, bytesOf(plan)),
        };
    }
};

/// The files that a prompt names.
pub const files = struct {
    /// The characters of every row of a file but its last.
    pub const piece_chars = 512 << 10;
    /// The most decoded bytes the files of one prompt hold.
    pub const max_bytes = 22 << 20;

    /// The digits of a digest.
    const digits = 64;

    /// A file as a command names it.
    pub const File = struct {
        sha256: [digits]u8,
        bytes: u32,

        /// The rows it fills.
        pub fn rows(file: File) u32 {
            const chars = std.base64.standard.Encoder.calcSize(file.bytes);
            return @intCast(std.math.divCeil(usize, chars, piece_chars) catch unreachable);
        }
    };

    /// Reads the digest and the size of `data`. Null when it is not base64.
    pub fn read(data: []const u8) ?File {
        const len = std.math.cast(u32, data.len) orelse return null;
        const result = zr_file(data.ptr, len) orelse @panic("out of memory");
        defer zr_result_free(result);
        if (zr_result_kind(result) == 1) return null;
        return .{ .sha256 = bytesOf(result)[0..digits].*, .bytes = zr_result_value(result) };
    }

    /// The files that `command` names without their data, in `arena`. A file that does not read is
    /// left out.
    pub fn named(arena: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]const File {
        const result = zr_files(command.ptr, @intCast(command.len)) orelse return error.OutOfMemory;
        defer zr_result_free(result);
        // Each file is its digest and its size in four bytes, the lowest first.
        const entry = digits + 4;
        const bytes = bytesOf(result);
        const list = try arena.alloc(File, @divExact(bytes.len, entry));
        for (list, 0..) |*file, i| {
            const at = bytes[i * entry ..][0..entry];
            file.* = .{ .sha256 = at[0..digits].*, .bytes = std.mem.readInt(u32, at[digits..], .little) };
        }
        return list;
    }

    /// Whether `text` is a digest in lowercase hex, which needs no escape in a scope.
    pub fn isDigest(text: []const u8) bool {
        if (text.len != digits) return false;
        for (text) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        };
        return true;
    }
};

/// The rules of a store served over HTTP.
pub const rules = struct {
    /// The most rows one read returns.
    pub const max_rows = 256;
    /// The most bytes one append's body holds.
    pub const max_append_bytes = 16 << 20;
    /// The most bytes one channel message holds.
    pub const max_message_bytes = 1 << 20;

    pub const Action = enum(u8) {
        not_found,
        /// A route that exists, asked with a parameter it cannot read.
        invalid,
        append,
        read,
        follow,
        /// Queues a command in the session's inbox. The server writes the row.
        send,
        wake,
        publish,
        subscribe,
        /// The other routes over one WebSocket, which the host upgrades.
        socket,
    };

    pub const Route = struct {
        action: Action,
        /// The session of a route under `/v1/sessions/<id>`, or empty for the namespace's own routes.
        session: []const u8 = "",
        /// The scope of `read` and `follow` or the topic of a channel.
        name: []const u8 = "",
        /// Where `read` and `follow` start. For `send`, the inbox rows its sender read.
        from: u32 = 0,
        limit: u32 = max_rows,
    };

    /// The route of `method` and `path`, the path after the server's own, with `query` past its `?`.
    /// Its texts stay in `arena`.
    pub fn route(
        arena: std.mem.Allocator,
        request: struct { method: []const u8, path: []const u8, query: []const u8 = "" },
    ) error{OutOfMemory}!Route {
        const arguments = .{
            request.method.ptr, @as(u32, @intCast(request.method.len)),
            request.path.ptr,   @as(u32, @intCast(request.path.len)),
            request.query.ptr,  @as(u32, @intCast(request.query.len)),
        };
        const result = @call(.auto, zr_route, arguments) orelse return error.OutOfMemory;
        defer zr_result_free(result);
        const text = try arena.dupe(u8, bytesOf(result));
        const first = std.mem.indexOfScalar(u8, text, 0).?;
        // `%00` in the path or the query puts more zero bytes into the text than the one between its
        // parts, and a session cut at the wrong one would name another session.
        const one = first == std.mem.lastIndexOfScalar(u8, text, 0).?;
        const at = if (one) first else @call(.auto, zr_route_session, arguments);
        assert(text[at] == 0);
        return .{
            .action = @fromBackingInt(@intCast(zr_result_kind(result))),
            .session = text[0..at],
            .name = text[at + 1 ..],
            .from = zr_result_value(result),
            .limit = @intCast(zr_result_id(result)),
        };
    }

    /// Where `scope` of `namespace` lives in the server's store. The caller frees it.
    pub fn place(
        gpa: std.mem.Allocator,
        namespace: []const u8,
        scope: []const u8,
    ) error{OutOfMemory}![]u8 {
        const result = zr_place(
            namespace.ptr,
            @intCast(namespace.len),
            scope.ptr,
            @intCast(scope.len),
        ) orelse return error.OutOfMemory;
        defer zr_result_free(result);
        return gpa.dupe(u8, bytesOf(result));
    }

    /// Whether a call on a scope may go on.
    pub const Verdict = enum(u32) {
        allowed,
        forbidden,
        /// The call may go on when the first row of `owner/<agent>` names the route's session.
        owned,
        /// The append is the first row of `owner/<agent>`, and must name that session.
        claims,
    };

    /// Whether a route of `session`, or of the namespace when it is empty, may read `scope`.
    pub fn mayRead(session: []const u8, scope: []const u8) Verdict {
        return zr_may_read(
            session.ptr,
            @intCast(session.len),
            scope.ptr,
            @intCast(scope.len),
        );
    }

    /// Whether an append to `scope` may land. `fence` is the inbox scope whose lease the writer names,
    /// or empty without one.
    pub fn mayAppend(session: []const u8, scope: []const u8, fence: []const u8) Verdict {
        return zr_may_append(
            session.ptr,
            @intCast(session.len),
            scope.ptr,
            @intCast(scope.len),
            fence.ptr,
            @intCast(fence.len),
        );
    }
};
