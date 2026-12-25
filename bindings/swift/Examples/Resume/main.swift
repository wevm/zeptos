// After a crash, a session opened with the same id picks its request up, as
// `bindings/ts/examples/resume.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

// The job is a direct Bash call, whose journaled intent the second session resumes.
let first = try await client.session.create(.init(id: "main", orchestration: "direct"))
let job = try await first.send(.init(prompt: "Run the long job", requestId: "job"))

// Stop once the call's intent is in the journal, as a killed process would.
for try await event in try await first.events(.init(requestId: job.requestId)) {
  if case .toolCall = event.payload { break }
}
await first.dispose()

let second = try await client.session.create(.init(id: "main", orchestration: "direct"))
let finished = try await second.wait(requestId: "job")
print("stopped during job")

for try await event in try await second.events(.init(requestId: "job")) {
  if case let .toolResult(_, result, status, tool) = event.payload {
    print("\(tool) \(status): \(result)")
  }
}
print("job \(finished.status.rawValue): \(finished.result?.ok?.message ?? "nil")")

await client.dispose()
