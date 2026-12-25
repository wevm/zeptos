// A session stops at a safe point, and the next process continues its request, as
// `bindings/ts/examples/yield.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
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

// Yield on its own a minute before a five-minute time limit.
let first = try await client.session.create(
  .init(deadline: Date().addingTimeInterval(4 * 60), id: "main"))
_ = try await first.send(.init(prompt: "Run the job", requestId: "job"))

// Stop at the next safe point now. The session disposes.
try await first.yield()
let stopped = await first.get(requestId: "job")
print("yielded with job \(stopped?.status.rawValue ?? "nil")")

// The next process creates the session again, and the request goes on.
let second = try await client.session.create(.init(id: "main"))
let job = try await second.wait(requestId: "job")
print("job \(job.status.rawValue): \(job.result?.ok?.message ?? "nil")")

await client.dispose()
