//! Model vendors a client's sessions send requests to. After the TypeScript package's
//! `zeptos/providers` (`bindings/ts/src/providers/anthropic.ts`, `openai.ts`,
//! `openaiCompatible.ts`, and `ollama.ts`). The engine names the request path, and the provider
//! adds its base URL and credential, so the engine never holds a token. Default base URLs come
//! from the provider catalog (`bindings/zig/core/catalog.zig`).
//!
//! With `plan`, `anthropic` and `openai` authorize with the subscription login `zeptos login` saved in
//! a directory, `claude.json` or `chatgpt.json`, read and refreshed through the host's shared
//! refresh as `zeptos` does. TypeScript's `plan` is a function that returns the credentials, since its
//! host-agnostic modules read no files and leave the refresh to the application.
//!
//! `from` builds a provider from its parts, its auth rule set by the wire protocol. TypeScript's
//! `Provider.from` takes a whole provider with a `headers` function instead,
//! since a Zig provider holds a key where a TypeScript one holds a function that returns headers.
//!
//! `Provider.define` makes a provider's function from data: its base URL, protocol, and models.
//! `providers.zig` holds one for each vendor of the catalog. A session on such a provider picks
//! its harness, base URL, and context window from the model it names.
//!
//! Each provider takes a `transport`, which sends its requests in place of `std.http`, as each
//! TypeScript provider's `transport` option does. Null sends them with `std.http`, as TypeScript's
//! default `http()` sends them with `fetch`.
const std = @import("std");
const catalog = @import("core").catalog;
const host = @import("host");

/// A vendor's id, its origin, and its credential.
pub const Provider = struct {
    /// The name a session picks the provider by, such as `anthropic`.
    id: []const u8,
    /// Scheme and host. The engine's path is appended.
    base_url: []const u8,
    /// Sent as `key_header`, or with `bearer` as `authorization: Bearer KEY`. Empty sends none.
    api_key: []const u8,
    bearer: bool = false,
    /// The header that carries `api_key` without `bearer`.
    key_header: []const u8 = "x-api-key",
    /// The subscription login that authorizes the requests in place of `api_key`.
    plan: ?Plan = null,
    /// The harness that runs the provider's models when neither the caller nor `definition` names
    /// one.
    harness: catalog.Harness = .claude,
    /// The limiter the provider's sessions share, which a host may share across clients too.
    /// Null takes the client's own limiter for this provider.
    limiter: ?*host.net.Limiter = null,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
    /// What the provider serves, for one that `define` made. A session on it names its model, and
    /// takes its harness and context window from here unless it sets them. `route` reads it.
    definition: ?*const Definition = null,
    /// `base_url` is the caller's, which serves every protocol of `definition`.
    base_url_set: bool = false,
    /// Where `anthropic` and `openai`, which have no `definition`, list their models and prices.
    prices: ?*const Definition = null,

    /// A provider as data: its base URL, the protocols it serves, and its models.
    pub const Definition = catalog.Definition;

    /// Returns a provider's function from its definition, as each vendor of `providers` has one.
    /// TypeScript's `Provider.define` is the same.
    ///
    /// ```zig
    /// const acme = zeptos.Provider.define(.{
    ///     .id = "acme",
    ///     .base_url = "https://api.acme.example/v1",
    ///     .models = &.{.{ .id = "acme-large", .context_window = 200_000 }},
    /// });
    /// const provider = acme(.{ .api_key = key });
    /// ```
    pub fn define(comptime definition: Definition) fn (DefinedOptions(definition)) Provider {
        comptime std.debug.assert(definition.id.len > 0);
        return struct {
            const held = definition;

            fn provider(options: DefinedOptions(definition)) Provider {
                const base_url: ?[]const u8 = options.base_url;
                return .{
                    .id = held.id,
                    .base_url = base_url orelse held.base_url,
                    .base_url_set = base_url != null,
                    .api_key = options.api_key orelse "",
                    .bearer = held.protocol.bearer(),
                    .key_header = held.protocol.keyHeader(),
                    .definition = &held,
                    .transport = options.transport,
                };
            }
        }.provider;
    }

    /// The list price of `model` (`bindings/zig/core/price.zig`), or empty when it is unknown or a
    /// subscription pays.
    pub fn price(self: *const Provider, model: []const u8) []const u8 {
        if (self.plan != null) return "";
        const definition = self.definition orelse self.prices orelse return "";
        return if (definition.model(model)) |known| known.price else "";
    }

    /// Whether the provider lists `model`.
    pub fn lists(self: *const Provider, model: []const u8) bool {
        const definition = self.definition orelse self.prices orelse return false;
        return definition.model(model) != null;
    }

    /// The ids of the models the provider lists, sorted, in `arena`. Empty when it lists none.
    pub fn models(
        self: *const Provider,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const []const u8 {
        const definition = self.definition orelse self.prices orelse return &.{};
        return definition.list(arena);
    }

    /// Where a session sends `model`, on `harness` when the caller names one. Null when the
    /// provider does not serve the harness's protocol, or has no definition.
    pub fn route(
        self: *const Provider,
        model: []const u8,
        harness: ?catalog.Harness,
    ) ?catalog.Route {
        const definition = self.definition orelse return null;
        std.debug.assert(std.mem.eql(u8, definition.id, self.id));
        var found = definition.route(model, harness) orelse return null;
        if (self.base_url_set) found.rebase(definition, self.base_url);
        return found;
    }
};

/// The options of a function `Provider.define` returns. A definition whose URL names a value of
/// the caller's account, such as `${ACCOUNT_ID}`, requires `base_url`.
pub fn DefinedOptions(comptime definition: Provider.Definition) type {
    @setEvalBranchQuota(10_000);
    return if (std.mem.find(u8, definition.base_url, "${") != null) struct {
        /// The key, sent as a bearer token, as `x-api-key` with Messages, or as `x-goog-api-key`
        /// with Interactions. Null sends none.
        api_key: ?[]const u8 = null,
        /// The vendor's base URL with the account's values in place of its `${NAME}` parts.
        base_url: []const u8,
        /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
        transport: ?Transport = null,
    } else struct {
        /// The key, sent as a bearer token, as `x-api-key` with Messages, or as `x-goog-api-key`
        /// with Interactions. Null sends none.
        api_key: ?[]const u8 = null,
        /// Replaces the vendor's base URL, such as a proxy or a test server.
        base_url: ?[]const u8 = null,
        /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
        transport: ?Transport = null,
    };
}

/// Sends a provider's requests, such as to a process that answers them itself.
pub const Transport = host.net.Transport;

/// A subscription login saved as `zeptos login` saves it.
pub const Plan = struct {
    /// The directory that holds the login, such as `zeptos`'s `$HOME/.zeptos`.
    home: []const u8,
    /// Which login: `claude.json` for `anthropic`, `chatgpt.json` for `openai`. Each provider
    /// sets it.
    kind: enum { claude, chatgpt } = .claude,
};

pub const AnthropicOptions = struct {
    /// The API key sent as `x-api-key`. Null sends none.
    api_key: ?[]const u8 = null,
    /// The API origin, such as a gateway or a test server.
    base_url: []const u8 = catalog.providers.anthropic.base_url,
    /// The Claude login in `home` authorizes the requests in place of `api_key`, and the engine
    /// shapes them as Claude Code's.
    plan: ?Plan = null,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Returns a provider that sends Claude requests to the Anthropic Messages API.
pub fn anthropic(options: AnthropicOptions) Provider {
    return .{
        .id = "anthropic",
        .base_url = options.base_url,
        .api_key = options.api_key orelse "",
        .plan = if (options.plan) |p| .{ .home = p.home, .kind = .claude } else null,
        .prices = &catalog.providers.anthropic,
        .transport = options.transport,
    };
}

pub const OpenAIOptions = struct {
    /// The API key sent as a bearer token. Null sends none.
    api_key: ?[]const u8 = null,
    /// The Responses API base URL, with its version, since the engine names `/responses`. Null
    /// takes the catalog's, or with `plan` ChatGPT's Codex backend.
    base_url: ?[]const u8 = null,
    /// The ChatGPT login in `home` authorizes the requests in place of `api_key`. They name its
    /// account and carry the body as a zstd frame, as `zeptos` sends them.
    plan: ?Plan = null,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Returns a provider that sends the codex harness's Responses requests to the OpenAI API, as
/// `openai()` in `bindings/ts/src/providers/openai.ts` does. A session picks the harness with
/// `.harness = .codex`.
pub fn openai(options: OpenAIOptions) Provider {
    const base_url = options.base_url orelse if (options.plan != null) "https://chatgpt.com/back" ++
        "end-api/codex" else catalog.providers.openai.base_url;
    return .{
        .id = "openai",
        .base_url = base_url,
        .api_key = options.api_key orelse "",
        .bearer = true,
        .harness = .codex,
        .plan = if (options.plan) |p| .{ .home = p.home, .kind = .chatgpt } else null,
        .prices = &catalog.providers.openai,
        .transport = options.transport,
    };
}

pub const OpenAICompatibleOptions = struct {
    /// The name a session picks the provider by.
    id: []const u8 = "openaiCompatible",
    /// The API key sent as a bearer token. Null sends none, as a local server such as Ollama needs.
    api_key: ?[]const u8 = null,
    /// The Chat Completions base URL, with its version, since the engine names
    /// `/chat/completions`, such as `http://localhost:11434/v1`.
    base_url: []const u8,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Returns a provider that sends the generic harness's Chat Completions requests to any
/// OpenAI-compatible server, as `openaiCompatible()` in
/// `bindings/ts/src/providers/openaiCompatible.ts` does. A session picks the harness with
/// `.harness = .generic`.
pub fn openaiCompatible(options: OpenAICompatibleOptions) Provider {
    // A session picks the provider by its id.
    std.debug.assert(options.id.len > 0);
    return .{
        .id = options.id,
        .base_url = options.base_url,
        .api_key = options.api_key orelse "",
        .bearer = true,
        .harness = .generic,
        .transport = options.transport,
    };
}

pub const OllamaOptions = struct {
    /// The Chat Completions base URL of the Ollama server, with its version.
    base_url: []const u8 = catalog.ollama.base_url,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Returns a provider that sends the generic harness's Chat Completions requests to an Ollama
/// server, with no key, as the catalog's `ollama` entry describes. A session picks the harness
/// with `.harness = .generic`.
pub fn ollama(options: OllamaOptions) Provider {
    return .{
        .id = "ollama",
        .base_url = options.base_url,
        .api_key = "",
        .harness = .generic,
        .transport = options.transport,
    };
}

pub const FromOptions = struct {
    /// The name a session picks the provider by.
    id: []const u8,
    /// The base URL the engine's request path is appended to.
    base_url: []const u8,
    /// The key. Null sends none.
    api_key: ?[]const u8 = null,
    /// The wire protocol the endpoint speaks. Messages takes the key as `x-api-key`, as Anthropic
    /// does, Interactions as `x-goog-api-key`, and the OpenAI protocols as a bearer token.
    protocol: catalog.Protocol,
    /// Sends the requests in place of `std.http`. Null sends them with `std.http`.
    transport: ?Transport = null,
};

/// Returns a provider for any endpoint that speaks one of the wire protocols, such as a gateway.
pub fn from(options: FromOptions) Provider {
    std.debug.assert(options.id.len > 0);
    return .{
        .id = options.id,
        .base_url = options.base_url,
        .api_key = options.api_key orelse "",
        .bearer = options.protocol.bearer(),
        .key_header = options.protocol.keyHeader(),
        .harness = switch (options.protocol) {
            .@"anthropic-messages" => .claude,
            .@"openai-responses" => .codex,
            .@"openai-chat-completions" => .generic,
            .@"gemini-interactions" => .gemini,
        },
        .transport = options.transport,
    };
}

pub const ClaudeCodeOptions = struct {
    /// The processes the provider's sessions run in, from `ClaudeCode.init`. Borrowed for the
    /// client's lifetime.
    host: *ClaudeCode,
};

/// Returns a provider whose Claude requests run in the installed `claude`, on the login Claude
/// Code holds, as `claudeCode()` in `bindings/ts/src/providers/claudeCode.ts` does. Sessions run
/// the `claude` harness, and Claude Code's own tools stay off. `claude_code.probe` reports
/// whether `claude` is installed and signed in.
pub fn claudeCode(options: ClaudeCodeOptions) Provider {
    return .{
        .id = "claudeCode",
        // The transport answers every request, so the URL only names the endpoint.
        .base_url = "claude-code://local",
        .api_key = "",
        .transport = options.host.transport(),
    };
}

/// The processes behind `claudeCode`.
pub const ClaudeCode = @import("claude_code.zig").ClaudeCode;
