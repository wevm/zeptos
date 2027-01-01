//! The files of a shared session's prompts in a store (`src/remote/files.blood`, `specs/009-follow`
//! F10): a device writes a prompt's files into its own store, its follower copies them to the
//! remote one, and the process that runs the session joins them for the engine.
const std = @import("std");
const core = @import("core");
const remote = @import("remote");
const Session = @import("session.zig").Session;
const Store = @import("store.zig").Store;

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const files = remote.files;

/// Rows read at a time, about the most one answer of a store server holds.
const page = 8;

/// The scope of the file `sha256` of session `id`.
pub fn scopeOf(arena: Allocator, id: []const u8, sha256: []const u8) error{OutOfMemory}![]u8 {
    return arena.print("file/{s}/{s}", .{ id, sha256 });
}

/// An attachment as a command names it.
pub const Named = struct {
    media_type: []const u8,
    name: []const u8,
    sha256: []const u8,
    bytes: u32,
};

pub const KeepError = Store.Error || error{ InvalidCommand, TooLarge };

/// Writes the files of a prompt to session `id`'s scopes in `store`, and returns how the command
/// names them, in `arena`.
pub fn keep(
    arena: Allocator,
    store: Store,
    id: []const u8,
    list: []const Session.Attachment,
) KeepError![]const Named {
    const named = try arena.alloc(Named, list.len);
    var total: u64 = 0;
    for (list, named) |attachment, *out| {
        const file = files.read(attachment.data) orelse return error.InvalidCommand;
        total += file.bytes;
        if (total > files.max_bytes) return error.TooLarge;
        out.* = .{
            .media_type = attachment.media_type,
            .name = attachment.name,
            .sha256 = try arena.dupe(u8, &file.sha256),
            .bytes = file.bytes,
        };
    }
    for (list, named) |attachment, file|
        try write(store, try scopeOf(arena, id, file.sha256), attachment.data);
    return named;
}

fn write(store: Store, scope: []const u8, data: []const u8) Store.Error!void {
    var at: u32 = 0;
    var from: usize = 0;
    while (from < data.len) : (at += 1) {
        const piece = data[from..@min(data.len, from + files.piece_chars)];
        // A row that stands there already is this one.
        store.append(store.ctx, scope, at, &.{piece}) catch |err|
            if (err != error.Conflict) return err;
        from += piece.len;
    }
}

/// How many of a file's `rows` rows `store` holds. The rows are too long to read them all, and most
/// scopes are empty, so it probes the first one and then halves the rest.
pub fn held(gpa: Allocator, store: Store, scope: []const u8, rows: u32) Store.Error!u32 {
    assert(rows > 0);
    var low: u32 = 0;
    var high = rows;
    while (low < high) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const middle = if (low == 0 and high == rows) 0 else low + (high - low) / 2;
        const found = try store.read(store.ctx, scope, middle, 1, arena.allocator());
        if (found.len > 0) low = middle + 1 else high = middle;
    }
    return low;
}

/// The file `sha256` of session `id` as base64, or null when `store` does not hold all of it.
pub fn load(
    arena: Allocator,
    store: Store,
    id: []const u8,
    sha256: []const u8,
) Store.Error!?[]const u8 {
    if (!files.isDigest(sha256)) return null;
    const scope = try scopeOf(arena, id, sha256);
    var data: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    while (data.items.len <= max_chars) {
        const rows = try store.read(store.ctx, scope, at, page, arena);
        for (rows) |row| try data.appendSlice(arena, row);
        at += @intCast(rows.len);
        if (rows.len < page) break;
    }
    const file = files.read(data.items) orelse return null;
    return if (std.mem.eql(u8, &file.sha256, sha256)) data.items else null;
}

/// The longest file of a prompt in base64.
const max_chars = std.base64.standard.Encoder.calcSize(files.max_bytes);

/// Copies the rows of the file `sha256` that `to` lacks. A copy that was cut goes on from there.
pub fn copy(gpa: Allocator, from: Store, to: Store, id: []const u8, sha256: []const u8) !void {
    if (!files.isDigest(sha256)) return;
    var names: std.heap.ArenaAllocator = .init(gpa);
    defer names.deinit();
    const scope = try scopeOf(names.allocator(), id, sha256);
    const most = max_chars / files.piece_chars + 1;
    var at = try held(gpa, to, scope, most);
    while (at < most) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const rows = try from.read(from.ctx, scope, at, page, arena.allocator());
        if (rows.len == 0) return;
        to.append(to.ctx, scope, at, rows) catch |err| if (err != error.Conflict) return err;
        at += @intCast(rows.len);
    }
}

/// The most a journal record holds besides its prompt and its files.
const framing = 4096;

/// `command` with the data of the files it names, in `arena`, as the engine reads it.
pub const Filled = union(enum) {
    command: []const u8,
    refused: enum { invalid_command, too_large },
};

/// Joins the files that a `send` command names, from session `id`'s scopes in `store`. Refuses a
/// file that is missing or that does not match its digest or its size, and a prompt past what one
/// request or one row of `store` holds.
pub fn fill(
    arena: Allocator,
    store: Store,
    id: []const u8,
    command: []const u8,
) Store.Error!Filled {
    var total: u64 = 0;
    const list = try files.named(arena, command);
    for (list) |file| total += file.bytes;
    // A journal record holds the prompt and the files in base64, and a store keeps the record in
    // base64 too. A prompt's text in JSON is never shorter than in the record.
    const record = command.len + total * 4 / 3 + framing;
    if (total > files.max_bytes or record * 4 / 3 > store.max_row_bytes)
        return .{ .refused = .too_large };
    if (list.len == 0) return .{ .command = command };
    const invalid: Filled = .{ .refused = .invalid_command };
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, command, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else invalid;
    for (value.object.getPtr("attachments").?.array.items) |*item| {
        if (item.* != .object) return invalid;
        if (item.object.get("data") != null) continue;
        const digest = item.object.get("sha256") orelse return invalid;
        if (digest != .string) return invalid;
        const data = try load(arena, store, id, digest.string) orelse return invalid;
        // The checks above counted the size that the command claims.
        const bytes = item.object.get("bytes") orelse return invalid;
        const length = std.base64.standard.Decoder.calcSizeForSlice(data) catch return invalid;
        if (bytes != .integer or bytes.integer != length) return invalid;
        try item.object.put(arena, "data", .{ .string = data });
    }
    return .{ .command = try std.json.Stringify.valueAlloc(arena, value, .{}) };
}
