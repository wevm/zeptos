//! Deterministic simulation of the voice (`src/voice/conversation.blood`) between a scripted
//! voice model and a scripted session, one seed per run. Even seeds speak GPT-Live and odd seeds
//! Gemini Live.
//!
//! GPT-Live sends transcript deltas from both speakers, delegations whose `offset_ms` sometimes
//! lags the transcript, usage, errors with and without a code, unknown events, and closes with
//! every reason. Gemini sends transcriptions from both speakers, `delegate` calls with and
//! without a `request` argument, cancellations of open and settled calls, usage, `goAway`,
//! resumption updates, interruptions, and socket closes. The session holds the thread so far,
//! starts or steers each routed prompt as the engine's `send` with `steer` does, reads a steer at
//! a model call or ends first so the steered request runs on its own, takes typed prompts, writes
//! messages long enough to need several appends, calls tools, and completes or fails. A route
//! fails one time in ten, and other inputs run between a route and its result, as the host keeps
//! only one ordering: the result of a route steps before any event of the request it sent.
//!
//! Checks:
//! - **Prompts.** Each route's prompt is the user's lines that started before the offset and
//!   were in no earlier prompt, trimmed, one per line. On Gemini every line counts, and a call
//!   without user words takes its `request` argument.
//! - **Answers.** Each request's end answers exactly the delegations whose prompt it holds,
//!   directly or through a steer, plus those that wait for the next end, and no prompt still
//!   in the host's hands. A failed route answers its own delegation with the failure.
//!   A Gemini cancel answers its delegation at once with the cancel, and nothing later does.
//! - **Spoken whole.** While the voice is open, an answer is spoken under its newest delegation
//!   in appends that join back to it. On Gemini it is the newest call's `WHEN_IDLE` response,
//!   and the other calls it answers get `SILENT` ones.
//! - **Appends.** Every GPT-Live append is valid UTF-8 of at most 500 bytes, and every Gemini
//!   context message leaves its turn open.
//! - **Order.** Nothing is sent before the session starts except GPT-Live's close, the thread
//!   so far goes first, and nothing is sent after the close.
//! - **One end.** The voice ends exactly once, and any input after it is unexpected. A Gemini
//!   voice ends at its first close.
//! - **Deterministic.** Each seed runs twice with the same actions.
//! - **No leak.** Every allocation was freed.
//!
//! Usage: voice_sim [first_seed] [count] [--trace | --survey], as `bindings/zig/sim/tree.zig`.
const std = @import("std");
const voice = @import("voice");

const Conversation = voice.Conversation;
const Action = voice.Action;

const words = [_][]const u8{
    "fix",    "the",      "login",  "test", "add", "docs", "why", "is", "it", "slow",
    "café",
    "naïve",
    "漢字",
    "テスト",
    "🙂",
    "rename", "main.zig", "please",
};

const assert = std.debug.assert;

const Speaker = enum { user, assistant };

const Line = struct { speaker: Speaker, start: i64, text: std.ArrayList(u8) };

const Home = union(enum) {
    /// The route is in the host's hands.
    sending: []const u8,
    request: u32,
    next,
    done,
    /// Gemini cancelled it while its route was in the host's hands.
    cancelled,
};

const Delegation = struct { id: []const u8, home: Home };

const Spoken = struct { id: []const u8, text: []const u8 };

const World = struct {
    /// What the conversation allocates, checked for leaks.
    gpa: std.mem.Allocator,
    /// The world's own records.
    arena: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    dialect: voice.Dialect,
    c: Conversation,
    failure: ?[]const u8 = null,
    failure_buf: [512]u8 = undefined,
    log: std.ArrayList(u8) = .empty,
    hash: std.hash.Wyhash = .init(0),

    now: i64 = 0,
    lines: std.ArrayList(Line) = .empty,
    started: bool = false,
    /// The world stepped `close` once, and how many times.
    closes: u32 = 0,
    /// The voice can send nothing more: a close was stepped or the server closed.
    silent: bool = false,
    ended: u32 = 0,
    delegations: std.ArrayList(Delegation) = .empty,
    /// Delegations whose route waits to be stepped, by index.
    routes: std.ArrayList(u32) = .empty,
    history: bool = false,
    /// Whether the first thinking append went out yet.
    thought: bool = false,
    /// Every thinking append's content, in order.
    thinking: std.ArrayList(u8) = .empty,
    /// The newest block of the thread so far, which the voice must send.
    newest: ?[]const u8 = null,

    requests: u32 = 0,
    running: ?u32 = null,
    /// Requests that wait to run, in order.
    queue: std.ArrayList(u32) = .empty,
    /// Steered requests the running request has not read yet.
    steers: std.ArrayList(u32) = .empty,
    /// The running request's last message.
    last: ?[]const u8 = null,

    spoken: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    expected: std.ArrayList(Spoken) = .empty,
    /// Settles this step must report, in order, with their outcome text.
    settles: std.ArrayList(
        struct { ids: []const []const u8, text: []const u8, answered: bool, speaks: bool = true },
    ) = .empty,

    fn rand(w: *World) std.Random {
        return w.rng.random();
    }

    fn chance(w: *World, n: u32) bool {
        assert(n > 0);
        return w.rand().uintLessThan(u32, n) == 0;
    }

    fn fail(w: *World, comptime fmt: []const u8, args: anytype) void {
        if (w.failure != null) return;
        const text = w.arena.print(fmt, args) catch "out of memory";
        const n = @min(text.len, w.failure_buf.len);
        @memcpy(w.failure_buf[0..n], text[0..n]);
        w.failure = w.failure_buf[0..n];
        assert(w.failure.?.len <= w.failure_buf.len);
    }

    fn note(w: *World, comptime fmt: []const u8, args: anytype) void {
        w.log.print(w.arena, fmt ++ "\n", args) catch {};
    }

    fn print(w: *World, comptime fmt: []const u8, args: anytype) []const u8 {
        return w.arena.print(fmt, args) catch "out of memory";
    }

    fn phrase(w: *World, max_words: u32) []const u8 {
        assert(max_words > 0);
        var out: std.ArrayList(u8) = .empty;
        const n = 1 + w.rand().uintLessThan(u32, max_words);
        assert(n <= max_words);
        for (0..n) |i| {
            if (i > 0) out.append(w.arena, ' ') catch {};
            out.appendSlice(w.arena, words[w.rand().uintLessThan(u64, words.len)]) catch {};
        }
        return out.items;
    }

    fn step(w: *World, input: voice.Input) void {
        if (w.failure != null) return;
        const actions = w.c.step(input) catch return w.fail("out of memory", .{});
        w.check(actions);
    }

    fn live(w: *World, comptime fmt: []const u8, args: anytype) void {
        const bytes = w.print(fmt, args);
        w.note("live {s}", .{bytes});
        w.step(.{ .live = bytes });
    }

    fn event(w: *World, e: voice.Event) void {
        w.note("event {s}", .{@tagName(e)});
        w.step(.{ .event = e });
    }

    fn request(w: *World, n: u32) []const u8 {
        // Requests count from 1, and only ones the world made are named.
        assert(n > 0);
        assert(n <= w.requests);
        return w.print("r{d}", .{n});
    }

    fn check(w: *World, actions: []const Action) void {
        const after_end = w.ended > 0;
        var settled: u32 = 0;
        for (actions) |action| {
            w.hash.update(@tagName(action));
            switch (action) {
                .send => |bytes| {
                    w.hash.update(bytes);
                    w.checkSend(bytes);
                },
                .route => |r| {
                    w.hash.update(r.prompt);
                    const i = for (w.delegations.items, 0..) |d, i| {
                        if (std.mem.eql(u8, d.id, r.id)) break i;
                    } else return w.fail("a route for unknown delegation {s}", .{r.id});
                    const home = w.delegations.items[i].home;
                    if (home != .sending) return w.fail(
                        "delegation {s} routed \"{s}\", expected no prompt",
                        .{ r.id, r.prompt },
                    );
                    const expected = home.sending;
                    if (!std.mem.eql(u8, expected, r.prompt)) return w.fail(
                        "delegation {s} routed \"{s}\", expected \"{s}\"",
                        .{ r.id, r.prompt, expected },
                    );
                    w.routes.append(w.arena, @intCast(i)) catch {};
                },
                .settled => |s| {
                    if (settled >= w.settles.items.len) return w.fail(
                        "an answer to {s} that no request end or failed route owes",
                        .{s.ids[0]},
                    );
                    const want = w.settles.items[settled];
                    settled += 1;
                    if (s.ids.len != want.ids.len) return w.fail(
                        "an answer to {d} delegations, expected {d}",
                        .{ s.ids.len, want.ids.len },
                    );
                    for (s.ids, want.ids) |got, id| if (!std.mem.eql(u8, got, id)) return w.fail(
                        "an answer to {s}, expected {s}",
                        .{ got, id },
                    );
                    if (!std.mem.eql(
                        u8,
                        s.outcome.text(),
                        want.text,
                    ) or (s.outcome == .answered) != want.answered) return w.fail(
                        "answered \"{s}\", expected \"{s}\"",
                        .{ s.outcome.text(), want.text },
                    );
                    w.note("settled {d} with {d} bytes", .{ s.ids.len, want.text.len });
                    if (!w.silent and want.speaks) w.expected.append(
                        w.arena,
                        .{ .id = want.ids[want.ids.len - 1], .text = want.text },
                    ) catch {};
                },
                .ended => |reason| {
                    w.hash.update(reason);
                    w.ended += 1;
                },
                .unexpected => |text| if (!after_end) return w.fail("unexpected: {s}", .{text}),
                .delegated, .routed, .live_error => {},
            }
        }
        if (settled != w.settles.items.len) return w.fail(
            "{d} answers owed, {d} given",
            .{ w.settles.items.len, settled },
        );
        w.settles.clearRetainingCapacity();
        assert(settled <= actions.len);
        if (after_end and (actions.len != 1 or actions[0] != .unexpected)) w.fail(
            "input after the end did not give one unexpected",
            .{},
        );
        if (w.ended > 1) w.fail("the voice ended twice", .{});
    }

    fn checkSend(w: *World, bytes: []const u8) void {
        if (std.mem.eql(u8, bytes, "{\"type\":\"session.close\"}")) {
            if (w.dialect == .gemini) w.fail("a GPT-Live close sent to Gemini", .{});
            return;
        }
        if (w.silent) return w.fail("sent after the close: {s}", .{bytes});
        if (!w.started) return w.fail("sent before the session started: {s}", .{bytes});
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            w.arena,
            bytes,
            .{},
        ) catch return w.fail("a send that is not JSON", .{});
        const o = parsed.object;
        if (w.dialect == .gemini) return w.checkGemini(o);
        // `std.json` writes bytes that are not UTF-8 as an array of numbers.
        const content = switch (o.get("content").?) {
            .string => |text| text,
            else => return w.fail("an append that splits a character", .{}),
        };
        if (content.len > voice.max_append_bytes) return w.fail(
            "an append of {d} bytes",
            .{content.len},
        );
        if (!std.unicode.utf8ValidateSlice(content)) return w.fail(
            "an append that splits a character",
            .{},
        );
        const kind = o.get("type").?.string;
        if (std.mem.eql(u8, kind, "session.thinking.append")) return w.thought_(content);
        w.speak(o.get("delegation_id").?.string, content);
    }

    fn thought_(w: *World, content: []const u8) void {
        if (!w.thought and w.history and !std.mem.startsWith(
            u8,
            content,
            voice.history_header,
        )) w.fail("the first thinking append is not the thread so far: {s}", .{content});
        w.thought = true;
        w.thinking.appendSlice(w.arena, content) catch {};
    }

    fn speak(w: *World, id: []const u8, content: []const u8) void {
        const entry = w.spoken.getOrPut(w.arena, id) catch return;
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        entry.value_ptr.appendSlice(w.arena, content) catch {};
    }

    /// A Gemini client message: context that leaves its turn open, or the function responses
    /// to delegate calls, the newest spoken when idle and the others silent.
    fn checkGemini(w: *World, o: std.json.ObjectMap) void {
        if (o.get("clientContent")) |content| {
            const c = content.object;
            if (c.get("turnComplete").? != .bool or c.get("turnComplete").?.bool) return w.fail(
                "context that completes a turn",
                .{},
            );
            const turn = c.get("turns").?.array.items[0].object;
            if (!std.mem.eql(u8, turn.get("role").?.string, "user")) return w.fail(
                "context with the role {s}",
                .{turn.get("role").?.string},
            );
            return w.thought_(turn.get("parts").?.array.items[0].object.get("text").?.string);
        }
        const responses = (o.get("toolResponse") orelse return w.fail(
            "a Gemini message that is neither context nor a tool response",
            .{},
        )).object.get("functionResponses").?.array.items;
        for (responses, 0..) |r, i| {
            const response = r.object.get("response").?.object;
            const want = if (i + 1 == responses.len) "WHEN_IDLE" else "SILENT";
            const got = response.get("scheduling").?.string;
            if (!std.mem.eql(u8, got, want)) return w.fail(
                "response {d} of {d} scheduled {s}",
                .{ i + 1, responses.len, got },
            );
            if (!std.mem.eql(u8, r.object.get("name").?.string, voice.delegate_function))
                return w.fail("a response for another function", .{});
            if (i + 1 < responses.len) continue;
            const text = response.get("result") orelse response.get("error").?;
            w.speak(r.object.get("id").?.string, text.string);
        }
    }

    /// The prompt a delegation at `offset` takes, removing its lines, as the spec says.
    fn take(w: *World, offset: i64) ?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var kept: u32 = 0;
        const before = w.lines.items.len;
        for (w.lines.items) |line| {
            if (line.start >= offset) {
                w.lines.items[kept] = line;
                kept += 1;
                continue;
            }
            const text = std.mem.trim(u8, line.text.items, " ");
            if (line.speaker == .user and text.len > 0) {
                if (out.items.len > 0) out.append(w.arena, '\n') catch {};
                out.appendSlice(w.arena, text) catch {};
            }
        }
        w.lines.shrinkRetainingCapacity(kept);
        assert(w.lines.items.len <= before);
        for (w.lines.items) |line| assert(line.start >= offset);
        return if (out.items.len > 0) out.items else null;
    }

    fn delta(w: *World, speaker: Speaker) void {
        assert(w.started);
        const before = w.now;
        w.now += 1 + @as(i64, w.rand().uintLessThan(u16, 400));
        assert(w.now > before);
        const text = w.print("{s}{s}", .{ if (w.chance(2)) " " else "", w.phrase(3) });
        const last = if (w.lines.items.len > 0) &w.lines.items[w.lines.items.len - 1] else null;
        if (last != null and last.?.speaker == speaker) last.?.text.appendSlice(
            w.arena,
            text,
        ) catch {} else {
            var line: Line = .{ .speaker = speaker, .start = w.now, .text = .empty };
            line.text.appendSlice(w.arena, text) catch {};
            w.lines.append(w.arena, line) catch {};
        }
        const kind = if (speaker == .user) "input" else "output";
        const json = std.json.Stringify.valueAlloc(w.arena, text, .{}) catch return;
        if (w.dialect == .gemini) return w.live(
            "{{\"serverContent\":{{\"{s}Transcription\":{{\"text\":{s}}}}}}}",
            .{ kind, json },
        );
        w.live(
            "{{\"type\":\"session.{s}_transcript.delta\",\"delta\":{s},\"start_ms\":{d},\"end_ms" ++
                "\":{d}}}",
            .{ kind, json, w.now, w.now + 50 },
        );
    }

    fn delegate(w: *World) void {
        assert(w.started);
        assert(w.ended == 0);
        if (w.dialect == .gemini) return w.call();
        // The offset lags the transcript one time in three: before or just after a line's start.
        const offset = if (w.lines.items.len > 0 and w.chance(3)) blk: {
            const line = w.lines.items[w.rand().uintLessThan(u64, w.lines.items.len)];
            break :blk line.start + @as(i64, w.rand().uintLessThan(u8, 2));
        } else w.now + 1;
        const id = w.print("item_{d}", .{w.delegations.items.len});
        const prompt = w.take(offset);
        w.delegations.append(
            w.arena,
            .{ .id = id, .home = if (prompt) |p| .{ .sending = p } else .next },
        ) catch {};
        w.live(
            "{{\"type\":\"session.delegation.created\",\"event_id\":\"e\",\"offset_ms\":{d},\"de" ++
                "legation\":{{\"id\":\"{s}\",\"type\":\"delegation\",\"target\":\"client\"}}}}",
            .{ offset, id },
        );
    }

    /// A Gemini `delegate` call: its prompt is every user line so far, or its `request`.
    fn call(w: *World) void {
        const id = w.print("call_{d}", .{w.delegations.items.len});
        const words_arg: ?[]const u8 = switch (w.rand().uintLessThan(u32, 3)) {
            0 => null,
            1 => "  ",
            else => w.print(" {s} ", .{w.phrase(4)}),
        };
        const prompt = w.take(std.math.maxInt(i64)) orelse if (words_arg) |r| blk: {
            const trimmed = std.mem.trim(u8, r, " ");
            break :blk if (trimmed.len > 0) trimmed else null;
        } else null;
        w.delegations.append(
            w.arena,
            .{ .id = id, .home = if (prompt) |p| .{ .sending = p } else .next },
        ) catch {};
        const args = if (words_arg) |r| w.print(
            ",\"args\":{{\"request\":{s}}}",
            .{std.json.Stringify.valueAlloc(w.arena, r, .{}) catch "\"\""},
        ) else "";
        w.live(
            "{{\"toolCall\":{{\"functionCalls\":[{{\"id\":\"{s}\",\"name\":\"delegate\"{s}}}]}}}}",
            .{ id, args },
        );
    }

    /// A Gemini cancel of a random call, open or settled.
    fn cancelCall(w: *World) void {
        if (w.delegations.items.len == 0) return;
        const d = &w.delegations.items[w.rand().uintLessThan(u64, w.delegations.items.len)];
        switch (d.home) {
            .sending => {
                d.home = .cancelled;
                w.oweCancel(d.id);
            },
            .request, .next => {
                d.home = .done;
                w.oweCancel(d.id);
            },
            .done, .cancelled => {},
        }
        w.live("{{\"toolCallCancellation\":{{\"ids\":[\"{s}\"]}}}}", .{d.id});
    }

    /// The host's send of the oldest waiting route, as the engine's `send` with `steer` runs it.
    fn route(w: *World) void {
        assert(w.routes.items.len > 0);
        const at = w.rand().uintLessThan(u64, w.routes.items.len);
        const i = w.routes.orderedRemove(at);
        const d = &w.delegations.items[i];
        // A route waits only for a delegation the voice routed with a prompt, which a Gemini
        // cancel may have cancelled since.
        switch (d.home) {
            .sending, .cancelled => {},
            .request, .next, .done => unreachable,
        }
        w.note("route {s}", .{d.id});
        // A cancelled delegation's route reports its result and answers no one.
        const cancelled = d.home == .cancelled;
        if (w.chance(10)) {
            const why = "queue-full";
            d.home = .done;
            if (!cancelled) w.owe(
                &.{d.id},
                w.print("Could not send that to the agent: {s}", .{why}),
                false,
            );
            w.step(.{ .routed = .{ .id = d.id, .result = .{ .failed = why } } });
            return;
        }
        w.requests += 1;
        const r = w.requests;
        d.home = if (cancelled) .done else .{ .request = r };
        w.step(.{ .routed = .{ .id = d.id, .result = .{ .request_id = w.request(r) } } });
        if (w.running == null) w.start(r) else w.steers.append(w.arena, r) catch {};
    }

    fn typed(w: *World) void {
        w.requests += 1;
        if (w.running == null) w.start(
            w.requests,
        ) else w.queue.append(w.arena, w.requests) catch {};
        assert(w.running != null);
    }

    fn start(w: *World, r: u32) void {
        assert(w.running == null);
        assert(r <= w.requests);
        w.running = r;
        w.last = null;
        w.event(.{ .prompt = .{ .request_id = w.request(r), .text = w.phrase(4) } });
        w.event(.{ .started = .{ .request_id = w.request(r) } });
    }

    fn message(w: *World) void {
        assert(w.running != null);
        var text: std.ArrayList(u8) = .empty;
        const n = if (w.chance(3)) 100 + w.rand().uintLessThan(
            u32,
            300,
        ) else 1 + w.rand().uintLessThan(u32, 12);
        // One time in six the words run together, as CJK text or a long path does, so an
        // append has no space to end after.
        const joined = w.chance(6);
        for (0..n) |i| {
            if (i > 0 and !joined) text.append(w.arena, if (w.chance(15)) '\n' else ' ') catch {};
            text.appendSlice(w.arena, words[w.rand().uintLessThan(u64, words.len)]) catch {};
        }
        w.last = text.items;
        w.event(.{ .message = .{ .request_id = w.request(w.running.?), .text = text.items } });
    }

    fn readSteer(w: *World) void {
        assert(w.steers.items.len > 0);
        const s = w.steers.orderedRemove(0);
        const into = w.running.?;
        for (w.delegations.items) |*d| if (d.home == .request and d.home.request == s) {
            d.home = .{ .request = into };
        };
        w.event(.{ .steered = .{ .request_id = w.request(into), .from = w.request(s) } });
    }

    /// Records the answer the next step owes.
    fn owe(w: *World, ids: []const []const u8, text: []const u8, answered: bool) void {
        assert(ids.len > 0);
        assert(text.len > 0);
        if (w.ended > 0) return;
        w.settles.append(
            w.arena,
            .{
                .ids = w.arena.dupe([]const u8, ids) catch &.{},
                .text = text,
                .answered = answered,
            },
        ) catch {};
    }

    /// Records the cancel the next step owes, which no response speaks.
    fn oweCancel(w: *World, id: []const u8) void {
        if (w.ended > 0) return;
        const ids = w.arena.dupe([]const u8, &.{id}) catch &.{};
        w.settles.append(
            w.arena,
            .{ .ids = ids, .text = voice.cancelled, .answered = false, .speaks = false },
        ) catch {};
    }

    fn end(w: *World, completed: bool) void {
        const r = w.running.?;
        var ids: std.ArrayList([]const u8) = .empty;
        for (w.delegations.items) |*d| {
            const answers = switch (d.home) {
                .next => true,
                .request => |q| q == r,
                .sending, .done, .cancelled => false,
            };
            if (!answers) continue;
            ids.append(w.arena, d.id) catch {};
            d.home = .done;
        }
        const reason = "overloaded";
        const text = if (!completed) w.print(
            "The agent's turn failed: {s}",
            .{reason},
        ) else w.last orelse "The agent finished without a reply.";
        if (ids.items.len > 0) w.owe(ids.items, text, completed and w.last != null);
        w.running = null;
        if (completed) w.event(
            .{ .completed = .{ .request_id = w.request(r) } },
        ) else w.event(.{ .failed = .{ .request_id = w.request(r), .reason = reason } });
        // Steers the request never read run on their own, then the queue.
        w.queue.insertSlice(w.arena, 0, w.steers.items) catch {};
        w.steers.clearRetainingCapacity();
        if (w.queue.items.len > 0) w.start(w.queue.orderedRemove(0));
        assert(w.steers.items.len == 0);
    }

    fn close(w: *World) void {
        w.closes += 1;
        w.silent = true;
        w.note("close", .{});
        w.step(.close);
        // Gemini has no close event, so its voice ends at the close.
        if (w.dialect == .gemini and w.ended == 0) {
            w.fail("a Gemini close left the voice open", .{});
        }
    }

    fn serverClose(w: *World, reason: []const u8) void {
        assert(reason.len > 0);
        w.silent = true;
        // A transport can close under either dialect, and it is how Gemini closes.
        if (w.dialect == .gemini or w.chance(4)) {
            w.note("disconnected {s}", .{reason});
            return w.step(.{ .disconnected = reason });
        }
        w.live("{{\"type\":\"session.closed\",\"reason\":\"{s}\",\"usage\":{{}}}}", .{reason});
    }

    /// A Gemini message this voice skips or reads only in part.
    fn geminiNoise(w: *World) void {
        switch (w.rand().uintLessThan(u32, 6)) {
            0 => w.live("{{\"usageMetadata\":{{\"totalTokenCount\":42}}}}", .{}),
            1 => w.live("{{\"goAway\":{{\"timeLeft\":\"30s\"}}}}", .{}),
            2 => w.live(
                "{{\"sessionResumptionUpdate\":{{\"newHandle\":\"h\",\"resumable\":true}}}}",
                .{},
            ),
            3 => w.live("{{\"serverContent\":{{\"interrupted\":true}}}}", .{}),
            4 => w.live(
                "{{\"serverContent\":{{\"modelTurn\":{{\"parts\":[{{\"inlineData\":{{" ++
                    "\"mimeType\":\"audio/pcm;rate=24000\",\"data\":\"AAAA\"}}}}]}}," ++
                    "\"turnComplete\":true,\"interactionStatus\":\"IDLE\"}}}}",
                .{},
            ),
            else => if (w.started) w.cancelCall(),
        }
    }

    fn tick(w: *World) void {
        const r = w.rand();
        // A close can come before GPT-Live starts the session.
        if (!w.started and w.closes == 0 and w.chance(30)) return w.close();
        if (!w.started and w.chance(3)) {
            w.started = true;
            if (w.dialect == .gemini) return w.live("{{\"setupComplete\":{{}}}}", .{});
            return w.live(
                "{{\"type\":\"session.started\",\"session\":{{\"id\":\"live_1\"}}}}",
                .{},
            );
        }
        const noise = r.uintLessThan(u32, 4);
        switch (r.uintLessThan(u32, 100)) {
            0...24 => if (w.started) w.delta(.user),
            25...34 => if (w.started) w.delta(.assistant),
            35...44 => if (w.started and w.ended == 0) w.delegate(),
            45...54 => if (w.routes.items.len > 0) w.route(),
            55...59 => w.typed(),
            60...74 => if (w.running != null) w.message(),
            75...79 => if (w.running) |r_| w.event(
                .{ .tool = .{ .request_id = w.request(r_), .tool = "Bash" } },
            ),
            80...84 => if (w.running != null and w.steers.items.len > 0) w.readSteer(),
            85...91 => if (w.running != null) w.end(!w.chance(5)),
            92...95 => if (w.dialect == .gemini) w.geminiNoise() else switch (noise) {
                0 => w.live(
                    "{{\"type\":\"session.usage.updated\",\"usage\":{{\"seconds\":3}}}}",
                    .{},
                ),
                1 => w.live(
                    "{{\"type\":\"error\",\"error\":{{\"code\":null,\"message\":\"slow down\"}}}}",
                    .{},
                ),
                2 => w.live(
                    "{{\"type\":\"error\",\"error\":{{\"code\":\"invalid\",\"message\":\"bad " ++
                        "event\",\"client_event_id\":\"zeptos-voice-1\"}}}}",
                    .{},
                ),
                else => w.live(
                    "{{\"type\":\"session.thinking.appended\",\"client_event_id\":\"x\"}}",
                    .{},
                ),
            },
            96, 97 => if (w.closes == 0 and w.chance(
                8,
            )) w.close() else if (w.closes == 1 and w.ended == 0) {
                if (w.chance(2)) w.serverClose("close_requested") else w.close();
            },
            else => if (w.ended == 0 and w.chance(15)) {
                const reasons = [_][]const u8{
                    "expired",
                    "content",
                    "remote_hangup",
                    "connection_lost",
                };
                w.serverClose(reasons[r.uintLessThan(u64, reasons.len)]);
            },
        }
    }

    fn run(w: *World) void {
        // The thread so far.
        // The thread so far, longer than `max_history_bytes` in one run of four.
        const history = if (w.chance(4)) 30 + w.rand().uintLessThan(
            u32,
            60,
        ) else w.rand().uintLessThan(u32, 4);
        assert(history < 90);
        for (0..history) |i| {
            w.history = true;
            const id = w.print("h{d}", .{i});
            const said = w.print("m{d} {s}", .{ i, w.phrase(9) });
            w.step(
                .{
                    .history = .{
                        .prompt = .{
                            .request_id = id,
                            .text = w.print("p{d} {s}", .{ i, w.phrase(5) }),
                        },
                    },
                },
            );
            w.step(.{ .history = .{ .message = .{ .request_id = id, .text = said } } });
            w.newest = w.print("Agent: {s}", .{said});
        }
        var steps: u32 = 0;
        while (w.failure == null and steps < 400) : (steps += 1) w.tick();
        // End the voice if the run did not, then try one more input.
        while (w.failure == null and w.ended == 0) w.close();
        if (w.failure == null and w.ended != 1) w.fail("the voice ended {d} times", .{w.ended});
        w.step(.close);
        // The thread so far goes first and whole up to its newest block, in at most
        // `max_history_bytes`.
        if (w.newest) |newest| if (std.mem.startsWith(u8, w.thinking.items, voice.history_header)) {
            const at = std.mem.indexOf(
                u8,
                w.thinking.items,
                newest,
            ) orelse return w.fail("the thread so far left out its newest block", .{});
            if (at + newest.len > voice.max_history_bytes) return w.fail(
                "the thread so far took {d} bytes",
                .{at + newest.len},
            );
        };
        for (w.expected.items) |e| {
            const got = if (w.spoken.get(e.id)) |s| s.items else "";
            if (!std.mem.eql(u8, got, e.text)) return w.fail(
                "spoke {d} bytes under {s}, expected the {d} bytes of its answer",
                .{ got.len, e.id, e.text.len },
            );
        }
    }
};

fn runOnce(seed: u64, trace: bool, quiet: bool, hash: *u64) ?[]const u8 {
    const dialect: voice.Dialect = if (seed % 2 == 0) .gpt_live else .gemini;
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var w: World = .{
        .gpa = safe.allocator(),
        .arena = arena.allocator(),
        .rng = .init(seed),
        .dialect = dialect,
        .c = .init(safe.allocator(), dialect),
    };
    w.run();
    hash.* = w.hash.final();
    const failure = if (w.failure) |f| (std.heap.page_allocator.dupe(
        u8,
        f,
    ) catch "out of memory") else null;
    if (trace or (failure != null and !quiet)) std.debug.print("{s}", .{w.log.items});
    w.c.deinit();
    if (safe.deinit() != 0 and failure == null) return "leaked memory";
    return failure;
}

fn runSeed(seed: u64, trace: bool, quiet: bool) ?[]const u8 {
    var first: u64 = 0;
    var second: u64 = 0;
    if (runOnce(seed, trace, quiet, &first)) |failure| return failure;
    if (runOnce(seed, false, true, &second)) |failure| return failure;
    if (first != second) return "two runs of the seed took different actions";
    return null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const first = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 0;
    const seeds = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 2000;
    const flag = if (args.len > 3) args[3] else "";
    // `--survey` runs every seed and lists each failure without its trace.
    const survey = std.mem.eql(u8, flag, "--survey");
    var failures: u64 = 0;
    for (first..first + seeds) |seed| {
        if (runSeed(seed, std.mem.eql(u8, flag, "--trace"), survey)) |failure| {
            failures += 1;
            std.debug.print(
                "voice sim: seed {d} failed: {s}\n  replay: zig build sim -Dsim=voice -Dseed={d}\n",
                .{ seed, failure, seed },
            );
            if (!survey) std.process.exit(1);
        }
    }
    std.debug.print("voice sim: {d} seeds from {d}, {d} failures\n", .{ seeds, first, failures });
    if (failures != 0) std.process.exit(1);
}
