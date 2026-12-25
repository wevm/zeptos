// Agents address each other by kinship, and the host reads each one's relation to the deepest,
// as `bindings/ts/examples/relatives.ts` does. `ANTHROPIC_BASE_URL` points it elsewhere.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    plugins: [try workspace(.init(root: "."))],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))
// Two levels, so a worker's parent is an agent that takes messages, not the root.
let session = try await client.session.create(.init(maxDepth: 2, relativeAddressing: true))
await session.on(.request) { request in
  if let ok = request.result?.ok { print(ok.message) }
}

let prompt =
  CommandLine.arguments.dropFirst().first
  ?? "Have a lead start a worker that reports to its parent"
_ = try await session.send(.init(prompt: prompt))
// `settle` returns once no agent runs, so each completion's request has ended.
try await session.settle()

let tree = await session.tree()
let deepest = tree.nodes.first { $0.depth == 2 }?.id ?? 0
for node in tree.nodes {
  let relation = tree.relation(from: deepest, to: node.id)
  let up = relation.map { String($0.up) } ?? "nil"
  let down = relation.map { String($0.down) } ?? "nil"
  print("agent \(node.id) to agent \(deepest): up \(up) down \(down)")
}
await client.dispose()
