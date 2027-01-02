//! Asks on the terminal whether a call that `--permission-mode ask` gates may run. The question
//! goes to the controlling terminal, `/dev/tty`, not to stdin or stdout, which a pipe may hold.
//! Without one, as in CI, `open` answers null and the drive loop denies each gated call.
//!
//! The question shows the whole input, since a person who approves a cut one approves what the
//! cut hides. What the model wrote reaches the terminal without control characters, so it cannot
//! move the cursor over the question.
const builtin = @import("builtin");
const std = @import("std");
const host = @import("host");

const Call = host.drive.Call;
const File = std.Io.File;

/// `TCIFLUSH`, which names what a terminal received and no one read yet.
const input_queue = if (builtin.os.tag == .linux) 0 else 1;
extern "c" fn tcflush(fd: c_int, queue: c_int) c_int;

/// The tools a person may allow for the rest of the run.
const max_allowed = 64;

pub const Terminal = struct {
    io: std.Io,
    tty: File,
    /// One question at a time, since each agent of a tree asks on a thread of its own.
    mutex: std.Io.Mutex = .init,
    /// The tools that `always` allowed, by a hash of the name. `ask` appends under `mutex`, and
    /// reads what `allowed_count` covers without it.
    allowed: [max_allowed]u64 = @splat(0),
    allowed_count: std.atomic.Value(u32) = .init(0),

    /// The terminal that started `zeptos`, or null without one.
    pub fn open(io: std.Io) ?Terminal {
        const tty = std.Io.Dir.cwd().openFile(io, "/dev/tty", .{ .mode = .read_write }) catch
            return null;
        return .{ .io = io, .tty = tty };
    }

    pub fn close(t: *Terminal) void {
        t.tty.close(t.io);
        t.* = undefined;
    }

    pub fn permit(t: *Terminal) host.drive.Permit {
        return .{ .io = t.io, .ctx = t, .call = ask };
    }

    const denied = "The user denied this tool call.";

    /// Null if the person allows `call`. An unreadable terminal and any answer but yes deny it.
    fn ask(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, call: Call) ?[]const u8 {
        const t: *Terminal = @ptrCast(@alignCast(ctx));
        std.debug.assert(call.name.len > 0);
        const name = std.hash.Wyhash.hash(0, call.name);
        // An allowed tool does not wait for another agent's question.
        if (t.allows(name)) return null;
        t.mutex.lock(t.io) catch {
            t.io.recancel();
            return denied;
        };
        defer t.mutex.unlock(t.io);
        // The question before this one may have allowed the tool.
        if (t.allows(name)) return null;
        t.drop();
        t.question(call) catch return denied;
        const answer = t.line() catch |err| {
            if (err == error.Canceled) t.io.recancel();
            return denied;
        };
        switch (answer) {
            'y', 'Y' => return null,
            'a', 'A' => {
                const count = t.allowed_count.load(.monotonic);
                if (count < max_allowed) {
                    t.allowed[count] = name;
                    t.allowed_count.store(count + 1, .release);
                }
                return null;
            },
            else => return denied,
        }
    }

    fn allows(t: *const Terminal, name: u64) bool {
        const count = t.allowed_count.load(.acquire);
        std.debug.assert(count <= max_allowed);
        return std.mem.indexOfScalar(u64, t.allowed[0..count], name) != null;
    }

    /// Drops what was typed before the question, which cannot answer it. `poll` reads no terminal
    /// on macOS, so a poll and a read would block there.
    fn drop(t: *Terminal) void {
        std.debug.assert(t.tty.handle >= 0);
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.ioctl(t.tty.handle, std.os.linux.T.CFLSH, input_queue);
        } else _ = tcflush(t.tty.handle, input_queue);
    }

    fn question(t: *Terminal, call: Call) !void {
        var buffer: [1024]u8 = undefined;
        var writer = t.tty.writerStreaming(t.io, &buffer);
        const out = &writer.interface;
        try out.writeAll("\nzeptos: may ");
        try plain(out, call.name);
        try out.writeAll(" run?\n  ");
        try plain(out, call.input);
        try out.writeAll("\n[y]es, [a]lways this tool, [N]o: ");
        try out.flush();
    }

    /// The first character of the next line, or 0 for an empty one or the end of the terminal.
    fn line(t: *Terminal) !u8 {
        var first: u8 = 0;
        var buffer: [256]u8 = undefined;
        // A terminal's line is at most 4096 bytes, so its end comes within the bound.
        for (0..64) |_| {
            const got = try t.tty.readStreaming(t.io, &.{&buffer});
            if (got == 0) return 0;
            if (first == 0) first = buffer[0];
            if (buffer[got - 1] == '\n') return if (first == '\n') 0 else first;
        }
        return 0;
    }
};

/// Writes JSON text for a person: the escape `\n` breaks the line, and a control character, also
/// one of the C1 set that some terminals obey, shows as `?`.
fn plain(out: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    // Each step takes a byte or more, so the loop ends with the text.
    while (i < text.len) {
        const c = text[i];
        const next: u8 = if (i + 1 < text.len) text[i + 1] else 0;
        if (c == '\\' and next == 'n') {
            try out.writeAll("\n  ");
            i += 2;
        } else if (c == '\\') {
            try out.writeAll(text[i..@min(i + 2, text.len)]);
            i += 2;
        } else if (c == 0xc2 and next >= 0x80 and next < 0xa0) {
            try out.writeByte('?');
            i += 2;
        } else {
            try out.writeByte(if (std.ascii.isControl(c)) '?' else c);
            i += 1;
        }
    }
}
