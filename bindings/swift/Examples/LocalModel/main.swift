// A session on a local model through zeptos-sim, which forwards each model call to Ollama, as
// `bindings/ts/examples/local.ts` does. `ZEPTOS_SIM_URL` points it at another zeptos-sim.
import Foundation
import Zeptos

// The forwarder runs first:
// `zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --port 7373`.
let zeptosSim = ProcessInfo.processInfo.environment["ZEPTOS_SIM_URL"] ?? "http://localhost:7373"
let client = try await Client.create(.init(providers: [anthropic(.init(baseUrl: zeptosSim))]))

let session = try await client.session.create()

// One recorded exchange in `zeptos-mock`'s fixture format: a rate limit with a 100 ms retry delay.
let error = try JSONSerialization.data(withJSONObject: [
  "error": ["message": "queued by zeptos-sim", "type": "rate_limit_error"], "type": "error",
])
let fault: [[String: Any]] = [
  [
    "request": ["method": "POST", "path": "/v1/messages"],
    "response": [
      "body": String(decoding: error, as: UTF8.self),
      "headers": ["content-type": "application/json", "retry-after-ms": "100"],
      "status": 429,
    ],
  ]
]
var queue = URLRequest(url: URL(string: "\(zeptosSim)/zeptos-sim/queue")!)
queue.httpMethod = "POST"
queue.setValue("application/json", forHTTPHeaderField: "content-type")
queue.httpBody = try JSONSerialization.data(withJSONObject: fault)
let (_, response) = try await URLSession.shared.data(for: queue)
let status = (response as? HTTPURLResponse)?.statusCode ?? 0
guard (200..<300).contains(status) else {
  FileHandle.standardError.write(Data("zeptos-sim answered \(status) to the queued fault.\n".utf8))
  exit(1)
}

let request = try await session.send(.init(prompt: "ping"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .modelAttemptRetrying(retry) = event.payload {
    print("\(retry.errorClass): attempt \(retry.nextAttempt) of \(retry.maxAttempts)")
  }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "nil")

await client.dispose()
