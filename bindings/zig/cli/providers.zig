//! The provider catalog on the command line: `--provider NAME`, `zeptos providers`, and
//! `zeptos login NAME`. A provider's key comes from `ZEPTOS_<NAME>_API_KEY`, then the vendor's own
//! variable, then the file `zeptos login NAME` saved, `<home>/keys/NAME` with mode 0600.
//!
//! `<home>/providers.json` adds providers by id, each with the fields `Provider.define` takes in
//! TypeScript. An id there replaces the catalog's. A provider it holds is the user's own, so it
//! runs without the line that says how far zeptos has checked it.
//!
//! Bounds: a key is one line of at most `key_bytes`, and `providers.json` at most `file_bytes`.
const std = @import("std");
const core = @import("core");
const host = @import("host");

const catalog = core.catalog;
const Definition = catalog.Definition;
const Allocator = std.mem.Allocator;
const Environment = std.process.Environ.Map;

/// The longest key a file or stdin holds. Vendors' keys stay under 1 KB, and a JWT under 8.
const key_bytes = 8 << 10;
const file_bytes = 1 << 20;

/// What `--provider` picks from the catalog.
pub const Routed = struct {
    harness: []const u8,
    provider: host.net.Provider,
    definition: *const Definition,
};

/// The models of a run and its agents, which `--provider` or the harness's own vendor lists.
pub const Models = struct {
    definition: *const Definition,
    /// The harness knows its own vendor's windows.
    windows: bool,
    /// A subscription charges nothing for each token.
    prices: bool,

    pub fn of(ctx: *const anyopaque, model: []const u8) host.tree.Known {
        const self: *const Models = @ptrCast(@alignCast(ctx));
        const known = self.definition.model(model) orelse return .{};
        return .{
            .window = if (self.windows) known.context_window else 0,
            .price = if (self.prices) known.price else "",
        };
    }
};

pub const Options = struct {
    harness: ?[]const u8,
    model: ?[]const u8,
};

/// A provider of `<home>/providers.json`, in the fields of TypeScript's `Provider.define`.
const Custom = struct {
    baseUrl: []const u8,
    protocol: catalog.Protocol = .@"openai-chat-completions",
    endpoints: std.json.ArrayHashMap([]const u8) = .{},
    responsesHarness: enum { codex, grok } = .codex,
    keyEnv: []const []const u8 = &.{},
    /// An object of `CustomModel` by id, or text with a model on each line.
    models: std.json.Value = .null,
};

const CustomModel = struct {
    contextWindow: u32 = 0,
    price: []const u8 = "",
    protocol: ?catalog.Protocol = null,
};

/// The harness and the provider that `--provider` picks, or null after printing why it cannot.
/// `home` is null when neither `--home` nor `HOME` names one. Everything lives in the process's
/// arena.
pub fn route(
    init: std.process.Init,
    home: ?[]const u8,
    id: []const u8,
    options: Options,
) !?Routed {
    const arena = init.arena.allocator();
    const env = init.environ_map;
    const model = options.model orelse {
        std.debug.print("zeptos: --provider needs --model\n", .{});
        return null;
    };
    const customs = try readCustoms(init, home) orelse return null;
    const definition = find(customs, id) orelse {
        std.debug.print("zeptos: unknown provider {s}. zeptos providers lists them\n", .{id});
        return null;
    };
    const harness: ?catalog.Harness = if (options.harness) |h|
        std.meta.stringToEnum(catalog.Harness, h) orelse {
            std.debug.print("zeptos: unknown harness {s}\n", .{h});
            return null;
        }
    else
        null;
    var found = definition.route(model, harness) orelse {
        // Without a harness the model named the protocol, as an entry of `providers.json` can.
        if (harness) |h| if (h.protocol() == .@"openai-responses" and
            definition.baseUrl(h.protocol()) != null) std.debug.print(
            "zeptos: the Responses API of {s} takes the {t} harness, not {t}\n",
            .{ id, definition.responses_harness, h },
        ) else std.debug.print(
            "zeptos: {s} does not serve {t}, which the {t} harness speaks\n",
            .{ id, h.protocol(), h },
        ) else std.debug.print(
            "zeptos: {s} has no endpoint for {t}, the protocol of {s}\n",
            .{ id, definition.model(model).?.protocol.?, model },
        );
        return null;
    };
    const own = try variableOf(arena, id, "_BASE_URL");
    if (env.get(own) orelse env.get(definition.base_url_env)) |url|
        found.rebase(definition, url)
    else
        found.base_url = try expandUrl(arena, env, definition, found.base_url) orelse return null;

    const key = try keyOf(init, home, definition) orelse return null;
    // A server on this machine may take no key, and any other provider that names one needs it.
    if (key.len == 0 and definition.key_env.len > 0 and
        std.mem.startsWith(u8, found.base_url, "https://"))
    {
        std.debug.print(
            "zeptos: {s} needs a key in {s}, or saved with zeptos login {s}\n",
            .{ id, definition.key_env[0], id },
        );
        return null;
    }
    // No Interactions reply is recorded, so a vendor's other recordings do not cover it.
    if (!holds(customs, id) and found.harness == .gemini) std.debug.print(
        "zeptos: nobody has checked {s} with the gemini harness yet\n",
        .{id},
    ) else if (!holds(customs, id)) switch (definition.checked) {
        .listed => std.debug.print("zeptos: nobody has checked {s} with zeptos yet\n", .{id}),
        .replies => std.debug.print(
            "zeptos: {s} is checked against recorded replies, not a live turn\n",
            .{id},
        ),
        .turn => {},
    };
    return .{
        .harness = @tagName(found.harness),
        .provider = .{
            .base_url = found.base_url,
            .base_path = found.path,
            .api_key = key,
            .bearer = found.harness.protocol().bearer(),
            .key_header = found.harness.protocol().keyHeader(),
        },
        .definition = definition,
    };
}

/// Prints one line for each provider: its id, how far zeptos has checked it, the variable of its
/// key, and its name. The user's own come first, in place of the list's. False after printing why
/// the file is no list.
pub fn list(init: std.process.Init, home: ?[]const u8, out: *std.Io.Writer) !bool {
    const customs = try readCustoms(init, home) orelse return false;
    for (customs) |*d| try writeLine(out, d, "own");
    for ([_]*const Definition{&catalog.ollama} ++ catalog.providers.all) |d|
        if (!holds(customs, d.id)) try writeLine(out, d, @tagName(d.checked));
    return true;
}

fn writeLine(out: *std.Io.Writer, d: *const Definition, checked: []const u8) !void {
    std.debug.assert(d.id.len > 0);
    const key = if (d.key_env.len > 0) d.key_env[0] else "-";
    try out.print("{s: <26} {s: <8} {s: <36} {s}\n", .{ d.id, checked, key, d.name });
}

/// `zeptos login ID`: saves the key on the first line of stdin. False after printing why not.
pub fn saveKey(
    init: std.process.Init,
    home: []const u8,
    id: []const u8,
    out: *std.Io.Writer,
) !bool {
    const definition = try keyed(init, home, id) orelse return false;
    const stdin = std.Io.File.stdin();
    if (try stdin.isTty(init.io)) std.debug.print("Paste the key of {s} from {s}: ", .{
        definition.name,
        if (definition.docs.len > 0) definition.docs else definition.base_url,
    });
    const key = (readKey(init.io, stdin) catch null) orelse {
        std.debug.print("zeptos: login {s} reads one line of stdin, the key\n", .{id});
        return false;
    };
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(init.arena.allocator(), &.{ home, "keys" });
    write(init.io, cwd, path, id, key.slice()) catch |err| {
        std.debug.print("zeptos: cannot save {s}/{s}: {t}\n", .{ path, id, err });
        return false;
    };
    try out.print("saved the key of {s} in {s}/{s}\n", .{ definition.name, path, id });
    return true;
}

/// `zeptos logout ID`: deletes the saved key.
pub fn forgetKey(
    init: std.process.Init,
    home: []const u8,
    id: []const u8,
    out: *std.Io.Writer,
) !bool {
    _ = try keyed(init, home, id) orelse return false;
    const path = try std.fs.path.join(init.arena.allocator(), &.{ home, "keys", id });
    std.Io.Dir.cwd().deleteFile(init.io, path) catch |err| switch (err) {
        error.FileNotFound => {
            try out.print("no saved key of {s}\n", .{id});
            return true;
        },
        else => {
            std.debug.print("zeptos: cannot delete {s}: {t}\n", .{ path, err });
            return false;
        },
    };
    try out.print("deleted the key of {s}\n", .{id});
    return true;
}

/// Prints one line for each saved key, in the order of the ids.
pub fn listKeys(init: std.process.Init, home: []const u8, out: *std.Io.Writer) !void {
    const customs = try readCustoms(init, home) orelse return;
    const arena = init.arena.allocator();
    for (customs) |*d| try listKey(init.io, arena, home, d, out);
    for (catalog.providers.all) |d| if (!holds(customs, d.id))
        try listKey(init.io, arena, home, d, out);
}

fn listKey(
    io: std.Io,
    arena: Allocator,
    home: []const u8,
    definition: *const Definition,
    out: *std.Io.Writer,
) !void {
    const path = try std.fs.path.join(arena, &.{ home, "keys", definition.id });
    std.Io.Dir.cwd().access(io, path, .{}) catch return;
    try out.print("a saved key of {s}\n", .{definition.name});
}

/// The definition of `id` when it takes a key that a file can hold, or null after printing why not.
fn keyed(init: std.process.Init, home: []const u8, id: []const u8) !?*const Definition {
    const customs = try readCustoms(init, home) orelse return null;
    const definition = find(customs, id) orelse {
        std.debug.print("zeptos: no login {s}. It is claude, chatgpt, status, or a provider that " ++
            "zeptos providers lists\n", .{id});
        return null;
    };
    if (definition.key_env.len == 0) {
        std.debug.print("zeptos: {s} takes no key\n", .{id});
        return null;
    }
    return definition;
}

/// The key of `definition`, empty when none is set, or null after printing why the saved one
/// cannot be read.
fn keyOf(
    init: std.process.Init,
    home: ?[]const u8,
    definition: *const Definition,
) !?[]const u8 {
    // A provider that names no key variable, such as Ollama, takes no key.
    if (definition.key_env.len == 0) return "";
    const env = init.environ_map;
    const arena = init.arena.allocator();
    if (env.get(try variableOf(arena, definition.id, "_API_KEY"))) |key| return key;
    for (definition.key_env) |name| if (env.get(name)) |key| return key;
    const path = try std.fs.path.join(arena, &.{ home orelse return "", "keys", definition.id });
    const file = std.Io.Dir.cwd().openFile(init.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => {
            std.debug.print("zeptos: cannot read {s}: {t}\n", .{ path, err });
            return null;
        },
    };
    defer file.close(init.io);
    const key = (readKey(init.io, file) catch null) orelse {
        std.debug.print("zeptos: {s} holds no key\n", .{path});
        return null;
    };
    return try arena.dupe(u8, key.slice());
}

const Key = struct {
    buffer: [key_bytes]u8,
    len: u32,

    fn slice(self: *const Key) []const u8 {
        std.debug.assert(self.len > 0);
        return self.buffer[0..self.len];
    }
};

/// The first line of `file` without the space around it. Null when it is empty, too long, or
/// holds a byte no header takes.
fn readKey(io: std.Io, file: std.Io.File) !?Key {
    var key: Key = .{ .buffer = undefined, .len = 0 };
    var buffer: [key_bytes]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const line = try reader.interface.takeDelimiter('\n') orelse return null;
    const text = std.mem.trim(u8, line, " \t\r");
    if (text.len == 0) return null;
    for (text) |c| if (c < '!' or c > '~') return null;
    @memcpy(key.buffer[0..text.len], text);
    key.len = @intCast(text.len);
    return key;
}

/// Writes `key` to `<path>/<id>` with mode 0600, through a temporary file and a rename, so a reader
/// sees the old key or the new one whole.
fn write(io: std.Io, cwd: std.Io.Dir, path: []const u8, id: []const u8, key: []const u8) !void {
    std.debug.assert(key.len > 0);
    try cwd.createDirPath(io, path);
    const dir = try cwd.openDir(io, path, .{});
    defer dir.close(io);
    // A name of its own, so two saves at once each write a whole key and the last one stays.
    var file = try dir.createFileAtomic(io, id, .{
        .permissions = @fromBackingInt(0o600),
        .replace = true,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, key);
    try file.file.sync(io);
    try file.replace(io);
}

/// The providers of `<home>/providers.json`, none without the file, or null after printing why it
/// is not a list of them.
fn readCustoms(init: std.process.Init, home: ?[]const u8) !?[]const Definition {
    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ home orelse return &.{}, "providers.json" });
    const text = std.Io.Dir.cwd().readFileAlloc(
        init.io,
        path,
        arena,
        .limited(file_bytes),
    ) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => {
            std.debug.print("zeptos: cannot read {s}: {t}\n", .{ path, err });
            return null;
        },
    };
    const parsed = std.json.parseFromSliceLeaky(
        std.json.ArrayHashMap(Custom),
        arena,
        text,
        .{ .duplicate_field_behavior = .@"error" },
    ) catch |err| {
        std.debug.print("zeptos: {s} is not a list of providers: {t}\n", .{ path, err });
        return null;
    };
    const definitions = try arena.alloc(Definition, parsed.map.count());
    for (definitions, parsed.map.keys(), parsed.map.values()) |*d, id, custom| {
        d.* = try define(arena, id, custom) orelse {
            std.debug.print("zeptos: {s} names no provider zeptos can reach in {s}\n", .{ path, id });
            return null;
        };
    }
    return definitions;
}

/// A definition from an entry of `providers.json`, or null when its id is no plain name, which
/// names a file, an endpoint names no protocol, or a model is not one.
fn define(arena: Allocator, id: []const u8, custom: Custom) !?Definition {
    if (id.len == 0 or id.len > 64 or custom.baseUrl.len == 0) return null;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    const endpoints = try arena.alloc(catalog.Endpoint, custom.endpoints.map.count());
    for (endpoints, custom.endpoints.map.keys(), custom.endpoints.map.values()) |*e, name, url|
        e.* = .{
            .protocol = std.meta.stringToEnum(catalog.Protocol, name) orelse return null,
            .base_url = url,
        };
    return .{
        .id = id,
        .name = id,
        .base_url = custom.baseUrl,
        .protocol = custom.protocol,
        .endpoints = endpoints,
        .responses_harness = switch (custom.responsesHarness) {
            .codex => .codex,
            .grok => .grok,
        },
        // zeptos's own variable stands for a key that names none, so a saved key works too.
        .key_env = if (custom.keyEnv.len > 0) custom.keyEnv else try arena.dupe(
            []const u8,
            &.{try variableOf(arena, id, "_API_KEY")},
        ),
        .models = try modelsOf(arena, custom.models) orelse return null,
    };
}

/// The models of an entry in either form `Provider.define` takes, or null when one is malformed.
fn modelsOf(arena: Allocator, value: std.json.Value) error{OutOfMemory}!?[]const catalog.Model {
    var models: std.ArrayList(catalog.Model) = .empty;
    switch (value) {
        .null => {},
        .object => |object| for (object.keys(), object.values()) |id, model| {
            const known = std.json.parseFromValueLeaky(CustomModel, arena, model, .{}) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
            if (known.price.len > 0 and core.price.Price.parse(known.price) == null) return null;
            try models.append(arena, .{
                .id = id,
                .context_window = known.contextWindow,
                .price = known.price,
                .protocol = known.protocol,
            });
        },
        .string => |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line|
                try models.append(arena, catalog.readModel(line) orelse return null);
        },
        else => return null,
    }
    return models.items;
}

fn holds(customs: []const Definition, id: []const u8) bool {
    for (customs) |d| if (std.mem.eql(u8, d.id, id)) return true;
    return false;
}

fn find(customs: []const Definition, id: []const u8) ?*const Definition {
    for (customs) |*d| if (std.mem.eql(u8, d.id, id)) return d;
    return catalog.find(id);
}

/// zeptos's own variable of a provider, such as `ZEPTOS_FIREWORKS_AI_API_KEY`.
fn variableOf(arena: Allocator, id: []const u8, suffix: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);
    const name = try std.mem.concat(arena, u8, &.{ "ZEPTOS_", id, suffix });
    for (name) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';
    return name;
}

/// `url` with each `${NAME}` replaced by that variable, or null after naming one that is not set.
fn expandUrl(
    arena: Allocator,
    env: *const Environment,
    definition: *const Definition,
    url: []const u8,
) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = url;
    while (std.mem.find(u8, rest, "${")) |at| {
        const end = std.mem.findScalarPos(u8, rest, at, '}') orelse break;
        const name = rest[at + 2 .. end];
        const value = env.get(name) orelse {
            std.debug.print("zeptos: {s} needs {s}\n", .{ definition.id, name });
            return null;
        };
        try out.appendSlice(arena, rest[0..at]);
        try out.appendSlice(arena, value);
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}
