//! `zig build frameworks -Dmetrics-frameworks=DIR`: installs each agent framework the harness
//! metrics compare into its own prefix under DIR, at the versions pinned below, so each row's
//! install size counts that framework and nothing else. A TypeScript framework gets
//! `DIR/<id>/node_modules` from npm and a link `DIR/<id>/driver.ts` to its driver in this
//! directory, which Node runs with `--preserve-symlinks-main` so the driver's imports resolve in
//! the prefix. A Python framework gets `DIR/<id>/.venv` from uv, and runs its driver from this
//! directory.
//!
//! frameworks DIR SRC
//!
//! The versions are the latest each registry served on 2026-12-10. Moving one is its own change,
//! recorded in its commit body with the rows it moved.

const std = @import("std");
const Io = std.Io;

const Tool = enum { npm, uv };

const Framework = struct {
    id: []const u8,
    tool: Tool,
    /// The driver in SRC: linked into the prefix for npm, run in place for uv.
    driver: []const u8,
    packages: []const []const u8,
};

const frameworks = [_]Framework{
    .{
        .id = "ai-sdk",
        .tool = .npm,
        .driver = "ai-sdk.ts",
        .packages = &.{ "ai@7.1.4", "@ai-sdk/anthropic@4.0.119", "zod@4.6.7" },
    },
    .{
        .id = "mastra",
        .tool = .npm,
        .driver = "mastra.ts",
        .packages = &.{ "@mastra/core@1.89.0", "@ai-sdk/anthropic@4.0.119", "zod@4.6.7" },
    },
    .{
        .id = "openai-agents",
        .tool = .npm,
        .driver = "openai-agents.ts",
        .packages = &.{ "@openai/agents@0.23.2", "zod@4.6.7" },
    },
    .{
        .id = "langchain",
        .tool = .npm,
        .driver = "langchain.ts",
        .packages = &.{
            "langchain@1.6.11",
            "@langchain/anthropic@1.6.8",
            "@langchain/core@1.5.4",
            "zod@4.6.7",
        },
    },
    .{
        .id = "pydantic-ai",
        .tool = .uv,
        .driver = "pydantic_ai_driver.py",
        .packages = &.{"pydantic-ai-slim[anthropic]==2.80.0"},
    },
    .{
        .id = "openai-agents-py",
        .tool = .uv,
        .driver = "openai_agents_driver.py",
        .packages = &.{"openai-agents==0.27.0"},
    },
    .{
        .id = "langchain-py",
        .tool = .uv,
        .driver = "langchain_driver.py",
        .packages = &.{ "langchain==1.5.3", "langchain-anthropic==1.9.0" },
    },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: frameworks DIR SRC\n", .{});
        return error.InvalidArgument;
    }
    const dir = args[1];
    const src = try Io.Dir.cwd().realPathFileAlloc(init.io, args[2], arena);
    std.debug.assert(dir.len > 0);
    std.debug.assert(src.len > 0);
    for (frameworks) |f| {
        const prefix = try std.fs.path.join(arena, &.{ dir, f.id });
        try Io.Dir.cwd().createDirPath(init.io, prefix);
        std.debug.print("frameworks: {s}\n", .{f.id});
        switch (f.tool) {
            .npm => try installNpm(init.io, arena, f, prefix, src),
            .uv => try installUv(init.io, arena, f, prefix),
        }
    }
}

fn installNpm(io: Io, arena: std.mem.Allocator, f: Framework, prefix: []const u8, src: []const u8) !void {
    std.debug.assert(f.tool == .npm);
    std.debug.assert(f.packages.len > 0);
    // A module prefix, so Node reads the driver as ESM, as each framework's guide writes it.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ prefix, "package.json" }),
        .data = "{\"private\":true,\"type\":\"module\"}\n",
    });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "npm", "install", "--no-audit", "--no-fund", "--save-exact" });
    try argv.appendSlice(arena, &.{ "--prefix", prefix });
    try argv.appendSlice(arena, f.packages);
    try run(io, argv.items);
    const link = try std.fs.path.join(arena, &.{ prefix, "driver.ts" });
    Io.Dir.cwd().deleteFile(io, link) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const target = try std.fs.path.join(arena, &.{ src, f.driver });
    try Io.Dir.cwd().symLink(io, target, link, .{});
}

fn installUv(io: Io, arena: std.mem.Allocator, f: Framework, prefix: []const u8) !void {
    std.debug.assert(f.tool == .uv);
    std.debug.assert(f.packages.len > 0);
    const venv = try std.fs.path.join(arena, &.{ prefix, ".venv" });
    try run(io, &.{ "uv", "venv", "--quiet", "--allow-existing", venv });
    var argv: std.ArrayList([]const u8) = .empty;
    const python = try std.fs.path.join(arena, &.{ venv, "bin", "python" });
    try argv.appendSlice(arena, &.{ "uv", "pip", "install", "--quiet", "--python", python });
    try argv.appendSlice(arena, f.packages);
    try run(io, argv.items);
}

fn run(io: Io, argv: []const []const u8) !void {
    std.debug.assert(argv.len > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) {
        std.debug.print("frameworks: {s} failed\n", .{argv[0]});
        return error.InstallFailed;
    }
}
