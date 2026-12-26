//! The result of one Code Mode `exec` call, written from a cell's output and its nested calls:
//! a status header, then the cell's text items, a failure's script error, or, for a cell that
//! printed nothing, a summary of its nested calls.
//!
//! The rules, named by the function that applies each:
//! - `text`: a text item joins the text item before it with a newline.
//! - `returnedCall`: each returned call counts, a failed one counts as failed, its status line
//!   names its exit code, "returned", or "failed" and its duration, and the latest call's output
//!   is kept, its last 16 KiB.
//! - `finish`: a cell that printed nothing and had calls return gets "The script printed
//!   nothing." and the summary. A failure adds "Script error:\n" and the message as its own item.
//! - `write`: the header `{status}\nWall time {s} seconds\nOutput:\n`, alone as a string when
//!   there is no item, else as the first `input_text` item.
//!
//! - `yield`: a yield's header names the cell, and a yield that printed nothing lists the calls
//!   that returned since the last yield and those still running, each with how long it ran. The
//!   buffered items start over after each yield, and an end after a yield says "since the last
//!   yield" (`silent_since_yield`).
//! - `appendAbandoned`: calls still running when the cell completed, failed, or was terminated
//!   are counted by name, in name order.
//! - `failure`: a call refused before any cell ran, such as a `wait` on a cell that does not
//!   live, is one string with the header and its message.
//!
//! Wall times and how long a call ran are milliseconds the engine takes from the host's clock
//! (`specs/007-cells`), formatted here. A nested call's value and duration come from its direct
//! catalog text (`structured`): an `exec_command` or `write_stdin` call's duration is its
//! process's wall time, and any other call's is 0.0 s, since only a process reports one. The codex
//! harness has no running output for a call (`running_output` is the Claude harness's Bash
//! only), so none is listed. Notifications and the output budget are not served. Pure: it
//! allocates from the caller's allocator only.
const std = @import("std");
const attachments = @import("attachments.zig");
const json = @import("json.zig");
const claude = @import("harness/claude.zig");

/// The tail of a call's output that the summary keeps.
const tail_bytes = 16 * 1024;

/// The most bytes of text and image items an observation buffers between two observers. A cell
/// that prints more loses the rest, and its observer reads `truncatedText` with the count. The
/// cap and its text are zeptos's own, not Codex CLI's.
pub const max_output_bytes: u64 = 1 << 20;

pub const Observation = struct {
    /// The output items' texts, in order. `joins` is false once an item that a text item may
    /// not join, the error or the summary, is last.
    items: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// The indices of image items in `items`, whose text is the detail, a newline, and the
    /// data URL.
    images: std.ArrayList(u32) = .empty,
    joins: bool = false,
    returned: u64 = 0,
    failed: u64 = 0,
    statuses: std.ArrayList(u8) = .empty,
    latest_name: std.ArrayList(u8) = .empty,
    latest: std.ArrayList(u8) = .empty,
    /// The cell yielded before, so an end that printed nothing says "since the last yield".
    yielded: bool = false,
    /// The output items' block type: `input_text` in a Responses `custom_tool_call_output`, and
    /// `text` in a Messages `tool_result`.
    item_type: []const u8 = "input_text",
    /// Bytes of the items buffered since the last observer, at most `max_output_bytes`.
    bytes: u64 = 0,
    /// Bytes of items the cap dropped since the last observer.
    dropped: u64 = 0,

    pub fn deinit(o: *Observation, gpa: std.mem.Allocator) void {
        for (o.items.items) |*item| item.deinit(gpa);
        o.items.deinit(gpa);
        o.images.deinit(gpa);
        o.statuses.deinit(gpa);
        o.latest_name.deinit(gpa);
        o.latest.deinit(gpa);
        o.* = undefined;
    }

    /// A `text(value)` item of the cell.
    pub fn text(
        o: *Observation,
        gpa: std.mem.Allocator,
        value: []const u8,
    ) error{OutOfMemory}!void {
        if (!o.fits(value.len + 1)) return;
        if (o.joins) {
            std.debug.assert(o.items.items.len > 0);
            const last = &o.items.items[o.items.items.len - 1];
            try last.append(gpa, '\n');
            return last.appendSlice(gpa, value);
        }
        try o.push(gpa, value);
        o.joins = true;
        std.debug.assert(o.items.items.len > 0);
    }

    /// An `image(value)` item of the cell: a data URL and its detail. A text item after it
    /// starts a new item.
    pub fn image(
        o: *Observation,
        gpa: std.mem.Allocator,
        url: []const u8,
        detail: []const u8,
    ) error{OutOfMemory}!void {
        if (!o.fits(url.len + detail.len + 1)) return;
        try o.images.ensureUnusedCapacity(gpa, 1);
        var item: std.ArrayList(u8) = .empty;
        errdefer item.deinit(gpa);
        try item.print(gpa, "{s}\n{s}", .{ detail, url });
        try o.items.append(gpa, item);
        // Each item holds an allocation, so memory runs out long before 2^32 items.
        std.debug.assert(o.items.items.len <= std.math.maxInt(u32));
        o.images.appendAssumeCapacity(@intCast(o.items.items.len - 1));
        o.joins = false;
        std.debug.assert(o.images.items.len <= o.items.items.len);
    }

    /// A nested call that returned: `seconds` is its duration as the host formatted it with one
    /// decimal, and `output` its result as the direct catalog's text.
    pub fn returnedCall(
        o: *Observation,
        gpa: std.mem.Allocator,
        name: []const u8,
        success: bool,
        exit_code: ?i64,
        duration: []const u8,
        output: []const u8,
    ) error{OutOfMemory}!void {
        std.debug.assert(o.failed <= o.returned);
        o.returned += 1;
        o.failed += @intFromBool(!success);
        std.debug.assert(o.failed <= o.returned);
        if (o.statuses.items.len > 0) try o.statuses.append(gpa, '\n');
        try o.statuses.print(gpa, "- {s} ", .{name});
        if (exit_code) |code| try o.statuses.print(
            gpa,
            "exit code {d}",
            .{code},
        ) else try o.statuses.appendSlice(gpa, if (success) "returned" else "failed");
        try o.statuses.print(gpa, " after {s} s", .{duration});
        o.latest_name.clearRetainingCapacity();
        try o.latest_name.appendSlice(gpa, name);
        o.latest.clearRetainingCapacity();
        try appendTail(gpa, &o.latest, output);
    }

    /// The output value of the call that takes the cell's end, a JSON string or array, into
    /// `out`. `wall` is the call's wall time with one decimal, and `abandoned` the names of the
    /// nested calls still running.
    pub fn finish(
        o: *Observation,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        end: End,
        wall: []const u8,
        abandoned: []const []const u8,
    ) error{OutOfMemory}!void {
        std.debug.assert(wall.len > 0);
        std.debug.assert(o.failed <= o.returned);
        var tail: std.ArrayList(u8) = .empty;
        defer tail.deinit(gpa);
        try appendAbandoned(gpa, &tail, abandoned, switch (end) {
            .completed => "the script ended without awaiting them",
            .failed => "the script failed",
            .terminated => "the script was terminated",
        }, switch (end) {
            .completed => "Await each call whose result or effect you need.",
            .failed => "A rejected call fails the script once it is awaited, Promise.all " ++
                "included, so use Promise.allSettled or a try/catch around each call to let the " ++
                "others finish.",
            .terminated => "Check what each one did before you call it again.",
        });
        switch (end) {
            .failed => |message| {
                var item: std.ArrayList(u8) = .empty;
                errdefer item.deinit(gpa);
                try item.print(gpa, "Script error:\n{s}{s}", .{ message, tail.items });
                try o.items.append(gpa, item);
            },
            .completed => {
                if (o.items.items.len == 0 and o.returned > 0) {
                    var item: std.ArrayList(u8) = .empty;
                    errdefer item.deinit(gpa);
                    try item.appendSlice(
                        gpa,
                        if (o.yielded) silent_since_yield else "The script printed nothing.",
                    );
                    try o.summary(gpa, &item, if (o.yielded) " since then" else "");
                    try o.items.append(gpa, item);
                }
                if (tail.items.len > 0) try o.push(gpa, std.mem.trimStart(u8, tail.items, "\n"));
            },
            .terminated => if (tail.items.len > 0) try o.push(
                gpa,
                std.mem.trimStart(u8, tail.items, "\n"),
            ),
        }
        o.joins = false;
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        try header.print(gpa, "{s}\nWall time {s} seconds\nOutput:\n", .{ switch (end) {
            .completed => "Script completed",
            .failed => "Script failed",
            .terminated => "Script terminated",
        }, wall });
        try o.write(gpa, out, header.items);
    }

    /// The running status of cell `id` for its observer, into `out`, and the buffered items start
    /// over. `running` lists the nested calls still running and `now_ms` the yield's time.
    pub fn yield(
        o: *Observation,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        id: u32,
        wall: []const u8,
        running: []const Running,
        now_ms: u64,
    ) error{OutOfMemory}!void {
        std.debug.assert(wall.len > 0);
        std.debug.assert(o.failed <= o.returned);
        if (o.items.items.len == 0 and (o.returned > 0 or running.len > 0)) {
            var item: std.ArrayList(u8) = .empty;
            errdefer item.deinit(gpa);
            try item.appendSlice(gpa, silent_since_yield);
            try o.summary(gpa, &item, " since then");
            if (running.len > 0) try item.appendSlice(gpa, "\nNested calls still running:");
            for (running) |call| {
                try item.print(gpa, "\n- {s}", .{call.name});
                if (call.description) |description| try item.print(gpa, " ({s})", .{description});
                var buffer: [24]u8 = undefined;
                try item.print(
                    gpa,
                    ", running for {s} s",
                    .{seconds(&buffer, now_ms -| call.started_ms)},
                );
            }
            try o.items.append(gpa, item);
        }
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        try header.print(
            gpa,
            "Script running with cell ID {d}\nWall time {s} seconds\nOutput:\n",
            .{ id, wall },
        );
        try o.write(gpa, out, header.items);
        // The next observer reads only what comes after this yield.
        for (o.items.items) |*item| item.deinit(gpa);
        o.items.clearRetainingCapacity();
        o.images.clearRetainingCapacity();
        o.joins = false;
        o.returned = 0;
        o.failed = 0;
        o.statuses.clearRetainingCapacity();
        o.latest_name.clearRetainingCapacity();
        o.latest.clearRetainingCapacity();
        o.yielded = true;
        o.bytes = 0;
        o.dropped = 0;
    }

    /// Counts an item of `size` bytes against `max_output_bytes`, or drops it once the cap is
    /// reached.
    fn fits(o: *Observation, size: u64) bool {
        std.debug.assert(o.bytes <= max_output_bytes);
        if (o.bytes + size > max_output_bytes) {
            o.dropped +|= size;
            return false;
        }
        o.bytes += size;
        std.debug.assert(o.bytes <= max_output_bytes);
        return true;
    }

    /// Something was reported since the last yield.
    pub fn reported(o: *const Observation) bool {
        return o.items.items.len > 0 or o.returned > 0;
    }

    /// The calls that returned, or nothing when none did.
    fn summary(
        o: *const Observation,
        gpa: std.mem.Allocator,
        item: *std.ArrayList(u8),
        since: []const u8,
    ) error{OutOfMemory}!void {
        if (o.returned == 0) return;
        std.debug.assert(o.failed <= o.returned);
        std.debug.assert(o.latest_name.items.len > 0);
        try item.print(
            gpa,
            " {d} nested call(s) returned{s}, {d} of them failed:\n",
            .{ o.returned, since, o.failed },
        );
        try appendTail(gpa, item, o.statuses.items);
        try item.print(
            gpa,
            "\nThe latest, {s}, returned:\n{s}",
            .{ o.latest_name.items, o.latest.items },
        );
    }

    /// The header alone as a string, else the header and the items as an array.
    fn write(
        o: *const Observation,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(u8),
        header: []const u8,
    ) error{OutOfMemory}!void {
        if (o.items.items.len == 0 and o.dropped == 0) return appendString(gpa, out, header);
        try out.appendSlice(gpa, "[");
        try appendItem(gpa, out, o.item_type, header);
        for (o.items.items, 0..) |item, i| {
            // The Messages API refuses a text block of white space, here and in every later request.
            const messages = !std.mem.eql(u8, o.item_type, "input_text");
            const blank = std.mem.trim(u8, item.items, &std.ascii.whitespace).len == 0;
            if (messages and blank) continue;
            try out.append(gpa, ',');
            if (std.mem.indexOfScalar(u32, o.images.items, @intCast(i)) != null)
                try appendImage(gpa, out, o.item_type, item.items)
            else
                try appendItem(gpa, out, o.item_type, item.items);
        }
        if (o.dropped > 0) {
            var buffer: [160]u8 = undefined;
            try out.append(gpa, ',');
            try appendItem(gpa, out, o.item_type, truncatedText(&buffer, o.dropped));
        }
        try out.append(gpa, ']');
    }

    fn push(o: *Observation, gpa: std.mem.Allocator, value: []const u8) error{OutOfMemory}!void {
        var item: std.ArrayList(u8) = .empty;
        errdefer item.deinit(gpa);
        try item.appendSlice(gpa, value);
        const before = o.items.items.len;
        try o.items.append(gpa, item);
        std.debug.assert(o.items.items.len == before + 1);
    }
};

/// How the cell ended for `finish`: the failure carries the script error's message.
pub const End = union(enum) { completed, failed: []const u8, terminated };

/// A nested call still running at a yield: its name, its input's `description` if any, and when
/// it started on the host's clock.
pub const Running = struct { name: []const u8, description: ?[]const u8 = null, started_ms: u64 };

/// The item that ends an observation whose cell printed past `max_output_bytes`, zeptos's own
/// text.
pub fn truncatedText(buffer: []u8, dropped: u64) []const u8 {
    std.debug.assert(buffer.len >= 160);
    std.debug.assert(dropped > 0);
    return std.fmt.bufPrint(
        buffer,
        "Output truncated: the script printed {d} more bytes past the {d} KiB cap.",
        .{ dropped, max_output_bytes >> 10 },
    ) catch unreachable;
}

/// The text of an end or yield that printed nothing after an earlier yield.
const silent_since_yield = "The script printed nothing since the last yield.";

/// A call refused before any cell ran, as one JSON string, into `out`.
pub fn failure(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    wall: []const u8,
    message: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(wall.len > 0);
    std.debug.assert(message.len > 0);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.print(gpa, "Script failed\nWall time {s} seconds\nOutput:\n{s}", .{ wall, message });
    try appendString(gpa, out, text.items);
}

/// `{:.1}` of `ms` milliseconds as seconds, rounding half up, into `buffer`.
pub fn seconds(buffer: *[24]u8, ms: u64) []const u8 {
    // The largest `u64` has 19 digits, so the text fits in the buffer.
    comptime std.debug.assert(std.fmt.count("{d}.{d}", .{ std.math.maxInt(u64), 9 }) <= 24);
    const tenths = (ms + 50) / 100;
    return std.fmt.bufPrint(buffer, "{d}.{d}", .{ tenths / 10, tenths % 10 }) catch unreachable;
}

/// Each abandoned call's name with its count, in name order, after a blank line.
fn appendAbandoned(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    names: []const []const u8,
    when: []const u8,
    advice: []const u8,
) error{OutOfMemory}!void {
    if (names.len == 0) return;
    std.debug.assert(when.len > 0);
    std.debug.assert(advice.len > 0);
    try out.print(gpa, "\n\nNested calls that had not returned when {s} were abandoned: ", .{when});
    var last: ?[]const u8 = null;
    var first = true;
    // Each round takes the least name greater than the last one, so names come out sorted.
    while (true) {
        var next: ?[]const u8 = null;
        for (names) |name| {
            if (last) |l| if (std.mem.order(u8, name, l) != .gt) continue;
            if (next == null or std.mem.order(u8, name, next.?) == .lt) next = name;
        }
        const name = next orelse break;
        // Each round takes one name, and the count is at least the name itself.
        var count: u64 = 0;
        for (names) |other| count += @intFromBool(std.mem.eql(u8, other, name));
        std.debug.assert(count >= 1);
        std.debug.assert(count <= names.len);
        try out.print(gpa, "{s}{d} {s}", .{ if (first) "" else ", ", count, name });
        first = false;
        last = name;
    }
    try out.print(gpa, ". Whether each took effect is unknown. {s}", .{advice});
}

/// An `exec` call's source: its JavaScript and the pragma's yield time.
pub const Source = struct { code: []const u8, yield_ms: ?u64 = null };

/// The source after an optional first-line `// @exec:` pragma, or the
/// message of a refusal in `message`, which lives in `arena`. A pragma that is not JSON names
/// std.json's error, and a JSON object that wraps the source runs as JavaScript.
pub fn parseSource(
    arena: std.mem.Allocator,
    input: []const u8,
    message: *[]const u8,
) error{ OutOfMemory, Refused }!Source {
    if (std.mem.trim(u8, input, &std.ascii.whitespace).len == 0) return refuse(
        message,
        "exec expects raw JavaScript source text (non-empty). Provide JS only, optionally with " ++
            "first-line `// @exec: {\"yield_time_ms\": 10000, \"max_output_tokens\": 1000}`.",
    );
    const newline = std.mem.indexOfScalar(u8, input, '\n');
    const first = if (newline) |n| input[0..n] else input;
    const rest = if (newline) |n| input[n + 1 ..] else "";
    const pragma_at = std.mem.trimStart(u8, first, &std.ascii.whitespace);
    if (!std.mem.startsWith(u8, pragma_at, "// @exec:")) return .{ .code = input };
    std.debug.assert(rest.len < input.len);
    if (std.mem.trim(u8, rest, &std.ascii.whitespace).len == 0) return refuse(
        message,
        "exec pragma must be followed by JavaScript source on subsequent lines",
    );
    const supported = "supported fields `yield_time_ms` and `max_output_tokens`";
    const directive = std.mem.trim(u8, pragma_at["// @exec:".len..], &std.ascii.whitespace);
    if (directive.len == 0) return refuse(
        message,
        "exec pragma must be a JSON object with " ++ supported,
    );
    var list: std.ArrayList(Field) = .empty;
    fields(arena, directive, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotObject => return refuse(
            message,
            "exec pragma must be a JSON object with " ++ supported,
        ),
        else => {
            message.* = try arena.print(
                "exec pragma must be valid JSON with " ++ supported ++ ": {t}",
                .{err},
            );
            return error.Refused;
        },
    };
    var source: Source = .{ .code = rest };
    for (list.items) |entry| {
        const is_yield = std.mem.eql(u8, entry.key, "yield_time_ms");
        if (!is_yield and !std.mem.eql(u8, entry.key, "max_output_tokens")) {
            message.* = try arena.print(
                "exec pragma only supports `yield_time_ms` and `max_output_tokens`; got `{s}`",
                .{entry.key},
            );
            return error.Refused;
        }
        if (entry.value == .null) continue;
        const n = integer(entry.value) orelse {
            message.* = try arena.print(
                "exec pragma field `{s}` must be a non-negative safe integer, got {s}",
                .{ entry.key, entry.raw },
            );
            return error.Refused;
        };
        if (is_yield) source.yield_ms = n;
    }
    return source;
}

/// A Claude `exec` call's source from its arguments `{code, yield_time_ms, max_output_tokens}`,
/// or the message of a refusal in `message`. Arguments beside `code` act as its pragma, and
/// giving both is refused, since the two would disagree on the yield time.
pub fn parseExecArguments(
    arena: std.mem.Allocator,
    input: []const u8,
    message: *[]const u8,
) error{ OutOfMemory, Refused, Invalid }!Source {
    var list: std.ArrayList(Field) = .empty;
    fields(arena, input, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid(message, "exec requires a `code` string"),
    };
    var code: ?[]const u8 = null;
    var yield_ms: ?u64 = null;
    var given = false;
    for (list.items) |entry| {
        if (std.mem.eql(u8, entry.key, "code")) {
            code = switch (entry.value) {
                .string => |text| text,
                else => null,
            };
            continue;
        }
        const is_yield = std.mem.eql(u8, entry.key, "yield_time_ms");
        if ((!is_yield and !std.mem.eql(
            u8,
            entry.key,
            "max_output_tokens",
        )) or entry.value == .null) continue;
        const n = integer(entry.value) orelse {
            message.* = try arena.print(
                "exec argument `{s}`: expected a non-negative safe integer, got {s}",
                .{ entry.key, entry.raw },
            );
            return error.Invalid;
        };
        given = true;
        if (is_yield) yield_ms = n;
    }
    const text = code orelse return invalid(message, "exec requires a `code` string");
    if (given and std.mem.startsWith(
        u8,
        std.mem.trimStart(u8, text, &std.ascii.whitespace),
        "// @exec:",
    ))
        return invalid(
            message,
            "exec got `yield_time_ms` or `max_output_tokens` as arguments and a `// @exec:` " ++
                "pragma in its source; give them one way",
        );
    var source = try parseSource(arena, text, message);
    if (given) source.yield_ms = yield_ms;
    if (!given) std.debug.assert(yield_ms == null);
    return source;
}

/// An argument error the call returns as its text, before any cell runs.
fn invalid(message: *[]const u8, text: []const u8) error{Invalid} {
    std.debug.assert(text.len > 0);
    message.* = text;
    return error.Invalid;
}

/// A `wait` call's arguments.
pub const WaitArguments = struct { id: u64, yield_ms: ?u64 = null, terminate: bool = false };

/// A `wait` call's arguments, or the message of a refusal in `message`, which
/// lives in `arena`. A refusal names std.json's error and no position.
pub fn parseWait(
    arena: std.mem.Allocator,
    input: []const u8,
    message: *[]const u8,
) error{ OutOfMemory, Refused }!WaitArguments {
    var list: std.ArrayList(Field) = .empty;
    fields(arena, input, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotObject => return refuse(
            message,
            "failed to parse wait arguments: invalid type: expected struct WaitArguments",
        ),
        else => {
            message.* = try arena.print("failed to parse wait arguments: {t}", .{err});
            return error.Refused;
        },
    };
    var id_text: ?[]const u8 = null;
    var arguments: WaitArguments = .{ .id = 0 };
    for (list.items) |entry| {
        if (std.mem.eql(u8, entry.key, "cell_id")) {
            id_text = switch (entry.value) {
                .number, .string => |text| text,
                else => {
                    message.* = try arena.print(
                        "failed to parse wait arguments: expected an exec cell ID, got {s}",
                        .{entry.raw},
                    );
                    return error.Refused;
                },
            };
        } else if (std.mem.eql(
            u8,
            entry.key,
            "yield_time_ms",
        ) or std.mem.eql(u8, entry.key, "max_tokens")) {
            if (entry.value == .null and entry.key[0] == 'm') continue;
            const n = integer(entry.value) orelse {
                message.* = try arena.print(
                    "failed to parse wait arguments: expected a non-negative safe integer, got {s}",
                    .{entry.raw},
                );
                return error.Refused;
            };
            if (entry.key[0] == 'y') arguments.yield_ms = n;
        } else if (std.mem.eql(u8, entry.key, "terminate")) {
            arguments.terminate = switch (entry.value) {
                .boolean => |b| b,
                else => return refuse(
                    message,
                    "failed to parse wait arguments: invalid type: expected a boolean",
                ),
            };
        }
    }
    const text = id_text orelse return refuse(
        message,
        "failed to parse wait arguments: missing field `cell_id`",
    );
    arguments.id = std.fmt.parseInt(u64, text, 10) catch |err| {
        message.* = try arena.print("invalid exec cell ID `{s}`: {s}", .{ text, switch (err) {
            error.Overflow => "number too large to fit in target type",
            error.InvalidCharacter => if (text.len == 0) "cannot parse integer from empty string" else "invalid digit found in string",
        } });
        return error.Refused;
    };
    return arguments;
}

fn refuse(message: *[]const u8, text: []const u8) error{Refused} {
    std.debug.assert(text.len > 0);
    message.* = text;
    return error.Refused;
}

const Scalar = union(enum) { number: []const u8, string: []const u8, boolean: bool, null, other };
const Field = struct { key: []const u8, value: Scalar, raw: []const u8 };

/// The keys of a JSON object and their values, read with `std.json.Scanner`, which the
/// engine's parser links already, rather than a dynamic JSON value.
fn fields(
    arena: std.mem.Allocator,
    bytes: []const u8,
    out: *std.ArrayList(Field),
) error{
    OutOfMemory,
    SyntaxError,
    UnexpectedEndOfInput,
    ValueTooLong,
    BufferUnderrun,
    NotObject,
}!void {
    var scanner: std.json.Scanner = .initCompleteInput(arena, bytes);
    if (try scanner.peekNextTokenType() != .object_begin) return error.NotObject;
    _ = try scanner.next();
    while (true) {
        const key = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            .string, .allocated_string => |text| text,
            .object_end => break,
            else => return error.SyntaxError,
        };
        const start = scanner.cursor;
        const value: Scalar = switch (try scanner.peekNextTokenType()) {
            .object_begin, .array_begin => skip: {
                try scanner.skipValue();
                break :skip .other;
            },
            else => switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
                .number, .allocated_number => |text| .{ .number = text },
                .string, .allocated_string => |text| .{ .string = text },
                .true => .{ .boolean = true },
                .false => .{ .boolean = false },
                .null => .null,
                else => return error.SyntaxError,
            },
        };
        std.debug.assert(start <= scanner.cursor);
        const raw = std.mem.trim(u8, bytes[start..scanner.cursor], &std.ascii.whitespace ++ ",:");
        try out.append(arena, .{ .key = key, .value = value, .raw = raw });
    }
    if (try scanner.next() != .end_of_document) return error.SyntaxError;
}

/// A non-negative safe integer from a number, a whole float, or a decimal string.
fn integer(value: Scalar) ?u64 {
    const max_safe: u64 = (1 << 53) - 1;
    const n: u64 = switch (value) {
        .number => |text| whole: {
            // A whole float such as `1000.0` reads as its integer, as serde's `as_f64` path does.
            const dot = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
            for (text[@min(dot + 1, text.len)..]) |ch| if (ch != '0') return null;
            break :whole std.fmt.parseInt(u64, text[0..dot], 10) catch return null;
        },
        .string => |text| std.fmt.parseInt(
            u64,
            std.mem.trim(u8, text, &std.ascii.whitespace),
            10,
        ) catch return null,
        else => return null,
    };
    const result: ?u64 = if (n <= max_safe) n else null;
    if (result) |r| std.debug.assert(r <= max_safe);
    return result;
}

/// A nested call's value for the cell, read from its direct catalog text.
pub const Value = struct {
    /// The structured result as JSON, or null when the call has none, so the cell gets the text.
    json: ?[]const u8 = null,
    exit_code: ?i64 = null,
    /// The call's duration in seconds with one decimal.
    seconds: []const u8 = "0.0",
};

/// The structured result a codex tool returns to a cell beside its text, read back from `text`,
/// the codex catalog's words for call `name` (`tools.codex.finish` in `src/workspace/codex.zig`):
/// a process call's `{chunk_id, wall_time_seconds, exit_code, original_token_count, output}`, in
/// that key order, an `apply_patch` that applied, `{}`, and an agent tool's result object, as
/// `claudeValue` reads it. A failed call has none. Slices of the result live in `arena` or
/// `text`.
pub fn structured(
    arena: std.mem.Allocator,
    name: []const u8,
    ok: bool,
    text: []const u8,
) error{OutOfMemory}!Value {
    if (!ok) return .{};
    if (std.mem.eql(u8, name, "apply_patch")) return .{ .json = "{}" };
    if (isAgentTool(name)) return agentValue(arena, text);
    if (!std.mem.eql(
        u8,
        name,
        "exec_command",
    ) and !std.mem.eql(u8, name, "write_stdin")) return .{};
    var rest = text;
    const chunk = field(&rest, "Chunk ID: ", "\n") orelse return .{};
    const wall = field(&rest, "Wall time: ", " seconds\n") orelse return .{};
    const code_text = field(&rest, "Process exited with code ", "\n") orelse return .{};
    const tokens = field(&rest, "Original token count: ", "\n") orelse return .{};
    if (!std.mem.startsWith(u8, rest, "Output:\n")) return .{};
    const code = std.fmt.parseInt(i64, code_text, 10) catch return .{};
    const count = std.fmt.parseInt(u64, tokens, 10) catch return .{};
    const dot = std.mem.indexOfScalar(u8, wall, '.') orelse return .{};
    if (dot == 0 or wall.len < dot + 2) return .{};
    if (wall[0] == '0' and dot > 1) return .{};
    for (wall, 0..) |ch, i| if (i != dot and !std.ascii.isDigit(ch)) return .{};
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"chunk_id\":");
    try appendString(arena, &out, chunk);
    try out.print(
        arena,
        ",\"wall_time_seconds\":{s},\"exit_code\":{d},\"original_token_count\":{d},\"output\":",
        .{ wall, code, count },
    );
    try appendString(arena, &out, rest["Output:\n".len..]);
    try out.append(arena, '}');
    return .{
        .json = out.items,
        .exit_code = code,
        .seconds = try roundTenths(arena, wall[0..dot], wall[dot + 1 ..]),
    };
}

/// A Claude nested call's value: the result object of a Bash call that ran, which the host
/// returns for a nested call, with its exit code for the call's status line, or the result
/// object of an agent tool that succeeded, such as `spawn_agent`'s
/// `{agent_id, session_id, mode, status}`, or a Read's content items. Otherwise the cell receives
/// the text.
pub fn claudeValue(
    arena: std.mem.Allocator,
    name: []const u8,
    ok: bool,
    text: []const u8,
) error{OutOfMemory}!Value {
    if (!ok or !std.mem.startsWith(u8, text, "{")) return .{};
    // A Read of an image, a PDF, or a notebook resolves to its content items.
    if (std.mem.eql(u8, name, "Read"))
        return .{ .json = if (try readBlocks(arena, text) != null) text else null };
    if (!std.mem.eql(u8, name, "Bash")) {
        if (isAgentTool(name)) return agentValue(arena, text);
        return .{};
    }
    var list: std.ArrayList(Field) = .empty;
    fields(arena, text, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    var value: Value = .{ .json = text };
    for (list.items) |entry| if (std.mem.eql(u8, entry.key, "exit_code")) switch (entry.value) {
        .number => |n| value.exit_code = std.fmt.parseInt(i64, n, 10) catch null,
        else => {},
    };
    return value;
}

/// The `tool_result` blocks of a Read that returned an image, a PDF, or a notebook, from the content
/// items `src/workspace/media.zig` writes, or null for any other text. The items' JSON strings go
/// into the blocks as they are.
pub fn readBlocks(
    arena: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const head = "{\"content\":[";
    if (!std.mem.startsWith(u8, text, head)) return null;
    var rest = text[head.len..];
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    // Each turn takes at least one item's head from `rest`.
    while (true) {
        if (out.items.len > 1) try out.append(arena, ',');
        if (quoted(&rest, "{\"text\":\"", "\",\"type\":\"input_text\"}")) |value| {
            try out.print(arena, "{{\"type\":\"text\",\"text\":\"{s}\"}}", .{value});
        } else {
            const image = "{\"detail\":\"auto\",\"image_url\":\"";
            const file = "{\"file_data\":\"";
            const is_image = std.mem.startsWith(u8, rest, image);
            const url = if (is_image)
                quoted(&rest, image, "\",\"type\":\"input_image\"}")
            else
                quoted(&rest, file, "\",\"type\":\"input_file\"}");
            const media = dataFile(url orelse return null) orelse return null;
            if (media.kind.image() != is_image) return null;
            try out.print(
                arena,
                "{{\"type\":\"{s}\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\"," ++
                    "\"data\":\"{s}\"}}}}",
                .{ if (is_image) "image" else "document", media.kind.mediaType(), media.data },
            );
        }
        if (std.mem.eql(u8, rest, "]}")) break;
        if (!std.mem.startsWith(u8, rest, ",")) return null;
        rest = rest[1..];
    }
    try out.append(arena, ']');
    return out.items;
}

/// Takes `head`, the rest of a JSON string, and `tail`, which starts with the string's closing
/// quote, from the front of `rest`. Returns the string's text as written.
fn quoted(rest: *[]const u8, head: []const u8, tail: []const u8) ?[]const u8 {
    std.debug.assert(tail[0] == '"');
    if (!std.mem.startsWith(u8, rest.*, head)) return null;
    const text = rest.*[head.len..];
    var end: u32 = 0;
    while (end < text.len and text[end] != '"') end += if (text[end] == '\\') 2 else 1;
    if (end > text.len or !std.mem.startsWith(u8, text[end..], tail)) return null;
    rest.* = text[end + tail.len ..];
    return text[0..end];
}

fn isAgentTool(name: []const u8) bool {
    for (claude.agent_names) |agent| if (std.mem.eql(u8, agent, name)) return true;
    return false;
}

/// An agent tool's result object, such as `spawn_agent`'s `{agent_id, session_id, mode,
/// status}`, when its text is one. A refusal is text.
fn agentValue(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Value {
    if (!std.mem.startsWith(u8, text, "{")) return .{};
    var checked: std.ArrayList(Field) = .empty;
    fields(arena, text, &checked) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    return .{ .json = text };
}

fn field(rest: *[]const u8, prefix: []const u8, end: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest.*, prefix)) return null;
    const at = std.mem.indexOf(u8, rest.*[prefix.len..], end) orelse return null;
    const value = rest.*[prefix.len..][0..at];
    const before = rest.len;
    rest.* = rest.*[prefix.len + at + end.len ..];
    std.debug.assert(rest.len + prefix.len + value.len + end.len == before);
    return value;
}

/// `{:.1}` of `whole.fraction` seconds, rounding half up, where Rust rounds the binary value.
fn roundTenths(
    arena: std.mem.Allocator,
    whole: []const u8,
    fraction: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(fraction.len > 0);
    std.debug.assert(std.ascii.isDigit(fraction[0]));
    const w = std.fmt.parseInt(u64, whole, 10) catch return "0.0";
    // A time past any clock keeps its size, where the exact tenths would not fit.
    var tenths = w *| 10 +| (fraction[0] - '0');
    if (fraction.len > 1 and fraction[1] >= '5') tenths +|= 1;
    return arena.print("{d}.{d}", .{ tenths / 10, tenths % 10 });
}

/// The text, or its last 16 KiB from a character boundary after "…\n".
fn appendTail(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    if (text.len <= tail_bytes) return out.appendSlice(gpa, text);
    var start = text.len - tail_bytes;
    while (start < text.len and text[start] & 0xC0 == 0x80) start += 1;
    std.debug.assert(start >= text.len - tail_bytes);
    std.debug.assert(text.len - start <= tail_bytes);
    try out.appendSlice(gpa, "\u{2026}\n");
    try out.appendSlice(gpa, text[start..]);
}

fn appendItem(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    item_type: []const u8,
    text: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(item_type.len > 0);
    const before = out.items.len;
    try out.appendSlice(gpa, "{\"type\":\"");
    try out.appendSlice(gpa, item_type);
    try out.appendSlice(gpa, "\",\"text\":");
    try appendString(gpa, out, text);
    try out.append(gpa, '}');
    std.debug.assert(out.items.len > before + item_type.len);
}

/// An image item, `detail\nurl`: `input_image` with its detail in a Responses output, as
/// Codex's `render_output` writes it, and a base64 `image` block in a Messages `tool_result`,
/// whose images take no detail. A text item takes the place of an image that the API refuses, since
/// it would refuse every later request of the session too: a data URL that is not base64 of a type
/// the providers read, and in a Messages result any other URL.
fn appendImage(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    item_type: []const u8,
    item: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(item_type.len > 0);
    const newline = std.mem.indexOfScalar(u8, item, '\n').?;
    std.debug.assert(newline < item.len);
    const detail = item[0..newline];
    const url = item[newline + 1 ..];
    const image = dataImage(url);
    if (std.mem.eql(u8, item_type, "input_text")) {
        if (image == null and std.ascii.startsWithIgnoreCase(url, "data:")) return appendItem(
            gpa,
            out,
            item_type,
            "Image output omitted: its data URL is not base64 of a PNG, JPEG, GIF or WebP image.",
        );
        try out.appendSlice(gpa, "{\"type\":\"input_image\",\"image_url\":");
        try appendString(gpa, out, url);
        try out.appendSlice(gpa, ",\"detail\":");
        try appendString(gpa, out, detail);
        return out.append(gpa, '}');
    }
    const read = image orelse return appendItem(
        gpa,
        out,
        item_type,
        "Image output omitted: a Messages tool result takes only a base64 data URL of a PNG, " ++
            "JPEG, GIF or WebP image.",
    );
    try out.appendSlice(gpa, "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
    try appendString(gpa, out, read.kind.mediaType());
    try out.appendSlice(gpa, ",\"data\":");
    try appendString(gpa, out, read.data);
    try out.appendSlice(gpa, "}}");
}

/// The image of a `data:<media type>;base64,<data>` URL that the providers read, with the scheme and
/// the type in any case, or null for any other URL.
fn dataImage(url: []const u8) ?attachments.Attachment {
    const file = dataFile(url) orelse return null;
    return if (file.kind.image()) file else null;
}

/// The file in a base64 data URL of a type the providers read, or null for any other URL.
fn dataFile(url: []const u8) ?attachments.Attachment {
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    const head = url[0..comma];
    const scheme = "data:";
    const marker = ";base64";
    if (head.len < scheme.len + marker.len) return null;
    if (!std.ascii.startsWithIgnoreCase(head, scheme)) return null;
    if (!std.ascii.endsWithIgnoreCase(head, marker)) return null;
    const data = url[comma + 1 ..];
    if (!attachments.validBase64(data)) return null;
    const media_type = head[scheme.len .. head.len - marker.len];
    for (std.enums.values(attachments.Kind)) |kind| {
        if (!std.ascii.eqlIgnoreCase(media_type, kind.mediaType())) continue;
        return .{ .kind = kind, .data = data };
    }
    return null;
}

fn appendString(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(gpa, text.len * 6 + 2);
    var w: json.Out = .{ .buffer = out.allocatedSlice(), .len = @intCast(out.items.len) };
    const before = out.items.len;
    w.string(text) catch unreachable;
    // A JSON string holds at least its quotes and its bytes, and at most six bytes for each.
    std.debug.assert(w.len >= before + text.len + 2);
    std.debug.assert(w.len <= before + text.len * 6 + 2);
    out.items.len = w.len;
}

const testing = std.testing;

fn finished(o: *Observation, message: ?[]const u8, wall: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try o.finish(
        testing.allocator,
        &out,
        if (message) |m| .{ .failed = m } else .completed,
        wall,
        &.{},
    );
    return out.toOwnedSlice(testing.allocator);
}

// The expected values are recorded `custom_tool_call_output` outputs of the codex harness, kept
// independent of this code: `echo hi` printed, a failure after a text, and a cell that printed
// nothing.
test "text items join, and the header leads them" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    try o.text(testing.allocator, "{\"output\":\"hi\\n\"}");
    try o.text(testing.allocator, "{}");
    try o.returnedCall(testing.allocator, "exec_command", true, 0, "0.0", "Chunk ID: x\n");
    try o.text(testing.allocator, "function");
    const out = try finished(&o, null, "0.1");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 0.1 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"{\\\"output\\\":\\\"hi" ++
            "\\\\n\\\"}\\n{}\\nfunction\"}]",
        out,
    );
}

test "a failure adds the script error as its own item" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    try o.text(testing.allocator, "a");
    try o.returnedCall(testing.allocator, "exec_command", true, 0, "0.0", "");
    const out = try finished(&o, "Error: boom", "0.0");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script failed\\nWall time 0.0 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"a\"},{\"type\":\"input_" ++
            "text\",\"text\":\"Script error:\\nError: boom\"}]",
        out,
    );
}

test "a cell that printed nothing reports its calls, and one with no calls only the header" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    try o.returnedCall(testing.allocator, "apply_patch", false, null, "0.2", "verification failed");
    try o.returnedCall(
        testing.allocator,
        "exec_command",
        true,
        0,
        "0.0",
        "Chunk ID: a21020\nWall time: 0.0092 seconds\nProcess exited with code 0\nOriginal " ++
            "token count: 0\nOutput:\n",
    );
    const out = try finished(&o, null, "0.0");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 0.0 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"The script printed " ++
            "nothing. 2 nested call(s) returned, 1 of them failed:\\n- apply_patch failed after " ++
            "0.2 s\\n- exec_command exit code 0 after 0.0 s\\nThe latest, exec_command, " ++
            "returned:\\nChunk ID: a21020\\nWall time: 0.0092 seconds\\nProcess exited with " ++
            "code 0\\nOriginal token count: 0\\nOutput:\\n\"}]",
        out,
    );

    var empty: Observation = .{};
    defer empty.deinit(testing.allocator);
    const header = try finished(&empty, null, "0.0");
    defer testing.allocator.free(header);
    try testing.expectEqualStrings(
        "\"Script completed\\nWall time 0.0 seconds\\nOutput:\\n\"",
        header,
    );
}

test "a long output keeps its last 16 KiB from a character boundary" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    // A two-byte character straddles the cut, so a byte cut would split it.
    // The cut at 2 lands on the second byte of "é", so the tail starts after it.
    const xs: [tail_bytes - 1]u8 = @splat('x');
    const long = "a" ++ "é" ++ xs;
    try o.returnedCall(testing.allocator, "exec_command", true, 0, "0.0", long);
    try testing.expectEqualStrings("\u{2026}\n" ++ xs, o.latest.items);
}

test "a process call's structured result is read back from its text, and other calls' are not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A nested exec_command value, with its float wall time as the text's four decimals. An
    // exit code past 9 and a time that rounds up catch a one-digit reader.
    const v = try structured(
        a,
        "exec_command",
        true,
        "Chunk ID: a21020\nWall time: 1.2500 seconds\nProcess exited with code 17\nOriginal " ++
            "token count: 1\nOutput:\nhi\n",
    );
    try testing.expectEqualStrings(
        "{\"chunk_id\":\"a21020\",\"wall_time_seconds\":1.2500,\"exit_code\":17,\"original_token" ++
            "_count\":1,\"output\":\"hi\\n\"}",
        v.json.?,
    );
    try testing.expectEqual(@as(?i64, 17), v.exit_code);
    try testing.expectEqualStrings("1.3", v.seconds);
    try testing.expectEqualStrings(
        "{}",
        (try structured(
            a,
            "apply_patch",
            true,
            "Success. Updated the following files:\nA x\n",
        )).json.?,
    );
    // A failed call and a text that only looks like a process call settle with the text.
    try testing.expect(
        (try structured(a, "apply_patch", false, "verification failed")).json == null,
    );
    try testing.expect(
        (try structured(
            a,
            "exec_command",
            true,
            "Chunk ID: a\nWall time: x seconds\n",
        )).json == null,
    );
    try testing.expect((try structured(a, "view_image", true, "Chunk ID: a")).json == null);
}

// The expected values are the outputs the `codex-code-wait` golden records: a yield
// while a command runs, the wait that took the cell's end, a yield with nothing to say, the wait
// that terminated it, and a wait on a cell that never lived.
test "a yield names its cell and lists running calls, and the buffered items start over" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try o.yield(
        testing.allocator,
        &out,
        1,
        "1.0",
        &.{.{ .name = "exec_command", .started_ms = 1200 }},
        2000,
    );
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script running with cell ID 1\\nWall time 1.0 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"The script printed " ++
            "nothing since the last yield.\\nNested calls still running:\\n- exec_command, " ++
            "running for 0.8 s\"}]",
        out.items,
    );
    try testing.expect(!o.reported());
    try o.text(testing.allocator, "hi\n");
    out.clearRetainingCapacity();
    try o.finish(testing.allocator, &out, .completed, "1.3", &.{});
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 1.3 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"hi\\n\"}]",
        out.items,
    );

    var quiet: Observation = .{};
    defer quiet.deinit(testing.allocator);
    out.clearRetainingCapacity();
    try quiet.yield(testing.allocator, &out, 2, "1.0", &.{}, 0);
    try testing.expectEqualStrings(
        "\"Script running with cell ID 2\\nWall time 1.0 seconds\\nOutput:\\n\"",
        out.items,
    );
    out.clearRetainingCapacity();
    try quiet.finish(testing.allocator, &out, .terminated, "0.0", &.{});
    try testing.expectEqualStrings(
        "\"Script terminated\\nWall time 0.0 seconds\\nOutput:\\n\"",
        out.items,
    );
    out.clearRetainingCapacity();
    try failure(testing.allocator, &out, "0.0", "exec cell 9 not found");
    try testing.expectEqualStrings(
        "\"Script failed\\nWall time 0.0 seconds\\nOutput:\\nexec cell 9 not found\"",
        out.items,
    );
}

// Built by hand from the format strings of `appendAbandoned`, `summary`, and `finish` after a
// yield.
test "abandoned calls count by name in name order, and an end after a yield says since then" {
    var o: Observation = .{};
    defer o.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try o.yield(testing.allocator, &out, 3, "0.5", &.{}, 0);
    try o.returnedCall(testing.allocator, "write_stdin", true, null, "0.0", "ok");
    out.clearRetainingCapacity();
    try o.finish(
        testing.allocator,
        &out,
        .completed,
        "2.0",
        &.{ "exec_command", "apply_patch", "exec_command" },
    );
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 2.0 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"The script printed " ++
            "nothing since the last yield. 1 nested call(s) returned since then, 0 of them " ++
            "failed:\\n- write_stdin returned after 0.0 s\\nThe latest, write_stdin, " ++
            "returned:\\nok\"},{\"type\":\"input_text\",\"text\":\"Nested calls that had not " ++
            "returned when the script ended without awaiting them were abandoned: 1 " ++
            "apply_patch, 2 exec_command. Whether each took effect is unknown. Await each call " ++
            "whose result or effect you need.\"}]",
        out.items,
    );

    var failed: Observation = .{};
    defer failed.deinit(testing.allocator);
    out.clearRetainingCapacity();
    try failed.finish(
        testing.allocator,
        &out,
        .{ .failed = "Error: boom" },
        "0.1",
        &.{"exec_command"},
    );
    try testing.expectEqualStrings(
        "[{\"type\":\"input_text\",\"text\":\"Script failed\\nWall time 0.1 " ++
            "seconds\\nOutput:\\n\"},{\"type\":\"input_text\",\"text\":\"Script error:\\nError: " ++
            "boom\\n\\nNested calls that had not returned when the script failed were " ++
            "abandoned: 1 exec_command. Whether each took effect is unknown. A rejected call " ++
            "fails the script once it is awaited, Promise.all included, so use " ++
            "Promise.allSettled or a try/catch around each call to let the others finish.\"}]",
        out.items,
    );
}

// The refusal texts are recorded outputs of the codex harness, kept independent of this code.
test "a pragma sets the yield and leaves the code after it, and bad pragmas and waits are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const source = try parseSource(
        a,
        "  // @exec: {\"yield_time_ms\": 1000, \"max_output_tokens\": null}\ntext(1)",
        &message,
    );
    try testing.expectEqualStrings("text(1)", source.code);
    try testing.expectEqual(@as(?u64, 1000), source.yield_ms);
    try testing.expectEqual(
        Source{ .code = "text(2)\n// @exec: {}" },
        try parseSource(a, "text(2)\n// @exec: {}", &message),
    );
    try testing.expectError(error.Refused, parseSource(a, "// @exec: {\"yield\": 1}\nx", &message));
    try testing.expectEqualStrings(
        "exec pragma only supports `yield_time_ms` and `max_output_tokens`; got `yield`",
        message,
    );
    try testing.expectError(
        error.Refused,
        parseSource(a, "// @exec: {\"yield_time_ms\": -1}\nx", &message),
    );
    try testing.expectEqualStrings(
        "exec pragma field `yield_time_ms` must be a non-negative safe integer, got -1",
        message,
    );
    try testing.expectError(error.Refused, parseSource(a, "// @exec: {}\n  ", &message));
    try testing.expectEqualStrings(
        "exec pragma must be followed by JavaScript source on subsequent lines",
        message,
    );
    try testing.expectError(error.Refused, parseSource(a, " \n", &message));

    try testing.expectEqual(
        WaitArguments{ .id = 12, .yield_ms = 5000, .terminate = true },
        try parseWait(
            a,
            "{\"cell_id\":\"12\",\"yield_time_ms\":5000,\"terminate\":true}",
            &message,
        ),
    );
    try testing.expectEqual(
        WaitArguments{ .id = 3 },
        try parseWait(a, "{\"cell_id\":3}", &message),
    );
    try testing.expectError(error.Refused, parseWait(a, "{\"cell_id\":\"x1\"}", &message));
    try testing.expectEqualStrings(
        "invalid exec cell ID `x1`: invalid digit found in string",
        message,
    );
}

test "an image item is input_image in a Responses output and a base64 block in a Messages tool_result" {
    const gpa = testing.allocator;
    for ([_]struct { item_type: []const u8, expected: []const u8 }{
        .{
            .item_type = "input_text",
            .expected = "[{\"type\":\"input_text\",\"text\":\"Script completed\\nWall time 0.1 " ++
                "seconds\\nOutput:\\n\"},{\"type\":\"input_image\",\"image_url\":\"Data:image/pn" ++
                "g;BASE64,AA==\",\"detail\":\"low\"},{\"type\":\"input_text\",\"text\":\"Image " ++
                "output omitted: its data URL is not base64 of a PNG, JPEG, GIF or WebP " ++
                "image.\"},{\"type\":\"input_text\",\"text\":\"after\"}]",
        },
        // The media type is the bytes between `data:` and `;base64`, whatever their case.
        .{
            .item_type = "text",
            .expected = "[{\"type\":\"text\",\"text\":\"Script completed\\nWall time 0.1 " ++
                "seconds\\nOutput:\\n\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"m" ++
                "edia_type\":\"image/png\",\"data\":\"AA==\"}},{\"type\":\"text\",\"text\":\"Image" ++
                " output omitted: a Messages tool result takes only a base64 data " ++
                "URL of a PNG, JPEG, GIF or WebP image.\"},{\"type\":\"text\",\"text\":\"after\"}]",
        },
    }) |case| {
        var o: Observation = .{ .item_type = case.item_type };
        defer o.deinit(gpa);
        try o.image(gpa, "Data:image/png;BASE64,AA==", "low");
        try o.image(gpa, "data:,x", "high");
        try o.text(gpa, "after");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try o.finish(gpa, &out, .completed, "0.1", &.{});
        try testing.expectEqualStrings(case.expected, out.items);
    }
}

/// Pieces of what a model or a nested call writes, for `fuzzOne`.
const fuzz_pieces = [_][]const u8{
    "// @exec: ",                          "\n",
    "{",                                   "}",
    ",",                                   "\"code\":\"text(1)\"",
    "\"code\":\"// @exec: {}\\ntext(1)\"", "\"yield_time_ms\":",
    "\"max_output_tokens\":",              "\"cell_id\":",
    "\"terminate\":",                      "\"exit_code\":",
    "true",                                "null",
    "\"7\"",                               "10.0",
    "9007199254740992",                    "-1",
    "18446744073709551616",                "[{}]",
    "Chunk ID: a\"b\n",                    "Wall time: ",
    " seconds\n",                          "Process exited with code 0\n",
    "Original token count: ",              "Output:\n",
    "1_0",                                 "+1",
    ".5",                                  "00.5",
    "99999999999999999999",                "1844674407370955161.96",
    "data:image/png;base64,iVBO",          "DATA:IMAGE/PNG;BASE64,iVBO",
    "data:image/svg+xml;base64,PHN2",      "data:image/png;base64,ab==",
    "https://a.b/c.png",                   "data:,x",
    "\u{e9}",                              " ",
};

test "fuzz: arguments read as std.json reads them, and every output is content its API accepts" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once: a pragma, a wait, a
    // process call's text, one whose wall time passes every clock, a cell that prints white space and
    // an image of each kind, and a pragma after a space and after an empty line.
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        fuzzEntry(&.{ 0, 2, 7, 15, 4, 8, 13, 3, 1, 5 }, &.{ 0, 2 }),
        fuzzEntry(&.{ 2, 9, 14, 4, 10, 12, 4, 7, 15, 3 }, &.{ 1, 3 }),
        fuzzEntry(&.{ 20, 21, 15, 22, 23, 24, 26, 1, 25, 38 }, &.{ 0, 0, 2 }),
        fuzzEntry(&.{ 20, 21, 31, 22, 23, 24, 26, 1, 25 }, &.{ 0, 1, 2 }),
        fuzzEntry(&.{39}, &.{ 0, 3 }),
        fuzzEntry(&.{32}, &.{ 1, 3 }),
        fuzzEntry(&.{33}, &.{ 1, 3 }),
        fuzzEntry(&.{34}, &.{ 1, 2 }),
        fuzzEntry(&.{35}, &.{ 1, 3 }),
        fuzzEntry(&.{36}, &.{ 1, 3 }),
        fuzzEntry(&.{ 39, 0, 2, 8, 14, 3, 1, 5 }, &.{}),
        fuzzEntry(&.{ 1, 0, 2, 3, 1, 5 }, &.{}),
    } });
}

/// A corpus entry as `fuzzOne` reads it: the count of pieces and each piece, then the count of
/// steps and each step.
fn fuzzEntry(comptime pieces: []const u8, comptime steps: []const u8) []const u8 {
    const entry = comptime blk: {
        var bytes: []const u8 = "";
        for ([_][]const u8{ pieces, steps }) |list| {
            bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, list.len));
            for (list) |item| bytes = bytes ++ std.mem.toBytes(std.mem.nativeToLittle(u64, item));
        }
        break :blk bytes[0..bytes.len].*;
    };
    return &entry;
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: std.ArrayList(u8) = .empty;
    const count = smith.valueRangeAtMost(u8, 0, 24);
    for (0..count) |_| {
        const piece = smith.valueRangeLessThan(u8, 0, fuzz_pieces.len);
        try input.appendSlice(arena, fuzz_pieces[piece]);
    }
    const text = input.items;
    try expectArguments(arena, text);

    var steps: [8]u8 = undefined;
    const used = smith.valueRangeAtMost(u8, 0, steps.len);
    for (steps[0..used]) |*step| step.* = smith.valueRangeLessThan(u8, 0, 4);
    // A host sends what a cell prints and what a call returns as JSON, so both are UTF-8.
    if (!std.unicode.utf8ValidateSlice(text)) return;
    for ([_][]const u8{ "input_text", "text" }) |item_type| {
        try expectOutput(arena, item_type, text, steps[0..used]);
    }
}

/// What `parseWait`, `parseExecArguments` and `parseSource` accept, against std.json's reader.
fn expectArguments(arena: std.mem.Allocator, text: []const u8) !void {
    var message: []const u8 = "";
    const parsed: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    }) catch null;
    if (parseWait(arena, text, &message)) |wait| {
        const id = parsed.?.object.get("cell_id").?;
        const digits = if (id == .string) id.string else id.number_string;
        try testing.expectEqual(try std.fmt.parseInt(u64, digits, 10), wait.id);
        const terminate = parsed.?.object.get("terminate");
        try testing.expectEqual(if (terminate) |t| t.bool else false, wait.terminate);
    } else |_| try testing.expect(message.len > 0);
    message = "";
    if (parseExecArguments(arena, text, &message)) |source| {
        const code = parsed.?.object.get("code").?.string;
        try testing.expect(std.mem.endsWith(u8, code, source.code));
        try testing.expect(source.yield_ms orelse 0 < 1 << 53);
    } else |_| try testing.expect(message.len > 0);
    message = "";
    if (parseSource(arena, text, &message)) |source| {
        try testing.expect(source.code.len > 0 and std.mem.endsWith(u8, text, source.code));
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        const head = std.mem.trimStart(u8, first, &std.ascii.whitespace);
        const pragma = std.mem.startsWith(u8, head, "// @exec:");
        try testing.expectEqual(pragma, source.code.len < text.len);
    } else |_| try testing.expect(message.len > 0);
}

/// The output of a cell that takes `steps`, each with `text`, as content of `item_type`.
fn expectOutput(
    arena: std.mem.Allocator,
    item_type: []const u8,
    text: []const u8,
    steps: []const u8,
) !void {
    var o: Observation = .{ .item_type = item_type };
    for (steps) |step| switch (step) {
        0 => try o.text(arena, text),
        1 => try o.image(arena, text, "high"),
        2 => {
            const value = try structured(arena, "exec_command", true, text);
            if (value.json) |bytes| try testing.expect(try std.json.validate(arena, bytes));
            const bash = try claudeValue(arena, "Bash", true, text);
            if (bash.json) |bytes| try testing.expect(try std.json.validate(arena, bytes));
            try o.returnedCall(arena, "Bash", value.json != null, value.exit_code, value.seconds, text);
        },
        else => {
            var out: std.ArrayList(u8) = .empty;
            const running: Running = .{ .name = "Read", .description = text, .started_ms = 1 };
            try o.yield(arena, &out, 1, "0.1", &.{running}, 0);
            try expectContent(arena, item_type, out.items);
        },
    };
    var out: std.ArrayList(u8) = .empty;
    try o.finish(arena, &out, .{ .failed = text }, "0.1", &.{ "b", "a", "b" });
    try expectContent(arena, item_type, out.items);
}

fn expectContent(arena: std.mem.Allocator, item_type: []const u8, bytes: []const u8) !void {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    if (value == .string) return testing.expect(value.string.len > 0);
    try testing.expect(value.array.items.len > 0);
    for (value.array.items) |item| {
        const kind = item.object.get("type").?.string;
        if (std.mem.eql(u8, kind, item_type)) {
            const text = item.object.get("text").?.string;
            const blank = std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
            try testing.expect(!blank or std.mem.eql(u8, item_type, "input_text"));
        } else if (std.mem.eql(u8, kind, "image")) {
            const source = item.object.get("source").?.object;
            try testing.expectEqualStrings("image/png", source.get("media_type").?.string);
            try expectBase64(source.get("data").?.string);
        } else {
            try testing.expectEqualStrings("input_image", kind);
            const url = item.object.get("image_url").?.string;
            if (!std.ascii.startsWithIgnoreCase(url, "data:")) continue;
            const head = "data:image/png;base64,";
            try testing.expect(std.ascii.startsWithIgnoreCase(url, head));
            try expectBase64(url[head.len..]);
        }
    }
}

/// std's decoder reads `data`.
fn expectBase64(data: []const u8) !void {
    const decoder = std.base64.standard.Decoder;
    const out = try testing.allocator.alloc(u8, try decoder.calcSizeForSlice(data));
    defer testing.allocator.free(out);
    try decoder.decode(out, data);
    try testing.expect(out.len > 0);
}
