// Run a turn and its agents on the local hand. Later turns default to the cloud hand.
import Foundation
import Zeptos

let env = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    plugins: [
      try hand(.init(command: "zeptos hand --stdio -C cloud", id: "cloud")),
      try hand(.init(command: "zeptos hand --stdio -C local", id: "local")),
    ],
    providers: [
      anthropic(.init(
        apiKey: env["ANTHROPIC_API_KEY"].map { .value($0) }, baseUrl: env["ANTHROPIC_BASE_URL"]))
    ]))
let session = try await client.session.create(.init(hand: "cloud", maxDepth: 2))
_ = try await session.send(.init(hand: "local", prompt: "Ask two agents to check the workspace."))
try await session.settle()
for child in await session.child.list() { print(child.prompt, child.status) }
await client.dispose()
