//! Compares a core with the executable model of its Lean proof. A lab writes one line of events per
//! case and one line of the core's answers, and `compare` requires the model to print the same
//! lines. The proof then speaks about the function that the lab ran.
const std = @import("std");
const assert = std.debug.assert;

/// The files `lean --run` needs, from a lab's arguments: `lab LEAN FILE`.
pub const Model = struct {
    lean: []const u8,
    file: []const u8,

    pub fn init(arena: std.mem.Allocator, args: std.process.Args) !Model {
        const list = try args.toSlice(arena);
        if (list.len != 3) {
            std.debug.print("usage: {s} LEAN FILE.lean\n", .{list[0]});
            std.process.exit(2);
        }
        return .{ .lean = list[1], .file = list[2] };
    }

    /// Runs the model on `cases` and exits 1 at the first line that differs from `expected`.
    pub fn compare(
        self: Model,
        arena: std.mem.Allocator,
        io: std.Io,
        lines: struct { cases: []const u8, expected: []const u8 },
    ) !void {
        assert(lines.cases.len > 0);
        assert(std.mem.endsWith(u8, lines.cases, "\n"));
        // Planted bugs run side by side, so each run names its own file.
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const path = try arena.print("/tmp/zeptos-lean-{x}.txt", .{nonce});
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(io, .{ .sub_path = path, .data = lines.cases });
        defer cwd.deleteFile(io, path) catch {};
        // The proofs take most of a long file's time, and `proofs_check.sh` checks them. The
        // model runs without them.
        const file = try cwd.readFileAlloc(io, self.file, arena, .limited(16 << 20));
        const model_len = std.mem.indexOf(u8, file, "\n/-! # Proofs") orelse file.len;
        const model = try arena.print("/tmp/zeptos-lean-{x}.lean", .{nonce});
        try cwd.writeFile(io, .{ .sub_path = model, .data = file[0..model_len] });
        defer cwd.deleteFile(io, model) catch {};
        const result = try std.process.run(arena, io, .{
            .argv = &.{ self.lean, "--run", model, path },
            .stdout_limit = .limited(1 << 30),
        });
        if (!result.term.success()) {
            std.debug.print("lean failed: {s}{s}\n", .{ result.stdout, result.stderr });
            std.process.exit(1);
        }

        var cases = std.mem.splitScalar(u8, lines.cases, '\n');
        var expected = std.mem.splitScalar(u8, lines.expected, '\n');
        var actual = std.mem.splitScalar(u8, result.stdout, '\n');
        var count: u32 = 0;
        while (cases.next()) |case| {
            const core = expected.next() orelse "";
            const answer = actual.next() orelse "";
            if (!std.mem.eql(u8, core, answer)) {
                std.debug.print("MISMATCH on {s}\n  core:  {s}\n  model: {s}\n", .{ case, core, answer });
                std.process.exit(1);
            }
            if (case.len > 0) count += 1;
        }
        assert(count > 0);
        assert(actual.next() == null);
        std.debug.print("differential: {d} cases, the core equals the Lean model\n", .{count});
    }
};
