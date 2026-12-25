// A coding agent that answers one prompt, with its tool calls on stderr, as
// `bindings/ts/examples/basic.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let args = Array(CommandLine.arguments.dropFirst())
let (model, prompt) =
  args.first == "-m"
  ? (args.count > 1 ? args[1] : nil, args.count > 2 ? args[2] : nil) : (nil, args.first)
guard let prompt, !prompt.isEmpty else {
  FileHandle.standardError.write(Data("usage: Basic [-m MODEL] PROMPT\n".utf8))
  exit(2)
}

let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

// The fixtures this example runs on have the model call each tool itself.
let session = try await client.session.create(.init(model: model, orchestration: "direct"))

let request = try await session.send(.init(prompt: prompt))
var wrote = false
for try await event in try await session.events(.init(requestId: request.requestId)) {
  switch event.payload {
  case let .assistantDelta(text):
    // Unbuffered, so each piece shows as it arrives, as `process.stdout.write` writes it.
    FileHandle.standardOutput.write(Data(text.text.utf8))
    wrote = true
  case let .toolCall(_, _, _, tool): FileHandle.standardError.write(Data("· \(tool)\n".utf8))
  default: break
  }
}
if wrote { FileHandle.standardOutput.write(Data("\n".utf8)) }

let finished = try await session.wait(requestId: request.requestId)
await client.dispose()
if finished.status != .completed {
  FileHandle.standardError.write(Data("basic: \(finished.result?.error ?? "")\n".utf8))
  exit(1)
}
