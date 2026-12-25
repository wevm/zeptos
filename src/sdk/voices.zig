//! Realtime voice vendors a voice speaks through, after the TypeScript package's `zeptos/voices`
//! (`bindings/ts/src/voices/gptLive.ts` and `gemini.ts`). Each returns a `Voice.Provider` for
//! `session.voice(.{ .provider })`.
const std = @import("std");
const core = @import("voice");
const providers = @import("providers.zig");
const Provider = @import("voice.zig").Provider;

pub const GptLiveOptions = struct {
    /// The OpenAI API key sent as a bearer token. Null uses the client's `openai` provider.
    api_key: ?[]const u8 = null,
    /// The API base URL that `/live/sessions` is appended to, such as a test server. Null is
    /// `https://api.openai.com/v1` with `api_key`, else the client's `openai` provider's.
    base_url: ?[]const u8 = null,
    /// The GPT-Live model, or null for `gpt-live-1.1`.
    model: ?[]const u8 = null,
};

/// Returns GPT-Live as a voice vendor. With `api_key` or `base_url`, the voice creates its
/// GPT-Live sessions with them. Without either, it uses the client's `openai` provider.
pub fn gptLive(options: GptLiveOptions) Provider {
    const own = options.api_key != null or options.base_url != null;
    const provider: Provider = .{
        .id = .gpt_live,
        .model = options.model orelse core.model,
        .provider = if (own) providers.openai(.{
            .api_key = options.api_key,
            .base_url = options.base_url,
        }) else null,
    };
    std.debug.assert(provider.model.len > 0);
    std.debug.assert((provider.provider != null) == own);
    return provider;
}

/// The Gemini API's default base URL, which `/auth_tokens` is appended to.
pub const gemini_base_url = "https://generativelanguage.googleapis.com/v1beta";

pub const GeminiOptions = struct {
    /// The Gemini API key, sent as `x-goog-api-key` to mint each session's ephemeral token.
    /// Null uses the client's `google` provider.
    api_key: ?[]const u8 = null,
    /// The API base URL that `/auth_tokens` is appended to, such as a test server. Its origin
    /// also names the WebSocket. Null is `gemini_base_url`.
    base_url: ?[]const u8 = null,
    /// The Gemini Live model, or null for `gemini-4-live`.
    model: ?[]const u8 = null,
};

/// Returns Gemini Live as a voice vendor. With `api_key`, the voice mints its ephemeral tokens
/// with it. Without one, it uses the client's `google` provider.
pub fn gemini(options: GeminiOptions) Provider {
    const provider: Provider = .{
        .id = .gemini,
        .model = options.model orelse core.gemini_model,
        .provider = if (options.api_key) |key| .{
            .id = "google",
            .base_url = options.base_url orelse gemini_base_url,
            .api_key = key,
        } else null,
    };
    std.debug.assert(provider.model.len > 0);
    std.debug.assert((provider.provider != null) == (options.api_key != null));
    return provider;
}
