// Offers the model the tools of an MCP server after the harness's own, as
// `bindings/ts/examples/mcp.ts` does. The plugin starts the server over its stdin and stdout when
// the session opens and lists its tools, which the model calls as `mcp__everything__<tool>`.
// Usage: `McpServers PROMPT COMMAND [ARG...]`, such as
// `McpServers "Echo hi" npx -y @modelcontextprotocol/server-everything`.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let arguments = Array(CommandLine.arguments.dropFirst())
let prompt = arguments.first ?? "Echo hi"
let command = arguments.count > 1 ? arguments[1] : "npx"
let args = Array(arguments.dropFirst(2))

// The server starts when the session opens, and stops when it closes.
let client = try await Client.create(
  .init(
    plugins: [mcp(.init(servers: [.init(args: args, command: command, name: "everything")]))],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create(.init(orchestration: "direct"))

let request = try await session.send(.init(prompt: prompt))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .toolResult(_, result, _, tool) = event.payload {
    print("\(tool): \(result)")
  }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
