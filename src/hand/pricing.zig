//! `zeptos hand --pricing FILE`: charges for the operations a rules file prices. The file names a
//! payee address, an optional description and currency, and rules matched first to last by
//! operation and path. The catalog advertises the payee, the capabilities list the
//! `pricing` capability, a request is screened before it runs, and each reply or update for a
//! priced request carries its charge.
//!
//! Screening: a request the rules price above zero is refused when the brain names no
//! `max_usd`, or one below the price, and is otherwise quoted at the price rounded to the
//! micro-dollar. Each `CellStep` that runs a script counts as an `execute`. Only frames whose text
//! holds `"type":"request"` or `"type":"ack"` are read, which a compact JSON writer sends.
//!
//! Design choices: the file's errors after "invalid pricing file: " are zeptos's texts, a word
//! splits on ASCII whitespace only, and at most `max_quotes` quotes are kept, one dropped for each
//! past it.
const std = @import("std");
const core = @import("core");
const json = core.json;
const assert = std.debug.assert;

/// Quotes kept for requests not yet answered or acked.
pub const max_quotes = 4096;

pub const Rule = struct {
    ops: []const []const u8,
    paths: []const []const u8,
    usd: Decimal,
};

/// A JSON number as an exact decimal, `mant` times ten to `exp`. zeptos keeps the decimal the JSON
/// wrote instead of an f64, so a price rounds to the micro-dollar and compares with a limit
/// exactly.
pub const Decimal = struct {
    negative: bool = false,
    mant: u64 = 0,
    exp: i32 = 0,

    /// Null for a JSON value that is not a number, or one past 19 significant digits' exponent.
    pub fn parse(text: []const u8) ?Decimal {
        var d: Decimal = .{};
        // The bytes not read yet.
        var rest = text;
        if (rest.len > 0 and rest[0] == '-') {
            d.negative = true;
            rest = rest[1..];
        }
        var digits: u32 = 0;
        var point = false;
        var any = false;
        while (rest.len > 0) : (rest = rest[1..]) {
            const c = rest[0];
            if (c == '.' and !point) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(c)) break;
            any = true;
            if (d.mant == 0 and c == '0') {
                if (point) d.exp -= 1;
                continue;
            }
            // Past 19 digits the rest only shifts the exponent.
            if (digits == 19) {
                if (!point) d.exp += 1;
                continue;
            }
            d.mant = d.mant * 10 + (c - '0');
            digits += 1;
            if (point) d.exp -= 1;
        }
        if (!any) return null;
        assert(digits <= 19);
        if (rest.len > 0 and (rest[0] == 'e' or rest[0] == 'E')) {
            const e = std.fmt.parseInt(
                i32,
                std.mem.trimStart(u8, rest[1..], "+"),
                10,
            ) catch return null;
            if (e > 400 or e < -400) return null;
            d.exp += e;
        } else if (rest.len != 0) return null;
        while (d.mant != 0 and d.mant % 10 == 0) {
            d.mant /= 10;
            d.exp += 1;
        }
        // The mantissa carries no trailing zero, so equal values compare equal.
        if (d.mant != 0) assert(d.mant % 10 != 0);
        return d;
    }

    /// Rounded to the micro-dollar, half away from zero, at most the largest u64.
    fn micro(d: Decimal) u64 {
        const shift = d.exp + 6;
        if (shift >= 0) {
            var v: u128 = d.mant;
            for (0..@intCast(shift)) |_| {
                v *= 10;
                if (v > std.math.maxInt(u64)) return std.math.maxInt(u64);
            }
            return @intCast(v);
        }
        if (shift < -20) return 0;
        assert(shift < 0);
        const div = std.math.powi(u128, 10, @intCast(-shift)) catch unreachable;
        const rounded: u64 = @intCast((d.mant + div / 2) / div);
        // Dividing by ten or more never grows the mantissa.
        assert(rounded <= d.mant);
        return rounded;
    }

    /// Whether `n` micro-dollars are more than `d`: n against mant * 10^(exp + 6), and the side
    /// that passes the largest u64 while scaled is the larger.
    fn below(d: Decimal, n: u64) bool {
        if (d.negative and d.mant != 0) return true;
        const shift = d.exp + 6;
        if (shift >= 0) {
            var right: u128 = d.mant;
            for (0..@intCast(shift)) |_| {
                right *= 10;
                if (right > std.math.maxInt(u64)) return false;
            }
            return n > right;
        }
        var left: u128 = n;
        for (0..@intCast(-shift)) |_| {
            left *= 10;
            if (left > std.math.maxInt(u64)) return true;
        }
        return left > d.mant;
    }

    /// As Rust's `Display` writes an f64: no exponent, no trailing zeros.
    fn write(d: Decimal, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var digits_buf: [20]u8 = undefined;
        const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{d.mant}) catch unreachable;
        const sign: []const u8 = if (d.negative and d.mant != 0) "-" else "";
        if (d.exp >= 0) {
            const zeros = try arena.alloc(u8, @intCast(d.exp));
            @memset(zeros, '0');
            return std.mem.concat(arena, u8, &.{ sign, digits, zeros });
        }
        const places: u32 = @intCast(-d.exp);
        assert(places > 0);
        if (places < digits.len) return std.mem.concat(
            arena,
            u8,
            &.{ sign, digits[0 .. digits.len - places], ".", digits[digits.len - places ..] },
        );
        const zeros = try arena.alloc(u8, places - digits.len);
        @memset(zeros, '0');
        return std.mem.concat(arena, u8, &.{ sign, "0.", zeros, digits });
    }
};

/// A rules file, in the arena it was read into.
pub const Pricing = struct {
    payee: []const u8,
    describe: ?[]const u8,
    /// `ousd` or `usdce`.
    currency: ?[]const u8,
    rules: []const Rule,

    pub const Parsed = union(enum) { ok: Pricing, err: []const u8 };

    /// The rules of the file's text, checked in a fixed order.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
        const File = struct {
            currency: ?json.String = null,
            describe: ?json.String = null,
            payee: json.String,
            rules: []const struct { ops: []const json.String = &.{}, paths: []const json.String =
                &.{},
            usd: json.Raw },
        };
        const file = json.parse(
            File,
            arena,
            text,
        ) catch |err| return .{
            .err = try arena.print("invalid pricing file: {s}", .{@errorName(err)}),
        };
        const rules = try arena.alloc(Rule, file.rules.len);
        for (file.rules, rules) |from, *rule| {
            const usd = Decimal.parse(
                from.usd.bytes,
            ) orelse return .{ .err = "invalid pricing file: a rule's usd must be a number" };
            if (usd.negative and usd.mant != 0) return .{
                .err = try arena.print(
                    "invalid pricing file: a rule's usd must be a nonnegative number, not {s}",
                    .{try usd.write(arena)},
                ),
            };
            rule.* = .{
                .ops = try strings(arena, from.ops),
                .paths = try strings(arena, from.paths),
                .usd = usd,
            };
        }
        const payee = file.payee.value;
        const address = payee.len == 42 and std.mem.startsWith(
            u8,
            payee,
            "0x",
        ) and for (payee[2..]) |c| {
            if (!std.ascii.isHex(c)) break false;
        } else true;
        if (!address) return .{ .err = "the pricing payee must be a 0x-prefixed 20-byte address" };
        const currency: ?[]const u8 = if (file.currency) |name| blk: {
            var letters: [16]u8 = undefined;
            var n: u32 = 0;
            for (name.value) |c| if (std.ascii.isAlphabetic(c)) {
                if (n == letters.len) break :blk null;
                letters[n] = std.ascii.toLower(c);
                n += 1;
            };
            assert(n <= letters.len);
            if (std.mem.eql(u8, letters[0..n], "ousd")) break :blk "ousd";
            if (std.mem.eql(u8, letters[0..n], "usdce")) break :blk "usdce";
            break :blk null;
        } else null;
        if (file.currency != null and currency == null) return .{
            .err = "the pricing currency must be OUSD or USDC.e",
        };
        return .{
            .ok = .{
                .payee = payee,
                .describe = if (file.describe) |d| d.value else null,
                .currency = currency,
                .rules = rules,
            },
        };
    }

    /// The `pricing` capability, as `HandPricing::capability` describes it, as JSON.
    pub fn capability(p: Pricing, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const summary = if (p.describe) |d| try std.mem.concat(arena, u8, &.{ d, " " }) else "";
        const description = try std.mem.concat(
            arena,
            u8,
            &.{
                summary,
                "This hand charges in USD for the operations it prices: the brain bills each " ++
                    "charge to whoever pays for the agent before the result arrives, and " ++
                    "refuses an operation that costs more than the request allows before it runs.",
            },
        );
        var out: json.Out = .init(try arena.alloc(u8, description.len * 6 + 96));
        out.raw("{\"name\":\"pricing\",\"description\":") catch unreachable;
        out.string(description) catch unreachable;
        out.raw(",\"permission\":\"granted\"}") catch unreachable;
        assert(out.written().len > description.len);
        return out.written();
    }

    /// The catalog's `pricing` value, `Meter::catalog`: the payee, then the description and the
    /// currency when the file names them.
    pub fn advertised(p: Pricing, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        var out: json.Out = .init(
            try arena.alloc(u8, p.payee.len + (if (p.describe) |d| d.len * 6 else 0) + 64),
        );
        out.raw("{\"payee\":") catch unreachable;
        out.string(p.payee) catch unreachable;
        if (p.describe) |d| {
            out.raw(",\"describe\":") catch unreachable;
            out.string(d) catch unreachable;
        }
        if (p.currency) |c| {
            out.raw(",\"currency\":") catch unreachable;
            out.string(c) catch unreachable;
        }
        out.byte('}') catch unreachable;
        assert(out.written().len > p.payee.len);
        assert(out.written()[0] == '{');
        return out.written();
    }
};

fn strings(
    arena: std.mem.Allocator,
    from: []const json.String,
) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, from.len);
    for (from, out) |s, *o| o.* = s.value;
    assert(out.len == from.len);
    return out;
}

/// One request as the rules see it, `PricedOperation`.
const Operation = struct {
    id: u64,
    kind: []const u8,
    /// `read`, `write`, `run`, `tool`, or `cell`.
    access: []const u8,
    paths: []const []const u8,
    max: ?Decimal,
};

const reading = [_][]const u8{
    "Glob",
    "Grep",
    "LS",
    "NotebookRead",
    "Read",
    "grep_files",
    "list_dir",
    "read_file",
    "view_image",
};
const running = [_][]const u8{
    "Bash",
    "BashOutput",
    "KillShell",
    "exec_command",
    "local_shell",
    "shell",
    "write_stdin",
};
const writing = [_][]const u8{
    "Edit",
    "MultiEdit",
    "NotebookEdit",
    "Write",
    "apply_patch",
    "write_file",
};

fn access(name: []const u8) []const u8 {
    for (reading) |n| if (std.mem.eql(u8, n, name)) return "read";
    for (writing) |n| if (std.mem.eql(u8, n, name)) return "write";
    for (running) |n| if (std.mem.eql(u8, n, name)) return "run";
    return "tool";
}

fn matches(rule: Rule, op: Operation) bool {
    const named = rule.ops.len == 0 or for (rule.ops) |o| {
        if (std.mem.eql(u8, o, op.kind) or std.mem.eql(u8, o, op.access) or
            (std.mem.eql(
                u8,
                o,
                "read",
            ) and std.mem.eql(u8, op.access, "run") and op.paths.len > 0)) break true;
    } else false;
    const touched = rule.paths.len == 0 or for (op.paths) |path| {
        if (for (rule.paths) |pattern| {
            if (glob(
                pattern,
                path,
            ) or (std.mem.eql(u8, op.access, "run") and covers(path, pattern))) break true;
        } else false) break true;
    } else false;
    return named and touched;
}

/// Whether a `run` operation's directory holds what `pattern` names.
fn covers(directory: []const u8, pattern: []const u8) bool {
    const fixed = pattern[0 .. std.mem.indexOfAny(u8, pattern, "*?") orelse pattern.len];
    return std.mem.eql(u8, directory, ".") or
        (std.mem.startsWith(
            u8,
            fixed,
            directory,
        ) and std.mem.startsWith(u8, fixed[directory.len..], "/"));
}

/// The rules' glob: `**/` spans whole directories, `**` any text, `*` and `?` stay within one.
fn glob(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    if (std.mem.startsWith(u8, pattern, "**")) {
        const rest = pattern[2..];
        if (std.mem.startsWith(u8, rest, "/")) {
            for (0..text.len + 1) |at| if ((at == 0 or text[at - 1] == '/') and glob(
                rest[1..],
                text[at..],
            )) return true;
            return false;
        }
        for (0..text.len + 1) |at| if (glob(rest, text[at..])) return true;
        return false;
    }
    if (pattern[0] == '*') {
        for (0..text.len + 1) |at| {
            if (at > 0 and text[at - 1] == '/') break;
            if (glob(pattern[1..], text[at..])) return true;
        }
        return false;
    }
    if (pattern[0] == '?') return text.len > 0 and text[0] != '/' and glob(pattern[1..], text[1..]);
    return text.len > 0 and text[0] == pattern[0] and glob(pattern[1..], text[1..]);
}

/// A JSON string's value, or null for any other JSON value.
fn str(arena: std.mem.Allocator, raw: ?json.Raw) ?[]const u8 {
    const r = raw orelse return null;
    if (r.bytes.len == 0 or r.bytes[0] != '"') return null;
    return (json.parse(json.String, arena, r.bytes) catch return null).value;
}

/// `operation`: the request's id, kind, access, paths, and limit, or null for a frame no rule
/// prices.
/// The fields of a request or ack the meter reads.
const Frame = struct { id: ?json.Raw = null, operation: ?json.Raw = null, max_usd: ?json.Raw =
    null,
    resumable: ?json.Raw = null, ids: ?[]const json.Raw = null };

fn operation(
    arena: std.mem.Allocator,
    frame: Frame,
    cwd: []const u8,
) error{OutOfMemory}!?Operation {
    const id_raw = frame.id orelse return null;
    const id = (json.parse(json.Uint(u64), arena, id_raw.bytes) catch return null).value;
    const max: ?Decimal = if (frame.max_usd) |m| Decimal.parse(m.bytes) else null;
    const op = frame.operation orelse return null;
    // The first key of the operation object names its variant.
    var scanner: std.json.Scanner = .initCompleteInput(arena, op.bytes);
    if ((scanner.next() catch return null) != .object_begin) return null;
    const variant = switch (scanner.nextAlloc(arena, .alloc_if_needed) catch return null) {
        .string, .allocated_string => |s| s,
        else => return null,
    };
    if (std.mem.eql(u8, variant, "Execute") or std.mem.eql(u8, variant, "Wait"))
        return .{
            .id = id,
            .kind = if (variant[0] == 'W') "wait" else "execute",
            .access = "cell",
            .paths = &.{},
            .max = max,
        };
    if (std.mem.eql(u8, variant, "CellStep")) {
        // The last piece of a payload runs the script, so the pieces before it cost nothing.
        const Step = struct { CellStep: struct { more: bool = false } };
        const step = json.parse(Step, arena, op.bytes) catch return null;
        if (step.CellStep.more) return null;
        return .{ .id = id, .kind = "execute", .access = "cell", .paths = &.{}, .max = max };
    }
    if (!std.mem.eql(u8, variant, "Call")) return null;
    const Call = struct { Call: struct { name: ?json.Raw = null, input: ?json.Raw = null } };
    const call = (json.parse(Call, arena, op.bytes) catch return null).Call;
    const kind = str(arena, call.name) orelse return null;
    const Input = struct {
        dir_path: ?json.Raw = null,
        file_path: ?json.Raw = null,
        notebook_path: ?json.Raw = null,
        path: ?json.Raw = null,
        paths: ?json.Raw = null,
        cmd: ?json.Raw = null,
        command: ?json.Raw = null,
        workdir: ?json.Raw = null,
        cwd: ?json.Raw = null,
        input: ?json.Raw = null,
        patch: ?json.Raw = null,
    };
    const input: Input = if (call.input) |i| json.parse(Input, arena, i.bytes) catch .{} else .{};
    var found: std.ArrayList([]const u8) = .empty;
    for ([_]?json.Raw{
        input.dir_path,
        input.file_path,
        input.notebook_path,
        input.path,
    }) |raw| if (str(arena, raw)) |p| try found.append(arena, p);
    if (input.paths) |raw| if (json.parse([]const json.Raw, arena, raw.bytes)) |items| {
        for (items) |item| if (str(arena, item)) |p| try found.append(arena, p);
    } else |_| {};
    if (str(
        arena,
        call.input,
    ) orelse str(arena, input.input) orelse str(arena, input.patch)) |patch| {
        var lines = std.mem.splitScalar(u8, patch, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            for ([_][]const u8{
                "*** Add File: ",
                "*** Delete File: ",
                "*** Update File: ",
                "*** Move to: ",
            }) |marker| {
                if (std.mem.startsWith(u8, line, marker)) try found.append(
                    arena,
                    std.mem.trim(u8, line[marker.len..], " \t\r\n"),
                );
            }
        }
    }
    if (str(arena, input.cmd) orelse str(arena, input.command)) |command| try words(
        arena,
        command,
        &found,
    );
    const base = str(arena, input.workdir) orelse str(arena, input.cwd);
    var paths: std.ArrayList([]const u8) = .empty;
    for (found.items) |p| {
        const n = try normalize(arena, p, base, cwd);
        assert(n.len > 0);
        for (paths.items) |seen| {
            if (std.mem.eql(u8, seen, n)) break;
        } else try paths.append(arena, n);
    }
    assert(paths.items.len <= found.items.len);
    return .{ .id = id, .kind = kind, .access = access(kind), .paths = paths.items, .max = max };
}

/// The words of a command that may name paths: each segment's words after its command name and
/// leading assignments, without flags or redirection marks.
fn words(
    arena: std.mem.Allocator,
    command: []const u8,
    found: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    const found_before = found.items.len;
    var segments = std.mem.tokenizeAny(u8, command, "\n;|&()");
    while (segments.next()) |segment| {
        assert(segment.len > 0);
        var first = true;
        var word: std.ArrayList(u8) = .empty;
        var quote: ?u8 = null;
        var started = false;
        for (0..segment.len + 1) |i| {
            const end = i == segment.len;
            const c: u8 = if (end) ' ' else segment[i];
            if (!end) if (quote) |open| {
                if (c == open) quote = null else try word.append(arena, c);
                continue;
            };
            if (!end and (c == '\'' or c == '"')) {
                quote = c;
                started = true;
                continue;
            }
            if (!std.ascii.isWhitespace(c)) {
                try word.append(arena, c);
                started = true;
                continue;
            }
            if (!started) continue;
            started = false;
            var w: []const u8 = try word.toOwnedSlice(arena);
            while (w.len > 0 and std.ascii.isDigit(w[0])) w = w[1..];
            while (w.len > 0 and (w[0] == '<' or w[0] == '>')) w = w[1..];
            const eq = std.mem.indexOfScalar(u8, w, '=');
            const assignment = if (eq) |at| at > 0 and for (w[0..at]) |b| {
                if (!std.ascii.isAlphanumeric(b) and b != '_') break false;
            } else true else false;
            if (first and assignment) continue;
            if (first) {
                first = false;
                continue;
            }
            if (w.len > 0 and w[0] != '-') try found.append(arena, w);
        }
    }
    // Words only join the list, which other inputs filled first.
    assert(found.items.len >= found_before);
}

/// `normalize`: `path` resolved against `base` and `cwd` without touching the filesystem, and
/// relative to `cwd` when inside it.
fn normalize(
    arena: std.mem.Allocator,
    path: []const u8,
    base: ?[]const u8,
    cwd: []const u8,
) error{OutOfMemory}![]const u8 {
    const from = if (base) |b| (if (std.mem.startsWith(u8, b, "/")) b else try std.mem.concat(
        arena,
        u8,
        &.{ cwd, "/", b },
    )) else cwd;
    const joined = if (std.mem.startsWith(u8, path, "/")) path else try std.mem.concat(
        arena,
        u8,
        &.{ from, "/", path },
    );
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, joined, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    const absolute = try std.mem.concat(
        arena,
        u8,
        &.{ "/", try std.mem.join(arena, "/", parts.items) },
    );
    assert(absolute[0] == '/');
    // Empty parts were skipped, so the path has no trailing slash unless it is the root.
    if (absolute.len > 1) assert(absolute[absolute.len - 1] != '/');
    if (std.mem.eql(
        u8,
        absolute,
        cwd,
    ) or (cwd.len == 0 and std.mem.eql(u8, absolute, "/"))) return ".";
    if (std.mem.startsWith(
        u8,
        absolute,
        cwd,
    ) and absolute.len > cwd.len and absolute[cwd.len] == '/') return absolute[cwd.len + 1 ..];
    return absolute;
}

/// `Meter`: the rules, the hand's directory, and the quotes of priced requests not yet answered
/// or acked. Its caller serializes access.
pub const Meter = struct {
    gpa: std.mem.Allocator,
    pricing: Pricing,
    /// The workspace's absolute path without a trailing slash.
    cwd: []const u8,
    /// By request id: `r` for a resumable request or `-`, then the charge `{"item":…,"usd":…}`,
    /// owned by `gpa`. The map type is the retained replies' own, so it adds no code.
    quotes: std.AutoArrayHashMapUnmanaged(u64, []u8) = .empty,

    pub fn deinit(m: *Meter) void {
        for (m.quotes.values()) |q| m.gpa.free(q);
        m.quotes.deinit(m.gpa);
    }

    fn forget(m: *Meter, id: u64) void {
        assert(m.quotes.count() <= max_quotes);
        if (m.quotes.fetchSwapRemove(id)) |kv| m.gpa.free(kv.value);
        assert(!m.quotes.contains(id));
    }

    /// `Meter::screen`: a refusal to send in place of running the request, or null to let it
    /// run. An ack forgets the quotes it names.
    pub fn screen(
        m: *Meter,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const ack = std.mem.indexOf(u8, text, "\"type\":\"ack\"") != null;
        if (!ack and std.mem.indexOf(u8, text, "\"type\":\"request\"") == null) return null;
        const frame = json.parse(Frame, arena, text) catch return null;
        if (ack) {
            for (frame.ids orelse &.{}) |raw| if (json.parse(
                json.Uint(u64),
                arena,
                raw.bytes,
            )) |id| m.forget(id.value) else |_| {};
            return null;
        }
        const op = try operation(arena, frame, m.cwd) orelse return null;
        const price = for (m.pricing.rules) |rule| {
            if (matches(rule, op)) break rule.usd;
        } else return null;
        if (price.mant == 0) return null;
        const usd = @max(price.micro(), 1);
        const max = op.max orelse return try refuse(
            arena,
            op.id,
            try arena.print(
                "this hand charges {s} for this operation, and the brain that sent it does not " ++
                    "bill hand charges; nothing ran",
                .{try dollars(arena, usd)},
            ),
        );
        if (max.below(usd)) return try refuse(
            arena,
            op.id,
            try arena.print(
                "this operation costs {s}, more than the {s} this request allows; nothing ran",
                .{
                    try dollars(arena, usd),
                    if (max.negative and max.mant != 0) try std.mem.concat(
                        arena,
                        u8,
                        &.{ "$-", (try dollars(arena, max.micro()))[1..] },
                    ) else try dollars(arena, max.micro()),
                },
            ),
        );
        var item: std.ArrayList(u8) = .empty;
        try item.appendSlice(arena, op.kind);
        for (op.paths) |p| {
            try item.append(arena, ' ');
            try item.appendSlice(arena, p);
        }
        // The first 200 characters.
        var end: u32 = 0;
        var chars: u32 = 0;
        while (end < item.items.len and
            chars < 200) : (chars += 1) end += std.unicode.utf8ByteSequenceLength(
            item.items[end],
        ) catch 1;
        // Each character takes at most four bytes.
        assert(chars <= 200);
        assert(end <= 4 * 200);
        var number: [48]u8 = undefined;
        var out: json.Out = .init(try arena.alloc(u8, end * 6 + 64));
        out.raw("{\"item\":") catch unreachable;
        out.string(item.items[0..@min(end, item.items.len)]) catch unreachable;
        out.raw(",\"usd\":") catch unreachable;
        out.raw(shortest(&number, usd)) catch unreachable;
        out.byte('}') catch unreachable;
        const resumable = if (frame.resumable) |raw| std.mem.eql(u8, raw.bytes, "true") else false;
        try m.quotes.ensureUnusedCapacity(m.gpa, 1);
        const quote = try std.mem.concat(
            m.gpa,
            u8,
            &.{ if (resumable) "r" else "-", out.written() },
        );
        m.forget(op.id);
        if (m.quotes.count() >= max_quotes) m.forget(m.quotes.keys()[0]);
        assert(m.quotes.count() < max_quotes);
        m.quotes.putAssumeCapacity(op.id, quote);
        assert(m.quotes.count() <= max_quotes);
        return null;
    }

    /// `Meter::stamp`: `text` with the charge of its request appended, in `arena`, or `text` when
    /// it is not a reply or update to a quoted request. A failed reply carries no charge, and a
    /// reply forgets its quote unless the request was resumable.
    pub fn stamp(
        m: *Meter,
        arena: std.mem.Allocator,
        text: []const u8,
    ) error{OutOfMemory}![]const u8 {
        if (m.quotes.count() == 0) return text;
        var cut = @min(text.len, 256);
        while (cut > 0 and cut < text.len and text[cut] & 0xC0 == 0x80) cut -= 1;
        const head = text[0..cut];
        assert(head.len <= 256);
        const reply = std.mem.indexOf(u8, head, "\"type\":\"reply\"") != null;
        if (!reply and std.mem.indexOf(u8, head, "\"type\":\"update\"") == null) return text;
        const at = std.mem.indexOf(u8, head, "\"id\":") orelse return text;
        const digits = head[at + 5 ..];
        // The id's digits lie within the 256-byte head.
        var n: u32 = 0;
        while (n < digits.len and std.ascii.isDigit(digits[n])) n += 1;
        assert(n <= digits.len);
        const id = std.fmt.parseInt(u64, digits[0..n], 10) catch return text;
        const quote = m.quotes.get(id) orelse return text;
        // Each quote starts with its resumable mark, then a JSON object.
        assert(quote.len > 1);
        assert(quote[1] == '{');
        const charge = try arena.dupe(u8, quote[1..]);
        if (reply) {
            const failed = if (std.mem.indexOf(u8, text, "\"result\":")) |r| std.mem.startsWith(
                u8,
                text[r + 9 ..],
                "{\"Err\"",
            ) else false;
            if (failed or quote[0] != 'r') m.forget(id);
            if (failed) return text;
        }
        const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return text;
        return std.mem.concat(arena, u8, &.{ text[0..end], ",\"charge\":", charge, "}" });
    }
};

fn refuse(arena: std.mem.Allocator, id: u64, reason: []const u8) error{OutOfMemory}![]const u8 {
    var out: json.Out = .init(try arena.alloc(u8, reason.len * 6 + 64));
    out.raw("{\"type\":\"reply\",\"id\":") catch unreachable;
    out.int(id) catch unreachable;
    out.raw(",\"result\":{\"Err\":") catch unreachable;
    out.string(reason) catch unreachable;
    out.raw("}}") catch unreachable;
    assert(out.written().len > reason.len);
    return out.written();
}

/// `dollars`: six decimals without trailing zeros, after a dollar sign, from micro-dollars.
fn dollars(arena: std.mem.Allocator, micro: u64) error{OutOfMemory}![]const u8 {
    const text = try arena.print("${d}.{d:0>6}", .{ micro / 1_000_000, micro % 1_000_000 });
    const trimmed = std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, "0"), ".");
    assert(trimmed.len > 0);
    assert(trimmed[0] == '$');
    return trimmed;
}

/// `micro` micro-dollars as serde_json writes the f64 nearest them, ryu's shortest digits in its
/// layout: `0.01`, `2.0`, `0.00001`, `1e-6`. The six-place decimal is that f64's shortest form
/// below 2^53 micro-dollars, about nine billion dollars.
fn shortest(buf: *[48]u8, micro: u64) []const u8 {
    var digits_buf: [20]u8 = undefined;
    var d: []const u8 = std.fmt.bufPrint(&digits_buf, "{d}", .{micro}) catch unreachable;
    var k: i32 = -6;
    while (d.len > 1 and d[d.len - 1] == '0') {
        d = d[0 .. d.len - 1];
        k += 1;
    }
    assert(d.len >= 1);
    assert(d.len <= 20);
    const length: i32 = @intCast(d.len);
    // 10^(kk-1) <= value < 10^kk.
    const kk = length + k;
    var w = std.Io.Writer.fixed(buf);
    if (k >= 0 and kk <= 16) {
        w.writeAll(d) catch unreachable;
        w.splatByteAll('0', @intCast(k)) catch unreachable;
        w.writeAll(".0") catch unreachable;
    } else if (kk > 0 and kk <= 16) {
        const point: u32 = @intCast(kk);
        assert(point < d.len);
        w.print("{s}.{s}", .{ d[0..point], d[point..] }) catch unreachable;
    } else if (kk > -5 and kk <= 0) {
        w.writeAll("0.") catch unreachable;
        w.splatByteAll('0', @intCast(-kk)) catch unreachable;
        w.writeAll(d) catch unreachable;
    } else if (d.len == 1) {
        w.print("{s}e{d}", .{ d, kk - 1 }) catch unreachable;
    } else {
        w.print("{s}.{s}e{d}", .{ d[0..1], d[1..], kk - 1 }) catch unreachable;
    }
    assert(w.buffered().len >= d.len);
    return w.buffered();
}
