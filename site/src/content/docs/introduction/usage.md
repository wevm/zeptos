# Usage

Send a prompt and stream the answer in TypeScript, Zig, Swift or the CLI. These examples read `ANTHROPIC_API_KEY` from the environment.

## TypeScript

A client holds the providers, the store, and the plugins its sessions share. A session is one conversation with an agent:

```ts
// One session on Anthropic, and one request with its answer streamed to stdout.
import { Client } from 'zeptos'
import { anthropic } from 'zeptos/providers'

const client = Client.create({
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
})

const session = await client.session.create()

const request = await session.send({ prompt: 'Explain what a monad is' })
for await (const event of session.events(request))
  if (event.type === 'assistant.delta') process.stdout.write(event.payload.text)

await client.dispose()
```

On Node, Bun, and Deno, the client's default plugins offer the agent Read, Write, Edit, and Bash in the current directory. `zeptos/lite` has the same API without them.

## Zig

The `zeptos` Zig module has the same API. Zig has no event loop, so `session.next` returns each event, and null once the request ends:

```zig
// One session on Anthropic, and one request with its answer streamed to stdout.
const std = @import("std");
const zeptos = @import("zeptos");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    var client: zeptos.Client = try .init(init.gpa, init.io, .{
        .providers = &.{zeptos.providers.anthropic(.{
            .api_key = env.get("ANTHROPIC_API_KEY"),
            .base_url = env.get("ANTHROPIC_BASE_URL") orelse "https://api.anthropic.com",
        })},
        .environ_map = env,
    });
    defer client.deinit();

    const session = try client.session(.{});
    defer session.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;

    _ = try session.send(.{ .prompt = "Explain what a monad is" });
    while (try session.next()) |event| switch (event.payload) {
        .assistant_delta => |delta| {
            try out.writeAll(delta.text);
            try out.flush();
        },
        else => {},
    };
}
```

## Swift

The [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Ping/main.swift) uses the static engine. Only macOS adds a workspace by default. iOS cannot launch Bash or stdio processes. Use HTTP for [MCP](/docs/tools/mcp-servers) and WebSockets for [hands](/docs/tools/remote-hands).

```swift
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// A client on Anthropic, with the key from the environment.
let client = try await Client.create(
  .init(
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

// The answer streams to stdout as each delta arrives.
let request = try await session.send(.init(prompt: "Explain what a monad is"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .assistantDelta(delta) = event.payload {
    FileHandle.standardOutput.write(Data(delta.text.utf8))
  }
}

await client.dispose()
```

Swift hosts can save events, requests, statuses and tree nodes with `Codable`, as in the [structured output example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/StructuredOutput/main.swift). For JSON that needs its original key order, use `JSON.parse` and `text`.

## Command line

`zeptos exec` runs one request in the current directory:

```sh
# The answer on stdout, one line per tool call on stderr
zeptos exec 'Fix the failing test'

# The same request as JSON events, one per line
zeptos exec --json 'Fix the failing test'
```
