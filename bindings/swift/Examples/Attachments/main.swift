// Sends a PNG or a PDF with a prompt, as `bindings/ts/examples/attachments.ts` does: the model
// reads the file before the text, and `input.accepted` names it by its media type and SHA-256.
// Without a path it sends a 1x1 PNG. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

/// A 1x1 PNG, for a run without a file.
let dot =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

let session = try await client.session.create()

let arguments = CommandLine.arguments
var attachment = Session.Attachment(data: dot, mediaType: "image/png")
if arguments.count > 1 {
  let url = URL(fileURLWithPath: arguments[1])
  attachment = Session.Attachment(
    data: try Data(contentsOf: url).base64EncodedString(),
    mediaType: url.pathExtension == "pdf" ? "application/pdf" : "image/png",
    name: url.lastPathComponent)
}
let request = try await session.send(
  .init(attachments: [attachment], prompt: "What is in this file?"))

for try await event in try await session.events(.init(requestId: request.requestId)) {
  switch event.payload {
  case let .inputAccepted(input):
    for file in input.attachments { print("attached \(file.mediaType) \(file.sha256.prefix(12))") }
  case let .assistantMessage(text): print(text.text)
  default: break
  }
}

await client.dispose()
