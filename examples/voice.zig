//! A GPT-Live voice in front of a session: the voice hands each request the user speaks to the
//! agent and speaks the agent's answer. The voice names its vendor, GPT-Live with its own key,
//! apart from the agent's Anthropic provider. A web server relays the browser's `oai-events` data
//! channel, here played as the events GPT-Live sends for one spoken request.
//!
//! voice UTTERANCE
//!
//! It reads `ZEPTOS_ANTHROPIC_API_KEY`, `ZEPTOS_ANTHROPIC_BASE_URL`, `ZEPTOS_OPENAI_API_KEY`, and
//! `ZEPTOS_OPENAI_BASE_URL`.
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
    // The agent runs on Anthropic, and the voice on GPT-Live with its own key.
    const voice = try session.voice(.{
        .provider = zeptos.voices.gptLive(.{
            .api_key = env.get("ZEPTOS_OPENAI_API_KEY"),
            .base_url = env.get("ZEPTOS_OPENAI_BASE_URL"),
        }),
        .voice = "marin",
    });
    defer voice.deinit();

    // Trades the browser's SDP offer for GPT-Live's answer, with the voice provider's key.
    _ = try voice.connect(.{ .sdp = "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n" });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    // GPT-Live's events for one spoken request, as the data channel delivers them.
    const said = try std.json.Stringify.valueAlloc(
        init.arena.allocator(),
        if (args.len > 1) args[1] else "ping",
        .{},
    );
    try voice.receive("{\"type\":\"session.started\"}");
    try voice.receive(
        try init.arena.allocator().print(
            "{{\"type\":\"session.input_transcript.delta\",\"delta\":{s},\"start_ms\":0}}",
            .{said},
        ),
    );
    try voice.receive(
        "{\"type\":\"session.delegation.created\",\"offset_ms\":900,\"delegation\":{\"id\":\"ite" ++
            "m_1\"}}",
    );

    // A host sends each `.send` action on the browser's data channel.
    while (voice.next()) |action| if (action == .delegated) {
        try out.print("delegated: {s}\n", .{action.delegated.prompt orelse ""});
    };

    // Returns once the agent's answer is spoken under the delegation.
    const outcome = try voice.wait(.{ .id = "item_1" });
    try out.print("spoken under item_1: {s}\n", .{outcome.text()});

    try voice.close();
    try voice.receive("{\"type\":\"session.closed\",\"reason\":\"close_requested\"}");
    while (voice.next()) |action| if (action == .ended) {
        try out.print("ended: {s}\n", .{action.ended});
    };
    try out.flush();
}
