//! The rules a repository and its user wrote for coding agents, `AGENTS.md`, `CLAUDE.md`, and the
//! skills, read through the host filesystem interface in `fs.zig` and rendered as each harness
//! sends them. The engine places the two texts of `Rules` (`instructions` and `skills` in its
//! `settings`), so every host shares one discovery.
//!
//! The `claude` harness follows Claude Code 2.1.337, whose source is not public. What it reads was
//! observed on 2026-12-25 from `claude -p` against `zeptos-mock` in repositories built for it:
//! - `~/.claude/CLAUDE.md` and `~/.claude/rules/**.md` come first. Then each directory from the
//!   filesystem root to the working directory gives `CLAUDE.md`, `.claude/CLAUDE.md`,
//!   `.claude/rules/**.md`, and `CLAUDE.local.md`.
//! - `AGENTS.md` counts only when no directory gave a `CLAUDE.md` or `CLAUDE.local.md` with text.
//! - A rule with `paths` is left out, unless each path is empty or `**`.
//! - Front matter and block comments are cut, and the text is trimmed.
//! - `@path` imports a file, up to four levels deep, after the file that names it. A project
//!   file imports only from inside the working directory, also through a symlink. Code spans and
//!   fences import nothing.
//! - Skills are `~/.claude/skills/NAME/SKILL.md`, then `.claude/skills` from the working directory
//!   up to the git root. The first of a name wins, and `disable-model-invocation` hides one.
//!
//! The `codex` harness follows openai/codex at `rust-v0.178.0`, checked against `codex exec`:
//! - `codex-rs/core/src/agents_md.rs`: `AGENTS.override.md`, else `AGENTS.md`, in `$CODEX_HOME`,
//!   then in each directory from the git root to the working directory, within 32 KiB.
//! - `codex-rs/ext/skills/src/host_roots.rs`, `catalog_prompt.rs`, and `render.rs`: the skill
//!   roots, their aliases, the order of the skills, and the list, which names no description
//!   since `OmitSkillDescriptions` is on by default.
//!
//! The `generic` harness reads `~/.zeptos/AGENTS.md`, each directory below the home directory, and
//! the workspace. The origin and license of its format are in `THIRD_PARTY_NOTICES.md`.
//! The `grok` harness is zeptos's own, and the hosts read the same files for it. Grok Build also
//! reads `CLAUDE.md` and rules directories, which zeptos leaves to the `claude` harness.
//!
//! `Options.shared_skills` replaces the list of each harness with one that is the same for all: the
//! skills of `.agents`, `.claude`, and `.codex`, at any level, with their descriptions. Neither
//! upstream sends such a list.
//!
//! Differences from the upstreams, each zeptos's choice:
//! - Claude Code loads a skill with its `Skill` tool, which substitutes arguments. zeptos has no
//!   such tool, so the list names each `SKILL.md` and the model reads it. Commands
//!   (`.claude/commands`), managed policy files, and plugins are not read.
//! - The `claude` harness also lists `.agents/skills`, after `.claude/skills`, so one directory
//!   serves every harness.
//! - Claude Code reads a rules directory in the filesystem's order. zeptos sorts it, so two runs
//!   send the same bytes.
//! - Claude Code sends the rules as the first user message and lists the skills in its environment
//!   message. zeptos sends both as the last system blocks, which a summary keeps.
//! - Claude Code adds a subdirectory's rules once a tool reads a file in it. zeptos reads
//!   the rules once, when a session opens.
//! - Codex's `/etc/codex/skills`, its bundled skills, and `agents/openai.yaml` are not read.
//! - The generic harness sends Codex's skills list.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const fs = @import("fs.zig");
const path_ops = @import("paths.zig");
const Fs = fs.Fs;

pub const Harness = enum(u32) { claude = 0, codex = 1, generic = 2 };

pub const Options = struct {
    /// The working directory, absolute and resolved.
    root: []const u8,
    /// The user's home directory, or empty to read only the project's files.
    home: []const u8 = "",
    /// `$CODEX_HOME`, or empty for `~/.codex`.
    codex_home: []const u8 = "",
    harness: Harness,
    /// Lists the same skills with their descriptions on every harness, in place of its own list.
    shared_skills: bool = false,
};

/// The two texts, empty when there is nothing to say. Both live in the caller's arena.
pub const Rules = struct { instructions: []const u8 = "", skills: []const u8 = "" };

/// The bytes read of one file. Claude Code warns past 40,000 characters and reads the whole file.
const max_file = 256 << 10;
/// The bytes the rules of one session may hold together, on any harness.
const max_total = 256 << 10;
/// The bytes one load reads of all files together, most of which a rule for some paths or a
/// skill's own text never sends. The files past it are skipped.
const max_read = 8 << 20;
/// Codex's `project_doc_max_bytes`.
const codex_total = 32 << 10;
/// The most one generic rules file sends.
const generic_file = 64 << 10;
const max_files = 256;
/// The levels of `@path` imports Claude Code follows.
const max_imports = 4;
/// Codex's bound on the levels below a skill root, which also bounds Claude Code's rules.
const max_levels = 6;
/// The names one load reads in directories and in `@path` imports. It also bounds a directory that
/// links to itself.
const max_names = 64 << 10;
/// The directories one scan opens.
const max_directories = 1024;
const max_skills = 256;
const max_ancestors = 256;
/// The bytes of a skill list. Codex's default is 8,000 characters.
const max_listing = 8_000;
/// The characters of a skill's description in Claude Code's list, its ellipsis included.
const max_description = 1536;
comptime {
    assert(codex_total <= max_total);
    assert(generic_file <= max_file);
    assert(max_total <= max_read);
}

const claude_heading = "Codebase and user instructions are shown below. Be sure to adhere to " ++
    "these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you " ++
    "MUST follow them exactly as written.";

/// Who wrote a file, as Claude Code notes it beside the path.
const Origin = enum {
    user,
    project,
    local,

    fn note(origin: Origin) []const u8 {
        return switch (origin) {
            .user => "user's private global instructions for all projects",
            .project => "project instructions, checked into the codebase",
            .local => "user's private project instructions, not checked in",
        };
    }
};

/// zeptos's own text, after the description of Claude Code's `Skill` tool.
const claude_skills = "A skill is a packaged set of instructions the user or project has set up " ++
    "for a particular kind of task, stored in a SKILL.md file. When the task at hand is one a " ++
    "listed skill covers, read its file first and follow it in place of your default approach. " ++
    "Paths in it are relative to its directory. Users may also ask for one by name (`/<name>`).\n\n" ++
    "The following skills are available:\n";

const codex_skills = "<skills_instructions>\n## Skills\nA skill is a set of local instructions " ++
    "to follow that is stored in a `SKILL.md` file. Below is the list of skills that can be " ++
    "used. Each entry includes a name and a short path that can be expanded into an absolute " ++
    "path using the skill roots table.\n### Skill roots\n";

/// The guidance before the generic rules. zeptos adds no rules of subdirectories, so it does not
/// announce them.
const generic_guidance = "<project-instructions-guidance>\nDirect user instructions take " ++
    "precedence over project instructions. When project instructions conflict, follow the " ++
    "narrowest applicable project scope.\n</project-instructions-guidance>";

/// Reads the rules and skills for a session in `options.root`. A file that cannot be read is
/// skipped, as the upstreams skip it.
pub fn load(arena: Allocator, files: Fs, options: Options) Allocator.Error!Rules {
    assert(std.mem.startsWith(u8, options.root, "/"));
    assert(options.home.len == 0 or options.home[0] == '/');
    var reader: Reader = .{
        .arena = arena,
        .files = files,
        .options = options,
        .scratch = .init(arena),
    };
    reader.directories = try ancestors(arena, options.root);
    reader.repository = try reader.gitRoot();
    var found: Rules = switch (options.harness) {
        .claude => .{
            .instructions = try claudeInstructions(&reader),
            .skills = if (options.shared_skills) "" else try claudeSkills(&reader),
        },
        .codex => .{
            .instructions = try codexInstructions(&reader),
            .skills = if (options.shared_skills) "" else try codexSkills(&reader),
        },
        .generic => .{
            .instructions = try genericInstructions(&reader),
            .skills = if (options.shared_skills) "" else try codexSkills(&reader),
        },
    };
    if (options.shared_skills) found.skills = try sharedSkills(&reader);
    return found;
}

/// `root` and the directories above it, nearest first.
fn ancestors(arena: Allocator, root: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var next: ?[]const u8 = root;
    for (0..max_ancestors) |_| {
        const dir = next orelse break;
        try list.append(arena, dir);
        next = path_ops.parentOf(dir);
    }
    assert(list.items.len > 0);
    assert(list.items.len <= max_ancestors);
    return list.items;
}

const Reader = struct {
    arena: Allocator,
    files: Fs,
    options: Options,
    /// The working directory and the directories above it, nearest first.
    directories: []const []const u8 = &.{},
    /// How many of `directories` lie in the git repository, or null outside one.
    repository: ?u32 = null,
    /// The canonical paths read so far, so no file is sent twice.
    seen: std.ArrayList([]const u8) = .empty,
    /// What one `@path` name needs until it is an import or not. The paths of 65,536 names in a
    /// directory 4,000 bytes long took 610 MB before a name reused the memory of the last.
    scratch: std.heap.ArenaAllocator,
    /// The bytes still to read of `max_read`, less the paths of the imports.
    left: u32 = max_read,
    /// The names still to read of `max_names`.
    names_left: u32 = max_names,

    fn join(r: *Reader, parts: []const []const u8) Allocator.Error![]const u8 {
        assert(parts.len > 0);
        assert(parts[0].len > 0);
        var path = parts[0];
        for (parts[1..]) |part| path = try path_ops.join(r.arena, path, part);
        return path;
    }

    fn gitRoot(r: *Reader) Allocator.Error!?u32 {
        for (r.directories, 1..) |dir, count| {
            const path = try r.join(&.{ dir, ".git" });
            if (try r.files.stat(r.arena, path, true) == .ok) return @intCast(count);
        }
        return null;
    }

    fn kind(r: *Reader, path: []const u8) Allocator.Error!?fs.Kind {
        return switch (try r.files.stat(r.arena, path, true)) {
            .ok => |stat| stat.kind,
            .not_found, .failed => null,
        };
    }

    /// Up to `limit` bytes of a text file as valid UTF-8, or null when it is no readable text.
    fn text(r: *Reader, path: []const u8, limit: u32) Allocator.Error!?[]const u8 {
        assert(limit > 0);
        assert(limit <= max_file);
        const stat = switch (try r.files.stat(r.arena, path, true)) {
            .ok => |stat| stat,
            .not_found, .failed => return null,
        };
        if (stat.kind != .file or r.left == 0) return null;
        // One byte more than the file, so the read that finds its end needs no second buffer.
        const buffer = try r.arena.alloc(u8, @intCast(@min(stat.size + 1, limit, r.left)));
        var length: u32 = 0;
        while (length < buffer.len) {
            const got = switch (try r.files.read(r.arena, path, length, buffer[length..])) {
                .ok => |n| n,
                .not_found, .failed => return null,
            };
            if (got == 0) break;
            length += @intCast(got);
        }
        r.left -= length;
        const bytes = buffer[0..length];
        if (std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
        return try lossy(r.arena, whole(bytes));
    }

    /// Whether `path` is new, by its canonical path, which it then records.
    fn fresh(r: *Reader, path: []const u8) Allocator.Error!bool {
        const real = switch (try r.files.realPath(r.arena, path)) {
            .ok => |real| real,
            .not_found, .failed => return false,
        };
        for (r.seen.items) |known| if (std.mem.eql(u8, known, real)) return false;
        if (r.seen.items.len >= max_files) return false;
        try r.seen.append(r.arena, real);
        assert(r.seen.items.len <= max_files);
        return true;
    }

    /// The files below `root` that `Scan` keeps, as paths relative to it, in byte order.
    fn scan(r: *Reader, root: []const u8, keep: Scan) Allocator.Error![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        var pending: std.ArrayList(struct { path: []const u8, level: u32 }) = .empty;
        try pending.append(r.arena, .{ .path = "", .level = 0 });
        for (0..max_directories) |_| {
            const at = pending.pop() orelse break;
            assert(at.level <= max_levels);
            const dir = if (at.path.len == 0) root else try r.join(&.{ root, at.path });
            const names = switch (try r.files.list(r.arena, dir)) {
                .ok => |names| names,
                .not_found, .failed => continue,
            };
            for (names) |name| {
                if (r.names_left == 0) break;
                r.names_left -= 1;
                if (name.len == 0 or name[0] == '.') continue;
                const relative = if (at.path.len == 0) name else try r.join(&.{ at.path, name });
                if (keep.matches(name)) {
                    if (found.items.len < max_files) try found.append(r.arena, relative);
                    continue;
                }
                if (at.level == keep.levels()) continue;
                if (try r.kind(try r.join(&.{ root, relative })) != .directory) continue;
                try pending.append(r.arena, .{ .path = relative, .level = at.level + 1 });
            }
        }
        // At most `max_files` names, for which the block sort of `std.mem.sort` is 7 KB more wasm.
        std.sort.insertion([]const u8, found.items, {}, lessThan);
        assert(found.items.len <= max_files);
        return found.items;
    }
};

const Scan = enum {
    /// Every `.md` file, for `.claude/rules`.
    rules,
    /// `NAME/SKILL.md`, for `.claude/skills`.
    skills,
    /// `SKILL.md` at any level, for Codex.
    nested_skills,

    fn matches(scan: Scan, name: []const u8) bool {
        return switch (scan) {
            .rules => std.mem.endsWith(u8, name, ".md"),
            .skills, .nested_skills => std.mem.eql(u8, name, "SKILL.md"),
        };
    }

    fn levels(scan: Scan) u32 {
        return if (scan == .skills) 1 else max_levels;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// `bytes` without a UTF-8 sequence that a limit cut at its end.
fn whole(bytes: []const u8) []const u8 {
    var start = bytes.len;
    while (start > 0 and bytes.len - start < 4) {
        start -= 1;
        const length = std.unicode.utf8ByteSequenceLength(bytes[start]) catch continue;
        return if (length > bytes.len - start) bytes[0..start] else bytes;
    }
    return bytes;
}

/// `bytes` with U+FFFD for what is not UTF-8.
fn lossy(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    const text = try arena.print("{f}", .{std.unicode.fmtUtf8(bytes)});
    assert(std.unicode.utf8ValidateSlice(text));
    return text;
}

/// The longest prefix of `text` within `limit` bytes that ends between two characters.
fn cut(text: []const u8, limit: u32) []const u8 {
    if (text.len <= limit) return text;
    const kept = whole(text[0..limit]);
    assert(kept.len <= limit);
    return kept;
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

const Claude = struct {
    reader: *Reader,
    out: std.ArrayList(u8) = .empty,

    const Entry = struct { path: []const u8, level: u32 };

    /// Sends the file at `path` and what it imports. Returns whether the file itself held text.
    fn add(c: *Claude, path: []const u8, origin: Origin) Allocator.Error!bool {
        const r = c.reader;
        assert(path.len > 0);
        var pending: std.ArrayList(Entry) = .empty;
        try pending.append(r.arena, .{ .path = path, .level = 0 });
        var held = false;
        for (0..max_files) |_| {
            const at = pending.pop() orelse break;
            assert(at.level <= max_imports);
            if (c.out.items.len >= max_total) break;
            if (try r.kind(at.path) != .file) continue;
            if (!try r.fresh(at.path)) continue;
            const file = try r.text(at.path, max_file) orelse continue;
            const front = frontMatter(file);
            // A rule for some paths waits for a file on them, which zeptos does not track.
            if (front.head) |head| if (forSomePaths(head)) continue;
            // The indent of the first line decides whether it is code, so imports read it whole.
            const text = try withoutComments(r.arena, front.body);
            const body = trimmed(text);
            if (at.level == 0) held = body.len > 0;
            try c.write(at.path, origin, body);
            if (at.level == max_imports) continue;
            const imports = try importsOf(r, at.path, text, origin == .user);
            // The last pushed is read first, so an import's own imports follow it.
            var i = imports.len;
            while (i > 0) : (i -= 1) try pending.append(
                r.arena,
                .{ .path = imports[i - 1], .level = at.level + 1 },
            );
        }
        return held;
    }

    fn write(
        c: *Claude,
        path: []const u8,
        origin: Origin,
        body: []const u8,
    ) Allocator.Error!void {
        if (body.len == 0) return;
        const room = max_total -| c.out.items.len;
        const kept = cut(body, @intCast(room));
        if (kept.len == 0) return;
        try c.out.print(
            c.reader.arena,
            "\n\nContents of {s} ({s}):\n\n{s}",
            .{ path, origin.note(), kept },
        );
        assert(c.out.items.len > kept.len);
    }

    fn addRules(c: *Claude, root: []const u8, origin: Origin) Allocator.Error!void {
        assert(root.len > 0);
        for (try c.reader.scan(root, .rules)) |name|
            _ = try c.add(try c.reader.join(&.{ root, name }), origin);
    }
};

fn claudeInstructions(r: *Reader) Allocator.Error![]const u8 {
    var c: Claude = .{ .reader = r };
    if (r.options.home.len > 0) {
        _ = try c.add(try r.join(&.{ r.options.home, ".claude", "CLAUDE.md" }), .user);
        try c.addRules(try r.join(&.{ r.options.home, ".claude", "rules" }), .user);
    }
    var held = false;
    var i = r.directories.len;
    while (i > 0) : (i -= 1) {
        const dir = r.directories[i - 1];
        if (try c.add(try r.join(&.{ dir, "CLAUDE.md" }), .project)) held = true;
        const nested = try r.join(&.{ dir, ".claude", "CLAUDE.md" });
        if (try c.add(nested, .project)) held = true;
        try c.addRules(try r.join(&.{ dir, ".claude", "rules" }), .project);
        if (try c.add(try r.join(&.{ dir, "CLAUDE.local.md" }), .local)) held = true;
    }
    if (!held) {
        i = r.directories.len;
        while (i > 0) : (i -= 1)
            _ = try c.add(try r.join(&.{ r.directories[i - 1], "AGENTS.md" }), .project);
    }
    if (c.out.items.len == 0) return "";
    return r.arena.print(
        "<system-reminder>\n{s}{s}\n</system-reminder>",
        .{ claude_heading, c.out.items },
    );
}

const FrontMatter = struct { head: ?[]const u8, body: []const u8 };

/// Splits a file at its YAML front matter, `---` lines around it at the very start.
fn frontMatter(file: []const u8) FrontMatter {
    const none: FrontMatter = .{ .head = null, .body = file };
    var lines = std.mem.splitScalar(u8, file, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), " \t\r"), "---")) return none;
    const start = lines.index orelse return none;
    // Each step takes a line, so the loop ends with the file.
    while (lines.next()) |line| {
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), "---")) continue;
        const rest = lines.index orelse file.len;
        const end = rest - @min(rest, line.len + 1);
        assert(start <= file.len);
        return .{ .head = file[start..@max(start, @min(end, file.len))], .body = file[rest..] };
    }
    return none;
}

/// A top-level key's value in front matter: a plain or quoted scalar, its continuation lines, or
/// a `>` or `|` block, on one line. Null without the key, and empty for a list or a map.
fn value(arena: Allocator, head: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
    assert(key.len > 0);
    var lines = std.mem.splitScalar(u8, head, '\n');
    const first = while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        if (line.len == key.len or line[key.len] != ':') continue;
        break trimmed(line[key.len + 1 ..]);
    } else return null;
    const mark: u8 = if (first.len > 0) first[0] else 0;
    const block = mark == '>' or mark == '|';
    const quoted = mark == '"' or mark == '\'';
    var out: std.ArrayList(u8) = .empty;
    if (!block) try out.appendSlice(arena, if (quoted) first else withoutNote(first));
    while (lines.next()) |line| {
        const part = trimmed(line);
        if (part.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') break;
        // An indented list or map under a bare key is no scalar.
        if (!block and first.len == 0) break;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, if (block or quoted) part else withoutNote(part));
    }
    assert(out.items.len <= head.len + 1);
    return if (quoted) try unquoted(arena, out.items) else out.items;
}

/// A line of a plain scalar without its YAML comment.
fn withoutNote(line: []const u8) []const u8 {
    if (std.mem.startsWith(u8, line, "#")) return "";
    const end = std.mem.indexOf(u8, line, " #") orelse return line;
    assert(end < line.len);
    return trimmed(line[0..end]);
}

/// The text of a quoted scalar, up to its closing quote. A single quote doubles to escape itself,
/// and a backslash escapes a character between double quotes.
fn unquoted(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    assert(text.len > 0);
    const mark = text[0];
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 1;
    // Each step passes a character or more, so the loop ends with the text.
    while (i < text.len) : (i += 1) {
        const next = if (i + 1 < text.len) text[i + 1] else 0;
        const escape = (mark == '"' and text[i] == '\\') or (mark == '\'' and next == '\'');
        if (text[i] == mark and !escape) break;
        if (!escape or (text[i] != '\\' and text[i] != mark) or next == 0) {
            try out.append(arena, text[i]);
            continue;
        }
        try out.append(arena, if (mark == '"' and (next == 'n' or next == 't')) ' ' else next);
        i += 1;
    }
    assert(out.items.len < text.len);
    return out.items;
}

/// Whether the `paths` of a rule's front matter, a scalar or a list, name less than everything.
fn forSomePaths(head: []const u8) bool {
    var lines = std.mem.splitScalar(u8, head, '\n');
    var line = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "paths:")) break line["paths:".len..];
    } else return false;
    // Each step takes a line, so the loop ends with the front matter.
    while (true) {
        const end = if (std.mem.startsWith(u8, trimmed(line), "#")) 0 else line.len;
        const text = line[0 .. std.mem.indexOf(u8, line[0..end], " #") orelse end];
        var paths = std.mem.splitScalar(u8, text, ',');
        while (paths.next()) |part| {
            // The marks of a list and of a string, and YAML's null.
            const path = std.mem.trim(u8, part, " \t\r-[]\"'~");
            const base = if (std.mem.endsWith(u8, path, "/**")) path[0 .. path.len - 3] else path;
            if (base.len > 0 and !std.mem.eql(u8, base, "**")) return true;
        }
        line = lines.next() orelse return false;
        if (line.len > 0 and std.mem.indexOfScalar(u8, " \t\r-#", line[0]) == null) return false;
        if (std.mem.startsWith(u8, line, "---")) return false;
    }
}

/// Tracks Markdown's code blocks, fenced and indented, line by line.
const Fence = struct {
    mark: u8 = 0,
    /// The marks that opened the fence. Fewer do not close it.
    length: u32 = 0,
    /// The last line was blank, or inside an indented block.
    open: bool = true,
    /// The last line without an indent starts a list item, whose content is indented too.
    list: bool = false,

    /// Whether `line` is inside a code block or opens or closes one.
    fn code(f: *Fence, line: []const u8) bool {
        const start = std.mem.trim(u8, line, " \t\r");
        const first = if (start.len > 0) start[0] else 0;
        const mark = if (first == '`' or first == '~') first else 0;
        const marks: [1]u8 = .{mark};
        const length = std.mem.indexOfNone(u8, start, &marks) orelse start.len;
        const rest = start[length..];
        if (f.mark != 0) {
            if (mark == f.mark and length >= f.length and rest.len == 0) f.mark = 0;
            return true;
        }
        if (start.len == 0) {
            f.open = true;
            return false;
        }
        const indented = std.mem.startsWith(u8, line, "    ") or line[0] == '\t';
        if (indented and f.open and !f.list) return true;
        f.open = false;
        if (line[0] != ' ' and line[0] != '\t') f.list = listItem(line);
        // A backtick after the marks makes them a code span.
        if (length < 3 or mark == 0) return false;
        if (mark == '`' and std.mem.indexOfScalar(u8, rest, '`') != null) return false;
        f.mark = mark;
        f.length = @intCast(length);
        assert(f.length >= 3);
        return true;
    }

    fn listItem(line: []const u8) bool {
        assert(line.len > 0);
        const end = std.mem.indexOfNone(u8, line, "0123456789") orelse return false;
        if (end + 1 >= line.len or line[end + 1] != ' ') return false;
        const marks: []const u8 = if (end == 0) "-*+" else ".)";
        return std.mem.indexOfScalar(u8, marks, line[end]) != null;
    }
};

/// `text` without the HTML comments that start a line, and without the blank lines after one.
/// A comment inside a line or a fence stays.
fn withoutComments(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, text, "<!--") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var fence: Fence = .{};
    var at: u32 = 0;
    // Each step moves `at` forward, so the loop ends with the text.
    while (at < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..end];
        const code = fence.code(line);
        const start = std.mem.trimStart(u8, line, " ");
        const close = if (!code and std.mem.startsWith(u8, start, "<!--"))
            std.mem.indexOfPos(u8, text, end - start.len, "-->")
        else
            null;
        if (close) |found| {
            const after = found + "-->".len;
            const stop = std.mem.indexOfNonePos(u8, text, after, " \t\r") orelse text.len;
            const blank = stop == text.len or text[stop] == '\n';
            const next = if (blank)
                std.mem.indexOfNonePos(u8, text, stop, "\r\n") orelse text.len
            else
                after;
            assert(next > at);
            at = @intCast(next);
            continue;
        }
        const next = @min(end + 1, text.len);
        try out.appendSlice(arena, text[at..next]);
        assert(next > at);
        at = @intCast(next);
    }
    assert(out.items.len <= text.len);
    return out.items;
}

/// The files `body` imports with `@path`, in order, as absolute paths.
fn importsOf(
    r: *Reader,
    path: []const u8,
    body: []const u8,
    anywhere: bool,
) Allocator.Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    const directory = path_ops.parentOf(path) orelse return &.{};
    var fence: Fence = .{};
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (fence.code(line)) continue;
        var span: u32 = 0;
        for (line, 0..) |c, i| {
            if (i < span) continue;
            if (c == '`') span = spanEnd(line, @intCast(i));
            if (c != '@') continue;
            if (i > 0 and std.mem.indexOfScalar(u8, " \t*_", line[i - 1]) == null) continue;
            // An `@` inside a name starts no other, so the names of a line together fit in it.
            const token = importToken(line[i + 1 ..]);
            span = @intCast(i + 1 + token.len);
            _ = r.scratch.reset(.retain_capacity);
            const scratch = r.scratch.allocator();
            const name = try importName(scratch, token);
            if (name.len == 0 or found.items.len >= max_files) continue;
            if (r.names_left == 0) break;
            r.names_left -= 1;
            const target = if (std.mem.startsWith(u8, name, "~/"))
                if (r.options.home.len == 0) continue else try path_ops.join(
                    scratch,
                    r.options.home,
                    name[2..],
                )
            else
                try path_ops.resolve(scratch, directory, name);
            // The canonical path, so a symlink in a repository names no file outside it.
            const real = switch (try r.files.realPath(scratch, target)) {
                .ok => |real| real,
                .not_found, .failed => continue,
            };
            if (!anywhere and !inside(r.options.root, target)) continue;
            if (!anywhere and !inside(r.options.root, real)) continue;
            if (target.len > r.left) break;
            r.left -= @intCast(target.len);
            try found.append(r.arena, try r.arena.dupe(u8, target));
        }
    }
    assert(found.items.len <= max_files);
    return found.items;
}

/// Where the code span that opens with the backticks at `start` ends. Backticks that no run of
/// the same length closes on the line open none, so the end is the end of the run itself.
fn spanEnd(line: []const u8, start: u32) u32 {
    assert(line[start] == '`');
    const open = std.mem.indexOfNonePos(u8, line, start, "`") orelse return @intCast(line.len);
    var at = open;
    // Each step passes a run of backticks, so the loop ends with the line.
    while (std.mem.indexOfScalarPos(u8, line, at, '`')) |run| {
        at = std.mem.indexOfNonePos(u8, line, run, "`") orelse line.len;
        if (at - run == open - start) return @intCast(at);
    }
    assert(open > start);
    return @intCast(open);
}

/// The start of `rest`, up to a backtick or a space that no backslash escapes.
fn importToken(rest: []const u8) []const u8 {
    for (rest, 0..) |c, i| {
        const escaped = i > 0 and rest[i - 1] == '\\';
        if (c == '`' or (std.ascii.isWhitespace(c) and !escaped)) return rest[0..i];
    }
    return rest;
}

/// The path an `@` names: its token without the escapes of spaces and without emphasis marks.
fn importName(arena: Allocator, token: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (token, 0..) |c, i| {
        if (c == '\\' and i + 1 < token.len and token[i + 1] == ' ') continue;
        try out.append(arena, c);
    }
    assert(out.items.len <= token.len);
    return std.mem.trimEnd(u8, out.items, "*_");
}

/// Whether the resolved `path` lies in `directory`.
fn inside(directory: []const u8, path: []const u8) bool {
    assert(directory.len > 0);
    if (!std.mem.startsWith(u8, path, directory)) return false;
    if (std.mem.endsWith(u8, directory, "/")) return true;
    return path.len > directory.len and path[directory.len] == '/';
}

const Skill = struct { name: []const u8, description: []const u8, path: []const u8 };

fn claudeSkills(r: *Reader) Allocator.Error![]const u8 {
    var skills: std.ArrayList(Skill) = .empty;
    const kinds = [_][]const u8{ ".claude", ".agents" };
    for (kinds) |vendor| {
        if (r.options.home.len > 0) try claudeRoot(
            r,
            &skills,
            try r.join(&.{ r.options.home, vendor, "skills" }),
            .skills,
        );
        const count = r.repository orelse r.directories.len;
        for (r.directories[0..count]) |dir|
            try claudeRoot(r, &skills, try r.join(&.{ dir, vendor, "skills" }), .skills);
    }
    if (skills.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(r.arena, claude_skills);
    for (skills.items, 0..) |skill, i| {
        const line = try r.arena.print(
            "\n- {s}: {s} (file: {s})",
            .{ skill.name, skill.description, skill.path },
        );
        if (out.items.len + line.len > max_listing) {
            try omitted(r.arena, &out, skills.items.len - i);
            break;
        }
        try out.appendSlice(r.arena, line);
    }
    assert(out.items.len > claude_skills.len);
    return out.items;
}

/// The characters of a description in the shared list. Each length is tried until every skill fits.
const shared_descriptions = [_]u32{ max_description, 500, 200, 80, 0 };

/// One list for every harness. The user's skills come first, as in `claudeSkills`, and the first of
/// a name wins.
fn sharedSkills(r: *Reader) Allocator.Error![]const u8 {
    // A file that gave a rule can be a skill too, so the bound on rule files does not count here.
    r.left = max_read;
    r.names_left = max_names;
    var skills: std.ArrayList(Skill) = .empty;
    for ([_][]const u8{ ".agents", ".claude", ".codex" }) |vendor| {
        const codex = std.mem.eql(u8, vendor, ".codex");
        const user = if (codex) try codexHome(r) else if (r.options.home.len > 0)
            try r.join(&.{ r.options.home, vendor })
        else
            null;
        if (user) |dir| try claudeRoot(r, &skills, try r.join(&.{ dir, "skills" }), .nested_skills);
        for (r.directories[0 .. r.repository orelse r.directories.len]) |dir|
            try claudeRoot(
                r,
                &skills,
                try r.join(&.{ dir, vendor, "skills" }),
                .nested_skills,
            );
    }
    if (skills.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    for (shared_descriptions) |length| {
        out.clearRetainingCapacity();
        try out.appendSlice(r.arena, claude_skills);
        for (skills.items, 0..) |skill, i| {
            const about = if (length == 0) "" else try shorten(r.arena, skill.description, length);
            const line = try r.arena.print("\n- {s}{s}{s} (file: {s})", .{
                skill.name, if (about.len > 0) ": " else "", about, skill.path,
            });
            if (out.items.len + line.len > max_listing) {
                try omitted(r.arena, &out, skills.items.len - i);
                break;
            }
            try out.appendSlice(r.arena, line);
        } else break;
    }
    assert(out.items.len > claude_skills.len);
    return out.items;
}

/// Codex's last line of a list that is cut.
fn omitted(arena: Allocator, out: *std.ArrayList(u8), count: usize) Allocator.Error!void {
    assert(count > 0);
    try out.print(
        arena,
        "\n- {d} additional skill{s} omitted from this bounded skills list.",
        .{ count, if (count == 1) "" else "s" },
    );
}

/// Adds the skills that `keep` finds below `root`, each named by its own directory.
fn claudeRoot(
    r: *Reader,
    skills: *std.ArrayList(Skill),
    root: []const u8,
    keep: Scan,
) Allocator.Error!void {
    next: for (try r.scan(root, keep)) |relative| {
        const name = path_ops.basename(path_ops.parentOf(relative) orelse continue);
        assert(name.len > 0);
        for (skills.items) |known| if (std.mem.eql(u8, known.name, name)) continue :next;
        if (skills.items.len >= max_skills) return;
        const path = try r.join(&.{ root, relative });
        const file = try r.text(path, max_file) orelse continue;
        const front = frontMatter(file);
        const head = front.head orelse "";
        const hidden = try value(r.arena, head, "disable-model-invocation") orelse "";
        if (std.ascii.eqlIgnoreCase(hidden, "true")) continue;
        var description = try value(r.arena, head, "description") orelse "";
        if (description.len == 0) description = firstLine(front.body);
        if (try value(r.arena, head, "when_to_use")) |when| if (when.len > 0) {
            description = try r.arena.print("{s} - {s}", .{ description, when });
        };
        try skills.append(r.arena, .{
            .name = name,
            .description = try shorten(r.arena, description, max_description),
            .path = path,
        });
    }
}

/// The first line with text, without the marks of a heading.
fn firstLine(body: []const u8) []const u8 {
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const text = trimmed(std.mem.trimStart(u8, trimmed(line), "#"));
        if (text.len > 0) return text;
    }
    return "";
}

/// A description within `limit` characters, cut before an ellipsis.
fn shorten(arena: Allocator, text: []const u8, limit: u32) Allocator.Error![]const u8 {
    assert(std.unicode.utf8ValidateSlice(text));
    var view = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    var count: u32 = 0;
    var end: usize = 0;
    // Each step takes a character, so the loop ends with the text.
    while (view.nextCodepointSlice()) |_| {
        count += 1;
        if (count == limit - 1) end = view.i;
    }
    if (count <= limit) return text;
    assert(end > 0);
    return arena.print("{s}\u{2026}", .{text[0..end]});
}

/// `$CODEX_HOME`, or null without a home directory.
fn codexHome(r: *Reader) Allocator.Error!?[]const u8 {
    if (r.options.codex_home.len > 0) return r.options.codex_home;
    if (r.options.home.len == 0) return null;
    return try r.join(&.{ r.options.home, ".codex" });
}

/// `AGENTS.override.md` when `dir` has one, else `AGENTS.md`, up to `limit` bytes.
fn codexFile(r: *Reader, dir: []const u8, limit: u32) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    assert(limit > 0);
    for ([_][]const u8{ "AGENTS.override.md", "AGENTS.md" }) |name| {
        const path = try r.join(&.{ dir, name });
        if (try r.kind(path) == .file) return r.text(path, limit);
    }
    return null;
}

fn codexInstructions(r: *Reader) Allocator.Error![]const u8 {
    var user: []const u8 = "";
    if (try codexHome(r)) |home| user = trimmed(try codexFile(r, home, max_file) orelse "");
    var project: std.ArrayList(u8) = .empty;
    var remaining: u32 = codex_total;
    // Without a repository only the working directory counts.
    var i = r.repository orelse 1;
    assert(i <= r.directories.len);
    while (i > 0 and remaining > 0) : (i -= 1) {
        const doc = try codexFile(r, r.directories[i - 1], remaining) orelse continue;
        if (trimmed(doc).len == 0) continue;
        if (project.items.len > 0) try project.appendSlice(r.arena, "\n\n");
        try project.appendSlice(r.arena, doc);
        remaining -|= @intCast(doc.len);
    }
    if (user.len == 0 and project.items.len == 0) return "";
    const both = user.len > 0 and project.items.len > 0;
    return r.arena.print(
        "# AGENTS.md instructions{s}{s}\n\n<INSTRUCTIONS>\n{s}{s}{s}\n</INSTRUCTIONS>",
        .{
            if (project.items.len > 0) " for " else "",
            if (project.items.len > 0) r.options.root else "",
            user,
            if (both) "\n\n--- project-doc ---\n\n" else "",
            project.items,
        },
    );
}

const CodexSkill = struct {
    name: []const u8,
    path: []const u8,
    root: u32,
    /// Whether the repository holds it, which lists it before the user's.
    project: bool,

    fn before(_: void, a: CodexSkill, b: CodexSkill) bool {
        if (a.project != b.project) return a.project;
        const names = std.mem.order(u8, a.name, b.name);
        if (names != .eq) return names == .lt;
        if (a.root != b.root) return a.root < b.root;
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

const CodexRoot = struct { path: []const u8, project: bool };

/// The skill roots in Codex's order: each `.codex/skills` from the working directory up, the
/// user's, then each `.agents/skills` from the git root down.
fn codexRoots(r: *Reader) Allocator.Error![]const CodexRoot {
    var roots: std.ArrayList(CodexRoot) = .empty;
    const directories = r.directories[0 .. r.repository orelse 1];
    for (directories) |dir|
        try roots.append(r.arena, .{
            .path = try r.join(&.{ dir, ".codex", "skills" }),
            .project = true,
        });
    if (try codexHome(r)) |home| try roots.append(
        r.arena,
        .{ .path = try r.join(&.{ home, "skills" }), .project = false },
    );
    if (r.options.home.len > 0) try roots.append(r.arena, .{
        .path = try r.join(&.{ r.options.home, ".agents", "skills" }),
        .project = false,
    });
    var i = directories.len;
    while (i > 0) : (i -= 1) try roots.append(r.arena, .{
        .path = try r.join(&.{ directories[i - 1], ".agents", "skills" }),
        .project = true,
    });
    assert(roots.items.len >= directories.len * 2);
    return roots.items;
}

fn codexSkills(r: *Reader) Allocator.Error![]const u8 {
    var skills: std.ArrayList(CodexSkill) = .empty;
    var table: std.ArrayList(u8) = .empty;
    var used: u32 = 0;
    for (try codexRoots(r)) |root| {
        const before = skills.items.len;
        for (try r.scan(root.path, .nested_skills)) |relative| {
            if (skills.items.len >= max_skills) break;
            const path = try r.join(&.{ root.path, relative });
            const file = try r.text(path, max_file) orelse continue;
            const head = frontMatter(file).head orelse continue;
            const description = try value(r.arena, head, "description") orelse "";
            if (description.len == 0) continue;
            const directory = path_ops.basename(path_ops.parentOf(relative) orelse continue);
            const named = try value(r.arena, head, "name") orelse "";
            if (!try r.fresh(path)) continue;
            try skills.append(r.arena, .{
                .name = if (named.len > 0) named else directory,
                .path = relative,
                .root = used,
                .project = root.project,
            });
        }
        if (skills.items.len == before) continue;
        try table.print(r.arena, "- `r{d}` = `{s}`\n", .{ used, root.path });
        used += 1;
    }
    if (skills.items.len == 0) return "";
    assert(used > 0);
    std.sort.insertion(CodexSkill, skills.items, {}, CodexSkill.before);
    return codexListing(r.arena, table.items, skills.items);
}

fn codexListing(
    arena: Allocator,
    table: []const u8,
    skills: []const CodexSkill,
) Allocator.Error![]const u8 {
    assert(skills.len > 0);
    assert(table.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, codex_skills);
    try out.appendSlice(arena, table);
    try out.appendSlice(arena, "### Available skills");
    const start = out.items.len;
    for (skills, 0..) |skill, i| {
        const line = try arena.print(
            "\n- {s}: (file: r{d}/{s})",
            .{ skill.name, skill.root, skill.path },
        );
        if (out.items.len - start + line.len > max_listing) {
            try omitted(arena, &out, skills.len - i);
            break;
        }
        try out.appendSlice(arena, line);
    }
    try out.appendSlice(arena, "\n</skills_instructions>");
    return out.items;
}

const generic_file_name = "AGENTS.md";

fn genericInstructions(r: *Reader) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const home = r.options.home;
    const root = r.options.root;
    if (home.len > 0) {
        const path = try r.join(&.{ home, ".zeptos", generic_file_name });
        try genericSection(r, &out, "global-rules", path, null);
        // The directories between the home directory and the workspace give scoped rules.
        var i = r.directories.len;
        while (i > 1) : (i -= 1) {
            const dir = r.directories[i - 1];
            if (!inside(home, dir)) continue;
            const file = try r.join(&.{ dir, generic_file_name });
            try genericSection(r, &out, "scoped-rules", file, dir);
        }
    }
    const own = try r.join(&.{ root, generic_file_name });
    try genericSection(r, &out, "project-rules", own, null);
    if (out.items.len == 0) return "";
    assert(std.mem.startsWith(u8, out.items, "\n\n<"));
    return r.arena.print("{s}{s}", .{ generic_guidance, out.items });
}

fn genericSection(
    r: *Reader,
    out: *std.ArrayList(u8),
    tag: []const u8,
    path: []const u8,
    scope: ?[]const u8,
) Allocator.Error!void {
    assert(tag.len > 0);
    if (out.items.len >= max_total / 2) return;
    const body = trimmed(try r.text(path, generic_file) orelse return);
    if (body.len == 0) return;
    // A path in the workspace is named relative to it, and any other in full.
    const own = inside(r.options.root, path);
    const shown = if (own) path[r.options.root.len..] else path;
    try out.print(r.arena, "\n\n<{s} from=\"", .{tag});
    try attribute(r.arena, out, if (own) std.mem.trimStart(u8, shown, "/") else shown);
    if (scope) |dir| {
        try out.appendSlice(r.arena, "\" scope=\"");
        try attribute(r.arena, out, dir);
    }
    try out.print(r.arena, "\">\n{s}\n</{s}>", .{ body, tag });
    assert(out.items.len > body.len);
}

/// Markup, quotes, and control characters as character references, for a path in an attribute.
fn attribute(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        0...0x1f, 0x7f => try out.print(arena, "&#x{x:0>2};", .{c}),
        else => try out.append(arena, c),
    };
}

const testing = std.testing;

/// A workspace whose rules, skills, and imports all hold the fuzzed bytes.
const OneFile = struct {
    bytes: []const u8,

    fn fake(self: *OneFile) Fs {
        return .{ .ctx = self, .vtable = &.{
            .realPath = realPath,
            .stat = stat,
            .readLink = undefined,
            .read = read,
            .list = list,
            .makePath = undefined,
            .writeAtomic = undefined,
            .remove = undefined,
        } };
    }

    fn realPath(_: *anyopaque, _: Allocator, path: []const u8) Fs.Error!fs.Outcome([]const u8) {
        return .{ .ok = path };
    }

    fn stat(ctx: *anyopaque, _: Allocator, path: []const u8, _: bool) Fs.Error!fs.Outcome(fs.Stat) {
        const self: *OneFile = @ptrCast(@alignCast(ctx));
        const name = path_ops.basename(path);
        if (std.mem.eql(u8, name, "AGENTS.override.md")) return .not_found;
        const directory = std.mem.eql(u8, name, ".git") or std.mem.eql(u8, name, "lint");
        return .{ .ok = .{
            .kind = if (directory) .directory else .file,
            .size = self.bytes.len,
            .mtime_ns = 0,
        } };
    }

    fn read(
        ctx: *anyopaque,
        _: Allocator,
        _: []const u8,
        offset: u64,
        buffer: []u8,
    ) Fs.Error!fs.Outcome(u32) {
        const self: *OneFile = @ptrCast(@alignCast(ctx));
        const rest = self.bytes[@min(offset, self.bytes.len)..];
        const n = @min(rest.len, buffer.len);
        @memcpy(buffer[0..n], rest[0..n]);
        return .{ .ok = @intCast(n) };
    }

    fn list(
        _: *anyopaque,
        _: Allocator,
        dir: []const u8,
    ) Fs.Error!fs.Outcome([]const []const u8) {
        const name = path_ops.basename(dir);
        if (std.mem.eql(u8, name, "skills")) return .{ .ok = &.{"lint"} };
        if (std.mem.eql(u8, name, "lint")) return .{ .ok = &.{"SKILL.md"} };
        if (std.mem.eql(u8, name, "rules")) return .{ .ok = &.{"all.md"} };
        return .not_found;
    }
};

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [4096]u8 = undefined;
    try expectLoad(buffer[0..smith.slice(&buffer)]);
}

/// Loads `bytes` as every file, for each harness.
fn expectLoad(bytes: []const u8) !void {
    var file: OneFile = .{ .bytes = bytes };
    for (std.enums.values(Harness)) |harness| for ([_]bool{ false, true }) |shared| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const found = try load(arena.allocator(), file.fake(), .{
            .root = "/w",
            .harness = harness,
            .shared_skills = shared,
        });
        try testing.expect(std.unicode.utf8ValidateSlice(found.instructions));
        try testing.expect(std.unicode.utf8ValidateSlice(found.skills));
        try testing.expect(found.skills.len <= max_listing + 1024);
        // Memory grows with the input, not with its square.
        try testing.expect(arena.queryCapacity() <= max_fuzz_memory);
        // Text without front matter, comments, or NUL reaches the model as it is.
        const text = trimmed(bytes);
        const plain = std.unicode.utf8ValidateSlice(bytes) and
            !std.mem.startsWith(u8, bytes, "---") and
            std.mem.indexOf(u8, bytes, "<!--") == null and
            std.mem.indexOfScalar(u8, bytes, 0) == null;
        if (plain) try testing.expect(std.mem.indexOf(u8, found.instructions, text) != null);
    };
}

/// The bytes a load of one 4 KiB file may take, which counts as up to `max_files` files. The files
/// and the paths of their imports take `max_read` at most. The arena keeps old copies of what grew,
/// and the largest load measured took 1.6 times `max_read`.
const max_fuzz_memory = 4 * max_read;

test "fuzz: a load keeps plain text, sends UTF-8, and takes bounded memory" {
    // Fuzzed with `zig build fuzz --fuzz`. Without it, the corpus runs once. `deep_imports` stays out
    // of the corpus, since it takes four times as long to load as the other entries.
    try expectLoad(&deep_imports);
    try testing.fuzz({}, fuzzOne, .{ .corpus = &.{
        corpusEntry("Read @docs/style.md first.\n\n````\n```\n@none.md\n````\n\n    @none.md\n"),
        corpusEntry("---\npaths:\n  - \"**\"\n---\nWrite short commits.\n<!-- For people. -->\n"),
        corpusEntry("---\nname: 'it''s'\ndescription: >\n  Fix\n  it # now\n---\n# Lint\n"),
        corpusEntry("---\npaths: [\"{a,b}/**\", 'c'\n"),
        corpusEntry("``a` @b\\ c*_ \xff\xe2\x80"),
        corpusEntry(&many_imports),
    } });
}

/// 1,365 names in one word, which an earlier version read as 1,365 overlapping paths.
const many_imports: [4095]u8 = @bitCast(@as([1365][3]u8, @splat("@x_".*)));

/// An import in a directory of 3,000 bytes, then 200 names beside it, whose paths each repeat the
/// directories of the files above them. They took 50 MB before a name reused the memory of the last.
const deep_imports: [3603]u8 = ("@" ++ @as([3000]u8, @splat('d')) ++ "/x").* ++
    @as([600]u8, @bitCast(@as([200][3]u8, @splat(" @y".*))));

/// A corpus entry as `fuzzOne` reads it through `Smith`: the input's length as a little-endian
/// u32, then the input.
fn corpusEntry(comptime input: []const u8) *const [input.len + 4]u8 {
    const bytes = comptime std.mem.toBytes(
        std.mem.nativeToLittle(u32, input.len),
    ) ++ input[0..input.len].*;
    return &bytes;
}
