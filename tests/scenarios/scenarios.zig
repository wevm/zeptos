//! Runs every scenario of `scenarios.json` through the Zig SDK against `zeptos-mock`, and compares
//! each transcript with `golden/<name>.json`. `bindings/ts/test/Scenario.ts` runs the same
//! scenarios through the TypeScript package on the wasm engine and compares with the same
//! goldens, so the two bindings agree whenever both pass, and a failure names the binding that
//! drifted. Usage: scenarios ZEPTOS_MOCK TESTS_DIR ZEPTOS [NAME,...]. With
//! `ZEPTOS_SCENARIO_FIRST_FAIL=1` the run stops at its first failure, which `zig build mutants` uses
//! to find the scenario that catches a planted bug.
//!
//! A transcript holds what a binding does that the other can observe: every request the mock
//! received, in order, with its method, path, and parsed body, the outcome of each `wait` step,
//! and every row of every scope of the store, a journal row as its record and payload text
//! (`journalRow`) and an event as its parsed JSON, without its time, which each runner checks
//! against its own clock (`eventRow`).
//! The bindings run a scenario in `/tmp/zeptos-scenarios-zig/<name>` and
//! `/tmp/zeptos-scenarios-wsm/<name>`,
//! paths of one length, so both suites run at once and a journal row that names its directory
//! has the same length on both sides. Both pin `SHELL`, `TMPDIR`, and `TZ` (see `main`). Six
//! normalizations apply to
//! every string, the same on both sides, since each names a machine fact: the workspace's root
//! directory reads `<root>`, the run's date reads `<date>`, a command's time, the time a landing
//! gives a file, a chunk or task id and the size of a reply too long to send read `<n>` (`markers`), the
//! kernel version, platform, and zone read `<fact>` (`facts`), a random UUID reads `<uuid>`, and an agent's random session id reads `<hex>` in its scopes,
//! node, input, request metadata and spawn result, and on the codex harness everywhere in its own
//! requests and scopes, whose item ids, cache key, and client metadata name it. A journal field that holds a cell's snapshot
//! reads `<snapshot>`, since native
//! and wasm cells write different bytes (`isSnapshot`), and the tag of the provider and model that
//! wrote a thought or a signature reads `<tag>`, since it hashes the mock's port (`untagged`).
//!
//! A step the session refuses with `Closed`, `RequestNotFound`, or `CompactionFailed` reads as
//! `{"error": name}` in the results, and the next step runs. `storeFails` makes the store refuse
//! appends, and the
//! `journal-fails-*` scenarios refuse each of a turn's first eight journal appends once and then
//! reopen the session. An event log append that fails is compared only where both bindings close
//! at the same row (`store-fails-log`): the Zig SDK writes each event before `next` returns it,
//! and TypeScript writes the log behind the running engine, so at other rows the turn runs on in
//! TypeScript and the log rows differ. Both then resume the request to the same result.
//! TypeScript appends every row an append finds waiting in one append, so the log scenarios count
//! rows (`rows`), not appends. `crashes` beside `reopen` leaves the lease row of a dead holder.
//!
//! An `inbox` step sends from another task through `client.inbox().send`, as another process
//! would, and records the owner's answer. The `inbox/` scopes are left out of the transcript, since
//! their
//! lease rows hold wall-clock deadlines. A `hand` scenario runs the tools on a native `zeptos hand`.
//!
//! `ZEPTOS_SCENARIO_UPDATE=1` writes each golden from this runner's transcript first. A golden is
//! reviewed like code: it records zeptos's own behavior, and the TypeScript side checks it.
const std = @import("std");
const zeptos = @import("zeptos");
const midnight = @import("midnight");
const sweep = @import("sweep.zig");

/// The provider every runner defines for the `defined-*` scenarios, with one model on each protocol
/// and Messages at a path of its own. Its `gemini-helium` has the id of a model of `google`.
const acme = zeptos.Provider.define(.{
    .id = "acme",
    .base_url = "https://api.acme.example/v1",
    .endpoints = &.{
        .{ .protocol = .@"anthropic-messages", .base_url = "https://api.acme.example/anthropic" },
        .{ .protocol = .@"gemini-interactions", .base_url = "https://api.acme.example/v1beta" },
        .{ .protocol = .@"openai-responses", .base_url = "https://api.acme.example/v1" },
    },
    .models = &.{
        .{ .id = "acme-chat", .context_window = 200_000 },
        .{ .id = "acme-claude", .protocol = .@"anthropic-messages" },
        .{
            .id = "acme-claude-long",
            .context_window = 1_000_000,
            .protocol = .@"anthropic-messages",
        },
        .{
            .id = "acme-claude-small",
            .context_window = 100_000,
            .protocol = .@"anthropic-messages",
        },
        .{ .id = "acme-gpt", .protocol = .@"openai-responses" },
        .{ .id = "acme-long", .context_window = 1_000_000 },
        .{ .id = "acme-priced", .price = "2/10/0.2>1000:4/15/0.4" },
        .{ .id = "gemini-helium", .protocol = .@"gemini-interactions" },
    },
});

const Scenario = struct {
    name: []const u8,
    note: ?[]const u8 = null,
    fixture: []const u8,
    mode: []const u8 = "replay",
    provider: []const u8 = "anthropic",
    session: struct {
        id: []const u8,
        model: ?[]const u8 = null,
        hand: ?[]const u8 = null,
        harness: ?[]const u8 = null,
        system: ?[]const u8 = null,
        maxTokens: ?u32 = null,
        effort: ?[]const u8 = null,
        outputSchema: ?std.json.Value = null,
        maxDepth: u8 = 0,
        /// Whether `parent` and `root` name agents in the tree's messages.
        relativeAddressing: bool = false,
        agentLabels: []const []const u8 = &.{},
        /// Whether each call of a cell sends its own events.
        nestedEvents: bool = true,
        compaction: ?struct { windowTokens: u64 } = null,
        /// The session holds its lease and serves `inbox` steps (`specs/008-inbox`). Null holds it,
        /// since the scenario's client has a store.
        inbox: ?bool = null,
    },
    permissionMode: []const u8 = "bypass",
    /// The model call deadlines, such as a short stall timeout for a stalled stream, and the
    /// deadline of an MCP tool call, which this SDK takes as `Mcp.Options.tool_ms`.
    deadlines: ?struct { stallMs: ?u64 = null, attemptMs: ?u64 = null, toolMs: ?u32 = null } = null,
    /// How the first connects to the provider fail, in order: `offline` as on a machine without a
    /// network, and `host` as an unreachable host on one that has a network.
    refused: []const Refused = &.{},
    /// The most model calls in one turn, the default when null.
    modelCalls: ?u32 = null,
    /// `allow` answers every permit in `ask` mode with allow. Without it every gated call is
    /// denied.
    permit: ?[]const u8 = null,
    /// Sessions send at once, as agents do: the requests go by session (`bySession`).
    concurrent: bool = false,
    /// The client of an agent tree has `acme` too, which `spawn_agent` then lists. A client without
    /// a tree always has it.
    mixed: bool = false,
    /// The `eager_calls` option: a model call goes out beside its journal record.
    eagerCalls: bool = false,
    parallelTools: bool = false,
    /// Code Mode, through the `codeMode` and `sandbox` plugins, whose cells run in a Zembed
    /// sandbox on both bindings. Other scenarios run direct calls with `orchestration = .direct`.
    codeMode: bool = false,
    /// The `trajectory()` plugin. The transcript then holds the session's ATIF trajectory with
    /// version `0.0.0`, read once the session settles.
    trajectory: bool = false,
    /// The cells' step budget (`plugins.sandbox(.{ .interrupt_checks })`), the plugin's default
    /// when null.
    interruptChecks: ?u64 = null,
    /// The setup scripts of the sandbox's image (`plugins.sandbox(.{ .image })`), built with
    /// `zeptos.images.build`.
    image: ?[]const []const u8 = null,
    /// The files the sandbox starts with (`plugins.sandbox(.{ .files })`), by path under
    /// `/workspace`, as text.
    files: ?std.json.ArrayHashMap([]const u8) = null,
    /// The store refuses `times` appends to scopes that start with `prefix` once `after` such
    /// appends succeeded, or with `rows` once they wrote `after` rows, as a store that went away
    /// does (`Failing`). With `torn` the append that reaches `after` rows keeps those it has room
    /// for, as a process killed between two rows leaves them.
    storeFails: ?struct {
        prefix: []const u8,
        after: u32,
        times: u32 = std.math.maxInt(u32),
        rows: bool = false,
        torn: bool = false,
    } = null,
    workspace: ?std.json.ArrayHashMap([]const u8) = null,
    /// The workspace plugin's `rules`, with the workspace's `home` directory as the user's `HOME`.
    rules: bool = false,
    /// The `hand` plugin on a native `zeptos hand` named `h1` whose workspace is the root, over its
    /// stdin and stdout (`stdio`), where it runs cells, or a WebSocket to `zeptos hand --listen`
    /// (`listen`). The hand serves the workspace, so `workspace` then only writes the root's files.
    hand: ?struct {
        transport: []const u8 = "stdio",
        ids: []const []const u8 = &.{},
        /// The `cells` option of every hand.
        cells: @FieldType(zeptos.plugins.HandOptions, "cells") = .brain,
        /// What the hands in `ids` are good for, by id.
        describe: std.json.ArrayHashMap([]const u8) = .{},
        /// Each hand in `ids` declares its workspace, so it starts with the first tool call and
        /// ends `idleMs` after the turn. It appends its process id to `starts` as it starts.
        /// One in `misplaced` declares the root, which it does not report.
        lazy: ?struct { idleMs: u32, misplaced: []const []const u8 = &.{} } = null,
    } = null,
    /// The `mcp` plugin on real servers: each is `zeptos-mock mcp` on a recorded fixture under
    /// `tests/fixtures`, over its stdin and stdout (`stdio`) or over Streamable HTTP at `/mcp`
    /// (`http`). The mock checks every message against the MCP specification.
    mcp: ?struct {
        transport: []const u8,
        servers: []const struct { name: []const u8, fixture: []const u8 },
    } = null,
    tools: []const ToolSpec = &.{},
    /// The MCP servers whose tools `tools` holds. A tool's `result` is then the JSON text of the
    /// server's `CallToolResult`.
    servers: []const zeptos.plugin.McpServer = &.{},
    /// The client's listeners in order (`ListenerSpec`). The transcript then records every event a
    /// listener read, in order, under `asked`.
    listeners: ?[]const ListenerSpec = null,
    steps: []const Step,
};

/// One listener: its event, the tools or session sources it answers for, joined by `|`, or empty
/// for all, and the answers it returns in turn, the last for every later event. A `null` answer
/// makes the listener fail. The client adds the listener once the ones before it read `after` events.
const ListenerSpec = struct {
    on: []const u8,
    after: u32 = 0,
    @"for": []const u8 = "",
    answers: []const std.json.Value,
};

const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: std.json.Value,
    effect: []const u8 = "external",
    result: []const u8 = "",
    /// The results of the tool's calls in turn, the last for every later call, in place of
    /// `result`.
    results: []const []const u8 = &.{},
    isError: bool = false,
    server: []const u8 = "",
    /// How long each call takes.
    delayMs: u32 = 0,
    waits: bool = false,
};

const Step = struct {
    send: ?struct {
        prompt: []const u8,
        requestId: []const u8,
        steer: bool = false,
        hand: ?[]const u8 = null,
        meta: ?std.json.Value = null,
        attachments: []const struct { mediaType: []const u8, data: []const u8, name: []const u8 = "" } = &.{},
    } = null,
    wait: ?[]const u8 = null,
    /// `session.child().create`, whose node the results record without its status, which may move.
    child: ?struct {
        prompt: []const u8 = "",
        requestId: []const u8,
        parentId: u32 = 0,
        model: ?[]const u8 = null,
        provider: ?[]const u8 = null,
        /// The child's turn ends without a word to its parent.
        private: bool = false,
    } = null,
    childSend: ?struct { id: u32, prompt: []const u8, requestId: []const u8 } = null,
    childWait: ?struct { id: u32, requestId: []const u8 } = null,
    steer: ?[]const u8 = null,
    cancel: ?struct { note: bool = true, requestId: ?[]const u8 = null } = null,
    compact: ?bool = null,
    settings: ?struct { model: []const u8 } = null,
    until: ?struct { event: []const u8, count: u32 = 1 } = null,
    reopen: ?bool = null,
    /// With `reopen`, the model and the provider the session opens on in place of its own. `acme` is
    /// the client's second provider.
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    /// With `reopen`, how many holders stopped in the open turn before the one that just closed. The
    /// lease then reads as one that ran out, as after a crash.
    crashes: ?u32 = null,
    /// `session.yield()`, which stops the session at a safe point and closes it.
    yield: ?bool = null,
    /// `client.inbox().send` to the session from the same client, whose answer the results record.
    inbox: ?struct {
        prompt: []const u8,
        requestId: ?[]const u8 = null,
        steer: bool = false,
        agent: ?u32 = null,
        meta: ?std.json.Value = null,
        attachments: []const struct { mediaType: []const u8, data: []const u8, name: []const u8 = "" } = &.{},
    } = null,
};

pub fn main(init: std.process.Init) !void {
    // A stack trace in a Debug build on macOS can swallow a cancelation, and the canceled turn then
    // waits for its command without end.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
    defer _ = safe.deinit();
    const gpa = safe.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{
        .argv0 = .init(init.minimal.args),
        .environ = init.minimal.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.debug.print("usage: scenarios ZEPTOS_MOCK TESTS_DIR ZEPTOS [NAME,...]\n", .{});
        std.process.exit(2);
    }
    // The harnesses name the shell, the codex harness the time zone, and the workspace its task
    // files under `TMPDIR`. Their lengths reach the token estimate of a restored history, so both
    // bindings pin all three to what the goldens record (`bindings/ts/vite.config.ts`).
    var environ = try init.environ_map.clone(arena);
    try environ.put("SHELL", "/bin/bash");
    try environ.put("TMPDIR", "/tmp");
    try environ.put("TZ", "Etc/UTC");
    const update = if (init.environ_map.get("ZEPTOS_SCENARIO_UPDATE")) |v| std.mem.eql(
        u8,
        v,
        "1",
    ) else false;
    const first_fail = if (init.environ_map.get("ZEPTOS_SCENARIO_FIRST_FAIL")) |v| std.mem.eql(
        u8,
        v,
        "1",
    ) else false;
    // `ZEPTOS_SCENARIO_SHARD=I/N` runs every Nth scenario from the Ith, so `zig build` runs N shards
    // beside each other. Each scenario has its own directories, so shards share nothing.
    const shard: [2]u32 = if (init.environ_map.get("ZEPTOS_SCENARIO_SHARD")) |v| parsed: {
        const slash = std.mem.indexOfScalar(u8, v, '/') orelse return error.BadShard;
        break :parsed .{
            try std.fmt.parseInt(u32, v[0..slash], 10),
            try std.fmt.parseInt(u32, v[slash + 1 ..], 10),
        };
    } else .{ 0, 1 };
    if (shard[1] == 0 or shard[0] >= shard[1]) return error.BadShard;
    // `ZEPTOS_SCENARIO_SWEEP=I/N` runs the crash sweep over every Nth crash from the Ith.
    const cuts: ?[2]u32 = if (init.environ_map.get("ZEPTOS_SCENARIO_SWEEP")) |v| parsed: {
        const slash = std.mem.indexOfScalar(u8, v, '/') orelse return error.BadSweep;
        break :parsed .{
            try std.fmt.parseInt(u32, v[0..slash], 10),
            try std.fmt.parseInt(u32, v[slash + 1 ..], 10),
        };
    } else null;
    if (cuts) |c| if (c[1] == 0 or c[0] >= c[1]) return error.BadSweep;
    var crashes: u32 = 0;
    const dir = try std.fs.path.join(arena, &.{ args[2], "scenarios" });
    const text = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ dir, "scenarios.json" }),
        arena,
        .limited(4 << 20),
    );
    const all = try std.json.parseFromSliceLeaky([]const Scenario, arena, text, .{});

    const zeptos_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, args[3], arena);
    var failed: usize = 0;
    var ran: usize = 0;
    // A hung scenario fails the run instead of holding it, so a planted bug that hangs a turn is
    // caught (`AGENTS.md`, waits are bounded).
    _ = try std.Thread.spawn(.{}, watchdog, .{io});
    for (all, 0..) |scenario, index| {
        if (index % shard[1] != shard[0]) continue;
        if (args.len > 4) {
            var names = std.mem.splitScalar(u8, args[4], ',');
            while (names.next()) |name| {
                if (std.mem.eql(u8, name, scenario.name)) break;
            } else continue;
        }
        if (first_fail and failed > 0) break;
        ran += 1;
        watched.name = scenario.name;
        _ = watched.started.fetchAdd(1, .release);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const world: World = .{
            .gpa = gpa,
            .io = io,
            .environ = &environ,
            .zeptos_mock = args[1],
            .tests = args[2],
            .zeptos = zeptos_bin,
        };
        if (cuts) |c| {
            const n = sweepScenario(scratch.allocator(), world, scenario, c) catch |err| {
                std.debug.print("FAIL {s}: {t}\n", .{ scenario.name, err });
                failed += 1;
                continue;
            };
            crashes += n.crashes;
            failed += n.failed;
            if (n.failed == 0) std.debug.print(
                "ok   {s}: {d} crashes\n",
                .{ scenario.name, n.crashes },
            );
            continue;
        }
        const actual = run(
            gpa,
            io,
            scratch.allocator(),
            &environ,
            args[1],
            args[2],
            zeptos_bin,
            scenario,
            null,
        ) catch |err| {
            std.debug.print("FAIL {s}: {t}\n", .{ scenario.name, err });
            failed += 1;
            continue;
        };
        const golden = try arena.print("{s}/golden/{s}.json", .{ dir, scenario.name });
        if (update) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = golden, .data = actual });
        const expected = std.Io.Dir.cwd().readFileAlloc(
            io,
            golden,
            scratch.allocator(),
            .limited(16 << 20),
        ) catch |err| {
            std.debug.print("FAIL {s}: {s}: {t}\n", .{ scenario.name, golden, err });
            failed += 1;
            continue;
        };
        if (!std.mem.eql(u8, try canonical(scratch.allocator(), expected), actual)) {
            const out = try arena.print("/tmp/zeptos-scenarios/zig/{s}.json", .{scenario.name});
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(out).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = actual });
            std.debug.print(
                "FAIL {s}: the Zig SDK's transcript differs from {s}, written to {s}\n",
                .{ scenario.name, golden, out },
            );
            failed += 1;
            continue;
        }
        std.debug.print("ok   {s}\n", .{scenario.name});
    }
    if (cuts != null) std.debug.print("{d} crashes\n", .{crashes});
    std.debug.print("{d} scenarios, {d} failed\n", .{ ran, failed });
    if (ran == 0 or failed != 0) std.process.exit(1);
}

/// What every run of the sweep shares.
const World = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    zeptos_mock: []const u8,
    tests: []const u8,
    zeptos: []const u8,

    fn runWith(w: World, arena: std.mem.Allocator, s: Scenario, probe: *sweep.Probe) !void {
        _ = watched.started.fetchAdd(1, .release);
        // Midnight comes in each run with a crash, and not in the one without, as it can in a sweep
        // of minutes.
        const io = if (probe.cut != null) midnight.before(w.io) else w.io;
        _ = try run(w.gpa, io, arena, w.environ, w.zeptos_mock, w.tests, w.zeptos, s, probe);
    }
};

/// Why the sweep leaves a scenario out, or null.
fn unswept(scenario: Scenario) ?[]const u8 {
    if (scenario.storeFails) |f| if (f.times == std.math.maxInt(u32))
        return "its store never takes an append again";
    // The session that closed is the fifth, and a turn ends once six processes in a row stopped.
    for (scenario.steps) |step| if (step.crashes == 4) return "one more crash ends its turn";
    return null;
}

/// Runs the scenario whole, then once for each crash that `cuts` picks, and returns how many ran
/// and how many failed.
fn sweepScenario(
    arena: std.mem.Allocator,
    world: World,
    scenario: Scenario,
    cuts: [2]u32,
) !struct { crashes: u32, failed: u32 } {
    if (unswept(scenario)) |_| return .{ .crashes = 0, .failed = 0 };
    var whole: sweep.Probe = .{ .arena = arena, .inner = undefined, .io = world.io };
    try world.runWith(arena, scenario, &whole);
    std.debug.assert(!whole.crashed);
    var prompts: std.ArrayList([]const u8) = .empty;
    // A lazy hand counts its starts, and a restart starts it once more. A command in the background
    // dies with its process, so its notice never comes.
    whole.raced = scenario.concurrent or std.mem.eql(u8, scenario.name, "bash-moved") or
        (scenario.hand != null and scenario.hand.?.lazy != null);
    whole.live = scenario.session.maxDepth > 0 or
        (scenario.hand != null and scenario.hand.?.lazy != null);
    for (scenario.steps) |step| {
        if (step.steer != null or step.compact != null or step.cancel != null) whole.raced = true;
        // Its sender runs beside the session.
        if (step.inbox) |sent| {
            whole.raced = true;
            try prompts.append(arena, try std.json.Stringify.valueAlloc(arena, sent.prompt, .{}));
        }
        const send = step.send orelse continue;
        if (send.steer) whole.raced = true;
        try prompts.append(arena, try std.json.Stringify.valueAlloc(arena, send.prompt, .{}));
    }
    whole.prompts = prompts.items;
    whole.compacts = scenario.session.compaction != null;
    for (whole.requests) |request| {
        const body = try std.json.Stringify.valueAlloc(arena, request, .{});
        if (std.mem.indexOf(u8, body, "<compacted_conversation>") != null) whole.compacts = true;
    }
    var crashes: u32 = 0;
    var failed: u32 = 0;
    // The name's hash spreads one shard's crashes over each scenario's appends.
    const skew: u32 = @truncate(std.hash.Fnv1a_64.hash(scenario.name));
    // The turn ended before the append to refuse, so the run is another scenario's.
    if (scenario.storeFails != null and whole.refused == null) return .{ .crashes = 0, .failed = 0 };
    // A scenario that plants a failed append crashes again after it. Other scenarios hold the
    // crashes before it.
    const first: u32 = if (whole.refused) |at| (at + 1) * 2 else 0;
    for (first..@max(first, whole.appends * 2)) |i| {
        const index: u32 = @intCast(i);
        if ((index +% skew) % cuts[1] != cuts[0]) continue;
        var scratch: std.heap.ArenaAllocator = .init(world.gpa);
        defer scratch.deinit();
        const cut: sweep.Cut = .{ .at = index / 2, .landed = index % 2 == 1 };
        var probe: sweep.Probe = .{
            .arena = scratch.allocator(),
            .inner = undefined,
            .io = world.io,
            .cut = cut,
            .raced = whole.raced,
            .counts = for (scenario.steps) |step| {
                if (step.crashes != null) break true;
            } else false,
        };
        watched.name = try arena.print("{s}, append {d} {s}", .{
            scenario.name,
            cut.at,
            if (cut.landed) "landed" else "lost",
        });
        const problem: ?[]const u8 = if (world.runWith(scratch.allocator(), scenario, &probe))
            try sweep.differs(scratch.allocator(), &whole, &probe)
        else |err|
            try scratch.allocator().print("{t}", .{err});
        crashes += 1;
        const why = problem orelse continue;
        failed += 1;
        std.debug.print("FAIL {s}: append {d} to {s} {s}: {s}\n", .{
            scenario.name,
            cut.at,
            probe.scope,
            if (cut.landed) "landed" else "lost",
            why,
        });
    }
    return .{ .crashes = crashes, .failed = failed };
}

/// `text` parsed and written back as the runner writes a transcript, so a golden compares byte
/// for byte with a fresh one whatever its formatting.
fn canonical(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    return stringify(arena, value);
}

fn stringify(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// The scenario's tools, answered with each tool's fixed `result`.
/// The longest a scenario may run, kcov's slowdown included, before the run fails.
const watchdog_seconds = 120;

/// The scenario that runs now, for the watchdog: `started` counts the scenarios begun.
var watched: struct { name: []const u8 = "", started: std.atomic.Value(u32) = .init(0) } = .{};

/// Ends the process when one scenario runs longer than `watchdog_seconds`.
const Refused = enum { offline, host };

/// The `refused` connects of the running scenario. The scenarios run one at a time.
const Network = struct {
    var inner: *const std.Io.VTable = undefined;
    var patched: std.Io.VTable = undefined;
    var refused: []const Refused = &.{};
    var down = false;

    /// `io` with the connects of `list` refused.
    fn over(io: std.Io, list: []const Refused) std.Io {
        if (list.len == 0) return io;
        inner = io.vtable;
        patched = io.vtable.*;
        patched.netConnectIp = connect;
        refused = list;
        down = false;
        return .{ .userdata = io.userdata, .vtable = &patched };
    }

    fn connect(
        userdata: ?*anyopaque,
        address: *const std.Io.net.IpAddress,
        options: std.Io.net.IpAddress.ConnectOptions,
    ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        // The host looks for a route with a datagram socket, which loopback stands in for.
        if (options.mode == .dgram) {
            if (down) return error.NetworkUnreachable;
            return inner.netConnectIp(userdata, &.{ .ip4 = .loopback(9) }, options);
        }
        if (refused.len == 0) return inner.netConnectIp(userdata, address, options);
        down = refused[0] == .offline;
        refused = refused[1..];
        return if (down) error.NetworkUnreachable else error.HostUnreachable;
    }
};

fn watchdog(io: std.Io) void {
    var last: u32 = 0;
    var idle: u32 = 0;
    while (true) {
        io.sleep(.fromSeconds(1), .awake) catch return;
        const now = watched.started.load(.acquire);
        if (now != last) {
            last = now;
            idle = 0;
        } else if (now != 0) {
            idle += 1;
            if (idle >= watchdog_seconds) {
                std.debug.print(
                    "FAIL {s}: no result within {d} s\n",
                    .{ watched.name, watchdog_seconds },
                );
                std.process.exit(1);
            }
        }
    }
}

/// The permit of a scenario with `"permit": "allow"`: every call is allowed.
fn allowAll(_: ?*anyopaque, _: zeptos.plugin.ToolCall) ?[]const u8 {
    return null;
}

const Tools = struct {
    io: std.Io,
    probe: ?*sweep.Probe,
    specs: []const ToolSpec,
    /// The calls each spec answered.
    calls: []u32,

    fn call(
        ctx: ?*anyopaque,
        c: zeptos.plugin.ToolCall,
    ) anyerror!zeptos.plugin.Result { // tidy: vtable
        const self: *Tools = @ptrCast(@alignCast(ctx.?));
        for (self.specs, self.calls) |spec, *n| if (std.mem.eql(u8, spec.name, c.name)) {
            defer n.* += 1;
            if (self.probe) |p| try p.ran(c.name, c.input);
            if (spec.delayMs > 0) try self.io.sleep(.fromMilliseconds(spec.delayMs), .awake);
            if (spec.results.len == 0) return .{ .text = spec.result, .is_error = spec.isError };
            return .{
                .text = spec.results[@min(n.*, spec.results.len - 1)],
                .is_error = spec.isError,
            };
        };
        return error.UnknownTool;
    }
};

/// A scenario's listener: it records each event it reads and returns its spec's answers in turn.
const Asked = struct {
    spec: ListenerSpec,
    client: *zeptos.Client,
    log: *std.json.Array,
    /// Every listener of the scenario, of which some wait for their `after`.
    all: []Asked,
    added: bool = false,
    /// In the sweep, a question is asked again after the crash when no record holds its answer, and
    /// gets its latest answer. A batch can ask several about its calls, which their ids tell apart.
    /// Of the others, only the last one before the crash can come again.
    probe: ?*sweep.Probe = null,
    revived: bool = false,
    questions: std.ArrayList([]const u8) = .empty,
    /// The questions of the session that the store's own refusal ended. The run without a crash
    /// asks those again too, so they do not count here.
    refused: ?usize = null,

    /// Adds the listener to its client once it is due.
    fn add(self: *Asked) !void {
        if (self.added or self.log.items.len < self.spec.after) return;
        self.added = true;
        const name = try std.mem.replaceOwned(u8, self.log.allocator, self.spec.on, ".", "_");
        const event = std.meta.stringToEnum(zeptos.hooks.Event, name) orelse
            return error.UnknownEvent;
        switch (event) {
            inline else => |named| try self.client.on(named, self.listener(named)),
        }
    }

    /// The listener for `event`, whose strings and JSON the transcript names as TypeScript does.
    fn listener(self: *Asked, comptime event: zeptos.hooks.Event) zeptos.hooks.Listener(event) {
        const Answers = struct {
            fn run(ctx: ?*anyopaque, input: event.Input()) anyerror!event.Answer() { // tidy: vtable
                const asked: *Asked = @ptrCast(@alignCast(ctx.?));
                if (event == .@"error") {
                    _ = try asked.record(input);
                    return;
                }
                const about = comptime event == .tool_call or event == .tool_result;
                const subject =
                    if (about) input.tool else if (event == .session_start) input.source else "";
                if (!asked.wants(subject)) return .{};
                const value = try asked.next(
                    try asked.record(input),
                    if (about) input.call_id else "",
                );
                return answer(event.Answer(), input.arena, value);
            }
        };
        return .{ .ctx = self, .run = Answers.run };
    }

    fn wants(self: *const Asked, subject: []const u8) bool {
        if (self.spec.@"for".len == 0) return true;
        var names = std.mem.splitScalar(u8, self.spec.@"for", '|');
        while (names.next()) |name| if (std.mem.eql(u8, name, subject)) return true;
        return false;
    }

    /// The transcript's entry for `input`, without its session.
    fn record(self: *Asked, input: anytype) !std.json.Value {
        const a = self.log.allocator;
        var entry: std.json.ObjectMap = .empty;
        try entry.put(a, "on", .{ .string = self.spec.on });
        inline for (.{
            .{ "agent_id", "agentId" }, .{ "call_id", "callId" },
            .{ "command", "command" },  .{ "continued", "continued" },
            .{ "event", "event" },      .{ "input", "input" },
            .{ "message", "message" },  .{ "prompt", "prompt" },
            .{ "result", "result" },    .{ "source", "source" },
            .{ "tool", "tool" },
        }) |names| if (@hasField(@TypeOf(input), names[0])) {
            const field = @field(input, names[0]);
            const json = std.mem.eql(u8, names[0], "input") or std.mem.eql(u8, names[0], "result");
            const value: ?std.json.Value = switch (@TypeOf(field)) {
                bool => .{ .bool = field },
                ?u32 => if (field) |id| .{ .integer = id } else null,
                ?[]const u8 => if (field) |text| .{ .string = try a.dupe(u8, text) } else null,
                []const u8 => if (json)
                    try std.json.parseFromSliceLeaky(
                        std.json.Value,
                        a,
                        try a.dupe(u8, field),
                        .{},
                    )
                else
                    .{ .string = try a.dupe(u8, field) },
                zeptos.hooks.Event => .{
                    .string = try std.mem.replaceOwned(u8, a, @tagName(field), "_", "."),
                },
                else => comptime unreachable,
            };
            if (value) |v| try entry.put(a, names[1], v);
        };
        try self.log.append(.{ .object = entry });
        for (self.all) |*other| try other.add();
        return .{ .object = entry };
    }

    /// The spec's answer to the event `entry`, about call `call` if about any.
    fn next(self: *Asked, entry: std.json.Value, call: []const u8) !std.json.Value {
        const a = self.log.allocator;
        const question = try std.json.Stringify.valueAlloc(a, entry, .{});
        const asked = self.questions.items;
        const again: ?usize = again: {
            const probe = self.probe orelse break :again null;
            if (probe.refused != null and self.refused == null) self.refused = asked.len;
            if (!probe.crashed) break :again null;
            defer self.revived = true;
            const from = if (call.len > 0)
                0
            else if (self.revived) asked.len else asked.len -| 1;
            var i = asked.len;
            while (i > @max(from, self.refused orelse 0)) {
                i -= 1;
                if (std.mem.eql(u8, asked[i], question)) break :again i;
            }
            break :again null;
        };
        if (again == null) try self.questions.append(a, question);
        const turn = again orelse self.questions.items.len - 1;
        return self.spec.answers[@min(turn, self.spec.answers.len - 1)];
    }

    /// `value`, a spec's answer, as the SDK's.
    fn answer(comptime Answer: type, arena: std.mem.Allocator, value: std.json.Value) !Answer {
        if (value != .object) return error.ListenerFailed;
        var out: Answer = .{};
        for (value.object.keys(), value.object.values()) |key, field| {
            var known = false;
            inline for (@typeInfo(Answer).@"struct".field_names) |name| {
                if (std.mem.eql(u8, name, key)) {
                    known = true;
                    if (comptime std.mem.eql(u8, name, "decision")) {
                        const decision = std.meta.stringToEnum(zeptos.hooks.Decision, field.string);
                        @field(out, name) = decision orelse return error.UnknownDecision;
                    } else @field(out, name) = if (field == .string)
                        field.string
                    else
                        try std.json.Stringify.valueAlloc(arena, field, .{});
                }
            }
            if (!known) return error.UnknownAnswer;
        }
        return out;
    }
};

/// Adds a scenario's `listeners` to `client`, which record into `log`.
fn addListeners(
    arena: std.mem.Allocator,
    client: *zeptos.Client,
    specs: []const ListenerSpec,
    log: *std.json.Array,
    probe: ?*sweep.Probe,
) !void {
    const all = try arena.alloc(Asked, specs.len);
    for (specs, all) |spec, *asked|
        asked.* = .{ .spec = spec, .client = client, .log = log, .all = all, .probe = probe };
    for (all) |*asked| try asked.add();
}

/// A running `zeptos-mock` recording into `record`.
const Mock = struct {
    child: std.process.Child,
    url: []const u8,

    fn start(
        io: std.Io,
        arena: std.mem.Allocator,
        zeptos_mock: []const u8,
        mode: []const u8,
        fixture: []const u8,
        record: ?[]const u8,
    ) !Mock {
        const with_record = [_][]const u8{
            zeptos_mock,
            mode,
            fixture,
            "--record",
            record orelse "",
            "--restarts",
        };
        var child = try std.process.spawn(
            io,
            .{
                .argv = if (record != null) &with_record else with_record[0..3],
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .pipe,
            },
        );
        var buffer: [64]u8 = undefined;
        var reader = child.stdout.?.reader(io, &buffer);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const port = std.mem.trimEnd(u8, line["{\"port\":".len..], "}");
        return .{ .child = child, .url = try arena.print("http://127.0.0.1:{s}", .{port}) };
    }

    /// Closes stdin, which ends the mock, and fails when it refused a request.
    fn stop(self: *Mock, io: std.Io, arena: std.mem.Allocator) !void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        var buffer: [4096]u8 = undefined;
        var reader = self.child.stderr.?.reader(io, &buffer);
        const log = try reader.interface.allocRemaining(arena, .limited(1 << 20));
        _ = try self.child.wait(io);
        if (std.mem.indexOf(u8, log, "zeptos-mock: request ") != null) {
            std.debug.print("{s}", .{log});
            return error.MockRefusedRequest;
        }
    }
};

fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    shared: *const std.process.Environ.Map,
    zeptos_mock: []const u8,
    tests: []const u8,
    zeptos_bin: []const u8,
    scenario: Scenario,
    probe: ?*sweep.Probe,
) ![]const u8 {
    // As long as the TypeScript side's `/tmp/zeptos-scenarios-wsm`, so journal rows match in length.
    // The trace build (`zig build traces`) and the sweep run beside this one in directories of their
    // own.
    const traced = std.meta.Child(@FieldType(zeptos.Session, "engine")).trace_dir != null;
    const base = try arena.print("/tmp/zeptos-scenarios-{s}/{s}", .{
        if (traced) "trc" else if (probe != null) "swp" else "zig",
        scenario.name,
    });
    const record = try std.fs.path.join(arena, &.{ base, "record" });
    const root_dir = try std.fs.path.join(arena, &.{ base, "root" });
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, record);
    try cwd.createDirPath(io, root_dir);
    defer cwd.deleteTree(io, base) catch {};
    const root = try cwd.realPathFileAlloc(io, root_dir, arena);
    var own = try shared.clone(arena);
    _ = own.swapRemove("CODEX_HOME");
    if (scenario.rules) try own.put("HOME", try std.fs.path.join(arena, &.{ root, "home" }));
    // In a sweep each Bash command writes itself to a log before it runs.
    const command_log = try std.fs.path.join(arena, &.{ base, "commands" });
    if (probe != null) {
        const script = try std.fs.path.join(arena, &.{ base, "log.sh" });
        try cwd.writeFile(io, .{ .sub_path = script, .data = try arena.print(
            "[ -z \"$BASH_EXECUTION_STRING\" ] || printf '%s\\0' \"$BASH_EXECUTION_STRING\" >> {s}\n",
            .{command_log},
        ) });
        try own.put("BASH_ENV", script);
    }
    const environ = &own;
    if (scenario.workspace) |files| for (files.map.keys(), files.map.values()) |name, content| {
        const path = try std.fs.path.join(arena, &.{ root, name });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = content });
    };

    var mock: Mock = try .start(
        io,
        arena,
        zeptos_mock,
        scenario.mode,
        try std.fs.path.join(arena, &.{ tests, "fixtures", scenario.fixture }),
        record,
    );
    var mock_stopped = false;
    defer if (!mock_stopped) mock.stop(io, arena) catch {};

    const key = "test-key";
    const second = acme(.{ .api_key = key, .base_url = try arena.print("{s}/v1", .{mock.url}) });
    const provider: zeptos.Provider = if (std.mem.eql(u8, scenario.provider, "anthropic"))
        zeptos.providers.anthropic(.{ .api_key = key, .base_url = mock.url })
    else if (std.mem.eql(u8, scenario.provider, "openai"))
        zeptos.providers.openai(.{ .api_key = key, .base_url = mock.url })
    else if (std.mem.eql(u8, scenario.provider, "deepseek"))
        zeptos.providers.deepseek(.{ .api_key = key, .base_url = mock.url })
    else if (std.mem.eql(u8, scenario.provider, "google"))
        zeptos.providers.google(.{ .api_key = key, .base_url = mock.url })
    else if (std.mem.eql(u8, scenario.provider, "openaiCompatible"))
        zeptos.providers.openaiCompatible(.{ .api_key = key, .base_url = mock.url })
    else if (std.mem.eql(u8, scenario.provider, "acme"))
        second
    else if (std.mem.eql(u8, scenario.provider, "xai"))
        zeptos.providers.xai(.{ .api_key = key, .base_url = mock.url })
    else
        return error.UnknownProvider;

    var tools: Tools = .{
        .io = io,
        .probe = probe,
        .specs = scenario.tools,
        .calls = try arena.alloc(u32, scenario.tools.len),
    };
    @memset(tools.calls, 0);
    const definitions = try arena.alloc(zeptos.plugin.Tool, scenario.tools.len);
    for (definitions, scenario.tools) |*d, spec| d.* = .{
        .name = spec.name,
        .description = spec.description,
        .input_schema = try std.json.Stringify.valueAlloc(arena, spec.inputSchema, .{}),
        .effect = std.meta.stringToEnum(
            zeptos.plugin.Effect,
            spec.effect,
        ) orelse return error.UnknownEffect,
        .server = spec.server,
        .waits = spec.waits,
    };
    var plugins: std.ArrayList(zeptos.Plugin) = .empty;
    // A hand serves the workspace itself, so the root's files reach it through the hand.
    if (scenario.workspace != null and scenario.hand == null) try plugins.append(
        arena,
        zeptos.plugins.workspace(.{ .root = root, .rules = scenario.rules }),
    );
    if (scenario.codeMode) {
        var options: zeptos.plugin.Sandbox = .{};
        if (scenario.interruptChecks) |n| options.interrupt_checks = n;
        if (scenario.files) |files| {
            const seeded = try arena.alloc(zeptos.plugin.Sandbox.File, files.map.count());
            for (seeded, files.map.keys(), files.map.values()) |*file, path, data|
                file.* = .{ .path = path, .data = data };
            options.files = seeded;
        }
        if (scenario.image) |scripts| options.image = try zeptos.images.build(
            arena,
            .{ .scripts = scripts },
        );
        try plugins.append(arena, zeptos.plugins.codeMode());
        try plugins.append(arena, zeptos.plugins.sandbox(options));
    }
    var listener: ?std.process.Child = null;
    defer if (listener) |*l| {
        l.kill(io);
    };
    if (scenario.hand) |h| {
        const stdio = std.mem.eql(u8, h.transport, "stdio");
        if (!stdio and !std.mem.eql(u8, h.transport, "listen")) return error.UnknownTransport;
        for (h.ids) |id| {
            const dir = try arena.print("{s}/{s}", .{ root, id });
            const misplaced = if (h.lazy) |lazy| for (lazy.misplaced) |other| {
                if (std.mem.eql(u8, other, id)) break true;
            } else false else false;
            try plugins.append(arena, zeptos.plugins.hand(.{
                .cells = h.cells,
                .description = h.describe.map.get(id),
                .id = id,
                .command = if (h.lazy == null)
                    try arena.print("{s} hand --stdio -C {s}", .{ zeptos_bin, dir })
                else
                    try arena.print(
                        "echo $$ >> {s}/starts && exec {s} hand --stdio -C {s}",
                        .{ dir, zeptos_bin, dir },
                    ),
                .idle_ms = if (h.lazy) |lazy| lazy.idleMs else null,
                .root = root,
                .workspace = if (h.lazy == null) null else if (misplaced) root else dir,
            }));
        }
        if (h.ids.len == 0) try plugins.append(arena, zeptos.plugins.hand(if (stdio)
            .{
                .cells = h.cells,
                .command = try arena.print(
                    "{s} hand --stdio --name h1 -C {s}",
                    .{ zeptos_bin, root },
                ),
                .root = root,
            }
        else
            .{
                .cells = h.cells,
                .url = try listen(io, arena, zeptos_bin, root, &listener),
                .token = "t",
                .root = root,
            }));
    }
    // The servers live until the client ends, and an HTTP server's mock until the transcript.
    var mcp_mocks: std.ArrayList(Mock) = .empty;
    defer for (mcp_mocks.items) |*m| m.stop(io, arena) catch {};
    var servers: ?zeptos.Mcp = null;
    defer if (servers) |*m| m.deinit();
    if (scenario.mcp) |m| {
        const stdio = std.mem.eql(u8, m.transport, "stdio");
        if (!stdio and !std.mem.eql(u8, m.transport, "http")) return error.UnknownTransport;
        const list = try arena.alloc(zeptos.mcp.Server, m.servers.len);
        for (list, m.servers) |*server, spec| {
            const fixture = try std.fs.path.join(arena, &.{ tests, "fixtures", spec.fixture });
            if (stdio) {
                server.* = .{ .name = spec.name, .command = zeptos_mock, .args = try arena.dupe(
                    []const u8,
                    &.{ "mcp", fixture },
                ) };
                continue;
            }
            try mcp_mocks.append(arena, try .start(io, arena, zeptos_mock, "mcp", fixture, null));
            server.* = .{ .name = spec.name, .url = try arena.print(
                "{s}/mcp",
                .{mcp_mocks.items[mcp_mocks.items.len - 1].url},
            ) };
        }
        const tool_ms = if (scenario.deadlines) |d| d.toolMs else null;
        servers = try zeptos.Mcp.connect(gpa, io, .{
            .servers = list,
            .environ = environ,
            .tool_ms = tool_ms orelse (zeptos.mcp.Options{ .servers = list }).tool_ms,
        });
        try plugins.append(arena, servers.?.plugin());
    }
    if (scenario.trajectory) try plugins.append(arena, zeptos.plugins.trajectory());
    if (definitions.len != 0) try plugins.append(
        arena,
        .{
            .id = "tools",
            .tools = definitions,
            .run = .{ .ctx = &tools, .call = Tools.call },
            .servers = scenario.servers,
        },
    );

    var memory: zeptos.store.Memory = .init(gpa);
    defer memory.deinit();
    var failing: Failing = .{
        .inner = memory.store(),
        .prefix = if (scenario.storeFails) |f| f.prefix else "",
        .after = if (scenario.storeFails) |f| f.after else std.math.maxInt(u32),
        .times = if (scenario.storeFails) |f| f.times else 0,
        .rows = if (scenario.storeFails) |f| f.rows else false,
        .torn = if (scenario.storeFails) |f| f.torn else false,
        .io = io,
    };
    if (probe) |p| p.inner = if (scenario.storeFails != null) failing.store() else memory.store();
    var asked_log: std.json.Array = .init(arena);
    var client: zeptos.Client = try .init(gpa, Network.over(io, scenario.refused), .{
        .providers = if (std.mem.eql(u8, provider.id, second.id) or
            (scenario.session.maxDepth > 0 and !scenario.mixed))
            &.{provider}
        else
            &.{ provider, second },
        .plugins = plugins.items,
        .defaults = &.{},
        .permission_mode = std.meta.stringToEnum(
            zeptos.Client.PermissionMode,
            scenario.permissionMode,
        ) orelse return error.UnknownPermissionMode,
        .permit = if (scenario.permit) |p| if (std.mem.eql(u8, p, "allow")) .{
            .call = allowAll,
        } else return error.UnknownPermit else null,
        .parallel_tools = scenario.parallelTools,
        .eager_calls = scenario.eagerCalls,
        .deadlines = if (scenario.deadlines) |d| .{
            .stall_ms = d.stallMs orelse (@FieldType(zeptos.Client.Options, "deadlines"){}).stall_ms,
            .attempt_ms = d.attemptMs orelse (@FieldType(zeptos.Client.Options, "deadlines"){}).attempt_ms,
        } else .{},
        .limits = .{ .model_calls = scenario.modelCalls orelse 500 },
        // A fixed seed keeps each retry's wait the same in both bindings and in the goldens.
        .retry_seed = 0,
        .store = if (probe) |p| p.store() else failing.store(),
        .environ_map = environ,
    });
    defer client.deinit();
    if (scenario.listeners) |specs| try addListeners(arena, &client, specs, &asked_log, probe);
    const options: zeptos.Session.Options = .{
        .id = scenario.session.id,
        .model = scenario.session.model,
        .harness = if (scenario.session.harness) |h| std.meta.stringToEnum(
            zeptos.Session.Harness,
            h,
        ) orelse return error.UnknownHarness else null,
        .system = scenario.session.system,
        .max_tokens = scenario.session.maxTokens,
        .effort = if (scenario.session.effort) |e| std.meta.stringToEnum(
            zeptos.Session.Effort,
            e,
        ) orelse return error.UnknownEffort else null,
        .output_schema = if (scenario.session.outputSchema) |s| try std.json.Stringify.valueAlloc(
            arena,
            s,
            .{},
        ) else null,
        .max_depth = scenario.session.maxDepth,
        .relative_addressing = scenario.session.relativeAddressing,
        .agent_labels = scenario.session.agentLabels,
        .nested_events = scenario.session.nestedEvents,
        .hand = scenario.session.hand,
        .orchestration = if (scenario.codeMode) null else .direct,
        .compaction = if (scenario.session.compaction) |c| .{
            .window_tokens = c.windowTokens,
        } else null,
        .inbox = scenario.session.inbox,
        // A sweep waits for a dead owner's lease once per crash.
        .lease_ms = if (probe != null) 6_000 else zeptos.inbox.default_lease_ms,
        // The agents' events go to their embedded trajectories.
        .child_events = scenario.trajectory,
    };
    var session = try client.session(options);
    // The date changes here in the runs that the sweep crashes.
    midnight.pass(io);

    var results: std.json.Array = .init(arena);
    // How many events of each type `next` returned, for `until`.
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    var run_state: Run = .{
        .io = io,
        .arena = arena,
        .client = &client,
        .options = options,
        .session = session,
        .results = &results,
        .seen = &seen,
        .probe = probe,
        .memory = memory.store(),
        .mock_url = mock.url,
    };
    defer if (run_state.open) run_state.session.deinit();
    for (scenario.steps) |step| {
        // A step the session refuses reads as its error's name, as TypeScript's
        // `Session.ClosedError` reads `Closed`.
        run_state.stepAcross(step) catch |err| switch (err) {
            error.Closed,
            error.CompactionFailed,
            error.Conflict,
            error.InvalidCommand,
            error.QueueFull,
            error.RequestNotFound,
            error.UnknownProvider,
            => {
                var o: std.json.ObjectMap = .empty;
                try o.put(arena, "error", .{ .string = @errorName(err) });
                try results.append(.{ .object = o });
            },
            else => return err,
        };
        session = run_state.session;
    }
    // Run what is left until the session waits for nothing, as `Session.settle` does.
    if (probe != null) {
        try run_state.settle();
        session = run_state.session;
    } else if (session.status != .closed) while (try session.next()) |_| {};
    const folded: ?[]const u8 = if (session.trajectory()) |t| folded: {
        var out: std.Io.Writer.Allocating = .init(arena);
        try t.write(&out.writer, session.id, "0.0.0");
        break :folded out.written();
    } else null;
    session.deinit();
    run_state.open = false;
    mock_stopped = true;
    // After a crash the sweep compares every request instead: a model that reads an interrupted
    // call may need a reply that the script does not hold.
    mock.stop(io, arena) catch |err| if (probe == null or !probe.?.crashed) return err;

    var transcript: std.json.ObjectMap = .empty;
    var requests: std.json.Array = .init(arena);
    var n: usize = 0;
    while (true) : (n += 1) {
        const path = try arena.print("{s}/req-{d}.json", .{ record, n });
        const entry_text = cwd.readFileAlloc(
            io,
            path,
            arena,
            .limited(16 << 20),
        ) catch |err| switch (err) {
            error.FileNotFound => break,
            else => return err,
        };
        const entry = try std.json.parseFromSliceLeaky(
            struct { method: []const u8, path: []const u8, body: []const u8 },
            arena,
            entry_text,
            .{ .ignore_unknown_fields = true },
        );
        var request: std.json.ObjectMap = .empty;
        try request.put(arena, "method", .{ .string = entry.method });
        try request.put(arena, "path", .{ .string = entry.path });
        try request.put(
            arena,
            "body",
            if (entry.body.len == 0) .null else try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                entry.body,
                .{},
            ),
        );
        try requests.append(.{ .object = request });
    }
    if (probe) |p| {
        p.requests = (try normalize(arena, io, .{ .array = requests }, root)).array.items;
        p.results = (try normalize(arena, io, .{ .array = results }, root)).array.items;
        const log = cwd.readFileAlloc(io, command_log, arena, .limited(1 << 20)) catch "";
        var commands = std.mem.splitScalar(u8, log, 0);
        while (commands.next()) |command| {
            // `run_on_hand`'s own steps (`src/core/offload.sh`) hold random keys. The command that
            // they carry is logged on its own.
            if (command.len == 0 or std.mem.indexOf(u8, command, offload_steps) != null) continue;
            try sweep.count(arena, &p.commands, try sweep.plain(arena, try times(arena, command)));
        }
        return "";
    }
    // Agents send at once, so their requests go by session, each session's in order, and the
    // sessions sort by their normalized text.
    try transcript.put(
        arena,
        "requests",
        if (scenario.concurrent)
            try bySession(arena, io, requests, root)
        else
            try normalize(arena, io, .{ .array = requests }, root),
    );
    try transcript.put(arena, "results", try normalize(arena, io, .{ .array = results }, root));
    if (scenario.listeners != null) try transcript.put(
        arena,
        "asked",
        try normalize(arena, io, .{ .array = asked_log }, root),
    );

    // Each scope under its normalized name, sorted, and a name that normalizes alike, such as
    // two agents' journals, ordered by its rows and numbered.
    const Scope = struct { name: []const u8, rows: std.json.Value, text: []const u8 };
    var scopes: std.ArrayList(Scope) = .empty;
    var it = memory.scopes.iterator();
    while (it.next()) |entry| {
        // Lease rows hold wall-clock deadlines, so the inbox is compared by the answers.
        if (std.mem.startsWith(u8, entry.key_ptr.*, "inbox/")) continue;
        var rows: std.json.Array = .init(arena);
        const journal = std.mem.startsWith(u8, entry.key_ptr.*, "journal/");
        for (entry.value_ptr.items) |row| try rows.append(
            if (journal)
                try journalRow(arena, row)
            else if (std.mem.startsWith(u8, entry.key_ptr.*, "log/"))
                try eventRow(arena, io, row)
            else
                try std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{}),
        );
        // Agents change their nodes at once, so the order of a tree's rows varies, and its
        // last row for each node does not.
        if (scenario.concurrent and std.mem.startsWith(
            u8,
            entry.key_ptr.*,
            "tree/",
        )) rows = try lastByNode(arena, rows);
        const scope = entry.key_ptr.*;
        // An agent's own rows can name its random session id, as codex item ids do.
        if (std.mem.lastIndexOfScalar(u8, scope, '/')) |slash| if (isHexId(scope[slash + 1 ..])) {
            const text = try replace(arena, try compact(arena, .{ .array = rows }), scope[slash + 1 ..], "<hex>");
            rows = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).array;
        };
        const normalized = try normalize(arena, io, .{ .array = rows }, root);
        const name = for ([_][]const u8{ "child/", "journal/", "log/", "owner/" }) |prefix| {
            if (std.mem.cutPrefix(u8, scope, prefix)) |id| {
                if (isHexId(id)) break try arena.print("{s}<hex>", .{prefix});
            }
        } else (try normalize(arena, io, .{ .string = scope }, root)).string;
        try scopes.append(
            arena,
            .{
                .name = name,
                .rows = normalized,
                .text = try compact(arena, normalized),
            },
        );
    }
    std.mem.sort(Scope, scopes.items, {}, struct {
        fn less(_: void, a: Scope, b: Scope) bool {
            const order = std.mem.order(u8, a.name, b.name);
            return order == .lt or (order == .eq and std.mem.lessThan(u8, a.text, b.text));
        }
    }.less);
    var store: std.json.ObjectMap = .empty;
    for (scopes.items, 0..) |scope, i| {
        var same: usize = 0;
        for (scopes.items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, scope.name)) same += 1;
        }
        try store.put(
            arena,
            if (same == 0) scope.name else try arena.print("{s}#{d}", .{ scope.name, same }),
            scope.rows,
        );
    }
    try transcript.put(arena, "store", .{ .object = store });
    if (folded) |text| try transcript.put(arena, "trajectory", try normalize(
        arena,
        io,
        try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}),
        root,
    ));
    return stringify(arena, .{ .object = transcript });
}

/// The last of `rows` for each `node`, by node.
fn lastByNode(arena: std.mem.Allocator, rows: std.json.Array) !std.json.Array {
    var last: std.AutoArrayHashMapUnmanaged(i64, std.json.Value) = .empty;
    for (rows.items) |row| try last.put(arena, row.object.get("node").?.integer, row);
    const Sort = struct {
        keys: []const i64,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.keys[a] < ctx.keys[b];
        }
    };
    last.sort(Sort{ .keys = last.keys() });
    var out: std.json.Array = .init(arena);
    try out.appendSlice(last.values());
    return out;
}

/// `value` as JSON on one line, the key that orders sessions and scopes.
fn compact(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// What names a request's session in `bySession`.
fn sessionOf(arena: std.mem.Allocator, body: std.json.ObjectMap) ![]const u8 {
    if (body.get("prompt_cache_key")) |key| return key.string;
    if (body.get("metadata")) |metadata| return (try std.json.parseFromSliceLeaky(
        struct { session_id: []const u8 },
        arena,
        metadata.object.get("user_id").?.string,
        .{ .ignore_unknown_fields = true },
    )).session_id;
    if (body.get("input")) |steps| return steps.array.items[0].object.get("content").?
        .array.items[0].object.get("text").?.string;
    var users: u32 = 0;
    for (body.get("messages").?.array.items) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "user")) continue;
        users += 1;
        switch (message.object.get("content").?) {
            .array => |blocks| return blocks.items[0].object.get("text").?.string,
            .string => |text| if (users == 2) return text,
            else => return error.InvalidRequest,
        }
    }
    return error.InvalidRequest;
}

/// The requests by session, each session named by `metadata.user_id` as the claude harness sends
/// it, or by `prompt_cache_key` as the codex harness does, normalized, and sorted by their text. A
/// Chat Completions request names no session, so its first message after the environment does: the
/// prompt, or an agent's task. Interactions and plain requests name none either, so the text of
/// their first message does.
fn bySession(
    arena: std.mem.Allocator,
    io: std.Io,
    requests: std.json.Array,
    root: []const u8,
) !std.json.Value {
    var groups: std.StringArrayHashMapUnmanaged(std.json.Array) = .empty;
    for (requests.items) |request| {
        const body = request.object.get("body").?.object;
        const session = try sessionOf(arena, body);
        const gop = try groups.getOrPut(arena, session);
        if (!gop.found_existing) gop.value_ptr.* = .init(arena);
        try gop.value_ptr.append(request);
    }
    // A codex agent's requests name its random session id throughout.
    for (groups.keys(), groups.values()) |session, *group| {
        if (!isHexId(session) or group.items[0].object.get(
            "body",
        ).?.object.get("prompt_cache_key") == null) continue;
        const text = try replace(arena, try compact(arena, .{ .array = group.* }), session, "<hex>");
        group.* = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).array;
    }
    const Group = struct { value: std.json.Value, text: []const u8 };
    var sorted: std.ArrayList(Group) = .empty;
    for (groups.values()) |group| {
        const value = try normalize(arena, io, .{ .array = group }, root);
        try sorted.append(arena, .{ .value = value, .text = try compact(arena, value) });
    }
    std.mem.sort(Group, sorted.items, {}, struct {
        fn less(_: void, a: Group, b: Group) bool {
            return std.mem.lessThan(u8, a.text, b.text);
        }
    }.less);
    var out: std.json.Array = .init(arena);
    for (sorted.items) |group| try out.append(group.value);
    return .{ .array = out };
}

/// A `wait` step's outcome, with the TypeScript package's names, copied out of the session.
/// The session a scenario's steps drive, and what they record.
const Run = struct {
    /// The runner's own I/O, which `Network` does not refuse.
    io: std.Io,
    arena: std.mem.Allocator,
    client: *zeptos.Client,
    options: zeptos.Session.Options,
    session: *zeptos.Session,
    open: bool = true,
    results: *std.json.Array,
    seen: *std.StringHashMapUnmanaged(u32),
    /// The sweep's probe and the mock it restarts, or null outside a sweep.
    probe: ?*sweep.Probe,
    /// The store under the one that fails, where a dead holder's row lands without a count.
    memory: zeptos.store.Store,
    mock_url: []const u8,
    /// The `send` steps so far, which a client sends again after a restart.
    sent: std.ArrayList(Step) = .empty,

    /// Runs a step. In a sweep it goes on in a new session when the process died in it.
    fn stepAcross(self: *Run, s: Step) !void {
        const probe = self.probe orelse return self.step(s);
        if (s.send != null) try self.sent.append(self.arena, s);
        const before = self.results.items.len;
        const first = self.step(s);
        if (!probe.dead) {
            // The session refused the request, and a client does not send that again.
            if (s.send != null) _ = first catch self.sent.pop();
            return first;
        }
        try self.revive();
        // A step that ended before the process died has its result.
        if (first) |_| return else |err| if (err != error.Closed) return err;
        if (s.send != null or s.reopen != null) return;
        self.results.shrinkRetainingCapacity(before);
        self.step(s) catch |err| switch (err) {
            // The request ended, or the event came, before the process died.
            error.RequestNotFound, error.UntilNeverHappened, error.NoRun => if (s.wait != null)
                return err,
            else => return err,
        };
    }

    /// Opens the session again after the process died, and sends its requests again.
    fn revive(self: *Run) !void {
        const probe = self.probe.?;
        std.debug.assert(probe.dead);
        if (self.open) self.session.deinit();
        self.open = false;
        try restartMock(self.io, self.client.gpa, self.mock_url);
        probe.dead = false;
        self.session = for (0..400) |_| {
            break self.client.session(self.options) catch |err| {
                // The dead process holds the inbox until its lease runs out.
                if (err != error.LeaseHeld) return err;
                try self.client.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            };
        } else return error.LeaseHeld;
        self.open = true;
        for (self.sent.items) |s| try self.submit(s.send.?);
    }

    /// Runs what is left, then opens the session once more, which must have nothing to do.
    fn settle(self: *Run) !void {
        const probe = self.probe.?;
        for (0..2) |_| {
            if (self.open and self.session.status != .closed) while (true) {
                const event = self.session.next() catch |err| {
                    if (err != error.Closed or !probe.dead) return err;
                    break;
                };
                if (event == null) break;
            };
            if (!probe.dead) break;
            try self.revive();
        }
        if (self.open) self.session.deinit();
        self.open = false;
        self.session = try self.client.session(self.options);
        self.open = true;
        while (try self.session.next()) |event| if (event.payload == .run_started)
            return error.EndedRequestRanAgain;
    }

    fn submit(self: *Run, send: @typeInfo(@FieldType(Step, "send")).optional.child) !void {
        const files = try self.arena.alloc(zeptos.Session.Attachment, send.attachments.len);
        for (files, send.attachments) |*file, a|
            file.* = .{ .media_type = a.mediaType, .data = a.data, .name = a.name };
        _ = try self.session.send(.{
            .prompt = send.prompt,
            .request_id = send.requestId,
            .steer = send.steer,
            .hand = send.hand,
            .attachments = files,
            .meta = send.meta,
        });
    }

    /// Runs an `inbox` step's sender beside the owner, as another process would, until it has its
    /// answer. In a sweep the sender outlives an owner that dies, and the next owner answers it.
    fn deliver(self: *Run, sent: *Sent) !void {
        sent.done.store(false, .release);
        var sender = try self.client.io.concurrent(Sent.run, .{sent});
        defer sender.cancel(self.client.io);
        while (!sent.done.load(.acquire)) {
            if (self.probe) |p| if (p.dead) try self.revive();
            const owner = self.session;
            const event = if (owner.status == .closed) null else owner.next() catch |err| {
                const died = if (self.probe) |p| p.dead else false;
                if (err == error.Closed and died) continue;
                return err;
            };
            if (event == null) try self.client.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    fn step(self: *Run, s: Step) !void {
        const session = self.session;
        if (s.send) |send| {
            try self.submit(send);
        } else if (s.wait) |id| {
            try self.results.append(try outcome(self.arena, try session.wait(id)));
        } else if (s.child) |c| {
            const node = try session.child().create(self.arena, .{
                .completion = if (c.private) .host else null,
                .model = c.model,
                .parent_id = c.parentId,
                .prompt = c.prompt,
                .provider = c.provider,
                .request_id = c.requestId,
            });
            var o: std.json.ObjectMap = .empty;
            try o.put(self.arena, "harness", .{ .string = @tagName(node.harness) });
            try o.put(self.arena, "id", .{ .integer = node.id });
            // The session may free its own copies before the transcript is written.
            try o.put(self.arena, "model", .{ .string = try self.arena.dupe(u8, node.model) });
            try o.put(self.arena, "provider", .{ .string = try self.arena.dupe(u8, node.provider) });
            var result: std.json.ObjectMap = .empty;
            try result.put(self.arena, "child", .{ .object = o });
            try self.results.append(.{ .object = result });
        } else if (s.childSend) |c| {
            _ = try session.child().send(
                .{ .id = c.id, .prompt = c.prompt, .request_id = c.requestId },
            );
        } else if (s.childWait) |c| {
            // The first turn has a request once it starts.
            while (try session.next()) |_| {}
            const request = try session.child().wait(.{ .id = c.id, .request_id = c.requestId });
            try self.results.append(try outcome(self.arena, request));
        } else if (s.steer) |id| {
            _ = try session.steer(id);
        } else if (s.cancel) |c| {
            _ = try session.cancel(.{ .note = c.note, .request_id = c.requestId });
        } else if (s.compact != null) {
            _ = try session.compact();
        } else if (s.settings) |settings| {
            try session.settings(.{ .model = settings.model });
            // Only a session with a lease keeps its model, so without one the next session names it.
            if (self.probe != null and self.options.inbox == false)
                self.options.model = settings.model;
        } else if (s.until) |u| {
            while ((self.seen.get(u.event) orelse 0) < u.count) {
                _ = try session.next() orelse return error.UntilNeverHappened;
                // The wire type of the event `next` returned, as TypeScript listeners see it.
                const head = try std.json.parseFromSliceLeaky(
                    struct { type: []const u8 },
                    self.arena,
                    session.current.?,
                    .{ .ignore_unknown_fields = true },
                );
                const gop = try self.seen.getOrPut(self.arena, try self.arena.dupe(u8, head.type));
                gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
            }
        } else if (s.inbox) |m| {
            const files = try self.arena.alloc(zeptos.Session.Attachment, m.attachments.len);
            for (files, m.attachments) |*file, a|
                file.* = .{ .media_type = a.mediaType, .data = a.data, .name = a.name };
            var sent: Sent = .{
                .client = self.client,
                .options = .{
                    .session_id = self.options.id.?,
                    .prompt = m.prompt,
                    .request_id = m.requestId,
                    .steer = m.steer,
                    .agent = m.agent,
                    .attachments = files,
                    .meta = m.meta,
                },
            };
            const crashed = if (self.probe) |p| p.crashed else false;
            try self.deliver(&sent);
            // The owner died before it answered, and a client then sends the message again.
            const died = if (self.probe) |p| p.crashed and !crashed else false;
            if (died) switch (try sent.answer) {
                .unowned, .withdrawn, .lost => try self.deliver(&sent),
                else => {},
            };
            var word: [32]u8 = undefined;
            var o: std.json.ObjectMap = .empty;
            try o.put(
                self.arena,
                "inbox",
                .{ .string = try self.arena.dupe(u8, (try sent.answer).text(&word)) },
            );
            try self.results.append(.{ .object = o });
        } else if (s.yield != null) {
            try session.yield();
        } else if (s.reopen != null) {
            session.deinit();
            self.open = false;
            // The planted failure ended the process before it read its reply, as a crash does.
            if (self.probe) |p| if (p.refused != null)
                try restartMock(self.io, self.client.gpa, self.mock_url);
            if (s.crashes) |n| try self.leaveCrashed(n);
            if (s.model) |model| self.options.model = model;
            if (s.provider) |provider| self.options.provider = provider;
            self.session = try self.client.session(self.options);
            self.open = true;
        } else return error.EmptyStep;
    }

    /// Appends the lease row that a holder leaves when its process dies.
    fn leaveCrashed(self: *Run, crashes: u32) !void {
        const store = self.memory;
        const scope = try self.arena.print("inbox/{s}", .{self.options.id.?});
        const rows = try store.read(store.ctx, scope, 0, 1000, self.arena);
        const row = try self.arena.print(
            "{{\"lease\":\"gone\",\"until\":1,\"crashes\":{d},\"open\":[]}}",
            .{crashes},
        );
        try store.append(store.ctx, scope, @intCast(rows.len), &.{row});
    }
};

/// What marks a step of `run_on_hand`'s script among a hand's commands.
const offload_steps = "step=$1 root=$2 key=$3";

/// Says to the mock that its client died (`exchange.Script.restart`).
fn restartMock(io: std.Io, gpa: std.mem.Allocator, url: []const u8) !void {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var buffer: [128]u8 = undefined;
    const answer = try client.fetch(.{
        .location = .{ .url = try std.fmt.bufPrint(&buffer, "{s}/zeptos-mock/restart", .{url}) },
        .method = .POST,
        .payload = "",
    });
    if (answer.status != .no_content) return error.MockDidNotRestart;
}

/// A `client.inbox().send` on its own task, and its answer.
const Sent = struct {
    client: *const zeptos.Client,
    options: zeptos.inbox.SendOptions,
    answer: zeptos.inbox.Error!zeptos.inbox.Answer = error.Canceled,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Sent) void {
        self.answer = self.client.inbox().send(self.options);
        self.done.store(true, .release);
    }
};

/// Starts `zeptos hand --listen` on a free loopback port and returns its URL from the line the hand
/// prints first, `hand: h1 listening on 127.0.0.1:PORT for DIR`.
fn listen(
    io: std.Io,
    arena: std.mem.Allocator,
    zeptos_bin: []const u8,
    root: []const u8,
    child: *?std.process.Child,
) ![]const u8 {
    child.* = try std.process.spawn(
        io,
        .{
            .argv = &.{
                zeptos_bin,
                "hand",
                "--listen",
                "127.0.0.1:0",
                "--name",
                "h1",
                "--token",
                "t",
                "-C",
                root,
            },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        },
    );
    var buffer: [512]u8 = undefined;
    var reader = child.*.?.stderr.?.reader(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const at = std.mem.indexOf(u8, line, "listening on ") orelse return error.HandDidNotListen;
    const address = line[at + "listening on ".len ..];
    return arena.print(
        "ws://{s}",
        .{address[0..(std.mem.indexOfScalar(u8, address, ' ') orelse address.len)]},
    );
}

/// A store over `inner` that refuses `times` appends to scopes under `prefix` after `after` of
/// them succeeded, or with `rows` after they wrote `after` rows, as the store in
/// `bindings/ts/test/Scenario.ts` does. Rows count the same in both bindings where their appends
/// batch rows differently, as the TypeScript event log does.
const Failing = struct {
    inner: zeptos.store.Store,
    prefix: []const u8,
    after: u32,
    times: u32,
    rows: bool,
    /// The append that passes `after` rows keeps the rows up to `after`, then fails.
    torn: bool,
    appended: u32 = 0,
    refused: u32 = 0,
    io: std.Io,
    /// An `inbox` step's sender shares the store from another task, as processes share a
    /// database.
    mutex: std.Io.Mutex = .init,

    fn store(self: *Failing) zeptos.store.Store {
        return .{ .ctx = self, .append = append, .read = read };
    }

    fn append(
        ctx: ?*anyopaque,
        scope: []const u8,
        expected: u32,
        rows: []const []const u8,
    ) zeptos.store.Store.Error!void {
        const self: *Failing = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (std.mem.startsWith(u8, scope, self.prefix)) {
            if (self.appended >= self.after and self.refused < self.times) {
                self.refused += 1;
                return error.Unavailable;
            }
            if (self.torn and self.refused < self.times and rows.len > self.after - self.appended) {
                const room = self.after - self.appended;
                self.appended = self.after;
                self.refused += 1;
                try self.inner.append(self.inner.ctx, scope, expected, rows[0..room]);
                return error.Unavailable;
            }
            self.appended += if (self.rows) @as(u32, @intCast(rows.len)) else 1;
        }
        return self.inner.append(self.inner.ctx, scope, expected, rows);
    }

    fn read(
        ctx: ?*anyopaque,
        scope: []const u8,
        from: u32,
        limit: u32,
        arena: std.mem.Allocator,
    ) zeptos.store.Store.Error![]const []const u8 {
        const self: *Failing = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rows = try self.inner.read(self.inner.ctx, scope, from, limit, arena);
        // The rows stay the memory store's, so they are copied before the lock goes.
        const copies = try arena.alloc([]const u8, rows.len);
        for (rows, copies) |row, *copy| copy.* = try arena.dupe(u8, row);
        return copies;
    }
};

fn outcome(arena: std.mem.Allocator, request: zeptos.Session.Request) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "requestId", .{ .string = try arena.dupe(u8, request.id) });
    try o.put(arena, "status", .{ .string = @tagName(request.status) });
    if (request.result) |result| switch (result) {
        .ok => |ok| {
            try o.put(arena, "message", .{ .string = try arena.dupe(u8, ok.message) });
            try o.put(arena, "model", .{ .string = try arena.dupe(u8, ok.model) });
            try o.put(arena, "inputTokens", .{ .integer = @intCast(ok.usage.input_tokens) });
            try o.put(arena, "outputTokens", .{ .integer = @intCast(ok.usage.output_tokens) });
            if (ok.usage.cost_usd) |cost| try o.put(arena, "costUsd", .{ .float = cost });
            if (ok.output) |output| try o.put(
                arena,
                "output",
                try std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}),
            );
        },
        .err => |e| try o.put(arena, "error", .{ .string = try arena.dupe(u8, e) }),
    };
    if (request.steered) try o.put(arena, "steered", .{ .bool = true });
    return .{ .object = o };
}

/// A log row without `at`, once that is a time of the last ten minutes.
fn eventRow(arena: std.mem.Allocator, io: std.Io, row: []const u8) !std.json.Value {
    var event = try std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{});
    const at = event.object.get("at") orelse return error.EventWithoutTime;
    const age = std.Io.Clock.real.now(io).toMilliseconds() - at.integer;
    if (age < 0 or age > 600_000) return error.EventTimeOff;
    _ = event.object.orderedRemove("at");
    return event;
}

/// A journal row, base64 of a 16-byte record and its payload (`encodeRecord` in
/// `src/engine`), as the transcript holds it: the record after its input digest in hex, and
/// the payload's text fields. The digest hashes the step's input, which holds the date and the
/// root, so it is left out. A text field is a little-endian u32 length and that many bytes of
/// UTF-8 with no zero byte, as `reply.Reader.field` reads one. The payload is read from its start,
/// a field
/// where one fits and a byte at a time elsewhere, so lengths and integers drop out and a
/// normalized string reads the same at any length.
fn journalRow(arena: std.mem.Allocator, row: []const u8) !std.json.Value {
    const decoder = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(row));
    try decoder.decode(bytes, row);
    if (bytes.len < 16) return error.ShortJournalRow;
    const record = try arena.alloc(u8, 16);
    _ = std.fmt.bufPrint(record, "{x}", .{bytes[8..16]}) catch unreachable;
    var fields: std.json.Array = .init(arena);
    const payload = bytes[16..];
    var i: usize = 0;
    while (i + 4 <= payload.len) {
        const len = std.mem.readInt(u32, payload[i..][0..4], .little);
        const end = i + 4 + len;
        if (len > 0 and end <= payload.len and std.mem.indexOfScalar(
            u8,
            payload[i + 4 .. end],
            0,
        ) == null and std.unicode.utf8ValidateSlice(payload[i + 4 .. end])) {
            const text = try untagged(arena, payload[i + 4 .. end]);
            for (text) |*c| if (c.* < 0x20) {
                c.* = ' ';
            };
            try fields.append(.{ .string = if (isSnapshot(text)) "<snapshot>" else text });
            i = end;
        } else i += 1;
    }
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "record", .{ .string = record });
    try o.put(arena, "fields", .{ .array = fields });
    return .{ .object = o };
}

/// `field` with each writer's tag as `<tag>`: the 16 hex digits after `only_begin`, byte 3
/// (`src/core/protocol`). They hash the provider's base URL, which holds the
/// mock's port.
fn untagged(arena: std.mem.Allocator, field: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = field;
    while (std.mem.indexOfScalar(u8, rest, 3)) |at| {
        if (rest.len - at <= 16) break;
        try out.appendSlice(arena, rest[0 .. at + 1]);
        try out.appendSlice(arena, "<tag>");
        rest = rest[at + 17 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// Whether a journal field is a cell's snapshot: base64 of at least 256 bytes, which no other
/// field is. Native and wasm cells write different snapshots, so it reads `<snapshot>`.
fn isSnapshot(text: []const u8) bool {
    if (text.len < 256) return false;
    const body = std.mem.trimEnd(u8, text, "=");
    for (body) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '/') return false;
    return true;
}

/// Text that names a time or a random id: after each marker, a run of digits, lowercase letters,
/// `.`, and `-` reads `<n>`. Command times (`Wall time`, `duration_ms`), output chunk ids, and
/// background task ids differ between any two runs, as does a random UUID, which reads `<uuid>`.
/// A journaled cell's seed, start time, answer clocks, and clock readings (`seed`, `started_at`,
/// `now`, `clock`) come from the host's entropy and wall clock, and its journaled answers hold
/// command results with their chunk ids and times (`chunk_id`, `wall_time_seconds`). After
/// `clock`, the run also takes `[`, `]`, and `,`, since its readings are an array of pairs.
const markers = [_][]const u8{
    "Chunk ID: ",
    "Wall time: ",
    "Wall time ",
    "running for ",
    "duration_ms\":",
    "duration_ms\\\":",
    "wall_us\":",
    "wall_us\\\":",
    "(ID: ",
    "/tasks/",
    "<task-id>",
    "/tmp/zeptos-",
    "\"seed\":",
    "\"started_at\":",
    "\"now\":",
    "\"clock\":",
    "\"chunk_id\":\"",
    "\"wall_time_seconds\":",
    // A file time in nanoseconds, which a delegated command's landing sets. An older one is 0.
    "time\\\":1",
    // A reply holds its request id, a random number of 15 or 16 digits.
    "remote frame of ",
};

/// Text that names a fact of the machine the bindings run on: after each, the run up to a line
/// break, a backslash, `<`, or a quote reads `<fact>`. The kernel version, the platform, and the
/// zone a host reads differ between this orb and the Linux and macOS CI runners.
const facts = [_][]const u8{
    "OS Version: ",
    "operating_system: ",
    "Platform: ",
    "Time zone: ",
    "<timezone>",
};

/// `value` with the machine facts replaced in every string: `root` by `<root>`, the date by
/// `<date>` (`midnight.undated`), each run after a marker by `<n>`, and each UUID by `<uuid>`.
fn normalize(
    arena: std.mem.Allocator,
    io: std.Io,
    value: std.json.Value,
    root: []const u8,
) !std.json.Value {
    return switch (value) {
        .string => |s| .{
            .string = try times(
                arena,
                try midnight.undated(arena, io, try replace(arena, s, root, "<root>")),
            ),
        },
        .array => |a| array: {
            var out: std.json.Array = .init(arena);
            for (a.items) |item| try out.append(try normalize(arena, io, item, root));
            break :array .{ .array = out };
        },
        .object => |o| object: {
            var out: std.json.ObjectMap = .empty;
            for (o.keys(), o.values()) |k, v| {
                const child = (std.mem.eql(u8, k, "session") and
                    (o.contains("node") or o.contains("harness"))) or
                    (std.mem.eql(u8, k, "session_id") and (o.contains("kind") or
                        (o.contains("agent_id") and o.contains("mode"))));
                if (child and v == .string and isHexId(v.string)) {
                    try out.put(arena, k, .{ .string = "<hex>" });
                } else try out.put(arena, k, try normalize(arena, io, v, root));
            }
            break :object .{ .object = out };
        },
        else => value,
    };
}

fn replace(
    arena: std.mem.Allocator,
    s: []const u8,
    needle: []const u8,
    with: []const u8,
) ![]const u8 {
    if (std.mem.indexOf(u8, s, needle) == null) return s;
    return std.mem.replaceOwned(u8, arena, s, needle, with);
}

fn times(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const metadata = "{\"device_id\":\"\",\"account_uuid\":\"\",\"session_id\":\"";
    if (std.mem.cutPrefix(u8, s, metadata)) |tail| {
        if (std.mem.cutSuffix(u8, tail, "\"}")) |id| {
            if (isHexId(id)) return metadata ++ "<hex>\"}";
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < s.len) {
        if (isUuid(s[i..])) {
            try out.appendSlice(arena, "<uuid>");
            i += 36;
            continue;
        }
        if (s[i] == '{') if (spawnSession(s[i..])) |offset| {
            try out.appendSlice(arena, s[i..][0..offset]);
            try out.appendSlice(arena, "<hex>");
            i += offset + 32;
            continue;
        };
        for (facts) |fact| if (std.mem.startsWith(u8, s[i..], fact)) {
            try out.appendSlice(arena, fact);
            i += fact.len;
            const start = i;
            while (i < s.len and std.mem.indexOfScalar(u8, "\n\\<\"", s[i]) == null) i += 1;
            if (i > start) try out.appendSlice(arena, "<fact>");
            continue :outer;
        };
        for (markers) |marker| if (std.mem.startsWith(u8, s[i..], marker)) {
            try out.appendSlice(arena, marker);
            i += marker.len;
            const start = i;
            const pairs = std.mem.eql(u8, marker, "\"clock\":");
            while (i < s.len and (std.ascii.isDigit(s[i]) or std.ascii.isLower(s[i]) or
                s[i] == '.' or s[i] == '-' or
                (pairs and std.mem.indexOfScalar(u8, "[],", s[i]) != null))) i += 1;
            if (i > start) try out.appendSlice(arena, "<n>");
            continue :outer;
        };
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// The offset of a child session in a spawn result, raw or nested in a cell or journal field.
fn spawnSession(s: []const u8) ?u32 {
    const escaped = "\\\"";
    const nested = "\\\\" ++ escaped;
    inline for (.{ "\"", escaped, nested, "\\\\\\\\" ++ nested }) |q| {
        if (std.mem.cutPrefix(u8, s, "{" ++ q ++ "agent_id" ++ q ++ ":")) |tail| {
            const rest = std.mem.trimStart(u8, tail, "0123456789");
            if (rest.len == tail.len) return null;
            const key = "," ++ q ++ "session_id" ++ q ++ ":" ++ q;
            const id = std.mem.cutPrefix(u8, rest, key) orelse return null;
            if (id.len < 32 or !isHexId(id[0..32])) return null;
            if (!std.mem.startsWith(u8, id[32..], q ++ "," ++ q ++ "mode" ++ q ++ ":")) return null;
            return @intCast(s.len - id.len);
        }
    }
    return null;
}

fn isHexId(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Whether `s` starts with a UUID in lowercase hex, 8-4-4-4-12.
fn isUuid(s: []const u8) bool {
    if (s.len < 36) return false;
    for (s[0..36], 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false,
    };
    return true;
}
