//! A PNG or a PDF sent with a prompt: the model reads the file before the text, and
//! `input.accepted` names it by its media type and SHA-256. Without a path it sends a 1x1 PNG.
//!
//! attachments [PATH]
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY` and `ZEPTOS_ANTHROPIC_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

/// A 1x1 PNG, for a run without a file.
const dot = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
            .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();

    var attachment: zeptos.Session.Attachment = .{ .media_type = "image/png", .data = dot };
    if (args.len > 1) {
        const path = args[1];
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(5 << 20));
        const data = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
        attachment = .{
            .media_type = if (std.mem.endsWith(u8, path, ".pdf")) "application/pdf" else "image/png",
            .data = std.base64.standard.Encoder.encode(data, bytes),
            .name = std.fs.path.basename(path),
        };
    }
    _ = try session.send(.{ .prompt = "What is in this file?", .attachments = &.{attachment} });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    while (try session.next()) |event| switch (event.payload) {
        .input_accepted => |input| for (input.attachments) |a|
            try out.print("attached {s} {s}\n", .{ a.media_type, a.sha256[0..12] }),
        .assistant_message => |message| try out.print("{s}\n", .{message.text}),
        else => {},
    };
    try out.flush();
}
