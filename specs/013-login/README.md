# login

Every `zeptos` and Node process of one user shares one subscription login. The Claude and ChatGPT logins serve the `anthropic` and `openai` providers in place of an API key.

`src/core/login.zig` is the pure `step` that decides what a process does with the saved login, and `Login.tla` its model. The host does the browser, the listener, the token requests, the files, and the lock (M8).

Status: G1 to G5 approved by jxom on {{date:2026-11-19}}. The restated G3 and G4, and G6, approved by jxom on {{date:2026-12-07}}. A machine check covers each law, and a change to a law reopens its spec, code, and mutations.

## The model

`Login.tla` derives from an Apache-2.0 model, whose notice its header keeps. Processes `1..P` share one saved login behind one lock. A process loads the login and sends a request. After a 401 it takes the lock, reads the saved login, and decides: sign in when there is none, rotate, or adopt.

A rotation checks that the lock still names the process, redeems the saved refresh token at the issuer, and saves the issuer's reply. A refusal reads the login again and deletes it only when it still holds the refused token.

The environment revokes or expires the newest token, signs the login out, and makes the issuer unreachable. It also loses the reply to a redemption the issuer committed, fails a save, pauses a holder past its lease, and kills a process at any step. A dead or paused holder's lock file stays until a waiter breaks it.

## Laws

- **G1. A process rotates the saved login only when the gateway rejected that access token or that token is past its refresh deadline.** Inv `NoRedundantRotation`. Mutation `spec:always_rotate`, `code:always_rotate`. Test `replay:zeptos adopts a login rotated during its turn after one 401`.
- **G2. A process adopts a saved login only when that login is not past its refresh deadline.** Inv `AdoptOnlyLive`. Mutation `spec:adopt_expired`, `code:adopt_expired`. Test `replay:zeptos redeems a login rotated during its turn past its deadline after one 401`.
- **G3. The issuer receives a spent refresh token only when no process saved its successor, or from a holder paused past its lease after it checked the lock.** Inv `NoSpentRefresh`. Mutation `spec:decide_outside_lock`, `code:decide_outside_lock`. Test `replay:four zeptos processes share one login through one refresh`.
- **G4. The saved login disappears only after a sign-out, or after the issuer refused that login's own refresh token.** Inv `SignInOnlyWithCause`. Mutation `spec:delete_on_failure`, `code:delete_on_failure`. Test `replay:zeptos keeps a login whose refresh cannot reach the issuer`.
- **G5. Every process that is not killed ends with its request answered or failed, after at most one resend.** Property `Settles` under weak fairness of each process's steps. Mutation `spec:resend_forever`, `code:resend_forever`. Test `lab:login`.
- **G6. Two processes reach the issuer at once only when one of them lost its lock to a waiter after it checked the lock.** Inv `ExclusiveRedeem`. Mutation `spec:no_verify`, `code:ignore_lock_lost`. Test `lab:login`.

`check.tsv` adds two planted defects: `release_any` deletes a lock file that names another process and breaks G6, and `delete_unchecked` deletes a login another process saved after a refusal and breaks G4.

## What no client can close

A successor goes unsaved in four ways: a death or a pause between redeeming and saving, a reply lost after the issuer committed, and a failed save. No process holds the new refresh token afterwards, so the next rotation redeems a spent one. An issuer that rotates on every use, as the model's does, then revokes the login, and the user must run `zeptos login`.

A pause past the lease leaves one more window. A holder that checked the lock, then stopped longer than the stale age, may still send its refresh token after a waiter broke the lock and redeemed it. Only an issuer that fences stale requests closes it. G3 and G4 count these windows as their only causes, and the lost reply widens the original G3, which counted only a death.

The host reserves the reply's temporary file before it redeems, so a full disk fails the refresh first. Copy-on-write filesystems, such as APFS, may still need new blocks. A save that still fails resends with the new tokens, so the request succeeds.

## Liveness

G5 assumes weak fairness of each process's steps, so the model never meets an issuer that holds a request forever. The host bounds that in code: each issuer call ends after `issuer_wait_ms`, 20,000 ms, and the process then keeps the login as for an unreachable issuer (`post` in `src/host/login.zig`, commit `67157b4`).

## Decisions (jxom, {{date:2026-11-19}})

- **One rule for both lanes.** Without the lock two processes can redeem one refresh token, which signs the user out. One lock and the rule of G1 to G6 cover both lanes, so zeptos uses them for Claude and ChatGPT.
- **The lock is a leased advisory lock.** `<home>/claude.json.lock` and `chatgpt.json.lock` are advisory file locks, which the kernel drops when the holder dies.
- **A death between redeeming and saving costs a sign-in.** The next process redeems the spent token, the issuer revokes the login, and the user must run `zeptos login`.

## The lock file (jxom, {{date:2026-12-07}})

Node has no `flock`, so `zeptos` and Node also share `claude.node-lock` and `chatgpt.node-lock`, which a process creates exclusively after its `flock`. The kernel does not remove it when its holder dies.

- **The lock file names its owner.** The holder writes 16 random bytes in hex into it, and deletes it only while it still holds them.
- **The holder stamps the file before each issuer call.** It reads the file, checks its token, and writes it again, which moves the `mtime`. A holder that finds another token ends without redeeming (G6).
- **A waiter breaks a lock whose stamp is older than 25 s.** That is `issuer_wait_ms` plus 5,000 ms of slack, below the 30 s a waiter waits (`stale_ms`, `lock_wait_ms`). It renames the file to a name of its own and deletes it only when the renamed file is still stale.
- **Waiters back off.** A waiter polls after 20 ms, doubling up to 640 ms, each wait a random share from half to all of it, drawn from host entropy.
