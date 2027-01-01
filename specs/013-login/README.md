# 013. Shared login

**The shared login lets every process of one user use one saved subscription.
One process at a time refreshes it, and the others adopt the result.**

## Motivation

A subscription login holds a short-lived access token and a refresh token that buys the next one.
The issuer may accept each refresh token once. If it receives a **spent** one, it can revoke the
whole login, because a spent token looks like a stolen one.

Several processes of one user hold copies of the same login. When the access token dies, all of them
learn it at the same moment and all of them hold the same refresh token. If two redeem it, the user
is signed out.

A process can also die, sleep or lose the network between the redemption and the save. The login
must not disappear on a guess about what happened.

## Design

### The saved login

The login is one file in the home, `$HOME/.zeptos` or the directory that `--home` names. Claude and
ChatGPT each have their own.

```text
$HOME/.zeptos
  claude.json          the login: version, access_token, refresh_token,
                       expires_at_ms, account_id
  claude.json.lock     taken with flock, by native processes only
  claude.node-lock     created exclusively, holds its owner's token
  claude.json.<token>.tmp   reserved before a redemption, renamed over the login
  chatgpt.json         the same four files for ChatGPT
```

A login file has mode 0600 and at most 8,192 bytes. A save writes the temporary file and renames it,
so a reader finds the old login or the new one, never a part. The temporary name holds the lock's
token, so a holder back from a sleep cannot write into the file of the next holder. A reservation
removes a temporary file older than 10 minutes, which a process that died left.

A save and a sign-out then sync the home, so a power loss brings back no login that they replaced or
deleted. A sign-in also syncs the home's parent, since it may have made the home. A system that
refuses the sync fails nothing, because every process already sees the change.

A save and a sign-out also remove every other temporary file of the login first. A holder that slept
past its lease then has nothing to rename, and the login stays as the newer action left it.

They list those files before they check the lock, and delete only what they listed. The next owner
creates its file after it took the lock, so a holder that sleeps between these steps never deletes
that file. A sign-in or a sign-out that finds its lock lost then fails with `lock-timeout`. A refresh
still renames its file, since no other process can learn the login it redeemed.

`expires_at_ms` is the **refresh deadline**. It comes from the issuer's `expires_in`. A ChatGPT token
without that field takes the expiry inside the token itself, and one with neither has no deadline.

### Rotate or adopt

The **gateway** is the provider's API, which accepts or rejects an access token. The **issuer**
redeems a refresh token for new tokens. To **rotate** is to redeem and save. To **adopt** is to use
the login that another process saved.

The [core](../../bindings/zig/core/login.zig) starts when the gateway answers a request with 401. The process
takes the lock and reads the file again. Let $r$ be the access token that the 401 rejected, $t$ the
saved access token, $e$ its deadline and $n$ the time now. Then

$$
\mathit{decision} =
\begin{cases}
\text{sign in} & \text{if no login is saved} \\
\text{rotate} & \text{if } t = r \text{ or } e \le n \\
\text{adopt } t & \text{otherwise.}
\end{cases}
$$

If $t = r$, nobody has saved a rotation since this process loaded the login. If $t \ne r$, another
process has, and its token deserves one try before another rotation. The process must read $t$ under
the lock, since an earlier copy can name a login that no longer exists.

```mermaid
stateDiagram-v2
    [*] --> sent: login loaded
    sent --> done: accepted
    sent --> waitlock: 401
    waitlock --> locked: lock taken
    locked --> resent: adopt
    locked --> redeeming: rotate
    locked --> failed: no login
    redeeming --> saving: new tokens
    redeeming --> rechecking: refused
    redeeming --> failed: unreachable, or lock lost
    saving --> resent: saved, or save failed
    rechecking --> resent: another login was saved
    rechecking --> failed: same login, deleted
    resent --> done: accepted
    resent --> failed: 401
```

The request goes out again once. A second 401 fails it, so a login that the gateway never accepts
cannot loop.

### Refusals and faults

Only a **refusal** by the issuer shows that a refresh token is dead. For Claude that is status 400
or 401. For ChatGPT it is 401, or one of the codes `refresh_token_expired`, `refresh_token_reused`,
`refresh_token_invalidated` and `invalid_grant`.

After a refusal the process reads the file once more. It deletes the login only if the file still
holds the refused login. It adopts a different login that is still before its deadline.

Every other failure keeps the login: another status, a dropped connection or the 20 s limit on one
issuer call. The request then fails, and a later one tries again.

### The lock file

The native host takes an exclusive `flock` on `claude.json.lock`. The kernel releases it when the
process dies. Node offers no `flock`, so a second lock, `claude.node-lock`, covers every host. A
process creates it exclusively, and the native host does so after its `flock`.

The kernel does not remove this file when its holder dies. It is therefore a **lease**:

- **Owner.** The holder writes 16 random bytes in hexadecimal into the file. It deletes the file only while it still contains them.
- **Release.** The holder can sleep between that look and the deletion. It therefore also renames the file aside, looks again, and links back a lock that another process took meanwhile.
- **Stamp.** Before each redemption, the holder checks the content and writes it again, which updates the file's `mtime`. A holder that finds another token stops before it reaches the issuer.
- **Break.** A waiter breaks a file whose stamp is older than 25 s. It renames the file to a name of its own, checks the age again and links a fresh one back.
- **Wait.** A waiter polls after 20 ms and doubles the interval up to 640 ms. Each wait is a random share between half and all of the interval. It fails after 30 s of waiting.

The times depend on each other. An issuer call ends within $T_i = 20$ s, and a stamp is stale after
$T_s = 25$ s. A waiter polls at most $p = 0.64$ s apart and stops after $T_w = 30$ s. They satisfy

$$
T_i < T_s
\qquad\text{and}\qquad
T_s + p = 25.64 \text{ s} < T_w .
$$

The first inequality leaves a running holder 5 s for its file work. If it takes less, no waiter
breaks its lock. The second lets a waiter outlast a dead holder that stamped the file up to 4.36 s
after the wait began.

A queue behind several slow issuer calls can still exceed 30 s, and the waiter then fails.

### The order around the redemption

A holder that rotates reserves the temporary file, checks and stamps the lock, redeems, then commits
by rename. The reservation writes 8,192 bytes and syncs them, so a full disk fails the refresh
before it spends the token. It comes before the check. A sign-out during a sleep between the two
either removes the file or takes the lock.

If the save fails after all, the process still resends with the new tokens. The request can succeed,
although the saved login now holds a spent refresh token.

### What no client can close

A refresh token is spent once the issuer commits. Its successor can still fail to reach the file:

| Window | Cause |
| --- | --- |
| Between the redemption and the save | The process dies, or pauses past its lease |
| Between the commit and the reply | The connection drops, or the call passes 20 s |
| During the save | The disk fails |
| Between the lock check and the redemption | The holder pauses past its lease, and a waiter breaks the lock |

In the first three, no other process has the new refresh token. The next rotation presents the spent
one, a strict issuer refuses it, and the user must sign in again.

In the fourth, two processes redeem at once. A second check only narrows the gap, since a pause can
follow any check. Only an issuer that rejects stale holders could close it. G3 and G4 name these
windows as their exceptions.

### Sign-in and sign-out

`zeptos login` uses an authorization code with PKCE. The code returns to a loopback listener, or the
user pastes it. ChatGPT listens on port 1455, else 1457, and also offers a device code. A sign-in
exchanges its code first and takes the lock only to save.

A sign-out deletes the file under the lock. For Claude it then revokes the refresh token at the
issuer. ChatGPT's sign-out revokes nothing. An issuer address from the environment must be plain
HTTP on loopback.

### Differences between hosts

| | Native | TypeScript on Node, and Swift |
| --- | --- | --- |
| Starts a refresh | After a 401 | Before a request, when the token is past its deadline |
| A 401 before the deadline | Rotates or adopts, then resends | Fails the request |
| Locks | `flock`, then `node-lock` | `node-lock` |

The provider hook of the SDK bindings, `plan`, runs before each request and never receives its
answer. Both sides decide under the same lock and apply the same rules to a refusal.

### Decisions

- **One rule for both logins.** Claude and ChatGPT share the core, since two redemptions can end either login.
- **An advisory, leased lock.** The kernel drops the `flock` of a dead process, and the `node-lock` expires.
- **A death between redemption and save costs a sign-in.** No client can prevent it.

## Laws and invariants

`G` names the laws of the shared login. G1 to G4 and G6 are safety laws: G1 and G2 constrain the
decision, G3 what the issuer receives, G4 the file and G6 the lock. G5 promises progress.

- **G1. A process rotates the saved login only when the gateway rejected that access token or that token is past its refresh deadline.** Inv `NoRedundantRotation`. Mutation `spec:always_rotate`, `code:always_rotate`. Test `replay:zeptos adopts a login rotated during its turn after one 401`.
- **G2. A process adopts a saved login only when that login is not past its refresh deadline.** Inv `AdoptOnlyLive`. Mutation `spec:adopt_expired`, `code:adopt_expired`. Test `replay:zeptos redeems a login rotated during its turn past its deadline after one 401`.
- **G3. The issuer receives a spent refresh token only when no process saved its successor, or from a holder paused past its lease after it checked the lock.** Inv `NoSpentRefresh`. Mutation `spec:decide_outside_lock`, `code:decide_outside_lock`. Test `replay:four zeptos processes share one login through one refresh`.
- **G4. The saved login disappears only after a sign-out, or after the issuer refused that login's own refresh token.** Inv `SignInOnlyWithCause`. Mutation `spec:delete_on_failure`, `code:delete_on_failure`. Test `replay:zeptos keeps a login whose refresh cannot reach the issuer`.
- **G5. Every process that is not killed ends with its request answered or failed, after at most one resend.** Property `Settles` under weak fairness of each process's steps. Mutation `spec:resend_forever`, `code:resend_forever`. Test `lab:login`.
- **G6. Two processes reach the issuer at once only when one of them lost its lock to a waiter after it checked the lock.** Inv `ExclusiveRedeem`. Mutation `spec:no_verify`, `code:ignore_lock_lost`. Test `sim:login`.

G5 assumes weak fairness of each process's steps, so an issuer that never answers lies outside the
model. The host supplies the assumption with the limit of 20 s on each issuer call.

## Alternatives

**Refresh without a lock and let the issuer sort it out.** The process that loses the race receives
a refusal and reads the file again. An issuer that treats reuse as theft revokes both logins at that
point, so there is nothing left to read.

**Refresh before each deadline on a timer.** Every process would wake for the same token. The lock
would still be necessary. A gateway can also reject a token before its deadline.

**Use only `flock`.** The kernel cleans up after a death, which makes it the better lock. Node
cannot take it without a native module, and a package without dependencies has none.

**Keep one process as the owner of the login.** A daemon would serialize every refresh in memory. It
adds a process to supervise, and its own death between redemption and save leaves the same window.

**Record each rotation before it starts.** The record would show after a crash that a token may be
spent. It could not recover the successor, which exists only in the lost reply.

## Verification

[Login.tla](tla/Login.tla) models processes that share one login. The environment can revoke or expire
the newest token, sign out or cut off the issuer. It can lose a reply, fail a save, pause a holder and
kill a process. The issuer revokes the login on the first spent token.

| Config | Processes | Environment events | Distinct states |
| --- | --- | --- | --- |
| `login` | 3 | 2 | 71,165 |
| `login-wide` | 3 | 3 | 675,619 |
| `login-deep` | 4 | 2 | 2,038,616 |

The last two run only under `-Dfull`. All three check G6.

[Break.tla](tla/Break.tla) models the lock file alone, at the grain of its file calls. A waiter reads
the lock's age, moves the file aside, reads the age of what it moved, and links a fresh one back.

| Config | Waiters | Distinct states |
| --- | --- | --- |
| `break-native` | 4 with `flock` | 626 |
| `break` | 2 without | 105 |
| `break-mixed` | 3 with, 1 without | 3,220 |
| `break-frozen` | 2 with, 1 without, and a holder that only sleeps | 36 |
| `break-wake` | 2 with, 1 without, and a holder that wakes inside its release | 698 |

Four planted faults and three witnesses hold it to its purpose. Two rows keep a known gap visible:
with two waiters from Node or Swift among three, one can move a fresh lock aside while another
takes the free name, and G6 breaks. `flock` rules that out between native processes.

Eight planted faults in the model each violate their law. Five
witnesses reach a shared rotation, an adoption and a broken stale lock, and a login that is kept or
lost through a fault.

The [lab](../../tests/labs/login_lab.zig) walks the core along every edge of `login` and
`login-wide`. Seven planted bugs in the core fail it. Four of them also fail a replay that runs real
processes against a mock issuer, and two fail the simulation. No host check reaches the last,
`resend_forever`: the host starts each 401 afresh, so the core never receives a second one.

The [simulation](../../bindings/zig/sim/login.zig) runs the real host code with up to five processes and an
HTTP issuer. It delays, fails, drops and never sends replies, and it kills processes at any file or
socket call. It pauses a process at any of these calls for longer than its lease, and one process in
some seeds takes no `flock`, as Node and Swift do. In a part of those, each holder sleeps until its
lock goes stale and wakes as the other process breaks it. In a tenth of the seeds a user signs out
while a holder sleeps, and the login must stay gone. In another tenth the user signs in while a
holder sleeps inside its save, and the new login must reach the file and stay there. In some seeds a
holder sleeps inside its release and wakes beside the lock's next owner. At the end of a run without
a crash, the last sync of the home must hold the login file as it is. A full run takes 4,000 seeds
and the gate 700. It catches [25 planted bugs](dst/login.mutations.json).

These parts have no check, or only a weaker one:

- **Two breakers without `flock`.** The simulation runs at most one, since the known gap above fails with two.
- **A pause right before a rename or a deletion.** No check can follow the last one, so a holder that sleeps there past its lease still replaces or deletes the login. Only a store with fencing closes this window.
- **The `flock` of a paused holder.** The kernel keeps it, so a native waiter fails after 30 s. Only a Node or Swift process can break that lease, although the model lets any waiter do so.
- **The issuer.** The model's issuer accepts each token once. Whether a real one tolerates reuse for a while is outside this chapter.

```sh
# Model-check the chapter, walk its lab and plant its bugs. -Dfull adds the last two configs.
zig build spec lab trace mutate -Dpackets=login -Dtla2tools="$TLA2TOOLS_JAR"

# Run each planted bug against the replay its law names.
zig build mutants -Dpackets=login

# Run the simulation, then plant its bugs.
zig build sim -Dsim=login
zig build mutate -Dpackets=sim-login
```

## References

- [Core](../../bindings/zig/core/login.zig): `State`, `Event`, `Plan`, `step`
- [Native host](../../bindings/zig/host/login.zig): `Login.recover`, `takeLock`, `breakStale`, `remove`, `owns`, `reserve`, `signIn`, `signOut`
- [TypeScript](../../bindings/ts/src/login/Login.ts) and [Swift](../../bindings/swift/Sources/Zeptos/Login.swift) hosts
- [Retries](../003-retry/README.md), which handle every other provider fault
- [Model verdicts](tla/check.tsv), [planted bugs](tla/mutations.json) and [simulation bugs](dst/login.mutations.json)

jxom approved G1 to G5 on 2026-11-19, and the restated G3 and G4, G6 and the lock file on
2026-12-07. A change to a law reopens its model, its code and its planted bugs.

### Prior art

- [RFC 9700, section 4.14.2](https://www.rfc-editor.org/rfc/rfc9700.html) describes refresh token rotation, where reuse of a spent token makes the server revoke the active one. That rule is why G3 exists.
- [RFC 6749, section 6](https://www.rfc-editor.org/rfc/rfc6749.html) requires a client to discard the old refresh token once it receives a new one. Its section 5.2 defines the 400 with `invalid_grant` that counts as a refusal.
- [flock(2)](https://man7.org/linux/man-pages/man2/flock.2.html) specifies an advisory lock that ends when its descriptors close, which cleans up after a dead native process.
- [Kleppmann, How to do distributed locking](https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html) shows that a check before a write cannot exclude a paused holder and that fencing can. It is the reason for the fourth window.

### Research

[Sharing a refresh token between processes](research/README.md)

[Specs](../README.md)
