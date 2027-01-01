//! The provider catalog of `bindings/zig/core/catalog.zig`: its definitions, routes and models.
const std = @import("std");
const catalog = @import("core").catalog;
const cores = @import("probe_cores.zig");

export fn probe_catalog(ptr: ?[*]const u8, len: u32) ?*anyopaque {
    return cores.run(ptr, len, body);
}

fn harness(n: u8) ?catalog.Harness {
    return switch (n) {
        0 => .claude,
        1 => .codex,
        2 => .generic,
        3 => .grok,
        4 => .plain,
        5 => .gemini,
        else => null,
    };
}

fn body(arena: std.mem.Allocator, s: *cores.Script, w: *cores.Writer) !void {
    const id = s.text();
    const line = s.text();
    try model(w, catalog.readModel(line));
    const known = catalog.find(id);
    // A provider of a user's own file, whose models come as a list.
    const own: catalog.Definition = .{
        .id = "own",
        .base_url = s.text(),
        .protocol = @fromBackingInt(@intCast(s.below(4))),
        .endpoints = &.{.{ .protocol = @fromBackingInt(@intCast(s.below(4))), .base_url = s.text() }},
        .models = if (catalog.readModel(line)) |m| &.{m} else &.{},
    };
    try w.print("{}\n", .{known != null});
    const d = known orelse &own;
    try w.print("{s}\n{s}\n{s}\n{s}\n{s} {t} {s} ", .{ d.id, d.name, d.docs, d.base_url, catalog.word(d.protocol), d.responses_harness, d.base_url_env });
    try cores.pascal(w, @tagName(d.checked));
    for (d.key_env) |name| try w.print(" {s}", .{name});
    for (d.endpoints) |e| try w.print(" {s} {s}", .{ catalog.word(e.protocol), e.base_url });
    try w.writeAll("\n");
    const ids = try d.list(arena);
    try w.print("{d}\n", .{ids.len});
    if (s.below(64) == 0) for (ids) |name| try w.print("{s}\n", .{name});
    while (s.more()) {
        // The id of a model of the list, or any text.
        const at = s.int(u16);
        const text = s.text();
        const name = if (text.len == 0 and ids.len > 0) ids[at % ids.len] else text;
        try model(w, d.model(name));
        var route = d.route(name, harness(s.below(9))) orelse {
            try w.writeAll("no route\n");
            continue;
        };
        if (s.maybe()) |url| route.rebase(d, url);
        try w.print("{s} {s} {d} {t} {s} {} {s}\n", .{
            route.base_url,                     route.path,                        route.context_window,                 route.harness,
            @tagName(route.harness.protocol()), route.harness.protocol().bearer(), route.harness.protocol().keyHeader(),
        });
    }
}

fn model(w: *cores.Writer, found: ?catalog.Model) !void {
    const m = found orelse return w.writeAll("no model\n");
    try w.print("{s} {d} {s} {s}\n", .{ m.id, m.context_window, if (m.protocol) |p| @tagName(p) else "-", m.price });
}
