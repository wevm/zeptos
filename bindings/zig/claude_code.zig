//! The Claude Code bridge behind the C library's `zk_*`, with the names the SDK uses.
//! blood/capi/claude_code.c lists the results: a line of JSON, then the bytes for the process's
//! stdin, then those of the response.
const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The oldest Claude Code the bridge drives.
pub const min_version: Version = .{ .major = 2, .minor = 1, .patch = 302 };

/// Variables every process gets.
pub const env = [_][2][]const u8{
    .{ "CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1" },
    .{ "CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1" },
    .{ "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1" },
    .{ "CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK", "1" },
    .{ "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK", "1" },
    .{ "CLAUDE_CODE_ENTRYPOINT", "zeptos" },
    .{ "DISABLE_AUTO_COMPACT", "1" },
    .{ "DISABLE_TELEMETRY", "1" },
    .{ "ENABLE_TOOL_SEARCH", "false" },
    .{ "MAX_MCP_OUTPUT_TOKENS", "200000" },
};

/// Variables a process never inherits from the host.
pub const unset = [_][]const u8{
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_EFFORT_LEVEL",
    "CLAUDE_CODE_SIMPLE",
    "CLAUDECODE",
    "MCP_TOOL_TIMEOUT",
};

/// The flags of a probe, which sends only `initialize`.
pub const probe_args = [_][]const u8{
    "--output-format",
    "stream-json",
    "--verbose",
    "--input-format",
    "stream-json",
    "--tools=",
    "--setting-sources=",
    "--strict-mcp-config",
    "--no-session-persistence",
};

/// The probe's one line of input.
pub const probe_line = "{\"type\":\"control_request\",\"request_id\":\"zc-probe\"," ++
    "\"request\":{\"subtype\":\"initialize\"}}\n";

pub const Error = error{ OutOfMemory, InvalidRequest };

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// Reads `2.1.337` or `2.1.337 (Claude Code)`.
    pub fn parse(text: []const u8) ?Version {
        var parts = std.mem.tokenizeAny(u8, text, ". -+(");
        var numbers: [3]u32 = undefined;
        for (&numbers) |*number| {
            const part = parts.next() orelse return null;
            number.* = std.fmt.parseInt(u32, part, 10) catch return null;
        }
        return .{ .major = numbers[0], .minor = numbers[1], .patch = numbers[2] };
    }

    pub fn atLeast(v: Version, min: Version) bool {
        if (v.major != min.major) return v.major > min.major;
        if (v.minor != min.minor) return v.minor > min.minor;
        return v.patch >= min.patch;
    }
};

/// What a running process's response reports to its host.
pub const Event = enum {
    /// Nothing the host waits on changed.
    none,
    /// The response opened: return its head, status 200, and start its body.
    head,
    /// The response ended: its body has no more bytes after what was written.
    end,
    /// The response failed before it opened: return `Bridge.failure` as its head and body.
    failed,
};

/// A failed response: the bridge's, or the host's own, which sets a `message` and no `body`.
pub const Failure = struct {
    status: u16 = 0,
    message: []const u8 = "",
    /// The error body, which stays until the bridge's next call.
    body: []const u8 = "",
    /// When the provider asked to wait, in Unix seconds.
    resets_at: ?i64 = null,

    /// Writes the error body the Messages API sends.
    pub fn writeBody(f: Failure, w: *Writer) Writer.Error!void {
        if (f.body.len > 0) return w.writeAll(f.body);
        try w.print(
            "{{\"type\":\"error\",\"error\":{{\"type\":\"api_error\",\"message\":{f}}}}}",
            .{json.fmt(f.message, .{})},
        );
    }
};

/// What the host does before writing `request`'s lines.
pub const Plan = struct {
    /// Stop the running process first.
    stop: bool = false,
    /// Start a process with these arguments after the program's name. They stay until the bridge's
    /// next call.
    start: ?[]const []const u8 = null,
};

const Handle = opaque {};
const Result = opaque {};

extern fn zk_new() ?*Handle;
extern fn zk_delete(bridge: ?*Handle) void;
extern fn zk_request(
    bridge: ?*Handle,
    body: [*]const u8,
    len: u32,
    fresh: *const [2][36]u8,
) ?*Result;
extern fn zk_line(bridge: ?*Handle, line: [*]const u8, len: u32) ?*Result;
extern fn zk_exited(bridge: ?*Handle) ?*Result;
extern fn zk_close(bridge: ?*Handle) ?*Result;
extern fn zk_probe(line: [*]const u8, len: u32) ?*Result;
extern fn zk_result_ptr(result: *const Result) [*]const u8;
extern fn zk_result_len(result: *const Result) u32;
extern fn zk_result_free(result: *Result) void;

/// The JSON line of a result.
const Head = struct {
    event: Event = .none,
    failure: ?struct { status: u16, body: []const u8, resetsAt: ?i64 } = null,
    start: ?[]const []const u8 = null,
    /// The bytes after the line that go to stdin.
    stdin: usize,
    stop: bool = false,
};

const StepError = Error || Writer.Error;

/// One session's bridge. A library out of memory leaves no handle, and each call then reports it.
pub const Bridge = struct {
    gpa: Allocator,
    handle: ?*Handle,
    /// The line of the last result.
    head: ?json.Parsed(Head) = null,
    phase: enum { stopped, running } = .stopped,
    response: struct { open: bool = false } = .{},
    failure: Failure = .{},

    pub fn init(gpa: Allocator) Bridge {
        return .{ .gpa = gpa, .handle = zk_new() };
    }

    pub fn deinit(b: *Bridge) void {
        zk_delete(b.handle);
        if (b.head) |head| head.deinit();
        b.* = undefined;
    }

    /// Takes one Messages request, opens its response, and writes the lines for stdin. `fresh`
    /// holds two new UUIDs. A response that is not open failed with `failure`.
    pub fn request(
        b: *Bridge,
        _: Allocator,
        body: []const u8,
        fresh: [2][36]u8,
        stdin: *Writer,
    ) StepError!Plan {
        const result = zk_request(b.handle, body.ptr, @intCast(body.len), &fresh);
        const head = try b.take(result, stdin, null);
        b.response.open = head.failure == null;
        if (b.response.open) b.phase = .running;
        return .{ .stop = head.stop, .start = head.start };
    }

    /// Takes one line the process wrote. Writes control answers to `stdin` and the response's
    /// events to `sse`.
    pub fn line(
        b: *Bridge,
        _: Allocator,
        bytes: []const u8,
        stdin: *Writer,
        sse: *Writer,
    ) StepError!Event {
        const result = zk_line(b.handle, bytes.ptr, @intCast(bytes.len));
        const head = try b.take(result, stdin, sse);
        if (head.event == .failed) b.response.open = false;
        return head.event;
    }

    /// The process exited, which fails or ends an open response.
    pub fn exited(b: *Bridge, sse: *Writer) StepError!Event {
        const head = try b.take(zk_exited(b.handle), null, sse);
        b.phase = .stopped;
        if (head.event == .failed) b.response.open = false;
        return head.event;
    }

    /// The engine closed the response. One that had not ended interrupts the turn.
    pub fn close(b: *Bridge, stdin: *Writer) StepError!void {
        const result = zk_close(b.handle) orelse return error.OutOfMemory;
        defer zk_result_free(result);
        b.response.open = false;
        try stdin.writeAll(textOf(result));
    }

    /// Reads the line of `result`, writes the bytes after it out, and frees it.
    fn take(b: *Bridge, from: ?*Result, stdin: ?*Writer, sse: ?*Writer) StepError!Head {
        const result = from orelse return error.OutOfMemory;
        defer zk_result_free(result);
        const first, const rest = std.mem.cutScalar(u8, textOf(result), '\n').?;
        const parsed = json.parseFromSlice(Head, b.gpa, first, .{
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        if (b.head) |last| last.deinit();
        b.head = parsed;
        const head = parsed.value;
        b.failure = if (head.failure) |f| .{
            .status = f.status,
            .body = f.body,
            .resets_at = f.resetsAt,
        } else .{};
        if (stdin) |w| try w.writeAll(rest[0..head.stdin]);
        if (sse) |w| try w.writeAll(rest[head.stdin..]);
        return head;
    }
};

/// What a probe read.
pub const Status = struct {
    version: ?[]const u8 = null,
    signed_in: bool = false,
    email: ?[]const u8 = null,
    subscription: ?[]const u8 = null,
};

/// Reads one line of a probe's output. Returns the status, in `arena`, once the `initialize`
/// answer arrives.
pub fn readProbe(arena: Allocator, bytes: []const u8) ?Status {
    const result = zk_probe(bytes.ptr, @intCast(bytes.len)) orelse return null;
    defer zk_result_free(result);
    const Wire = struct {
        version: ?[]const u8,
        signedIn: bool,
        email: ?[]const u8,
        subscription: ?[]const u8,
    };
    const status = json.parseFromSliceLeaky(?Wire, arena, textOf(result), .{
        .allocate = .alloc_always,
    }) catch return null;
    const s = status orelse return null;
    return .{
        .version = s.version,
        .signed_in = s.signedIn,
        .email = s.email,
        .subscription = s.subscription,
    };
}

fn textOf(result: *const Result) []const u8 {
    return zk_result_ptr(result)[0..zk_result_len(result)];
}
