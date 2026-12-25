# Sharing a refresh token between processes

A subscription login contains a token that can be used only once to obtain the next one. Several
programs of one user share the login. If two of them use the same token, the provider can treat the
second use as theft and sign the user out.

This paper describes a lock and a comparison that let one program renew the login for all. It also
shows which failure no program can prevent: a renewal whose answer never arrives.

## Introduction

A login holds two tokens. The **access token** accompanies every request and expires after a while.
The **refresh token** buys a new pair of tokens from the **issuer**, the provider's sign-in server.
This exchange is a **rotation**.

The issuer accepts each refresh token once, and a **spent** token can end the whole login.

The login is stored in one file. Suppose that three programs A, B, and C hold the same tokens when
the access token expires. Each receives an error and wants to rotate:

```text
a lock, and rotation with the token in memory
  A  lock, redeem 0 -> 1, save 1, unlock
  B                                  lock, redeem 0
                                       0 is spent, and the login ends

a lock, and a comparison with the file
  A  lock, redeem 0 -> 1, save 1, unlock
  B                                  lock, file holds 1, use 1
  C                                  after B: lock, file holds 1, use 1

a lost answer
  A  lock, redeem 0 -> 1 -- lost     the file still holds 0
  B                                  lock, file holds 0, redeem 0
                                       0 is spent, and nobody holds 1
```

## The comparison

A lock alone only orders the rotations. The second program then presents a spent token in good
order. The saved file contains the missing information.

After a program takes the lock, it reads the file. If the file still holds the access token that
the provider rejected, nobody has rotated, and the program rotates. If the file holds another valid
token, the program **adopts** it and sends its request again.

**Proposition 1.** Suppose that at most one program holds the lock at a time, and that every
rotation is saved before the lock is released. Then no refresh token is redeemed twice.

*Proof.* A program redeems only the refresh token that it reads from the file under the lock.
Before it releases the lock, it saves the successor. Every later holder therefore reads the
successor or a newer token, and never the redeemed one. ∎

In the example, one rotation serves all three programs. The comparison uses the rejected token and
not only the expiry time, so it also covers a token that the provider withdrew early.

The two assumptions of the proposition fail in two different ways, which the next sections
describe.

## Lost answers

The connection can break after the program sent the refresh token. The issuer may have received it
or not, and the program cannot distinguish the cases. It has two choices:

| Choice | The issuer did not receive the token | The issuer redeemed the token |
| --- | --- | --- |
| Delete the login | A valid login is lost | The user signs in again |
| Keep the login | The next rotation succeeds | The next rotation is refused, and the user signs in again |

To keep the login is at least as good in both cases. zeptos therefore deletes a login only after
the issuer has refused it.

A failure to save has a similar effect. The program therefore reserves space on the disk before it
redeems. A full disk then stops the rotation while the old token is still valid.

## Paused programs

A program can die while it holds the lock. The lock is therefore a **lease**, which others may
break after 25 s without a sign of life. A program that sleeps for longer wakes up and still
believes that it holds the lock.

Directly before it redeems, a program checks that the lock file still contains its own mark. This
reduces the danger from the whole critical section to the time between that check and the request.
It cannot remove it, since a program can be paused between any two instructions.

A server can reject such a late request if every lease carries a growing number. The issuer's
protocol has no field for one.

## Alternatives

**No lock.** Programs could rotate freely and read the file again after a refusal. An issuer that
treats reuse as theft has ended the login by then.

**One program as the owner.** A background process could perform all rotations. It would need
supervision, and its own death during a rotation loses the same answer.

**A lock of the operating system only.** The system releases such a lock when a program dies, so no
lease is necessary. Node.js has no function for it. The native program uses both kinds, and the
lease covers every host.

## Limits

**The issuer.** Proposition 1 covers the programs of one machine. If an issuer returned the same
successor for a repeated redemption, a lost answer would do no harm. The checks use no real issuer,
so they do not show how Claude's or ChatGPT's treats a spent token.

**Waiting.** After a holder dies, other programs wait about 26 s. A queue behind several slow
rotations can exceed the limit of 30 s, and the request then fails.

## Evidence

### Two incompatible locks

An audit on 2026-12-07 found that the Node.js host and the native host used lock files with
different names. The two never excluded each other. Both now use `claude.node-lock`, and a
TypeScript test runs a native process against the same file.

### Model and simulation

TLC accepts the design. It rejects a version that decides before it takes the lock, as in the first
case of the diagram. Another config reaches the third case, a login that ends through a lost
answer.

On 2026-12-07, the simulation ran 3,000 seeds without a failure. It counted 7,269 rotations, 2,916
killed processes, and 490 logins with a lost successor. These rates come from injected faults and
not from use.

An early version of the simulation excused every forced sign-in after a lost answer, and two
planted faults passed. It now excuses one only if the issuer refused the lost token, and both
faults fail.

```sh
# The planted race must fail, and the lost answer must be reachable.
zig build spec -Drows=login-mutation-decide-outside-lock,login-witness-lost \
  -Dtla2tools="$TLA2TOOLS_JAR"

# The gate seeds, then the bugs planted in the host.
zig build sim -Dsim=login
zig build mutate -Dpackets=sim-login
```

### Load of a waiting program

On 2026-12-07, a native process behind a held lock opened the lock file 60 times in 25.4 s, counted
with `strace -e openat`. Its polling interval doubles up to 640 ms. A fixed interval of 20 ms would
open the file about 1,250 times.
