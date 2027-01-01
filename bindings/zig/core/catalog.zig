//! The provider catalog: each model vendor as data, with its base URL, the wire protocols it
//! serves, the variables that hold its key, and its models' context windows. `Definition.route`
//! picks the harness and the base URL of a model. Pure: no I/O, no allocation. The engine never
//! sees this module. A host reads it to choose the harness setting, the base URL, and the
//! credential it sends.
//!
//! `providers.zig` holds the definitions, which `zig build providers` imports from the list pinned
//! as `models` in `oracle.lock`. `tools/providers/vendors.zon` adds what the list leaves out, and
//! names the providers that need more than a base URL and a key.
//!
//! The routing rule: a model runs over the protocol its definition lists for it, or else the
//! provider's default, and the protocol picks the harness: Messages runs `claude`, Responses runs
//! `codex`, Chat Completions runs `generic`, and Gemini's Interactions runs `gemini`. A caller's
//! own harness picks the protocol instead, so a provider that does not serve it has no route. An
//! unknown model id has a route, since a provider may add models at any time.
//!
//! xAI's Responses API takes the `grok` harness's requests in place of `codex`'s, whose freeform
//! and namespaced tools its schema leaves out (`responses_harness`). Its models run on `grok`, and
//! on `generic` over Chat Completions by name.
//!
//! Zeptos never claims more for a provider than it has checked. `Definition.checked` says whether
//! zeptos itself completed a recorded turn there, or only reads its recorded replies.
const std = @import("std");

pub const providers = @import("providers.zig");

pub const Protocol = enum {
    @"anthropic-messages",
    @"openai-responses",
    @"openai-chat-completions",
    @"gemini-interactions",

    /// Whether the key travels as `authorization: Bearer KEY`, not in `keyHeader`.
    pub fn bearer(self: Protocol) bool {
        return switch (self) {
            .@"anthropic-messages", .@"gemini-interactions" => false,
            .@"openai-responses", .@"openai-chat-completions" => true,
        };
    }

    /// The header that carries a key which is no bearer token.
    pub fn keyHeader(self: Protocol) []const u8 {
        return if (self == .@"gemini-interactions") "x-goog-api-key" else "x-api-key";
    }
};

/// The harnesses a session runs a model on. `plain` sends Messages with no tools of its own, and
/// is chosen only by name.
pub const Harness = enum {
    claude,
    codex,
    generic,
    grok,
    plain,
    gemini,

    /// The protocol the harness speaks.
    pub fn protocol(self: Harness) Protocol {
        return switch (self) {
            .claude, .plain => .@"anthropic-messages",
            .codex, .grok => .@"openai-responses",
            .generic => .@"openai-chat-completions",
            .gemini => .@"gemini-interactions",
        };
    }
};

/// One wire protocol a provider serves beside its default one.
pub const Endpoint = struct {
    protocol: Protocol,
    /// The URL the engine's request path is appended to.
    base_url: []const u8,
};

/// What a definition knows of one model.
pub const Model = struct {
    id: []const u8,
    /// The context window in tokens, or 0 when it is unknown.
    context_window: u32 = 0,
    /// The protocol the model answers on. Null is the provider's default.
    protocol: ?Protocol = null,
    /// Dollars for a million tokens of input, output, cache reads, and cache writes, such as
    /// `4/20/0.2/5` (`price.zig`), or empty when it is unknown.
    price: []const u8 = "",
};

/// How far zeptos has checked a provider.
pub const Checked = enum {
    /// The definition exists.
    listed,
    /// Zeptos reads replies another client recorded there (`tests/fixtures/providers`).
    replies,
    /// Zeptos completed a turn there, which replays from a recording.
    turn,
};

/// A model vendor as data.
pub const Definition = struct {
    /// The name a session picks the provider by, and the value of `zeptos exec --provider`.
    id: []const u8,
    /// The vendor's name in prose. Empty reads as `id`.
    name: []const u8 = "",
    /// The page that documents the vendor's models.
    docs: []const u8 = "",
    /// The URL the engine's request path is appended to: `/chat/completions`, `/responses`,
    /// `/v1/messages`, or `/interactions`. A `${NAME}` in it stands for a value of the caller's
    /// account.
    base_url: []const u8,
    /// The protocol `base_url` serves.
    protocol: Protocol = .@"openai-chat-completions",
    /// The other protocols the provider serves.
    endpoints: []const Endpoint = &.{},
    /// The harness whose requests the provider's Responses API takes, `codex` or `grok`.
    responses_harness: Harness = .codex,
    /// The variables that usually hold the key, first set wins. Empty for a provider without one.
    key_env: []const []const u8 = &.{},
    /// The vendor's own variable that replaces the base URL. Empty for most vendors.
    base_url_env: []const u8 = "",
    /// Models whose window or protocol is known.
    models: []const Model = &.{},
    /// More models, one a line: its id, its window, the `word` of its protocol when it is not the
    /// provider's default, and its price when it is known. The imported definitions use it, since
    /// 9,000 lines of text cost less than as many structs.
    model_lines: []const u8 = "",
    checked: Checked = .listed,

    /// The base URL that serves `protocol`, or null when the provider does not serve it.
    pub fn baseUrl(self: *const Definition, protocol: Protocol) ?[]const u8 {
        std.debug.assert(self.base_url.len > 0);
        if (self.protocol == protocol) return self.base_url;
        for (self.endpoints) |e| if (e.protocol == protocol) return e.base_url;
        return null;
    }

    /// What the definition knows of the model `id`, or null.
    pub fn model(self: *const Definition, id: []const u8) ?Model {
        for (self.models) |m| if (std.mem.eql(u8, m.id, id)) return m;
        var lines = std.mem.splitScalar(u8, self.model_lines, '\n');
        while (lines.next()) |line| {
            // The id ends at the space, so a longer id with this prefix does not match.
            if (line.len <= id.len or line[id.len] != ' ') continue;
            if (!std.mem.startsWith(u8, line, id)) continue;
            // The lines are zeptos's own, so a malformed one is a bug.
            return readModel(line).?;
        }
        return null;
    }

    /// The ids of the known models, sorted, in `arena`.
    pub fn list(
        self: *const Definition,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const []const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        for (self.models) |m| try ids.append(arena, m.id);
        var lines = std.mem.splitScalar(u8, self.model_lines, '\n');
        while (lines.next()) |line| if (line.len > 0) {
            // The lines are zeptos's own, so a malformed one is a bug.
            try ids.append(arena, readModel(line).?.id);
        };
        std.sort.pdq([]const u8, ids.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        return ids.items;
    }

    /// Where a session sends the model `id`, on `harness` when the caller names one. Null when the
    /// provider does not serve the harness's protocol, or serves it to another harness.
    pub fn route(self: *const Definition, id: []const u8, harness: ?Harness) ?Route {
        std.debug.assert(self.id.len > 0);
        const known = self.model(id);
        const protocol = if (harness) |h| h.protocol() else if (known) |k|
            k.protocol orelse self.protocol
        else
            self.protocol;
        std.debug.assert(self.responses_harness.protocol() == .@"openai-responses");
        if (harness) |h| if (protocol == .@"openai-responses" and h != self.responses_harness)
            return null;
        return .{
            .base_url = self.baseUrl(protocol) orelse return null,
            .context_window = if (known) |k| k.context_window else 0,
            .harness = harness orelse switch (protocol) {
                .@"anthropic-messages" => .claude,
                .@"openai-responses" => self.responses_harness,
                .@"openai-chat-completions" => .generic,
                .@"gemini-interactions" => .gemini,
            },
        };
    }
};

/// Where a session sends a model's requests.
pub const Route = struct {
    base_url: []const u8,
    /// Follows `base_url`, before the engine's request path. `rebase` sets it.
    path: []const u8 = "",
    /// The model's context window in tokens, or 0 when it is unknown.
    context_window: u32,
    harness: Harness,

    /// Sends the requests to `own` in place of the vendor's servers. `own` replaces the URL the
    /// definition has for its default protocol, so where the vendor serves the route's protocol at
    /// another path, that path moves with it: with `https://api.example/v1` and
    /// `https://api.example/anthropic`, `http://proxy/v1` serves Messages at
    /// `http://proxy/anthropic`. A URL of another shape serves every protocol.
    pub fn rebase(self: *Route, definition: *const Definition, own: []const u8) void {
        std.debug.assert(self.path.len == 0);
        const shared = common(definition.base_url, self.base_url);
        const ending = definition.base_url[shared..];
        const path = self.base_url[shared..];
        self.base_url = own;
        if (!std.mem.endsWith(u8, own, ending)) return;
        self.base_url = own[0 .. own.len - ending.len];
        self.path = path;
    }
};

/// The length of the path segments two URLs start with in common.
fn common(a: []const u8, b: []const u8) usize {
    var at = std.mem.findDiff(u8, a, b) orelse return a.len;
    std.debug.assert(at <= a.len and at <= b.len);
    // A segment ends where each URL ends or a slash follows.
    while (at > 0) : (at -= 1) {
        if ((at == a.len or a[at] == '/') and (at == b.len or b[at] == '/')) break;
    }
    return at;
}

/// The word that stands for a protocol in a model's line.
pub fn word(protocol: Protocol) []const u8 {
    return switch (protocol) {
        .@"anthropic-messages" => "messages",
        .@"openai-responses" => "responses",
        .@"openai-chat-completions" => "chat",
        .@"gemini-interactions" => "interactions",
    };
}

/// Reads one line of the form of `Definition.model_lines`, or null when it has another.
pub fn readModel(line: []const u8) ?Model {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const id = parts.first();
    const window = parts.next() orelse return null;
    if (id.len == 0) return null;
    var model: Model = .{
        .id = id,
        .context_window = std.fmt.parseInt(u32, window, 10) catch return null,
    };
    var next = parts.next();
    if (next) |text| for (std.enums.values(Protocol)) |p| if (std.mem.eql(u8, word(p), text)) {
        model.protocol = p;
        next = parts.next();
        break;
    };
    // Only a price holds a slash.
    if (next) |text| if (std.mem.findScalar(u8, text, '/') == null) return null;
    if (parts.next() != null) return null;
    model.price = next orelse "";
    return model;
}

/// Ollama on this machine, which takes no key and lists no models: they are the ones it pulled.
pub const ollama: Definition = .{
    .id = "ollama",
    .name = "Ollama",
    .docs = "https://ollama.com/library",
    .base_url = "http://localhost:11434/v1",
    .checked = .turn,
};

/// The definition with `id`, or null.
pub fn find(id: []const u8) ?*const Definition {
    if (std.mem.eql(u8, id, ollama.id)) return &ollama;
    for (&providers.all) |d| if (std.mem.eql(u8, d.id, id)) {
        std.debug.assert(d.base_url.len > 0);
        return d;
    };
    return null;
}
