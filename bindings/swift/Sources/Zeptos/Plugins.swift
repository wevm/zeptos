/// Types of `tools`.
public enum Tools {
  /// The options of `tools`.
  public struct Options: Sendable {
    /// Runs one call of a declared tool and returns its result.
    public var call: @ZeptosActor @Sendable (Plugin.ToolCall) async throws -> Plugin.ToolResult
    /// The tools the model may call.
    public var definitions: [Plugin.Tool]
    /// The MCP servers whose tools `definitions` holds.
    public var servers: [Plugin.McpServer]?

    /// Creates the options.
    public init(
      call: @escaping @ZeptosActor @Sendable (Plugin.ToolCall) async throws -> Plugin.ToolResult,
      definitions: [Plugin.Tool], servers: [Plugin.McpServer]? = nil
    ) {
      self.call = call
      self.definitions = definitions
      self.servers = servers
    }
  }
}

/// Host tools the model may call, which `options.call` runs, as `tools()` in `zeptos/plugins`.
public func tools(_ options: Tools.Options) -> Plugin {
  let call = options.call
  return Plugin.from(
    id: "tools",
    config: { _ in Plugin.Configuration(servers: options.servers, tools: options.definitions) },
    ops: Plugin.Ops(tool: { _, toolCall in try await call(toolCall) }))
}

/// Code Mode, as `codeMode()` in `zeptos/plugins`: the session runs `code-mode` orchestration,
/// which needs the claude or codex harness. As a client plugin it requires Code Mode, and among
/// `defaults()` it runs Code Mode wherever the harness and sandbox can.
public func codeMode() -> Plugin {
  Plugin.from(id: "codeMode", config: { _ in Plugin.Configuration(codeMode: true) })
}

/// The session's Zembed sandbox, as `sandbox()` in `zeptos/plugins`: the files `/workspace`
/// starts with, its image, and the limits of each cell. Each engine builds its own sandbox, so sessions never share files.
public func sandbox(_ options: Plugin.Sandbox = .init()) -> Plugin {
  Plugin.from(id: "sandbox", config: { _ in Plugin.Configuration(sandbox: options) })
}

/// Live deltas, as `stream()` in `zeptos/plugins`: the session emits `assistant.delta`, and with
/// `toolInput` `tool.input.delta`, on its `live` event as they stream.
public func stream(_ options: Plugin.Stream = .init()) -> Plugin {
  Plugin.from(id: "stream", config: { _ in Plugin.Configuration(stream: options) })
}
