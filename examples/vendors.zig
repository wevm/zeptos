//! Sends one prompt to a vendor of `zeptos.providers`, or to one `Provider.define` adds as data. The
//! model picks its harness and its context window.
//!
//! vendors groq|acme MODEL PROMPT
//!
//! `ZEPTOS_GROQ_BASE_URL` and `ZEPTOS_ACME_BASE_URL` point a vendor at a test server.
const std = @import("std");
const zeptos = @import("zeptos");

// A vendor that `zeptos.providers` does not list.
const acme = zeptos.Provider.define(.{
    .id = "acme",
    .base_url = "https://api.acme.example/v1",
    .models = &.{.{ .id = "acme-large", .context_window = 200_000 }},
});

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) {
        std.debug.print("usage: vendors groq|acme MODEL PROMPT\n", .{});
        std.process.exit(2);
    }
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{ .providers = &.{
        zeptos.providers.groq(.{
            .api_key = env.get("GROQ_API_KEY"),
            .base_url = env.get("ZEPTOS_GROQ_BASE_URL"),
        }),
        acme(.{
            .api_key = env.get("ACME_API_KEY"),
            .base_url = env.get("ZEPTOS_ACME_BASE_URL"),
        }),
    } });
    defer client.deinit();
    const session = try client.session(.{ .provider = args[1], .model = args[2] });
    defer session.deinit();

    const request = try session.send(.{ .prompt = args[3] });
    const finished = try session.wait(request.id);
    switch (finished.result.?) {
        .ok => |ok| try std.Io.File.stdout().writeStreamingAll(init.io, ok.message),
        .err => |message| {
            std.debug.print("vendors: {s}\n", .{message});
            std.process.exit(1);
        },
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
