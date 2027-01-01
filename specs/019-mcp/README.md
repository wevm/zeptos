# 019. MCP servers

**An MCP client opens a server in the era it speaks and shares it among calls.
A call ends with its own answer or with a reason, whatever the server or the other calls do.**

## Motivation

An MCP server is a program that somebody else wrote. It may write a log into its protocol stream,
answer late, answer twice, ask for something, stop reading or exit. Each of these must cost at most
the call it meets.

The sessions of one client share a server, and a stdio server has one pipe each way. A cancel can
therefore strike while another call waits for the same pipe. What the canceled call leaves in it
must not reach the next one.

## Design

The [client](../../src/mcp) renders and reads messages, and every host runs that one copy.
The [native host](../../bindings/zig/host/mcp.zig) moves the bytes, over a process's pipes or over HTTP.

### Opening

The 2026-07-28 specification calls a server modern when it answers `server/discover`. An older
server expects `initialize` first, and may do anything with a request before it.

```text
             answered                          answered
 discover ------------> list tools, by page ------------> open
    |                        ^
    | refused                | notifications/initialized
    | ended: start again     |
    +---- silent ------> initialize
```

A server that ended on discovery is started once more. A server silent for the probe's deadline
keeps its process, since the request may still wait in its pipe.

### Calls over stdio

A call holds the server from its write to its end, so one call at a time reads the output. It writes
one line, then reads lines until one answers its id.

| The line holds | The call |
| --- | --- |
| The answer to its id | Ends with the answer |
| The answer to another id | Skips it. That call has ended |
| A request of the server | Writes back `-32601` and reads on |
| No JSON-RPC message | Skips it |

A cancel or a deadline can cut a write. If the server may hold part of the line, the next line would
join it, so the host gives the server up and each later call fails at once. A write that stopped
before its first byte leaves the server as it was.

A cancel or a deadline can also stop the `-32601` before its first byte. The server may wait for that
answer and read nothing else. The host therefore takes a request off the output only once its refusal is
written, so the next call reads the request again and refuses it.

### Canceled calls

The caller of a call can give it up, by a cancel or at its deadline. The server has no way to notice
that over stdio, and would finish work that nobody reads. The host therefore sends
`notifications/cancelled` with the call's id, before the next call takes the pipe.

| Server | Hears of it by |
| --- | --- |
| Any era over stdio | The notification |
| 2025 era over HTTP | The notification, in a request of its own |
| 2026-07-28 era over HTTP | The closed response |

A notice must not hold up a cancel. Over stdio it has 100 ms, since a server that reads nothing leaves
no room in its pipe. A pipe takes so short a line whole or not at all, so a dropped notice breaks
nothing. Over HTTP it has two seconds beside the other calls, and the close waits for it.

A server may still answer. The answer names a call that has ended, so the next call skips it.

### Calls over HTTP

Each request has a connection of its own, and calls run side by side. A pooled connection saves a
handshake, but the server may close it while it is idle. A call on it then fails, and the client
cannot tell whether the call ran.

### Forgotten sessions

A 2025 server over HTTP may name a session, and may forget it, for example when it restarts. It then
answers 404 to every request that names it.

```text
 call ---- 404 ----> initialize ---> notifications/initialized ---> the call again ---> answer
                         |                                               |
                         +---- refused: the call fails                   +---- 404: the call fails
```

A 404 means that the server refused the call unread, so a second try cannot run it twice. Calls that
meet the 404 together share one new session. The old name stays until the new session is open, so a
cancel on the way leaves the next call to try again.

### Deadlines

Each request has one deadline, from its start to its answer. It covers the wait for the calls before
it, the write and every line that answers nothing. A useless line therefore cannot keep a call alive.

A tool call has 900 seconds. The CLI reads another time from `ZEPTOS_MCP_CALL_TIMEOUT_MS`, the Zig SDK
from `Mcp.Options.tool_ms`, and TypeScript and Swift from `deadlines.toolMs`. A request that opens a
server has 300 seconds, and discovery over stdio has 60. The client sends a call again only when
the server forgot its session.

### Sizes

A message holds at most 8 MiB. A longer one fails its call, and over stdio each later call too. The
Messages API refuses a tool name of more than 128 bytes. A name holds the server's name and the tool's
own, and the host sends it as it is, so a tool with a longer one fails the session's requests.

### Closing

The host closes the server's stdin and sends SIGTERM. It sends SIGKILL after two seconds. A server
that did not finish its opening ends in the same way.

## Laws and invariants

`M` names the laws of **MCP servers**. M5 is a progress law and the rest are safety laws. M5 assumes
that the client's clock advances and that each step the client can take happens. M9 assumes that the
server reads its input.

- **M1. A call returns the result its server gave that call.** Inv `OwnAnswer`. Mutation `spec:any_answer`, `code:answer_of_another`. Test `sim:mcp`.
- **M2. A server reads each call at most once.** Inv `AtMostOnce`. Mutation `spec:resend`, `code:post_sent_again`. Test `sim:mcp`.
- **M3. A server reads whole messages, never one joined to part of another.** Inv `WholeLines`. Mutation `spec:write_after_part`, `code:line_after_part`. Test `sim:mcp`.
- **M4. A server reads the messages of its opening in the order of its era.** Inv `InOrder`. Mutation `spec:no_notification`, `code:never_initialized`. Test `sim:mcp`.
- **M5. Every opening, call and close ends, and a cancel ends a call at once.** Property `CallsEnd`. Mutation `spec:deadline_per_line`, `code:request_unbounded`. Test `sim:mcp`.
- **M6. No call loses its answer to another, and only a line cut inside gives a server up.** Inv `Usable`. Mutation `spec:give_up_early`, `code:broken_by_cancel`. Test `sim:mcp`.
- **M7. Each request that a server sends during a call gets one refusal.** Inv `Refused`. Mutation `spec:no_refusal`, `code:refusal_unwritten`. Test `sim:mcp`.
- **M8. No server outlives its client.** Inv `NoneLeft`. Mutation `spec:leave_running`, `code:server_left_running`. Test `sim:mcp`.
- **M9. A server hears once of each call it read that the client gave up, and of no other.** Inv `Withdrawn`. Mutation `spec:no_notice`, `code:notice_unsent`. Test `sim:mcp`.

A server that answers 404 for a forgotten session has not read the call, so M2 allows one more try.
M2 holds for the client alone. The model may ask for the same call again once it has read that the
outcome is unknown.

## Alternatives

**Read all output in one task and route answers by id.** Calls could then overlap on one server. The
task needs a queue per call and an owner that outlives every session. A server that keeps its order
gains nothing from it.

**Restart a server that was given up.** The next call would succeed. The server may hold state that
the model relies on, such as an open page or a transaction, and the restart would drop it without a
word.

**Send `initialize` first.** Every old server would open without a probe. A modern server has no such
method, so each would cost the extra round trip and the old era would never end.

**Fail a call at the first line that is no message.** The rule is simpler, and one stray log line of a
dependency would make a server useless. The official SDKs skip such a line.

## Verification

The [model](tla/Mcp.tla) holds one stdio server and two calls in 130,039 states. The server may refuse,
exit or stay silent, and answer now, later, twice or never. Three calls with two useless lines take
2,375,803 states, in the deep row `mcp-wide`.

Twelve planted bugs in the model each violate the law they name. Three more rows require that a late
answer, a second start and a given-up server occur, so no law holds for want of the case.

The [simulation](../../bindings/zig/sim/mcp.zig) runs the native host with seeded servers in virtual time. The
servers run as processes with bounded pipes or listen for HTTP. Bytes arrive in pieces, and each
answer has one of 17 faults. The host cancels some calls midway. The simulation catches all 33
[planted bugs](dst): 29 in the host, 3 in the client and 1 in the HTTP connections.

Ten scenarios hold faulty servers against each host, which must send equal requests:

- faults over [stdio](../../tests/fixtures/mcp/faulty-stdio.json) and [HTTP](../../tests/fixtures/mcp/faulty-http.json)
- useless lines without an answer over [stdio](../../tests/fixtures/mcp/flood-stdio.json) and [HTTP](../../tests/fixtures/mcp/flood-http.json)
- answers without an end over [stdio](../../tests/fixtures/mcp/endless-stdio.json) and [HTTP](../../tests/fixtures/mcp/endless-http.json)
- calls given up over [stdio](../../tests/fixtures/mcp/cancelled-stdio.json) and [HTTP](../../tests/fixtures/mcp/cancelled-http.json)
- [a forgotten session](../../tests/fixtures/mcp/forgotten-http.json) over HTTP
- [an exit on discovery](../../tests/fixtures/mcp/strict-stdio.json)

The gaps are:

- A new session keeps the tools of the old one, so a server that lists others needs a new client.
- The model covers stdio. The simulation alone checks HTTP.
- The model reads and refuses a request in one step. The simulation alone stops a refusal in between.
- A server with a full stdout and a client with a long call can wait for each other until the call's deadline.
- The simulation drives the native host. The TypeScript and Swift hosts run the scenarios.

```sh
# Check the model and its planted bugs, then the laws' links.
zig build spec trace -Dpackets=mcp -Dtla2tools="$TLA2TOOLS_JAR"

# Run faulty servers against the native host, then plant its bugs.
zig build sim -Dsim=mcp
zig build mutate -Dpackets=sim-mcp
```

## References

- [Client](../../src/mcp): messages, headers and names
- [Native host](../../bindings/zig/host/mcp.zig): `open`, `stdioExchange`, `httpExchange` and `stop`
- [TypeScript host](../../bindings/ts/src/internal/Mcp.ts) and [Swift host](../../bindings/swift/Sources/Zeptos/Mcp.swift)
- [Streams](../018-streams/README.md), which split the events of an HTTP answer, and [tool calls](../002-tools/README.md), which order the calls
- Planted bugs in the model ([rows](tla/check.tsv)) and [in the code](dst)

jxom approved M1 to M9 on 2026-12-25. A change to a law reopens its model, its code and its planted
bugs.

### Prior art

- [MCP, stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio) defines one message per line and the end of a server by its stdin, which M3 and M8 follow.
- [MCP, Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#streamable-http) lets a server answer with JSON or events and name a session.
- [JSON-RPC 2.0](https://www.jsonrpc.org/specification) ties an answer to a request by its id, which M1 states, and defines the `-32601` of M7.
- [RFC 9110, section 9.2.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-9.2.2) forbids a client to repeat a request that is not idempotent when it cannot know the outcome, which is M2.

### Research

[Interrupted calls to MCP servers](research/README.md)

[Specs](../README.md)
