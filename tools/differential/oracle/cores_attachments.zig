//! The files of a prompt in `src/core/attachments.zig`: each provider's shape, the stored blob, and
//! what reads it.
const std = @import("std");
const core = @import("core");
const attachments = core.attachments;
const json = core.json;
const cores = @import("probe_cores.zig");

export fn probe_attachments(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

/// The files that a script names, without those whose data is no base64.
pub fn read(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) ![]const attachments.Attachment {
    var list: std.ArrayList(attachments.Attachment) = .empty;
    for (0..s.below(5)) |_| {
        const media = s.text();
        const name = s.text();
        const data = s.text();
        const kind = attachments.kindOf(media);
        const valid = attachments.validBase64(data);
        try w.print("{} {}\n", .{ kind != null, valid });
        if (kind == null or !valid) continue;
        try w.print("{} {d}\n", .{ kind.?.image(), attachments.decodedLen(data) });
        try list.append(arena, .{ .kind = kind.?, .data = data, .name = name, .sha256 = attachments.digest(data) });
    }
    return list.items;
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const list = try read(arena, s, w);
    try w.print("{d}\n", .{attachments.overhead(list)});
    const buffer = try arena.alloc(u8, 4 * attachments.overhead(list));
    var out: json.Out = .init(buffer);
    try attachments.writeMessages(&out, list);
    try attachments.writeResponses(&out, list);
    try attachments.writeChat(&out, list);
    try attachments.writeInteractions(&out, list);
    try w.writeAll(out.written());
    const blob = try arena.alloc(u8, attachments.encodedLen(list));
    attachments.encode(list, blob);
    try w.writeAll(blob);
    // A stored blob, now and then damaged.
    const stored = try arena.dupe(u8, blob);
    while (s.more() and stored.len > 0) stored[s.int(u32) % stored.len] = s.int(u8);
    for ([_][]const u8{ stored, stored[0 .. stored.len / 2] }) |bytes| {
        var files: [attachments.max_count]attachments.Attachment = undefined;
        const held = attachments.decode(bytes, &files) catch {
            try w.writeAll("\nCorrupt");
            continue;
        };
        for (held) |a| try w.print("\n{s} {s} {s} {x}", .{ a.kind.mediaType(), a.name, a.data, a.sha256 });
    }
}
