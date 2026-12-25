# One journal intent at a time made a parallel batch serial

A reply asks for two commands of one second each. The core admits both in one step. The session took
two seconds all the same, because its journal let one call be open at a time.

The calls must overlap, and a crash must still leave a record of each one that started.

```text
one open intent                       one batch of intents

call 1  i|== run ==|r                 call 1  i|== run ==|r
call 2              i|== run ==|r     call 2  i|== run ==|r
time     0         1 s        2 s     time     0         1 s

i  the intent is stored, and the call may act
r  the result is stored

a crash at x, while call 1 runs       a crash at x, while both run

call 1  i|== x   unknown              call 1  i|== x   unknown
call 2           no record            call 2  i|== x   unknown

restart: call 2 runs for the          restart: neither call runs again
         first time
```

## Admission and durability are separate gates

The [tools core](../../../src/core/tools.zig) answers which calls may start. The journal answers
which calls may act, since a call needs a stored intent first. A rule that waits for every earlier
record cancels the first answer. Call 2 waits for the result of call 1, although the core admitted
both.

The intents need an order among themselves, and the results do not. The engine therefore begins
every intent of a batch at once, in call order. The host writes them with one sync. Each call starts
when its own intent is stored, and results land in whatever order the commands end.

Take a reply with `sleep 1; echo slow` and then `echo fast`. Both intents land, and both commands
start. The second result lands first. The next request still lists `slow` and then `fast`, since
each result sits at its call's position.

## The order of intents makes a permit block its neighbors

Let call 2 wait for a permit while calls 1 and 3 are ready. The journal numbers the calls that act,
and a restart matches those numbers to the reply in call order. An intent for call 3 ahead of call 2
would break that match.

The engine therefore holds call 3. The cost is time: a user who thinks for a minute delays a read
that needed no permit. The host's permit deadline bounds the delay. A denied call ends without a
journal step, so it releases the calls behind it at once.

A record that named its call, instead of taking the next number, would remove the hold. It pays off
once sessions mix many gated and ungated calls in one reply. The default mode gates none.

## Overlap is a property, not a duration

A test can assert that two half-second commands end in under a second. It checks the machine as much
as the engine. A loaded runner fails it while the calls overlap, and a fast one could pass a bug.

A rendezvous removes the clock. Each command creates a file and waits for the other's file. If the
calls overlap, both find it on any machine. If they run in turn, the first one waits in vain and
prints `alone`.

## Evidence

### Two commands of one second

A ReleaseSafe build of the native host ran two Bash `sleep 1` calls from one scripted reply on
2026-11-18. The first two rows are the controls.

| Session | Wall time |
| --- | --- |
| No journal, one call at a time | 2.02 s |
| No journal, parallel | 1.02 s |
| Journal with one open intent, parallel | 2.03 s |
| Journal with a batch of intents, parallel | 1.02 s |

The parallel runs without a journal and with a batch of intents repeated their time in three runs.

Killed during two `sleep 30` calls, the last design resumed with both calls interrupted. Before it,
only the first read as interrupted, and the second started for the first time after the restart.

### Sixty-four short commands

A ReleaseSafe build of the native host ran a reply with 64 `printf` commands on 2026-12-08. They
took 290 ms one at a time and 110 ms in one batch. Each call cost about 3.5 ms of processor time
either way. Overlap saved the waits between processes and none of their work.

### Two clocks that lied

On 2026-11-20, an example with two equal sleeps printed its results in the opposite order on a CI
runner. It now prints them in call order.

On 2026-11-22, a timing bound failed on a loaded runner although the calls had overlapped. The
rendezvous replaced it. Capped at one slot, the native host fails that test.

```sh
# Run a batch whose second call ends first, and compare both requests with the golden.
zig build scenarios -Dscenario=bash-parallel-order

# Run the rendezvous with and without a journal, among the host tests.
zig build test

# Time two half-second commands with the journal. Drop --parallel-tools for the control.
zig build
sleep 60 | ./zig-out/bin/zeptos-mock replay tests/fixtures/zeptos/bash-parallel.json --port 7400 &
time ZEPTOS_ANTHROPIC_BASE_URL=http://127.0.0.1:7400 ./zig-out/bin/zeptos exec \
  --orchestration direct --parallel-tools -m custom-claude go
```

The timings come from one machine and from commands that share nothing. They do not show how often a
model asks for calls that conflict, and the engine does not detect such calls.
