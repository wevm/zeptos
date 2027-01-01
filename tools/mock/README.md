# zeptos-mock replays recorded provider exchanges and checks every request against the provider contract

`zeptos-mock` is a zero-dependency Zig 0.17.1 HTTP server that stands in for model providers in tests and benchmarks. Its contract rules are in `contract.zig`.

```sh
# zig-out/bin/zeptos-mock and zig-out/bin/zeptos-sim, then the mock's tests, which build it as zeptos-sim
zig build
zig build test
zeptos-mock replay <fixture.json> [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient] [--restarts]
zeptos-mock script <script.json>  [--port N] [--record DIR] [--issuer] [--jitter SEED] [--timing] [--lenient] [--restarts]
zeptos-mock mcp <tests/fixtures/mcp/NAME.json> [--port N] [--record DIR] [--lenient]
zig test tools/mock/contract.zig   # run from the repository root, the tests read tests/oracle
zig test tools/mock/shim.zig
zig test tools/mock/exchange.zig  # from the repository root, the tests read tests/fixtures
```

`exchange.zig` holds the fault model: it loads a fixture and picks the exchange that answers a request by its number and body (`Script.answer`, `pick`). The module is pure, with no `std.Io`, so the simulations in `bindings/zig/sim` can share it.

The same source builds `zeptos-sim`, the local model provider that the last section describes. The build option `sim` adds its forward mode and its queue, and `zeptos-mock` builds without them.

## A harness reads one line for the port and closes stdin to stop the server

- Once listening, `zeptos-mock` prints exactly one line to stdout, `{"port":N}`, and writes nothing else there. Diagnostics go to stderr, one line per refused request.
- It binds `127.0.0.1` only. The default port is 0, which picks an ephemeral port.
- It exits with status 0 when stdin reaches end of file. Keep stdin a pipe the harness holds open. A shell that starts a background job with stdin from `/dev/null` makes the server exit at once, so in a script use `sleep 600 | zeptos-mock ...` or a fifo.
- SIGTERM keeps its default action and ends the process. The server writes each record file before it sends the response, so a kill loses nothing recorded.
- Usage errors, an unreadable or invalid fixture, and a port that the server cannot bind exit with status 2 and a message on stderr.

## Replay answers the Nth request with the Nth exchange and refuses anything else

A fixture is a JSON array of `{request: {method, path, body}, response: {status, headers, body}}`, as in `tests/fixtures`. `zeptos-mock` ignores `request.body`, as `Replay.ts` does.

- The method must equal the recorded one. The path matches after dropping any query string, either exactly or when one path is a suffix of the other starting at a `/`. So a client with base URL `http://127.0.0.1:P` may send `/messages` or `/v1/messages` for a recorded `/v1/messages`, but `/v1/messages/count_tokens` does not match it.
- `zeptos-mock` answers a request that breaks a contract rule with 400, and the request does not use up an exchange, as in `Replay.ts`.
- A request that does not match, or comes after the last exchange, uses up its exchange. `zeptos-mock` answers it 500 with `{"error":{"message":"<METHOD> <path>: <reason>","type":"zeptos_mock_mismatch"},"type":"error"}`. The reasons are the `Replay.ts` texts `exchange N recorded <METHOD> <path>` and `no recorded exchange for request N`. A 500 differs from `Replay.ts`, which answers 400, because the brief asked for 500.
- The response is the recorded status, the recorded headers, and the body byte for byte with a `content-length`. SSE bodies are complete strings in the fixtures, so they arrive in one write.

## Script mode answers every provider POST with the next exchange, wrapping around

`zeptos-mock script` uses the same file format but checks neither order nor path. Every POST whose path ends in `/messages`, `/chat/completions`, or `/responses` takes the next exchange, and after the last it starts again at the first. `zeptos-mock` answers any other request 404 with a `zeptos_mock_mismatch` body.

Contract rules still apply. Benchmarks use this for long runs.

An exchange in a script may carry `"when"`, a substring the raw request body must hold, and `"unless"`, one it must not hold. When any exchange has either, each request takes the first unused exchange whose fields it meets, in file order. `zeptos-mock` answers a request that meets none 500 with `no unused script exchange routes this request`.

Sessions that run at once, such as an agent tree's, send their requests in no fixed order. So the body picks the answer instead of the arrival order.

An exchange with `"repeat": true` stays unused after it answers, so it answers every request it routes. A tree of agents that send alike, such as the bench tree (`bench --tree-agents`), needs one exchange per kind of request instead of one per agent.

## MCP mode replays the reference server and checks each message against the specification

`zeptos-mock mcp` stands in for an MCP server with a fixture from `tests/fixtures/mcp`, recorded from the reference server (`tests/fixtures/mcp/README.md`). `mcp.zig` holds the rules as a pure module.

Over stdio, zeptos-mock speaks newline-delimited JSON-RPC on stdin and stdout, prints no port line, and exits when stdin closes. Over HTTP, it serves Streamable HTTP at `POST /mcp` and prints the port line as the other modes do. The fixture's transport picks which.

- **Answers.** A message matches the exchange with its era and method, and for `tools/call` its tool name and arguments. Order and repeats do not matter. The answer carries the recorded notifications and response with the request's id, and over HTTP the recorded status and content type.
- **Eras.** `server/discover` opens the 2026-07-28 era and `initialize` the 2025 era. Over stdio the process keeps the era of the first discovery that succeeded or the first `initialize`. Over HTTP a legacy `initialize` returns `Mcp-Session-Id: zeptos-mock-session-N`.
- **Rules.** Every message is JSON-RPC 2.0 and carries an id unless the message is a notification. A modern request carries `_meta` with the protocol version, client info, and capabilities. Over stdio a legacy client sends `notifications/initialized` before other requests, and neither era opens twice.
- **HTTP rules.** A POST accepts both JSON and event streams and sends JSON. A modern request sends `MCP-Protocol-Version: 2026-07-28`, `Mcp-Method`, and `Mcp-Name` for a call. It also sends `Mcp-Param-<Name>` for each argument whose schema property names `x-mcp-header`, and zeptos-mock decodes the `=?base64?…?=` form. A legacy request names its session and the negotiated version.
- **Refusals.** zeptos-mock answers a message that breaks a rule with JSON-RPC error `-32600` (HTTP 400). A message that no exchange answers receives `-32603` (HTTP 500) with `no recorded exchange for <era> <method> [tool]`. Both messages start with `zeptos-mock:`, and `--lenient` answers a broken message anyway. A GET or DELETE receives 405, since the server opens no stream and ends no session.
- **Faults.** An exchange of a hand-written fixture can hold `raw`, which zeptos-mock sends byte for byte in place of a response. `{id}` in it becomes the request's id and `{previous}` the id before it. `{cancelled}` becomes the ids of the calls that `notifications/cancelled` named so far. That notice must name a request the server read, once, and zeptos-mock refuses it from a 2026-07-28 client over HTTP, which closes the response instead. `forget` makes a 2025 server over HTTP forget the session of the first requests that match, that often. It answers 404 to every request that names a forgotten session. `delay_ms` holds the answer back, and `exit` ends a stdio server after it. With `repeat` and `every_ms`, `raw` goes out that often, that long apart.
- **Records.** With `--record DIR` zeptos-mock writes each message as `req-<n>.json`, as in the other modes. Over stdio its method is `MESSAGE` and its path `stdio`.

## zeptos-mock refuses a WebSocket upgrade with 426 and decodes a zstd body before the contract

A Responses client may first ask for a WebSocket, then fall back to HTTPS after a 426. zeptos-mock serves no WebSocket. It answers a request with `upgrade: websocket` with 426, records and logs the refusal, and does not use up an exchange.

zeptos-mock first decodes a body with `content-encoding: zstd`, as zeptos sends to ChatGPT. The contract rules and the record read the decoded body. zeptos-mock answers a body that does not decode with 400.

## A jitter seed delays and splits every answer

With `--jitter SEED`, or `ZEPTOS_MOCK_JITTER=SEED` in the environment of whatever starts zeptos-mock, each answer waits up to 30 ms before its head. Its body goes out with a `content-length` in pieces of 1 to 64 bytes, with up to 4 ms between them.

The draws depend on the seed and the request's number only, so one seed yields the same timing for the same arrival order. A suite looped over seeds meets replies at other split points, and concurrent sessions meet them in other orders. A seed that fails replays its timing:

```sh
# Loop one suite over 20 seeds, and stop at the first that fails.
for s in $(seq 1 20); do ZEPTOS_MOCK_JITTER=$s zig build replay || { echo "seed $s"; break; }; done
```

Failure fixtures (`stall`, `cut`, `ping_ms`, `hold`) and refusals are not jittered.

## A restarted client reads the replies it had

With `--restarts`, `POST /zeptos-mock/restart` says that the client died and starts again from its store. zeptos-mock then answers each request that the client sends again with the exchange that answered it before, and the script moves on with the first new request. It compares bodies without their UUIDs, their dates, and Codex's `turn_id`, which name a process or its day, or count its turns. The crash sweep (`tests/scenarios/sweep.zig`) stops sessions this way at every append.

## Failure fixtures keep the meaning their fields have in Replay.ts

| Field or fixture | What zeptos-mock does |
| --- | --- |
| `stall: N` (`stall.json`) | Sends the status, the headers, `transfer-encoding: chunked`, and the first N body bytes as one chunk, then sends nothing more and holds the connection until the client closes it. This is what Node does for `write` without `end`. |
| `cut: N` (`cut.json`) | Sends the same head and first N bytes as one chunk, then closes the connection without the last chunk, so the client reads a truncated stream. |
| `ping_ms: N` | Sends the same head, then the first `stall` bytes if set, then an SSE `ping` event every N ms and nothing else until the client closes. It is a stream that never stalls and never ends, which only an attempt deadline stops. |
| `hold: true` | Sends nothing and holds the connection until the client closes it. |
| `unread: true` | In replay mode, reads the request's head, leaves its body unread, and sends nothing. The record of the request appears at once, with an empty body. A body larger than the socket's buffers never leaves the client whole. |
| `delay_ms: N` | Waits N ms before it answers, in any mode. An agent script uses it to order one session's answer after another's turn ends, since a fixture's bytes cannot. |
| `after: N` | In a routed script, waits until exchange N has sent its whole answer, then `delay_ms`. A slow request then moves both answers and keeps their order. The wait ends after 10 s with a line on stderr, so a run that never asks for exchange N still ends. |
| non-200 status (`rate-limit.json` 429, `server-error.json` 500) | Sent as recorded with its headers and JSON body. The next request takes the next exchange, which models the retry. |
| `socket` exchanges (`openai/*.json`, including `drop.json`) | zeptos-mock serves no WebSockets. Such an exchange loads, but zeptos-mock answers a request that reaches it with 500 `exchange N recorded a socket, which zeptos-mock does not serve`. So `drop` has no implementation. |

## The record directory holds one JSON file per request

With `--record DIR`, zeptos-mock writes every request, including refused ones, to `DIR/req-<n>.json` before it answers, numbered from 0 in arrival order:

```json
{"body": "<raw body string>", "headers": {...}, "method": "POST", "mismatch": "...", "ms": 710, "path": "/messages", "violations": ["..."]}
```

- `body` is the raw body text, not parsed. `mismatch` and `violations` appear only when set.
- `ms` is the time from listening to the request head, in milliseconds on the monotonic clock. The difference between two records is the client's wait between requests, as zeptos's recorded retry goldens in `tests/golden` use it.
- zeptos-mock lowercases header names. A repeated header joins its values with `, `. zeptos-mock replaces the values of `authorization`, `x-api-key`, `cookie`, and `proxy-authorization` with `<redacted>`.
- The record keeps all received headers, including `host`, `content-length`, and `user-agent`. A test comparing with an oracle golden picks the headers it cares about.

## Timing stamps each request and answer on the client's clock

With `--timing`, each record adds `at_us`, the request head's arrival on the monotonic clock in microseconds (`CLOCK_MONOTONIC` on Linux). Each answered request also writes `res-<n>.json` with `body_us`, `first_us`, and `last_us`. They mark when the server finished reading the request's body, when its answer's first byte went to the socket, and when the server flushed its last byte. The span from `body_us` to `first_us` is the mock's own work: the contract check, the route, and the record.

A process on the same host reads the same clock, so `zig build metrics` subtracts these from its own spawn and exit times with no offset. Stall, cut, and hold answers write no `res-<n>.json`.

With `--lenient`, zeptos-mock records a request that breaks a contract rule with its `violations` and answers it as if it broke none. Harnesses the rules were not written for, such as Claude Code, still run, and `zig build metrics` reports what they broke.

## The contract rules come from Contract.ts with identical texts

`contract.zig` is pure (no `std.Io`, no clock) and exposes `check(gpa, method, path, headers, body)`, which returns the rule texts a request breaks. The server runs it on every request. Ported: `json` (content type), `messages` (Anthropic Messages, every rule), `completions` (Chat Completions), and `responses` (Responses over HTTP). Differences:

1. A Messages request is any POST whose path ends in `/messages`. Contract.ts requires `/v1/messages`, but a client with a bare base URL sends `/messages`, and those requests would otherwise skip every rule.
2. An empty or unparseable body breaks the extra rule `body is not JSON`. Contract.ts throws there.
3. zeptos-mock skips the `WS` branch for Responses socket messages, since it serves no sockets.
4. zeptos-mock approximates JavaScript coercion of values with the wrong type (`String()` of a float, `<` between two strings). SDK-built requests never reach these corners.

## Bounds keep memory fixed per connection

- Request head: 64 KiB, the size of the connection's read buffer. A longer head receives 431 and the connection closes.
- Request body: 8 MiB. A declared or streamed body over that receives 413 with `connection: close`.
- Fixture file: 64 MiB.
- Connections: up to 16 at once. Each runs on its own thread from `std.Io` with a slot of buffers allocated at startup (64 KiB read, 64 KiB write, 16 KiB transfer). When all 16 are busy, `accept` waits for one to close.
- Concurrency: HTTP clients keep idle pooled connections open, so the server needs concurrency. A client may open one and send its request on another, which deadlocks a server that serves one connection at a time.
- Per request: one arena per slot holds the head copy, the body, the parsed JSON, and the rule texts. The server resets it before each request, and it keeps at most 1 MiB between requests.
- Keep-alive works: a connection serves requests until the client closes it, except after a 413, 431, `stall`, `cut`, or `hold`, which end it.

## The issuer rotates both tokens on every redemption

With `--issuer`, zeptos-mock also stands in for a subscription login's OAuth issuer, as `specs/013-login/tla/Login.tla` models one. Generation N holds the tokens `access-N` and `refresh-N`, starting at 1.

- `POST /v1/oauth/token` with `{"grant_type":"refresh_token","refresh_token":"refresh-N"}` for the newest N answers `{"access_token":"access-N+1","refresh_token":"refresh-N+1","expires_in":3600,"token_type":"Bearer","scope":"user:profile user:inference user:sessions:claude_code"}` and moves to the next generation. Any other refresh token receives 400 `{"error":"invalid_grant",...}`, since the issuer refuses a reused token.
- `GET /oauth/authorize` with `response_type=code`, `code_challenge_method=S256`, a 43-byte `code_challenge`, a `redirect_uri`, and a `state` remembers the challenge and the redirect and answers 302 to `<redirect_uri>?code=code-K&state=<state>`, where K numbers the request. Otherwise it answers 400.
- `POST /v1/oauth/token` with `{"grant_type":"authorization_code",...}` redeems that code once. The `code` and `redirect_uri` must be the pending sign-in's, and the unpadded base64url SHA-256 of `code_verifier` must equal its challenge. It answers the next generation's tokens and moves to it, or 400 `invalid_grant`.
- The same grant as a form body, the ChatGPT code exchange, passes the same checks. Its answer adds an `id_token` whose unsigned JWT payload names the account `acct-1` under `https://api.openai.com/auth`. The issuer refuses a form body with another grant.
- `POST /v1/oauth/token/revoke` with `{"token":"refresh-N"}` for the newest N ends generation N, so none of its tokens works again. It answers 200 `{}` for any token, as RFC 7009 does, and records any other token with a `mismatch`.
- A provider POST must carry `authorization: Bearer access-N` for the newest N. Otherwise zeptos-mock answers it 401 with an `authentication_error` body, and the request uses up no exchange.
- zeptos-mock records token requests and refused provider requests like any other, with a `mismatch` that names the refusal. So the record directory is one ordered log of redemptions and requests.

## zeptos-sim forwards to a local model server and queues scripted replies and faults

`zeptos-sim forward <base-url>` answers every provider POST with a local model server's answer, streamed back as it arrives. With it, `zeptos`, the TypeScript package, and a UI run real sessions without a paid key.

Ollama 0.40.16 serves `/v1/messages` and `/v1/responses` itself, and `shim.zig` rewrites what it refuses. `zeptos-mock` stays the strict stand-in for tests, and `zeptos-sim` is the same server with forward mode and the queue added.

```sh
# Ollama with a context long enough for the harness prompts, then zeptos-sim in front of it
OLLAMA_CONTEXT_LENGTH=32768 ollama serve &
sleep 3000 | ./zig-out/bin/zeptos-sim forward http://127.0.0.1:11434 --model qwen3:1.7b --record /tmp/zeptos-sim &
ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:N ZEPTOS_ANTHROPIC_API_KEY=local ./zig-out/bin/zeptos exec ping
ZEPTOS_OPENAI_BASE_URL=http://127.0.0.1:N/v1 ZEPTOS_OPENAI_API_KEY=local ./zig-out/bin/zeptos exec --harness codex -m gpt-6.1-sol ping
```

- **Paths.** A provider path goes to `<base-url>/v1` with its suffix and query, so the ChatGPT lane's `/responses` and a bare `/messages` reach `/v1/responses` and `/v1/messages`.
- **Bodies.** A known Codex model sends its tools in an `additional_tools` input item and its effort in a `configuration_update` item. Ollama answers such a body 400. The shim moves the tools to the top-level `tools`, unwrapping each namespace, and drops both items. Any other body goes byte for byte.
- **Model.** `--model NAME` replaces every body's `model`, so one local model serves every model id.
- **Headers.** The upstream receives the client's headers, such as `anthropic-version` and `anthropic-beta`, without credentials, hop-by-hop headers, or the zstd encoding, since the body goes decoded. A local server needs no key, so zeptos-sim sends none.
- **Contract.** zeptos-sim checks every request against the contract rules before it forwards it, so a request a provider would refuse fails locally too.
- **Failures.** zeptos-sim answers an unreachable or failed upstream with 502 and an `api_error` body. When the upstream cuts a stream, zeptos-sim cuts it for the client too.
- **Record.** With `--record DIR`, forward mode also writes `DIR/fixture.json` after each answer. The file holds every forwarded exchange so far, with its client path, status, content type, and body, in the fixture format. `zeptos-mock replay DIR/fixture.json` then plays the run back for free and the same every time.

The queue scripts a run at any point, in every mode. `POST /zeptos-sim/queue` with a fixture body appends its exchanges. Each provider request takes the first unused queued exchange that routes it (`when`, `unless`, `repeat`) ahead of the mode.

`POST /zeptos-sim/reset` empties the queue, and `GET /zeptos-sim/queue` reads it. Each answers `{"queued":N}`, the queued exchanges that can still answer. zeptos-sim answers a body that does not load with 400 `exchange N is invalid` and queues nothing.

```sh
# A 429 with a retry delay, then a live answer cut after 300 bytes, then live answers again
curl -X POST localhost:N/zeptos-sim/queue -d '[
 {"request":{"method":"POST","path":"/v1/messages"},"response":{"status":429,"headers":{"retry-after-ms":"100"},"body":"{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}"}},
 {"forward":true,"cut":300,"request":{"method":"POST","path":"/v1/messages"}}]'
```

An exchange with `"forward": true` needs no `response`: it forwards, then applies its `cut` or `stall` to the live bytes, and `hold` holds as before. Outside forward mode the server answers it 500 `a forward exchange answers only in zeptos-sim forward mode`.

The queue holds at most 64 MiB of posted bodies until a reset. The server copies a queued exchange into the request's arena when it answers, so a reset during an answer frees nothing it reads.
