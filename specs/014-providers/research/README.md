# Reasoning formats across providers

A reasoning model returns its reasoning beside its answer, and some providers require it back in the
next request. The Chat Completions protocol defines no field for it, so each provider chose its
own.

This paper describes how zeptos returns reasoning without a table of providers. It shows that
reasoning reaches only the provider and model that wrote it. It also shows that storing a streamed
reply loses none of the reasoning values that zeptos recognizes.

## Introduction

Chat Completions keeps no conversation on the server. Each request carries the whole history: the
user's messages, the model's replies, and the results of its tool calls. A client stores every
reply and sends it again with the next request.

Reasoning complicates this. It may arrive as plain text, as an encrypted block, or with a signature
that the provider checks later. [DeepSeek][deepseek] refuses a request with tools that leaves out
earlier reasoning. [Gemini][gemini] refuses one that leaves out the signature of a current tool
call.

A session may also change its provider or model between two requests. Its history then holds
replies from several models, and one model cannot use what another signed or encrypted. For each
earlier reply, the client must decide whether the next request includes its reasoning.

This paper calls a provider and a model together a **pair**, and the pair that produced a reply its
**writer**. The **echo** of a reply is the reasoning that its writer may want back.

A request should include the echo of a reply exactly when it goes to that reply's writer:

```text
history                      next request to A/m     next request to B/m

reply 1, written by A/m      text and reasoning      text
reply 2, written by B/m      text                    text and reasoning
reply 3, written by A/m      text and reasoning      text
```

## Where providers put reasoning

The [recorded replies](../../../tests/fixtures/providers) come from 21 providers. Fifteen of them
return reasoning or a signature, in one or more of these places:

| Place in the reply | Content | Providers |
| --- | --- | --- |
| `reasoning_content` | Text | Moonshot, Z.ai, and seven others |
| `reasoning` | Text | Cerebras, Groq, OpenRouter, Vercel |
| `reasoning_details` | Objects with text, a summary, encrypted data, or a signature | MiniMax, OpenRouter, Venice, Vercel |
| A member of a tool call | Signature | Google, Venice |
| A part of `content` | Text | Mistral |

The model does not determine the place. The open model gpt-oss-20b returns `reasoning` on Groq and
`reasoning_content` on Cloudflare, since each provider runs its own server.

The provider does not determine it either. Venice serves models of several vendors. It returns only
`reasoning_content` for DeepSeek, adds `reasoning_details` for Claude, and puts a signature on the
tool call for Gemini Flash.

## Returning reasoning to its writer

The reply itself shows where its writer puts reasoning. When a reply ends, the engine stores the
echo under the names it arrived with, next to a tag of the writer. For provider $v$ and model $m$,
the tag is

$$\tau(v, m) = H(\mathrm{len}(v) \mathbin{\Vert} v \mathbin{\Vert} m)$$

where $H$ is the 64-bit FNV-1a hash and $\mathrm{len}(v)$ is the length of the provider's id in
four bytes. The length separates provider `a` with model `bc` from provider `ab` with model `c`.

A request to the pair $p$ includes the text and tool calls of every reply in the history. It
includes a reply's echo only if the stored tag equals $\tau(p)$.

**Proposition 1.** Suppose that no two pairs of a session share a tag. Then a request to $p$
includes the echo of a reply in its history exactly when $p$ wrote that reply.

*Proof.* Let $q$ be the writer of the reply. The pair of a session stays fixed while a request
runs. A new model waits for the next request, and the provider changes only between requests. The
reply therefore carries the tag $\tau(q)$.

The journal stores the tag with the reply, so a resumed session reads the same value. The request
includes the echo exactly when $\tau(q) = \tau(p)$. By assumption, that means $q = p$. ∎

The assumption can fail only if two tags collide. If $H$ behaves as a random function, the
probability for $k$ pairs is at most $k(k-1)/2^{65}$, which is about $2.4 \times 10^{-18}$ for ten
pairs. FNV-1a does not resist deliberate collisions, but the ids come from the application and
never from a reply.

## Storing streamed details

A streamed `reasoning_details` list arrives in fragments, and no field marks where one object ends.
In this example from a recorded reply of Claude on Venice, four fragments form one object. Each
fragment also repeats the object's type, index, and format, which the left side leaves out:

```text
fragments in arrival order                object in the next request

{"text": "I need to find the rate for"}   {"type": "reasoning.text",
{"text": " ZEBRA."}                        "index": 0,
{"text": "\n\n"}                           "format": "anthropic-claude-v1",
{"signature": "EsEC..."}                   "text": "I need ... ZEBRA.\n\n",
                                           "signature": "EsEC..."}
```

The reducer keeps one object open. A fragment continues that object when three conditions hold:

1. Its type and index equal those of the object.
2. It has no id, the object has no id yet, or the two ids are equal.
3. The object lacks each value the fragment carries, or can still extend it.

Any other fragment closes the object and opens the next one. Four members count as values: `text`,
`summary`, `data`, and `signature`. Only a text or a summary can grow, and only until another value
follows it.

**Proposition 2.** For each kind of value, the values of the stored objects, joined in order, equal
the values of the fragments, joined in order. No stored object holds two values of one kind.

*Proof.* By induction on the number of fragments. Before the first fragment, both strings are
empty. Suppose that the claim holds after $n$ fragments, and consider the next one.

If it opens a new object, each of its values becomes the object's first value of that kind. If it
continues the open object, the third condition leaves two cases. Either the object lacks the value
and gains it, or the value extends a string that is still open.

In each case, the value lands directly after all earlier values of its kind, and no object gains a
second one. The claim therefore holds after $n + 1$ fragments. ∎

## Alternatives

**A table of providers.** The client could look up where each provider puts its reasoning. A table
can also translate between formats, which the tag cannot. It needs an entry for each provider and
model, and a missing or outdated entry loses the reasoning.

**All reasoning in every request.** This needs no tag. It also sends one provider's reasoning to
another, and a provider that checks signatures may refuse a request that holds a foreign one.

**No reasoning in any request.** This is the simplest client, and many providers accept it.
DeepSeek and Gemini refuse it in the middle of a tool loop, which an agent runs in almost every
turn.

A standard field for reasoning would make the stored names unnecessary. The tag would remain, since
a signature would still belong to one writer.

## Limits

**Unknown fields.** The reducer keeps only the places in the table above. Venice also sends a
member named `reasoning_encrypted`, which zeptos drops. The recorded client dropped it too, and
Venice accepted its next request.

**Ambiguous boundaries.** Two objects in a row may share a type and an index and carry no ids. If
the second one only extends or completes the first, the rule merges them. Proposition 2 still holds,
but the next request has one object where the provider sent two.

**Requests to a new provider.** After a switch to DeepSeek, a request leaves out the reasoning of
every other writer. The documentation of DeepSeek suggests that it refuses such a request when tools
are present. No recording covers this case.

## Evidence

Three checks cover the two propositions and the formats:

- **Recorded replies.** The SDK replays the recorded conversations, 139 replies in all. The
  reasoning that it sends back equals what the recorded client sent, and each provider accepted
  those requests.
- **Model.** [Providers.tla](../tla/Providers.tla) checks Proposition 1 over 1,688 states with two
  providers and 7,236 with three. As a control, a tag of the model alone must fail, and it does.
- **Fuzzing.** Random fragments of `reasoning_details` pass through the reducer. The test compares
  the joined values with those of Proposition 2, and reads the stored JSON with `std.json`.

These checks do not show that a provider accepts a request today. That needs a live call.

```sh
# Replay the recorded providers, check the model, and fuzz the reducer.
zig build recordings
zig build spec -Dpackets=providers -Dtla2tools="$TLA2TOOLS_JAR"
zig build fuzz -Dfuzz-only=openai_chat,openai_chat_details --fuzz=300K
```

[deepseek]: https://api-docs.deepseek.com/guides/thinking_mode
[gemini]: https://ai.google.dev/gemini-api/docs/thought-signatures
