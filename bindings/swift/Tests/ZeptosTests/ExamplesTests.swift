import Foundation
import Testing

/// Each example in `bindings/swift/Examples`, run in its own process against `zeptos-mock`, as
/// `bindings/ts/examples/_test/examples.test.ts` runs the TypeScript ones.
@Suite(.serialized) struct Examples {
  @Test(.timeLimit(.minutes(1)))
  func childrenKeepTheLocalHand() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    for dir in ["cloud", "local", "record"] {
      try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
    }
    let mock = try Scenario.Mock(
      fixture: "zeptos/cell-agents-drives-bound.json", mode: "script", record: base.path + "/record")
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent("bindings/swift/.build/debug/Hands")
    process.currentDirectoryURL = base
    process.environment = [
      "ANTHROPIC_API_KEY": "test-key", "ANTHROPIC_BASE_URL": mock.url,
      "PATH": Scenario.root.path + "/zig-out/bin:/usr/bin:/bin",
    ]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "Task A. completed\nTask B. completed\n")
    #expect(mock.refused.isEmpty)
  }

  /// The same lines `bindings/ts/examples/voice-gemini.ts` and `examples/voice_gemini.zig` print.
  @Test(.timeLimit(.minutes(1)))
  func geminiVoiceSpeaksTheAnswer() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/voice-gemini.json", mode: "replay", record: nil)
    defer { mock.close() }
    let output = try await voiceExample(
      "GeminiVoice",
      ["GEMINI_API_KEY": "gemini-test", "GEMINI_BASE_URL": "\(mock.url)/v1beta"], mock)
    #expect(
      output
        == "token: auth_tokens/fixture\ndelegated: ping\nspoken under call_1: Hello from zeptos.\n"
        + "ended: client_closed\n")
    #expect(mock.refused.isEmpty)
  }

  /// An example run as `bindings/ts/examples/_test/examples.test.ts` runs its TypeScript twin:
  /// its arguments, the fixture `zeptos-mock` replays, and what it prints.
  struct Row: Sendable, CustomTestStringConvertible {
    let name: String
    var args: [String] = []
    /// The variable that points the example's provider at `zeptos-mock`, and the path it appends.
    var env: (String, String) = ("ANTHROPIC_BASE_URL", "")
    let fixture: String
    var mode = "replay"
    /// `zeptos-mock` also stands in for OpenAI.
    var openai = false
    let stdout: String
    /// The server is `zeptos-sim`, whose queue the example posts a fault to.
    var zeptosSim = false
    var testDescription: String { name + (args.isEmpty ? "" : " " + args.joined(separator: " ")) }
  }

  static let rows: [Row] = [
    Row(
      name: "Agents", fixture: "zeptos/claude-cell-agents.json", mode: "script",
      stdout: "Waiting.\nDone.\nagent 1 (background, depth 1): completed\n"
        + "restored agent 1 (foreground): completed\n"),
    Row(
      name: "Attachments", fixture: "anthropic/hello.json",
      stdout: "attached image/png 6b7fa434f92a\nHello from zeptos.\n"),
    Row(
      name: "Basic", args: ["ping"], fixture: "anthropic/hello.json",
      stdout: "Hello from zeptos.\n"),
    Row(
      name: "Compact", fixture: "anthropic/compact.json",
      stdout: "while running: busy\nHello from zeptos.\nafter: compacted\n"),
    Row(name: "Effort", fixture: "anthropic/hello.json", stdout: "Hello from zeptos.\n"),
    Row(name: "Rules", fixture: "anthropic/hello.json", stdout: "Hello from zeptos.\n"),
    Row(
      name: "HostTools", fixture: "anthropic/tool.json",
      stdout: "weather: Sunny, 21 °C\nIt is sunny in Paris.\n"),
    Row(
      name: "Parallel", fixture: "zeptos/bash-parallel.json",
      stdout: "one\ntwo\nDone.\ntogether: true\n"),
    Row(
      name: "Streaming", fixture: "anthropic/tool.json",
      stdout: "input: {\"city\": \ninput: \"Paris\"}\ntext: It is sunny in Paris.\nlogged: 6\n"),
    Row(
      name: "StructuredOutput", fixture: "anthropic/structured-output.json",
      stdout: "{\"city\":\"Paris\",\"population\":2100000}\n"),
    Row(
      name: "ToolHooks", fixture: "anthropic/tool.json",
      stdout: "tool.call: weather {\"city\":\"Paris\"}\n"
        + "weather: Sunny, 21 °C, checked by a hook\nIt is sunny in Paris.\n"),
    Row(
      name: "Background", fixture: "zeptos/bash-background-round.json",
      stdout: "Bash completed\nBash completed\nDone.\n"),
    Row(
      name: "CodeModeCells", env: ("OPENAI_BASE_URL", "/v1"), fixture: "zeptos/codex-cell-tool.json",
      mode: "script",
      stdout: "weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n"),
    Row(
      name: "Drives", fixture: "zeptos/cell-agents-drives-bound.json", mode: "script",
      stdout: "Waiting.\nGot A.\nSerial.\n"),
    Row(
      name: "HandStdio", env: ("OPENAI_BASE_URL", "/v1"), fixture: "zeptos/codex-cell-tool.json",
      mode: "script",
      stdout: "weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n"),
    Row(
      name: "HandSwitch", env: ("OPENAI_BASE_URL", "/v1"), fixture: "zeptos/hand-turns.json",
      stdout: "cloud:\nvisit\nvisit\nlocal:\nvisit\n"),
    Row(
      name: "RunOnHand", args: ["Run the tests", ".", "zeptos hand --stdio -C cloud"],
      env: ("OPENAI_BASE_URL", "/v1"), fixture: "zeptos/hand-offload-example.json",
      stdout: "exec_command completed\nrun_on_hand completed\nAll 120 tests pass.\n"),
    Row(
      name: "InboxSend", fixture: "anthropic/hello.json", stdout: "unowned\nHello from zeptos.\n"),
    Row(
      name: "ModelSwitch", fixture: "zeptos/claude-cell-queue-follow.json",
      stdout: "first: claude-opus-5-5: First done.\nsecond: claude-sonnet-5-5: Second done.\n"),
    Row(
      name: "LocalModel", env: ("ZEPTOS_SIM_URL", ""), fixture: "anthropic/hello.json",
      stdout: "http_rate_limit: attempt 2 of 10\nHello from zeptos.\n", zeptosSim: true),
    Row(
      name: "Messages", fixture: "zeptos/messages.json", mode: "script",
      stdout: "Hello from zeptos.\nfirst request: agent-task\nagent 1: Private goodbye.\n"
        + "denied: no request\nreceiver: Notice received.\n"),
    Row(
      name: "Labels", fixture: "zeptos/cell-agents-labels.json", mode: "script",
      stdout: "agent 1: helper\nagent 2: no label\n"),
    Row(
      name: "LeadProviders", fixture: "zeptos/lead-providers.json", mode: "script", openai: true,
      stdout: "GPT says hello.\nagent 1: gpt-6.1-sol from openai on codex\n"),
    Row(
      name: "MixedAgents", fixture: "zeptos/mixed-agents.json", mode: "script", openai: true,
      stdout: "The GPT agent says hello.\nagent 1: gpt-6.1-sol from openai on codex\n"),
    Row(
      name: "NotesPlugin", fixture: "anthropic/hello.json",
      stdout: "Session main, 1 open\nHello from zeptos.\n"),
    Row(
      name: "PostgresStore", args: ["$ZEPTOS_POSTGRES_URL"], fixture: "anthropic/two-turns.json",
      stdout: "Hello from zeptos.\nHello again.\n"),
    Row(
      name: "Providers", args: ["anthropic", "claude-opus-5-5", "ping"],
      fixture: "anthropic/hello.json", stdout: "Hello from zeptos.\n"),
    Row(
      name: "Providers", args: ["plain", "claude-opus-5-5", "ping"],
      fixture: "anthropic/hello.json", stdout: "Hello from zeptos.\n"),
    Row(
      name: "Providers", args: ["gateway", "claude-opus-5-5", "ping"],
      env: ("GATEWAY_BASE_URL", ""), fixture: "anthropic/hello.json",
      stdout: "Hello from zeptos.\n"),
    Row(
      name: "Providers", args: ["openai", "gpt-6.1-sol", "ping"], env: ("OPENAI_BASE_URL", "/v1"),
      fixture: "zeptos/codex-ping.json", stdout: "pong\n"),
    Row(
      name: "Providers", args: ["openai", "custom-gpt", "ping"], env: ("OPENAI_BASE_URL", "/v1"),
      fixture: "zeptos/codex-ping.json", stdout: "pong\n"),
    Row(
      name: "Providers", args: ["compatible", "custom-model", "ping"],
      env: ("COMPATIBLE_BASE_URL", "/v1"), fixture: "zeptos/generic-ping.json", stdout: "pong\n"),
    Row(
      name: "Providers", args: ["ollama", "qwen2.5:0.5b", "ping"],
      env: ("OLLAMA_BASE_URL", "/v1"), fixture: "ollama/ping.json", stdout: "pong\n"),
    Row(
      name: "Providers", args: ["xai", "grok-4.7", "ping"], env: ("XAI_BASE_URL", "/v1"),
      fixture: "zeptos/grok-ping.json", stdout: "pong\n"),
    Row(
      name: "Providers", args: ["google", "gemini-3.8-flash", "ping"],
      env: ("GOOGLE_BASE_URL", "/v1beta"), fixture: "zeptos/gemini-ping.json", stdout: "pong\n"),
    Row(
      name: "Vendors", args: ["groq", "openai/gpt-oss-120b", "ping"],
      env: ("GROQ_BASE_URL", "/openai/v1"), fixture: "zeptos/generic-ping.json", stdout: "pong\n"),
    Row(
      name: "Vendors", args: ["acme", "acme-large", "ping"], env: ("ACME_BASE_URL", "/v1"),
      fixture: "zeptos/generic-ping.json", stdout: "pong\n"),
    Row(
      name: "Queue", args: ["follow"], fixture: "zeptos/claude-cell-queue-follow.json",
      stdout: "second: queued\nfirst: First done.\nsecond: Second done.\n"),
    Row(
      name: "Queue", args: ["steer"], fixture: "zeptos/claude-cell-queue-steer.json",
      stdout: "second: queued\nfirst: Done.\nsecond: cancelled, steered\n"),
    Row(
      name: "Relatives", fixture: "zeptos/cell-agents-relative.json", mode: "script",
      stdout: "Waiting.\nHeard.\nagent 0 to agent 2: up 2 down 0\n"
        + "agent 1 to agent 2: up 1 down 0\nagent 2 to agent 2: up 0 down 0\n"),
    Row(
      name: "Resume", fixture: "zeptos/crash-sleep.json",
      stdout: "stopped during job\nBash failed: The host crashed while this tool call ran, so "
        + "its outcome is unknown. Check what it did before you run it again.\n"
        + "job completed: Done.\n"),
    Row(
      name: "Cost", fixture: "anthropic/hello.json",
      stdout: "Hello from zeptos.\n$0.000216\n"),
    Row(
      name: "Retries", fixture: "anthropic/server-error.json",
      stdout: "http_server: attempt 2 of 11 in 585 ms\nHello from zeptos.\n"),
    Row(
      name: "SQLiteStore", args: [":memory:"], fixture: "anthropic/two-turns.json",
      stdout: "Hello from zeptos.\nlogged: 6\nHello again.\n"),
    Row(
      name: "YieldSession", fixture: "zeptos/cell-bash-slow.json",
      stdout: "yielded with job running\njob completed: Done.\n"),
  ]

  @Test(.timeLimit(.minutes(1)), arguments: rows)
  func printsWhatTheTypeScriptTwinPrints(_ row: Row) async throws {
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    let mock = try Scenario.Mock(fixture: row.fixture, mode: row.mode, record: nil, zeptosSim: row.zeptosSim)
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/\(row.name)")
    // The Postgres server the Store suite uses. Without one the example fails to connect.
    let postgres = ProcessInfo.processInfo.environment["ZEPTOS_POSTGRES_URL"] ?? "postgres://unset"
    process.arguments = row.args.map { $0 == "$ZEPTOS_POSTGRES_URL" ? postgres : $0 }
    process.currentDirectoryURL = work
    // Seed 0 pins each retry's jitter, so a printed wait holds.
    process.environment = [
      "ANTHROPIC_API_KEY": "test-key", "GEMINI_API_KEY": "test-key", "HOME": work.path,
      "OPENAI_API_KEY": "sk-example",
      "PATH": Scenario.root.path + "/zig-out/bin:/usr/bin:/bin", "ZEPTOS_RETRY_SEED": "0",
      row.env.0: mock.url + row.env.1,
    ]
    if row.openai { process.environment?["OPENAI_BASE_URL"] = mock.url + "/v1" }
    let stdout = Pipe()
    process.standardOutput = stdout
    let errors = work.appendingPathComponent("stderr")
    fm.createFile(atPath: errors.path, contents: nil)
    process.standardError = try FileHandle(forWritingTo: errors)
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == row.stdout)
    let stderr = try String(contentsOf: errors, encoding: .utf8)
    #expect(stderr == "")
    #expect(mock.refused.isEmpty)
  }

  /// The same lines `bindings/ts/examples/hand-listen.ts` prints.
  @Test(.timeLimit(.minutes(1)))
  func handListenRunsTheCallOnTheHand() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/codex-exec-echo.json", mode: "replay", record: nil)
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/HandListen")
    process.currentDirectoryURL = FileManager.default.temporaryDirectory
    process.environment = [
      "OPENAI_API_KEY": "sk-test", "OPENAI_BASE_URL": mock.url, "PATH": "/usr/bin:/bin",
    ]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "exec_command completed\nDone.\n")
    #expect(mock.refused.isEmpty)
  }

  /// The same lines `bindings/ts/examples/voice.ts` prints.
  @Test(.timeLimit(.minutes(1)))
  func liveVoiceSpeaksTheAnswer() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/voice-hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let output = try await voiceExample(
      "LiveVoice", ["OPENAI_API_KEY": "sk-test", "OPENAI_BASE_URL": "\(mock.url)/v1"], mock)
    #expect(
      output
        == "delegated: ping\nspoken under item_1: Hello from zeptos.\nended: close_requested\n")
    #expect(mock.refused.isEmpty)
  }

  /// Runs voice example `name` with the agent on `mock`, and returns what it printed.
  func voiceExample(
    _ name: String, _ environment: [String: String], _ mock: Scenario.Mock
  ) async throws -> String {
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/\(name)")
    process.environment =
      ["ANTHROPIC_API_KEY": "test-key", "ANTHROPIC_BASE_URL": mock.url].merging(environment) { $1 }
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    return String(decoding: output, as: UTF8.self)
  }

  @Test(.timeLimit(.minutes(1)))
  func mcpPrintsTheServersResult() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/mcp-echo.json", mode: "replay", record: nil)
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/McpServers")
    process.arguments = [
      "Echo hi", Scenario.root.appendingPathComponent("zig-out/bin/zeptos-mock").path, "mcp",
      Scenario.root.appendingPathComponent("tests/fixtures/mcp/everything-stdio.json").path,
    ]
    process.environment = ["ANTHROPIC_API_KEY": "test-key", "ANTHROPIC_BASE_URL": mock.url]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(
      String(decoding: output, as: UTF8.self)
        == "mcp__everything__echo: [{\"type\":\"text\",\"text\":\"Echo: hi\"}]\nDone.\n")
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func pingPrintsTheAnswer() async throws {
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "replay", record: "/tmp/zeptos-examples-swift")
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent("bindings/swift/.build/debug/Ping")
    process.environment = ["ANTHROPIC_API_KEY": "test-key", "ANTHROPIC_BASE_URL": mock.url]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "Hello from zeptos.\n")
    #expect(mock.refused.isEmpty)
  }

  /// The same lines `bindings/ts/examples/shared.ts` prints, on `zeptos serve`.
  @Test(.timeLimit(.minutes(1)))
  func sharedShowsOneSessionOnTwoDevices() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let server = try SharedSessions.Server(provider: mock.url)
    defer { server.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/Shared")
    process.environment = ["ZEPTOS_SERVE_TOKEN": "t", "ZEPTOS_SERVE_URL": server.url]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(
      String(decoding: output, as: UTF8.self)
        == "phone: pending, 1 unconfirmed\nlaptop: ana: ping\nlaptop: Hello from zeptos.\n"
        + "phone: 0 unconfirmed\n")
    #expect(mock.refused.isEmpty)
  }

  /// The same document `bindings/ts/examples/trajectory.ts` and `examples/trajectory.zig` print.
  @Test(.timeLimit(.minutes(1)))
  func trajectoryPrintsTheDocument() async throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }
    let mock = try Scenario.Mock(fixture: "zeptos/bash-parallel.json", mode: "replay", record: nil)
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/SessionTrajectory")
    process.currentDirectoryURL = base
    process.environment = [
      "ANTHROPIC_API_KEY": "test-key", "ANTHROPIC_BASE_URL": mock.url, "PATH": "/usr/bin:/bin",
    ]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    let expected =
      #"{"schema_version":"ATIF-v1.8","session_id":"main","agent":{"name":"zeptos","#
      + #""version":"1.0.0","model_name":"claude-opus-5-5"},"steps":[{"step_id":1,"#
      + #""source":"user","message":"Run both checks"},{"step_id":2,"source":"agent","#
      + #""model_name":"claude-opus-5-5","message":"","#
      + #""tool_calls":[{"tool_call_id":"toolu_01One","function_name":"Bash","#
      + #""arguments":{"command":"sleep 0.5; echo one","description":"Sleep one"}},"#
      + #"{"tool_call_id":"toolu_02Two","function_name":"Bash","#
      + #""arguments":{"command":"sleep 0.5; echo two","description":"Sleep two"}}],"#
      + #""observation":{"results":[{"source_call_id":"toolu_01One","content":"one","#
      + #""extra":{"status":"completed"}},{"source_call_id":"toolu_02Two","content":"two","#
      + #""extra":{"status":"completed"}}]}},{"step_id":3,"source":"agent","#
      + #""model_name":"claude-opus-5-5","message":"Done."}],"#
      + #""final_metrics":{"total_prompt_tokens":60,"total_completion_tokens":43,"#
      + #""total_steps":3}}"# + "\n"
    #expect(String(decoding: output, as: UTF8.self) == expected)
    #expect(mock.refused.isEmpty)
  }

  /// A login past its deadline, which `Login` refreshes at the issuer before the request.
  @Test(.timeLimit(.minutes(1)))
  func planRefreshesTheLogin() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(
      at: home.appendingPathComponent(".zeptos"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    try (#"{"version":1,"access_token":"access-1","refresh_token":"refresh-1","#
      + #""expires_at_ms":0,"account_id":null}"#).write(
        to: home.appendingPathComponent(".zeptos/claude.json"), atomically: true, encoding: .utf8)
    let mock = try Scenario.Mock(
      fixture: "anthropic/hello.json", mode: "script", record: nil, issuer: true)
    defer { mock.close() }
    let process = Process()
    process.executableURL = Scenario.root.appendingPathComponent("bindings/swift/.build/debug/Plan")
    process.currentDirectoryURL = home
    process.environment = [
      "ANTHROPIC_BASE_URL": mock.url, "HOME": home.path, "PATH": "/usr/bin:/bin",
      "ZEPTOS_CLAUDE_ISSUER_URL": mock.url,
    ]
    let stdout = Pipe()
    process.standardOutput = stdout
    try process.run()
    let output = try await HandServers.finish(process, stdout)
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "Hello from zeptos.\n")
    #expect(mock.refused.isEmpty)
  }
}
