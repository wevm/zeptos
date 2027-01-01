# Crash recovery for a workspace lock

Two calls of `run_on_hand` must not run in one workspace at once. A lock file separates them, but
the file outlives a call that is killed.

This paper describes how the next call takes over such a lock. It shows that at most one live call
holds the workspace, whichever calls were killed before it. The method needs only the shell and two
file operations that every supported system has.

## Introduction

A call runs a shell script on another machine. The script locks the workspace, writes the caller's
files, runs a command, and removes the lock. The hand can kill the script at any of these steps.

Each call has a **key**, a random number that no other call uses. The lock is a file named `lock`
that **names** a call: it holds the call's key, its process ID, and the time its process started. A
call **holds** the workspace while it lives and `lock` names it.

A lock is **dead** when it names a call whose process has ended.

A dead lock must go, or no later call can enter. The usual script reads the file, finds no such
process, removes the file, and tries again. That script fails when two calls find the same dead
lock:

```text
call A                 call B                 lock names
------                 ------                 ----------
reads the dead lock    reads the dead lock    a dead call
removes it                                    nobody
links its own                                 A
runs its command       removes the lock       nobody
                       links its own          B
                       runs its command       B
```

Call B decides on what it read and then acts on what the name holds later. To rename the file,
compare it, and put it back does not help. A third call can enter while the name is free.

## Operations

The method rests on two file operations:

- **Link** gives a file a second name, and fails if that name exists. Of several calls that link to
  one name, exactly one succeeds.
- **Rename** puts a file in place of another in one step. The name exists throughout.

A call writes its own file first and links it afterwards, so no other call reads a half-written
lock.

## Choosing an heir

Every call that finds the lock of a dead call $d$ tries to link its own file to the name `d.heir`.
The call that succeeds is the **heir** of $d$. The heir reads `lock` again:

1. If `lock` still names the call that the heir found first, the heir renames its file over `lock`.
   It then holds the workspace and removes the heir files it passed.
2. If `lock` names another call, the heir came too late. It removes its heir file and starts again.

An heir can also be killed. Its file `d.heir` then names a dead call $e$, and a waiting call tries
to link `e.heir`. The heir files thus form a **chain** that starts at the call in `lock`. It ends
at an heir that lives, or at a dead call without an heir.

**Proposition 1.** Suppose that no two calls share a key, and that a call reads as dead only after
its process ended. Then at most one live call holds the workspace.

*Proof.* Only three operations change `lock`. A link needs a free name, so no live call holds the
workspace at that time. A call removes `lock` only while it holds it. The third operation is the
rename of an heir $h$, and it remains to show that `lock` names a dead call at that time.

Let $f$ be the dead call that `lock` named when $h$ read it again. While `lock` names $f$, no call
can link that name, and $f$ cannot remove it. Only the rename of another heir $g$ can change it
before $h$ does.

Suppose that $g$ renames first. Since keys never repeat, `lock` cannot return to $f$, so $g$ also
started its chain at $f$.

An heir file that names a dead call has two possible removers. One is the call it names, which is
dead. The other is an heir that has already renamed its own file. Neither acts while `lock` names
$f$. Both $h$ and $g$ therefore follow the same chain, and each links a new file at its end.

One of the two came to that end first. The other finds its heir file and passes it only if the
first is dead. A dead call renames nothing, and a call that does not pass does not become an heir.
This contradicts the assumption that both rename. ∎

**Proposition 2.** If kills stop and each command ends, some waiting call gets the workspace.

*Proof.* If `lock` names a live call, that call ends and removes it, and a waiting call links the
free name.

If `lock` is dead, its chain is finite, since each file in it names a different call. A live heir
at its end either renames its file or removes it because `lock` changed. A chain that ends at a
dead call gives the next waiting call a free name to link. ∎

Each call leaves after its turn, so of finitely many calls, each one gets the workspace. The order
among them is open.

## Reading whether a call is dead

A process ID alone does not identify a call, since the system gives the number of an ended process
to a new one. The start time separates the two.

On Linux, `ps` computes the start time from the wall clock. An adjustment of the clock can change
the result by a second, and a live call then reads as dead. The script reads the start in clock
ticks since the boot from `/proc`, which no adjustment changes. On macOS it reads the time that
`ps` prints in UTC.

A process that ended but whose parent has not read its exit status, a zombie, still has a process
ID. The script counts it as dead, since it runs no more commands.

## Alternatives

**A lock that the kernel owns.** `flock` ends with its process and needs no heir. macOS ships no
such command, and the script may not install one.

**A lock with an expiry time.** A waiting call could take a lock after some minutes without knowing
whether its holder lives. A command may run for hours, so the holder would have to renew the lock
from a second process. A kill can separate the two.

**A second lock around the removal.** One call at a time could then remove a dead lock. A call
killed while it holds the second lock leaves the same problem one level up. The chain of heirs is
this idea with a new name at each level.

## Limits

**Separate process tables.** Two containers that share a workspace cannot see each other's
processes. Each reads the other's lock as dead, and Proposition 1 does not apply.

**Commands that outlive the script.** A kill of the script alone leaves its command running, and
the next call starts beside it. The hand kills the whole process group.

**Long waits.** Each call removes files older than two days from the directory of the lock. A call
that waits longer loses its own file and never gets the workspace.

**Older versions.** A call of zeptos before this design writes its start time in another form and
reads as dead. Two versions must not share a workspace at the same time.

## Evidence

- **Model.** [Lock.tla](../tla/Lock.tla) models each command of the script, with a kill between any
  two. Both propositions hold in all 4,583 states of three calls and two kills, and in all 545,822
  states of four calls and three kills. As a control, four changed designs must fail, among them
  the one that removes the lock and puts it back.
- **Simulation.** [The offload simulation](../../../bindings/zig/sim/offload.zig) runs the script over real
  clones with two to five calls and kills them at random times. The 1,000 seeds from 36,000,000
  pass on Linux, and seeds 0 to 199 on macOS. The earlier script fails.

The models assume that link and rename act in one step, as POSIX requires. No check covers a
network file system that does otherwise.

```sh
# Check the models and run the simulation.
zig build spec -Dpackets=offload -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim -Dsim=offload
```
