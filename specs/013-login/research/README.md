# A lock cannot save the reply that never arrived

A laptop holds one subscription login, and three sessions use it. The access token expires overnight.
In the morning each session sends a request, receives a 401 and holds the same refresh token. The
issuer accepts that token once.

A lock settles which session redeems it. It does not settle what the others may conclude, or what
remains if the winner loses the network before the answer arrives.

```text
Saved login: refresh token 0.  The issuer accepts each token once.

Lock only, and redeem with the token loaded before the 401
  A  lock, redeem 0 -> 1, save 1, unlock
  B                                  lock, redeem 0      0 is spent
                                                         login revoked

Lock, read again, then decide
  A  lock, redeem 0 -> 1, save 1, unlock
  B                                  lock, read 1, adopt, resend
  C                                  after B: lock, read 1, adopt, resend

The reply is lost
  A  lock, redeem 0 -> 1 -- x        file still holds 0
  B                                  lock, read 0, redeem 0
                                     0 is spent, and nobody ever held 1
```

## The comparison turns three refreshes into one

Mutual exclusion alone orders the redemptions. The second session then presents a spent token in good
order. The useful fact lies in the file: if it no longer holds the token that the gateway rejected,
someone has rotated.

Sessions B and C compare after they take the lock, and both adopt token 1. One redemption serves all
three. The price is one more read under the lock and one resend that may fail.

The comparison also covers a token that the gateway revoked before its deadline. The file still holds
the rejected token, so the first session rotates without a look at the clock.

## A lost reply looks like an unreachable issuer

After a dropped connection the client cannot determine whether the issuer committed. Two reactions are
possible, and each is wrong in one case.

- **Delete the login.** If the issuer never received the request, the client has discarded a valid login.
- **Keep the login.** If the issuer committed, the next refresh presents a spent token, and the issuer refuses it.

Both reactions cost a sign-in in that case. Only the second leaves an intact login intact, and the next
refresh reveals the truth. The design therefore keeps the login, and only the issuer's refusal deletes
it.

A failed save differs in one respect, because the client holds the new tokens. The host reserves
8,192 bytes before it redeems, so a full disk fails early. If the save still fails, the current request
succeeds with the token in memory.

## A pause defeats the check, not the lease

The lock file is a lease, so a dead holder blocks others for about 26 s. A lease has a known
cost: a holder that sleeps past it wakes up and still believes that it holds the lock.

The holder therefore checks its own token in the file directly before it redeems. The gap shrinks from
the whole critical section to the time between one file write and one socket write. It cannot reach
zero, since the process can stop between any two instructions.

A storage service could reject the late write by a number that grows with each lease. Here the resource
is the issuer, and its protocol has no field for such a number.

## What would change the design

An issuer that returned the same successor for a repeated redemption would close the lost reply. The
client could then retry with the old token until it saved the answer.

A sender constraint, such as a key held in secure storage, would weaken the case for rotation itself.
Processes could share a refresh token that does not change, and the lock would only save requests.

## Evidence

### Two hosts with different locks

An audit on 2026-12-07 found that Node took `claude.json.node-lock` while the native host took
`claude.node-lock`. The two never excluded each other. Both now take
`claude.node-lock`, and a TypeScript test runs a native process against the same file.

### The model and the simulation

TLC accepts the design under `login` and `login-wide`. It rejects `decide_outside_lock`, the first case
of the diagram, through `NoSpentRefresh`. The witness `login-witness-lost` reaches the third case, in
which a login ends without a sign-out or a death.

On 2026-12-07 the simulation ran 3,000 seeds with 0 failures. It counted 7,269 rotations, 2,916 killed
processes and 490 logins whose successor was never saved. These rates come from injected faults, not
from use.

An early version excused every sign-out in a run that had lost a login. The planted bugs `unlocked` and
`refuse_on_fault` then passed unnoticed. It now excuses a sign-out only after the issuer refused a lost
token, and both bugs fail.

```sh
# The planted race must fail, and the witness of the lost reply must be found.
zig build spec -Drows=login-mutation-decide-outside-lock,login-witness-lost \
  -Dtla2tools="$TLA2TOOLS_JAR"

# The gate seeds, then the bugs planted in the host.
zig build sim -Dsim=login
zig build mutate -Dpackets=sim-login
```

### The cost of a wait

One native process behind a live lock opened the lock file 60 times in 25.4 s, counted with
`strace -e openat` on 2026-12-07. A fixed poll every 20 ms would open it about 1,250 times.

No run used a real issuer. The evidence does not show how Claude's or ChatGPT's issuer treats a reused
token.
