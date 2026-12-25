//! Create a child, read its assigned turn, then send a private prompt with a stable id.
//! The host sends only a completion notice to a conversation in a separate tree.
//!
//! messages PROMPT
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`. `bindings/ts/examples/messages.ts`
//! does the same in TypeScript.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const env = init.environ_map;
    var memory: zeptos.store.Memory = .init(init.gpa);
    defer memory.deinit();
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .store = memory.store(),
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{ .max_depth = 1 });
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    const child = try session.child().create(arena, .{
        .request_id = "greeting",
        .prompt = if (args.len > 1) args[1] else "Say hello.",
    });
    while (try session.next()) |event| if (event.payload == .run_completed)
        try out.print("{s}\n", .{session.get(event.request_id).?.result.?.ok.message});

    const page = try session.child().history(arena, .{ .id = child.id, .limit = 1 });
    if (page.events.len != 0) try out.print("first request: {s}\n", .{page.events[0].request_id});
    const request = try session.child().send(.{
        .id = child.id,
        .prompt = "Now say bye.",
        .request_id = "farewell",
    });
    const answer = try session.child().wait(.{ .id = child.id, .request_id = request.id });
    if (answer.status == .completed) {
        try out.print("agent {d}: {s}\n", .{ child.id, answer.result.?.ok.message });
        const other = try client.session(.{ .max_depth = 1 });
        defer other.deinit();
        const receiver = try other.child().create(arena, .{
            .mode = .foreground,
        });
        const route: Route = .{ .source = child.session_id, .other = other, .receiver = receiver };
        try route.relay(session.id, receiver.session_id);
        try route.relay(child.session_id, other.id);
        const notice = route.notice();
        if (try other.child().get(notice) != null) return error.DeniedNoticeDelivered;
        try out.writeAll("denied: no request\n");

        try route.relay(child.session_id, receiver.session_id);
        const receipt = try other.child().wait(notice);
        if (receipt.status == .completed)
            try out.print("receiver: {s}\n", .{receipt.result.?.ok.message});
    }
    // Continue from the cursor without opening another session.
    _ = try memory.store().history(arena, .{ .session_id = child.session_id, .after = page.next });
    try out.flush();
}

// Node numbers repeat across trees. The host authorizes one pair of session IDs.
const Route = struct {
    source: []const u8,
    other: *zeptos.Session,
    receiver: zeptos.Tree.Node,

    fn notice(self: Route) zeptos.Session.Children.RequestOptions {
        return .{ .id = self.receiver.id, .request_id = "farewell-notice" };
    }

    fn relay(self: Route, source_id: []const u8, destination_id: []const u8) !void {
        if (!std.mem.eql(u8, source_id, self.source)) return;
        if (!std.mem.eql(u8, destination_id, self.receiver.session_id)) return;
        // Send host-selected text, never the source transcript or its tools.
        _ = try self.other.child().send(.{
            .id = self.receiver.id,
            .prompt = "The greeter finished its farewell.",
            .request_id = self.notice().request_id,
        });
    }
};
