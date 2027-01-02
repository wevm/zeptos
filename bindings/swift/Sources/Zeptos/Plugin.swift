/// The contract of a plugin, which adds a capability to a client and its sessions, as `Plugin` in
/// TypeScript: the configuration it sets (`config`), the host calls it answers (`ops`), and the
/// actions it adds to each session (`actions`) and to the client (`clientActions`) under its `id`.
///
/// TypeScript merges each plugin's actions into the session's type under its id. Swift has no type
/// that grows with a list of values, so a session returns a plugin's actions by its id with
/// `session.actions(id, as:)` and a client with `client.actions(id, as:)`.
public struct Plugin: Sendable {
  /// The plugin's id, which names its actions.
  public let id: String
  /// The configuration the plugin sets for each session.
  public let config: (@ZeptosActor @Sendable (Context) async throws -> Configuration)?
  /// The host calls the plugin answers.
  public let ops: Ops
  /// The actions the plugin adds to each session under its id.
  public let actions: (@ZeptosActor @Sendable (Context) -> any Sendable)?
  /// The actions the plugin adds to the client under its id.
  public let clientActions: (@ZeptosActor @Sendable (ClientContext) -> any Sendable)?
  /// Whether `hand()` made the plugin, with its id, as `handId` marks a hand in TypeScript.
  var handId: String?? = nil
  /// Whether a hand says what it is good for, so `run_on_hand` reaches it.
  var handDescribed = false

  /// A plugin of these fields, as `Plugin.from` returns its argument.
  public static func from(
    id: String,
    config: (@ZeptosActor @Sendable (Context) async throws -> Configuration)? = nil,
    ops: Ops = Ops(),
    actions: (@ZeptosActor @Sendable (Context) -> any Sendable)? = nil,
    clientActions: (@ZeptosActor @Sendable (ClientContext) -> any Sendable)? = nil
  ) -> Plugin {
    Plugin(id: id, config: config, ops: ops, actions: actions, clientActions: clientActions)
  }

  /// The host calls a plugin answers.
  public struct Ops: Sendable {
    /// Runs one call of a tool the plugin declared, and returns its result: a string as it is, or
    /// any other value as JSON. A thrown error's text is the result of a failed call.
    public let tool: (@ZeptosActor @Sendable (Context, ToolCall) async throws -> ToolResult)?

    /// Creates the ops.
    public init(
      tool: (@ZeptosActor @Sendable (Context, ToolCall) async throws -> ToolResult)? = nil
    ) {
      self.tool = tool
    }
  }

  /// What a tool call returns: text, or a value written as JSON.
  public enum ToolResult: Sendable, ExpressibleByStringLiteral {
    case text(String)
    case json(JSON)

    public init(stringLiteral value: String) { self = .text(value) }

    var text: String {
      switch self {
      case let .text(value): return value
      case let .json(value): return value.text
      }
    }
  }

  /// The configuration a plugin sets for a session.
  public struct Configuration: Sendable {
    /// Whether the plugin turns on Code Mode, as the `codeMode()` plugin does.
    public var codeMode: Bool
    /// The session's Zembed sandbox, from the `sandbox()` plugin.
    public var sandbox: Sandbox?
    /// Live deltas, from the `stream()` plugin.
    public var stream: Stream?
    /// The MCP servers whose tools the plugin declares.
    public var servers: [McpServer]?
    /// The tools the plugin declares, which `ops.tool` runs. Agents can call them too. In the Zig
    /// SDK a tool opts in with `agents`, since its agents run on threads of their own.
    public var tools: [Tool]?
    /// The workspace that runs the harness's tools.
    public var workspace: Workspace?

    /// Creates a configuration.
    public init(
      codeMode: Bool = false, sandbox: Sandbox? = nil, stream: Stream? = nil,
      servers: [McpServer]? = nil, tools: [Tool]? = nil, workspace: Workspace? = nil
    ) {
      self.codeMode = codeMode
      self.sandbox = sandbox
      self.stream = stream
      self.servers = servers
      self.tools = tools
      self.workspace = workspace
    }
  }

  /// An MCP server whose tools a plugin declares.
  public struct McpServer: Sendable {
    /// The server's instructions, which the model reads.
    public var instructions: String?
    /// The server's name.
    public var name: String

    /// Creates a server.
    public init(instructions: String? = nil, name: String) {
      self.instructions = instructions
      self.name = name
    }
  }

  /// A session's Zembed sandbox: JavaScript, files under `/workspace`, a shell, and Python.
  public struct Sandbox: Sendable {
    /// Files the sandbox starts with, by absolute path under `/workspace`. Cells read and edit
    /// them, and an edit stays in the session's sandbox. A checkpoint restores only with the same
    /// files. Swift takes bytes where TypeScript also takes a string: pass `Array(text.utf8)`.
    public var files: [String: [UInt8]]?
    /// A runtime image from Zembed's `Images.build`, whose globals every cell starts with. A
    /// checkpoint restores only with the same image bytes.
    public var image: [UInt8]?
    /// Interrupt checks across all runs of a cell, or 0 for Zembed's fuel ceiling. @default 1_000_000
    public var interruptChecks: Int?
    /// The most bytes a cell's heap may hold. @default 64 MiB
    public var memoryBytes: Int?

    /// Creates the sandbox's options.
    public init(
      files: [String: [UInt8]]? = nil, image: [UInt8]? = nil, interruptChecks: Int? = nil,
      memoryBytes: Int? = nil
    ) {
      self.files = files
      self.image = image
      self.interruptChecks = interruptChecks
      self.memoryBytes = memoryBytes
    }
  }

  /// Where a session's Code Mode comes from: a client plugin requires it, and a default runs it
  /// wherever the harness and sandbox can.
  enum CodeModeSource { case `default`, requested }

  /// Live deltas.
  public struct Stream: Sendable {
    /// Whether tool input deltas stream too. @default false
    public var toolInput: Bool?

    /// Creates the option.
    public init(toolInput: Bool? = nil) { self.toolInput = toolInput }
  }

  /// The workspace a plugin serves: the environment the harness tells the model, and the calls
  /// it runs.
  public struct Workspace: Sendable {
    /// The facts of the machine the harness tells the model.
    public struct Environment: Sendable {
      public var arch: String?
      public var isGit: Bool
      public var osVersion: String
      public var platform: String
      public var shell: String
      public var workdir: String

      /// Creates the environment.
      public init(
        arch: String? = nil, isGit: Bool, osVersion: String, platform: String, shell: String,
        workdir: String
      ) {
        self.arch = arch
        self.isGit = isGit
        self.osVersion = osVersion
        self.platform = platform
        self.shell = shell
        self.workdir = workdir
      }
    }

    /// A hand that serves the workspace.
    public struct Hand: Sendable {
      public var cells: Bool?
      public var name: String
      public var tools: Int
      public var workspace: String?

      /// Creates the hand's description.
      public init(cells: Bool? = nil, name: String, tools: Int, workspace: String?) {
        self.cells = cells
        self.name = name
        self.tools = tools
        self.workspace = workspace
      }
    }

    /// The rules and skills of a workspace and its user, each in its harness's own text, or empty.
    /// The codex harness frames a text without Codex's tags.
    public struct Rules: Sendable {
      /// The text of the `AGENTS.md` and `CLAUDE.md` files.
      public var instructions: String
      /// The list of the skills and their files.
      public var skills: String

      /// Creates the texts.
      public init(instructions: String = "", skills: String = "") {
        self.instructions = instructions
        self.skills = skills
      }
    }

    /// One workspace call.
    public struct Call: Sendable {
      public var callId: String
      public var cell: Bool
      var dispatch: (@ZeptosActor @Sendable () async throws -> Bool)? = nil
      public var harness: String
      public var input: String
      public var model: String
      public var name: String
      var receipt: HandReceipt? = nil
      /// The session began in another process, so the workspace may not know what the model read.
      public var resumed = false
      public var sessionId: String
      public var signal: AbortSignal
      public var tools: NestedTools?
    }

    /// The cells that a hand's sandbox runs.
    struct Cells: Sendable {
      /// Drops the cell that an operation last drove, or with nil every cell of the session.
      var drop: @ZeptosActor @Sendable (_ sessionId: String, _ op: UInt64?) -> Void
      var step: @ZeptosActor @Sendable (CellModule.Step) async -> CellModule.Outcome
    }

    /// The plugin tools a cell on a hand calls back through the brain.
    public struct NestedTools: Sendable {
      public var names: [String]
      public var run: @ZeptosActor @Sendable (String, String, String) async -> (Bool, String)
    }

    public var environment: Environment
    public var hand: Hand?
    /// Runs Code Mode cells in the hand's sandbox. Nil runs them in this process.
    var cells: Cells? = nil
    /// Keeps a hand between the steps of a `run_on_hand` call, until the returned function runs.
    var hold: (@ZeptosActor @Sendable () -> @ZeptosActor () -> Void)? = nil
    /// What a described hand is good for, which the model reads.
    var description: String? = nil
    /// Runs an agent's calls apart from the session's. It takes the session of the agent, or of its
    /// ancestor below the root. `endTurn` follows each of the agent's turns, and `close` ends
    /// what the agent used.
    var forAgent:
      (@ZeptosActor @Sendable (String) -> (
        cells: Cells?,
        close: @ZeptosActor @Sendable () -> Void,
        endTurn: @ZeptosActor @Sendable () -> Void,
        run: @ZeptosActor @Sendable (Call) async throws -> (error: Bool, text: String)
      ))? = nil
    /// Selects a named hand for a turn. Only the root may change the session's active hand.
    public var selectHand: (@ZeptosActor @Sendable (_ root: Bool) async throws -> Hand)? = nil
    /// Runs one call and returns whether it failed and its text.
    public var run: @ZeptosActor @Sendable (Call) async throws -> (error: Bool, text: String)
    /// Resolves true once a notice waits for `sessionId`, false once nothing of it runs.
    public var idle: (@ZeptosActor @Sendable (String, AbortSignal) async -> Bool)?
    /// The notices of background work that ended or stalled, each once.
    public var notices: (@ZeptosActor @Sendable (String) -> [String])?
    /// Stops the background work of `sessionId` that still runs.
    public var reap: (@ZeptosActor @Sendable (String) -> Void)?
    /// Reads the rules and skills written for coding agents, as the named harness sends them. A
    /// session calls it once, when it opens.
    public var rules: (@ZeptosActor @Sendable (String) async throws -> Rules)?

    /// Creates a workspace.
    public init(
      environment: Environment, hand: Hand? = nil,
      run: @escaping @ZeptosActor @Sendable (Call) async throws -> (error: Bool, text: String),
      idle: (@ZeptosActor @Sendable (String, AbortSignal) async -> Bool)? = nil,
      notices: (@ZeptosActor @Sendable (String) -> [String])? = nil,
      reap: (@ZeptosActor @Sendable (String) -> Void)? = nil,
      rules: (@ZeptosActor @Sendable (String) async throws -> Rules)? = nil
    ) {
      self.environment = environment
      self.hand = hand
      self.run = run
      self.idle = idle
      self.notices = notices
      self.reap = reap
      self.rules = rules
    }
  }

  /// A tool a plugin declares.
  public struct Tool: Sendable {
    /// What the tool does, for the model.
    public var description: String
    /// What a call changes: `none`, `idempotent`, or `external`. @default 'external'
    public var effect: String?
    /// The JSON Schema of the tool's input.
    public var inputSchema: JSON
    /// The tool's name.
    public var name: String
    /// The MCP server that serves the tool, whose results arrive as an envelope.
    public var server: String?
    /// Whether a call lasts until its work ends, however long that takes, as a clone does. A Code
    /// Mode script that awaits the call does not yield, so the model never polls for it. The call's
    /// `signal` aborts on a cancel. @default false
    public var waits: Bool

    /// Creates a tool.
    public init(
      description: String, effect: String? = nil, inputSchema: JSON, name: String,
      server: String? = nil, waits: Bool = false
    ) {
      self.description = description
      self.effect = effect
      self.inputSchema = inputSchema
      self.name = name
      self.server = server
      self.waits = waits
    }
  }

  /// One call of a plugin's tool.
  public struct ToolCall: Sendable {
    /// The model's id for the call.
    public let callId: String
    /// Pass to `appendFenced` to reject a write after takeover. Nil without a lease.
    public internal(set) var fence: Store.Fence? = nil
    /// The parsed input.
    public let input: JSON
    /// The tool's name.
    public let name: String
    /// Zembed's stable receipt key for a cell call, or nil for a direct call.
    public internal(set) var operationId: String? = nil
    /// The request the call belongs to, or empty for an agent's call.
    public let requestId: String
    /// The session that made the call.
    public let sessionId: String
    /// Aborts once the engine stops waiting for the call.
    public let signal: AbortSignal
  }

  /// What a plugin's session functions receive.
  public struct Context: Sendable {
    /// The session.
    public let session: Session
  }

  /// What a plugin's client functions receive.
  public struct ClientContext: Sendable {
    /// The client.
    public let client: Client
  }

  /// What every plugin of a session set, as `Plugin.configure` gathers it.
  struct Configured {
    var codeMode: CodeModeSource?
    var definitions: [Tool] = []
    var hands: [String: Workspace] = [:]
    /// The name of `run_on_hand`, once two hands exist and one has a description.
    var offload: String?
    var plugins: [Plugin] = []
    var sandbox: Sandbox?
    var servers: [McpServer] = []
    var stream: Stream?
    var tools: [String: Plugin] = [:]
    var workspace: Workspace?
  }

  /// Runs each plugin's `config`, then each default's whose capability no plugin set.
  @ZeptosActor static func configure(
    _ plugins: [Plugin], context: Context, defaults: [Plugin] = []
  ) async throws -> Configured {
    var configured = Configured()
    // Whether `configured.workspace` is a hand.
    var ownHand = false
    let ids = Set(plugins.map(\.id))
    let entries =
      plugins.map { (false, $0) } + defaults.filter { !ids.contains($0.id) }.map { (true, $0) }
    for (fallback, plugin) in entries {
      let config = try await plugin.config?(context)
      // A default yields to a plugin that already set what it would.
      let hasWorkspace = configured.workspace != nil || !configured.hands.isEmpty
      let yields =
        fallback
        && ((config?.stream != nil && configured.stream != nil)
          || (config?.codeMode == true && configured.codeMode != nil)
          || (config?.sandbox != nil && configured.sandbox != nil)
          || (config?.workspace != nil && hasWorkspace)
          || (config?.tools ?? []).contains { configured.tools[$0.name] != nil })
      if yields { continue }

      configured.plugins.append(plugin)
      if config?.codeMode == true {
        if configured.codeMode != nil { throw ConflictError(configuration: "codeMode") }
        configured.codeMode = fallback ? .default : .requested
      }
      if let sandbox = config?.sandbox {
        if configured.sandbox != nil { throw ConflictError(configuration: "sandbox") }
        configured.sandbox = sandbox
      }
      if let stream = config?.stream {
        if configured.stream != nil { throw ConflictError(configuration: "stream") }
        configured.stream = stream
      }
      if let workspace = config?.workspace {
        // Two workspaces go together only as hands, of which one may have no id.
        let isHand = plugin.handId != nil
        let named = plugin.id.hasPrefix("hand:")
        if configured.workspace != nil
          ? !ownHand || !named : !configured.hands.isEmpty && !isHand
        {
          throw ConflictError(configuration: "workspace")
        }
        if named {
          configured.hands[String(plugin.id.dropFirst(5))] = workspace
        } else {
          configured.workspace = workspace
          ownHand = isHand
        }
      }
      if let servers = config?.servers { configured.servers += servers }
      guard let tools = config?.tools, !tools.isEmpty else { continue }
      if plugin.ops.tool == nil { throw MissingOpError(id: plugin.id, op: "tool") }
      for tool in tools {
        if configured.tools[tool.name] != nil { throw ConflictError(tool: tool.name) }
        configured.tools[tool.name] = plugin
        configured.definitions.append(tool)
      }
    }
    try offload(&configured)
    return configured
  }

  /// Offers `run_on_hand` once two hands exist and one has a description.
  @ZeptosActor private static func offload(_ configured: inout Configured) throws {
    // A hand without an id is the session's own, and only `run_on_hand` reaches the ones beside it.
    guard configured.hands.count > (configured.workspace == nil ? 1 : 0) else { return }
    let described = configured.plugins.compactMap { plugin -> (id: String, description: String)? in
      guard plugin.id.hasPrefix("hand:") else { return nil }
      let id = String(plugin.id.dropFirst(5))
      return configured.hands[id]?.description.map { (id, $0) }
    }
    guard !described.isEmpty else { return }
    let tool = try HandCodec.offloadTool(described)
    if configured.tools[tool.name] != nil { throw ConflictError(tool: tool.name) }
    configured.offload = tool.name
    configured.definitions.append(tool)
  }

  /// Two plugins share an id, a tool name, or a capability.
  public struct ConflictError: ZeptosError {
    public let name = "Plugin.ConflictError"
    public let shortMessage: String

    /// Two plugins have the id `id`.
    public init(id: String) { shortMessage = "Two plugins have the id \"\(id)\"." }
    /// Two tools have the name `tool`.
    public init(tool: String) { shortMessage = "Two tools have the name \"\(tool)\"." }
    /// Two plugins configure `configuration`.
    public init(configuration: String) {
      shortMessage = "Two plugins configure `\(configuration)`."
    }
  }

  /// A plugin declares tools without `ops.tool`.
  public struct MissingOpError: ZeptosError {
    public let name = "Plugin.MissingOpError"
    public let shortMessage: String

    /// The plugin `id` lacks `ops.<op>`.
    public init(id: String, op: String) {
      shortMessage = "The plugin \"\(id)\" needs `ops.\(op)`."
    }
  }

  /// A plugin id is the name of a built-in member.
  public struct ReservedError: ZeptosError {
    public let name = "Plugin.ReservedError"
    public let shortMessage: String

    /// The plugin id `id` is reserved.
    public init(id: String) {
      shortMessage = "The plugin id \"\(id)\" is the name of a built-in member."
    }
  }
}
