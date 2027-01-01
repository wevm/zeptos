//! Writes `bindings/zig/core/providers.zig` from the provider list pinned as `models` in `oracle.lock`:
//! `import LIST.json FIXTURES OUT.zig`.
//!
//! `tools/providers/list.ts` writes LIST.json from a checkout of the list. `vendors.zon`
//! adds the base URLs the list leaves out and names the providers to skip. FIXTURES is
//! `tests/fixtures/providers`, one directory per host with a recorded reply.
//!
//! A model keeps its line only when zeptos can reach it: a chat model that is not deprecated, on a
//! protocol zeptos speaks, at the base URL its provider has for that protocol.
const std = @import("std");
const core = @import("core");
const catalog = core.catalog;

const Model = struct {
    id: []const u8,
    type: []const u8 = "chat",
    status: []const u8 = "",
    canonical_model_id: []const u8 = "",
    limit: struct { context: u32 = 0 } = .{},
    cost: ?Cost = null,
    provider: struct {
        npm: ?[]const u8 = null,
        api: ?[]const u8 = null,
        shape: ?[]const u8 = null,
    } = .{},
};

/// Dollars for a million tokens. A tier's rates hold for a call whose context passes its size.
const Cost = struct {
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    tiers: []const Tier = &.{},

    const Tier = struct {
        input: f64,
        output: f64,
        cache_read: ?f64 = null,
        cache_write: ?f64 = null,
        tier: struct { size: u32 = 0 },
    };
};

const Listed = struct {
    id: []const u8,
    name: []const u8,
    doc: []const u8 = "",
    npm: []const u8,
    api: ?[]const u8 = null,
    env: []const []const u8 = &.{},
    models: std.json.ArrayHashMap(Model) = .{},
};

const Vendors = struct {
    own: []const Own,
    skip: []const struct { id: []const u8, needs: []const u8 },
};

const vendors: Vendors = @import("vendors.zon");

const Own = struct {
    id: []const u8,
    base_url: []const u8,
    chat_url: ?[]const u8 = null,
    responses_url: ?[]const u8 = null,
    /// Serves Gemini's Interactions, which the list does not name. No model runs on it by default.
    interactions_url: ?[]const u8 = null,
    /// `base_url` serves Chat Completions, and the list's own URL stays for its protocol.
    chat: bool = false,
    /// `base_url` serves a Responses API that takes the grok harness's requests.
    grok: bool = false,
    base_url_env: []const u8 = "",
    key_env: ?[]const []const u8 = null,
    /// Models the list leaves out, as lines of `Definition.model_lines`.
    models: []const []const u8 = &.{},
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const text = try cwd.readFileAlloc(io, args[1], arena, .limited(64 << 20));
    const list = try std.json.parseFromSliceLeaky(
        std.json.ArrayHashMap(Listed),
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    );

    // Every row of the vendors' file names a provider of the list, so a renamed one is noticed.
    for (vendors.own) |o| if (list.map.get(o.id) == null) return missing(o.id);
    for (vendors.skip) |s| if (list.map.get(s.id) == null) return missing(s.id);

    var definitions: std.ArrayList(catalog.Definition) = .empty;
    for (list.map.values()) |listed| {
        for (vendors.skip) |s| {
            if (std.mem.eql(u8, s.id, listed.id)) break;
        } else if (try define(arena, listed)) |d| {
            try definitions.append(arena, d);
        }
    }
    std.mem.sort(catalog.Definition, definitions.items, {}, struct {
        fn before(_: void, a: catalog.Definition, b: catalog.Definition) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.before);
    for (definitions.items) |*d| d.checked = try checked(arena, io, args[2], d.*);
    const source = try render(arena, definitions.items);
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = source });
    std.debug.print("{d} providers, {d} skipped\n", .{ definitions.items.len, vendors.skip.len });
}

fn missing(id: []const u8) error{UnknownProvider} {
    std.debug.print("the list has no provider {s}\n", .{id});
    return error.UnknownProvider;
}

/// Refuses text of the list that could end the string, comment, or table cell it is written into.
fn plain(id: []const u8, text: []const u8) error{InvalidText}!void {
    const bad = for (text) |c| {
        if (c < ' ' or std.mem.findScalar(u8, "\\'`|<>\"", c) != null) break true;
    } else std.mem.find(u8, text, "*/") != null;
    if (!bad) return;
    std.debug.print("{s} holds text no index takes: {s}\n", .{ id, text });
    return error.InvalidText;
}

/// Refuses a base URL that would send a key in the clear to another machine, or that names one
/// host as the user of another, as `https://api.good.example@api.bad.example` does.
fn secure(id: []const u8, url: []const u8) error{InsecureUrl}!void {
    const user = std.mem.findScalar(u8, url, '@') != null;
    for ([_][]const u8{ "https://", "http://localhost:", "http://127.0.0.1:", "${" }) |start|
        if (!user and std.mem.startsWith(u8, url, start)) return;
    std.debug.print("{s} has an address zeptos sends no key to: {s}\n", .{ id, url });
    return error.InsecureUrl;
}

/// Refuses a key variable with more than letters, digits, and `_`, since each index writes it into
/// a string. The list has one that starts with a digit.
fn variable(id: []const u8, name: []const u8) error{InvalidVariable}!void {
    const ok = for (name) |c| {
        if (c != '_' and !std.ascii.isAlphanumeric(c)) break false;
    } else name.len > 0;
    if (ok) return;
    std.debug.print("{s} has a key variable that is no name: {s}\n", .{ id, name });
    return error.InvalidVariable;
}

/// The definition of `listed`, or null after printing why it has none.
fn define(
    arena: std.mem.Allocator,
    listed: Listed,
) !?catalog.Definition {
    for ([_][]const u8{ listed.id, listed.name, listed.doc }) |text| try plain(listed.id, text);
    const own: ?Own = for (vendors.own) |o| {
        if (std.mem.eql(u8, o.id, listed.id)) break o;
    } else null;
    const url = if (own) |o| o.base_url else listed.api orelse {
        // A new provider without a URL needs a row in the vendors' file.
        std.debug.print("{s} has no base URL: add it to vendors.zon\n", .{listed.id});
        return error.NoBaseUrl;
    };
    const package = packageProtocol(listed.npm, null);
    const default: catalog.Protocol = if (own != null and own.?.chat)
        .@"openai-chat-completions"
    else if (own != null and own.?.grok)
        .@"openai-responses"
    else if (package) |p| p else
        // The vendor's own package speaks its own API, and vendors.zon names the chat one.
        if (own != null) .@"openai-chat-completions" else {
            std.debug.print("{s} speaks {s}: add it to vendors.zon\n", .{ listed.id, listed.npm });
            return error.UnknownProtocol;
        };
    var definition: catalog.Definition = .{
        .id = listed.id,
        .name = listed.name,
        .docs = listed.doc,
        .base_url = baseUrl(default, url),
        .protocol = default,
        .base_url_env = if (own) |o| o.base_url_env else "",
        .key_env = if (own) |o| o.key_env orelse listed.env else listed.env,
    };
    // A variable of the URL is not a key.
    if (std.mem.find(u8, url, "${") != null) {
        var keys: std.ArrayList([]const u8) = .empty;
        for (listed.env) |name| if (std.mem.find(u8, url, name) == null)
            try keys.append(arena, name);
        definition.key_env = keys.items;
    }
    var endpoints: std.ArrayList(catalog.Endpoint) = .empty;
    if (default != package and package != null) try endpoints.append(arena, .{
        .protocol = package.?,
        .base_url = baseUrl(package.?, listed.api.?),
    });
    if (own) |o| if (o.chat_url) |chat| try endpoints.append(arena, .{
        .protocol = .@"openai-chat-completions",
        .base_url = chat,
    });
    if (own) |o| if (o.responses_url) |responses| try endpoints.append(arena, .{
        .protocol = .@"openai-responses",
        .base_url = responses,
    });
    if (own) |o| if (o.grok) {
        definition.responses_harness = .grok;
    };
    if (own) |o| if (o.interactions_url) |interactions| try endpoints.append(arena, .{
        .protocol = .@"gemini-interactions",
        .base_url = interactions,
    });
    var models: std.ArrayList(catalog.Model) = .empty;
    for (listed.models.map.values()) |m| {
        try plain(listed.id, m.id);
        // A model's line ends its id at a space, and `$` could start code in the text that holds the
        // lines in TypeScript.
        if (std.mem.findAny(u8, m.id, " $") != null) {
            std.debug.print("{s} has a model with a space or a $: {s}\n", .{ listed.id, m.id });
            return error.InvalidText;
        }
        if (!std.mem.eql(u8, m.type, "chat")) continue;
        if (std.mem.eql(u8, m.status, "deprecated")) continue;
        const named = if (m.provider.npm) |npm|
            packageProtocol(npm, m.provider.shape) orelse continue
        else if (m.provider.shape != null)
            packageProtocol("@ai-sdk/openai", m.provider.shape).?
        else
            package orelse default;
        // Responses runs Codex CLI's tools, which only OpenAI's own models are known to take, so
        // another model stays on Chat Completions where the provider serves it.
        const protocol = switch (named) {
            .@"openai-responses" => if (openaiOwn(m)) named else default,
            .@"anthropic-messages" => if (m.provider.npm != null or
                std.mem.startsWith(u8, m.canonical_model_id, "anthropic/")) named else default,
            .@"openai-chat-completions", .@"gemini-interactions" => named,
        };
        const model_url = baseUrl(protocol, m.provider.api orelse
            if (protocol == default) url else listed.api orelse url);
        const known = if (protocol == default) definition.base_url else for (endpoints.items) |e| {
            if (e.protocol == protocol) break e.base_url;
        } else added: {
            try endpoints.append(arena, .{ .protocol = protocol, .base_url = model_url });
            break :added model_url;
        };
        // Only the provider's own URL takes the key, so a model at another one has no line.
        if (!std.mem.eql(u8, known, model_url)) continue;
        try models.append(arena, .{
            .id = m.id,
            .context_window = m.limit.context,
            .protocol = if (protocol == default) null else protocol,
            .price = if (m.cost) |cost| try priceOf(arena, cost) else "",
        });
    }
    if (own) |o| for (o.models) |line| {
        const added = catalog.readModel(line) orelse return error.InvalidModel;
        if (core.price.Price.parse(added.price) == null) return error.InvalidModel;
        for (listed.models.map.values()) |m| {
            if (std.mem.eql(u8, m.id, added.id)) break;
        } else try models.append(arena, added);
    };
    std.mem.sort(catalog.Model, models.items, {}, struct {
        fn before(_: void, a: catalog.Model, b: catalog.Model) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.before);
    try plain(listed.id, definition.base_url);
    try secure(listed.id, definition.base_url);
    for (definition.key_env) |name| try variable(listed.id, name);
    for (endpoints.items) |endpoint| {
        try plain(listed.id, endpoint.base_url);
        try secure(listed.id, endpoint.base_url);
    }
    definition.endpoints = endpoints.items;
    definition.models = models.items;
    return definition;
}

/// Whether `m` is one of OpenAI's hosted models, not one of its open weights.
fn openaiOwn(m: Model) bool {
    return std.mem.startsWith(u8, m.canonical_model_id, "openai/") and
        std.mem.find(u8, m.canonical_model_id, "gpt-oss") == null;
}

/// The protocol an `ai-sdk` package speaks, or null for one zeptos does not.
fn packageProtocol(npm: []const u8, shape: ?[]const u8) ?catalog.Protocol {
    if (shape) |s| if (std.mem.eql(u8, s, "responses")) return .@"openai-responses";
    if (shape) |s| if (std.mem.eql(u8, s, "completions")) return .@"openai-chat-completions";
    const table = [_]struct { []const u8, catalog.Protocol }{
        .{ "@ai-sdk/anthropic", .@"anthropic-messages" },
        .{ "@ai-sdk/openai", .@"openai-responses" },
        .{ "@ai-sdk/openai-compatible", .@"openai-chat-completions" },
        .{ "@openrouter/ai-sdk-provider", .@"openai-chat-completions" },
    };
    for (table) |row| if (std.mem.eql(u8, row[0], npm)) return row[1];
    return null;
}

/// `url` as the engine's paths continue it. The Messages path starts with `/v1`, so its base URL
/// leaves that out.
fn baseUrl(protocol: catalog.Protocol, url: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, url, "/");
    if (protocol != .@"anthropic-messages") return trimmed;
    return if (std.mem.endsWith(u8, trimmed, "/v1")) trimmed[0 .. trimmed.len - 3] else trimmed;
}

/// A price as `bindings/zig/core/price.zig` reads it, or empty for a model that costs nothing for each token,
/// as one of a subscription does.
fn priceOf(arena: std.mem.Allocator, cost: Cost) ![]const u8 {
    if (cost.input == 0 and cost.output == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeRates(&out.writer, cost);
    for (cost.tiers) |tier| {
        try out.writer.print(">{d}:", .{tier.tier.size});
        try writeRates(&out.writer, tier);
    }
    // A price that no engine reads, such as one of five tiers, stays unknown.
    return if (core.price.Price.parse(out.written()) == null) "" else out.written();
}

/// The rates of `cost`, a `Cost` or one of its tiers. A cache rate equal to input's is left out.
fn writeRates(w: *std.Io.Writer, cost: anytype) std.Io.Writer.Error!void {
    const read = cost.cache_read orelse cost.input;
    const write = cost.cache_write orelse cost.input;
    try w.print("{f}/{f}", .{ Dollars{ .value = cost.input }, Dollars{ .value = cost.output } });
    if (read == cost.input and write == cost.input) return;
    try w.writeByte('/');
    if (read != cost.input) try w.print("{f}", .{Dollars{ .value = read }});
    if (write != cost.input) try w.print("/{f}", .{Dollars{ .value = write }});
}

/// Writes at most six decimals and no trailing zeros.
const Dollars = struct {
    value: f64,

    pub fn format(self: Dollars, w: *std.Io.Writer) std.Io.Writer.Error!void {
        std.debug.assert(self.value >= 0);
        var buffer: [48]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d:.6}", .{self.value}) catch unreachable;
        const digits = std.mem.trimEnd(u8, text, "0");
        try w.writeAll(std.mem.trimEnd(u8, digits, "."));
    }
};

/// How far the recordings under `fixtures` reach the provider.
fn checked(
    arena: std.mem.Allocator,
    io: std.Io,
    fixtures: []const u8,
    d: catalog.Definition,
) !catalog.Checked {
    // `tests/fixtures/anthropic` holds turns of zeptos itself.
    if (std.mem.eql(u8, d.id, "anthropic")) return .turn;
    const after = d.base_url[(std.mem.find(u8, d.base_url, "://") orelse return .listed) + 3 ..];
    const host = after[0 .. std.mem.findScalar(u8, after, '/') orelse after.len];
    if (std.mem.find(u8, host, "$") != null) return .listed;
    const path = try std.fs.path.join(arena, &.{ fixtures, host });
    std.Io.Dir.cwd().access(io, path, .{}) catch return .listed;
    return .replies;
}

/// Writes `model` as one line of `Definition.model_lines`: its id, its window, its protocol's word
/// when it is not the provider's default, and its price when it is known.
fn writeModel(w: *std.Io.Writer, model: catalog.Model) std.Io.Writer.Error!void {
    std.debug.assert(model.id.len > 0);
    std.debug.assert(std.mem.findAny(u8, model.id, " \n") == null);
    try w.print("{s} {d}", .{ model.id, model.context_window });
    if (model.protocol) |p| try w.print(" {s}", .{catalog.word(p)});
    if (model.price.len > 0) try w.print(" {s}", .{model.price});
}

/// `providers.zig`, formatted as `zig fmt` does.
fn render(arena: std.mem.Allocator, definitions: []const catalog.Definition) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\//! Generated by `zig build providers -Dmodels=FILE`. Do not edit. Each provider zeptos reaches
        \\//! with a base URL and a key, imported from the list pinned as `models` in `oracle.lock`,
        \\//! whose license is in `THIRD_PARTY_NOTICES.md`. `tools/providers/vendors.zon` holds what
        \\//! zeptos adds to it.
        \\const Definition = @import("catalog.zig").Definition;
        \\
        \\
    );
    for (definitions) |d| {
        try w.print("pub const {f}: Definition = .{{\n", .{std.zig.fmtId(d.id)});
        try w.print(".id = \"{f}\",\n", .{std.zig.fmtString(d.id)});
        try w.print(".name = \"{f}\",\n", .{std.zig.fmtString(d.name)});
        try w.print(".docs = \"{f}\",\n", .{std.zig.fmtString(d.docs)});
        try w.print(".base_url = \"{f}\",\n", .{std.zig.fmtString(d.base_url)});
        if (d.protocol != .@"openai-chat-completions")
            try w.print(".protocol = .@\"{s}\",\n", .{@tagName(d.protocol)});
        if (d.endpoints.len > 0) {
            try w.writeAll(".endpoints = &.{\n");
            for (d.endpoints) |e| try w.print(
                ".{{ .protocol = .@\"{s}\", .base_url = \"{f}\" }},\n",
                .{ @tagName(e.protocol), std.zig.fmtString(e.base_url) },
            );
            try w.writeAll("},\n");
        }
        if (d.responses_harness != .codex)
            try w.print(".responses_harness = .{t},\n", .{d.responses_harness});
        if (d.key_env.len > 0) {
            try w.writeAll(".key_env = &.{");
            for (d.key_env, 0..) |name, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("\"{f}\"", .{std.zig.fmtString(name)});
            }
            try w.writeAll("},\n");
        }
        if (d.base_url_env.len > 0)
            try w.print(".base_url_env = \"{f}\",\n", .{std.zig.fmtString(d.base_url_env)});
        if (d.checked != .listed) try w.print(".checked = .{s},\n", .{@tagName(d.checked)});
        if (d.models.len > 0) {
            try w.writeAll(".model_lines =\n");
            for (d.models) |m| {
                try w.writeAll("\\\\");
                try writeModel(w, m);
                try w.writeByte('\n');
            }
            try w.writeAll(",\n");
        }
        try w.writeAll("};\n\n");
    }
    try w.writeAll("/// Every definition above, in the order of their ids.\npub const all = [_]*const Definition{\n");
    for (definitions) |d| try w.print("&{f},\n", .{std.zig.fmtId(d.id)});
    try w.writeAll("};\n");
    var tree = try std.zig.Ast.parse(arena, try arena.dupeSentinel(u8, out.written(), 0), .{ .mode = .zig });
    std.debug.assert(tree.errors.len == 0);
    return tree.renderAlloc(arena);
}
