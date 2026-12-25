//! The provider catalog: each provider as data, with its base URL, the environment variables that
//! override the base URL and hold the key, and one endpoint per wire protocol it serves, each with
//! its path under the base URL and its auth rule. `resolve` routes a model on a provider to a
//! harness and an endpoint. Pure: no I/O, no allocation. The engine never sees this module. A host
//! reads it to pick the harness setting, the base URL, and the credential it sends.
//!
//! The routing rule: a known Codex model (`codex.knownModel`) runs the codex harness over
//! Responses, a known Claude model (`claude.knownModel`) runs the claude harness over Messages,
//! and every other model runs the generic harness over Chat Completions. A known
//! model on a provider without its protocol also runs generic. Every provider serves Chat
//! Completions, which a comptime check holds, so `resolve` fails only on an unknown provider id.
//! An endpoint names its protocol and its auth slot: a rule and an environment variable name,
//! never a key.
//!
//! A provider is built in only when an endpoint has a recorded exchange in `tests/fixtures` that
//! replays cleanly (`recorded`). The others are listed with what they need, and `zeptos --provider`
//! refuses an endpoint that has no recording. Endpoints and sources:
//! - **anthropic.** Messages at `https://api.anthropic.com`, the key as `x-api-key`.
//!   Recorded: the
//!   exchanges in `tests/fixtures/anthropic`, which `tests/replay/cases.json` replays. Chat
//!   Completions at `/v1` with a bearer key, Anthropic's OpenAI SDK compatibility layer
//!   (https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk), is not
//! recorded.
//! - **openai.** Responses and Chat Completions at `https://api.openai.com/v1` with a bearer key.
//!   Not recorded: it needs an HTTP Responses exchange
//!   and a Chat Completions exchange recorded with an OpenAI key.
//! - **google.** Gemini's OpenAI compatible endpoint,
//! `https://generativelanguage.googleapis.com/v1beta/openai`,
//!   bearer `GEMINI_API_KEY` (https://ai.google.dev/gemini-api/docs/openai). Not recorded: it needs
//!   a Gemini API key.
//! - **xai.** `https://api.x.ai/v1`, bearer `XAI_API_KEY`
//!   (https://docs.x.ai/developers/model-capabilities/legacy/chat-completions). Not
//!   recorded: it needs an xAI API key.
//! - **openrouter.** `https://openrouter.ai/api/v1`, bearer `OPENROUTER_API_KEY`, as
//!   https://openrouter.ai/docs/api_reference/overview documents. Not recorded: it needs an
//!   OpenRouter key.
//! - **vercel.** AI Gateway at `https://ai-gateway.vercel.sh`: Messages at the origin and Responses
//!   at `/v1`, and Chat Completions at `/v1`
//!   (https://vercel.com/docs/ai-gateway/sdks-and-apis/openai-chat-completions), bearer
//!   `AI_GATEWAY_API_KEY`. Not recorded: it needs a gateway key.
//! - **ollama.** `http://localhost:11434/v1` with no key. Recorded: `tests/fixtures/ollama`,
//!   Ollama 0.40.16.
//!
//! Differences from the oracles:
//! - An unknown model runs the generic harness.
//! - Each endpoint sends one auth header and the model id as given.
//! - The catalog knows only which harness runs a model, not each model's efforts and windows.
const std = @import("std");
const claude = @import("harness/claude.zig");
const codex = @import("harness/codex.zig");

pub const Protocol =
    enum { @"anthropic-messages", @"openai-responses", @"openai-chat-completions" };

/// The harnesses a model routes to. The `plain` harness is chosen only by name.
pub const Harness = enum { claude, codex, generic };

/// How the key travels: `authorization: Bearer KEY`, `x-api-key: KEY`, or not at all.
pub const Auth = enum { bearer, @"x-api-key", none };

/// One wire protocol a provider serves.
pub const Endpoint = struct {
    protocol: Protocol,
    /// Appended to the provider's base URL. The engine's request path follows it.
    path: []const u8 = "",
    auth: Auth,
    /// The fixture under `tests/fixtures` that replays this endpoint's recorded exchange, or null.
    recorded: ?[]const u8 = null,
};

pub const Provider = struct {
    id: []const u8,
    base_url: []const u8,
    /// Variables that replace `base_url`, first set wins.
    base_url_env: []const []const u8,
    /// Variables that hold the key, first set wins. Empty for a provider that takes none.
    key_env: []const []const u8,
    endpoints: []const Endpoint,
    /// What an endpoint without a recording needs before it is built in.
    needs: []const u8 = "",

    pub fn endpoint(self: *const Provider, protocol: Protocol) ?Endpoint {
        std.debug.assert(self.endpoints.len > 0);
        for (self.endpoints) |e| if (e.protocol == protocol) {
            // The path follows the base URL, so it is empty or starts a path segment.
            if (e.path.len > 0) std.debug.assert(e.path[0] == '/');
            return e;
        };
        return null;
    }

    /// Built in: at least one endpoint replays a recorded exchange.
    pub fn builtIn(self: *const Provider) bool {
        std.debug.assert(self.endpoints.len > 0);
        for (self.endpoints) |e| if (e.recorded != null) return true;
        // A provider without a recording names what it needs to be built in.
        std.debug.assert(self.needs.len > 0);
        return false;
    }
};

pub const providers = [_]Provider{
    .{
        .id = "anthropic",
        .base_url = "https://api.anthropic.com",
        .base_url_env = &.{ "ZEPTOS_ANTHROPIC_BASE_URL", "ANTHROPIC_BASE_URL" },
        .key_env = &.{ "ZEPTOS_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY" },
        .endpoints = &.{
            .{
                .protocol = .@"anthropic-messages",
                .auth = .@"x-api-key",
                .recorded = "anthropic/hello.json",
            },
            .{ .protocol = .@"openai-chat-completions", .path = "/v1", .auth = .bearer },
        },
        .needs = "a Chat Completions exchange recorded with an Anthropic key",
    },
    .{
        .id = "openai",
        .base_url = "https://api.openai.com/v1",
        .base_url_env = &.{ "ZEPTOS_OPENAI_BASE_URL", "OPENAI_BASE_URL" },
        .key_env = &.{ "ZEPTOS_OPENAI_API_KEY", "OPENAI_API_KEY" },
        .endpoints = &.{
            .{ .protocol = .@"openai-responses", .auth = .bearer },
            .{ .protocol = .@"openai-chat-completions", .auth = .bearer },
        },
        .needs = "Responses over HTTP and Chat Completions exchanges recorded with an OpenAI key",
    },
    .{
        .id = "google",
        .base_url = "https://generativelanguage.googleapis.com/v1beta/openai",
        .base_url_env = &.{"ZEPTOS_GOOGLE_BASE_URL"},
        .key_env = &.{ "ZEPTOS_GOOGLE_API_KEY", "GEMINI_API_KEY" },
        .endpoints = &.{.{ .protocol = .@"openai-chat-completions", .auth = .bearer }},
        .needs = "a Chat Completions exchange recorded with a Gemini API key",
    },
    .{
        .id = "xai",
        .base_url = "https://api.x.ai/v1",
        .base_url_env = &.{"ZEPTOS_XAI_BASE_URL"},
        .key_env = &.{ "ZEPTOS_XAI_API_KEY", "XAI_API_KEY" },
        .endpoints = &.{.{ .protocol = .@"openai-chat-completions", .auth = .bearer }},
        .needs = "a Chat Completions exchange recorded with an xAI API key",
    },
    .{
        .id = "openrouter",
        .base_url = "https://openrouter.ai/api/v1",
        .base_url_env = &.{"ZEPTOS_OPENROUTER_BASE_URL"},
        .key_env = &.{ "ZEPTOS_OPENROUTER_API_KEY", "OPENROUTER_API_KEY" },
        .endpoints = &.{.{ .protocol = .@"openai-chat-completions", .auth = .bearer }},
        .needs = "a Chat Completions exchange recorded with an OpenRouter key",
    },
    .{
        .id = "vercel",
        .base_url = "https://ai-gateway.vercel.sh",
        .base_url_env = &.{"ZEPTOS_VERCEL_BASE_URL"},
        .key_env = &.{ "ZEPTOS_VERCEL_API_KEY", "AI_GATEWAY_API_KEY" },
        .endpoints = &.{
            .{ .protocol = .@"anthropic-messages", .auth = .bearer },
            .{ .protocol = .@"openai-responses", .path = "/v1", .auth = .bearer },
            .{ .protocol = .@"openai-chat-completions", .path = "/v1", .auth = .bearer },
        },
        .needs = "Messages, Responses, and Chat Completions exchanges recorded with an AI " ++
            "Gateway key",
    },
    .{
        .id = "ollama",
        .base_url = "http://localhost:11434/v1",
        .base_url_env = &.{"ZEPTOS_OLLAMA_BASE_URL"},
        .key_env = &.{},
        .endpoints = &.{
            .{
                .protocol = .@"openai-chat-completions",
                .auth = .none,
                .recorded = "ollama/ping.json",
            },
        },
    },
};

comptime {
    // The spec's fallback: every provider runs an unknown model generic over Chat Completions.
    for (&providers) |*p| std.debug.assert(p.endpoint(.@"openai-chat-completions") != null);
}

/// The provider with `id`, or null.
pub fn find(id: []const u8) ?*const Provider {
    for (&providers) |*p| if (std.mem.eql(u8, p.id, id)) {
        std.debug.assert(p.base_url.len > 0);
        std.debug.assert(p.base_url_env.len > 0);
        return p;
    };
    return null;
}

pub const Route = struct {
    provider: *const Provider,
    harness: Harness,
    endpoint: Endpoint,
};

/// Routes `model` on the provider named `provider_id`. Unknown models run generic over Chat
/// Completions.
pub fn resolve(provider_id: []const u8, model: []const u8) error{UnknownProvider}!Route {
    const provider = find(provider_id) orelse return error.UnknownProvider;
    std.debug.assert(std.mem.eql(u8, provider.id, provider_id));
    if (codex.known(model) != null) if (provider.endpoint(.@"openai-responses")) |e| return .{
        .provider = provider,
        .harness = .codex,
        .endpoint = e,
    };
    if (claude.knownModel(model)) if (provider.endpoint(.@"anthropic-messages")) |e| return .{
        .provider = provider,
        .harness = .claude,
        .endpoint = e,
    };
    const fallback = provider.endpoint(.@"openai-chat-completions").?;
    std.debug.assert(fallback.protocol == .@"openai-chat-completions");
    return .{ .provider = provider, .harness = .generic, .endpoint = fallback };
}

const testing = std.testing;

/// The route's harness, protocol, and path, for comparing with a row written by hand.
fn expectRoute(
    provider: []const u8,
    model: []const u8,
    harness: Harness,
    protocol: Protocol,
    path: []const u8,
    auth: Auth,
) !void {
    const route = try resolve(provider, model);
    try testing.expectEqualStrings(provider, route.provider.id);
    try testing.expectEqual(harness, route.harness);
    try testing.expectEqual(protocol, route.endpoint.protocol);
    try testing.expectEqualStrings(path, route.endpoint.path);
    try testing.expectEqual(auth, route.endpoint.auth);
}

test "resolve routes known Claude and Codex models to their harness and every other model to generic" {
    // A known Claude model, a dated one, and an alias zeptos does not expand.
    try expectRoute(
        "anthropic",
        "claude-opus-5-5",
        .claude,
        .@"anthropic-messages",
        "",
        .@"x-api-key",
    );
    try expectRoute(
        "anthropic",
        "claude-haiku-4-5-20251001",
        .claude,
        .@"anthropic-messages",
        "",
        .@"x-api-key",
    );
    try expectRoute("anthropic", "opus", .generic, .@"openai-chat-completions", "/v1", .bearer);
    // A Claude id the claude harness does not know, close to known ones.
    try expectRoute(
        "anthropic",
        "claude-opus-4-1",
        .generic,
        .@"openai-chat-completions",
        "/v1",
        .bearer,
    );
    try expectRoute(
        "anthropic",
        "claude-opus-5-5-fast",
        .generic,
        .@"openai-chat-completions",
        "/v1",
        .bearer,
    );
    // Known Codex models, by slug and by short name.
    try expectRoute("openai", "gpt-6.1-sol", .codex, .@"openai-responses", "", .bearer);
    try expectRoute("openai", "luna", .codex, .@"openai-responses", "", .bearer);
    try expectRoute("vercel", "gpt-6-astra", .codex, .@"openai-responses", "/v1", .bearer);
    try expectRoute("vercel", "claude-sonnet-5-5", .claude, .@"anthropic-messages", "", .bearer);
    // A known model on a provider without its protocol runs generic.
    try expectRoute(
        "openai",
        "claude-opus-5-5",
        .generic,
        .@"openai-chat-completions",
        "",
        .bearer,
    );
    try expectRoute(
        "anthropic",
        "gpt-6.1-sol",
        .generic,
        .@"openai-chat-completions",
        "/v1",
        .bearer,
    );
    try expectRoute("ollama", "claude-opus-5-5", .generic, .@"openai-chat-completions", "", .none);
    // An unknown model on each provider.
    try expectRoute("openai", "gpt-4o", .generic, .@"openai-chat-completions", "", .bearer);
    try expectRoute(
        "google",
        "gemini-3.5-flash",
        .generic,
        .@"openai-chat-completions",
        "",
        .bearer,
    );
    try expectRoute("xai", "grok-4.7", .generic, .@"openai-chat-completions", "", .bearer);
    try expectRoute(
        "openrouter",
        "openai/gpt-5.2",
        .generic,
        .@"openai-chat-completions",
        "",
        .bearer,
    );
    try expectRoute(
        "vercel",
        "anthropic/claude-opus-5",
        .generic,
        .@"openai-chat-completions",
        "/v1",
        .bearer,
    );
    try expectRoute("ollama", "qwen2.5:0.5b", .generic, .@"openai-chat-completions", "", .none);
    // Ids are exact: a typo, a case change, and a prefix are not providers.
    try testing.expectError(error.UnknownProvider, resolve("olama", "qwen2.5:0.5b"));
    try testing.expectError(error.UnknownProvider, resolve("OpenAI", "gpt-6.1-sol"));
    try testing.expectError(error.UnknownProvider, resolve("open", "gpt-6.1-sol"));
    try testing.expectError(error.UnknownProvider, resolve("", "gpt-6.1-sol"));
}

test "providers carry their base URL, variables, and recording" {
    const rows = [_]struct { []const u8, []const u8, []const u8, ?[]const u8, bool }{
        .{
            "anthropic",
            "https://api.anthropic.com",
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_BASE_URL",
            true,
        },
        .{ "openai", "https://api.openai.com/v1", "OPENAI_API_KEY", "OPENAI_BASE_URL", false },
        .{
            "google",
            "https://generativelanguage.googleapis.com/v1beta/openai",
            "GEMINI_API_KEY",
            null,
            false,
        },
        .{ "xai", "https://api.x.ai/v1", "XAI_API_KEY", null, false },
        .{ "openrouter", "https://openrouter.ai/api/v1", "OPENROUTER_API_KEY", null, false },
        .{ "vercel", "https://ai-gateway.vercel.sh", "AI_GATEWAY_API_KEY", null, false },
    };
    try testing.expectEqual(rows.len + 1, providers.len);
    for (rows) |row| {
        const p = find(row[0]).?;
        try testing.expectEqualStrings(row[1], p.base_url);
        // The zeptos variable comes first, then the vendor's own.
        try testing.expectEqual(2, p.key_env.len);
        try testing.expect(std.mem.startsWith(u8, p.key_env[0], "ZEPTOS_"));
        try testing.expectEqualStrings(row[2], p.key_env[1]);
        try testing.expect(std.mem.startsWith(u8, p.base_url_env[0], "ZEPTOS_"));
        if (row[3]) |vendor| try testing.expectEqualStrings(
            vendor,
            p.base_url_env[1],
        ) else try testing.expectEqual(1, p.base_url_env.len);
        try testing.expectEqual(row[4], p.builtIn());
        // Every provider but ollama has an endpoint without a recording, so it names what it needs.
        try testing.expect(p.needs.len != 0);
    }
    const ollama = find("ollama").?;
    try testing.expectEqualStrings("http://localhost:11434/v1", ollama.base_url);
    try testing.expectEqual(0, ollama.key_env.len);
    try testing.expectEqualStrings(
        "ollama/ping.json",
        ollama.endpoint(.@"openai-chat-completions").?.recorded.?,
    );
    try testing.expect(ollama.builtIn());
    try testing.expectEqual(null, ollama.endpoint(.@"anthropic-messages"));
}
