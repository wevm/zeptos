// Prints each retry of a failed model call, as `bindings/ts/examples/retries.ts` does.
// `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    // How long an attempt, a tool call, and a permit may take before they fail.
    deadlines: .init(attemptMs: 1_800_000, permitMs: 1_800_000, toolMs: 900_000),
    // The most model calls one turn sends before it fails with the `model_calls` code.
    limits: .init(modelCalls: 500),
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ],
    // A fixed seed repeats each retry's jitter, for a test. Without one each session draws one.
    retrySeed: environment["ZEPTOS_RETRY_SEED"].flatMap { UInt32($0) }))

let session = try await client.session.create()

let request = try await session.send(.init(prompt: "ping"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .modelAttemptRetrying(retry) = event.payload {
    let ms = retry.delayNs / 1_000_000
    let shown = ms == ms.rounded() ? String(Int(ms)) : String(ms)
    let attempt = "attempt \(retry.nextAttempt) of \(retry.maxAttempts)"
    print("\(retry.errorClass): \(attempt) in \(shown) ms")
  }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "nil")

await client.dispose()
