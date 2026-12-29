//! Live deltas over a channel: the brain publishes a reply's text while the model writes it, and
//! following devices show it before the message reaches the log. After the TypeScript package's
//! `internal/Live.ts`, on the same topic, `sessions/<id>/live`, with the same messages. An agent is
//! a session of its own, so its text goes out on the topic of its own session id:
//! `{"from":ID,"deltas":[{"at":N,"event":EVENT}]}`. `event` is a delta in the engine's wire format,
//! and `at` counts the text before it in UTF-16 code units, as JavaScript counts a string.
//!
//! A channel may lose, repeat, or reorder messages, so a follower shows only the piece that
//! follows what it has. After a gap it waits for the whole message.
const std = @import("std");
const host = @import("host");
const event_mod = @import("event.zig");

const assert = std.debug.assert;
const Event = event_mod.Event;

/// The text a delta belongs to: a request's model call, or one tool call's input.
const Lengths = struct {
    gpa: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(u64) = .empty,

    fn deinit(l: *Lengths) void {
        l.clear();
        l.map.deinit(l.gpa);
    }

    /// Forgets every text, once the request they belong to ended.
    fn clear(l: *Lengths) void {
        var keys = l.map.keyIterator();
        while (keys.next()) |key| l.gpa.free(key.*);
        l.map.clearRetainingCapacity();
    }

    /// The length of the event's text so far.
    fn of(l: *Lengths, event: Event) error{OutOfMemory}!*u64 {
        const piece = Piece.of(event).?;
        const key = try l.gpa.print("{s}\x00{d}\x00{s}", .{
            event.request_id, piece.index, piece.call,
        });
        const found = l.map.getOrPut(l.gpa, key) catch |err| {
            l.gpa.free(key);
            return err;
        };
        if (found.found_existing) l.gpa.free(key) else found.value_ptr.* = 0;
        return found.value_ptr;
    }
};

const Piece = struct {
    index: u32,
    call: []const u8,
    text: []const u8,

    fn of(event: Event) ?Piece {
        return switch (event.payload) {
            .assistant_delta => |p| .{ .index = p.model_call_index, .call = "", .text = p.text },
            .tool_input_delta => |p| .{
                .index = p.model_call_index,
                .call = p.call_id,
                .text = p.text,
            },
            else => null,
        };
    }
};

/// The texts of one session that its log does not hold yet. A device that subscribes in the middle
/// of one gets it from its start.
pub const Texts = struct {
    /// Names the brain that writes them.
    from: [36]u8,
    all: std.ArrayList(Text) = .empty,

    const Text = struct {
        /// The request and the piece's names. Its text is `text`.
        event: Event,
        at: u64,
        text: std.ArrayList(u8) = .empty,

        fn deinit(t: *Text, gpa: std.mem.Allocator) void {
            gpa.free(t.event.request_id);
            if (t.event.payload == .tool_input_delta) {
                gpa.free(t.event.payload.tool_input_delta.call_id);
                gpa.free(t.event.payload.tool_input_delta.tool);
            }
            t.text.deinit(gpa);
        }
    };

    pub fn deinit(t: *Texts, gpa: std.mem.Allocator) void {
        for (t.all.items) |*text| text.deinit(gpa);
        t.all.deinit(gpa);
    }

    /// Adds a delta whose text starts at `at`. A retried attempt goes on counting from the text of the
    /// failed one. A new device drops a text that does not start at 0, so none is kept.
    pub fn add(t: *Texts, gpa: std.mem.Allocator, event: Event, at: u64) error{OutOfMemory}!void {
        const piece = Piece.of(event).?;
        for (t.all.items) |*text| {
            const known = Piece.of(text.event).?;
            if (known.index == piece.index and std.mem.eql(u8, known.call, piece.call) and
                std.mem.eql(u8, text.event.request_id, event.request_id))
                return text.text.appendSlice(gpa, piece.text);
        }
        if (at > 0) return;
        try t.all.ensureUnusedCapacity(gpa, 1);
        var own = event;
        own.request_id = try gpa.dupe(u8, event.request_id);
        errdefer gpa.free(own.request_id);
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        try text.appendSlice(gpa, piece.text);
        if (own.payload == .tool_input_delta) {
            const p = &own.payload.tool_input_delta;
            p.call_id = try gpa.dupe(u8, p.call_id);
            errdefer gpa.free(p.call_id);
            p.tool = try gpa.dupe(u8, p.tool);
        }
        t.all.appendAssumeCapacity(.{ .event = own, .at = at, .text = text });
    }

    /// The channel message of text `i`, which the caller frees.
    pub fn message(t: *const Texts, gpa: std.mem.Allocator, i: usize) error{OutOfMemory}![]u8 {
        const text = &t.all.items[i];
        var event = text.event;
        switch (event.payload) {
            .assistant_delta => |*p| p.text = text.text.items,
            .tool_input_delta => |*p| p.text = text.text.items,
            else => unreachable,
        }
        return print(gpa, &t.from, text.at, event);
    }
};

/// Whether the event ends the texts that its session was writing. The log now holds them, or the
/// model writes them again.
pub fn ends(event: Event) bool {
    return switch (event.payload) {
        .assistant_message,
        .tool_call,
        .model_attempt_retrying,
        .run_completed,
        .run_failed,
        => true,
        else => false,
    };
}

/// A live delta on its way to the channel.
pub const Sent = struct {
    /// How many code units of its text come before it.
    at: u64,
    bytes: []u8,
};

/// The brain's side, for the session and its agents.
pub const Publisher = struct {
    gpa: std.mem.Allocator,
    /// The texts of each agent that has an open request, by its id. The session is 0.
    lengths: std.AutoHashMapUnmanaged(u32, Lengths) = .empty,
    /// Names the process, so it ignores its own messages.
    from: [36]u8,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) error{OutOfMemory}!Publisher {
        return .{ .gpa = gpa, .from = host.uuid(io) };
    }

    pub fn deinit(p: *Publisher) void {
        var all = p.lengths.valueIterator();
        while (all.next()) |lengths| lengths.deinit();
        p.lengths.deinit(p.gpa);
    }

    /// The channel message of a live delta, or null for another event. The caller frees its bytes.
    pub fn message(p: *Publisher, event: Event) error{OutOfMemory}!?Sent {
        const piece = Piece.of(event) orelse {
            if (event.payload == .run_completed or event.payload == .run_failed) {
                var ended = p.lengths.fetchRemove(event.agent) orelse return null;
                ended.value.deinit();
            }
            return null;
        };
        if (!event.live) return null;
        const lengths = try p.lengths.getOrPutValue(p.gpa, event.agent, .{ .gpa = p.gpa });
        const length = try lengths.value_ptr.of(event);
        const at = length.*;
        length.* += units(piece.text);
        assert(length.* >= at);
        return .{ .at = at, .bytes = try print(p.gpa, &p.from, at, event) };
    }
};

/// The channel message of one delta, which the caller frees.
fn print(
    gpa: std.mem.Allocator,
    from: *const [36]u8,
    at: u64,
    event: Event,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const head = .{ from, at };
    out.writer.print("{{\"from\":\"{s}\",\"deltas\":[{{\"at\":{d},\"event\":", head) catch
        return error.OutOfMemory;
    write(&out.writer, event) catch return error.OutOfMemory;
    out.writer.writeAll("}]}") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// The topic that carries the deltas of session `id`, in `arena`.
pub fn topicOf(arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const u8 {
    assert(id.len > 0);
    return arena.print("sessions/{s}/live", .{id});
}

/// A delta in the engine's wire format, which the caller frees.
pub fn wire(gpa: std.mem.Allocator, event: Event) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, event) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn write(w: *std.Io.Writer, event: Event) !void {
    var json: std.json.Stringify = .{ .writer = w };
    const id = event.request_id;
    switch (event.payload) {
        .assistant_delta => |p| try json.write(.{
            .protocol_version = 1,
            .request_id = id,
            .seq = 0,
            .type = "assistant.delta",
            .payload = .{
                .item_id = null,
                .model_call_index = p.model_call_index,
                .phase = null,
                .text = p.text,
            },
        }),
        .tool_input_delta => |p| try json.write(.{
            .protocol_version = 1,
            .request_id = id,
            .seq = 0,
            .type = "tool.input.delta",
            .payload = .{
                .call_id = p.call_id,
                .model_call_index = p.model_call_index,
                .text = p.text,
                .tool = p.tool,
            },
        }),
        else => unreachable,
    }
}

/// A following device's side.
pub const Subscriber = struct {
    lengths: Lengths,

    pub fn init(gpa: std.mem.Allocator) Subscriber {
        return .{ .lengths = .{ .gpa = gpa } };
    }

    pub fn deinit(s: *Subscriber) void {
        s.lengths.deinit();
    }

    /// Forgets every text, once a request ended.
    pub fn finish(s: *Subscriber) void {
        s.lengths.clear();
    }

    /// The deltas of a message that continue their texts, allocated in `arena`. A message that
    /// does not read holds none.
    pub fn heard(
        s: *Subscriber,
        arena: std.mem.Allocator,
        data: []const u8,
    ) error{OutOfMemory}![]const Event {
        const Message = struct { deltas: []const struct { at: u64, event: std.json.Value } };
        const lax: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const message = std.json.parseFromSliceLeaky(Message, arena, data, lax) catch return &.{};
        var fresh: std.ArrayList(Event) = .empty;
        for (message.deltas) |delta| {
            const bytes = try std.json.Stringify.valueAlloc(arena, delta.event, .{});
            var event = event_mod.parse(arena, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEvent => continue,
            };
            const piece = Piece.of(event) orelse continue;
            const length = try s.lengths.of(event);
            const end = delta.at +| units(piece.text);
            if (delta.at > length.* or end <= length.*) continue;
            // Another brain may write the text again from its start, which reads as a repeat.
            const text = after(piece.text, length.* - delta.at);
            length.* = end;
            event.live = true;
            switch (event.payload) {
                .assistant_delta => |*p| p.text = text,
                .tool_input_delta => |*p| p.text = text,
                else => unreachable,
            }
            try fresh.append(arena, event);
        }
        return fresh.items;
    }
};

/// The UTF-16 code units of `text`. A byte that is no UTF-8 counts as one.
fn units(text: []const u8) u64 {
    var count: u64 = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) count += 1;
        if (byte >= 0xf0) count += 1;
    }
    return count;
}

/// `text` without its first `skip` code units.
fn after(text: []const u8, skip: u64) []const u8 {
    var i: u32 = 0;
    while (i < text.len and units(text[0..i]) < skip) i += 1;
    while (i < text.len and text[i] & 0xc0 == 0x80) i += 1;
    return text[i..];
}
