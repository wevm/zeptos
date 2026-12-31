//! The agent tree's semantics (`tree.zig`) as a wasm32-freestanding module for JavaScript hosts,
//! built by `zig build tree-wasm` into `zeptos-tree.wasm`. The host owns the sessions: one
//! engine per node from `zeptos.wasm`, each with its own store. It sends this module each
//! agent tool call and each run event, and runs the commands it returns on the node's engine.
//!
//! All sizes and pointers are u32 offsets into this module's memory. Strings are UTF-8 byte
//! ranges given as a pointer and a length. A handle is a nonzero u32, and 0 means out of memory
//! or a wrong argument. Node ids are u32, the root 0.
//!
//! Imports (`env`), each called synchronously while an export runs. None may call back into the
//! module: each queues its work for after the export returns.
//!
//! - `zt_host_post(tree, node) -> u32`: node `node` has mail. The host serves it (`zt_serve`)
//!   after the export returns. 1 when the host can run the node, else 0, which closes a child
//!   just spawned.
//! - `zt_host_kick(tree, node)`: the node was told to interrupt or close. The host serves it,
//!   so its running turn gets its cancel, and stops what its session waits on.
//! - `zt_host_stop(tree, node)`: stops the node's session. It must have stopped when this
//!   returns: the host closes its engine and drops what it runs.
//! - `zt_host_save(tree, row_ptr, row_len)`: a row for the tree's log.
//!
//! Exports:
//!
//! - `zt_allocate(len) -> ptr` and `zt_free(ptr, len)`: memory for arguments.
//! - `zt_open(max_depth, max_nodes, policy_ptr, policy_len, flags, labels_ptr, labels_len) -> tree`: a tree
//!   whose root is node 0. `policy` is empty for the default policy, or 8 bytes: `max_up` and
//!   `max_down` for `delegate`, `interrupt`, `close`, and `budget`, in that order. `flags` has
//!   bit 0 set for the agent tools' relative forms (D-7), and the bits above it hold the root's
//!   harness, which every node on the root's provider runs: 0 claude, 1 codex, 2 grok, 3 generic,
//!   4 gemini, 5 plain. A JavaScript caller that omits it passes 0, a claude tree without relative
//!   forms. `labels` is a JSON array of the labels that `spawn_agent` takes, or empty for none.
//!   `zt_close(tree)` frees it.
//! - `zt_call(tree, caller, name_ptr, name_len, input_ptr, input_len, model_ptr, model_len,
//!   effort_ptr, effort_len, random_ptr, hand_ptr, hand_len, place_ptr, place_len) -> result`:
//!   one agent tool call. `input` is the JSON the model sent, `model` and `effort` the caller's,
//!   and `random` 16 bytes for a spawned child's session id. `place` is where the host puts the
//!   child of a `spawn_agent` call, as `placeOf` reads it, or empty for the caller's provider.
//!   Kind 0 is the answer (`zt_result_error` says
//!   whether it is an error). Kind 1 is an `interrupt_agent` of node
//!   `zt_result_value`: the host waits until that node no longer runs or its session stopped,
//!   then answers with `zt_report(tree, caller, node)`.
//! - `zt_serve(tree, node, idle) -> result`: the node's mail as engine commands, each followed
//!   by a NUL byte. `idle` is 1 when its engine runs no turn. Kind 1 means a `cancel` goes
//!   first.
//! - `zt_run(tree, node, event_ptr, event_len)`: run events and final assistant messages.
//! - `zt_fail(tree, node, text_ptr, text_len)`: the node's session failed. Its turn fails and
//!   it closes, so its next `zt_serve` asks for a cancel and the host stops it.
//! - `zt_settings(tree, node, root_ptr, root_len) -> result`: a child's settings commands, each
//!   followed by a NUL byte, from the root's `settings` command without its closing brace.
//! - `zt_restore(tree, rows_ptr, rows_len, journals_ptr, journals_len) -> u32`: rebuilds a new
//!   tree from its log before any child runs, then routes each completion a parent's journal
//!   does not hold, as mail. `rows` are the log's rows in order, and `journals` the entries of
//!   the root's and each child's journal, each record a little-endian u32 length and its bytes.
//!   A journal record starts with its node's id as a little-endian u32. 0 when it restored, 1
//!   when the log is corrupt, 2 when out of memory.
//! - `zt_retask(tree, node) -> u32`: a restored running child whose journal is empty gets its
//!   task again, ahead of its mail. 0 when done.
//! - `zt_resumed(tree, node)`: a restored child's engine resumed without a turn to go on with.
//!   A running child with no mail ended its turn before the host stopped, so it finishes on
//!   what the log saved.
//! - `zt_close_node(tree, node) -> u32`: closes a subtree for the host, leaves first. 0 when it
//!   closed, else 1 plus the core's refusal.
//! - `zt_message(tree, node, prompt_ptr, prompt_len, steer) -> u32`: sends the host's prompt to
//!   child `node` (`Table.hostMessage`), a conversation whose result stays with the child, or
//!   into its running turn when `steer` is 1. 0 when it was
//!   sent, else 1 plus the core's refusal.
//! - `zt_submit` adds a caller request id and optional completion JSON to `zt_message`.
//! - `zt_withdraw` takes a caller request id and returns 1 only if it removed queued mail.
//! - `zt_status(tree, node) -> u32`: the node's status, in `core.tree.Status` order: pending,
//!   running, completed, interrupted, failed, closing, closed.
//! - `zt_interrupting(tree, caller, node) -> u32`: 1 while the `interrupt_agent` of `caller` on
//!   `node` still waits: `node` runs and `caller` was not told to interrupt or close, else 0.
//! - `zt_snapshot(tree) -> result`: every node as JSON, the root first: `id`, `parent` (null for
//!   the root), `depth`, `status`, `mode`, `prompt`, `session`, `provider` (empty for the root's),
//!   `model` (empty for the root), and `harness`.
//! - `zt_page(tree, start, limit, depth)` returns the same shape from an inclusive node id.
//! - Result accessors: `zt_result_kind`, `zt_result_error`, `zt_result_value`, `zt_result_ptr`,
//!   `zt_result_len`, and `zt_result_free`.
const std = @import("std");
const core = @import("core");
const semantics = @import("tree.zig");

const tree = core.tree;
const Id = tree.Id;
const gpa = @import("wasm_heap").allocator(512 << 10);
const assert = std.debug.assert;

// Swift callbacks take native addresses. Wasm imports the same callbacks from env.
const Address = if (@bitSizeOf(*u8) == 32) u32 else u64;
const library: ?[]const u8 = if (Address == u32) "env" else null;
const zt_host_post = @extern(*const fn (Address, u32) callconv(.c) u32, .{
    .name = "zt_host_post",
    .library_name = library,
});
const zt_host_kick = @extern(*const fn (Address, u32) callconv(.c) void, .{
    .name = "zt_host_kick",
    .library_name = library,
});
const zt_host_stop = @extern(*const fn (Address, u32) callconv(.c) void, .{
    .name = "zt_host_stop",
    .library_name = library,
});
const zt_host_save = @extern(*const fn (Address, [*]const u8, u32) callconv(.c) void, .{
    .name = "zt_host_save",
    .library_name = library,
});

const Handle = struct {
    table: semantics.Table,
    /// Holds the labels of the table's config.
    labels: std.heap.ArenaAllocator,
};

const Result = struct {
    kind: u32 = 0,
    err: bool = false,
    value: u32 = 0,
    text: []u8 = &.{},
};

fn id(ctx: ?*anyopaque) Address {
    return @intCast(@intFromPtr(ctx.?));
}

fn post(ctx: ?*anyopaque, node: Id) bool {
    return zt_host_post(id(ctx), node) != 0;
}

fn kick(ctx: ?*anyopaque, node: Id) void {
    zt_host_kick(id(ctx), node);
}

fn stop(ctx: ?*anyopaque, node: Id) void {
    zt_host_stop(id(ctx), node);
}

fn save(ctx: ?*anyopaque, row: []const u8) void {
    zt_host_save(id(ctx), row.ptr, @intCast(row.len));
}

fn bytesOf(ptr: ?[*]const u8, len: u32) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

fn result(r: Result) ?*Result {
    // A result's kind is a flag: an interrupt or a cancel.
    assert(r.kind <= 1);
    if (r.kind == 0) assert(r.value == 0);
    const out = gpa.create(Result) catch {
        gpa.free(r.text);
        return null;
    };
    out.* = r;
    return out;
}

fn text(kind: u32, err: bool, value: u32, bytes: []const u8) ?*Result {
    return result(
        .{
            .kind = kind,
            .err = err,
            .value = value,
            .text = gpa.dupe(u8, bytes) catch return null,
        },
    );
}

fn live(handle: ?*Handle, node: u32) ?*Handle {
    const h = handle orelse return null;
    return if (node < h.table.state.count) h else null;
}

export fn zt_allocate(len: u32) ?[*]u8 {
    const bytes = gpa.alloc(u8, len) catch return null;
    assert(bytes.len == len);
    return bytes.ptr;
}

export fn zt_free(ptr: ?[*]u8, len: u32) void {
    const p = ptr orelse return;
    gpa.free(p[0..len]);
}

export fn zt_open(
    max_depth: u32,
    max_nodes: u32,
    policy_ptr: ?[*]const u8,
    policy_len: u32,
    flags: u32,
    labels_ptr: ?[*]const u8,
    labels_len: u32,
) ?*Handle {
    const bytes = bytesOf(policy_ptr, policy_len) orelse return null;
    const harness = std.enums.fromInt(semantics.Harness, flags >> 1) orelse return null;
    if (max_depth > std.math.maxInt(
        u8,
    ) or max_nodes == 0 or (bytes.len != 0 and bytes.len != 8)) return null;
    var policy: tree.Policy = .{};
    if (bytes.len == 8) inline for (.{
        "delegate",
        "interrupt",
        "close",
        "budget",
    }, 0..) |name, i| {
        @field(policy, name) = .{ .max_up = bytes[2 * i], .max_down = bytes[2 * i + 1] };
    };
    const labels = bytesOf(labels_ptr, labels_len) orelse return null;
    const h = gpa.create(Handle) catch return null;
    h.* = .{ .table = undefined, .labels = .init(gpa) };
    const listed = readLabels(h.labels.allocator(), labels) catch {
        h.labels.deinit();
        gpa.destroy(h);
        return null;
    };
    h.table = semantics.Table.init(gpa, .{
        .max_depth = @intCast(max_depth),
        .policy = policy,
        .max_nodes = max_nodes,
        .relative_addressing = flags & 1 != 0,
        .harness = harness,
        .labels = listed,
    }, .{
        .ctx = @ptrFromInt(@intFromPtr(h)),
        .post = post,
        .kick = kick,
        .stop = stop,
        .save = save,
    }) catch {
        h.labels.deinit();
        gpa.destroy(h);
        return null;
    };
    assert(h.table.nodes.len == max_nodes);
    assert(h.table.state.count <= max_nodes);
    return h;
}

/// The labels in `bytes`, a JSON array of strings, copied into `arena`. It reads a `Value`, as every
/// other parse here does, since a parser of another type adds 15 KB to the module.
fn readLabels(arena: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    if (bytes.len == 0) return &.{};
    // The caller frees its bytes when `zt_open` returns.
    const value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        bytes,
        .{ .allocate = .alloc_always },
    );
    if (value != .array) return error.InvalidLabels;
    const labels = try arena.alloc([]const u8, value.array.items.len);
    for (labels, value.array.items) |*label, item| {
        if (item != .string) return error.InvalidLabels;
        label.* = item.string;
    }
    return labels;
}

export fn zt_close(handle: ?*Handle) void {
    const h = handle orelse return;
    h.table.deinit();
    h.labels.deinit();
    gpa.destroy(h);
}

export fn zt_call(
    handle: ?*Handle,
    caller: u32,
    name_ptr: ?[*]const u8,
    name_len: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
    model_ptr: ?[*]const u8,
    model_len: u32,
    effort_ptr: ?[*]const u8,
    effort_len: u32,
    random_ptr: ?[*]const u8,
    hand_ptr: ?[*]const u8,
    hand_len: u32,
    place_ptr: ?[*]const u8,
    place_len: u32,
) ?*Result {
    const h = live(handle, caller) orelse return null;
    const name = bytesOf(name_ptr, name_len) orelse return null;
    const input = bytesOf(input_ptr, input_len) orelse return null;
    const model = bytesOf(model_ptr, model_len) orelse return null;
    const effort = bytesOf(effort_ptr, effort_len) orelse return null;
    const hand = bytesOf(hand_ptr, hand_len) orelse return null;
    const random = (random_ptr orelse return null)[0..16].*;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const place = placeOf(
        arena,
        bytesOf(place_ptr, place_len) orelse return null,
    ) orelse return null;
    const outcome = h.table.call(
        arena,
        caller,
        name,
        input,
        .{ .model = model, .effort = effort, .random = random, .hand = hand, .place = place },
    ) catch return null;
    return switch (outcome) {
        .answer => |a| text(0, a.err, 0, a.text),
        .interrupt => |node| interrupted: {
            // The table blocks a call only on a node it holds.
            assert(node < h.table.state.count);
            break :interrupted text(1, false, node, "");
        },
    };
}

/// Reads where the host puts the child of a `spawn_agent` call: the name of a `Table.Place` in
/// `kind`, with the `provider` of `other` and `elsewhere`, and the `harness` of `other`. Empty is
/// the parent's provider. Null when the host wrote another form.
fn placeOf(arena: std.mem.Allocator, bytes: []const u8) ?semantics.Table.Place {
    if (bytes.len == 0) return .parent;
    const place = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    if (place != .object) return null;
    const kind = place.object.get("kind") orelse return null;
    if (kind != .string) return null;
    const Kind = std.meta.Tag(semantics.Table.Place);
    switch (std.meta.stringToEnum(Kind, kind.string) orelse return null) {
        inline .parent, .unknown, .no_model, .unserved => |tag| return tag,
        .elsewhere => {
            const provider = place.object.get("provider") orelse return null;
            return if (provider == .string) .{ .elsewhere = provider.string } else null;
        },
        .other => return .{ .other = placement(place.object) orelse return null },
    }
}

/// The `provider` and `harness` members of `object`, or null without both.
fn placement(object: std.json.ObjectMap) ?semantics.Table.Placement {
    const provider = object.get("provider") orelse return null;
    const harness = object.get("harness") orelse return null;
    if (provider != .string or harness != .string) return null;
    return .{
        .id = provider.string,
        .harness = std.meta.stringToEnum(semantics.Harness, harness.string) orelse return null,
    };
}

/// A positive id identifies the child. Negative codes distinguish conflict, invalid input,
/// unknown parent and the tree's refusal codes. The model tool surface cannot request this path.
export fn zt_create_child(
    handle: ?*Handle,
    parent: u32,
    input_ptr: ?[*]const u8,
    input_len: u32,
    model_ptr: ?[*]const u8,
    model_len: u32,
    effort_ptr: ?[*]const u8,
    effort_len: u32,
    random_ptr: ?[*]const u8,
    hand_ptr: ?[*]const u8,
    hand_len: u32,
) i32 {
    const h = live(handle, parent) orelse return -3;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const bytes = bytesOf(input_ptr, input_len) orelse return -2;
    const input = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch
        return -2;
    if (input != .object) return -2;
    const key = input.object.get("request_id") orelse return -2;
    const prompt = input.object.get("prompt") orelse return -2;
    if (key != .string or prompt != .string) return -2;
    var options: semantics.Table.ChildOptions = .{};
    inline for (.{ "model", "hand" }) |name| {
        if (input.object.get(name)) |v| {
            if (v != .string or v.string.len == 0) return -2;
            @field(options, name) = v.string;
        }
    }
    if (input.object.contains("provider"))
        options.provider = placement(input.object) orelse return -2;
    if (input.object.get("mode")) |v| {
        if (v != .string) return -2;
        options.mode = std.meta.stringToEnum(@TypeOf(options.mode), v.string) orelse return -2;
    }
    if (input.object.get("completion")) |v| {
        options.completion = semantics.Table.parseTargets(arena.allocator(), v) orelse return -2;
    }
    const creation = h.table.createChild(parent, key.string, prompt.string, .{
        .options = options,
        .model = bytesOf(model_ptr, model_len) orelse return -2,
        .effort = bytesOf(effort_ptr, effort_len) orelse return -2,
        .hand = bytesOf(hand_ptr, hand_len) orelse return -2,
        .random = (random_ptr orelse return -2)[0..16].*,
    }) catch |e| return switch (e) {
        error.Conflict => -1,
        error.InvalidCommand => -2,
        error.UnknownChild => -3,
        error.OutOfMemory => -4 - @as(i32, @backingInt(tree.Refusal.full)),
    };
    return switch (creation) {
        .created => |node| @intCast(node),
        .refused => |r| -4 - @as(i32, @backingInt(r)),
        .failed => -4 - @as(i32, @backingInt(tree.Refusal.full)),
    };
}

export fn zt_retain(handle: ?*Handle, node: u32) u32 {
    const h = live(handle, node) orelse return 1;
    h.table.retain(node) catch |err| return switch (err) {
        error.UnknownChild => 1,
        error.ChildRefused => 2,
        error.OutOfMemory => 3,
    };
    return 0;
}

export fn zt_report(handle: ?*Handle, caller: u32, node: u32) ?*Result {
    const h = live(handle, caller) orelse return null;
    if (node >= h.table.state.count) return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const answer = h.table.report(arena_state.allocator(), caller, node) catch return null;
    return text(0, false, 0, answer);
}

export fn zt_serve(handle: ?*Handle, node: u32, idle: u32) ?*Result {
    const h = live(handle, node) orelse return null;
    var mail = h.table.serve(node, idle != 0) catch return null;
    defer mail.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    for (mail.commands.items) |command| {
        out.appendSlice(gpa, command) catch return null;
        out.append(gpa, 0) catch return null;
    }
    // Each command ends with a NUL.
    assert(out.items.len >= mail.commands.items.len);
    if (out.items.len > 0) assert(out.items[out.items.len - 1] == 0);
    return result(
        .{ .kind = @intFromBool(mail.cancel), .text = out.toOwnedSlice(gpa) catch return null },
    );
}

export fn zt_run(handle: ?*Handle, node: u32, event_ptr: ?[*]const u8, event_len: u32) void {
    const h = live(handle, node) orelse return;
    const event = bytesOf(event_ptr, event_len) orelse return;
    if (node == 0) return h.table.onTurn(node, event);
    h.table.onRun(node, event);
}

export fn zt_fail(handle: ?*Handle, node: u32, text_ptr: ?[*]const u8, text_len: u32) void {
    const h = live(handle, node) orelse return;
    if (node == 0) return;
    h.table.fail(node, bytesOf(text_ptr, text_len) orelse return);
}

export fn zt_settings(
    handle: ?*Handle,
    node: u32,
    root_ptr: ?[*]const u8,
    root_len: u32,
) ?*Result {
    const h = live(handle, node) orelse return null;
    const root = bytesOf(root_ptr, root_len) orelse return null;
    var out: std.Io.Writer.Allocating = .init(gpa);
    h.table.writeSettings(&out.writer, node, root) catch {
        out.deinit();
        return null;
    };
    return result(.{ .text = out.toOwnedSlice() catch return null });
}

/// Splits `blob`, records of a little-endian u32 length and that many bytes, into `out`, which
/// borrows `blob`. False when a length runs past the end.
fn split(blob: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!bool {
    // The bytes not split yet.
    var rest = blob;
    while (rest.len > 0) {
        if (rest.len < 4) return false;
        const len = std.mem.readInt(u32, rest[0..4], .little);
        rest = rest[4..];
        if (rest.len < len) return false;
        try out.append(gpa, rest[0..len]);
        rest = rest[len..];
    }
    assert(rest.len == 0);
    return true;
}

export fn zt_restore(
    handle: ?*Handle,
    rows_ptr: ?[*]const u8,
    rows_len: u32,
    journals_ptr: ?[*]const u8,
    journals_len: u32,
) u32 {
    const h = handle orelse return 1;
    var rows: std.ArrayList([]const u8) = .empty;
    defer rows.deinit(gpa);
    var journals: std.ArrayList([]const u8) = .empty;
    defer journals.deinit(gpa);
    // Each journal record is a node id, as four bytes, then one of that node's entries.
    const fine = (split(bytesOf(rows_ptr, rows_len) orelse return 1, &rows) catch return 2) and
        (split(bytesOf(journals_ptr, journals_len) orelse return 1, &journals) catch return 2);
    if (!fine) return 1;
    for (journals.items) |j| if (j.len < 4) return 1;
    const Journals = struct {
        items: []const []const u8,
        fn load(j: @This(), node: Id, entries: *std.ArrayList([]u8)) void {
            for (j.items) |item| {
                if (std.mem.readInt(u32, item[0..4], .little) != node) continue;
                const copy = gpa.dupe(u8, item[4..]) catch return;
                entries.append(gpa, copy) catch return gpa.free(copy);
            }
        }
    };
    h.table.restore(
        rows.items,
        Journals{ .items = journals.items },
        Journals.load,
    ) catch |err| return switch (err) {
        error.Corrupt => 1,
        error.OutOfMemory => 2,
    };
    assert(h.table.state.count <= h.table.nodes.len);
    return 0;
}

export fn zt_retask(handle: ?*Handle, node: u32) u32 {
    const h = live(handle, node) orelse return 1;
    if (node == 0) return 1;
    h.table.retask(node) catch return 1;
    return 0;
}

export fn zt_resumed(handle: ?*Handle, node: u32) void {
    const h = live(handle, node) orelse return;
    if (node == 0) return;
    if (h.table.nodes[node].status == .running and
        h.table.agents[node].mail.items.len == 0) h.table.finish(node);
}

export fn zt_close_node(handle: ?*Handle, node: u32) u32 {
    const h = handle orelse return 1;
    if (node == 0) return 1 + @as(u32, @backingInt(tree.Refusal.self));
    const refused = h.table.closeSubtree(
        tree.host,
        node,
        null,
    ) catch return 1 + @as(u32, @backingInt(tree.Refusal.full));
    return if (refused) |r| 1 + @as(u32, @backingInt(r)) else 0;
}

export fn zt_message(
    handle: ?*Handle,
    node: u32,
    prompt_ptr: ?[*]const u8,
    prompt_len: u32,
    steer: u32,
) u32 {
    const h = handle orelse return 1;
    const prompt = bytesOf(prompt_ptr, prompt_len) orelse return 1;
    const refused = h.table.hostMessage(
        node,
        prompt,
        steer == 1,
    ) catch return 1 + @as(u32, @backingInt(tree.Refusal.full));
    return if (refused) |r| 1 + @as(u32, @backingInt(r)) else 0;
}

export fn zt_submit(
    handle: ?*Handle,
    node: u32,
    prompt_ptr: ?[*]const u8,
    prompt_len: u32,
    steer: u32,
    request_ptr: ?[*]const u8,
    request_len: u32,
    completion_ptr: ?[*]const u8,
    completion_len: u32,
) u32 {
    const h = live(handle, node) orelse return 1;
    const prompt = bytesOf(prompt_ptr, prompt_len) orelse return 1;
    const request = bytesOf(request_ptr, request_len) orelse return 1;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const completion: ?semantics.Table.Completion = if (completion_len == 0) null else blk: {
        const bytes = bytesOf(completion_ptr, completion_len) orelse return 1;
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch return 1;
        break :blk semantics.Table.parseTargets(arena.allocator(), value) orelse return 1;
    };
    const refused = h.table.submit(node, prompt, steer == 1, request, completion) catch
        return 1 + @as(u32, @backingInt(tree.Refusal.full));
    return if (refused) |r| 1 + @as(u32, @backingInt(r)) else 0;
}

export fn zt_withdraw(
    handle: ?*Handle,
    node: u32,
    request_ptr: ?[*]const u8,
    request_len: u32,
) u32 {
    const h = live(handle, node) orelse return 0;
    const request = bytesOf(request_ptr, request_len) orelse return 0;
    return @intFromBool(h.table.withdraw(node, request));
}

export fn zt_status(handle: ?*Handle, node: u32) u32 {
    const h = live(handle, node) orelse return @backingInt(tree.Status.closed);
    return @backingInt(h.table.nodes[node].status);
}

export fn zt_interrupting(handle: ?*Handle, caller: u32, node: u32) u32 {
    const h = live(handle, node) orelse return 0;
    if (live(handle, caller) == null) return 0;
    return @intFromBool(h.table.interrupting(caller, node));
}

export fn zt_snapshot(handle: ?*Handle) ?*Result {
    return zt_page(handle, 0, std.math.maxInt(u32), std.math.maxInt(u8));
}

export fn zt_page(handle: ?*Handle, start: u32, limit: u32, depth: u32) ?*Result {
    const h = handle orelse return null;
    var out: std.Io.Writer.Allocating = .init(gpa);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    const t = &h.table;
    (struct {
        fn write(j: *std.json.Stringify, table: *const semantics.Table, first: Id, max: u32, deepest: u32) std.Io.Writer.Error!void {
            try j.beginArray();
            var left = max;
            var i = first;
            while (i < table.state.count and left != 0) : (i += 1) {
                const n = table.nodes[i];
                if (n.depth > deepest) continue;
                left -= 1;
                const a = &table.agents[i];
                try j.beginObject();
                try j.objectField("id");
                try j.write(i);
                try j.objectField("parent");
                if (n.parent == tree.none) try j.write(null) else try j.write(n.parent);
                try j.objectField("depth");
                try j.write(n.depth);
                try j.objectField("status");
                try j.write(@tagName(n.status));
                try j.objectField("mode");
                try j.write(@as([]const u8, if (i == 0 or a.foreground) "foreground" else "background"));
                try j.objectField("prompt");
                try j.write(a.task);
                try j.objectField("session");
                try j.write(if (i == 0) "" else @as([]const u8, &a.session));
                try j.objectField("provider");
                try j.write(a.provider);
                try j.objectField("model");
                try j.write(a.model);
                try j.objectField("harness");
                try j.write(@tagName(table.harnessOf(i)));
                if (a.label.len != 0) {
                    try j.objectField("label");
                    try j.write(a.label);
                }
                try j.endObject();
            }
            try j.endArray();
        }
    }).write(&s, t, start, limit, depth) catch {
        out.deinit();
        return null;
    };
    return result(.{ .text = out.toOwnedSlice() catch return null });
}

export fn zt_result_kind(r: ?*const Result) u32 {
    return (r orelse return 0).kind;
}

export fn zt_result_error(r: ?*const Result) u32 {
    return @intFromBool((r orelse return 0).err);
}

export fn zt_result_value(r: ?*const Result) u32 {
    return (r orelse return 0).value;
}

export fn zt_result_ptr(r: ?*const Result) ?[*]const u8 {
    return (r orelse return null).text.ptr;
}

export fn zt_result_len(r: ?*const Result) u32 {
    return @intCast((r orelse return 0).text.len);
}

export fn zt_result_free(r: ?*Result) void {
    const out = r orelse return;
    gpa.free(out.text);
    gpa.destroy(out);
}
