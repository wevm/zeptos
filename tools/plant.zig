//! Plants the recorded bugs of the Blood sources. One build holds them all, and a number in the environment picks
//! one, so a bug costs a run of a built program and not a build.
//!
//! Usage:
//!   plant build labs|TARGET <dir> <out> [--shard I/N] <mutations.json>...
//!   plant run <mutations.json> INDEX NUMBER [--lab | --model] OPTIONS (-- <command...>)...
//!   plant clean <name> OPTIONS (-- <command...>)...
//!
//! OPTIONS are `--test TEXT`, `--lock FILE`, and `--env NAME=VALUE`, which may repeat.
//!
//! `build` writes a copy of the sources to `<dir>`, whose `tests/labs/build.sh` or `tools/built.sh` builds the program of
//! the labs, or the library for TARGET, with every bug. A function or a constant that a bug changes gets a second form beside the first. So
//! does each function between it and an **entry**, which is the nearest function that can read the number. The first line
//! of an entry picks the form. A labs program has one entry, its `main`. In the library, each function that takes the
//! engine is one, and each export is one. The C half reads the number from `ZEPTOS_PLANT`, and 0 is no bug.
//!
//! Calls are found by name, so a call that the tool misses leaves a bug out, which then counts as missed. A call that
//! it takes for another does not compile. Neither hides a bug.
//!
//! The bugs of a run take the numbers 1, 2, and on, over every row of the tables in the order of the arguments.
//! `build.zig` counts the same way.
//!
//! `run` runs the commands with bug NUMBER, which is row INDEX of the table, until one fails, and fails when none does.
//! With `--lab` a row that names an integration check in `check` may pass. A row of another module than the table's is
//! left to that check, unless `--linked` says that the lab links the library. With `--model` a row with an `unmodeled`
//! is left out. With `--test` the program is a Zig test program, and the test whose name holds TEXT must fail. `clean`
//! requires the commands to pass without a bug.
//!
//! The script `src/core/offload.sh` may hold bugs too, since the library embeds it. Bugs in Zig and Lean files are
//! `tools/mutate.zig`'s.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The variable that the built programs read.
const variable = "ZEPTOS_PLANT";

const Row = struct {
    id: []const u8,
    breaks: []const u8,
    find: []const u8,
    replace: []const u8,
    file: []const u8 = "",
    check: []const []const u8 = &.{},
    @"unreachable": []const u8 = "",
    unmodeled: []const u8 = "",
};

const Table = struct { about: []const u8 = "", file: []const u8, code: []const Row };

const Form = enum { labs, library };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const words = try arena.alloc([]const u8, args.len - 1);
    for (args[1..], words) |arg, *word| word.* = arg;
    if (words.len >= 4 and std.mem.eql(u8, words[0], "build"))
        return build(arena, init.io, words[1], words[2], words[3], words[4..]);
    if (words.len >= 2 and std.mem.eql(u8, words[0], "clean"))
        return clean(arena, init.io, init.environ_map, try .parse(arena, words[2..]), words[1]);
    if (words.len >= 4 and std.mem.eql(u8, words[0], "run"))
        return run(arena, init.io, init.environ_map, words[1..]);
    return usage();
}

fn usage() noreturn {
    std.debug.print("usage: plant build|run|clean ..., as the first lines of tools/plant.zig say\n", .{});
    std.process.exit(2);
}

fn readTable(arena: Allocator, io: std.Io, path: []const u8) !Table {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    return std.json.parseFromSliceLeaky(Table, arena, text, .{});
}

fn fileOf(table: Table, row: Row) []const u8 {
    return if (row.file.len > 0) row.file else table.file;
}

/// Whether two files lie in one directory, which is a module of Blood.
fn sameModule(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.dirname(a) orelse "", std.fs.path.dirname(b) orelse "");
}

/// The script that the library embeds, and its copy beside the C file that does.
const offload = "src/core/offload.sh";
const embedded = "src/capi/offload{s}.sh.inc";

/// Whether the tool can plant a bug in `file`.
fn isOurs(file: []const u8) bool {
    return isBlood(file) or std.mem.eql(u8, file, offload);
}

fn isBlood(file: []const u8) bool {
    return std.mem.endsWith(u8, file, ".blood");
}

// The run of a bug.

/// The commands of a check, and how each runs.
const Check = struct {
    lab: bool = false,
    /// Whether the lab links the library, whose build holds the bugs of every file.
    linked: bool = false,
    model: bool = false,
    /// The Zig test that must fail.
    @"test": []const u8 = "",
    /// Checks with one lock run one at a time, since a scenario uses a fixed folder.
    lock: []const u8 = "",
    env: []const []const u8 = &.{},
    commands: []const []const []const u8 = &.{},

    fn parse(arena: Allocator, words: []const []const u8) !Check {
        var out: Check = .{};
        var env: std.ArrayList([]const u8) = .empty;
        var commands: std.ArrayList([]const []const u8) = .empty;
        var at: usize = 0;
        while (at < words.len) : (at += 1) {
            const word = words[at];
            if (std.mem.eql(u8, word, "--")) {
                const start = at + 1;
                while (at + 1 < words.len and !std.mem.eql(u8, words[at + 1], "--")) at += 1;
                try commands.append(arena, words[start .. at + 1]);
            } else if (std.mem.eql(u8, word, "--lab")) {
                out.lab = true;
            } else if (std.mem.eql(u8, word, "--linked")) {
                out.linked = true;
            } else if (std.mem.eql(u8, word, "--model")) {
                out.model = true;
            } else {
                at += 1;
                if (at == words.len) usage();
                if (std.mem.eql(u8, word, "--test")) out.@"test" = words[at] else //
                if (std.mem.eql(u8, word, "--lock")) out.lock = words[at] else //
                if (std.mem.eql(u8, word, "--env")) try env.append(arena, words[at]) else usage();
            }
        }
        if (commands.items.len == 0) usage();
        out.env = env.items;
        out.commands = commands.items;
        return out;
    }

    /// Runs the commands with bug `number` until one fails. Returns what shows the failure, or null.
    fn fails(
        self: Check,
        arena: Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        number: u32,
    ) !?[]const u8 {
        assert(self.commands.len > 0);
        var env = try environ.clone(arena);
        try env.put(variable, try arena.print("{d}", .{number}));
        for (self.env) |entry| {
            const equals = std.mem.indexOfScalar(u8, entry, '=') orelse usage();
            try env.put(entry[0..equals], entry[equals + 1 ..]);
        }
        const lock = if (self.lock.len > 0)
            try std.Io.Dir.cwd().createFile(io, self.lock, .{ .truncate = false, .lock = .exclusive })
        else
            null;
        defer if (lock) |file| file.close(io);
        for (self.commands) |command| {
            const result = try std.process.run(arena, io, .{
                .argv = command,
                .environ_map = &env,
                .stdout_limit = .limited(64 << 20),
                .stderr_limit = .limited(64 << 20),
            });
            if (result.term.success()) continue;
            const text = try arena.print("{s}{s}", .{ result.stderr, result.stdout });
            if (self.@"test".len == 0) return try shown(arena, text, result.term);
            if (try failedTest(arena, text, self.@"test")) |line| return line;
        }
        return null;
    }
};

/// The line that best shows why a command failed.
fn shown(arena: Allocator, text: []const u8, term: std.process.Child.Term) ![]const u8 {
    var first: []const u8 = "";
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (first.len == 0) first = line;
        // Replay names each case that holds, and a case can expect a failure.
        if (std.mem.startsWith(u8, line, "ok ")) continue;
        for ([_][]const u8{ "MISMATCH", "FAIL", "failed", "panic", "trap" }) |word|
            if (std.mem.indexOf(u8, line, word) != null) return clip(line);
    }
    return if (first.len > 0) clip(first) else arena.print("it ended with {any}", .{term});
}

fn clip(line: []const u8) []const u8 {
    return line[0..@min(line.len, 200)];
}

/// The verdict of the test whose name holds `name`, when it failed. A test writes its errors between its name and its
/// verdict, and a trap leaves it without one. The failure of another test shows nothing.
fn failedTest(arena: Allocator, text: []const u8, name: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const title = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, name) != null) break line;
    } else return try arena.print("no test is named {s}", .{name});
    var line: ?[]const u8 = title;
    while (line) |words| : (line = lines.next()) {
        for ([_][]const u8{ "OK", "SKIP" }) |word| if (isVerdict(words, word)) return null;
        if (isVerdict(words, "FAIL"))
            return try arena.print("{s}: {s}", .{ clip(title), clip(words) });
    }
    return try arena.print("{s}: no verdict", .{clip(title)});
}

fn isVerdict(line: []const u8, word: []const u8) bool {
    if (std.mem.startsWith(u8, line, word)) return true;
    const dots = std.mem.indexOf(u8, line, "...") orelse return false;
    return std.mem.startsWith(u8, line[dots + 3 ..], word);
}

fn clean(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    checks: Check,
    name: []const u8,
) !void {
    const wrong = try checks.fails(arena, io, environ, 0) orelse return;
    std.debug.print("FAIL {s} does not pass without a bug: {s}\n", .{ name, wrong });
    std.process.exit(1);
}

fn run(
    arena: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    words: []const []const u8,
) !void {
    const table = try readTable(arena, io, words[0]);
    const index = try std.fmt.parseInt(u32, words[1], 10);
    const number = try std.fmt.parseInt(u32, words[2], 10);
    assert(number > index);
    if (index >= table.code.len) usage();
    const checks: Check = try .parse(arena, words[3..]);
    const row = table.code[index];
    const named = try std.mem.join(arena, " ", row.check);
    if (checks.model and row.unmodeled.len > 0) {
        std.debug.print("ok   {s} ({s}) not modeled: {s}\n", .{ row.id, row.breaks, row.unmodeled });
        return;
    }
    const file = fileOf(table, row);
    const left = checks.lab and row.check.len > 0;
    const other = !checks.linked and !sameModule(file, table.file);
    if ((left or checks.model and row.check.len > 0) and other) {
        std.debug.print("ok   {s} ({s}) in {s}, left to zig build {s}\n", .{ row.id, row.breaks, file, named });
        return;
    }
    if (!isOurs(file)) {
        std.debug.print("FAIL {s}: {s} is no Blood file\n", .{ row.id, file });
        std.process.exit(1);
    }
    if (try checks.fails(arena, io, environ, number)) |wrong| {
        std.debug.print("ok   {s} ({s}) caught: {s}\n", .{ row.id, row.breaks, wrong });
        return;
    }
    if (left) {
        std.debug.print(
            "ok   {s} ({s}) not seen by this check, caught by zig build {s} instead\n",
            .{ row.id, row.breaks, named },
        );
        return;
    }
    std.debug.print("FAIL {s} ({s}): no check caught it\n", .{ row.id, row.breaks });
    std.process.exit(1);
}

// The copy of the sources.

/// A function or a constant of the sources.
const Item = struct {
    file: u32,
    namespace: []const u8,
    /// The name as it stands, such as `step` or `State.terminal`.
    name: []const u8,
    /// The name after its type, such as `terminal`.
    last: []const u8,
    constant: bool,
    exported: bool,
    /// Its attributes, each on a line, without the one of an export.
    attributes: []const u8,
    /// Where its text starts and ends in the file, without the attributes.
    start: usize,
    end: usize,
    /// Of a function: each parameter, and where its signature and its body start, after the brackets.
    params: []const []const u8 = &.{},
    signature: usize = 0,
    body: usize = 0,
    /// Where the list of the services that it needs starts, after the brace.
    needs: ?usize = null,
    fallible: bool = false,

    /// The type that `name` belongs to, or "".
    fn owner(self: Item) []const u8 {
        return if (self.last.len == self.name.len) "" else self.name[0 .. self.name.len - self.last.len - 1];
    }

    fn isMethod(self: Item) bool {
        if (self.owner().len == 0 or self.params.len == 0) return false;
        return std.mem.eql(u8, typeOf(self.params[0]), self.owner());
    }
};

const File = struct { path: []const u8, text: []const u8 };

/// A change of one file: `text` goes to `at`.
const Insert = struct { file: u32, at: usize, text: []const u8 };

const Copier = struct {
    arena: Allocator,
    form: Form,
    files: std.ArrayList(File) = .empty,
    items: std.ArrayList(Item) = .empty,
    inserts: std.ArrayList(Insert) = .empty,
    /// The type of each field, by its name and by `namespace.Struct.name`. A name has null when two structs give it
    /// different ones.
    fields: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    /// How many types have a method of each name.
    methods: std.StringHashMapUnmanaged(u32) = .empty,
    /// The types that have a method, each with its namespace, such as `core.tree.State`.
    owners: std.StringHashMapUnmanaged(void) = .empty,
    namespaces: std.StringHashMapUnmanaged(void) = .empty,
    /// The items whose text holds each word, in order, so a search for callers reads no other text.
    mentions: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// The bugs of the script that the library embeds.
    scripts: std.ArrayList(u32) = .empty,

    /// Plants one row: a second form of what it changes, and of all that leads there from an entry.
    fn plant(self: *Copier, number: u32, row: Row, path: []const u8) !void {
        const changes = try self.home(row, path);
        var reached: std.ArrayList(u32) = .empty;
        try reached.append(self.arena, changes);
        var entries: u32 = 0;
        var at: usize = 0;
        while (at < reached.items.len) : (at += 1) {
            const target = reached.items[at];
            if (self.entry(self.items.items[target]) != null) {
                entries += 1;
                continue;
            }
            const mentions: []const u32 = if (self.mentions.get(self.items.items[target].last)) |list| list.items else &.{};
            for (mentions) |index| {
                const item = self.items.items[index];
                if (std.mem.indexOfScalar(u32, reached.items, index) != null) continue;
                if (try self.next(item, self.items.items[target], self.textOf(item), 0) == null) continue;
                try reached.append(self.arena, index);
            }
        }
        if (entries == 0) {
            // A lab reaches what no host does, and its run then reports the bug as missed.
            if (row.@"unreachable".len > 0) return;
            // No lab runs a bug that its table calls unmodeled.
            if (self.form == .labs and row.unmodeled.len > 0) return;
            std.debug.print("plant: {s}: no entry leads to {s}\n", .{ row.id, self.items.items[changes].name });
            return error.NoEntry;
        }
        for (reached.items) |index| {
            const item = self.items.items[index];
            const text = self.textOf(item);
            try self.second(number, item, reached.items, if (index == changes)
                try std.mem.replaceOwned(u8, self.arena, text, row.find, row.replace)
            else
                text);
        }
    }

    /// The item whose text holds the row's `find`, which the file has once.
    fn home(self: *Copier, row: Row, path: []const u8) !u32 {
        const file = for (self.files.items, 0..) |file, index| {
            if (std.mem.eql(u8, file.path, path)) break @as(u32, @intCast(index));
        } else {
            std.debug.print("plant: {s}: the program has no {s}\n", .{ row.id, path });
            return error.NoFile;
        };
        const text = self.files.items[file].text;
        const count = std.mem.count(u8, text, row.find);
        if (count != 1) {
            std.debug.print("plant: {s}: find text occurs {d} times in {s}, want 1\n", .{ row.id, count, path });
            return error.NoMatch;
        }
        const from = std.mem.indexOf(u8, text, row.find).?;
        for (self.items.items, 0..) |item, index|
            if (item.file == file and item.start <= from and from + row.find.len <= item.end)
                return @intCast(index);
        std.debug.print("plant: {s} changes no function or constant of {s}\n", .{ row.id, path });
        return error.NoItem;
    }

    fn textOf(self: *const Copier, item: Item) []const u8 {
        return self.files.items[item.file].text[item.start..item.end];
    }

    /// How an entry reads the number, or null when `item` is none.
    fn entry(self: *const Copier, item: Item) ?[]const u8 {
        if (item.constant) return null;
        if (self.form == .labs)
            return if (std.mem.eql(u8, item.namespace, "labs") and std.mem.eql(u8, item.name, "main")) "planted()" else null;
        if (item.exported) return "Planted.number()";
        for (item.params) |param| {
            if (!std.mem.eql(u8, typeOf(param), "Engine")) continue;
            const name = param[0..std.mem.indexOfScalar(u8, param, ':').?];
            const space = std.mem.lastIndexOfScalar(u8, name, ' ');
            return self.arena.print("{s}.limits.plant", .{name[if (space) |i| i + 1 else 0..]}) catch null;
        }
        return null;
    }

    /// Writes the second form of `item`, whose text with the bug is `text`, and the switch of an entry.
    fn second(self: *Copier, number: u32, item: Item, reached: []const u32, text: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        try out.append(self.arena, '\n');
        try out.appendSlice(self.arena, item.attributes);
        var at: usize = 0;
        while (try self.nearest(item, reached, text, at)) |found| {
            try out.appendSlice(self.arena, text[at..found]);
            try out.print(self.arena, "_planted_{d}", .{number});
            at = found;
        }
        try out.print(self.arena, "{s}\n", .{text[at..]});
        try self.inserts.append(self.arena, .{
            .file = item.file,
            .at = self.files.items[item.file].text.len,
            .text = out.items,
        });
        const reads = self.entry(item) orelse return;
        var call: std.ArrayList(u8) = .empty;
        try call.print(self.arena, "\n    if {s} == {d} {{ return {s}_planted_{d}(", .{ reads, number, item.name, number });
        for (item.params, 0..) |param, index| {
            const name = param[0..std.mem.indexOfScalar(u8, param, ':').?];
            try call.print(self.arena, "{s}{s}", .{ if (index > 0) ", " else "", name });
        }
        try call.print(self.arena, "){s} }}\n", .{if (item.fallible) "?" else ""});
        try self.inserts.append(self.arena, .{ .file = item.file, .at = item.body, .text = call.items });
        if (self.form == .library and item.exported) try self.needNumber(item);
    }

    /// Lets an export call the C half for the number.
    fn needNumber(self: *Copier, item: Item) !void {
        const insert: Insert = .{
            .file = item.file,
            .at = item.needs orelse item.body - 1,
            .text = if (item.needs != null) " Planted," else "needs { Planted } ",
        };
        for (self.inserts.items) |known|
            if (known.file == insert.file and known.at == insert.at and std.mem.eql(u8, known.text, insert.text)) return;
        try self.inserts.append(self.arena, insert);
    }

    /// Inserts `text` after the one `mark` in the file at `path`.
    fn after(self: *Copier, path: []const u8, mark: []const u8, text: []const u8) !void {
        for (self.files.items, 0..) |file, index| {
            if (!std.mem.eql(u8, file.path, path)) continue;
            if (std.mem.count(u8, file.text, mark) != 1) break;
            const at = std.mem.find(u8, file.text, mark).? + mark.len;
            return self.inserts.append(self.arena, .{ .file = @intCast(index), .at = at, .text = text });
        }
        std.debug.print("plant: {s} does not hold once: {s}\n", .{ path, mark });
        return error.NoMatch;
    }

    /// Where the next name of a reached item ends in `text`, from `at`: its own name, or one that it calls.
    fn nearest(self: *Copier, item: Item, reached: []const u32, text: []const u8, at: usize) !?usize {
        var out: ?usize = null;
        for (reached) |index| {
            const target = self.items.items[index];
            var found = try self.next(item, target, text, at);
            if (at == 0 and target.start == item.start and target.file == item.file)
                found = std.mem.indexOf(u8, text, item.name).? + item.name.len;
            if (found) |end| out = @min(out orelse end, end);
        }
        return out;
    }

    /// Where the next use of `target` in `text`, a text of `item`, ends, from `at`.
    fn next(self: *Copier, item: Item, target: Item, text: []const u8, at: usize) !?usize {
        var from = at;
        while (std.mem.findPos(u8, text, from, target.last)) |start| {
            const end = start + target.last.len;
            from = end;
            if (start > 0 and isWord(text[start - 1])) continue;
            if (end < text.len and isWord(text[end])) continue;
            if (end < text.len and !target.constant and text[end] != '(' and text[end] != '<') continue;
            if (self.uses(item, target, text, start)) return end;
        }
        return null;
    }

    /// Whether the name at `start` in a text of `item` is `target`, as far as its text shows.
    fn uses(self: *Copier, item: Item, target: Item, text: []const u8, start: usize) bool {
        var first = start;
        while (first > 0 and (isWord(text[first - 1]) or text[first - 1] == '.')) first -= 1;
        const near = std.mem.eql(u8, item.namespace, target.namespace);
        const path = text[first..start];
        if (path.len == 0) return near and target.owner().len == 0;
        if (path[0] != '.') {
            const named = path[0 .. path.len - 1];
            const owner = target.owner();
            if (near and owner.len > 0 and std.mem.eql(u8, named, owner)) return true;
            if (std.mem.startsWith(u8, named, target.namespace)) {
                const rest = named[target.namespace.len..];
                if (rest.len == 0) return owner.len == 0;
                if (rest[0] == '.' and owner.len > 0 and std.mem.eql(u8, rest[1..], owner)) return true;
            }
            // A function of another type or namespace, whose name a method shares.
            if (std.ascii.isUpper(lastOf(named)[0])) return false;
            if (std.mem.indexOfScalar(u8, named, '.') != null and self.namespaces.contains(named)) return false;
        }
        if (!target.isMethod()) return false;
        // A call on a value. The type of the parameter or the field before the dot decides, and a name that only one
        // type has as a method needs none.
        const kind = self.typeBefore(item, text, path) orelse return self.methods.get(target.last).? == 1;
        return self.isOwner(kind, target);
    }

    /// The type of `name` in `let (lease, name) = lend(raw)`, the last of the tuple that a function of the same
    /// namespace returns, or the one that `try_box_lease` names.
    fn lentType(self: *Copier, item: Item, name: []const u8) ?[]const u8 {
        const text = self.textOf(item);
        const boxed = self.arena.print(", {s})) = move std.hot.try_box_lease<", .{name}) catch return null;
        if (std.mem.find(u8, text, boxed)) |at|
            return self.fullType(item.namespace, self.arena.print(":{s}", .{text[at + boxed.len ..]}) catch return null);
        const mark = self.arena.print(", {s}) = ", .{name}) catch return null;
        const from = (std.mem.find(u8, text, mark) orelse return null) + mark.len;
        const open = std.mem.findScalarPos(u8, text, from, '(') orelse return null;
        for (self.items.items) |lender| {
            if (lender.constant or !std.mem.eql(u8, lender.name, text[from..open])) continue;
            if (!std.mem.eql(u8, lender.namespace, item.namespace)) continue;
            const signature = self.files.items[lender.file].text[lender.signature..lender.body];
            const comma = std.mem.findLast(u8, signature, ", ") orelse return null;
            return self.fullType(lender.namespace, self.arena.print(":{s}", .{signature[comma + 1 ..]}) catch return null);
        }
        return null;
    }

    /// The type of `name` in `let name = Type { ... }` or `let name = Type.new(...)`.
    fn madeType(self: *Copier, item: Item, text: []const u8, name: []const u8) ?[]const u8 {
        const mark = self.arena.print("let {s} = ", .{name}) catch return null;
        const made = text[(std.mem.find(u8, text, mark) orelse return null) + mark.len ..];
        var end: usize = 0;
        while (end < made.len and (isWord(made[end]) or made[end] == '.')) end += 1;
        var path = made[0..end];
        if (std.mem.endsWith(u8, path, ".new") and std.mem.startsWith(u8, made[end..], "(")) {
            path = path[0 .. path.len - ".new".len];
        } else if (!std.mem.startsWith(u8, made[end..], " {")) return null;
        if (path.len == 0 or !std.ascii.isUpper(lastOf(path)[0])) return null;
        return self.fullType(item.namespace, self.arena.print(":{s}", .{path}) catch return null);
    }

    /// The type of `name` in `let name = make(...)`, where `make` is a function of the same namespace.
    fn returnedType(self: *Copier, item: Item, text: []const u8, name: []const u8) ?[]const u8 {
        const mark = self.arena.print("let {s} = ", .{name}) catch return null;
        const from = (std.mem.find(u8, text, mark) orelse return null) + mark.len;
        const open = std.mem.findScalarPos(u8, text, from, '(') orelse return null;
        for (self.items.items) |maker| {
            if (maker.constant or !std.mem.eql(u8, maker.name, text[from..open])) continue;
            if (!std.mem.eql(u8, maker.namespace, item.namespace)) continue;
            const signature = self.files.items[maker.file].text[maker.signature..maker.body];
            const arrow = std.mem.find(u8, signature, "-> ") orelse return null;
            return self.fullType(maker.namespace, self.arena.print(":{s}", .{signature[arrow + 3 ..]}) catch return null);
        }
        return null;
    }

    /// The type of a declaration in `namespace`, with the namespace that its text names or else its own.
    fn fullType(self: *Copier, namespace: []const u8, declared: []const u8) []const u8 {
        const path = pathOf(declared);
        if (std.mem.indexOfScalar(u8, path, '.') != null) return path;
        return self.arena.print("{s}.{s}", .{ namespace, path }) catch path;
    }

    /// Whether `kind` is the type that `target` is a method of. Types of several namespaces share a last word, as the
    /// `State` of each core does, so the namespace decides when `kind` is known with its own.
    fn isOwner(self: *const Copier, kind: []const u8, target: Item) bool {
        const owner = target.owner();
        if (!std.mem.eql(u8, lastOf(kind), owner)) return false;
        if (!self.owners.contains(kind)) return true;
        return kind.len == target.namespace.len + 1 + owner.len and std.mem.startsWith(u8, kind, target.namespace);
    }

    /// The type of what stands before a call: a parameter of `item` or a field of one, or else a field whose name has one
    /// type in all structs. A local that took the value of a field has that field's type.
    fn typeBefore(self: *Copier, item: Item, text: []const u8, path: []const u8) ?[]const u8 {
        var words = std.mem.splitScalar(u8, path[0 .. path.len - 1], '.');
        var last = words.first();
        var kind: ?[]const u8 = for (item.params) |param| {
            const name = param[0..std.mem.indexOfScalar(u8, param, ':').?];
            const space = std.mem.findScalarLast(u8, name, ' ');
            if (std.mem.eql(u8, name[if (space) |i| i + 1 else 0..], last)) break self.fullType(item.namespace, param);
        } else self.lentType(item, last) orelse self.madeType(item, text, last);
        for ([_][]const u8{ "replace", "take" }) |name| {
            if (kind != null) break;
            const taken = self.arena.print("let {s} = std.mem.{s}(mut ", .{ last, name }) catch return null;
            const at = (std.mem.find(u8, text, taken) orelse continue) + taken.len;
            var end = at;
            while (end < text.len and (isWord(text[end]) or text[end] == '.')) end += 1;
            // What it took stands at `at`, and cannot be a local that took its own value.
            const from = self.arena.print("{s}.", .{text[at..end]}) catch return null;
            if (!std.mem.startsWith(u8, from, last)) kind = self.typeBefore(item, "", from);
        }
        if (kind == null) kind = self.returnedType(item, text, last);
        // A box that an export leases holds the type that the lease names.
        const leased = self.arena.print("Claimed((lease, {s}))", .{last}) catch return null;
        if (kind == null and std.mem.find(u8, text, leased) != null) {
            const mark = "try_box_lease<";
            const at = (std.mem.find(u8, text, mark) orelse return null) + mark.len;
            kind = pathOf(self.arena.print("box: {s}", .{text[at..]}) catch return null);
        }
        const local = kind == null;
        while (words.next()) |word| {
            last = word;
            const owner = kind orelse continue;
            const key = self.arena.print("{s}.{s}", .{ owner, word }) catch return null;
            kind = self.fields.get(key) orelse null;
        }
        if (local and last.len < path.len - 1) return self.fields.get(last) orelse null;
        return kind;
    }
};

fn isWord(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_';
}

/// The last word of a parameter's or a field's type, such as `Framer` for `mut f: core.sse.Framer`.
fn typeOf(declared: []const u8) []const u8 {
    return lastOf(pathOf(declared));
}

fn lastOf(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfScalar(u8, path, '.')) |i| i + 1 else 0..];
}

/// The type of a parameter or a field as its text has it, such as `core.sse.Framer`.
fn pathOf(declared: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, declared, ':') orelse return "";
    const text = std.mem.trim(u8, declared[colon + 1 ..], " ");
    var end: usize = 0;
    while (end < text.len and (isWord(text[end]) or text[end] == '.')) end += 1;
    return text[0..end];
}

/// Where the bracket at `open` closes. Strings, characters, and comments hold no brackets.
fn closing(text: []const u8, open: usize) error{Unclosed}!usize {
    var depth: u32 = 0;
    var at = open;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => {
            depth -= 1;
            if (depth == 0) return at;
        },
        '"', '\'', '/', 'r' => at = skipped(text, at),
        else => {},
    };
    return error.Unclosed;
}

/// The last byte of the string, the character, or the comment at `at`, or `at` when none starts there.
fn skipped(text: []const u8, at: usize) usize {
    switch (text[at]) {
        '/' => if (std.mem.startsWith(u8, text[at..], "//"))
            return (std.mem.findScalarPos(u8, text, at, '\n') orelse text.len) - 1,
        'r' => {
            if (at > 0 and isWord(text[at - 1])) return at;
            var hashes: usize = 0;
            while (at + 1 + hashes < text.len and text[at + 1 + hashes] == '#') hashes += 1;
            const quote = at + 1 + hashes;
            if (quote >= text.len or text[quote] != '"') return at;
            var end = quote + 1;
            while (std.mem.findScalarPos(u8, text, end, '"')) |close| : (end = close + 1) {
                const after = text[close + 1 ..];
                if (after.len >= hashes and std.mem.allEqual(u8, after[0..hashes], '#')) return close + hashes;
            }
            return text.len - 1;
        },
        '"', '\'' => |quote| {
            var end = at + 1;
            while (end < text.len and text[end] != quote) : (end += 1) {
                if (text[end] == '\\') end += 1;
                // A value in a string can hold strings of its own.
                if (quote == '"' and std.mem.startsWith(u8, text[end..], "${"))
                    end = closing(text, end + 1) catch return text.len - 1;
            }
            return @min(end, text.len - 1);
        },
        else => {},
    }
    return at;
}

/// Splits a parameter list at the commas outside each bracket.
fn parameters(arena: Allocator, list: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var depth: i32 = 0;
    for (list, 0..) |char, at| {
        switch (char) {
            '(', '[', '{', '<' => depth += 1,
            ')', ']', '}' => depth -= 1,
            '>' => depth -= if (list[at - 1] == '-') 0 else 1,
            else => {},
        }
        if (char != ',' or depth != 0) continue;
        try out.append(arena, std.mem.trim(u8, list[start..at], " \n"));
        start = at + 1;
    }
    const last = std.mem.trim(u8, list[start..], " \n");
    if (last.len > 0) try out.append(arena, last);
    return out.items;
}

/// Reads the functions, the constants, and the fields of one file. Each starts at the left margin.
fn scan(copier: *Copier, index: u32) !void {
    const text = copier.files.items[index].text;
    var namespace: []const u8 = "";
    var attributes: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..end];
        if (std.mem.startsWith(u8, line, "namespace ")) {
            namespace = std.mem.trim(u8, line[10..], " ;");
            try copier.namespaces.put(copier.arena, namespace, {});
        }
        if (std.mem.startsWith(u8, line, "@")) {
            at = end + 1;
            continue;
        }
        var start: usize = 0;
        for ([_][]const u8{ "pub ", "priv " }) |word| if (std.mem.startsWith(u8, line, word)) {
            start = word.len;
        };
        const function = std.mem.startsWith(u8, line[start..], "fn ");
        const constant = std.mem.startsWith(u8, line[start..], "const ");
        const structure = std.mem.startsWith(u8, line[start..], "struct ");
        var stop = end;
        if (structure and std.mem.endsWith(u8, line, "{")) {
            const from = start + "struct ".len;
            var to = from;
            while (isWord(line[to])) to += 1;
            try readFields(copier, namespace, line[from..to], text[end + 1 ..]);
        }
        if (function or constant) {
            var item: Item = .{
                .file = index,
                .namespace = namespace,
                .name = undefined,
                .last = undefined,
                .constant = constant,
                .exported = false,
                .attributes = "",
                .start = at,
                .end = undefined,
            };
            try describe(copier.arena, text, &item, at + start + if (function) @as(usize, 3) else 6);
            try attribute(copier.arena, text[attributes..at], &item);
            try copier.items.append(copier.arena, item);
            try mention(copier, item, @intCast(copier.items.items.len - 1));
            if (item.isMethod()) {
                const count = try copier.methods.getOrPutValue(copier.arena, item.last, 0);
                count.value_ptr.* += 1;
                try copier.owners.put(copier.arena, try copier.arena.print("{s}.{s}", .{ namespace, item.owner() }), {});
            }
            stop = item.end;
        }
        at = (std.mem.findScalarPos(u8, text, stop, '\n') orelse text.len) + 1;
        attributes = @min(at, text.len);
    }
}

/// Adds item `index` to `mentions` for each word of its text.
fn mention(copier: *Copier, item: Item, index: u32) !void {
    const text = copier.textOf(item);
    var start: usize = 0;
    for (0..text.len + 1) |at| {
        if (at < text.len and isWord(text[at])) continue;
        defer start = at + 1;
        if (start == at) continue;
        const list = try copier.mentions.getOrPutValue(copier.arena, text[start..at], .empty);
        const items = list.value_ptr.items;
        if (items.len > 0 and items[items.len - 1] == index) continue;
        try list.value_ptr.append(copier.arena, index);
    }
}

/// Reads the name, the parameters, and the extent of the item whose name starts at `at`.
fn describe(arena: Allocator, text: []const u8, item: *Item, at: usize) !void {
    var end = at;
    while (isWord(text[end]) or text[end] == '.') end += 1;
    item.name = text[at..end];
    const dot = std.mem.lastIndexOfScalar(u8, item.name, '.');
    item.last = item.name[if (dot) |i| i + 1 else 0..];
    if (item.constant) {
        // The value ends with the first line that leaves no bracket open.
        while (end < text.len and text[end] != '\n') : (end += 1) switch (text[end]) {
            '(', '[', '{' => end = try closing(text, end),
            '"', '\'', '/', 'r' => end = skipped(text, end),
            else => {},
        };
        item.end = end;
        return;
    }
    const open = std.mem.findScalarPos(u8, text, end, '(') orelse return error.NoParameters;
    const close = try closing(text, open);
    item.params = try parameters(arena, text[open + 1 .. close]);
    item.signature = close + 1;
    // The clauses of a signature hold braces too, and the body is the brace after the last.
    var brace = std.mem.findScalarPos(u8, text, close, '{') orelse return error.NoBody;
    while (true) {
        const before = std.mem.trimEnd(u8, text[close + 1 .. brace], " \n");
        const clause = for ([_][]const u8{ "needs", "fails", "from", "ensures" }) |word| {
            if (std.mem.endsWith(u8, before, word)) break word;
        } else break;
        if (std.mem.eql(u8, clause, "fails")) item.fallible = true;
        if (std.mem.eql(u8, clause, "needs")) item.needs = brace + 1;
        brace = std.mem.findScalarPos(u8, text, try closing(text, brace), '{') orelse return error.NoBody;
    }
    item.body = brace + 1;
    item.end = try closing(text, brace) + 1;
}

/// Keeps the attributes of an item for its second form, except that of an export, whose symbol is taken.
fn attribute(arena: Allocator, above: []const u8, item: *Item) !void {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, above, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "@")) continue;
        if (std.mem.startsWith(u8, line, "@export(")) {
            item.exported = true;
            continue;
        }
        try out.print(arena, "{s}\n", .{line});
    }
    item.attributes = out.items;
}

fn readFields(copier: *Copier, namespace: []const u8, owner: []const u8, body: []const u8) !void {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, raw, "}")) return;
        var line = std.mem.trimStart(u8, raw, " ");
        if (std.mem.startsWith(u8, line, "//")) continue;
        if (std.mem.startsWith(u8, line, "pub ")) line = line[4..];
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const slot = try copier.fields.getOrPut(copier.arena, line[0..colon]);
        const kind = copier.fullType(namespace, line);
        const full = try copier.arena.print("{s}.{s}.{s}", .{ namespace, owner, line[0..colon] });
        try copier.fields.put(copier.arena, full, kind);
        if (!slot.found_existing) slot.value_ptr.* = kind else if (slot.value_ptr.*) |known| {
            if (!std.mem.eql(u8, known, kind)) slot.value_ptr.* = null;
        }
    }
}

/// The files outside the sources that a build of the copy reads.
const parts = [_][]const u8{ "workspace.blood", "package.lock", "src", "tests/labs", "tools" };

/// Writes the copy of the sources to `dir` and builds it there, one call at a time for each `dir`.
fn build(
    arena: Allocator,
    io: std.Io,
    kind: []const u8,
    dir: []const u8,
    out: []const u8,
    words: []const []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const lock = try cwd.createFile(io, try arena.print("{s}.lock", .{dir}), .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    const labs = std.mem.eql(u8, kind, "labs");
    const ids = try copy(arena, io, if (labs) .labs else .library, dir, words);

    const here = try cwd.realPathFileAlloc(io, ".", arena);
    const to = try std.fs.path.resolve(arena, &.{ here, out });
    const result = try std.process.run(arena, io, .{
        .argv = if (labs) &.{ "tests/labs/build.sh", to } else &.{ "tools/built.sh", "library", kind, to },
        .cwd = .{ .path = dir },
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(64 << 20),
    });
    if (result.term.success()) return;
    std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
    for (ids, 1..) |id, number| {
        const name = try arena.print("_planted_{d}", .{number});
        var from: usize = 0;
        while (std.mem.findPos(u8, result.stderr, from, name)) |at| : (from = at + 1) {
            const end = at + name.len;
            if (end < result.stderr.len and std.ascii.isDigit(result.stderr[end])) continue;
            std.debug.print("plant: {d} is {s}\n", .{ number, id });
            break;
        }
    }
    std.process.exit(1);
}

/// Writes the sources with every bug of the tables to `dir`. Returns the id of each row.
fn copy(
    arena: Allocator,
    io: std.Io,
    form: Form,
    dir: []const u8,
    words: []const []const u8,
) ![]const []const u8 {
    const shard: [2]u32, const tables = try sharded(words);
    assert(shard[0] < shard[1]);

    var copier: Copier = .{ .arena = arena, .form = form };
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "src", "tests", "tools" }) |part| try cwd.deleteTree(io, try std.fs.path.join(arena, &.{ dir, part }));
    const packages = try linked(arena, io, if (form == .labs) "tests/labs/main" else "src/capi");
    for (try listed(arena, io)) |path| {
        const package = for (packages) |package| {
            if (std.mem.startsWith(u8, path, package) and path[package.len] == '/') break true;
        } else false;
        if (package and isBlood(path)) {
            const text = try cwd.readFileAlloc(io, path, arena, .limited(64 << 20));
            try copier.files.append(arena, .{ .path = path, .text = text });
            try scan(&copier, @intCast(copier.files.items.len - 1));
            continue;
        }
        const to = try std.fs.path.join(arena, &.{ dir, path });
        try cwd.createDirPath(io, std.fs.path.dirname(to).?);
        try cwd.copyFile(path, cwd, to, io, .{});
    }
    var ids: std.ArrayList([]const u8) = .empty;
    var planted: u32 = 0;
    for (tables) |path| {
        const table = try readTable(arena, io, path);
        for (table.code, 0..) |row, index| {
            try ids.append(arena, row.id);
            const number: u32 = @intCast(ids.items.len);
            if (index % shard[1] != shard[0]) continue;
            const file = fileOf(table, row);
            if (!isOurs(file)) continue;
            if (form == .labs and !sameModule(file, table.file)) continue;
            if (isBlood(file)) try copier.plant(number, row, file) else try script(&copier, io, dir, number, row);
            planted += 1;
        }
    }
    try readNumber(&copier, io, dir);
    for (copier.files.items, 0..) |file, index|
        try write(arena, io, dir, file.path, try changed(arena, file.text, copier.inserts.items, @intCast(index)));
    try write(arena, io, dir, "src/capi/hand.c", try scripts(&copier, io));
    std.debug.print("planted {d} bugs in {s}\n", .{ planted, dir });
    return ids.items;
}

/// The `I/N` that may lead `words`, and the words after it.
fn sharded(words: []const []const u8) !struct { [2]u32, []const []const u8 } {
    if (words.len < 2 or !std.mem.eql(u8, words[0], "--shard")) return .{ .{ 0, 1 }, words };
    const slash = std.mem.indexOfScalar(u8, words[1], '/') orelse usage();
    const index = try std.fmt.parseInt(u32, words[1][0..slash], 10);
    const count = try std.fmt.parseInt(u32, words[1][slash + 1 ..], 10);
    return .{ .{ index, count }, words[2..] };
}

/// Writes the copy of the script that bug `number` changes.
fn script(copier: *Copier, io: std.Io, dir: []const u8, number: u32, row: Row) !void {
    const arena = copier.arena;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, offload, arena, .limited(1 << 20));
    const count = std.mem.count(u8, text, row.find);
    if (count != 1) {
        std.debug.print("plant: {s}: find text occurs {d} times in {s}, want 1\n", .{ row.id, count, offload });
        return error.NoMatch;
    }
    const name = try arena.print(embedded, .{try arena.print("_{d}", .{number})});
    try write(arena, io, dir, name, try std.mem.replaceOwned(u8, arena, text, row.find, row.replace));
    try copier.scripts.append(arena, number);
}

/// The C file that embeds the script, which takes the copy of the picked bug.
fn scripts(copier: *Copier, io: std.Io) ![]const u8 {
    const arena = copier.arena;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, "src/capi/hand.c", arena, .limited(1 << 20));
    if (copier.scripts.items.len == 0) return text;
    const array = "static const uint8_t script[] = {\n#embed \"offload.sh.inc\"\n};\n";
    const use = "script, sizeof script)";
    if (std.mem.count(u8, text, array) != 1 or std.mem.count(u8, text, use) != 2) return error.NoMatch;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, array);
    for (copier.scripts.items) |number|
        try out.print(arena, "static const uint8_t script_{d}[] = {{\n#embed \"offload_{d}.sh.inc\"\n}};\n", .{ number, number });
    try out.appendSlice(arena,
        \\uint32_t zeptos_blood_planted(void);
        \\typedef struct { const uint8_t *at; size_t size; } planted_script_t;
        \\static planted_script_t planted_script(void) {
        \\  switch (zeptos_blood_planted()) {
        \\
    );
    for (copier.scripts.items) |number|
        try out.print(arena, "  case {d}: return (planted_script_t){{script_{d}, sizeof script_{d}}};\n", .{ number, number, number });
    try out.appendSlice(arena, "  default: return (planted_script_t){script, sizeof script};\n  }\n}\n");
    const switched = try std.mem.replaceOwned(u8, arena, text, use, "planted_script().at, planted_script().size)");
    return std.mem.replaceOwned(u8, arena, switched, array, out.items);
}

/// Adds what reads the number, which an engine keeps in its limits.
fn readNumber(copier: *Copier, io: std.Io, dir: []const u8) !void {
    const arena = copier.arena;
    if (copier.form == .labs) return write(arena, io, dir, "tests/labs/main/planted.blood",
        \\namespace labs
        \\
        \\/// The planted bug that the environment picks, or 0.
        \\fn planted() -> u32 needs { std.sys.Env } {
        \\    let .Some(text) = std.sys.Env.var("ZEPTOS_PLANT") else { return 0 }
        \\    graph.number_of(text)
        \\}
        \\
    );
    try copier.after("src/engine/state.blood", "pub struct Limits {\n", "    pub plant: u32 = 0\n");
    try copier.after("src/capi/engine.blood", "result_bytes, queue, model_calls", ", plant: Planted.number()");
    for (copier.items.items) |item|
        if (std.mem.eql(u8, item.namespace, "capi") and std.mem.eql(u8, item.name, "engine_open")) try copier.needNumber(item);
    try copier.after("src/capi/shim.blood", "namespace capi\n",
        \\
        \\extern service Planted {
        \\    /// The planted bug that the environment picks, or 0.
        \\    fn number() -> u32 = "zeptos_blood_planted"
        \\}
        \\
    );
    const shim = try std.Io.Dir.cwd().readFileAlloc(io, "src/capi/shim.c", arena, .limited(1 << 20));
    try write(arena, io, dir, "src/capi/shim.c", try arena.print(
        \\{s}
        \\uint32_t zeptos_blood_planted(void) {{
        \\  const char *number = getenv("{s}");
        \\  return number == NULL ? 0 : (uint32_t)strtoul(number, NULL, 10);
        \\}}
        \\
    , .{ shim, variable }));
}

/// The folders of the package at `root` and of each package that it depends on.
fn linked(arena: Allocator, io: std.Io, root: []const u8) ![]const []const u8 {
    const cwd = std.Io.Dir.cwd();
    const workspace = try cwd.readFileAlloc(io, "workspace.blood", arena, .limited(1 << 20));
    const from = std.mem.find(u8, workspace, "members: [") orelse return error.NoMembers;
    const list = workspace[from..][0 .. std.mem.findScalar(u8, workspace[from..], ']') orelse return error.NoMembers];
    // Each member's folder, and its package file up to what only tests need.
    var folders: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var quoted = std.mem.splitScalar(u8, list, '"');
    _ = quoted.next();
    while (quoted.next()) |folder| : (_ = quoted.next()) {
        const path = try std.fs.path.join(arena, &.{ folder, "package.blood" });
        const text = try cwd.readFileAlloc(io, path, arena, .limited(1 << 20));
        try folders.append(arena, folder);
        try texts.append(arena, text[0 .. std.mem.find(u8, text, "test_deps") orelse text.len]);
    }
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, root);
    var at: usize = 0;
    while (at < out.items.len) : (at += 1) {
        const text = for (folders.items, texts.items) |folder, text| {
            if (std.mem.eql(u8, folder, out.items[at])) break text;
        } else return error.NoPackage;
        for (folders.items, texts.items) |folder, other| {
            const name = quotedAfter(other, "name: ") orelse return error.NoPackage;
            if (std.mem.find(u8, text, try arena.print("Dep {{ name: \"{s}\"", .{name})) == null) continue;
            for (out.items) |known| {
                if (std.mem.eql(u8, known, folder)) break;
            } else try out.append(arena, folder);
        }
    }
    return out.items;
}

fn quotedAfter(text: []const u8, mark: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, text, mark) orelse return null) + mark.len + 1;
    return text[start .. std.mem.findScalarPos(u8, text, start, '"') orelse return null];
}

/// The files of this worktree that the copy holds.
fn listed(arena: Allocator, io: std.Io) ![]const []const u8 {
    const result = try std.process.run(arena, io, .{
        .argv = &(.{ "git", "ls-files", "-co", "--exclude-standard", "-z", "--" } ++ parts),
        .stdout_limit = .limited(16 << 20),
    });
    if (!result.term.success()) return error.GitLsFiles;
    var out: std.ArrayList([]const u8) = .empty;
    var names = std.mem.tokenizeScalar(u8, result.stdout, 0);
    while (names.next()) |name| {
        if (std.mem.endsWith(u8, name, "_tests.blood")) continue;
        // A tracked file that the worktree deleted is no part of the tree.
        std.Io.Dir.cwd().access(io, name, .{}) catch continue;
        try out.append(arena, name);
    }
    return out.items;
}

/// `text` with the inserts of file `index`, those of one place in their order.
fn changed(arena: Allocator, text: []const u8, inserts: []const Insert, index: u32) ![]const u8 {
    var own: std.ArrayList(Insert) = .empty;
    for (inserts) |insert| if (insert.file == index) try own.append(arena, insert);
    std.mem.sort(Insert, own.items, {}, struct {
        fn before(_: void, a: Insert, b: Insert) bool {
            return a.at < b.at;
        }
    }.before);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (own.items) |insert| {
        try out.appendSlice(arena, text[at..insert.at]);
        try out.appendSlice(arena, insert.text);
        at = insert.at;
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

fn write(arena: Allocator, io: std.Io, dir: []const u8, path: []const u8, text: []const u8) !void {
    const to = try std.fs.path.join(arena, &.{ dir, path });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(to).?);
    try cwd.writeFile(io, .{ .sub_path = to, .data = text });
}
