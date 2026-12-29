//! The pure cores. Nothing under `src/core` does I/O, reads a clock or entropy, or allocates
//! after init. `zig build tidy` enforces it.
pub const json = @import("json.zig");
pub const digest = @import("digest.zig");
pub const sse = @import("sse.zig");
pub const events = @import("events.zig");
pub const turn = @import("turn.zig");
pub const tools = @import("tools.zig");
pub const price = @import("price.zig");
pub const retry = @import("retry.zig");
pub const queue = @import("queue.zig");
pub const journal = @import("journal.zig");
pub const compaction = @import("compaction.zig");
pub const inbox = @import("inbox.zig");
pub const follow = @import("follow.zig");
pub const tree = @import("tree.zig");
pub const login = @import("login.zig");
pub const catalog = @import("catalog.zig");
pub const websocket = @import("websocket.zig");
pub const hands = @import("hands.zig");
pub const offload = @import("offload.zig");
pub const delegate = @import("delegate.zig");
pub const remote = @import("remote.zig");
pub const codemode = @import("codemode.zig");
pub const declaration = @import("declaration.zig");
pub const cells = @import("cells.zig");
pub const hooks = @import("hooks.zig");
pub const attachments = @import("attachments.zig");
pub const protocol = struct {
    pub const anthropic_messages = @import("protocol/anthropic_messages.zig");
    pub const gemini_interactions = @import("protocol/gemini_interactions.zig");
    pub const openai_chat = @import("protocol/openai_chat.zig");
    pub const openai_responses = @import("protocol/openai_responses.zig");
};
pub const harness = struct {
    pub const claude = @import("harness/claude.zig");
    pub const codex = @import("harness/codex.zig");
    pub const gemini = @import("harness/gemini.zig");
    pub const generic = @import("harness/generic.zig");
    pub const grok = @import("harness/grok.zig");
};

test {
    @import("std").testing.refAllDecls(@This());
    _ = json;
    _ = digest;
    _ = sse;
    _ = events;
    _ = turn;
    _ = tools;
    _ = price;
    _ = retry;
    _ = queue;
    _ = journal;
    _ = compaction;
    _ = inbox;
    _ = follow;
    _ = tree;
    _ = login;
    _ = catalog;
    _ = websocket;
    _ = hands;
    _ = remote;
    _ = codemode;
    _ = declaration;
    _ = cells;
    _ = hooks;
    _ = protocol.anthropic_messages;
    _ = protocol.openai_responses;
    _ = protocol.openai_chat;
    _ = protocol.gemini_interactions;
    _ = harness.claude;
    _ = harness.codex;
    _ = harness.generic;
    _ = harness.grok;
    _ = harness.gemini;
}
