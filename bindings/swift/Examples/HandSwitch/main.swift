// Moves a session's turns between two hands, as `bindings/ts/examples/hand-switch.ts` does.
// `OPENAI_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let fm = FileManager.default
// Two directories stand in for separate machines.
let cwd = fm.currentDirectoryPath
let root = fm.temporaryDirectory.appendingPathComponent("zeptos-hands-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
_ = fm.changeCurrentDirectoryPath(root.path)
defer {
  _ = fm.changeCurrentDirectoryPath(cwd)
  try? fm.removeItem(at: root)
}

let client = try await Client.create(
  .init(
    plugins: [
      // Starts with the first tool call, and ends a minute after a turn that used it.
      try hand(
        .init(
          allowedTools: ["exec_command"], command: "zeptos hand --stdio -C cloud", id: "cloud",
          idleMs: 60_000, workspace: fm.currentDirectoryPath + "/cloud")),
      try hand(.init(command: "zeptos hand --stdio -C local", id: "local")),
    ],
    providers: [
      openai(
        .init(
          apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
          baseUrl: environment["OPENAI_BASE_URL"]))
    ]))

try fm.createDirectory(atPath: "cloud", withIntermediateDirectories: false)
try fm.createDirectory(atPath: "local", withIntermediateDirectories: false)
let session = try await client.session.create(
  .init(hand: "cloud", harness: "codex", model: "custom-gpt", orchestration: "direct"))

let prompt = "Run `echo visit >> visits && pwd && cat visits` once."
for hand in [nil, "local", nil] {
  let request = try await session.send(.init(hand: hand, prompt: prompt))
  _ = try await session.wait(requestId: request.requestId)
}

for id in ["cloud", "local"] {
  print("\(id):\n\(try String(contentsOfFile: "\(id)/visits", encoding: .utf8))", terminator: "")
}
await client.dispose()
