//! Channels: messages between the devices of a session that no store keeps, such as a reply's
//! deltas while the model writes them, or an app's presence. After the TypeScript package's
//! `Channel` (`bindings/ts/src/Channel.ts`). A channel may lose, repeat, or delay a message, so
//! everything that must survive goes through the store. `Remote.channel` is TypeScript's
//! `relay()`. Difference: `subscribe` blocks its task, where TypeScript returns a function that
//! ends the subscription.

/// Carries messages by topic. A session uses the topic `sessions/<id>/live`.
pub const Channel = struct {
    ctx: ?*anyopaque,
    /// Sends `data` to the topic's subscribers. A failure loses the message.
    publish: *const fn (ctx: ?*anyopaque, topic: []const u8, data: []const u8) void,
    /// Calls `listener` with each message of the topic until the connection ends or the task is
    /// canceled.
    subscribe: *const fn (
        ctx: ?*anyopaque,
        topic: []const u8,
        listener: Listener,
    ) error{ OutOfMemory, Unavailable }!void,

    /// Hears the messages of a topic. The data lives for the call.
    pub const Listener = struct {
        ctx: ?*anyopaque,
        heard: *const fn (ctx: ?*anyopaque, data: []const u8) void,
    };
};
