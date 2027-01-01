# 018. Streams

**A stream turns the bytes of a connection into whole messages.
Where the network cuts the bytes never changes the messages, and an incomplete one never comes out.**

## Motivation

A model's reply and a hand's frames arrive in reads of any size. A read may end inside a code point,
an escape, a line end or a header. The parser must resume at that byte without a copy of the whole
stream.

The peer decides how much it sends. Each parser therefore holds a fixed buffer, and input that does
not fit must become a typed error. A parser that waits for bytes it has no room to hold waits
forever.

## Design

Both parsers are push style. The host pushes a read, then pulls messages until none is left. Neither
reads a clock, opens a socket or allocates.

```text
 read --> push --> [ held | unread | free ] --> next --> message
                                                 |
                                                 +-----> null: push more
                                                 +-----> error: the stream is over
```

### Server-sent events

The [framer](../../src/core/sse/sse.blood) reads model replies. A line ends in CRLF, LF or CR. A blank line
ends an event, and the `data` lines of an event join with LF.

Two facts outlive a read. The first is whether the previous line ended in CR, since a LF that opens
the next read belongs to it. The second is whether the stream may still open with a byte order mark,
which three reads can carry.

The buffer holds one event and one read. It opens with room for `Limits.event_bytes` and grows for a
larger event, since a Responses server repeats a whole message or call in the event that ends it. The
largest event is `Limits.event_bytes` and twice `Limits.reply_bytes`. A name past 64 bytes is an error
rather than a shorter name.

### WebSocket frames

The [reader](../../src/core/websocket/websocket.blood) carries the [hands](../011-hands/README.md) wire. It holds
the fragments of an open message in front of the unread input, in one buffer. With $c$ bytes of
buffer and $h$ bytes of fragments, the next frame may use a window of

$$
w = c - h .
$$

A header states its own length and the payload's length. The reader decides from the header alone
whether the frame fits $w$, so a frame that never can is `MessageTooLong` at once.

Text must be valid UTF-8. The reader checks each fragment as it arrives and keeps the ranges that the
rest of a cut sequence must fall in.

### Replies

The engine reads provider events through a reducer per protocol: [Messages](../../src/core/protocol/messages/reducer.blood),
[Responses](../../src/core/protocol/responses/reducer.blood) and Chat Completions. Each keeps constant
state, and the [reply](../../src/reply/reply.blood) owns the only copy of the text.

A reply enters history, and a provider refuses a request whose history breaks its rules. One bad
reply would then fail every later request of the session. The engine keeps these rules at the end of
each reply:

| The provider sent | History holds |
| --- | --- |
| An event, block or item of an unknown type | Nothing |
| A Messages text block of white space | Nothing |
| Calls in a reply that ended early | Each call, with a result that says it did not run |
| A cut Messages input | `{}` |
| A whole Messages input that is not an object | Nothing. The run fails |
| Responses arguments that are not JSON | The arguments as text, and a failed result |
| Two calls with one id | Nothing. The run fails |

No host receives arguments that are not JSON. The text `{},"name":"Bash"` would close the input and
name another tool than the one the engine asked a permit for.

## Laws and invariants

`S` names the laws of the **streams**. S1 to S3 govern events and S4 to S8 frames. S6 promises
progress, and the rest are safety laws.

- **S1. The events of a stream depend on its bytes and not on how reads split them, when each fits the limit or exceeds it by more than a read.** Theorem `split_free`. Mutation `proof:forget_line_feed`, `code:settle_mark_early`. Test `sim:streams`.
- **S2. An event comes out only once a blank line ended it, so a cut stream yields a prefix of the whole stream's events.** Theorem `cut_emits_prefix`. Mutation `proof:dispatch_on_line`, `code:dispatch_on_line`. Test `sim:streams`.
- **S3. An event within the limit always fits, and longer input is an error, never a shorter event.** Theorem `push_fits`. Mutation `proof:push_off_by_one`, `code:push_drops_overflow`. Test `sim:streams`.
- **S4. A frame that one end writes reads back as the same frame at the other, and the bytes after it stay.** Theorem `decode_encode`. Mutation `proof:length_little_end`, `code:length_little_end`. Test `sim:hands`.
- **S5. The messages of a connection depend on its bytes and not on how reads or fragments split them.** Theorem `fragments_join`. Mutation `proof:fragment_forgets`, `code:fragment_over_unread`. Test `lab:websocket`.
- **S6. A full buffer always yields a message or an error, so a reader never waits for bytes it cannot hold.** Theorem `never_stuck`. Mutation `proof:wait_for_header`, `code:wait_for_header`. Test `lab:websocket`.
- **S7. A text message is valid UTF-8.** Theorem `text_is_valid`. Mutation `proof:text_cut_short`, `code:text_cut_short`. Test `lab:websocket`.
- **S8. After the peer's close, a reader returns no message.** Theorem `closed_is_quiet`. Mutation `proof:read_after_close`, `code:read_after_close`. Test `lab:websocket`.

S2 is why a cut reply can be retried. The engine acts on a reply only at its last event, and a cut
stream never yields that event.

## Alternatives

**Parse in the host.** Each host would own the split points, in three languages. The core is one copy,
and its proof covers every host.

**Hold the whole stream and parse it at the end.** Every split problem disappears, and so does the
live text. The buffer must then hold the longest reply.

**Truncate what does not fit.** The parser needs no error path. A tool call with a shorter input can
still be valid JSON, so the model's command would run in another form.

**Use separate limits for a frame and a message.** One buffer needs one limit, and the two overflows
mean the same to a host. The price is that fragments narrow the window of the frames after them.

## Verification

[Sse.lean](lean/Sse.lean) and [Websocket.lean](lean/Websocket.lean) prove the laws for every input,
every split and every buffer size. No model checker runs here, since the laws quantify over byte
strings.

The proofs speak about Lean copies of the two cores. The [event lab](../../tests/labs/streams/sse.blood)
gives 18,641 streams to a copy and its core, and the [frame lab](../../tests/labs/streams/websocket.blood)
6,326. Both require equal results after every read.

Nineteen planted faults in the copies each break a proof. Eighteen planted faults in the cores each
fail a lab.

The [simulation](../../bindings/zig/sim/streams.zig) drives the engine. Each seed plans a reply, writes it as
provider events in any spelling the grammar allows, and serves it whole, byte by byte and in seeded
pieces. The three transcripts must be equal. It also cuts the stream before its last event, drops,
repeats, swaps and damages events, and requires a valid request afterwards.

The simulation catches 7 of the 8 planted faults in the framer and all 27 in the reducers, the reply
and the engine. The eighth changes no event. The [hands simulation](../../bindings/zig/sim/hands.zig) catches 2
of the 10 in the frame reader. The other 8 need a peer that no host runs, so the lab alone catches
them.

The gaps are:

- An event between the largest event and one read more passes or fails with the split, since the buffer holds both.
- The proofs take the core's integer widths as unbounded. The labs run the real ones.
- The network carries text that TCP or TLS already ordered. No check loses or reorders bytes.
- The Chat Completions reducer has its own fuzz target, and this chapter's simulation does not drive it.

```sh
# Check both proofs, compare the models with the cores and plant the bugs of both.
zig build proofs -Dpackets=streams -Dlean="$LEAN"
zig build trace -Dpackets=streams

# Serve hostile replies to the engine, then plant the simulation's bugs.
zig build sim -Dsim=streams
zig build mutate -Dpackets=sim-streams
```

## References

- Cores: [events](../../src/core/sse/sse.blood) and [frames](../../src/core/websocket/websocket.blood)
- [Engine](../../src/engine): `on_finished`, `answer_unrun`, `run_tools`
- [Retries](../003-retry/README.md), [remote hands](../011-hands/README.md) and [tool calls](../002-tools/README.md)
- Planted bugs in the proofs ([events](lean/sse.mutations.json), [frames](lean/websocket.mutations.json)) and [in the code](dst)

jxom approved S1 to S8 on 2026-12-25. A change to a law reopens its model, its code and its planted
bugs.

### Prior art

- [WHATWG, Server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html#parsing-an-event-stream) defines the line ends, the byte order mark and the blank line that S1 and S2 follow.
- [RFC 6455](https://www.rfc-editor.org/rfc/rfc6455.html) defines the header, the mask, the fragments and the close that S4 to S8 state.
- [The Unicode Standard, table 3-7](https://www.unicode.org/versions/Unicode16.0.0/core-spec/chapter-3/#G27506) lists the byte ranges of UTF-8, which the reader checks one byte at a time.
- [Anthropic, Streaming messages](https://platform.claude.com/docs/en/build-with-claude/streaming) asks clients to accept event types they do not know.

### Research

[Buffer limits in a WebSocket reader](research/README.md)

[Specs](../README.md)
