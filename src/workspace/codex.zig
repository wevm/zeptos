//! The codex harness's catalog over the host filesystem interface in `fs.zig`: `apply_patch`
//! as a freeform call, `exec_command` with an `apply_patch` heredoc taken out of it, and the
//! `unsupported call` text for every other name. This layer does no I/O. A host runs the command
//! `prepare` plans, under `bash -c`, and `finish` writes the result text. The native host
//! (`src/host/workspace.zig`) and JavaScript hosts (through `wasm.zig`) share it.
//!
//! What it serves:
//! - `apply_patch` as a freeform call that answers the summary alone or the verification error.
//! - `exec_command` with its heredoc taken out, its response text, and its output limit.
//! - The output cut in the middle, and the token budget of a known and an unknown model.
//!
//! Design choices:
//! - The command runs to its end under `bash -c` with stderr merged into stdout, in the
//!   workspace's environment, with no PTY. No process outlives its call, so `write_stdin`,
//!   `job_wait`, `job_kill`, `job_start`, and `view_image` answer `unsupported call`.
//! - `shell`, `login`, and `tty` are not read. Output past a 1 MiB capture is cut as any other,
//!   and an unknown model gets no byte budget of its own.
//! - Arguments that are not an object with a string `cmd` fail with zeptos's text.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const fs = @import("fs.zig");
const apply_patch = @import("apply_patch.zig");
const resolve = @import("paths.zig").resolve;

pub const Result = @import("workspace.zig").Workspace.Result;

/// A command for the host to run with `bash -c script` in `workdir`. `summary` is what an
/// `apply_patch` heredoc in front of it printed, and goes before the command's output.
pub const Command = struct {
    script: []const u8,
    workdir: []const u8,
    summary: []const u8,
    max_output_tokens: u64,

    /// Frees nothing, since the arena holds the slices. A command of the C library holds more
    /// (`bindings/zig/workspace.zig`).
    pub fn deinit(_: Command) void {}
};

pub const Prepared = union(enum) {
    /// The call's result, text owned by the caller, free with gpa.
    reply: Result,
    /// A command to run, its slices in the arena given to `prepare`.
    command: Command,
};

/// Plans one call of the catalog in `root`, an absolute path. `input` is the call's arguments as
/// JSON text. Never returns a Zig error but OutOfMemory.
pub fn prepare(
    gpa: Allocator,
    arena: Allocator,
    files: fs.Fs,
    root: []const u8,
    name: []const u8,
    input: []const u8,
) error{OutOfMemory}!Prepared {
    if (std.mem.eql(u8, name, "apply_patch")) {
        // A known model's freeform `apply_patch` sends the patch as a JSON string. A Code Mode
        // cell's nested call may send `{ input }` instead, and anything else is refused.
        // The patch applies in the root.
        const patch = try patchInput(
            arena,
            input,
        ) orelse return .{
            .reply = .{
                .text = try gpa.dupe(
                    u8,
                    "nested freeform tool apply_patch requires a string argument or { input }",
                ),
                .is_error = true,
            },
        };
        return .{ .reply = switch (try apply_patch.apply(arena, files, patch, root)) {
            .ok => |text| .{ .text = try gpa.dupe(u8, text), .is_error = false },
            .failed => |text| .{
                .text = try gpa.print("apply_patch verification failed: {s}", .{text}),
                .is_error = true,
            },
        } };
    }
    if (!std.mem.eql(u8, name, "exec_command")) return .{
        .reply = .{ .text = try gpa.print("unsupported call: {s}", .{name}), .is_error = true },
    };
    const arguments = try parse(
        ExecArguments,
        arena,
        input,
    ) orelse return .{
        .reply = .{
            .text = try gpa.dupe(u8, "exec_command arguments must be an object with a string cmd"),
            .is_error = true,
        },
    };
    var cmd = arguments.cmd.value;
    const base = try resolve(arena, root, if (arguments.workdir) |w| w.value else "");
    var workdir = base;
    var summary: []const u8 = "";
    if (try apply_patch.heredoc(arena, cmd)) |parsed| {
        const patch = switch (parsed) {
            .patch => |p| p,
            .refused => |text| return .{
                .reply = .{ .text = try gpa.dupe(u8, text), .is_error = true },
            },
        };
        const directory = try resolve(arena, base, patch.cd orelse "");
        summary = switch (try apply_patch.apply(arena, files, patch.patch, directory)) {
            .ok => |text| text,
            .failed => |text| return .{
                .reply = .{
                    .text = try gpa.print("apply_patch verification failed: {s}", .{text}),
                    .is_error = true,
                },
            },
        };
        if (patch.rest.len == 0) return .{
            .reply = .{
                .text = try gpa.print(
                    "Wall time: 0.0000 seconds\nOutput:\nExit code: 0\nWall time: 0 " ++
                        "seconds\nOutput:\n{s}",
                    .{summary},
                ),
                .is_error = false,
            },
        };
        if (patch.cd != null) workdir = directory;
        cmd = patch.rest;
    }
    const script = try std.mem.concat(arena, u8, &.{ "exec 2>&1\n", cmd });
    assert(std.mem.endsWith(u8, script, cmd));
    // A heredoc's summary goes before a command only when that command remains.
    if (summary.len != 0) assert(cmd.len != 0);
    return .{ .command = .{
        .script = script,
        .workdir = workdir,
        .summary = summary,
        .max_output_tokens = if (arguments.max_output_tokens) |m| m.value else 10_000,
    } };
}

// The arguments parse with field types that read only strings and plain decimal digits, as
// `core.json.String` and `core.json.Uint` do, so `std.json` links no float parser into a build
// that serves only the codex harness. This layer may not import `core`.
const ExecArguments = struct { cmd: Text, workdir: ?Text = null, max_output_tokens: ?Count = null };

/// A JSON string.
const Text = struct {
    value: []const u8,

    pub fn jsonParse(
        gpa: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Text {
        return switch (try source.nextAllocMax(gpa, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |slice| .{ .value = slice },
            else => error.UnexpectedToken,
        };
    }
};

/// A whole JSON number that fits a u64, in plain decimal digits. A fraction of zeros is allowed,
/// since the schema's type is `number` and Grok models write 200 as `200.0`.
const Count = struct {
    value: u64,

    pub fn jsonParse(
        gpa: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Count {
        const digits = switch (try source.nextAllocMax(
            gpa,
            .alloc_always,
            options.max_value_len.?,
        )) {
            inline .number, .allocated_number => |slice| slice,
            else => return error.UnexpectedToken,
        };
        var value: u64 = 0;
        const whole = std.mem.indexOfScalar(u8, digits, '.') orelse digits.len;
        for (digits[@min(whole + 1, digits.len)..]) |c| if (c != '0') return error.InvalidNumber;
        for (digits[0..whole]) |c| {
            if (c < '0' or c > '9') return error.InvalidNumber;
            value = try std.math.add(u64, try std.math.mul(u64, value, 10), c - '0');
        }
        return .{ .value = value };
    }
};

/// The patch in an `apply_patch` call's `input`: a JSON string, or an object whose one key is
/// `input`, a string. Null for any other input, such as an object with `patch` or a second key.
fn patchInput(arena: Allocator, input: []const u8) error{OutOfMemory}!?[]const u8 {
    if (try parse(Text, arena, input)) |text| return text.value;
    const object = std.json.parseFromSliceLeaky(
        struct { input: Text },
        arena,
        input,
        .{ .duplicate_field_behavior = .use_last },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return object.input.value;
}

/// `input` parsed as `T`, unknown keys skipped and a repeated key's last value kept, or null
/// when it does not parse.
fn parse(comptime T: type, arena: Allocator, input: []const u8) error{OutOfMemory}!?T {
    return std.json.parseFromSliceLeaky(
        T,
        arena,
        input,
        .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The result of a command the host ran: `shell_response_text` with `output`, what the command
/// printed, as UTF-8, cut in the middle to `max_output_tokens` or `token_budget` tokens,
/// whichever is less, at four bytes a token. `code` is the exit code, or 128 plus the signal. `elapsed_ns` is
/// the wall time and `chunk` three random bytes for the chunk id. For an unknown
/// `model`, a request of at least `token_budget` cuts to it and counts the characters cut.
pub fn finish(
    gpa: Allocator,
    command: Command,
    output: []const u8,
    code: u32,
    elapsed_ns: u64,
    chunk: [3]u8,
    model: []const u8,
    token_budget: u64,
) error{OutOfMemory}!Result {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Codex CLI reads the output with `String::from_utf8_lossy`, so a result is always UTF-8 and
    // each invalid sequence reads as U+FFFD before anything is counted or cut.
    const text = if (std.unicode.utf8ValidateSlice(output))
        output
    else
        try arena.print("{f}", .{std.unicode.fmtUtf8(output)});
    assert(std.unicode.utf8ValidateSlice(text));
    // `{:.4}` of the seconds, from whole tenths of a millisecond, so no float formatter is
    // linked. A time exactly halfway rounds up here and to even in Rust.
    const tenths_ms = (elapsed_ns + 50_000) / 100_000;
    const chars = customModel(model) and command.max_output_tokens >= token_budget;
    const limit = std.math.mul(
        u64,
        @min(command.max_output_tokens, token_budget),
        4,
    ) catch std.math.maxInt(u64);
    const shown = try std.mem.concat(
        arena,
        u8,
        &.{ command.summary, try cutMiddle(arena, text, limit, chars) },
    );
    // `approx_token_count` of the command's own output: four bytes a token, rounded up.
    const tokens = (text.len + 3) / 4;
    assert(shown.len >= command.summary.len);
    assert(std.mem.startsWith(u8, shown, command.summary));
    return .{
        .text = try gpa.print(
            "Chunk ID: {x}\nWall time: {d}.{d:0>4} seconds\nProcess exited with code " ++
                "{d}\nOriginal token count: {d}\nOutput:\n{s}",
            .{ &chunk, tenths_ms / 10_000, tenths_ms % 10_000, code, tokens, shown },
        ),
        .is_error = false,
    };
}

/// The call's `output_token_budget` when the host does not get one: unbounded for a known
/// model, and 2,500 for another.
pub fn budget(model: []const u8) u64 {
    return if (customModel(model)) 2_500 else std.math.maxInt(u64);
}

/// `output` itself when it fits in `limit` bytes, else the truncated form: a warning with the
/// original token count and line count, then the head and tail halves of `limit` around the
/// count of tokens cut, on UTF-8 boundaries.
fn cutMiddle(
    arena: Allocator,
    output: []const u8,
    limit: u64,
    chars: bool,
) error{OutOfMemory}![]const u8 {
    if (output.len <= limit) return output;
    const continuation = struct {
        fn at(text: []const u8, i: u64) bool {
            return i < text.len and text[@intCast(i)] & 0xC0 == 0x80;
        }
    }.at;
    // Every index stays below `output.len`, so each one fits the slice's index type.
    const left = limit / 2;
    var head: u64 = left;
    while (head > 0 and continuation(output, head)) head -= 1;
    var tail: u64 = output.len - (limit - left);
    while (continuation(output, tail)) tail += 1;
    tail = @max(tail, head);
    assert(head <= left);
    assert(tail <= output.len);
    // `lines().count()`: a last line without a newline counts too.
    const lines = std.mem.count(u8, output, "\n") + @intFromBool(output[output.len - 1] != '\n');
    var cut: u64 = 0;
    if (chars) {
        const between = output[@intCast(head)..@intCast(tail)];
        for (between) |byte| cut += @intFromBool(byte & 0xC0 != 0x80);
    } else cut = (output.len - limit + 3) / 4;
    return arena.print(
        "Warning: truncated output (original token count: {d})\nTotal output lines: " ++
            "{d}\n\n{s}\u{2026}{d} {s} truncated\u{2026}{s}",
        .{
            (output.len + 3) / 4,
            lines,
            output[0..@intCast(head)],
            cut,
            if (chars) "chars" else "tokens",
            output[@intCast(tail)..],
        },
    );
}

/// A model the codex harness does not know, whose tool output is cut by bytes. An empty name
/// is the default model, which is known.
fn customModel(model: []const u8) bool {
    if (model.len == 0) return false;
    const known = [_][]const u8{
        "gpt-6.2-sol",
        "sol",
        "gpt-6.2-astra",
        "astra",
        "gpt-6.1-sol",
        "gpt-6.1-terra",
        "terra",
        "gpt-6-luna",
        "luna",
        "gpt-6-astra",
        "@cf/zai-org/glm-5.3",
        "glm-5.3",
        "glm53",
        "kimi-k3",
        "kimi",
        "mimo-v2.6-pro",
        "mimo",
        "deepseek-flash",
        "deepseek-v4-pro",
        "gpt-daybreak-blue-latest",
        "daybreak-blue",
    };
    for (known) |k| if (std.mem.eql(u8, k, model)) return false;
    return true;
}
