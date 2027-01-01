# 014. Providers

**A provider is the server a session's model calls go to.
A session may move between providers, and each one receives only what belongs to it.**

## Motivation

A session outlives the provider it started on. The caller may move it to another vendor to reach
another model, and every reply so far moves with it. Two things in the session must not move.

The first is the **key**. It buys model calls on one vendor's account, so another vendor must never
see it. The second is the **echo**: the reasoning text, the signatures and the opaque details that a
vendor returns with a reply and wants back in the next request. Some vendors refuse a tool round that
lacks them, and others refuse one that holds a stranger's.

Hundreds of vendors speak the same Chat Completions protocol with small differences. No list of
vendors can say which of them wants what, since the list would always trail the vendors. The rule
must follow from the session's own history.

## Design

### Definition

A provider is data: an id, a base URL, the protocols it serves and what is known of its models. The
[catalog](../../bindings/zig/core/catalog.zig) holds one definition for each vendor, imported from a public
list, and an application defines others in the same form.

A model runs on the protocol its definition names for it, or on the provider's own when the model is
unknown. The protocol picks the harness, the path and the header of the key:

| Protocol | Harness | Path after the base URL | Key |
| --- | --- | --- | --- |
| `anthropic-messages` | `claude` | `/v1/messages` | `x-api-key` |
| `openai-responses` | `codex`, or `grok` at xAI | `/responses` | `authorization: Bearer` |
| `openai-chat-completions` | `generic` | `/chat/completions` | `authorization: Bearer` |
| `gemini-interactions` | `gemini` | `/interactions` | `x-goog-api-key` |

A caller may name another harness, and its protocol then picks the endpoint. `codex` and `grok` both
speak Responses, but their requests differ, so a definition names the one its Responses API takes.
xAI's models run on `grok` until the caller names `generic`.

A model the definition does not list still has a route, because vendors add models faster than any
list. Only its context window stays unknown, and the session then compacts when the vendor refuses a
request for its length.

The definition also holds each model's list price. The price goes to the engine with the model, so a
turn's cost adds each call at the price of the model that ran it, also after a restart. A price is a
text that only [`price.blood`](../../src/core/price/price.blood) reads. A provider that a subscription pays
names none, and then a finished turn reports its tokens alone.

### Connection

The host holds the base URL and the key as one value and replaces both at once. The engine writes a
request without either. It holds the pair $(v, m)$ of provider and model that it writes requests for.

The two sides must agree on $v$, so a session changes its provider only while no request runs. The
model may change at any time, since the next request takes it.

```text
   engine                        host
 +-----------------+  path    +--------------------+   address, key of v
 | pair (v, m)     | -------> | connection of v    | ------------------>  vendor v
 | history         |  body    | base URL and key   |
 +-----------------+          +--------------------+
   both change to v' only between requests
```

### Echo

Each reply enters the history with a **tag**, a 64-bit hash of the pair that wrote it. The parts only
that pair may read sit between marks in the stored reply.

A request for the pair $p$ copies those parts from every reply whose tag equals the tag of $p$, with
the values the vendor sent, and leaves them out of the others. The text and the tool calls of every
reply always go out. The journal stores the tag and the parts, so a resumed session decides as the
first one did.

Gemini's Interactions replies follow the same rule. For another provider or model, a request leaves
out each whole thought step, with its summary, and the signature of a tool call. The pair that wrote
them reads every step unchanged.

A turn that a crash cut during a tool call may resume on another model. The first model's call is then
in the current turn, and it goes out without its signature.

**No live call has checked what Google does with such a request.** Its
[thinking page](https://ai.google.dev/gemini-api/docs/thinking) says that thought steps must always go
back, also after a switch of models, and does not say what follows without them. Its page for the
older API says that [earlier turns are not
checked](https://ai.google.dev/gemini-api/docs/generate-content/thought-signatures), and that a call
in the current turn without its signature fails with a 400. So Google may refuse the resumed turn. The
journal keeps every signature, so the model that wrote them can still read them.

No vendor needs a flag. A vendor that returns nothing beyond text gets nothing back. The reducer
knows the places where vendors put reasoning and signatures, and it drops a field it does not know.

### Cut replies

A stream may close at any byte. The arguments of a tool call can parse as JSON long before the vendor
meant them to end, so a parser cannot tell a whole call from a part of one.

A reply is **complete** once the vendor sent a finish reason. Only then do its tool calls run. A
stream that closes earlier, or that sends `[DONE]` first, ends the turn with an error, and none of its
calls run. A missing `[DONE]` after the finish reason changes nothing.

## Laws and invariants

`V` names the laws of a **vendor's** share. All four are state invariants.

- **V1. A key goes only to the base URL of the provider it was given for.** Inv `KeyToItsVendor`. Mutation `spec:key_of_the_first`, `code:key_of_another`. Test `replay:zeptos login groq saves the key a turn sends`.
- **V2. A reply's echo goes only to the provider and model that wrote the reply.** Inv `EchoToItsWriter`. Mutation `spec:echo_to_all`, `code:echo_to_all`, `code:echo_to_all_after_a_cut`, `code:echo_by_model`. Test `scenario:generic-reasoning`, `scenario:gemini-switch`, `scenario:gemini-cut-switch`.
- **V3. A request holds the echo of each earlier reply that its provider and model wrote.** Inv `EchoReturns`. Mutation `spec:echo_dropped_on_resume`, `code:echo_dropped`. Test `scenario:generic-reasoning`.
- **V4. A tool call runs only from a complete reply.** Inv `WholeCallsRun`. Mutation `spec:run_a_cut_call`, `code:run_a_cut_call`. Test `scenario:generic-cut-call`.

V2 assumes that two pairs never share a tag. The hash is not a secret, and its 64 bits make a chance
collision between the few pairs of one session negligible.

## Alternatives

**Name each vendor's fields in a table.** The request writer would look up where a vendor keeps its
reasoning. The table would need a row and a test for each of 300 vendors, and a new vendor would fail
until somebody added one.

**Send every echo to every vendor.** Most ignore a field they do not know. Those that validate a
signature refuse the whole request, and one vendor's private reasoning would reach another.

**Drop the echo on every request.** Vendors that require it refuse the second call of a tool round,
which is the call an agent makes most.

**Queue a provider switch behind the running turn.** The host would hold two connections and the turn
a claim on the old one. A caller that waits for the turn gets the same result with neither.

## Verification

[Providers.tla](tla/Providers.tla) models one session with two or three vendors that serve the same
two model names. Equal names matter, because a tag of the model alone would pass with distinct ones.

| Config | Bounds | Result |
| --- | --- | --- |
| `providers` | 2 vendors, 2 models, 3 replies | 1,688 states, no violation |
| `providers-wide` | 3 vendors, 2 models, 3 replies | 7,236 states, no violation |

Six planted faults each violate their law. Two of them break V2 besides the direct one: a tag of the
model alone, and a provider switch while a request runs.

The packet has no lab, since its laws span the reducer, the engine and the host rather than one core.
Each planted fault in the code must instead fail the replay case or scenario its law names.

Other checks cover what the model leaves out:

- 139 replies recorded from 21 hosts run through the SDK. The parts it sends back equal the parts
  that the recorded client sent, which each vendor accepted.
- A fuzz test merges random fragments of `reasoning_details` and reads the result with `std.json`.
- One turn runs on each definition and each protocol it serves, and must reach that vendor's URL with
  that vendor's key.

No check shows that a vendor accepts zeptos's requests today. Only a turn there does, and the
[provider list](../../site/src/content/docs/models/provider-list.md) says for each vendor whether one
ever ran.

```sh
# Model-check the chapter and trace its laws.
zig build spec trace -Dpackets=providers -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug against the replay case or scenario its law names.
zig build mutants -Dpackets=providers

# Replay the recorded replies, and search for a detail that merges wrong.
zig build recordings
zig build fuzz -Dfuzz-only=openai_chat,openai_chat_details --fuzz=300K
```

## References

- [Catalog](../../bindings/zig/core/catalog.zig): `Definition`, `Route`
- [Chat Completions echo](../../src/core/protocol/chat/echo.blood): `tag_of`, `Echo`, `push_segment`
- [Retries](../003-retry/README.md), [compaction](../005-compaction/README.md) and [journal](../006-journal/README.md)
- [Model verdicts](tla/check.tsv) and [planted bugs](tla/mutations.json)

jxom approved the four laws on 2026-12-25. A change to a law reopens its model, its code and its
planted bugs.

### Prior art

- [Chat Completions streaming](https://platform.openai.com/docs/api-reference/chat-streaming) defines `finish_reason` and `[DONE]`, which V4 separates.
- [Gemini thought signatures](https://ai.google.dev/gemini-api/docs/thought-signatures) require each signature back in the part it came in, which is why an echo keeps its place and its value.
- [DeepSeek reasoning](https://api-docs.deepseek.com/guides/thinking_mode) is one vendor whose tool rounds need `reasoning_content` back.

### Research

- [Reasoning formats across providers](research/README.md)
