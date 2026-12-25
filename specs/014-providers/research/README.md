# Fifteen of 21 hosts return something beyond text, in five shapes

One protocol should need one reader. The Chat Completions replies recorded from 21 hosts say
otherwise: fifteen of the hosts add reasoning or a signature that the protocol never defined.

```text
hosts that return it, of 21

reasoning_content on the delta     #########       9
reasoning on the delta             ####            4
reasoning_details, merged by index ####            4
a signature beside a tool call     ##              2
parts inside content               #               1
nothing beyond text and calls      ######          6
```

The counts overlap, since a gateway may return the same thought as a string and as details. They come
from the 139 replies in [tests/fixtures/providers](../../../tests/fixtures/providers).

## The shape follows the server, not the model

A table from model to field would be wrong on the day it was written. The same open model answers with
`reasoning` on one host and `reasoning_content` on another, because each host runs its own server.

A table from host to field does better, but it needs a row for each host, and a gateway passes on what
the vendor behind it sent. Between two calls to one gateway the shape can change with the route.

The history already holds the answer. The reply that a host just sent shows where that host keeps its
reasoning, and the next request needs nothing else. Let a session hold $n$ replies from $k$ pairs. The
rule reads $n$ tags, and the size of the vendors' world never enters.

## What the tag must hold

A tag of the provider alone fails when a session moves between two models of one vendor. Each model
signs its own thoughts. A tag of the model alone fails on open models, which many vendors serve under
one name. The [model](../tla/Providers.tla) shows the second failure in a trace of four steps:

```text
a/m answers   -->   switch to vendor b, same model m   -->   prompt   -->   b receives a's echo
```

The tag therefore covers the pair. It also covers the length of the provider's id, so that `a` with
`bc` differs from `ab` with `c`.

## Merging details is the part that breaks

A host streams `reasoning_details` in fragments. A fragment continues the open object or starts the
next one, and no field says which. The reducer decides from the type, the index, the id and the
members the object already holds.

Three inputs broke the reducer after every recorded reply passed: an id that came after the text
began, an id of control characters that JSON lengthens six times, and a text that closed a summary
which the same fragment went on to extend. Recordings show what hosts did. A [fuzz
test](../../../src/core/protocol/openai_chat.zig) now covers what a host could do.
