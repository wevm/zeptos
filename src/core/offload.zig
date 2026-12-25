//! One `run_on_hand` call: a command the model sends to another hand than the one that runs its
//! turn, with the files of the turn's workspace. The two workspaces are clones of one git
//! repository. The host runs each step on one of the two hands and returns the reply, and this
//! file decides the next step, so every binding runs the same call. It does no I/O.
//!
//! Each step is an `sh.command` call (`src/workspace/delegate.zig`), which every hand already
//! serves, with `offload.sh` as its script. The steps:
//!
//! 1. `snapshot` here writes every file git tracks or does not ignore as a git tree.
//! 2. `have` there names a commit both sides hold, and `pack` here packs the tree without it.
//! 3. `get` here and `put` there move the pack in pieces, since a hand reads frames up to 1 MiB.
//! 4. `run` there brings the workspace to the tree, runs the command, and packs what it changed.
//! 5. `get` there and `put` here move that pack, and `land` here applies it, all or nothing. A
//!    path that also changed here in the meantime keeps its version here, and the model reads
//!    which.
//!
//! Files git ignores never travel, so each hand keeps its own installed packages and build output.
//! The user's index, HEAD, and branches never change on either side. A workspace there with
//! changes of its own refuses the call, and nothing runs. Calls to one workspace wait for each
//! other there.
//!
//! Laws: `specs/017-offload/README.md` (O1 to O6). `Lock.tla` models the lock of the workspace there
//! and `Offload.tla` the steps that a cut call can leave half done. `src/sim/offload.zig` runs the
//! script over real clones and kills it, and `tests/scenarios` runs whole calls (`hand-offload`).
const std = @import("std");
const json = @import("json.zig");
const assert = std.debug.assert;

/// The name of the tool.
pub const tool_name = "run_on_hand";
/// The most bytes of one pack, either way.
const max_pack_bytes = 64 << 20;
/// The bytes of a pack in one piece, as `offload.sh` cuts it.
const piece_bytes = 393_216;
/// The longest command. One argument of a Linux process holds 128 KiB.
const max_command_bytes = 64 << 10;
/// `offload.sh` without its comments and indentation, 5 of its 8 KB, since each step carries it.
const script: []const u8 = blk: {
    @setEvalBranchQuota(100_000);
    const source = @embedFile("offload.sh");
    var text: [source.len]u8 = undefined;
    var len: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " ");
        if (code.len == 0 or code[0] == '#') continue;
        @memcpy(text[len..][0..code.len], code);
        text[len + code.len] = '\n';
        len += code.len + 1;
    }
    const kept = text[0..len].*;
    break :blk &kept;
};

/// A hand the model can name, with what it reads about it.
pub const Described = struct { id: []const u8, description: []const u8 };

/// zeptos's own text.
const description = "Runs a shell command on another machine, with the files of this workspace. " ++
    "Use it for heavy work, such as a full build, a long test suite, or a job that needs more " ++
    "CPU, memory, or another platform than this machine has. Run quick commands and edits with " ++
    "your other tools.\n\nThe files here are copied to that machine first, and the files the " ++
    "command changes are copied back. A file that also changes here in the meantime keeps its " ++
    "version here, and the result names it. Files git ignores, such as installed packages and " ++
    "build output, stay on each machine. The command runs with bash in the workspace's root, " ++
    "and the result holds its exit code and the last 30,000 bytes it printed.\n\nThe machines " ++
    "you can name in `hand`:";

/// The tool's description and its input's JSON Schema, in `arena`.
pub fn definition(
    arena: std.mem.Allocator,
    hands: []const Described,
) error{OutOfMemory}!struct { description: []const u8, input_schema: []const u8 } {
    assert(hands.len > 0);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, description);
    var ids: std.ArrayList(u8) = .empty;
    for (hands, 0..) |hand, i| {
        assert(hand.description.len > 0);
        try text.appendSlice(arena, try arena.print("\n- `{s}`: {s}", .{ hand.id, hand.description }));
        if (i > 0) try ids.append(arena, ',');
        try ids.appendSlice(arena, try quoted(arena, hand.id));
    }
    return .{
        .description = text.items,
        .input_schema = try arena.print("{{\"type\":\"object\",\"properties\":{{" ++
            "\"command\":{{\"type\":\"string\",\"description\":\"The bash command to run.\"}}," ++
            "\"hand\":{{\"type\":\"string\",\"enum\":[{s}]," ++
            "\"description\":\"The machine to run it on.\"}}}}," ++
            "\"required\":[\"command\",\"hand\"],\"additionalProperties\":false}}", .{ids.items}),
    };
}

fn quoted(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: json.Out = .init(try arena.alloc(u8, 6 * text.len + 2));
    out.string(text) catch unreachable;
    return out.written();
}

/// What the model sent, or null when it does not read.
pub const Input = struct {
    command: []const u8,
    hand: []const u8,

    pub fn read(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Input {
        const Fields = struct { command: json.String, hand: json.String };
        const fields = json.parse(Fields, arena, text) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        if (fields.command.value.len == 0) return null;
        return .{ .command = fields.command.value, .hand = fields.hand.value };
    }
};

/// The model's text for an input `Input.read` refuses.
pub const invalid_input = "The input needs `command` and `hand`, both strings.";
/// The model's text for a call to the hand that runs the turn, or to one it cannot name.
pub const own_hand = "This turn already runs on that hand. Run the command with your shell tool.";
pub const unknown_hand = "No hand of that name takes commands.";

pub const Side = enum(u32) { here = 1, there = 2 };

/// What the host does next.
pub const Step = union(enum) {
    /// Run `sh.command` with this input on the hand of `side`, and pass its reply to `next`.
    call: struct { side: Side, input: []const u8 },
    /// The result the model reads.
    done: struct { text: []const u8, is_error: bool },
};

/// One call. Its strings live in the arena given to `init`, and a step's in the arena given to
/// `next`.
pub const Call = struct {
    arena: std.mem.Allocator,
    options: Options,
    phase: enum { start, snapshot, have, pack, get, put, run, get_back, put_back, land, ended } = .start,
    tree: []const u8 = "",
    commit: []const u8 = "",
    result: []const u8 = "",
    /// The pack that travels: its bytes, and the pieces already read.
    bytes: u64 = 0,
    piece: u32 = 0,
    /// The command's own result, once it ran.
    status: u32 = 0,
    output: []const u8 = "",

    pub const Options = struct {
        command: []const u8,
        /// The id of the hand that runs the command.
        hand: []const u8,
        /// The workspaces' directories, as the hands report them.
        here: []const u8,
        there: []const u8,
        /// Names the call's files on both sides. Never repeated.
        key: u64,
    };

    /// The options' strings outlive the call.
    pub fn init(arena: std.mem.Allocator, options: Options) Call {
        assert(options.command.len > 0);
        assert(options.hand.len > 0);
        return .{ .arena = arena, .options = options };
    }

    /// The next step, given the reply to the last one, whose `failed` marks a call the hand did
    /// not answer with a command's end. The first call passes no reply.
    pub fn next(
        self: *Call,
        arena: std.mem.Allocator,
        reply: []const u8,
        failed: bool,
    ) error{OutOfMemory}!Step {
        assert(self.phase != .ended);
        if (self.phase == .start) {
            if (self.options.command.len > max_command_bytes)
                return self.end("The command is longer than 64 KiB.", true);
            return self.call(arena, .snapshot, .here, "snapshot", &.{try self.ref(arena)}, "");
        }
        if (failed) return self.fail(arena, reply);
        const Reply = struct { status: json.Uint(u32), stdout: json.String };
        const ran = json.parse(Reply, arena, reply) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.fail(arena, "It sent a reply that does not read."),
        };
        const text = ran.stdout.value;
        const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
        const line = text[0..line_end];
        const rest = text[@min(line_end + 1, text.len)..];
        if (std.mem.startsWith(u8, line, "error ")) {
            // Every error of `run` comes before the command starts.
            if (self.phase == .run) self.phase = .put;
            return self.fail(arena, line["error ".len..]);
        }
        if (ran.status.value != 0 or !std.mem.startsWith(u8, line, "ok"))
            return self.fail(arena, if (text.len > 0) text else "bash could not run there.");
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        return self.advance(arena, &fields, rest) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unreadable => self.fail(arena, "It sent a reply that does not read."),
        };
    }

    const Fields = std.mem.TokenIterator(u8, .scalar);

    fn advance(
        self: *Call,
        arena: std.mem.Allocator,
        fields: *Fields,
        rest: []const u8,
    ) error{ OutOfMemory, Unreadable }!Step {
        const limit = std.fmt.comptimePrint("{d}", .{max_pack_bytes});
        switch (self.phase) {
            .start, .ended => unreachable,
            .snapshot => {
                self.tree = try self.object(fields);
                return self.call(arena, .have, .there, "have", &.{}, rest);
            },
            .have => {
                const base = try self.object(fields);
                return self.call(arena, .pack, .here, "pack", &.{ self.tree, base, limit }, "");
            },
            .pack => {
                self.commit = try self.object(fields);
                self.bytes = try number(fields);
                self.piece = 0;
                return self.send(arena, rest);
            },
            .get => return self.send(arena, rest),
            .put => return self.get(arena, .get, .here),
            .run => {
                self.status = std.math.cast(u32, try number(fields)) orelse return error.Unreadable;
                const total = try number(fields);
                self.result = try self.object(fields);
                const bytes = fields.next() orelse return error.Unreadable;
                var lines = std.mem.splitScalar(u8, rest, '\n');
                self.output = try self.printed(lines.first(), total);
                if (std.mem.eql(u8, bytes, "-1"))
                    return self.fail(arena, "git could not read the workspace there.");
                self.bytes = std.fmt.parseInt(u64, bytes, 10) catch return error.Unreadable;
                if (self.bytes > max_pack_bytes) return self.fail(arena, try arena.print(
                    "They take {d} bytes compressed, above the limit of {s}.",
                    .{ self.bytes, limit },
                ));
                self.piece = 0;
                return self.sendBack(arena, lines.next() orelse "");
            },
            .get_back => return self.sendBack(arena, rest),
            .put_back => return self.get(arena, .get_back, .there),
            .land => return self.finish(rest),
        }
    }

    /// Passes piece `data` of the pack on, the last with the command.
    fn send(self: *Call, arena: std.mem.Allocator, data: []const u8) error{OutOfMemory}!Step {
        self.piece += 1;
        if (self.more()) return self.call(arena, .put, .there, "put", &.{}, data);
        const limit = std.fmt.comptimePrint("{d}", .{max_pack_bytes});
        const args: []const []const u8 = &.{ self.commit, limit, self.options.command };
        return self.call(arena, .run, .there, "run", args, data);
    }

    /// Passes piece `data` of the changes back, the last with the step that applies them.
    fn sendBack(self: *Call, arena: std.mem.Allocator, data: []const u8) error{OutOfMemory}!Step {
        self.piece += 1;
        if (self.more()) return self.call(arena, .put_back, .here, "put", &.{}, data);
        const args: []const []const u8 = &.{ try self.ref(arena), self.tree, self.result };
        return self.call(arena, .land, .here, "land", args, data);
    }

    fn more(self: *const Call) bool {
        assert(self.bytes <= max_pack_bytes);
        return @as(u64, self.piece) * piece_bytes < self.bytes;
    }

    fn get(
        self: *Call,
        arena: std.mem.Allocator,
        phase: @FieldType(Call, "phase"),
        side: Side,
    ) error{OutOfMemory}!Step {
        assert(self.more());
        return self.call(arena, phase, side, "get", &.{try arena.print("{d}", .{self.piece})}, "");
    }

    /// The hand's id as a ref's name.
    fn ref(self: *const Call, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return arena.print("{x}", .{std.hash.Wyhash.hash(0, self.options.hand)});
    }

    /// The next field, a git object's id, kept for the call.
    fn object(self: *Call, fields: *Fields) error{ OutOfMemory, Unreadable }![]const u8 {
        const id = fields.next() orelse return error.Unreadable;
        // SHA-1 or SHA-256.
        if (id.len != 40 and id.len != 64) return error.Unreadable;
        for (id) |c| if (!std.ascii.isHex(c)) return error.Unreadable;
        return self.arena.dupe(u8, id);
    }

    fn number(fields: *Fields) error{Unreadable}!u64 {
        const text = fields.next() orelse return error.Unreadable;
        return std.fmt.parseInt(u64, text, 10) catch error.Unreadable;
    }

    /// What the command printed, `encoded` its end and `total` the bytes of all of it.
    fn printed(
        self: *Call,
        encoded: []const u8,
        total: u64,
    ) error{ OutOfMemory, Unreadable }![]const u8 {
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(encoded) catch return error.Unreadable;
        const bytes = try self.arena.alloc(u8, size);
        decoder.decode(bytes, encoded) catch return error.Unreadable;
        // The cut can split a character, whose rest goes too.
        var start: u32 = 0;
        if (total > size) while (start < @min(3, size) and bytes[start] & 0xc0 == 0x80) {
            start += 1;
        };
        // JSON holds only UTF-8, and a command can print any byte.
        const tail = bytes[start..];
        if (!std.unicode.utf8ValidateSlice(tail)) for (tail) |*c| {
            if (c.* >= 0x80) c.* = '?';
        };
        const text = std.mem.trimEnd(u8, tail, "\n");
        if (total <= size) return text;
        return self.arena.print("[{d} earlier bytes not shown]\n{s}", .{ total - size, text });
    }

    fn call(
        self: *Call,
        arena: std.mem.Allocator,
        phase: @FieldType(Call, "phase"),
        side: Side,
        name: []const u8,
        args: []const []const u8,
        stdin: []const u8,
    ) error{OutOfMemory}!Step {
        self.phase = phase;
        const root = if (side == .here) self.options.here else self.options.there;
        const key = std.fmt.hex(self.options.key);
        const head = [_][]const u8{ "bash", "-c", script, "zeptos", name, root, &key };
        var size: usize = stdin.len + 64;
        for (head) |arg| size += 6 * arg.len + 3;
        for (args) |arg| size += 6 * arg.len + 3;
        // A piece is base64, and the commits of a snapshot are one line each.
        size += 6 * std.mem.count(u8, stdin, "\n");
        var out: json.Out = .init(try arena.alloc(u8, size));
        out.raw("{\"argv\":[") catch unreachable;
        for (head, 0..) |arg, i| {
            if (i > 0) out.byte(',') catch unreachable;
            out.string(arg) catch unreachable;
        }
        for (args) |arg| {
            out.byte(',') catch unreachable;
            out.string(arg) catch unreachable;
        }
        out.raw("],\"stdin\":") catch unreachable;
        out.string(stdin) catch return error.OutOfMemory;
        out.byte('}') catch return error.OutOfMemory;
        return .{ .call = .{ .side = side, .input = out.written() } };
    }

    /// Ends the call on `reason`. Once the command ran, its output comes first.
    fn fail(self: *Call, arena: std.mem.Allocator, reason: []const u8) error{OutOfMemory}!Step {
        const text = std.mem.trimEnd(u8, reason, " \n");
        const hand = self.options.hand;
        return switch (self.phase) {
            .start, .ended => unreachable,
            .snapshot, .pack, .get => self.end(try arena.print(
                "The command did not run, since this workspace could not be copied. {s}",
                .{text},
            ), true),
            .have, .put => self.end(try arena.print(
                "The command did not run on {s}. {s}",
                .{ hand, text },
            ), true),
            .run => if (self.result.len == 0) self.end(
                try arena.print("{s} could not complete the call. {s}", .{ hand, text }),
                true,
            ) else self.lost(arena, text),
            .get_back, .put_back, .land => self.lost(arena, text),
        };
    }

    fn lost(self: *Call, arena: std.mem.Allocator, reason: []const u8) error{OutOfMemory}!Step {
        return self.end(try arena.print(
            "{s}\n\nThe files the command changed on {s} did not reach this workspace. {s}",
            .{ try self.outcome(arena), self.options.hand, reason },
        ), true);
    }

    fn outcome(self: *const Call, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const output = if (self.output.len > 0) self.output else "(no output)";
        if (self.status == 0) return output;
        return arena.print("Exit code {d}\n{s}", .{ self.status, output });
    }

    fn finish(self: *Call, report: []const u8) error{OutOfMemory}!Step {
        const files = std.mem.trimEnd(u8, report, "\n");
        const text = try self.arena.print("{s}{s}{s}", .{
            try self.outcome(self.arena),
            if (files.len > 0) "\n" else "",
            files,
        });
        return self.end(text, self.status != 0);
    }

    fn end(self: *Call, text: []const u8, is_error: bool) Step {
        assert(text.len > 0);
        self.phase = .ended;
        return .{ .done = .{ .text = text, .is_error = is_error } };
    }
};
