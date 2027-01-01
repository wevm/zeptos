# Interrupted calls to MCP servers

A user may cancel a tool call at any time, and a server may stop answering. The host must then
decide whether the next call can still use the same server.

This paper describes how zeptos makes that decision for servers of the Model Context Protocol
(MCP). It shows that an interrupted call never corrupts a later one, and that a server is given up
only when its input ends inside a message.

## Introduction

An MCP server offers tools to a client. Over the **stdio** transport, the client starts the server
as a process and writes one JSON message per line to its stdin. The server writes its answers to
stdout. Each request has an **id**, and its answer repeats that id.

A write takes time. The pipe between the two processes holds a limited number of bytes, and a write
of a longer line waits until the server reads. A cancel can arrive during that wait:

```text
stdin    {"id":7,"method":"tools/call", ... 60 KB         the cancel arrives here
         {"id":8,"method":"tools/call", ... }\n           the next call

server   reads {"id":7, ... {"id":8, ... } as one line    no valid JSON, both calls lost
```

HTTP has the same problem. A client keeps idle connections for later requests. If a request is cut
off inside its body and the connection stays in use, the server reads the next request as the rest
of that body.

This paper calls a call **interrupted** when it ends before its answer, through a cancel or a
deadline. A server is **given up** when the host refuses all later calls to it.

## Deciding after a cut write

Let $n$ be the length of a call's line and $b$ the number of its bytes that left the host when the
call was interrupted. The host decides by $b$:

| Bytes written | Server | Interrupted call |
| --- | --- | --- |
| $b = 0$ | Usable | Never sent |
| $0 < b < n$ | Given up | Never read whole |
| $b = n$ | Usable | Sent, with an unknown outcome |

**Proposition 1.** A server reads only whole messages, except for at most one part of a message at
the end of its input.

*Proof.* Writes to one server exclude each other, so lines never interleave. If a write ends with
$b = 0$ or $b = n$, the input ends at a line boundary, and the next line starts a new message. If it
ends in between, the host writes nothing more. The part then stays last. ∎

**Proposition 2.** A call that returns a result returns the answer to its own request.

*Proof.* The host never uses an id twice on a server. A call skips each answer that has another id.
The late answer to an interrupted call therefore cannot become the result of a later one. ∎

The first row of the table matters in daily use. A session often cancels a call that still waits for
another call to end. That call has written nothing, so the server stays usable.

The host never sends a call again. When $b = n$, the server may have run the tool, and a second
request could run it twice.

Over HTTP, the server itself never needs to be given up. The host closes the connection of a request
that was cut off, and the next call opens another one.

## Opening servers of both eras

Newer servers answer `server/discover`, and older ones expect `initialize` first. A client cannot
tell them apart before it sends something. An older server that receives an unknown first request
may do one of three things:

- It returns an error. The host then sends `initialize`.
- It exits. The host starts it once more and sends `initialize`.
- It stays silent. After at most 60 s, the host sends `initialize` to the same process.

The host keeps a silent process, since it may only be slow. Proposition 2 covers its late answer.

## Bounding every request

An interrupted call must also end. A bound for each read is not enough, because a server that writes
a useless line before each deadline moves it forever. The bound therefore covers the whole request:

| Request | Server that needs the bound | Bound |
| --- | --- | --- |
| Tool call | Reads nothing, answers nothing or writes useless lines | 900 s, or the configured time |
| Discovery over stdio | Ignores requests before `initialize` | 60 s |
| Other request of the opening | As a tool call | 300 s |
| Exit | Ignores the end of stdin and SIGTERM | 2 s, then SIGKILL |

## Alternatives

**Finish the line in the background.** The host could write the rest of an interrupted line after
the cancel. The server would stay usable, and it would also run a call that the user canceled.

**Restart a server that was given up.** Later calls would work again. The server may hold state,
such as an open page or a transaction, and a restart loses it without telling the model.

**Give up the server on every interruption.** This needs no count of bytes. One canceled call would
then cost every other session its server.

## Limits

**Unknown outcomes.** The host cannot tell whether a server ran a call that was sent whole. It
reports the outcome as unknown, and the model decides what to do.

**Calls that wait.** One call at a time uses a stdio server, and the deadline counts the wait for the
calls before it. A call can thus fail before the host sends it, with the same report as a sent one.

**Notice to the server.** The host sends `notifications/cancelled` for a call it gave up. A server that
reads nothing never learns of it, and one that ignores the notice finishes work nobody waits for.

## Evidence

TLC checks the [model](../tla/Mcp.tla) of one stdio server and two calls over 130,039 states. Both
propositions are invariants there, M3 and M1. The mutation `write_after_part` keeps a server after a
cut line and breaks M3. The mutation `give_up_early` gives up a server too soon and breaks M6.

The [simulation](../../../bindings/zig/sim/mcp.zig) runs the native host against faulty servers. It found
these faults on 2026-12-25, all fixed since:

| Server | Effect before the fix |
| --- | --- |
| Writes a log line to stdout | The call that read the line failed |
| Exits on `server/discover` | The server did not open |
| Never answers `server/discover` | The server did not open |
| Ignores SIGTERM | The host did not exit |
| Stops reading during a large call | The call had no deadline |
| Writes useless lines without end | The call had no deadline |
| Received part of an interrupted line | Later calls failed |

The simulation replaces pipes, processes and the clock. The replay case `mcp-deadline` and five
scenarios run real server processes.

```sh
# Check the model, then run the host against faulty servers.
zig build spec -Dpackets=mcp -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim -Dsim=mcp
```

## References

- [MCP, stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio)
  defines one message per line.
- [JSON-RPC 2.0](https://www.jsonrpc.org/specification) ties an answer to its request by the id.
- [Native host](../../../bindings/zig/host/mcp.zig): `stdioExchange` holds the decision after a cut write.
- [MCP servers](../README.md) states the laws.
