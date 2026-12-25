//! zeptos for Zig: clients and sessions over the engine and the native host, with the names
//! and shape of the TypeScript package (`bindings/ts`). A
//! client holds the providers and plugins, and each session runs one agent conversation on its
//! own engine, performing the engine's operations on `std.Io` as `next` and `wait` run.
//!
//! ```zig
//! var client = try zeptos.Client.init(gpa, io, .{
//!     .providers = &.{zeptos.providers.anthropic(.{ .api_key = key })},
//!     .plugins = &.{zeptos.plugins.workspace(.{ .root = "." })},
//! });
//! defer client.deinit();
//! const session = try client.session(.{});
//! defer session.deinit();
//! const request = try session.send(.{ .prompt = "Fix the failing test" });
//! while (try session.next()) |event| switch (event.payload) {
//!     .assistant_delta => |delta| try out.writeAll(delta.text),
//!     else => {},
//! };
//! const finished = try session.wait(request.id);
//! ```
pub const Channel = @import("channel.zig").Channel;
pub const Heap = @import("host").heap.Heap;
pub const Client = @import("client.zig").Client;
pub const Session = @import("session.zig").Session;
pub const Shared = @import("shared.zig").Shared;
pub const Store = store.Store;
pub const Tree = @import("tree.zig").Tree;
pub const Trajectory = @import("trajectory.zig").Trajectory;
pub const store = @import("store.zig");
pub const Event = @import("event.zig").Event;
pub const Plugin = @import("plugin.zig").Plugin;
pub const Provider = provider.Provider;
pub const Transport = provider.Transport;
pub const ClaudeCode = provider.ClaudeCode;
pub const claude_code = @import("claude_code.zig");
pub const event = @import("event.zig");
pub const follow = @import("follow.zig");
pub const inbox = @import("inbox.zig");
pub const Voice = @import("voice.zig").Voice;
pub const Mcp = @import("mcp.zig").Mcp;
pub const mcp = @import("mcp.zig");
pub const voice = @import("voice.zig");
pub const voices = @import("voices.zig");
pub const plugin = @import("plugin.zig");
pub const plugins = @import("plugins.zig");
/// Zembed's runtime images, as the TypeScript package's hosts import `Image` from `zembed`:
/// `images.build` runs setup scripts once and returns the bytes `plugins.sandbox` takes. They
/// come from the Zembed build the sandbox links, so the sandbox accepts them.
pub const images = @import("sandbox").images;
pub const Hooks = hooks.Hooks;
pub const hooks = @import("hooks.zig");
pub const providers = @import("providers.zig");
const provider = @import("provider.zig");
pub const Remote = @import("remote.zig").Remote;
pub const server = @import("server.zig");
pub const Server = server.Server;
