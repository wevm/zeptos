# MCP exchanges recorded from the reference server

`zeptos-mock mcp FIXTURE` replays these files as an MCP server (`tools/mock/README.md`). `zig build record-mcp` writes them with `tools/mcp_record.zig`, which runs each pinned server and sends it the requests in `script.json`. Every file here except `script.json` and `quiet-stdio.json` comes from the recorder.

| Server | `oracle.lock` row | Package | Eras it answers |
| --- | --- | --- | --- |
| `everything` | `mcp-everything` | `@modelcontextprotocol/server-everything` 2.4.1 | 2026-07-28 and 2025-11-25 |
| `legacy` | `mcp-everything-legacy` | `@modelcontextprotocol/server-everything` 2026.1.26 | 2025-11-25 only |

Both packages come from modelcontextprotocol/servers under the MIT license. The recorder checks each tarball's npm integrity against its pin before it runs the server.

- **`script.json`:** the client name and version, and the ten tool calls each era sends. They cover text, a validation error, an image, structured content, annotations, and resource links. They also cover an embedded resource, the `x-mcp-header` argument of `get-header-params`, and a missing tool.
- **`everything-stdio.json`, `everything-http.json`:** the modern era (`server/discover`, then requests with `_meta`), then the legacy era (`initialize`, `notifications/initialized`, then requests), each on a fresh server process. Over HTTP the modern answers are JSON and the legacy answers are server-sent events.
- **`legacy-stdio.json`, `legacy-http.json`:** the server refuses `server/discover`, with `-32601` on stdio and with HTTP 400 and `-32000` `Server not initialized` over HTTP, then answers the legacy era. These are the refusals a client falls back on.

Each file holds `transport` and `exchanges`. An exchange holds its `era`, the `request` sent, the `response`, the `notifications` the server sent before it, and over HTTP the `status` and `content_type`. The text of `get-resource-reference` names the time the server started, so each recording differs there and nowhere else.

- **`quiet-stdio.json`:** written by hand, a modern server that sends no `instructions`, which the reference server always sends.
