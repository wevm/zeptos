//! Differential test of `src/core/retry.zig` against the executable model in
//! `specs/003-retry/lean/Retry.lean`, whose laws hold for every seed, index and Retry-After.
//!
//! Usage: retry_model_lab LEAN Retry.lean
//!
//! The cases are every pair of failures from 7 kinds, 9 Retry-After values and both stream states,
//! with tools on and off, and 20,000 seeded runs of a whole call. A run draws its seed and index
//! from all 32-bit values and its Retry-After from the bounds of each rule and from all of `u64`,
//! so runs reach the eleventh attempt, every reason to end, and the saturating sums.
//!
//! It also compares `classify` on every status from 0 to 599 with each protocol, each kind of
//! `x-should-retry`, body and Retry-After, and on the error events of both stream formats.
const std = @import("std");
const retry = @import("retry");
const lean = @import("lean");

const Lines = struct { cases: *std.Io.Writer, expected: *std.Io.Writer };

/// Both sides of 60 s, 180 s and 600 s, and values whose jittered sums saturate.
const afters = [_]?u64{
    null,    0,       1,                    59_999, 60_000, 60_001,
    180_001, 600_000, std.math.maxInt(u64),
};

fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}

fn writeEvent(w: *std.Io.Writer, event: retry.Event) !void {
    switch (event) {
        .start => try w.writeAll(" start"),
        .succeeded => try w.writeAll(" ok"),
        .timer_fired => try w.writeAll(" timer"),
        .cancel => try w.writeAll(" cancel"),
        .failed => |f| {
            try w.print(" {t}:", .{f.kind});
            if (f.retry_after_ms) |ms| try w.print("{d}", .{ms}) else try w.writeByte('-');
            try w.print(":{c}", .{bit(f.opened)});
        },
    }
}

/// Steps the core and writes the event and the answer in the model's form.
fn step(lines: Lines, state: *retry.State, event: retry.Event) !void {
    const plan = retry.step(state, event);
    try writeEvent(lines.cases, event);
    const w = lines.expected;
    try w.print("{t},{d},{d},{d},{d},{c},{t},", .{
        state.phase,      state.attempt,      state.waited_ms, state.offline_waits,
        state.offline_ms, bit(state.stalled), state.reason,
    });
    switch (plan) {
        .none => try w.writeAll("none "),
        .send => |n| try w.print("send:{d} ", .{n}),
        .wait => |r| {
            try w.print("wait:{d}:{d}:{d}:{d}:{c}:{c} ", .{
                r.attempt,                     r.next_attempt,   r.max_attempts, r.delay_ms,
                bit(r.server_requested_delay), bit(r.throttled),
            });
        },
        .end => |e| try w.print("end:{t}:{t} ", .{ e.phase, e.reason }),
    }
}

fn begin(lines: Lines, tools_off: bool, index: u32, seed: u32) !retry.State {
    try lines.cases.print("{c} {d} {d}", .{ bit(tools_off), index, seed });
    return .{ .tools_off = tools_off, .index = index, .seed = seed };
}

fn end(lines: Lines) !void {
    try lines.cases.writeByte('\n');
    try lines.expected.writeByte('\n');
}

fn failureAt(k: u64) retry.Failure {
    const kinds = std.enums.values(retry.Kind);
    return .{
        .kind = kinds[k % kinds.len],
        .retry_after_ms = afters[k / kinds.len % afters.len],
        .opened = k / kinds.len / afters.len % 2 == 1,
    };
}

const failure_count = std.enums.values(retry.Kind).len * afters.len * 2;

/// A failure for one run, whose `bias` keeps most of its failures on kinds that go on.
fn drawFailure(random: std.Random, bias: retry.Kind) retry.Failure {
    var failure = failureAt(random.uintLessThan(u64, failure_count));
    // An hour offline is over 100 failures in a row that end nothing.
    const others: u32 = if (bias == .offline) 100 else 4;
    if (random.uintLessThan(u32, others) != 0) failure.kind = bias;
    failure.retry_after_ms = switch (random.uintLessThan(u32, 16)) {
        0 => failure.retry_after_ms,
        1 => random.uintAtMost(u64, 700_000),
        2 => random.int(u64),
        3, 4 => random.uintAtMost(u64, 60_000),
        else => null,
    };
    return failure;
}

const Header = struct { name: []const u8, value: ?[]const u8 };
const Body = struct { name: []const u8, text: []const u8 };

const headers = [_]Header{
    .{ .name = "absent", .value = null },
    .{ .name = "yes", .value = "true" },
    .{ .name = "no", .value = "false" },
    .{ .name = "other", .value = " true" },
};

/// What each class of body looks like on the wire.
const bodies = [_]Body{
    .{ .name = "plain", .text = "{\"error\":{\"type\":\"error\",\"message\":\"429: busy\"}}" },
    .{ .name = "upstream", .text = "{\"error\":{\"message\":\"400: {\\\"code\\\":422}\"}}" },
    .{
        .name = "payment",
        .text = "{\"type\":\"https://paymentauth.org/problems/verification-failed\"}",
    },
    .{ .name = "terminal", .text = "{\"error\":{\"code\":\"context_length_exceeded\"}}" },
    .{ .name = "quota", .text = "{\"error\":{\"type\":\"insufficient_quota\"}}" },
};

/// The two headers as the server sent them, and in milliseconds.
const Waits = struct {
    ms: ?[]const u8 = null,
    s: ?[]const u8 = null,
    ms_read: []const u8 = "-",
    s_read: []const u8 = "-",
};

const waits = [_]Waits{
    .{},
    .{ .ms = "1200.9", .ms_read = "1200" },
    .{ .s = "5", .s_read = "5000" },
    .{ .ms = "250", .s = "5", .ms_read = "250", .s_read = "5000" },
    // An unreadable value is no value.
    .{ .ms = "soon", .s = "7", .s_read = "7000" },
    .{ .s = "Wed, 21 Oct 2026 07:28:00 GMT" },
};

fn writeFailure(w: *std.Io.Writer, f: retry.Failure) !void {
    try w.print("{t}:", .{f.kind});
    if (f.retry_after_ms) |ms| try w.print("{d}", .{ms}) else try w.writeByte('-');
    try w.print(":{c}\n", .{bit(f.opened)});
}

fn classifyHttp(lines: Lines) !void {
    for (0..600) |status| for (headers) |header| for (bodies) |body| for (waits) |wait| {
        const http: retry.Http = .{
            .status = @intCast(status),
            .body = body.text,
            .should_retry = header.value,
            .retry_after_ms = wait.ms,
            .retry_after = wait.s,
        };
        const lanes = [_]struct { []const u8, retry.Cause }{
            .{ "messages", .{ .http = http } },
            .{ "responses", .{ .responses_http = http } },
            .{ "chat", .{ .chat_http = http } },
        };
        for (lanes) |lane| {
            try lines.cases.print("H {s} {d} {s} {s} {s} {s}\n", .{
                lane[0], status, header.name, body.name, wait.ms_read, wait.s_read,
            });
            try writeFailure(lines.expected, retry.classify(lane[1]));
        }
    };
}

fn classifyEvents(lines: Lines) !void {
    const refused = "400: {\"code\":400}";
    const failed = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"";
    const events = [_]struct { []const u8, retry.Cause }{
        .{ "overloaded", .{ .stream_error = .{ .kind = "overloaded_error", .message = "" } } },
        .{ "limited", .{ .stream_error = .{ .kind = "rate_limit_error", .message = "" } } },
        .{ "broken", .{ .stream_error = .{ .kind = "api_error", .message = "500: {}" } } },
        .{ "broken", .{ .stream_error = .{ .kind = "timeout_error", .message = "" } } },
        .{ "terminal", .{ .stream_error = .{ .kind = "invalid_request_error", .message = "" } } },
        .{ "upstream", .{ .stream_error = .{ .kind = "overloaded_error", .message = refused } } },
        .{ "upstream", .{ .stream_error = .{ .kind = "api_error", .message = refused } } },
        .{ "overloaded", .{ .responses_event = failed ++ "server_is_overloaded\"}}}" } },
        .{ "overloaded", .{ .responses_event = failed ++ "slow_down\"}}}" } },
        .{ "limited", .{ .responses_event = failed ++ "rate_limit_exceeded\"}}}" } },
        .{ "broken", .{ .responses_event = failed ++ "server_error\"}}}" } },
        .{ "broken", .{ .responses_event = failed ++ "anything_else\"}}}" } },
        .{ "broken", .{ .responses_event = "{\"type\":\"response.incomplete\"}" } },
        .{ "terminal", .{ .responses_event = failed ++ "context_length_exceeded\"}}}" } },
        .{ "terminal", .{ .responses_event = failed ++ "insufficient_quota\"}}}" } },
        .{ "terminal", .{ .responses_event = failed ++ "invalid_prompt\"}}}" } },
        .{ "terminal", .{ .responses_event = "not json" } },
    };
    for (events) |event| {
        try lines.cases.print("E {s}\n", .{event[0]});
        try writeFailure(lines.expected, retry.classify(event[1]));
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const model: lean.Model = try .init(arena, init.minimal.args);
    var cases: std.Io.Writer.Allocating = .init(arena);
    var expected: std.Io.Writer.Allocating = .init(arena);
    const lines: Lines = .{ .cases = &cases.writer, .expected = &expected.writer };

    try classifyHttp(lines);
    try classifyEvents(lines);
    for ([_]bool{ false, true }) |off| for (0..failure_count) |a| for (0..failure_count) |b| {
        var state = try begin(lines, off, 0, 7);
        try step(lines, &state, .start);
        try step(lines, &state, .{ .failed = failureAt(a) });
        try step(lines, &state, .timer_fired);
        try step(lines, &state, .{ .failed = failureAt(b) });
        try end(lines);
    };

    var rng: std.Random.DefaultPrng = .init(20261225);
    const random = rng.random();
    const kinds = std.enums.values(retry.Kind);
    for (0..20_000) |_| {
        var state = try begin(
            lines,
            random.uintLessThan(u32, 8) == 0,
            random.int(u32),
            random.int(u32),
        );
        const bias = kinds[1 + random.uintLessThan(u64, kinds.len - 1)];
        // Two events for each of 11 attempts and 118 waits for a network, and room for strays.
        const events: u32 = if (bias == .offline) 300 else 30;
        // A stray cancel would end nearly every run of that length before its hour.
        const strays: u32 = if (bias == .offline) 2000 else 40;
        for (0..events) |_| {
            const event: retry.Event = switch (random.uintLessThan(u32, strays)) {
                0 => .start,
                1 => .succeeded,
                2 => .timer_fired,
                3 => .cancel,
                else => switch (state.phase) {
                    .idle => .start,
                    .waiting => .timer_fired,
                    else => .{ .failed = drawFailure(random, bias) },
                },
            };
            try step(lines, &state, event);
            if (state.terminal() and random.boolean()) break;
        }
        try end(lines);
    }
    try model.compare(arena, init.io, .{
        .cases = cases.written(),
        .expected = expected.written(),
    });
}
