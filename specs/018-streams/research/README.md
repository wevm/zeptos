# Buffer limits in a WebSocket reader

A WebSocket peer may split one message into many frames. A reader that rebuilds the message in a
buffer of fixed size must notice when the message no longer fits. If it notices too late, it waits
for bytes that the buffer has no room for.

This paper describes when the reader of zeptos decides that a message is too long. It shows that a
reader whose buffer is full never asks for more input.

## Introduction

A **frame** has a header and a payload. The header has 2 to 14 bytes, and its first two bytes
determine its length. A **fragment** is a frame that holds one part of a message.

The host pushes bytes into the reader's buffer and then asks for the next message. The answer is a
message, an error, or null, which means that the reader needs more input.

The buffer holds two things. At its front are the payloads of the fragments so far, joined
together. Behind them is the input that the reader has not processed. The **window** is the space
that the joined payloads leave free, so all unprocessed input must fit in it.

```text
buffer of 32 bytes, masked fragments with 10 bytes of payload each

 [ payload 1 ][ payload 2 ][ .. ]      20 bytes held, window of 12

 next frame: a header of 6 bytes and a payload of 10, which needs 16
```

A reader can compare the payload's length with the window once it has read the whole header. That
comparison comes too late when the header itself is longer than the window. The header then never
arrives whole, the reader answers null, and the host has no room to push the rest.

## Deciding from the first two bytes

Let $w$ be the window, $n$ the length of the next header and $p$ the length of its payload. The
reader knows $n$ after two bytes. It refuses the message as soon as

$$
n > w \quad\text{or}\quad p > w - n .
$$

The first condition needs only those two bytes. The reader checks the second once the header has
arrived.

**Lemma.** The window always has room for two bytes.

*Proof.* An empty buffer is longer than any header. Suppose that the window is $w \ge 2$ and the
reader accepts a fragment. Then $n + p \le w$. The payload joins the front of the buffer and the
header is dropped, so the new window is $w - p \ge n \ge 2$. A message that ends frees the buffer. ∎

**Proposition.** A reader whose unprocessed input fills the window does not answer null without
processing a frame.

*Proof.* By the lemma, the first two bytes are present, so $n$ is known. If $n > w$, the reader
refuses the message. Otherwise the window holds the whole header, and $p$ is known. If $p > w - n$,
the reader refuses the message. Otherwise $n + p \le w$, so the whole frame is present and the
reader processes it. ∎

The host pushes whenever the window is not full. Each push or answer therefore makes progress, and
the loop between them cannot spin. The [Lean proof](../lean/Websocket.lean) states this as law S6
for every buffer size and every split of the input.

## Alternatives

**A separate buffer for the header.** Fourteen extra bytes would always hold the next header. The
reader would then copy each header, and the limit on a message would no longer be the buffer's
size.

**A growing buffer.** The reader would never run out of room, and a peer could take as much memory
as it likes.

**Spare room beyond the limit.** A buffer 14 bytes longer than the largest message also avoids the
wait. The rule would then live in the caller that sizes the buffer, where nothing checks it.

## Limits

**Refused messages.** A message can fit the buffer and still be refused, because the header of its
last fragment does not fit beside it. The largest message that always passes is 14 bytes shorter
than the buffer.

**Slow peers.** The proposition speaks about full buffers. A peer that stops in the middle of a
frame leaves the window partly empty, and the host's deadline ends that connection.

## Evidence

The executable form of the Lean model and the reader give the same answers on 6,326 generated
streams. The generator pushes as much as fits and fails when a full buffer yields null.

Before 2026-12-25, the reader compared only the payload's length. `zeptos hand` kept such a
connection open and used a whole processor core. A replay check now sends the fragments to a real
hand and requires the connection to close.

The planted bug `wait_for_header` restores the late comparison. The generated streams catch it. The
same change in the Lean model leaves the theorem `full_decides` without a proof.

```sh
# Check the proof, compare the model with the reader, and plant the bugs.
zig build proofs -Dpackets=streams -Dlean="$LEAN"
```

## References

- [RFC 6455, section 5](https://www.rfc-editor.org/rfc/rfc6455#section-5) defines frames, masks and
  fragments.
- [Reader](../../../src/core/websocket/websocket.blood): `take_frame` holds both conditions.
- [Streams](../README.md) states the law and its neighbors.
