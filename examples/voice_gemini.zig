//! A Gemini Live voice in front of a session: the voice hands each request the user speaks to the
//! agent and speaks the agent's answer. The voice mints a one-use ephemeral token with its own
//! Gemini key, and the browser opens Gemini's WebSocket with it. A web server relays the socket,
//! here played as the messages Gemini sends for one spoken request.
//!
//! voice_gemini UTTERANCE
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY`, `ZEPTOS_ANTHROPIC_BASE_URL`, `ZEPTOS_GEMINI_API_KEY`, and
//! `ZEPTOS_GEMINI_BASE_URL`.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{
            zeptos.providers.anthropic(.{
                .api_key = env.get("ZEPTOS_ANTHROPIC_API_KEY"),
                .base_url = env.get("ZEPTOS_ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
            }),
        },
    });
    defer client.deinit();
    const session = try client.session(.{});
    defer session.deinit();
    // The agent runs on Anthropic, and the voice on Gemini Live with its own key.
    const voice = try session.voice(.{
        .provider = zeptos.voices.gemini(.{
            .api_key = env.get("ZEPTOS_GEMINI_API_KEY"),
            .base_url = env.get("ZEPTOS_GEMINI_BASE_URL"),
        }),
        .voice = "Kore",
    });
    defer voice.deinit();

    // Mints the ephemeral token. The browser opens `url` and sends `setup` first.
    const connection = (try voice.connect(.{})).gemini;

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.print("token: {s}\n", .{connection.token});
    // Gemini's messages for one spoken request, as the socket delivers them.
    const said = try std.json.Stringify.valueAlloc(
        init.arena.allocator(),
        if (args.len > 1) args[1] else "ping",
        .{},
    );
    try voice.receive("{\"setupComplete\":{}}");
    try voice.receive(
        try init.arena.allocator().print(
            "{{\"serverContent\":{{\"inputTranscription\":{{\"text\":{s}}}}}}}",
            .{said},
        ),
    );
    try voice.receive(
        "{\"toolCall\":{\"functionCalls\":[{\"id\":\"call_1\",\"name\":\"delegate\"}]}}",
    );

    // A host sends each `.send` action on the browser's socket.
    while (voice.next()) |action| if (action == .delegated) {
        try out.print("delegated: {s}\n", .{action.delegated.prompt orelse ""});
    };

    // Returns once the agent's answer goes back as the call's response.
    const outcome = try voice.wait(.{ .id = "call_1" });
    try out.print("spoken under call_1: {s}\n", .{outcome.text()});

    // Gemini has no close event, so the voice ends here and the host closes the socket.
    try voice.close();
    while (voice.next()) |action| if (action == .ended) {
        try out.print("ended: {s}\n", .{action.ended});
    };
    try out.flush();
}
