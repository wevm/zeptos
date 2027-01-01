//! zeptos build. `zig build verify` compiles everything and runs the integration checks beside
//! each other in under 5 minutes on 4 cores. `zig build spec lab mutate` model-checks the packets
//! and plants the recorded bugs those checks must catch, which CI splits with `-Dpackets=`.
//!
//! Steps: `check` (compile only), `test` (unit tests), `tidy` (layering and style rules), `spec`
//! (TLC verdict tables), `lab` (conformance walks), `mutate` (planted bugs), `trace` (law
//! traceability), `sim` (deterministic simulations), `wasm` (the engine for JavaScript hosts),
//! `workspace-wasm` (the tool semantics for JavaScript hosts), `verify` (all of these except
//! `spec`, `lab`, and `mutate`). `-Dfull` runs each simulation over its full seeds, ReleaseSafe,
//! and adds the model checks and lab walks at large bounds, as main runs do.
//!
//! The spec steps need Java and tla2tools.jar: `-Djava=` and `-Dtla2tools=`, or the `JAVA` and
//! `TLA2TOOLS_JAR` environment variables. They fail when missing, so `verify` never passes by
//! skipping a check. The wasm steps need Binaryen's `wasm-opt`: `-Dwasm-opt=`, the `WASM_OPT`
//! environment variable, or `wasm-opt` on `PATH`. They fail without it.
//!
//! `-Dfamilies=` with `anthropic`, `openai`, `chat`, or `gemini` builds the engine, `zeptos`,
//! and the wasm module with one protocol family and its harnesses. The default links all four,
//! and `bench` measures each alone.
const std = @import("std");

const zig_version: std.SemanticVersion = .{ .major = 0, .minor = 17, .patch = 1 };

comptime {
    // Fail early and plainly on any other compiler (AGENTS.md, Zig rules, Version).
    const builtin = @import("builtin");
    if (builtin.zig_version.order(zig_version) != .eq)
        @compileError(std.fmt.comptimePrint("zeptos needs Zig {f}, found {f}", .{ zig_version, builtin.zig_version }));
}

/// A packet: a pure core with a TLA+ model, a lab, and planted bugs. Without `labs` its laws span
/// more than one core, so it has no lab, and `mutants` alone plants its bugs.
const Packet = struct {
    name: []const u8,
    /// Its chapter, `specs/<number>-<name>`, which holds the laws in `README.md` and the model in
    /// `tla`, from the repository root.
    dir: []const u8,
    /// The configs whose state graphs the lab walks.
    labs: []const Lab,
    /// Its planted bugs also name the integration checks that catch them (`tools/mutate.zig --tree`).
    integration: bool = false,
    /// The engine traces its core, and `tla` holds `Trace<Packet>.tla` and `trace.cfg`.
    traced: bool = false,
    /// No core owns the chapter, so its lab imports the whole engine and drives it as a host does.
    engine: bool = false,
};

/// One lab run: a config, and the lab's arguments after the graph.
const Lab = struct {
    config: []const u8,
    args: []const []const u8,
    /// A walk at large bounds, which `lab` runs only with `-Dfull`. `mutate` walks it always.
    deep: bool = false,
    /// The walk's peak RSS where it exceeds a few hundred MB, which the build runner reserves
    /// for each process that walks it, so parallel walks fit in memory.
    rss: u64 = 0,
};

const packets = [_]Packet{
    .{ .name = "turn", .dir = "specs/001-turn", .labs = &.{.{ .config = "turn", .args = &.{} }}, .integration = true, .traced = true },
    .{ .name = "tools", .dir = "specs/002-tools", .labs = &.{.{ .config = "tools", .args = &.{} }}, .integration = true },
    // The arguments are each config's `ToolsOff`, `Index`, and `Seed`.
    .{ .name = "retry", .dir = "specs/003-retry", .labs = &.{
        .{ .config = "retry-lab", .args = &.{ "0", "0", "0" } },
        .{ .config = "retry-hint", .args = &.{ "0", "1", "13" }, .rss = 5 << 29 },
        .{ .config = "retry-tools-off", .args = &.{ "1", "0", "0" } },
        .{ .config = "retry-throttled-lab", .args = &.{ "0", "2", "0" } },
        .{ .config = "retry-offline", .args = &.{ "0", "0", "0" } },
    }, .integration = true },
    // The arguments are each config's `Cap` and `MaxSteps`.
    .{ .name = "queue", .dir = "specs/004-queue", .labs = &.{
        .{ .config = "queue", .args = &.{ "2", "2", "1" } },
        .{ .config = "queue-tight", .args = &.{ "1", "1", "1" } },
        .{ .config = "queue-wide", .args = &.{ "3", "3", "2" }, .deep = true },
    }, .integration = true },
    .{
        .name = "journal",
        .dir = "specs/006-journal",
        .labs = &.{
            .{ .config = "journal", .args = &.{} },
            .{ .config = "journal-drift", .args = &.{} },
            .{ .config = "journal-wide", .args = &.{}, .deep = true },
            // The walk reads a 1.23 GB graph and peaks at 2.5 GB.
            .{ .config = "journal-cells-lab", .args = &.{}, .deep = true, .rss = 3 << 30 },
            .{ .config = "journal-cells-late", .args = &.{} },
            .{ .config = "journal-cancel", .args = &.{} },
            .{ .config = "journal-fail", .args = &.{} },
            .{ .config = "journal-yield", .args = &.{} },
            .{ .config = "journal-cancel-cells", .args = &.{} },
            .{ .config = "journal-eager", .args = &.{} },
        },
        .integration = true,
    },
    // The argument is each config's `Cap`.
    .{ .name = "cells", .dir = "specs/007-cells", .labs = &.{
        .{ .config = "cells", .args = &.{"1"} },
        .{ .config = "cells-wide", .args = &.{"2"}, .deep = true },
    }, .integration = true },
    // The argument is each config's `Cap`.
    .{ .name = "inbox", .dir = "specs/008-inbox", .labs = &.{
        .{ .config = "inbox-tight", .args = &.{"1"} },
        .{ .config = "inbox-crashy", .args = &.{"2"} },
    }, .integration = true },
    // The arguments are each config's `Cap` and `PendCap`.
    .{ .name = "follow", .dir = "specs/009-follow", .labs = &.{
        .{ .config = "follow-lab", .args = &.{ "1", "2" } },
        .{ .config = "follow-tight", .args = &.{ "1", "1" } },
        .{ .config = "follow-pair", .args = &.{ "1", "2" } },
    }, .integration = true },
    // The arguments are each config's `MaxDepth`, `Cap`, `Budget`, and `Kin`.
    .{ .name = "tree", .dir = "specs/010-tree", .labs = &.{
        .{ .config = "tree", .args = &.{ "2", "1", "3", "0" } },
        .{ .config = "tree-crashy", .args = &.{ "2", "1", "2", "0" } },
        .{ .config = "tree-messages", .args = &.{ "2", "2", "2", "0" } },
        .{ .config = "tree-budget", .args = &.{ "2", "1", "3", "0" } },
        .{ .config = "tree-again", .args = &.{ "2", "1", "2", "0" } },
        .{ .config = "tree-kin", .args = &.{ "2", "1", "3", "2" }, .deep = true },
    }, .integration = true },
    // The argument is each config's `Limit`.
    .{ .name = "compaction", .dir = "specs/005-compaction", .labs = &.{
        .{ .config = "compaction", .args = &.{ "3", "1" } },
        .{ .config = "compaction-tight", .args = &.{ "3", "0" } },
        .{ .config = "compaction-wide", .args = &.{ "3", "1" } },
    }, .integration = true, .traced = true },
    .{
        .name = "login",
        .dir = "specs/013-login",
        .labs = &.{
            .{ .config = "login", .args = &.{} },
            // The walk reads a 925 MB graph and peaks at 1.9 GB.
            .{ .config = "login-wide", .args = &.{}, .deep = true, .rss = 5 << 29 },
        },
        .integration = true,
    },
    .{ .name = "hands", .dir = "specs/011-hands", .labs = &.{
        .{ .config = "hands", .args = &.{} },
        .{ .config = "hands-routed", .args = &.{} },
    }, .integration = true },
    .{ .name = "delegate", .dir = "specs/012-delegate", .labs = &.{
        .{ .config = "delegate", .args = &.{} },
        .{ .config = "delegate-touch", .args = &.{} },
    }, .integration = true },
    // Its laws span the Chat Completions reducer, the engine, and the host.
    .{ .name = "providers", .dir = "specs/014-providers", .labs = &.{}, .integration = true },
    .{ .name = "hooks", .dir = "specs/015-hooks", .labs = &.{
        .{ .config = "hooks-stop", .args = &.{} },
        .{ .config = "hooks-steer", .args = &.{} },
        .{ .config = "hooks", .args = &.{} },
        .{ .config = "hooks-calls", .args = &.{} },
    }, .integration = true, .engine = true },
};

/// A Lean proof of what TLC checks only within bounds. `<dir>/lean/<Name>.lean` holds the proof and
/// an executable model, and `tests/labs/<name>_model_lab.zig` compares the model with `core`.
/// `bugs` are planted in the model, and `core_bugs` in the core.
const Proof = struct {
    name: []const u8,
    /// The name that `-Dpackets=` selects.
    packet: []const u8,
    dir: []const u8,
    core: []const u8,
    bugs: []const u8 = "lean/mutations.json",
    core_bugs: []const u8 = "tla/mutations.json",
};

const lean_proofs = [_]Proof{
    .{ .name = "turn", .packet = "turn", .dir = "specs/001-turn", .core = "src/core/turn.zig" },
    .{ .name = "tools", .packet = "tools", .dir = "specs/002-tools", .core = "src/core/tools.zig" },
    .{ .name = "retry", .packet = "retry", .dir = "specs/003-retry", .core = "src/core/retry.zig" },
    .{ .name = "queue", .packet = "queue", .dir = "specs/004-queue", .core = "src/core/queue.zig" },
    .{ .name = "compaction", .packet = "compaction", .dir = "specs/005-compaction", .core = "src/core/compaction.zig" },
    .{ .name = "journal", .packet = "journal", .dir = "specs/006-journal", .core = "src/core/journal.zig" },
    .{ .name = "cells", .packet = "cells", .dir = "specs/007-cells", .core = "src/core/cells.zig" },
    .{ .name = "follow", .packet = "follow", .dir = "specs/009-follow", .core = "src/core/follow.zig" },
    .{ .name = "inbox", .packet = "inbox", .dir = "specs/008-inbox", .core = "src/core/inbox.zig" },
    .{
        .name = "inbox_log",
        .packet = "inbox",
        .dir = "specs/008-inbox",
        .core = "src/inbox/log.zig",
        .bugs = "lean/inbox_log.mutations.json",
        .core_bugs = "dst/inbox_log.mutations.json",
    },
    .{ .name = "tree", .packet = "tree", .dir = "specs/010-tree", .core = "src/core/tree.zig" },
    .{
        .name = "hands",
        .packet = "hands",
        .dir = "specs/011-hands",
        .core = "src/core/hands.zig",
        // The table in `tla` also plants a bug in the frames, which the proof does not model.
        .core_bugs = "lean/hands.core.json",
    },
    .{
        .name = "memory",
        .packet = "hands",
        .dir = "specs/011-hands",
        .core = "src/hand/memory.zig",
        .bugs = "lean/memory.mutations.json",
        .core_bugs = "lean/memory.core.json",
    },
    .{
        .name = "delegate",
        .packet = "delegate",
        .dir = "specs/012-delegate",
        .core = "src/core/delegate.zig",
        // The table in `tla` also plants bugs in the engine and the sandbox.
        .core_bugs = "lean/delegate.core.json",
    },
    .{
        .name = "record",
        .packet = "delegate",
        .dir = "specs/012-delegate",
        .core = "src/workspace/record.zig",
        .bugs = "lean/record.mutations.json",
        .core_bugs = "lean/record.core.json",
    },
    .{
        .name = "hooks",
        .packet = "hooks",
        .dir = "specs/015-hooks",
        .core = "src/core/hooks.zig",
        // The table in `tla` plants bugs in the engine, which the proof of the merge cannot show.
        .core_bugs = "lean/core.mutations.json",
    },
    .{
        .name = "checkpoints",
        .packet = "checkpoints",
        .dir = "specs/016-checkpoints",
        .core = "src/host/journal.zig",
        .core_bugs = "dst/store.mutations.json",
    },
    .{
        .name = "sse",
        .packet = "streams",
        .dir = "specs/018-streams",
        .core = "src/core/sse.zig",
        .bugs = "lean/sse.mutations.json",
        .core_bugs = "dst/sse.mutations.json",
    },
    .{
        .name = "websocket",
        .packet = "streams",
        .dir = "specs/018-streams",
        .core = "src/core/websocket.zig",
        .bugs = "lean/websocket.mutations.json",
        .core_bugs = "dst/websocket.mutations.json",
    },
};

/// Chapters whose laws only Lean proves, with no TLA+ model. `trace` checks each law against its
/// theorem, the planted bugs of its proofs and cores, and its test.
const proved = [_]struct { name: []const u8, dir: []const u8, proofs: []const []const u8 }{
    .{ .name = "streams", .dir = "specs/018-streams", .proofs = &.{ "sse", "websocket" } },
};

/// Packets without a lab, since their model came before their core or a script carries it out. `spec`
/// runs their verdict tables and `trace` checks their laws against the model. A core that lands with
/// its lab, its code mutations and its tests moves the packet to `packets`.
/// `tables` holds the planted bugs of a host that follows the model, which its simulation catches.
const models = [_]struct { name: []const u8, dir: []const u8, tables: []const []const u8 = &.{} }{
    .{ .name = "checkpoints", .dir = "specs/016-checkpoints", .tables = &.{"specs/016-checkpoints/dst/store"} },
    // Its steps are a shell script that no lab can walk. The offload sim runs it.
    .{ .name = "offload", .dir = "specs/017-offload" },
    .{ .name = "server", .dir = "specs/020-server" },
    // The protocol of a host with no pure core. The mcp sim runs the host.
    .{ .name = "mcp", .dir = "specs/019-mcp", .tables = &mcp_tables },
};

/// The planted bugs of the MCP client, its host, and the HTTP connections under it.
const mcp_tables = [_][]const u8{ "specs/019-mcp/dst/mcp_client", "specs/019-mcp/dst/mcp_host", "specs/019-mcp/dst/mcp_dialer" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const java = b.option([]const u8, "java", "Java runtime for TLC") orelse b.graph.environ_map.get("JAVA") orelse "java";
    const tla2tools = b.option([]const u8, "tla2tools", "Path to tla2tools.jar") orelse b.graph.environ_map.get("TLA2TOOLS_JAR");
    // Main passes -Dfull: every simulation over its full seeds, and the model checks and lab walks
    // at large bounds (`deep` in `check.tsv` and `packets`).
    const full = b.option(bool, "full", "Run simulations over their full seeds and model-check deep bounds (default off)") orelse false;
    const wasm_opt = b.option([]const u8, "wasm-opt", "Binaryen wasm-opt for the wasm modules") orelse b.graph.environ_map.get("WASM_OPT") orelse "wasm-opt";

    // The pure cores, as one module that hosts and tools import.
    const core = b.addModule("zeptos-core", .{
        .root_source_file = b.path("src/core/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The protocol families the engine links, so an embedder pays for one protocol and its
    // harnesses.
    const families = parseFamilies(b, b.option([]const u8, "families", "Protocol families to link: anthropic, openai, chat, gemini, or several comma-separated (default all)") orelse "anthropic,openai,chat,gemini");

    // The Code Mode cell loop, which the engine and the hand run (src/cells).
    const cells = cellsModule(b, core, target, optimize);

    // The engine composes the cores behind the boundary. The C ABI wraps it.
    // Blood's C library (tools/library.sh) serves every module that bindings/zig has when `-Dlibrary`
    // names one.
    zembed_libraries = b.option(std.Build.LazyPath, "zembed-libraries", "Directory of Zembed's C libraries, in place of its release's");
    const library_path = b.option([]const u8, "library", "The absolute path of the C library that tools/library.sh built, which serves the modules of bindings/zig in place of src");
    const library: ?std.Build.LazyPath = if (library_path) |path| .{ .cwd_relative = path } else null;
    const engine = b.addModule("zeptos-engine", .{
        .root_source_file = b.path(if (library == null) "src/engine.zig" else "bindings/zig/engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "families", .module = familiesModule(b, families) }, .{ .name = "cells", .module = cells } },
    });

    _ = served(engine, library);

    // The tool semantics over a host filesystem interface, shared by the native and wasm hosts.
    const workspace = served(b.addModule("zeptos-workspace", .{
        .root_source_file = b.path(if (library == null) "src/workspace/workspace.zig" else "bindings/zig/workspace.zig"),
        .target = target,
        .optimize = optimize,
    }), library);

    // The agent tree's semantics over `core.tree`, shared by the native and wasm hosts.
    const tree = b.addModule("zeptos-tree", .{ .target = target, .optimize = optimize });
    serveTree(b, tree, core, library);

    // Both sides of the hands protocol, for `zeptos hand` and for a session that runs its tools on a hand.
    const hand = handModule(b, core, cells, target, optimize, library);

    // A session's inbox and lease as rows of one store log, shared by the Zig SDK and
    // zeptos-inbox.wasm (src/inbox/log.zig).
    const inbox = inboxModule(b, target, optimize, core, library);

    // A device's side of a session shared through a remote store, and the store server's rules,
    // shared by the Zig SDK and zeptos-remote.wasm (src/remote/remote.zig).
    const remote = remoteModule(b, target, optimize, core, inbox, library);

    // The client side of MCP, shared by the native host and zeptos-mcp.wasm
    // (src/mcp/client.zig).
    const mcp = b.createModule(.{
        .root_source_file = b.path("src/mcp/client.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    });

    // A GPT-Live voice in front of a session, shared by the Zig SDK and zeptos-voice.wasm
    // (src/voice/conversation.zig).
    const voice = voiceModule(b, target, optimize, library);
    // The Claude Code bridge, shared by the Zig SDK and zeptos-claude-code.wasm
    // (src/sdk/claude_code/bridge.zig).
    const claude_code = claudeCodeModule(b, target, optimize, library);

    // The native shell.
    const host = b.addModule("zeptos-host", .{
        .root_source_file = b.path("src/host/host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine }, .{ .name = "workspace", .module = workspace }, .{ .name = "tree", .module = tree }, .{ .name = "hand", .module = hand }, .{ .name = "mcp", .module = mcp } },
    });

    // Release builds ship without debug info, and `-Dstrip=false` keeps it for profiling.
    const strip = b.option(bool, "strip", "Strip debug info (default: on for release modes)") orelse (optimize != .debug);
    // Code Mode cells run in a Zembed sandbox in process (`src/sdk/sandbox.zig`), in `zeptos` and
    // the SDK alike. Its own module, since the hand-built simulation checks compile the host
    // without Zembed. `zeptos` takes no host's sandbox, so it links the default image (`zeptosSandbox`).
    const sandbox = b.createModule(.{ .root_source_file = b.path("src/sdk/sandbox.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "host", .module = host }, .{ .name = "zembed", .module = zembedSdk(b, target, optimize) } } });
    const zeptos_sandbox = zeptosSandbox(b, target, optimize, core, host);
    const zeptos = zeptosWith(b, "zeptos", target, optimize, strip, engine, host, zeptos_sandbox, false, library);
    b.installArtifact(zeptos);
    // A `zeptos` whose task ids are counted, for goldens and fixtures that name counted ids, and which
    // parks every idle agent: replay and the TypeScript workspace test run it, as they run
    // `zeptos-mock`. The shipped `zeptos` has no switch.
    const zeptos_counted = zeptosWith(b, "zeptos-counted", target, optimize, strip, engine, host, zeptos_sandbox, true, library);
    b.installArtifact(zeptos_counted);

    const check = b.step("check", "Compile everything without running it");
    check.dependOn(&zeptos.step);

    // The SDK: clients and sessions over the engine and the native host, as the TypeScript
    // package offers them.
    const sdk = b.addModule("zeptos", .{
        .root_source_file = b.path("src/sdk/zeptos.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine }, .{ .name = "host", .module = host }, .{ .name = "inbox", .module = inbox }, .{ .name = "remote", .module = remote }, .{ .name = "voice", .module = voice }, .{ .name = "claude_code", .module = claude_code }, .{ .name = "sandbox", .module = sandbox } },
    });

    // `zeptos.store.Sql` on the system's libsqlite3, for `store.Sqlite`. Only a program that
    // imports it links libsqlite3, as only a Node program that imports `node:sqlite` loads it.
    const sqlite3 = b.addModule("zeptos-sqlite3", .{
        .root_source_file = b.path("src/sdk/sqlite3.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zeptos", .module = sdk }},
    });
    sqlite3.linkSystemLibrary("sqlite3", .{});

    // A session on a SQLite file that a test kills and resumes, from either binding.
    const store_session = b.addExecutable(.{
        .name = "zeptos-store-session",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/store_session.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "zeptos", .module = sdk }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } },
        }),
    });
    b.installArtifact(store_session);
    check.dependOn(&store_session.step);

    // The SDK's API reference, generated by Zig's autodoc from the doc comments beside its types.
    const sdk_docs = b.addObject(.{ .name = "zeptos", .root_module = sdk });
    const docs_step = b.step("docs", "Generate the Zig SDK's API reference in zig-out/docs/zig");
    docs_step.dependOn(&b.addInstallDirectory(.{ .source_dir = sdk_docs.getEmittedDocs(), .install_dir = .prefix, .install_subdir = "docs/zig" }).step);

    // Examples import the SDK by the name a dependent package uses. `tools/examples.zig` runs
    // each against zeptos-mock, as `zig build examples` and `verify` do.
    const example_names = [_][]const u8{ "basic", "attachments", "providers", "vendors", "cost", "tools", "background", "rules", "parallel", "retries", "queue", "resume", "compact", "switch", "agents", "mixed_agents", "lead_providers", "labels", "relatives", "plan", "messages", "hand", "run_on_hand", "drives", "stream", "event_times", "local", "inbox", "shared", "shared_agents", "shared_files", "stop", "take_back", "mount", "server", "voice", "voice_gemini", "sqlite", "trajectory", "code_mode", "sandbox", "sandbox_files", "custom_agent", "music", "image", "ping", "effort", "structured_output", "mcp", "plugin", "hooks", "yield", "transport", "claude_code" };
    var example_exes: [example_names.len]*std.Build.Step.Compile = undefined;
    const examples = b.step("examples", "Build examples/ into zig-out/bin and run each against zeptos-mock");
    for (example_names, &example_exes) |name, *exe| {
        exe.* = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                // Only the SQLite example links libsqlite3.
                .imports = if (std.mem.eql(u8, name, "sqlite")) &.{ .{ .name = "zeptos", .module = sdk }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } } else &.{.{ .name = "zeptos", .module = sdk }},
            }),
        });
        check.dependOn(&exe.*.step);
        examples.dependOn(&b.addInstallArtifact(exe.*, .{}).step);
    }
    // `bindings/ts/src/Store.test.ts` runs this one on Postgres, which `zig build examples` lacks.
    for (example_names, example_exes) |name, exe|
        if (std.mem.eql(u8, name, "server")) b.installArtifact(exe);

    // zeptos-mock: the model provider stand-in that tests, replay, and bench run. zeptos-sim: the
    // same source with forward mode and the queue, a local model provider for free runs.
    const mock = mockFor(b, "zeptos-mock", target, optimize, strip);
    b.installArtifact(mock);
    check.dependOn(&mock.step);
    const zeptos_sim = mockFor(b, "zeptos-sim", target, optimize, strip);
    b.installArtifact(zeptos_sim);
    check.dependOn(&zeptos_sim.step);

    // Unit tests.
    const test_step = b.step("test", "Run unit tests");
    const unit_roots = [_][]const u8{ "src/core/core.zig", "tools/graph.zig", "tools/tlc.zig", "src/sim/io.zig", "src/wasm_heap.zig" };
    for (unit_roots) |root| {
        const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
        check.dependOn(&t.step);
    }
    // The mock's tests build it as zeptos-sim, which compiles every part zeptos-mock has and more.
    const mock_tests = b.addTest(.{ .root_module = zeptos_sim.root_module });
    test_step.dependOn(&b.addRunArtifact(mock_tests).step);
    check.dependOn(&mock_tests.step);
    // Modules with imports get their own test roots.
    const engine_tests = b.addTest(.{ .root_module = engine });
    const abi_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "engine", .module = engine }, .{ .name = "wasm_heap", .module = b.createModule(.{ .root_source_file = b.path("src/wasm_heap.zig"), .target = target, .optimize = optimize }) } },
    }) });
    const workspace_tests = b.addTest(.{ .root_module = workspace });
    const tree_tests = b.addTest(.{ .root_module = tree });
    const inbox_tests = b.addTest(.{ .root_module = inbox });
    const voice_tests = b.addTest(.{ .root_module = voice });
    const hand_tests = b.addTest(.{ .root_module = hand });
    // The host's tests run turns against zeptos-mock, so their module also has the mock's path.
    const host_options = b.addOptions();
    host_options.addOptionPath("zeptos_mock", mock.getEmittedBin());
    host_options.addOptionPathDirectory("fixtures", b.path("tests/fixtures"));
    const host_test_module = b.createModule(.{
        .root_source_file = b.path("src/host/host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine }, .{ .name = "workspace", .module = workspace }, .{ .name = "tree", .module = tree }, .{ .name = "hand", .module = hand }, .{ .name = "mcp", .module = mcp }, .{ .name = "options", .module = host_options.createModule() } },
    });
    // The hand server's tests run cells, so they reach the sandbox runtime over this host module.
    host_test_module.addImport("sandbox", b.createModule(.{ .root_source_file = b.path("src/sdk/sandbox.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "host", .module = host_test_module }, .{ .name = "zembed", .module = zembedSdk(b, target, optimize) } } }));
    const host_tests = b.addTest(.{ .root_module = host_test_module });
    const cli_tests = b.addTest(.{ .root_module = zeptos.root_module });
    // The Chat Completions reducer and writer against `tests/oracle/openai-chat`, over the shared
    // corpus.
    const chat_options = b.addOptions();
    chat_options.addOptionPathDirectory("corpus", b.path("tests/fixtures/openai-chat"));
    chat_options.addOptionPathDirectory("goldens", b.path("tests/oracle/openai-chat"));
    const chat_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/openai_chat.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "options", .module = chat_options.createModule() } },
    }) });
    for ([_]*std.Build.Step.Compile{ engine_tests, abi_tests, workspace_tests, tree_tests, hand_tests, inbox_tests, voice_tests, host_tests, cli_tests, chat_tests }) |t| {
        // The library defines the functions that src/abi.zig exports.
        if (library != null and t == abi_tests) continue;
        test_step.dependOn(&b.addRunArtifact(t).step);
        check.dependOn(&t.step);
    }

    // The engine's tests that left src/engine.zig, on the Zig engine, or on Blood's when `-Dlibrary` names a library of
    // tests/engine/library.sh. That one also serves the Chat Completions reducer.
    const moved_step = b.step("engine-tests", "Run the engine's tests from src/engine.zig on either engine");
    const moved_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/engine/engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine } },
    }) });
    for ([_][]const u8{ "anthropic_hello.sse", "claude_cell.json", "codex_cell.json", "codex_exec_echo.json", "codex_ping.json" }) |name| {
        const path = b.fmt("core/fixtures/{s}", .{name});
        moved_tests.root_module.addAnonymousImport(path, .{ .root_source_file = b.path(b.fmt("src/{s}", .{path})) });
    }
    const moved_run = b.addRunArtifact(moved_tests);
    moved_run.setCwd(b.path("."));
    moved_step.dependOn(&moved_run.step);
    if (library) |path| {
        const blood_chat = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tests/engine/chat.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
        blood_chat.root_module.addObjectFile(path);
        const blood_chat_run = b.addRunArtifact(blood_chat);
        blood_chat_run.setCwd(b.path("."));
        moved_step.dependOn(&blood_chat_run.step);
    }

    // Tidy: layering, banned APIs, formatting.
    const tidy_exe = devTool(b, "tidy", "tools/tidy.zig", &.{});
    const tidy_run = parallel(b.addRunArtifact(tidy_exe));
    tidy_run.setCwd(b.path("."));
    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("tools"), b.path("tests"), b.path("bench"), b.path("examples") }, .check = true });
    const tidy = b.step("tidy", "Check layering, banned APIs, and formatting");
    tidy.dependOn(&tidy_run.step);
    tidy.dependOn(&fmt.step);

    // The unit-test and parity checks that Uphill scores in its testing category
    // (.agents/uphill/uphill.yaml).
    const conventions_run = b.addRunArtifact(devTool(b, "conventions", "tools/conventions.zig", &.{}));
    conventions_run.setCwd(b.path("."));
    conventions_run.has_side_effects = true;
    b.step("conventions", "Write the unit-test and parity checks as Uphill metric lines").dependOn(&conventions_run.step);

    // The provider index of every binding. With `-Dmodels=FILE`, the list that
    // `tools/providers/list.ts` writes from the revision in oracle.lock, it first imports the
    // definitions into `src/core/providers.zig`, and a second run without it writes the bindings.
    const core_import: std.Build.Module.Import = .{ .name = "core", .module = core };
    const providers = b.step("providers", "Write each binding's provider index, or import -Dmodels=FILE");
    if (b.option([]const u8, "models", "The provider list `zig build providers` imports")) |list| {
        const import = b.addRunArtifact(devTool(b, "providers-import", "tools/providers/import.zig", &.{core_import}));
        import.setCwd(b.path("."));
        import.addArgs(&.{ list, "tests/fixtures/providers", "src/core/providers.zig" });
        import.has_side_effects = true;
        providers.dependOn(&import.step);
    } else {
        const write = devTool(b, "providers-write", "tools/providers/write.zig", &.{core_import});
        const write_run = b.addRunArtifact(write);
        write_run.setCwd(b.path("."));
        write_run.has_side_effects = true;
        providers.dependOn(&write_run.step);
        // A committed index that differs from the definitions fails tidy.
        const written = parallel(b.addRunArtifact(write));
        written.setCwd(b.path("."));
        written.addArg("--check");
        tidy.dependOn(&written.step);
    }
    const addresses_exe = devTool(b, "providers-addresses", "tools/providers/addresses.zig", &.{ core_import, .{ .name = "host", .module = host } });
    const addresses = b.addRunArtifact(addresses_exe);
    addresses.setCwd(b.path("."));
    addresses.addPassthruArgs();
    addresses.has_side_effects = true;
    b.step("addresses", "Post an empty request without a key to each listed provider, and report the silent ones").dependOn(&addresses.step);
    const pull_exe = devTool(b, "providers-pull", "tools/providers/pull.zig", &.{});
    const pull = b.addRunArtifact(pull_exe);
    pull.setCwd(b.path("."));
    pull.addPassthruArgs();
    pull.has_side_effects = true;
    b.step("providers-pull", "Pin the list an import read, and write its pull request's text").dependOn(&pull.step);
    const providers_check_run = parallel(b.addRunArtifact(devTool(b, "providers-check", "tools/providers/check.zig", &.{})));
    providers_check_run.addArtifactArg(devTool(b, "providers-import", "tools/providers/import.zig", &.{core_import}));
    providers_check_run.addArtifactArg(addresses_exe);
    providers_check_run.addArtifactArg(pull_exe);
    const providers_check = b.step("providers-check", "Run the tools of the weekly provider update on inputs with a known outcome");
    providers_check.dependOn(&providers_check_run.step);

    // Spec, lab, mutate, trace.
    const graph_mod = b.createModule(.{ .root_source_file = b.path("tools/graph.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    const tlc_exe = devTool(b, "tlc", "tools/tlc.zig", &.{});
    const mutate_exe = devTool(b, "mutate", "tools/mutate.zig", &.{});
    const trace_exe = devTool(b, "trace", "tools/trace.zig", &.{});
    const spec = b.step("spec", "Model-check every packet and require each config's verdict");
    const lab = b.step("lab", "Walk each pure core along its model's state graph");
    const mutate = b.step("mutate", "Plant each recorded bug and require a check to catch it");
    const trace = b.step("trace", "Require every law to have an invariant, a mutation, and a test");
    // Neither is in `verify`: `mutate` builds and checks one copy of a module per planted bug, and
    // `mutants` builds the tree once per bug, so CI runs each as its own jobs (AGENTS.md, Commands).
    const mutants = b.step("mutants", "Plant each packet's bugs in a copy of the tree and require each one's integration check to catch it");
    // The packets `spec`, `lab`, `mutate`, `mutants`, and `trace` check, and `sim-NAME` for the
    // planted bugs of a simulation, so CI splits them across jobs.
    const only_packets = b.option([]const u8, "packets", "Check only these packets, comma separated, with sim-NAME for a simulation's planted bugs (default all)");
    // `I/N` plants every Nth bug from the Ith, in `mutate` and `mutants`, so CI splits a packet's
    // bugs across jobs.
    // The `check.tsv` rows that `spec` checks and the configs that `lab` walks, so CI gives a
    // deep row that takes minutes a job of its own.
    const only_rows = b.option([]const u8, "rows", "Check only these check.tsv rows and lab walks, comma separated (default all)");
    const mutate_shard = parseShard(b.option([]const u8, "mutate-shard", "Plant only bugs I, I+N, I+2N, and so on, as I/N (default 0/1)") orelse "0/1");
    var last_tree_run: ?*std.Build.Step.Run = null;
    for (packets) |packet| {
        if (!selected(only_packets, packet.name)) continue;
        const dir = b.fmt("{s}/tla", .{packet.dir});
        // TLC dumps each lab config's graph while it checks the config's row.
        const dumps = modelCheck(b, .{ .step = spec, .exe = tlc_exe, .java = java, .jar = tla2tools, .dir = dir, .labs = packet.labs, .spec = capitalized(b, packet.name), .full = full, .rows = only_rows });

        if (packet.integration) {
            const tree_run = b.addRunArtifact(mutate_exe);
            tree_run.setCwd(b.path("."));
            tree_run.addArgs(&.{ b.fmt("{s}/mutations.json", .{dir}), "--tree", b.graph.zig_exe, "--shard", b.fmt("{d}/{d}", .{ mutate_shard.index, mutate_shard.count }) });
            tree_run.has_side_effects = true;
            // One tree copy at a time: every packet's run writes `/tmp/zeptos-mutant-tree`.
            if (last_tree_run) |prev| tree_run.step.dependOn(&prev.step);
            last_tree_run = tree_run;
            mutants.dependOn(&tree_run.step);
        }

        const trace_run = parallel(b.addRunArtifact(trace_exe));
        trace_run.setCwd(b.path("."));
        trace_run.addArg(packet.dir);
        trace.dependOn(&trace_run.step);
        if (packet.labs.len == 0) continue;

        const lab_exe = b.addExecutable(.{
            .name = b.fmt("{s}_lab", .{packet.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/labs/{s}_lab.zig", .{packet.name})),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
                .imports = &.{
                    if (packet.engine) .{ .name = "engine", .module = labEngine(b, library) } else .{ .name = packet.name, .module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/core/{s}.zig", .{packet.name})), .target = b.graph.host, .optimize = .ReleaseSafe }) },
                    .{ .name = "graph", .module = graph_mod },
                },
            }),
        });
        // The check script gets each lab's graph and arguments, in the order of `labs`.
        var lab_check: std.ArrayList([]const u8) = .empty;
        lab_check.appendSlice(b.allocator, &.{ b.fmt("tests/labs/{s}_check.sh", .{packet.name}), b.graph.zig_exe }) catch @panic("OOM");

        for (packet.labs, dumps) |config, dump| {
            // The lab walks the graph TLC dumps for the config.
            const graph = b.fmt("/tmp/zeptos-graph-{s}.dot", .{config.config});
            const lab_run = parallel(b.addRunArtifact(lab_exe));
            lab_run.setName(b.fmt("lab {s}", .{config.config}));
            lab_run.addArg(graph);
            lab_run.addArgs(config.args);
            lab_run.step.dependOn(dump);
            lab_run.step.max_rss = config.rss;
            if ((full or !config.deep) and selected(only_rows, config.config)) lab.dependOn(&lab_run.step);

            lab_check.append(b.allocator, graph) catch @panic("OOM");
            lab_check.appendSlice(b.allocator, config.args) catch @panic("OOM");
        }
        var rss: u64 = 0;
        for (packet.labs) |config| rss = @max(rss, config.rss);
        plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}/mutations.json", .{dir}), .name = packet.name, .check = lab_check.items, .after = dumps, .rss = rss, .shard = mutate_shard });
    }
    // Lean checks each proof with no output, so a `sorry` or a warning fails as an error does, and
    // each planted bug in its model must break it. The model then answers generated cases that the
    // lab compares with the core, and each planted bug in the core must fail that comparison.
    const proofs = b.step("proofs", "Check the Lean proofs, compare their models with the cores, and require each planted bug to fail one");
    if (b.option([]const u8, "lean", "Lean 4 for the proofs step")) |lean_exe| {
        const lean_mod = b.createModule(.{ .root_source_file = b.path("tools/lean.zig"), .target = b.graph.host, .optimize = .Debug });
        // The rows of a store log read their decisions from the cores.
        const lab_core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = b.graph.host, .optimize = .Debug });
        for (lean_proofs) |proof| {
            if (!selected(only_packets, proof.packet)) continue;
            const file = b.fmt("{s}/lean/{s}.lean", .{ proof.dir, capitalized(b, proof.name) });
            plantAll(b, .{ .step = proofs, .exe = mutate_exe, .table = b.pathJoin(&.{ proof.dir, proof.bugs }), .name = b.fmt("proof-{s}", .{proof.name}), .check = &.{ "tests/labs/proofs_check.sh", lean_exe, file }, .after = &.{}, .shard = mutate_shard });

            const model_lab = devTool(b, b.fmt("{s}_model_lab", .{proof.name}), b.fmt("tests/labs/{s}_model_lab.zig", .{proof.name}), &.{
                .{ .name = proof.name, .module = b.createModule(.{ .root_source_file = b.path(proof.core), .target = b.graph.host, .optimize = .Debug, .imports = &.{.{ .name = "core", .module = lab_core }} }) },
                .{ .name = "lean", .module = lean_mod },
            });
            check.dependOn(&model_lab.step);
            plantAll(b, .{ .step = proofs, .exe = mutate_exe, .table = b.pathJoin(&.{ proof.dir, proof.core_bugs }), .name = b.fmt("model-{s}", .{proof.name}), .check = &.{ "tests/labs/model_check.sh", b.graph.zig_exe, lean_exe, proof.name, proof.core, file }, .after = &.{}, .shard = mutate_shard, .strict = true });
        }
    } else proofs.dependOn(&b.addFail("the proofs step needs -Dlean=PATH to Lean 4").step);

    for (proved) |chapter| {
        if (!selected(only_packets, chapter.name)) continue;
        const trace_run = parallel(b.addRunArtifact(trace_exe));
        trace_run.setCwd(b.path("."));
        trace_run.addArgs(&.{ chapter.dir, "--proof" });
        trace_run.addArgs(chapter.proofs);
        trace.dependOn(&trace_run.step);
        for (chapter.proofs) |name| {
            const tree_run = b.addRunArtifact(mutate_exe);
            tree_run.setCwd(b.path("."));
            tree_run.addArgs(&.{ b.fmt("{s}/dst/{s}.mutations.json", .{ chapter.dir, name }), "--tree", b.graph.zig_exe, "--shard", b.fmt("{d}/{d}", .{ mutate_shard.index, mutate_shard.count }) });
            tree_run.has_side_effects = true;
            if (last_tree_run) |prev| tree_run.step.dependOn(&prev.step);
            last_tree_run = tree_run;
            mutants.dependOn(&tree_run.step);
        }
    }

    for (models) |model| {
        if (!selected(only_packets, model.name)) continue;
        const dir = b.fmt("{s}/tla", .{model.dir});
        _ = modelCheck(b, .{ .step = spec, .exe = tlc_exe, .java = java, .jar = tla2tools, .dir = dir, .labs = &.{}, .spec = "", .full = full, .rows = only_rows });

        const trace_run = parallel(b.addRunArtifact(trace_exe));
        trace_run.setCwd(b.path("."));
        trace_run.addArgs(&.{ model.dir, "--model" });
        trace_run.addArgs(model.tables);
        trace.dependOn(&trace_run.step);
    }

    // Deterministic simulations (`src/sim`), each over seeds `-Dseed` to `-Dseed + -Dseeds`. A
    // seed alone replays one run. Without either, each runs its `gate_seeds`, or its `seeds` with
    // `-Dfull`. Their planted bugs join `mutate`.
    const sim_step = b.step("sim", "Run each deterministic simulation over a range of seeds");
    const sim_only = b.option([]const u8, "sim", "Run only these simulations, comma separated, such as tree,voice");
    const sim_seed = b.option(u64, "seed", "First simulation seed (default 0)");
    const sim_seeds = b.option(u64, "seeds", "Seeds per simulation (default each one's, or 1 with -Dseed)");
    // `I/N` runs the Ith of N parts of each simulation's seeds, so CI splits a long range across
    // jobs.
    const sim_shard = parseShard(b.option([]const u8, "sim-shard", "Run only part I of N of each simulation's seeds, as I/N (default 0/1)") orelse "0/1");
    // `verify` builds the simulations in the command line's mode, in seconds, and `-Dfull` builds
    // them ReleaseSafe, as shipped, which takes about 40 s each and runs each seed faster.
    const sim_mode: std.builtin.OptimizeMode = if (full) .ReleaseSafe else optimize;
    const sim_core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = b.graph.host, .optimize = sim_mode });
    const sim_tree = b.createModule(.{ .target = b.graph.host, .optimize = sim_mode });
    serveTree(b, sim_tree, sim_core, library);
    const sim_cells = cellsModule(b, sim_core, b.graph.host, sim_mode);
    const sim_engine = b.createModule(.{ .root_source_file = b.path(if (library == null) "src/engine.zig" else "bindings/zig/engine.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{ .{ .name = "core", .module = sim_core }, .{ .name = "families", .module = familiesModule(b, families) }, .{ .name = "cells", .module = sim_cells } } });
    _ = served(sim_engine, library);
    const sim_contract = b.createModule(.{ .root_source_file = b.path("tools/mock/contract.zig"), .target = b.graph.host, .optimize = sim_mode });
    const sim_host = b.createModule(.{ .root_source_file = b.path("src/host/host.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{ .{ .name = "core", .module = sim_core }, .{ .name = "engine", .module = sim_engine }, .{ .name = "workspace", .module = served(b.createModule(.{ .root_source_file = b.path(if (library == null) "src/workspace/workspace.zig" else "bindings/zig/workspace.zig"), .target = b.graph.host, .optimize = sim_mode }), library) }, .{ .name = "tree", .module = sim_tree }, .{ .name = "hand", .module = handModule(b, sim_core, sim_cells, b.graph.host, sim_mode, library) }, .{ .name = "mcp", .module = b.createModule(.{ .root_source_file = b.path("src/mcp/client.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{.{ .name = "core", .module = sim_core }} }) } } });
    const sim_inbox = inboxModule(b, b.graph.host, sim_mode, sim_core, library);
    const sim_remote = remoteModule(b, b.graph.host, sim_mode, sim_core, sim_inbox, library);
    const sim_sdk = b.createModule(.{ .root_source_file = b.path("src/sdk/zeptos.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{ .{ .name = "core", .module = sim_core }, .{ .name = "engine", .module = sim_engine }, .{ .name = "host", .module = sim_host }, .{ .name = "inbox", .module = sim_inbox }, .{ .name = "remote", .module = sim_remote } } });
    // `mutate_seeds` covers each planted bug's first failing seed about twice over, so a mutant's
    // Debug build runs few seeds, and the `sim` step runs more in ReleaseSafe. `gate_seeds`, at least
    // twice `mutate_seeds`, keeps each Debug run near 10 s on a 4-core machine.
    // `tables` holds the tables of planted bugs that the same check catches, each for another file.
    // A chapter's tables live in its `dst`, and a table that several chapters share in `src/sim`.
    const sims = [_]struct { name: []const u8, seeds: u64, gate_seeds: u64, mutate_seeds: u64, imports: []const std.Build.Module.Import, tables: []const []const u8 }{
        .{ .name = "tree", .seeds = 2000, .gate_seeds = 300, .mutate_seeds = 400, .imports = &.{ .{ .name = "core", .module = sim_core }, .{ .name = "tree", .module = sim_tree } }, .tables = &.{"specs/010-tree/dst/tree"} },
        .{ .name = "engine", .seeds = 1000, .gate_seeds = 300, .mutate_seeds = 450, .imports = &.{ .{ .name = "engine", .module = sim_engine }, .{ .name = "contract", .module = sim_contract }, .{ .name = "exchange", .module = b.createModule(.{ .root_source_file = b.path("tools/mock/exchange.zig"), .target = b.graph.host, .optimize = sim_mode }) } }, .tables = &.{"src/sim/engine"} },
        // Each seed syncs a real file about 100 times, so it runs fewer seeds.
        .{ .name = "inbox", .seeds = 2000, .gate_seeds = 2000, .mutate_seeds = 600, .imports = &.{ .{ .name = "engine", .module = sim_engine }, .{ .name = "host", .module = sim_host } }, .tables = &.{"specs/008-inbox/dst/inbox"} },
        // Each seed runs real HTTP and file calls on the sim's `std.Io`, about 10 ms.
        .{ .name = "login", .seeds = 4000, .gate_seeds = 700, .mutate_seeds = 4000, .imports = &.{.{ .name = "login", .module = b.createModule(.{ .root_source_file = b.path("src/host/login.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{ .{ .name = "core", .module = sim_core }, .{ .name = "engine", .module = sim_engine } } }) }}, .tables = &.{"specs/013-login/dst/login"} },
        .{ .name = "hands", .seeds = 2000, .gate_seeds = 200, .mutate_seeds = 100, .imports = &.{.{ .name = "host", .module = sim_host }}, .tables = &.{ "specs/011-hands/dst/hands", "specs/011-hands/dst/hands_brain", "specs/011-hands/dst/hands_memory" } },
        .{ .name = "inbox_log", .seeds = 1000, .gate_seeds = 1000, .mutate_seeds = 1000, .imports = &.{.{ .name = "zeptos", .module = sim_sdk }}, .tables = &.{ "specs/008-inbox/dst/inbox_log", "specs/008-inbox/dst/inbox_log_owner" } },
        // The SDK's follower, owner, and stores. It shares `sim_inbox` with the SDK.
        .{ .name = "follow", .seeds = 8000, .gate_seeds = 1000, .mutate_seeds = 800, .imports = &.{ .{ .name = "inbox", .module = sim_inbox }, .{ .name = "remote", .module = sim_remote }, .{ .name = "zeptos", .module = sim_sdk } }, .tables = &.{ "specs/009-follow/dst/follow", "specs/009-follow/dst/follow_device", "specs/009-follow/dst/follow_host" } },
        .{ .name = "voice", .seeds = 2000, .gate_seeds = 600, .mutate_seeds = 300, .imports = &.{.{ .name = "voice", .module = voiceModule(b, b.graph.host, sim_mode, library) }}, .tables = &.{"src/sim/voice"} },
        .{ .name = "retry", .seeds = 1000, .gate_seeds = 100, .mutate_seeds = 81, .imports = &.{.{ .name = "engine", .module = sim_engine }}, .tables = &.{"specs/003-retry/dst/retry"} },
        // Each seed serves about 11 streams, once a byte at a time.
        .{ .name = "streams", .seeds = 3000, .gate_seeds = 100, .mutate_seeds = 300, .imports = &.{ .{ .name = "engine", .module = sim_engine }, .{ .name = "contract", .module = sim_contract } }, .tables = &.{ "specs/018-streams/dst/messages", "specs/018-streams/dst/responses", "specs/018-streams/dst/reply", "specs/018-streams/dst/engine" } },
        // The native MCP client over pipes, processes, and HTTP on the sim's `std.Io`.
        .{ .name = "mcp", .seeds = 2000, .gate_seeds = 300, .mutate_seeds = 250, .imports = &.{.{ .name = "host_mcp", .module = b.createModule(.{ .root_source_file = b.path("src/host/mcp.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{.{ .name = "mcp", .module = b.createModule(.{ .root_source_file = b.path("src/mcp/client.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{.{ .name = "core", .module = sim_core }} }) }} }) }}, .tables = &mcp_tables },
        .{ .name = "sandbox", .seeds = 128, .gate_seeds = 128, .mutate_seeds = 16, .imports = &.{
            .{ .name = "engine", .module = sim_engine },
            .{ .name = "host", .module = sim_host },
            .{ .name = "sandbox", .module = zeptosSandbox(b, b.graph.host, sim_mode, sim_core, sim_host) },
        }, .tables = &.{} },
        // Each seed runs real Perl processes in the hand, about 0.5 s.
        .{ .name = "delegate", .seeds = 256, .gate_seeds = 64, .mutate_seeds = 64, .imports = &.{
            .{ .name = "engine", .module = sim_engine },
            .{ .name = "host", .module = sim_host },
            .{ .name = "sandbox", .module = zeptosSandbox(b, b.graph.host, sim_mode, sim_core, sim_host) },
        }, .tables = &.{} },
        // Each seed runs real git and bash processes over real clones, about 0.8 s.
        .{ .name = "offload", .seeds = 200, .gate_seeds = 24, .mutate_seeds = 60, .imports = &.{.{ .name = "host", .module = sim_host }}, .tables = &.{"specs/017-offload/dst/offload"} },
        .{ .name = "store", .seeds = 2000, .gate_seeds = 200, .mutate_seeds = 200, .imports = &.{.{ .name = "journal", .module = b.createModule(.{ .root_source_file = b.path("src/host/journal.zig"), .target = b.graph.host, .optimize = sim_mode }) }}, .tables = &.{"specs/016-checkpoints/dst/store"} },
        // The store of `zeptos serve`, on the same model of a drive.
        .{ .name = "files", .seeds = 2000, .gate_seeds = 200, .mutate_seeds = 200, .imports = &.{ .{ .name = "files", .module = b.createModule(.{ .root_source_file = b.path("src/cli/files.zig"), .target = b.graph.host, .optimize = sim_mode, .imports = &.{.{ .name = "zeptos", .module = sim_sdk }} }) }, .{ .name = "zeptos", .module = sim_sdk } }, .tables = &.{"specs/008-inbox/dst/files"} },
    };
    var sim_exes: [sims.len]*std.Build.Step.Compile = undefined;
    for (sims, &sim_exes) |sim, *sim_exe| {
        const exe = b.addExecutable(.{ .name = b.fmt("{s}_sim", .{sim.name}), .root_module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/sim/{s}.zig", .{sim.name})), .target = b.graph.host, .optimize = sim_mode, .imports = sim.imports }) });
        sim_exe.* = exe;
        check.dependOn(&exe.step);
        if (selected(sim_only, sim.name)) {
            const run = b.addRunArtifact(exe);
            const first = sim_seed orelse 0;
            const count = sim_seeds orelse if (sim_seed != null) 1 else if (full) sim.seeds else sim.gate_seeds;
            // Shard I of N runs the Ith of N equal parts of the range, the last one shorter.
            const chunk = std.math.divCeil(u64, count, sim_shard.count) catch unreachable;
            const skip = @min(count, chunk * sim_shard.index);
            run.addArg(b.fmt("{d}", .{first + skip}));
            run.addArg(b.fmt("{d}", .{@min(chunk, count - skip)}));
            // A replayed seed prints its trace as it runs. A range runs beside the other checks.
            if (sim_seed != null and sim_seeds == null) {
                run.addArg("--trace");
                run.has_side_effects = true;
            } else _ = parallel(run);
            sim_step.dependOn(&run.step);
        }
        if (selected(only_packets, b.fmt("sim-{s}", .{sim.name}))) for (sim.tables) |table| {
            const sim_check: []const []const u8 = &.{ b.fmt("src/sim/{s}_check.sh", .{sim.name}), b.graph.zig_exe, "0", b.fmt("{d}", .{sim.mutate_seeds}) };
            plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}.mutations.json", .{table}), .name = b.fmt("sim-{s}", .{std.fs.path.basename(table)}), .check = sim_check, .after = &.{}, .shard = mutate_shard });
        };
    }

    // The engine as a wasm32-freestanding module, with the size flags of AGENTS.md, Binary size.
    // Its own module graph, because the cores compile for wasm32 here, not for the host.
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_opt_out = wasmOpt(b, wasm_opt, engineWasm(b, wasm_target, families));
    const wasm_step = b.step("wasm", "Build the engine for JavaScript hosts");
    wasm_step.dependOn(&b.addInstallBinFile(wasm_opt_out, "zeptos.wasm").step);

    // The allocator every wasm32-freestanding module uses (src/wasm_heap.zig).
    const wasm_heap = b.createModule(.{ .root_source_file = b.path("src/wasm_heap.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    const heap_import: std.Build.Module.Import = .{ .name = "wasm_heap", .module = wasm_heap };

    // The workspace tools as their own wasm32-freestanding module, with the same flags. The
    // JavaScript host implements the filesystem imports (src/workspace/wasm.zig).
    const workspace_wasm = workspaceWasm(b, wasm_target, heap_import, false);
    workspace_wasm.entry = .disabled;
    workspace_wasm.rdynamic = true;
    workspace_wasm.stack_size = wasm_stack_size;
    const workspace_wasm_opt_out = wasmOpt(b, wasm_opt, workspace_wasm);
    const workspace_wasm_step = b.step("workspace-wasm", "Build the workspace tools for JavaScript hosts");
    workspace_wasm_step.dependOn(&b.addInstallBinFile(workspace_wasm_opt_out, "zeptos-workspace.wasm").step);
    // The same module with counted task ids, which only the TypeScript workspace test loads, as
    // replay runs `zeptos-counted`.
    const workspace_counted = workspaceWasm(b, wasm_target, heap_import, true);
    workspace_counted.entry = .disabled;
    workspace_counted.rdynamic = true;
    workspace_counted.stack_size = wasm_stack_size;
    b.installArtifact(workspace_counted);

    // The agent tree's semantics as their own wasm32-freestanding module, with the same flags.
    // The JavaScript host owns the sessions and implements the imports (src/tree/wasm.zig).
    const tree_wasm = b.addExecutable(.{
        .name = "zeptos-tree",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tree/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall }) }, heap_import },
        }),
    });
    tree_wasm.entry = .disabled;
    tree_wasm.rdynamic = true;
    tree_wasm.stack_size = wasm_stack_size;
    const tree_wasm_opt_out = wasmOpt(b, wasm_opt, tree_wasm);
    const tree_wasm_step = b.step("tree-wasm", "Build the agent tree's semantics for JavaScript hosts");
    tree_wasm_step.dependOn(&b.addInstallBinFile(tree_wasm_opt_out, "zeptos-tree.wasm").step);

    // The brain's hand frames as their own wasm32-freestanding module, with the same flags. The
    // JavaScript host owns the connection (src/hand/wasm.zig).
    const hand_wasm = b.addExecutable(.{
        .name = "zeptos-hand",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hand/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall }) }, heap_import },
        }),
    });
    hand_wasm.entry = .disabled;
    hand_wasm.rdynamic = true;
    hand_wasm.stack_size = wasm_stack_size;
    const hand_wasm_opt_out = wasmOpt(b, wasm_opt, hand_wasm);
    const hand_wasm_step = b.step("hand-wasm", "Build the brain's hand frames for JavaScript hosts");
    hand_wasm_step.dependOn(&b.addInstallBinFile(hand_wasm_opt_out, "zeptos-hand.wasm").step);

    // The MCP client as its own wasm32-freestanding module, with the same flags. The TypeScript
    // `mcp()` plugin owns the processes and connections (src/mcp/wasm.zig).
    const mcp_wasm = b.addExecutable(.{
        .name = "zeptos-mcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mcp/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall }) }, heap_import },
        }),
    });
    mcp_wasm.entry = .disabled;
    mcp_wasm.rdynamic = true;
    mcp_wasm.stack_size = wasm_stack_size;
    const mcp_wasm_opt_out = wasmOpt(b, wasm_opt, mcp_wasm);
    const mcp_wasm_step = b.step("mcp-wasm", "Build the MCP client for JavaScript hosts");
    mcp_wasm_step.dependOn(&b.addInstallBinFile(mcp_wasm_opt_out, "zeptos-mcp.wasm").step);

    // The Claude Code bridge as its own wasm32-freestanding module, with the same flags. The
    // TypeScript `claudeCode()` provider owns the processes (src/sdk/claude_code/wasm.zig).
    const claude_code_wasm = b.addExecutable(.{
        .name = "zeptos-claude-code",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sdk/claude_code/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{heap_import},
        }),
    });
    claude_code_wasm.entry = .disabled;
    claude_code_wasm.rdynamic = true;
    claude_code_wasm.stack_size = wasm_stack_size;
    const claude_code_wasm_opt_out = wasmOpt(b, wasm_opt, claude_code_wasm);
    const claude_code_wasm_step = b.step(
        "claude-code-wasm",
        "Build the Claude Code bridge for JavaScript hosts",
    );
    claude_code_wasm_step.dependOn(
        &b.addInstallBinFile(claude_code_wasm_opt_out, "zeptos-claude-code.wasm").step,
    );

    // A hand server's decisions as their own module, with the same flags, so a brain never loads
    // them. The Node hand server owns the connection (src/hand/server_wasm.zig).
    const server_wasm_core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    const hand_server_wasm = b.addExecutable(.{
        .name = "zeptos-hand-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/hand/server_wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = server_wasm_core }, .{ .name = "cells", .module = cellsModule(b, server_wasm_core, wasm_target, .ReleaseSmall) }, heap_import },
        }),
    });
    hand_server_wasm.entry = .disabled;
    hand_server_wasm.rdynamic = true;
    hand_server_wasm.stack_size = wasm_stack_size;
    const hand_server_wasm_opt_out = wasmOpt(b, wasm_opt, hand_server_wasm);
    const hand_server_wasm_step = b.step("hand-server-wasm", "Build a hand server's decisions for JavaScript hosts");
    hand_server_wasm_step.dependOn(&b.addInstallBinFile(hand_server_wasm_opt_out, "zeptos-hand-server.wasm").step);

    // The voice for JavaScript hosts, with the same flags (src/voice/wasm.zig).
    const voice_wasm = b.addExecutable(.{
        .name = "zeptos-voice",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/voice/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{heap_import},
        }),
    });
    voice_wasm.entry = .disabled;
    voice_wasm.rdynamic = true;
    voice_wasm.stack_size = wasm_stack_size;
    const voice_wasm_opt_out = wasmOpt(b, wasm_opt, voice_wasm);
    const voice_wasm_step = b.step("voice-wasm", "Build the GPT-Live voice for JavaScript hosts");
    voice_wasm_step.dependOn(&b.addInstallBinFile(voice_wasm_opt_out, "zeptos-voice.wasm").step);

    // A session's inbox and lease rows for JavaScript hosts, with the same flags
    // (src/inbox/wasm.zig).
    const store_core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    const store_log = b.createModule(.{ .root_source_file = b.path("src/inbox/log.zig"), .target = wasm_target, .optimize = .ReleaseSmall, .imports = &.{.{ .name = "core", .module = store_core }} });
    const inbox_wasm = b.addExecutable(.{
        .name = "zeptos-inbox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/inbox/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = store_core }, .{ .name = "inbox_log", .module = store_log }, heap_import },
        }),
    });
    inbox_wasm.entry = .disabled;
    inbox_wasm.rdynamic = true;
    inbox_wasm.stack_size = wasm_stack_size;
    const inbox_wasm_opt_out = wasmOpt(b, wasm_opt, inbox_wasm);
    const inbox_wasm_step = b.step("inbox-wasm", "Build a session's inbox rows for JavaScript hosts");
    inbox_wasm_step.dependOn(&b.addInstallBinFile(inbox_wasm_opt_out, "zeptos-inbox.wasm").step);

    // A shared session's device and server rules for JavaScript hosts, with the same flags
    // (src/remote/wasm.zig).
    const remote_wasm = b.addExecutable(.{
        .name = "zeptos-remote",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/remote/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "core", .module = store_core }, .{ .name = "inbox", .module = store_log }, heap_import },
        }),
    });
    remote_wasm.entry = .disabled;
    remote_wasm.rdynamic = true;
    remote_wasm.stack_size = wasm_stack_size;
    const remote_wasm_opt_out = wasmOpt(b, wasm_opt, remote_wasm);
    const remote_wasm_step = b.step("remote-wasm", "Build a shared session's device and server rules for JavaScript hosts");
    remote_wasm_step.dependOn(&b.addInstallBinFile(remote_wasm_opt_out, "zeptos-remote.wasm").step);

    // The Swift binding's static library for each Apple target it ships on (src/swift.zig),
    // installed as `zig-out/swift/<target>/libzeptos.a`. On a Mac the step also packs them with
    // the header into `zig-out/swift/Zeptos.xcframework`, which `bindings/swift` links.
    const swift_step = b.step("swift", "Build the Swift binding's static libraries and xcframework");
    const swift_xcframework = b.addSystemCommand(&.{ "xcodebuild", "-create-xcframework" });
    for (swift_targets) |entry| {
        const lib = swiftLibrary(b, b.resolveTargetQuery(entry.query), families);
        const install = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("swift/{s}", .{entry.name}) } } });
        swift_step.dependOn(&install.step);
        swift_xcframework.addArg("-library");
        swift_xcframework.addFileArg(lib.getEmittedBin());
        swift_xcframework.addArg("-headers");
        swift_xcframework.addDirectoryArg(b.path("bindings/swift/include"));
    }
    swift_xcframework.addArg("-output");
    const xcframework_dir = swift_xcframework.addOutputDirectoryArg("Zeptos.xcframework");
    if (b.graph.host.result.os.tag == .macos) {
        const install_xcframework = b.addInstallDirectory(.{ .source_dir = xcframework_dir, .install_dir = .{ .custom = "swift" }, .install_subdir = "Zeptos.xcframework" });
        swift_step.dependOn(&install_xcframework.step);
    }

    // Replay: recorded provider exchanges through the native engine and `zeptos exec`.
    const replay_exe = b.addExecutable(.{
        .name = "replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/replay/replay.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine }, .{ .name = "host", .module = host } },
        }),
    });
    const replay = b.step("replay", "Replay recorded provider exchanges through the native engine and zeptos");
    // Two halves of about 60 s each, which run beside each other (`ZEPTOS_REPLAY_PART` in
    // tests/replay/replay.zig).
    for ([_][]const u8{ "0", "1" }) |part| {
        const replay_run = parallel(b.addRunArtifact(replay_exe));
        replay_run.addArtifactArg(mock);
        replay_run.addArtifactArg(zeptos);
        // Replay also runs a `zeptos` whose task ids are counted, for goldens that name counted ids.
        replay_run.addArtifactArg(zeptos_counted);
        replay_run.addDirectoryArg(b.path("tests/fixtures"));
        replay_run.addFileArg(b.path("tests/replay/cases.json"));
        replay_run.setEnvironmentVariable("ZEPTOS_REPLAY_PART", part);
        if (std.mem.eql(u8, part, "1")) replay_run.setEnvironmentVariable("TMPDIR", "/tmp/zeptos-replay-part-1");
        replay.dependOn(&replay_run.step);
    }

    // The brain here and its hand in a container, each killed mid-call. Needs Docker, so only
    // main.yml runs it.
    const container_exe = b.addExecutable(.{
        .name = "container",
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/container/container.zig"), .target = target, .optimize = optimize }),
    });
    check.dependOn(&container_exe.step);
    const container_run = b.addRunArtifact(container_exe);
    container_run.addArg(b.option([]const u8, "docker", "The docker command for zig build container (default docker)") orelse "docker");
    container_run.addArtifactArg(zeptos);
    container_run.addArtifactArg(mock);
    container_run.addDirectoryArg(b.path("tests/fixtures"));
    container_run.has_side_effects = true;
    b.step("container", "Kill a hand in a container, then its brain, each mid-call (needs Docker)").dependOn(&container_run.step);

    // What the tests know of the date, and the clock that puts midnight inside a run.
    const midnight = b.createModule(.{ .root_source_file = b.path("tests/midnight.zig"), .target = target, .optimize = optimize });

    // The scenarios both bindings run against the same goldens (tests/scenarios), here through the
    // Zig SDK. `bindings/ts/test/Scenario.ts` runs them through the TypeScript package.
    const scenarios_exe = b.addExecutable(.{
        .name = "scenarios",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/scenarios/scenarios.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "midnight", .module = midnight }, .{ .name = "zeptos", .module = sdk } },
        }),
    });
    const scenarios = b.step("scenarios", "Run the shared scenarios through the Zig SDK against their goldens");
    const scenario = b.option([]const u8, "scenario", "Run only this scenario of tests/scenarios");
    // Three shards, which run beside each other, cut the corpus's sleeps to a third of the wall time.
    const scenario_shards: u32 = if (scenario == null) 3 else 1;
    for (0..scenario_shards) |shard| {
        const scenarios_run = parallel(b.addRunArtifact(scenarios_exe));
        scenarios_run.addArtifactArg(mock);
        scenarios_run.addDirectoryArg(b.path("tests"));
        scenarios_run.addArtifactArg(zeptos);
        if (scenario) |name| scenarios_run.addArg(name);
        scenarios_run.setEnvironmentVariable("ZEPTOS_SCENARIO_SHARD", b.fmt("{d}/{d}", .{ shard, scenario_shards }));
        scenarios.dependOn(&scenarios_run.step);
    }

    // The crash sweep (tests/scenarios/sweep.zig): each scenario again and again, with the process
    // dead at a store append, lost or landed, and a session that goes on from the store.
    const sweep = b.step("sweep", "Crash the shared scenarios at their store appends and compare what the resumed session does");
    const cuts = b.option([]const u8, "sweep", "The crashes of each scenario to run, as I/N: every Nth from the Ith (default 0/50)") orelse "0/50";
    const sweep_shards: u32 = if (scenario == null) 3 else 1;
    for (0..sweep_shards) |shard| {
        const sweep_run = parallel(b.addRunArtifact(scenarios_exe));
        sweep_run.addArtifactArg(mock);
        sweep_run.addDirectoryArg(b.path("tests"));
        sweep_run.addArtifactArg(zeptos);
        if (scenario) |name| sweep_run.addArg(name);
        sweep_run.setEnvironmentVariable("ZEPTOS_SCENARIO_SHARD", b.fmt("{d}/{d}", .{ shard, sweep_shards }));
        sweep_run.setEnvironmentVariable("ZEPTOS_SCENARIO_SWEEP", cuts);
        sweep.dependOn(&sweep_run.step);
    }

    // Every reply recorded from a real provider through a session of the Zig SDK.
    const recordings_exe = b.addExecutable(.{
        .name = "recordings",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/recordings/recordings.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zeptos", .module = sdk }},
        }),
    });
    check.dependOn(&recordings_exe.step);
    const recordings_run = parallel(b.addRunArtifact(recordings_exe));
    recordings_run.addArtifactArg(mock);
    recordings_run.addDirectoryArg(b.path("tests/fixtures/providers"));
    const recordings = b.step("recordings", "Run every recorded provider reply through the Zig SDK");
    recordings.dependOn(&recordings_run.step);

    // Trace validation (tools/tracecheck.zig): the scenarios through an SDK, and the engine sim's
    // gate seeds, on an engine that records each step of a traced core, then each packet's trace
    // spec over the records, so what the
    // engine feeds a core must be a behavior of the core's model. Its own module graph, since
    // the engine's trace build differs from every other.
    const traces = b.step("traces", "Check that what the engine feeds each traced core is a behavior of its TLA+ model");
    {
        const dir = "/tmp/zeptos-traces";
        // The traced C library, whose engine holds no assertion, so the trace spec judges what a core
        // receives. Its build follows every file of blood, which Blood's own cache watches.
        const t_build = b.addSystemCommand(&.{ "sh", "tests/traces/library.sh", libraryTarget(target.result) });
        const t_library = t_build.addOutputFileArg("zeptos-traced.a");
        t_build.setName("library traced");
        t_build.setCwd(b.path("."));
        t_build.has_side_effects = true;
        const t_engine = served(b.createModule(.{ .root_source_file = b.path("bindings/zig/engine.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "families", .module = tracedFamilies(b, families, dir) }, .{ .name = "cells", .module = cells } } }), t_library);
        const t_tree = b.createModule(.{ .target = target, .optimize = optimize });
        serveTree(b, t_tree, core, t_library);
        const t_host = b.createModule(.{ .root_source_file = b.path("src/host/host.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = t_engine }, .{ .name = "workspace", .module = served(b.createModule(.{ .root_source_file = b.path("bindings/zig/workspace.zig"), .target = target, .optimize = optimize }), t_library) }, .{ .name = "tree", .module = t_tree }, .{ .name = "hand", .module = handModule(b, core, cells, target, optimize, t_library) }, .{ .name = "mcp", .module = mcp } } });
        const t_zembed = zembedSdk(b, target, optimize);
        const t_sandbox = b.createModule(.{ .root_source_file = b.path("src/sdk/sandbox.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "host", .module = t_host }, .{ .name = "zembed", .module = t_zembed } } });
        const t_sdk = sdkFor(b, target, optimize, t_host, t_sandbox, t_library);
        const t_scenarios = b.addExecutable(.{ .name = "scenarios-traced", .root_module = b.createModule(.{ .root_source_file = b.path("tests/scenarios/scenarios.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "midnight", .module = b.createModule(.{ .root_source_file = b.path("tests/midnight.zig"), .target = target, .optimize = optimize }) }, .{ .name = "zeptos", .module = t_sdk } } }) });
        const tracecheck = devTool(b, "tracecheck", "tools/tracecheck.zig", &.{});
        const clear = b.addRunArtifact(tracecheck);
        clear.addArgs(&.{ "--clear", dir });
        clear.has_side_effects = true;
        var runs: [4]*std.Build.Step.Run = undefined;
        for (runs[0..3], 0..) |*run, shard| {
            run.* = parallel(b.addRunArtifact(t_scenarios));
            run.*.addArtifactArg(mock);
            run.*.addDirectoryArg(b.path("tests"));
            run.*.addArtifactArg(zeptos);
            run.*.setEnvironmentVariable("ZEPTOS_SCENARIO_SHARD", b.fmt("{d}/3", .{shard}));
            run.*.step.dependOn(&clear.step);
        }
        // The engine sim's faults, cancels, and crashes, which no scenario reaches.
        const t_sim = b.addExecutable(.{ .name = "engine_sim-traced", .root_module = b.createModule(.{ .root_source_file = b.path("src/sim/engine.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "engine", .module = t_engine }, .{ .name = "contract", .module = b.createModule(.{ .root_source_file = b.path("tools/mock/contract.zig"), .target = target, .optimize = optimize }) }, .{ .name = "exchange", .module = b.createModule(.{ .root_source_file = b.path("tools/mock/exchange.zig"), .target = target, .optimize = optimize }) } } }) });
        runs[3] = parallel(b.addRunArtifact(t_sim));
        runs[3].addArgs(&.{ "0", "300" });
        runs[3].step.dependOn(&clear.step);
        // The packets whose cores the engine traces, each with `Trace<Packet>.tla` and `trace.cfg`.
        for (packets) |packet| {
            if (!packet.traced or !selected(only_packets, packet.name)) continue;
            const check_run = parallel(b.addRunArtifact(tracecheck));
            check_run.setName(b.fmt("tracecheck {s}", .{packet.name}));
            check_run.addArgs(&.{ java, tla2tools orelse "missing: pass -Dtla2tools= or set TLA2TOOLS_JAR", packet.name, b.fmt("{s}/tla", .{packet.dir}), dir });
            check_run.setCwd(b.path("."));
            for (runs) |run| check_run.step.dependOn(&run.step);
            traces.dependOn(&check_run.step);
        }
        // Engine bugs that only the trace check catches, planted in a copy of the tree, whose builds
        // take the same library and tools.
        if (selected(only_packets, "traces")) {
            const tree_run = b.addRunArtifact(mutate_exe);
            tree_run.setCwd(b.path("."));
            tree_run.addArgs(&.{ "tests/traces/mutations.json", "--tree", b.graph.zig_exe, "--shard", b.fmt("{d}/{d}", .{ mutate_shard.index, mutate_shard.count }) });
            if (library_path) |path| tree_run.addArg(b.fmt("-Dlibrary={s}", .{path}));
            if (tla2tools) |path| tree_run.addArg(b.fmt("-Dtla2tools={s}", .{path}));
            tree_run.has_side_effects = true;
            if (last_tree_run) |prev| tree_run.step.dependOn(&prev.step);
            last_tree_run = tree_run;
            mutants.dependOn(&tree_run.step);
        }
    }

    // Each example against zeptos-mock, as a user runs it.
    const examples_exe = b.addExecutable(.{
        .name = "examples",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/examples.zig"), .target = target, .optimize = optimize }),
    });
    const examples_run = parallel(b.addRunArtifact(examples_exe));
    examples_run.addArtifactArg(mock);
    examples_run.addArtifactArg(zeptos_sim);
    examples_run.addArtifactArg(zeptos);
    examples_run.addDirectoryArg(b.path("tests/fixtures"));
    for (example_names, example_exes) |name, exe| {
        examples_run.addArg(name);
        examples_run.addArtifactArg(exe);
    }
    examples.dependOn(&examples_run.step);

    // Claude Code and Codex CLI, at their oracle.lock pins, captured against zeptos-mock into the
    // harness files. Downloads both packages, so it is not part of verify.
    const capture_exe = b.addExecutable(.{
        .name = "capture",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/capture.zig"), .target = target, .optimize = optimize }),
    });
    const capture_run = b.addRunArtifact(capture_exe);
    capture_run.addArtifactArg(mock);
    capture_run.addDirectoryArg(b.path("."));
    capture_run.addArg(b.option([]const u8, "capture-cache", "Directory for downloaded client packages") orelse "/tmp/zeptos-capture");
    capture_run.has_side_effects = true;
    b.step("capture", "Capture Claude Code's and Codex CLI's prompts and tools into src/core/harness").dependOn(&capture_run.step);

    // The reference MCP servers at their oracle.lock pins, recorded over stdio and HTTP into
    // tests/fixtures/mcp for `zeptos-mock mcp`. Installs both packages with npm, so it is not part of
    // verify.
    const record_mcp_exe = b.addExecutable(.{
        .name = "mcp_record",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mcp_record.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const record_mcp_run = b.addRunArtifact(record_mcp_exe);
    record_mcp_run.addDirectoryArg(b.path("."));
    const mcp_cache = b.option([]const u8, "mcp-cache", "Directory for the installed MCP servers");
    record_mcp_run.addArg(mcp_cache orelse "/tmp/zeptos-mcp");
    record_mcp_run.has_side_effects = true;
    b.step("record-mcp", "Record the reference MCP servers into tests/fixtures/mcp").dependOn(&record_mcp_run.step);

    // The SDK's tests drive its public module against zeptos-mock, as the TypeScript suites do.
    const sdk_options = b.addOptions();
    sdk_options.addOptionPath("zeptos_mock", mock.getEmittedBin());
    sdk_options.addOptionPath("zeptos", zeptos.getEmittedBin());
    sdk_options.addOptionPathDirectory("fixtures", b.path("tests/fixtures"));
    // The Claude Code tests run this `claude` against zeptos-mock instead of the recordings, for
    // main.yml's contract check. Empty replays the recordings.
    sdk_options.addOption([]const u8, "claude_code", b.option(
        []const u8,
        "claude-code",
        "Run the SDK's Claude Code tests on this claude against zeptos-mock, not the recordings",
    ) orelse "");
    const sdk_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/sdk/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "host", .module = host }, .{ .name = "midnight", .module = midnight }, .{ .name = "zeptos", .module = sdk }, .{ .name = "options", .module = sdk_options.createModule() }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } },
    }), .filters = if (b.option([]const u8, "sdk-filter", "Run only the SDK tests whose names contain this")) |f| b.dupeStrings(&.{f}) else &.{} });
    const sdk_run = b.addRunArtifact(sdk_tests);
    test_step.dependOn(&sdk_run.step);
    b.step("sdk", "The Zig SDK's integration tests against zeptos-mock, with -Dsdk-filter=TEXT for some").dependOn(&sdk_run.step);
    check.dependOn(&sdk_tests.step);

    // Benchmarks always measure release builds: ReleaseSafe, stripped, for the target's baseline
    // CPU, as shipped. A native CPU makes the size depend on the machine: the same commit
    // measured 1,420,552 bytes here and 1,549,832 on a CI runner.
    var bench_query = target.query;
    bench_query.cpu_model = .baseline;
    const bench_target = b.resolveTargetQuery(bench_query);
    const all: Families = .{ .anthropic = true, .openai = true, .chat = true, .gemini = true };
    const bench_zeptos = zeptosFor(b, bench_target, .ReleaseSafe, all);
    const bench_mock = mockFor(b, "zeptos-mock", target, .ReleaseSafe, true);
    const bench_exe = hostTool(b, "bench", "bench/bench.zig", &.{});
    const bench_run = b.addRunArtifact(bench_exe);
    bench_run.addArg("--zeptos");
    bench_run.addArtifactArg(bench_zeptos);
    bench_run.addArg("--mock");
    bench_run.addArtifactArg(bench_mock);
    bench_run.addArg("--fixture");
    bench_run.addFileArg(b.path("tests/fixtures/anthropic/hello.json"));
    bench_run.addArg("--wasm");
    bench_run.addFileArg(wasm_opt_out);
    bench_run.addArg("--workspace-wasm");
    bench_run.addFileArg(workspace_wasm_opt_out);
    bench_run.addArg("--tree-wasm");
    bench_run.addFileArg(tree_wasm_opt_out);
    bench_run.addArg("--hand-wasm");
    bench_run.addFileArg(hand_wasm_opt_out);
    bench_run.addArg("--hand-server-wasm");
    bench_run.addFileArg(hand_server_wasm_opt_out);
    bench_run.addArg("--inbox-wasm");
    bench_run.addFileArg(inbox_wasm_opt_out);
    bench_run.addArg("--remote-wasm");
    bench_run.addFileArg(remote_wasm_opt_out);
    bench_run.addArg("--mcp-wasm");
    bench_run.addFileArg(mcp_wasm_opt_out);
    bench_run.addArg("--claude-code-wasm");
    bench_run.addFileArg(claude_code_wasm_opt_out);
    bench_run.addArg("--voice-wasm");
    bench_run.addFileArg(voice_wasm_opt_out);
    // One build per protocol family, for embedders that link one: size rows only.
    const one = [_]struct { []const u8, Families }{
        .{ "anthropic", .{ .anthropic = true, .openai = false, .chat = false, .gemini = false } },
        .{ "openai", .{ .anthropic = false, .openai = true, .chat = false, .gemini = false } },
        .{ "chat", .{ .anthropic = false, .openai = false, .chat = true, .gemini = false } },
        .{ "gemini", .{ .anthropic = false, .openai = false, .chat = false, .gemini = true } },
    };
    for (one) |family| {
        bench_run.addArg(b.fmt("--zeptos-{s}", .{family[0]}));
        bench_run.addArtifactArg(zeptosFor(b, bench_target, .ReleaseSafe, family[1]));
        bench_run.addArg(b.fmt("--wasm-{s}", .{family[0]}));
        bench_run.addFileArg(wasmOpt(b, wasm_opt, engineWasm(b, wasm_target, family[1])));
    }
    bench_run.addArg("--long-fixture");
    bench_run.addFileArg(b.path("tests/fixtures/zeptos/long-turn.json"));
    bench_run.addArgs(&.{ "--long-steps", "500" });
    bench_run.addArgs(&.{ "--resume-turns", "500" });
    bench_run.addArg("--codex-fixture");
    bench_run.addFileArg(b.path("tests/fixtures/zeptos/codex-exec-echo.json"));
    if (b.option([]const u8, "tree-agents", "Also run a tree of N agents once (default none)")) |agents| bench_run.addArgs(&.{ "--tree-agents", agents });
    bench_run.addArg("--budgets");
    bench_run.addFileArg(b.path("bench/budgets.zon"));
    bench_run.addArgs(&.{ "--rounds", b.option([]const u8, "rounds", "Benchmark rounds (default 30)") orelse "30" });
    bench_run.has_side_effects = true;
    const bench = b.step("bench", "Measure size, startup, and one turn, and check bench/budgets.zon");
    bench.dependOn(&bench_run.step);
    const bench_tests = toolTest(b, "bench/bench.zig", optimize);
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);

    // The harness metrics: every harness in bench/metrics.zon through the same scenarios
    // against zeptos-mock, written as metric lines that Uphill scores (.agents/uphill/uphill.yaml).
    // Harnesses this repository does not build come from -Dmetrics-<name>= paths, and one
    // without its path is reported as not installed.
    const metrics_exe = hostTool(b, "metrics", "bench/metrics.zig", &.{});
    const metrics_driver = hostTool(b, "metrics-driver", "bench/metrics_driver.zig", &.{ .{ .name = "zeptos", .module = sdk }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } });
    // Stripped, as the zeptos it stands beside is.
    metrics_driver.root_module.strip = true;
    const metrics_run = b.addRunArtifact(metrics_exe);
    metrics_run.addArg("--config");
    metrics_run.addFileArg(b.path("bench/metrics.zon"));
    metrics_run.addArg("--mock");
    metrics_run.addArtifactArg(bench_mock);
    const metrics_only = b.option([]const u8, "metrics-only", "Metrics harness ids, comma separated (default all)");
    if (metrics_only) |only| metrics_run.addArgs(&.{ "--only", only });
    if (b.option(bool, "metrics-keep", "Keep each metrics run's directory in /tmp") orelse false) metrics_run.addArg("--keep");
    metrics_run.addArg("--var");
    metrics_run.addPrefixedArtifactArg("zeptos=", bench_zeptos);
    metrics_run.addArg("--var");
    metrics_run.addPrefixedArtifactArg("driver=", metrics_driver);
    metrics_run.addArg("--var");
    metrics_run.addPrefixedDirectoryArg("ts=", b.path("bindings/ts"));
    // The TypeScript package as zile publishes it: tsc's output with the wasm copied beside it,
    // with the driver built in the same pass. It needs `pnpm install`, so a run that leaves the
    // TypeScript row out with -Dmetrics-only does not build it.
    if (metrics_only == null or std.mem.indexOf(u8, metrics_only.?, "zeptos-ts") != null) {
        const tsc = std.Build.Step.Run.create(b, "tsc for the metrics");
        tsc.addFileArg(b.path("bindings/ts/node_modules/.bin/tsc"));
        tsc.addArg("-p");
        tsc.addFileArg(b.path("bindings/ts/tsconfig.json"));
        tsc.addArgs(&.{ "--noEmit", "false", "--declaration", "false", "--declarationMap", "false", "--sourceMap", "false", "--rootDir" });
        tsc.addDirectoryArg(b.path("bindings/ts"));
        tsc.addArg("--outDir");
        const tsc_out = tsc.addOutputDirectoryArg("ts");
        // tsc reads files the step cannot list, so it runs every time, in about 3 s.
        tsc.has_side_effects = true;
        const built = b.addWriteFiles();
        _ = built.addCopyDirectory(tsc_out, "", .{});
        _ = built.addCopyDirectory(b.path("bindings/ts/src/internal"), "src/internal", .{ .include_extensions = &.{".wasm"} });
        metrics_run.addArg("--var");
        metrics_run.addPrefixedDirectoryArg("tsb=", built.getDirectory());
    }
    metrics_run.addArg("--var");
    metrics_run.addPrefixedDirectoryArg("fwsrc=", b.path("bench/frameworks"));
    const frameworks_dir = b.option([]const u8, "metrics-frameworks", "Directory of agent framework prefixes that `zig build frameworks` fills");
    for ([_][2][]const u8{
        .{ "npm", "npm prefix with @anthropic-ai/claude-code, @openai/codex, and opencode-ai installed, and @earendil-works/pi-coding-agent in its pi/ prefix" },
    }) |entry| metrics_run.addArgs(&.{ "--var", b.fmt("{s}={s}", .{ entry[0], b.option([]const u8, b.fmt("metrics-{s}", .{entry[0]}), entry[1]) orelse "" }) });
    metrics_run.addArgs(&.{ "--var", b.fmt("frameworks={s}", .{frameworks_dir orelse ""}) });
    // `zig build frameworks` installs each framework the metrics compare into its own prefix.
    const frameworks_run = b.addRunArtifact(hostTool(b, "frameworks", "bench/frameworks/install.zig", &.{}));
    frameworks_run.addArg(frameworks_dir orelse "zig-out/frameworks");
    frameworks_run.addDirectoryArg(b.path("bench/frameworks"));
    frameworks_run.has_side_effects = true;
    b.step("frameworks", "Install the agent frameworks the metrics compare, into -Dmetrics-frameworks").dependOn(&frameworks_run.step);
    // It appends to $UPHILL_METRICS, which `uphill` sets, so it runs every time.
    metrics_run.has_side_effects = true;
    const metrics = b.step("metrics", "Measure harnesses for Uphill: speed, footprint, durability, robustness, and scale");
    metrics.dependOn(&metrics_run.step);
    // `check` compiles the metrics tools in the command line's mode, which takes seconds where
    // the ReleaseSafe SDK takes a minute. `metrics` builds them as measured.
    check.dependOn(&b.addExecutable(.{ .name = "metrics", .root_module = b.createModule(.{ .root_source_file = b.path("bench/metrics.zig"), .target = b.graph.host, .optimize = optimize }) }).step);
    check.dependOn(&b.addExecutable(.{ .name = "metrics-driver", .root_module = b.createModule(.{ .root_source_file = b.path("bench/metrics_driver.zig"), .target = b.graph.host, .optimize = optimize, .imports = &.{ .{ .name = "zeptos", .module = sdk }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } } }) }).step);
    test_step.dependOn(&b.addRunArtifact(toolTest(b, "bench/metrics.zig", optimize)).step);

    // Release assets in zig-out/release: zeptos for each shipped target, ReleaseSafe and stripped for
    // the baseline CPU as bench measures it, the wasm engine, and SHA256SUMS over them, which
    // tools/install.sh checks before it installs. Release builds each asset in its own job, since
    // four ReleaseSafe builds in one job took over 9 minutes.
    const release_step = b.step("release", "Build zeptos for Linux and macOS on x86_64 and arm64, the wasm engine, and SHA256SUMS");
    const release_assets = b.option([]const u8, "release-assets", "Build only these release assets, comma separated, from the zeptos triples and wasm (default all)");
    const release_files = b.addWriteFiles();
    for ([_][]const u8{ "x86_64-linux", "aarch64-linux", "x86_64-macos", "aarch64-macos" }) |triple| {
        if (!selected(release_assets, triple)) continue;
        var query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable;
        query.cpu_model = .baseline;
        _ = release_files.addCopyFile(zeptosFor(b, b.resolveTargetQuery(query), .ReleaseSafe, all).getEmittedBin(), b.fmt("zeptos-{s}", .{triple}));
    }
    if (selected(release_assets, "wasm")) _ = release_files.addCopyFile(wasm_opt_out, "zeptos.wasm");
    const release_sums = b.addRunArtifact(hostTool(b, "release", "tools/release.zig", &.{}));
    release_sums.addDirectoryArg(release_files.getDirectory());
    const sums = release_sums.addOutputFileArg("SHA256SUMS");
    release_step.dependOn(&b.addInstallDirectory(.{ .source_dir = release_files.getDirectory(), .install_dir = .{ .custom = "release" }, .install_subdir = "" }).step);
    release_step.dependOn(&b.addInstallFileWithDir(sums, .{ .custom = "release" }, "SHA256SUMS").step);
    test_step.dependOn(&b.addRunArtifact(toolTest(b, "tools/release.zig", optimize)).step);

    // Parsers of bytes from outside the process, each with a fuzz test against an independent
    // oracle. `zig build test` runs their corpora once; `zig build fuzz --fuzz=N` searches.
    const fuzz_step = b.step("fuzz", "Fuzz the parsers of untrusted bytes: zig build fuzz --fuzz[=N]");
    const fuzz_only = b.option([]const u8, "fuzz-only", "Fuzz only these parsers, comma separated, such as sse,schema");
    // One binary per fuzz test, since the fuzzer searches only the first fuzz test it meets in a
    // binary. Each builds from the cores' root, so a reducer reaches the framer.
    for ([_][]const u8{ "sse", "websocket", "anthropic_messages", "openai_responses", "openai_chat", "gemini_interactions", "remote", "digest", "retry", "json", "attachments", "codemode", "declaration" }) |name| {
        if (!selected(fuzz_only, name)) continue;
        const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = .ReleaseSafe }), .filters = &.{b.fmt("{s}.test.fuzz:", .{name})} });
        fuzz_step.dependOn(&b.addRunArtifact(t).step);
    }
    const details = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = .ReleaseSafe }), .filters = &.{"openai_chat.test.details fuzz:"} });
    if (selected(fuzz_only, "openai_chat_details")) fuzz_step.dependOn(&b.addRunArtifact(details).step);
    // The structured output checker reads the model's tool input, so it is fuzzed too.
    const schema_fuzz = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/schema.zig"), .target = target, .optimize = .ReleaseSafe }), .filters = &.{"schema.test.fuzz:"} });
    if (selected(fuzz_only, "schema")) fuzz_step.dependOn(&b.addRunArtifact(schema_fuzz).step);
    // A repository's rules and skills reach the loader with no person in between.
    const rules_fuzz = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/workspace/rules.zig"), .target = target, .optimize = .ReleaseSafe }), .filters = &.{"rules.test.fuzz:"} });
    if (selected(fuzz_only, "rules")) fuzz_step.dependOn(&b.addRunArtifact(rules_fuzz).step);
    // So do the images, PDFs, and notebooks that Read returns.
    const media_fuzz = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/workspace/media.zig"), .target = target, .optimize = .ReleaseSafe }), .filters = &.{"media.test.fuzz:"} });
    if (selected(fuzz_only, "media")) fuzz_step.dependOn(&b.addRunArtifact(media_fuzz).step);
    // The retry headers of a provider's response, in the host's test build.
    // LLVM writes the coverage that the fuzzer follows, which the Debug backend does not.
    if (selected(fuzz_only, "net")) fuzz_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = host_test_module, .filters = &.{"net.test.fuzz:"}, .use_llvm = true })).step);
    // The MCP client reads what a server sends, `mcp_result` frames a tool's result for a provider,
    // `apply_patch` and `tools` read what a model writes, and `voice` reads a voice model's events.
    // `test` runs the first two corpora here in the command line's mode, and the others with the
    // tests of their module.
    for ([_]struct { []const u8, []const u8, *std.Build.Step, std.builtin.OptimizeMode }{
        .{ "mcp", "src/mcp/client.zig", fuzz_step, .ReleaseSafe },
        .{ "mcp_result", "src/cells/mcp_result.zig", fuzz_step, .ReleaseSafe },
        .{ "apply_patch", "src/workspace/workspace.zig", fuzz_step, .ReleaseSafe },
        .{ "tools", "src/workspace/workspace.zig", fuzz_step, .ReleaseSafe },
        .{ "voice", "src/voice/conversation.zig", fuzz_step, .ReleaseSafe },
        .{ "mcp", "src/mcp/client.zig", test_step, optimize },
        .{ "mcp_result", "src/cells/mcp_result.zig", test_step, optimize },
    }) |entry| {
        const name, const root, const step, const mode = entry;
        if (step == fuzz_step and !selected(fuzz_only, name)) continue;
        const filter = if (std.mem.eql(u8, name, "apply_patch")) "apply_patch.test.fuzz:" else if (std.mem.eql(u8, name, "tools")) "memory_test.test.fuzz:" else "test.fuzz:";
        const pure = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = mode });
        const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = mode, .imports = &.{.{ .name = "core", .module = pure }} }), .filters = &.{filter} });
        step.dependOn(&b.addRunArtifact(t).step);
    }
    // `test` runs the same corpus in the command line's mode, which builds in seconds.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/workspace/rules.zig"), .target = target, .optimize = optimize }), .filters = &.{"rules.test.fuzz:"} })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/workspace/media.zig"), .target = target, .optimize = optimize }), .filters = &.{"media.test.fuzz:"} })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/schema.zig"), .target = target, .optimize = optimize }), .filters = &.{"schema.test.fuzz:"} })).step);

    // `spec`, `lab`, `mutate`, `mutants`, `-Dfull`, `coverage`, `bench`, and `fuzz` run as CI jobs
    // of their own (AGENTS.md, Commands).
    const verify = b.step("verify", "Compile everything and run the integration checks, in under 5 minutes");
    for ([_]*std.Build.Step{ check, test_step, tidy, trace, sim_step, wasm_step, workspace_wasm_step, tree_wasm_step, hand_wasm_step, hand_server_wasm_step, mcp_wasm_step, inbox_wasm_step, remote_wasm_step, voice_wasm_step, swift_step, replay, scenarios, recordings, providers_check, examples }) |s| verify.dependOn(s);

    // Line coverage of `src` under kcov (tools/coverage.zig): the unit tests, the SDK's tests,
    // replay, and the scenarios, each built with LLVM, and every `zeptos` and `zeptos-counted` they
    // spawn, through a stand-in that runs the program under kcov.
    const kcov = b.option([]const u8, "kcov", "kcov for the coverage step (default: kcov on PATH)") orelse "kcov";
    const coverage_dir = "zig-out/coverage";
    const coverage_tool = hostTool(b, "coverage", "tools/coverage.zig", &.{.{ .name = "options", .module = coverageOptions(b, kcov, coverage_dir, null).createModule() }});
    const cov: Coverage = .{ .b = b, .kcov = kcov, .dir = coverage_dir, .tool = coverage_tool, .clean = b.addRunArtifact(coverage_tool), .report = b.addRunArtifact(coverage_tool) };
    cov.clean.addArgs(&.{ "clean", coverage_dir });
    cov.clean.setCwd(b.path("."));
    cov.clean.has_side_effects = true;
    cov.report.addArgs(&.{ "report", kcov, coverage_dir });
    cov.report.addDirectoryArg(b.path("src"));
    cov.report.addArg(b.option([]const u8, "coverage-floor", "Fail coverage below this percent of lines (default 0)") orelse "0");
    cov.report.setCwd(b.path("."));
    cov.report.has_side_effects = true;
    b.step("coverage", "Line coverage of src under kcov, reported in zig-out/coverage/summary.md").dependOn(&cov.report.step);
    for ([_]struct { []const u8, *std.Build.Step.Compile }{
        .{ "core", b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = optimize }) }) },
        .{ "engine", engine_tests },
        .{ "abi", abi_tests },
        .{ "workspace", workspace_tests },
        .{ "tree", tree_tests },
        .{ "hand", hand_tests },
        .{ "inbox", inbox_tests },
        .{ "voice", voice_tests },
        .{ "host", host_tests },
        .{ "cli", cli_tests },
        .{ "chat", chat_tests },
    }) |entry| _ = cov.run(entry[0], entry[1]);
    // A process under kcov cannot run another under kcov, since one process has one tracer, and
    // kcov does not follow `exec`. So the SDK's tests and replay run twice: under kcov with the
    // programs they spawn as built, and as they are with each spawned program under kcov.
    const zeptos_wrap = cov.wrap(zeptos);
    const zeptos_counted_wrap = cov.wrap(zeptos_counted);
    const sdk_cov_options = b.addOptions();
    sdk_cov_options.addOptionPath("zeptos_mock", mock.getEmittedBin());
    sdk_cov_options.addOptionPath("zeptos", zeptos_wrap.getEmittedBin());
    sdk_cov_options.addOptionPathDirectory("fixtures", b.path("tests/fixtures"));
    sdk_cov_options.addOption([]const u8, "claude_code", "");
    _ = cov.run("sdk", sdk_tests);
    _ = cov.runAs("sdk-spawned", false, b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/sdk/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "host", .module = host }, .{ .name = "midnight", .module = midnight }, .{ .name = "zeptos", .module = sdk }, .{ .name = "options", .module = sdk_cov_options.createModule() }, .{ .name = "zeptos-sqlite3", .module = sqlite3 } },
    }) }));
    for ([_]bool{ false, true }) |spawned| {
        const r = if (spawned) cov.runAs("replay-spawned", false, replay_exe) else cov.run("replay", replay_exe);
        r.addArtifactArg(mock);
        r.addArtifactArg(if (spawned) zeptos_wrap else zeptos);
        r.addArtifactArg(if (spawned) zeptos_counted_wrap else zeptos_counted);
        r.addDirectoryArg(b.path("tests/fixtures"));
        r.addFileArg(b.path("tests/replay/cases.json"));
    }
    const scenarios_cov = cov.run("scenarios", scenarios_exe);
    scenarios_cov.addArtifactArg(mock);
    scenarios_cov.addDirectoryArg(b.path("tests"));
    scenarios_cov.addArtifactArg(zeptos);
    // Each simulation over its first `mutate_seeds` seeds, which reach each planted bug.
    for (sims, sim_exes) |sim, exe| cov.run(b.fmt("sim-{s}", .{sim.name}), exe).addArgs(&.{ "0", b.fmt("{d}", .{sim.mutate_seeds}) });

    // `I/N` keeps every Nth of the programs `check` compiles, from the Ith, so CI splits the
    // compile across jobs. Neighbors in the list share modules, so each part gets a spread.
    const check_shard = parseShard(b.option([]const u8, "check-shard", "Compile only part I of N of check's programs, as I/N (default 0/1)") orelse "0/1");
    var kept: usize = 0;
    for (check.dependencies.items, 0..) |dep, index| {
        if (index % check_shard.count != check_shard.index) continue;
        check.dependencies.items[kept] = dep;
        kept += 1;
    }
    std.debug.assert(kept > 0);
    check.dependencies.shrinkRetainingCapacity(kept);
}

/// The coverage step's paths and its first and last runs (tools/coverage.zig).
const Coverage = struct {
    b: *std.Build,
    kcov: []const u8,
    /// `zig-out/coverage`, from the repository root: `runs/<name>` per kcov run, then `merged`
    /// and `summary.md`.
    dir: []const u8,
    tool: *std.Build.Step.Compile,
    clean: *std.Build.Step.Run,
    report: *std.Build.Step.Run,

    /// `compile` built with LLVM, whose line tables kcov reads, and run under kcov after `clean`
    /// and before `report`. The caller adds the program's arguments.
    fn run(self: Coverage, name: []const u8, compile: *std.Build.Step.Compile) *std.Build.Step.Run {
        return self.runAs(name, true, llvmTwin(self.b, compile));
    }

    /// `compile` run through `tools/coverage.zig run`, which records a failure and goes on.
    fn runAs(self: Coverage, name: []const u8, traced: bool, compile: *std.Build.Step.Compile) *std.Build.Step.Run {
        const r = self.b.addRunArtifact(self.tool);
        r.addArgs(&.{ "run", name, if (traced) "kcov" else "plain" });
        r.addArtifactArg(compile);
        r.setCwd(self.b.path("."));
        r.has_side_effects = true;
        r.step.dependOn(&self.clean.step);
        self.report.step.dependOn(&r.step);
        return r;
    }

    /// A stand-in for `compile`, which tests spawn by path: it runs the LLVM build of the same
    /// program under kcov into a run directory of its own.
    fn wrap(self: Coverage, compile: *std.Build.Step.Compile) *std.Build.Step.Compile {
        const b = self.b;
        return hostTool(b, compile.name, "tools/coverage.zig", &.{.{ .name = "options", .module = coverageOptions(b, self.kcov, self.dir, llvmTwin(b, compile)).createModule() }});
    }
};

/// The options `tools/coverage.zig` reads: with `wrapped`, the program it stands in for.
fn coverageOptions(b: *std.Build, kcov: []const u8, dir: []const u8, wrapped: ?*std.Build.Step.Compile) *std.Build.Step.Options {
    const o = b.addOptions();
    if (wrapped) |w| o.addOptionPath("wrap", w.getEmittedBin()) else o.addOption([]const u8, "wrap", "");
    o.addOption([]const u8, "kcov", kcov);
    o.addOption([]const u8, "dir", dir);
    o.addOptionPathDirectory("src", b.path("src"));
    return o;
}

/// `compile` with the same module built by LLVM, for kcov.
fn llvmTwin(b: *std.Build, compile: *std.Build.Step.Compile) *std.Build.Step.Compile {
    return switch (compile.kind) {
        .@"test" => b.addTest(.{ .name = compile.name, .root_module = compile.root_module, .filters = compile.filters, .use_llvm = true }),
        else => b.addExecutable(.{ .name = compile.name, .root_module = compile.root_module, .use_llvm = true }),
    };
}

/// Gives `tree` the agent tree, in Zig or over the C library `library`.
fn serveTree(b: *std.Build, tree: *std.Build.Module, core: *std.Build.Module, library: ?std.Build.LazyPath) void {
    tree.root_source_file = b.path(if (library == null) "src/tree/tree.zig" else "bindings/zig/tree.zig");
    tree.addImport("core", core);
    _ = served(tree, library);
}

/// `zeptos` with its own module graph, for builds whose mode differs from the command line's.
fn zeptosFor(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, families: Families) *std.Build.Step.Compile {
    const core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = optimize });
    const cells = cellsModule(b, core, target, optimize);
    const engine = b.createModule(.{ .root_source_file = b.path("src/engine.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "families", .module = familiesModule(b, families) }, .{ .name = "cells", .module = cells } } });
    const workspace = b.createModule(.{ .root_source_file = b.path("src/workspace/workspace.zig"), .target = target, .optimize = optimize });
    const tree = b.createModule(.{ .root_source_file = b.path("src/tree/tree.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "core", .module = core }} });
    const hand = b.createModule(.{ .root_source_file = b.path("src/hand/server.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "cells", .module = cells } } });
    const mcp = b.createModule(.{ .root_source_file = b.path("src/mcp/client.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "core", .module = core }} });
    const host = b.createModule(.{ .root_source_file = b.path("src/host/host.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "engine", .module = engine }, .{ .name = "workspace", .module = workspace }, .{ .name = "tree", .module = tree }, .{ .name = "hand", .module = hand }, .{ .name = "mcp", .module = mcp } } });
    return zeptosWith(b, "zeptos", target, optimize, true, engine, host, zeptosSandbox(b, target, optimize, core, host), false, null);
}

/// The protocol families a build links: `anthropic` is Messages with the claude and plain
/// harnesses, `openai` is Responses with the codex harness, `chat` is Chat Completions with the
/// generic harness, and `gemini` is Interactions with the gemini harness.
const Families = struct { anthropic: bool, openai: bool, chat: bool, gemini: bool };

fn parseFamilies(b: *std.Build, list: []const u8) Families {
    var families: Families = .{ .anthropic = false, .openai = false, .chat = false, .gemini = false };
    var names = std.mem.tokenizeScalar(u8, list, ',');
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, "anthropic")) families.anthropic = true else if (std.mem.eql(u8, name, "openai")) families.openai = true else if (std.mem.eql(u8, name, "chat")) families.chat = true else if (std.mem.eql(u8, name, "gemini")) families.gemini = true else std.debug.panic("-Dfamilies: unknown family {s}", .{name});
    }
    if (!families.anthropic and !families.openai and !families.chat and !families.gemini) std.debug.panic("-Dfamilies names no family", .{});
    _ = b;
    return families;
}

fn familiesModule(b: *std.Build, families: Families) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "anthropic", families.anthropic);
    options.addOption(bool, "openai", families.openai);
    options.addOption(bool, "chat", families.chat);
    options.addOption(bool, "gemini", families.gemini);
    return options.createModule();
}

/// The families of a trace build, whose engine records each core step and whose SDK writes the
/// records to `dir` (`engine.trace_dir`).
fn tracedFamilies(b: *std.Build, families: Families, dir: []const u8) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "anthropic", families.anthropic);
    options.addOption(bool, "openai", families.openai);
    options.addOption(bool, "chat", families.chat);
    options.addOption(bool, "gemini", families.gemini);
    options.addOption(?[]const u8, "trace_dir", dir);
    return options.createModule();
}

/// The stack of every wasm32-freestanding module. The TypeScript suite peaks at 14 KB in the engine
/// and 17.7 KB in the others, and the stack comes first in memory, so an overflow traps. Zig's 1 MB
/// default made most of each module's initial memory, which JavaScriptCore counts toward a collection.
const wasm_stack_size = 256 << 10;

/// The engine with every protocol family, built for the machine a lab runs on, in Zig or over the C
/// library `library`.
fn labEngine(b: *std.Build, library: ?std.Build.LazyPath) *std.Build.Module {
    const host = b.graph.host;
    const core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = host, .optimize = .ReleaseSafe });
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/engine.zig" else "bindings/zig/engine.zig"),
        .target = host,
        .optimize = .ReleaseSafe,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "families", .module = familiesModule(b, .{ .anthropic = true, .openai = true, .chat = true, .gemini = true }) },
            .{ .name = "cells", .module = cellsModule(b, core, host, .ReleaseSafe) },
        },
    }), library);
}

/// The Code Mode cell loop (src/cells) over `core`.
fn cellsModule(b: *std.Build, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/cells/cells.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "core", .module = core }} });
}

/// The engine as a wasm32-freestanding module, with the size flags of AGENTS.md, Binary size, in
/// its own module graph, because the cores compile for wasm32 here, not for the host.
fn engineWasm(b: *std.Build, wasm_target: std.Build.ResolvedTarget, families: Families) *std.Build.Step.Compile {
    const wasm_core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    const wasm_engine = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .imports = &.{ .{ .name = "core", .module = wasm_core }, .{ .name = "families", .module = familiesModule(b, families) }, .{ .name = "cells", .module = cellsModule(b, wasm_core, wasm_target, .ReleaseSmall) } },
    });
    const wasm = b.addExecutable(.{
        .name = "zeptos",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/abi.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ .{ .name = "engine", .module = wasm_engine }, .{ .name = "wasm_heap", .module = b.createModule(.{ .root_source_file = b.path("src/wasm_heap.zig"), .target = wasm_target, .optimize = .ReleaseSmall }) } },
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.stack_size = wasm_stack_size;
    return wasm;
}

/// The Apple targets the Swift binding ships on, each with the slice name of its install
/// directory. The OS versions are the package's minimums in `bindings/swift/Package.swift`.
const swift_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "macos-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } } } },
    .{ .name = "ios-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .os_version_min = .{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } } } },
    .{ .name = "ios-arm64-simulator", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator, .os_version_min = .{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } } } },
};

/// The Swift binding's static library for `target` (src/swift.zig), ReleaseSafe as `zeptos` ships,
/// in its own module graph, because the cores compile for that target here.
fn swiftLibrary(b: *std.Build, target: std.Build.ResolvedTarget, families: Families) *std.Build.Step.Compile {
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const core = b.createModule(.{ .root_source_file = b.path("src/core/core.zig"), .target = target, .optimize = optimize });
    // The engine and the hand server share one cells module, since a file joins one module.
    const cells = cellsModule(b, core, target, optimize);
    const engine = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "families", .module = familiesModule(b, families) }, .{ .name = "cells", .module = cells } },
    });
    const heap: std.Build.Module.Import = .{ .name = "wasm_heap", .module = b.createModule(.{ .root_source_file = b.path("src/wasm_heap.zig"), .target = target, .optimize = optimize }) };
    const workspace_options = b.addOptions();
    workspace_options.addOption(bool, "counted_task_ids", false);
    // The inbox and the remote module share the log, since a file joins one module.
    const inbox_log = b.createModule(.{ .root_source_file = b.path("src/inbox/log.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "core", .module = core }} });
    const lib = b.addLibrary(.{
        .name = "zeptos",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/swift.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
            .imports = &.{
                .{ .name = "abi", .module = b.createModule(.{ .root_source_file = b.path("src/abi.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "engine", .module = engine }, heap } }) },
                .{ .name = "hand", .module = b.createModule(.{ .root_source_file = b.path("src/hand/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, heap } }) },
                .{ .name = "hand_server", .module = b.createModule(.{ .root_source_file = b.path("src/hand/server_wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "cells", .module = cells }, heap } }) },
                .{ .name = "inbox", .module = b.createModule(.{ .root_source_file = b.path("src/inbox/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "inbox_log", .module = inbox_log }, heap } }) },
                .{ .name = "remote", .module = b.createModule(.{ .root_source_file = b.path("src/remote/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "inbox", .module = inbox_log }, heap } }) },
                .{ .name = "mcp", .module = b.createModule(.{ .root_source_file = b.path("src/mcp/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, heap } }) },
                .{ .name = "voice", .module = b.createModule(.{ .root_source_file = b.path("src/voice/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{heap} }) },
                .{ .name = "tree", .module = b.createModule(.{ .root_source_file = b.path("src/tree/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, heap } }) },
                .{ .name = "workspace", .module = b.createModule(.{ .root_source_file = b.path("src/workspace/wasm.zig"), .target = target, .optimize = optimize, .imports = &.{ heap, .{ .name = "options", .module = workspace_options.createModule() } } }) },
            },
        }),
    });
    lib.bundle_compiler_rt = true;
    return lib;
}

/// The workspace tools as a wasm32-freestanding module (`src/workspace/wasm.zig`). With
/// `counted_task_ids` its task ids are counted, as `zeptos-counted`'s are.
fn workspaceWasm(b: *std.Build, target: std.Build.ResolvedTarget, heap: std.Build.Module.Import, counted_task_ids: bool) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(bool, "counted_task_ids", counted_task_ids);
    return b.addExecutable(.{
        .name = if (counted_task_ids) "zeptos-workspace-counted" else "zeptos-workspace",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/workspace/wasm.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .strip = true,
            .unwind_tables = .none,
            .imports = &.{ heap, .{ .name = "options", .module = options.createModule() } },
        }),
    });
}

/// `zeptos` on the given modules. With `counted_task_ids` its task ids are `b11111111`,
/// `b22222222`, and on (`Workspace.counted_task_ids` in `src/host/workspace.zig`), and every
/// agent that goes idle closes its engine (`Config.max_engines` of 0 in `src/host/tree.zig`),
/// which only replay and the TypeScript workspace test use.
fn zeptosWith(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool, engine: *std.Build.Module, host: *std.Build.Module, sandbox: *std.Build.Module, counted_task_ids: bool, library: ?std.Build.LazyPath) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(bool, "counted_task_ids", counted_task_ids);
    options.addOption(bool, "park_agents", counted_task_ids);
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            // Unwind tables serve only stack traces, which a stripped build disables.
            .unwind_tables = if (strip) .none else null,
            .imports = &.{
                .{ .name = "core", .module = engine.import_table.get("core").? },
                .{ .name = "engine", .module = engine },
                .{ .name = "host", .module = host },
                .{ .name = "options", .module = options.createModule() },
                .{ .name = "sandbox", .module = sandbox },
                .{ .name = "zeptos", .module = sdkFor(b, target, optimize, host, sandbox, library) },
            },
        }),
    });
}

/// The hand, in Zig or over the C library `library`, whose binding also holds the brain's side.
fn handModule(b: *std.Build, core: *std.Build.Module, cells: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, library: ?std.Build.LazyPath) *std.Build.Module {
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/hand/server.zig" else "bindings/zig/hand.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "cells", .module = cells } },
    }), library);
}

/// The voice, in Zig or over the C library `library`.
fn voiceModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, library: ?std.Build.LazyPath) *std.Build.Module {
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/voice/conversation.zig" else "bindings/zig/voice.zig"),
        .target = target,
        .optimize = optimize,
    }), library);
}

/// The Claude Code bridge, in Zig or over the C library `library`.
fn claudeCodeModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, library: ?std.Build.LazyPath) *std.Build.Module {
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/sdk/claude_code/bridge.zig" else "bindings/zig/claude_code.zig"),
        .target = target,
        .optimize = optimize,
    }), library);
}

/// The name that tools/library.sh has for `target`.
fn libraryTarget(target: std.Target) []const u8 {
    return switch (target.os.tag) {
        .macos => if (target.cpu.arch == .aarch64) "macos-arm64" else "macos-x86_64",
        else => if (target.cpu.arch == .aarch64) "aarch64-linux-gnu" else "x86_64-linux-gnu",
    };
}

/// A session's inbox and lease rows, in Zig or over the C library `library`.
fn inboxModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, library: ?std.Build.LazyPath) *std.Build.Module {
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/inbox/log.zig" else "bindings/zig/inbox.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    }), library);
}

/// A shared session's device and the store server's rules, in Zig or over the C library `library`.
fn remoteModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, inbox: *std.Build.Module, library: ?std.Build.LazyPath) *std.Build.Module {
    return served(b.createModule(.{
        .root_source_file = b.path(if (library == null) "src/remote/remote.zig" else "bindings/zig/remote.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "inbox", .module = inbox } },
    }), library);
}

/// Links `module` with the C library behind it, when it has one.
fn served(module: *std.Build.Module, library: ?std.Build.LazyPath) *std.Build.Module {
    if (library) |path| {
        module.addObjectFile(path);
        module.link_libc = true;
    }
    return module;
}

/// The SDK on `host`'s modules, for `zeptos serve`, whose brain is an SDK session.
fn sdkFor(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, host: *std.Build.Module, sandbox: *std.Build.Module, library: ?std.Build.LazyPath) *std.Build.Module {
    const core = host.import_table.get("core").?;
    const inbox = inboxModule(b, target, optimize, core, library);
    return b.createModule(.{
        .root_source_file = b.path("src/sdk/zeptos.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "engine", .module = host.import_table.get("engine").? },
            .{ .name = "host", .module = host },
            .{ .name = "inbox", .module = inbox },
            .{ .name = "remote", .module = remoteModule(b, target, optimize, core, inbox, library) },
            .{ .name = "voice", .module = voiceModule(b, target, optimize, library) },
            .{ .name = "claude_code", .module = claudeCodeModule(b, target, optimize, library) },
            .{ .name = "sandbox", .module = sandbox },
        },
    });
}

/// `tools/mock/main.zig` as `zeptos-mock`, or as `zeptos-sim`, which adds forward mode and the queue.
fn mockFor(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, strip: bool) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(bool, "sim", std.mem.eql(u8, name, "zeptos-sim"));
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mock/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "options", .module = options.createModule() }},
        }),
    });
}

/// The module after `wasm-opt -Oz` with debug and producer sections stripped (AGENTS.md, Binary
/// size). The features are those of Zig's baseline wasm32 CPU, lime1, so the optimizer emits no
/// instruction the unoptimized module could not contain. `wasm-opt` is pinned by
/// `tools/ci/install.sh`, and a missing one fails the step.
fn wasmOpt(b: *std.Build, wasm_opt: []const u8, module: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{
        wasm_opt,                   "-Oz",                               "--strip-debug",           "--strip-producers",
        "--enable-bulk-memory-opt", "--enable-call-indirect-overlong",   "--enable-extended-const", "--enable-multivalue",
        "--enable-mutable-globals", "--enable-nontrapping-float-to-int", "--enable-sign-ext",
    });
    run.addArtifactArg(module);
    run.addArg("-o");
    return run.addOutputFileArg(b.fmt("{s}.wasm", .{module.name}));
}

/// One packet's verdict table for `modelCheck`.
const Verdicts = struct {
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    java: []const u8,
    jar: ?[]const u8,
    /// The chapter's `tla` directory, from the repository root.
    dir: []const u8,
    /// The configs whose state graphs the packet's lab walks.
    labs: []const Lab,
    /// The module's TLA+ spec name, such as `Turn`.
    spec: []const u8,
    /// Whether `step` also checks the rows marked `deep`.
    full: bool,
    /// The configs `step` checks, comma separated, or null for every row.
    rows: ?[]const u8,
};

/// One step per row of the packet's `check.tsv` (`tools/tlc.zig --config`), so the build runner
/// model-checks every config beside the others. Returns the step that dumps each lab config's
/// graph to `/tmp/zeptos-graph-<config>.dot`, in the order of `labs`: the config's row, which then
/// runs TLC once for both, or a plain dump for a lab config without a row. The table is read
/// here, so a changed table configures the build again.
fn modelCheck(b: *std.Build, verdicts: Verdicts) []const *std.Build.Step {
    const table_path = b.fmt("{s}/check.tsv", .{verdicts.dir});
    b.dependOnFileContents(b.path(table_path));
    const path = b.root.joinString(b.allocator, table_path) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20)) catch |err| std.debug.panic("{s}: {t}", .{ table_path, err });
    const jar = verdicts.jar orelse "missing: pass -Dtla2tools= or set TLA2TOOLS_JAR";
    const dumps = b.allocator.alloc(?*std.Build.Step, verdicts.labs.len) catch @panic("OOM");
    @memset(dumps, null);
    var rows: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next();
        const config = fields.next() orelse std.debug.panic("{s}: a row without a config: {s}", .{ table_path, line });
        _ = fields.next();
        const deep = if (fields.next()) |mark| std.mem.eql(u8, mark, "deep") else false;
        const run = parallel(b.addRunArtifact(verdicts.exe));
        run.setName(b.fmt("tlc {s}", .{config}));
        run.addArgs(&.{ verdicts.java, jar, "--config", config });
        for (verdicts.labs, dumps) |lab, *dump| if (std.mem.eql(u8, lab.config, config)) {
            run.addArgs(&.{ "--dump", b.fmt("/tmp/zeptos-graph-{s}", .{config}) });
            dump.* = &run.step;
        };
        run.addArg(verdicts.dir);
        if ((verdicts.full or !deep) and selected(verdicts.rows, config)) verdicts.step.dependOn(&run.step);
        rows += 1;
    }
    std.debug.assert(rows > 0);
    const steps = b.allocator.alloc(*std.Build.Step, verdicts.labs.len) catch @panic("OOM");
    for (verdicts.labs, dumps, steps) |lab, row, *step| step.* = row orelse plain: {
        const dump = parallel(b.addSystemCommand(&.{ verdicts.java, "-XX:+UseParallelGC", "-cp", jar, "tlc2.TLC", "-workers", "1", "-cleanup", "-metadir", b.fmt("/tmp/zeptos-lab-{s}", .{lab.config}), "-dump", "dot,actionlabels", b.fmt("/tmp/zeptos-graph-{s}", .{lab.config}), "-config", b.fmt("{s}.cfg", .{lab.config}), b.fmt("{s}.tla", .{verdicts.spec}) }));
        dump.setName(b.fmt("tlc dump {s}", .{lab.config}));
        dump.setCwd(b.path(verdicts.dir));
        break :plain &dump.step;
    };
    return steps;
}

/// Whether `name` is in the comma-separated `list`, where no list selects every name.
fn selected(list: ?[]const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    var names = std.mem.tokenizeScalar(u8, list orelse return true, ',');
    while (names.next()) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

/// One table of planted bugs for `plantAll`: the check its mutants must fail, and the steps the
/// check needs first, such as the TLC dumps a lab walks.
const Planted = struct {
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    /// A `mutations.json`, from the repository root.
    table: []const u8,
    /// The table's name in step names, such as `turn` or `sim-tree`.
    name: []const u8,
    check: []const []const u8,
    after: []const *std.Build.Step,
    /// The peak RSS of the check, which runs every lab walk in turn.
    rss: u64 = 0,
    /// Whether the check itself must catch each bug that does not name why it cannot.
    strict: bool = false,
    shard: Shard,
};

/// `-Dmutate-shard` and `-Dsim-shard`: parts `index`, `index + count`, and so on.
const Shard = struct { index: u32, count: u32 };

fn parseShard(text: []const u8) Shard {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse std.debug.panic("shard {s}: expected I/N", .{text});
    const index = std.fmt.parseInt(u32, text[0..slash], 10) catch std.debug.panic("shard {s}: expected I/N", .{text});
    const count = std.fmt.parseInt(u32, text[slash + 1 ..], 10) catch std.debug.panic("shard {s}: expected I/N", .{text});
    if (count == 0 or index >= count) std.debug.panic("shard {s}: I must be below N", .{text});
    return .{ .index = index, .count = count };
}

/// The table's clean check and one step per mutation (`tools/mutate.zig`), so the build runner
/// runs every mutant beside the others. A mutant does not wait for the clean check: `mutate`
/// fails when either fails, so a caught mutant never passes on a check that fails unpatched. The table is read here, so a changed table
/// configures the build again.
fn plantAll(b: *std.Build, planted: Planted) void {
    std.debug.assert(planted.check.len > 0);
    b.dependOnFileContents(b.path(planted.table));
    const path = b.root.joinString(b.allocator, planted.table) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20)) catch |err| std.debug.panic("{s}: {t}", .{ planted.table, err });
    const Table = struct { code: []const struct { id: []const u8 } };
    const table = std.json.parseFromSliceLeaky(Table, b.allocator, text, .{ .ignore_unknown_fields = true }) catch |err| std.debug.panic("{s}: {t}", .{ planted.table, err });
    std.debug.assert(table.code.len > 0);

    const clean = parallel(b.addRunArtifact(planted.exe));
    clean.setName(b.fmt("mutate {s} unpatched", .{planted.name}));
    clean.setCwd(b.path("."));
    clean.addArgs(&.{ planted.table, "--clean" });
    clean.addArgs(planted.check);
    clean.step.max_rss = planted.rss;
    for (planted.after) |step| clean.step.dependOn(step);
    // The unpatched check counts as one bug after the last, so a shard of two splits it from
    // the spec rows of the first.
    if (table.code.len % planted.shard.count == planted.shard.index) planted.step.dependOn(&clean.step);
    for (table.code, 0..) |mutation, index| {
        if (index % planted.shard.count != planted.shard.index) continue;
        const run = parallel(b.addRunArtifact(planted.exe));
        run.setName(b.fmt("mutate {s} {s}", .{ planted.name, mutation.id }));
        run.setCwd(b.path("."));
        run.addArgs(&.{ planted.table, if (planted.strict) "--strict" else "--index", b.fmt("{d}", .{index}) });
        run.addArgs(planted.check);
        run.step.max_rss = planted.rss;
        for (planted.after) |step| run.step.dependOn(step);
        planted.step.dependOn(&run.step);
    }
}

/// `run` as a check that runs every time, beside other steps. A run step that inherits stdio
/// holds the build runner's stderr lock until its process exits (`lib/compiler/Maker/Step/Run.zig`
/// in Zig 0.17.1), so the checks in `verify` ran one at a time. This one pipes stderr, which the
/// runner prints when the step ends, and drops stdout.
fn parallel(run: *std.Build.Step.Run) *std.Build.Step.Run {
    run.has_side_effects = true;
    run.expectExitCode(0);
    return run;
}

/// The unit tests of a tool without imports, in `optimize`, where the tool itself builds
/// ReleaseSafe: the tests then build in seconds.
fn toolTest(b: *std.Build, root: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = b.graph.host, .optimize = optimize }) });
}

/// A tool that checks or drives others, built Debug for the host: it builds in seconds where
/// ReleaseSafe takes about 20 s, and none of them is CPU-bound.
fn devTool(b: *std.Build, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{ .root_source_file = b.path(root), .target = b.graph.host, .optimize = .Debug, .imports = imports }),
    });
}

fn hostTool(b: *std.Build, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = imports,
        }),
    });
}

fn capitalized(b: *std.Build, name: []const u8) []const u8 {
    const out = b.allocator.dupe(u8, name) catch @panic("out of memory");
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// The sandbox runtime of `zeptos`, on Zembed's default image, with its files, shell and Python.
fn zeptosSandbox(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, host: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/sdk/sandbox.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "host", .module = host }, .{ .name = "zembed", .module = zembedModule(b, target, optimize, .esnext) } } });
}

/// Preserve the SDK's web image independently of the CLI's default image.
fn zembedSdk(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return zembedModule(b, target, optimize, .web);
}

/// Zembed's Zig binding, which links the C library of its release for `target` and the image `lib`, or the one in
/// `-Dzembed-libraries`.
fn zembedModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, lib: enum { esnext, web }) *std.Build.Module {
    const package = if (zembed_libraries) |libraries|
        b.dependency("zembed", .{ .target = target, .optimize = optimize, .lib = lib, .libraries = libraries })
    else
        b.dependency("zembed", .{ .target = target, .optimize = optimize, .lib = lib });
    return package.module("sdk");
}

/// A directory with Zembed's C libraries, in place of those its release pins.
var zembed_libraries: ?std.Build.LazyPath = null;
