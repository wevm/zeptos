# MCP exchanges recorded from the reference server

`zeptos-mock mcp FIXTURE` replays these files as an MCP server (`tools/mock/README.md`). `zig build record-mcp` writes them with `tools/mcp_record.zig`, which runs each pinned server and sends it the requests in `script.json`. The recorder writes the `everything-*` and `legacy-*` files. The others are written by hand.

| Server | `oracle.lock` row | Package | Eras it answers |
| --- | --- | --- | --- |
| `everything` | `mcp-everything` | `@modelcontextprotocol/server-everything` 2.4.1 | 2026-07-28 and 2025-11-25 |
| `legacy` | `mcp-everything-legacy` | `@modelcontextprotocol/server-everything` 2026.1.26 | 2025-11-25 only |

Both packages come from modelcontextprotocol/servers under the MIT license. The recorder checks each tarball's npm integrity against its pin before it runs the server.

- **`script.json`:** the client name and version, and the ten tool calls each era sends. They cover text, a validation error, an image, structured content, annotations, and resource links. They also cover an embedded resource, the `x-mcp-header` argument of `get-header-params`, and a missing tool.
- **`everything-stdio.json`, `everything-http.json`:** the modern era (`server/discover`, then requests with `_meta`), then the legacy era (`initialize`, `notifications/initialized`, then requests), each on a fresh server process. Over HTTP the modern answers are JSON and the legacy answers are server-sent events.
- **`legacy-stdio.json`, `legacy-http.json`:** the server refuses `server/discover`, with `-32601` on stdio and with HTTP 400 and `-32000` `Server not initialized` over HTTP, then answers the legacy era. These are the refusals a client falls back on.

Each file holds `transport` and `exchanges`. An exchange holds its `era`, the `request` sent, the `response`, the `notifications` the server sent before it, and over HTTP the `status` and `content_type`. The text of `get-resource-reference` names the time the server started, so each recording differs there and nowhere else.

The hand-written files hold what no recorded server does. Their `raw` text goes out byte for byte (`tools/mock/README.md`).

- **`faulty-stdio.json`:** a server that logs to stdout, answers late, twice or without a result, reports an error without a text, and ends during a call. The scenario `mcp-faulty-stdio` replays it.
- **`faulty-http.json`:** a server with a tool whose name is not ASCII, an `x-mcp-header` inside a nested schema, an event stream that never ends, an HTTP 500, and a body cut short. The scenario `mcp-faulty-http` replays it.
- **`flood-stdio.json`, `flood-http.json`:** a server whose `flood` tool writes lines that answer nothing for 5.2 s, and whose `echo` tool answers. The scenarios `mcp-flood-stdio` and `mcp-flood-http` replay them.
- **`endless-stdio.json`, `endless-http.json`:** a server whose `endless` tool writes one message without an end, past the 8 MiB that a client reads. The scenarios `mcp-endless-stdio` and `mcp-endless-http` replay them.
- **`cancelled-stdio.json`, `cancelled-http.json`:** a server whose `hold` tool never answers in time and whose `heard` tool lists the calls that the client gave up. The HTTP one speaks the 2025 era. The scenarios `mcp-cancelled-stdio` and `mcp-cancelled-http` and `bindings/ts/src/plugins/mcp.test.ts` replay them.
- **`forgotten-http.json`:** a 2025-era server that forgets its session at the first call of `once` and at the first two of `twice`. The scenario `mcp-forgotten-http` replays it.
- **`strict-stdio.json`:** a 2025-era server that logs to stdout, ends on `server/discover` instead of refusing it, and sends no instructions. The scenario `mcp-strict-stdio` replays it.
- **`quiet-stdio.json`:** a modern server that sends no `instructions`, which the reference server always sends.
- **`silent-stdio.json`:** a server that never answers a call, for the call deadline and for a server that ignores its close.
- **`config-*.json`:** `.mcp.json` files that `zeptos exec` refuses: a command that does not exist, a header with a line break, and a list of servers.
