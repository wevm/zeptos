import Foundation

/// Types of `workspace`.
public enum Workspace {
  /// The options of `workspace`.
  public struct Options: Sendable {
    /// The directory the tools run in. Relative paths in tool calls resolve against it.
    public var root: String
    /// Whether each session reads the rules and skills written for coding agents when it opens,
    /// as `zeptos exec` does: the `AGENTS.md`, `CLAUDE.md`, and `SKILL.md` files of `root`, of the
    /// directories above it, and of the user's home directory. The `plain` harness takes none.
    /// @default false
    public var rules: Bool
    /// Whether `rules` lists the same skills with their descriptions on every harness: those in
    /// the `skills` directories of `.agents`, `.claude`, and `.codex`. By default, each harness
    /// lists those its own client does. Without `rules`, it does nothing.
    /// @default false
    public var sharedSkills: Bool
    /// Draw counted task ids, as the TypeScript tests pass the counted workspace module. Only
    /// tests set it, since a counted id repeats across processes.
    var counted = false

    /// Creates the options.
    public init(root: String, rules: Bool = false, sharedSkills: Bool = false) {
      self.root = root
      self.rules = rules
      self.sharedSkills = sharedSkills
    }
  }

  /// What `workspace` throws when its root does not resolve.
  public struct RootError: ZeptosError {
    public let name = "Workspace.RootError"
    public let shortMessage: String
  }

  /// The facts the harness tells the model about `root`, an absolute, resolved directory, as
  /// `Environment.gather` in TypeScript and `src/host/environment.zig` gather them.
  static func environment(_ root: String) -> Plugin.Workspace.Environment {
    var names = utsname()
    uname(&names)
    let isGit: Bool = {
      var dir = root
      // Each step drops one component, so the walk ends at `/`.
      for _ in 0...dir.count {
        if FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) {
          return true
        }
        let parent = (dir as NSString).deletingLastPathComponent
        if parent == dir || parent.isEmpty { return false }
        dir = parent
      }
      return false
    }()
    #if arch(arm64)
      let arch = "arm64"
    #else
      let arch = "x64"
    #endif
    return Plugin.Workspace.Environment(
      arch: arch, isGit: isGit, osVersion: "\(cString(names.sysname)) \(cString(names.release))",
      platform: "darwin",
      shell: ((ProcessInfo.processInfo.environment["SHELL"] ?? "bash") as NSString).lastPathComponent,
      workdir: root)
  }
}

/// The text of a fixed C character array, such as a `utsname` field, up to its NUL. Generic, so
/// `withUnsafeBytes` reads the tuple's bytes rather than an existential box around it.
private func cString<T>(_ value: T) -> String {
  withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

/// The harness's own tools in `options.root`, as `workspace()` in `zeptos/plugins`: Read, Write,
/// Edit, Bash, and TaskStop for the claude harness, `exec_command` and `apply_patch` for codex and
/// generic, and `exec_command` for gemini, run by the static library from the same Zig code `zeptos` runs
/// natively (`src/workspace/`). A Bash command run with `run_in_background`, or one that reaches
/// its timeout and does not start with `sleep`, keeps running, and the model gets a notice when
/// it ends. A turn waits for those before it ends, and the end of a request stops what still
/// runs. Bash needs a host that may start processes, such as macOS. Throws when `root` does not
/// exist.
public func workspace(_ options: Workspace.Options) throws -> Plugin {
  guard let resolved = realpath(options.root, nil) else {
    throw Workspace.RootError(shortMessage: "\(errnoName(errno)): \(options.root)")
  }
  let root = String(cString: resolved)
  free(resolved)
  let environment = Workspace.environment(root)
  let counted = options.counted
  let sharedSkills = options.sharedSkills
  // One workspace serves every session of the plugin, opened by the first tool call. No task
  // runs before it opens, so the background calls answer for an empty workspace until then.
  final class Opened: @unchecked Sendable { var host: WorkspaceHost? }
  let opened = Opened()
  let open: @ZeptosActor () throws -> WorkspaceHost = {
    if let host = opened.host { return host }
    let host = try WorkspaceHost(root: root, counted: counted)
    opened.host = host
    return host
  }
  var read: (@ZeptosActor @Sendable (String) async throws -> Plugin.Workspace.Rules)?
  if options.rules { read = { harness in try open().rules(harness, sharedSkills: sharedSkills) } }
  return Plugin.from(
    id: "workspace",
    config: { _ in
      Plugin.Configuration(
        workspace: Plugin.Workspace(
          environment: environment,
          run: { call in try await open().run(call) },
          idle: { sessionId, signal in await opened.host?.idle(sessionId, signal) ?? false },
          notices: { sessionId in opened.host?.notices(sessionId) ?? [] },
          reap: { sessionId in opened.host?.reap(sessionId) },
          rules: read))
    })
}
