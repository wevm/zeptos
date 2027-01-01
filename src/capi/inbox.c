// The symbols of a session's inbox and lease rows, `zi_*`. The host owns the store: it reads rows into
// `zi_ingest`, appends the rows this library writes with the length it names, and ingests each row it
// appended. Times are wall clock milliseconds. A null log, a closed one and no memory left read as 0.
//
// - `zi_open(me, limit)` and `zi_close(log)`: a log for this process, `me` its id in lease rows and
//   `limit` the most messages that wait unclaimed.
// - `zi_identify(log, host, pid)`: names this process's machine and process in its lease rows.
// - `zi_base(row)`: 1 when the row is a lease row with `open`, where a reader may start, and
//   `zi_begin(log, position)` starts there.
// - `zi_length(log)`: the rows ingested, the length the next append names.
// - `zi_ingest(log, row)`: reads the next row.
// - `zi_holder(log, now)`: 0 when no process holds the lease, 1 this one, 2 another.
// - `zi_probe(log, now)`: the holder's pid when another process on this machine holds the lease, or 0.
// - `zi_may_lease(log, now, dead)`: 1 when this process may take the lease, `dead` 1 when the probed
//   holder no longer runs.
// - `zi_lease_row(log, until)`: this process's lease row until `until`, 0 to release.
// - `zi_owned(log)`: after its lease row was ingested, 1 while no other process's lease row followed.
// - `zi_crashes(log)`: the holders that stopped in the middle of the open turn.
// - `zi_storing(log, head)`: the host is about to store a journal record that starts with the 16 bytes
//   at `head`. 1 when it writes its lease row again first, since the record opens a turn and the row
//   counts crashes from before it.
// - `zi_next(log)`: the seq of the oldest message that waits, or 0.
// - `zi_claim_row(log, seq)` and `zi_answer_row(log, seq, text)`: the rows of a claim and an answer.
// - `zi_claimed(log, seq)`: after the claim row was ingested, kind 0 with the command when this process
//   holds the claim, or kind 1 when a withdraw came first. An empty command means the host reads row
//   `seq - 1` and passes it to `zi_body(log, seq, row)`, which returns the command.
// - `zi_existing(log, known)`: 1 when a claimed message is answered `existing`.
// - `zi_answered(log)`: after an answer row was ingested.
// - `zi_quiet(log)`: 1 when the owner may release the lease.
// - `zi_send(log, command, now)`: the sender's next step. Kind 0 appends the text at length `value`, then
//   the host calls `zi_sent(log, expected)`. Kind 1 waits about 100 ms. Kind 2 is the owner's answer as
//   the text. Kind 3 is inbox-full. Kind 4 means no process holds the lease, with value 0 for unowned, 1
//   for withdrawn, and 2 for lost.
#include "shim.h"

typedef struct zeptos_blood_handle zi_log;
typedef struct zi_result zi_result;

#define FN(name) zeptos_blood_inbox_##name
uint64_t FN(open)(const uint8_t *me, size_t len, uint32_t limit);
void FN(close)(uint64_t log);
uint64_t FN(identify)(uint64_t log, const uint8_t *host, size_t len, uint32_t pid);
uint64_t FN(begin)(uint64_t log, uint32_t position);
uint64_t FN(base)(const uint8_t *row, size_t len);
uint64_t FN(length)(uint64_t log);
uint64_t FN(ingest)(uint64_t log, const uint8_t *row, size_t len);
uint64_t FN(holder)(uint64_t log, uint64_t now);
uint64_t FN(probe)(uint64_t log, uint64_t now);
uint64_t FN(may_lease)(uint64_t log, uint64_t now, uint32_t dead);
uint32_t FN(lease_row)(uint64_t reply, uint64_t log, uint64_t until);
uint64_t FN(owned)(uint64_t log);
uint64_t FN(crashes)(uint64_t log);
uint64_t FN(storing)(uint64_t log, const uint8_t *head, size_t len);
uint64_t FN(next)(uint64_t log);
uint32_t FN(claim_row)(uint64_t reply, uint64_t log, uint64_t seq);
uint32_t FN(claimed)(uint64_t reply, uint64_t log, uint64_t seq);
uint32_t FN(body)(uint64_t reply, uint64_t log, uint64_t seq, const uint8_t *row, size_t len);
uint64_t FN(existing)(uint64_t log, uint32_t known);
uint32_t FN(answer_row)(uint64_t reply, uint64_t seq, const uint8_t *text, size_t len);
uint64_t FN(answered)(uint64_t log);
uint64_t FN(quiet)(uint64_t log);
uint32_t FN(send)(uint64_t reply, uint64_t log, const uint8_t *command, size_t len, uint64_t now);
uint64_t FN(sent)(uint64_t log, uint32_t expected);
uint64_t FN(unclaimed)(uint64_t log);
uint32_t FN(look)(uint64_t reply, uint64_t log);
uint32_t FN(step)(uint64_t reply, uint32_t limit, uint32_t active, uint32_t flags, uint32_t event, uint32_t a, uint32_t b, const uint64_t *seqs, size_t count);

MEMORY(zi)
TEXT(zi)
FIELD(zi, kind, uint32_t)
FIELD(zi, value, uint32_t)

zi_log *EXPORT(zi_open)(const uint8_t *me, uint32_t len, uint32_t limit) {
  if (!given(me, len)) return NULL;
  uint64_t box = FN(open)(me, len, limit);
  CHECK();
  zi_log *log = zeptos_blood_handle_new(box);
  if (log == NULL) FN(close)(box);
  return log;
}

void EXPORT(zi_close)(zi_log *log) {
  if (log == NULL) return;
  FN(close)(log->box);
  CHECK();
  zeptos_blood_drop(log, sizeof *log);
}

uint32_t EXPORT(zi_base)(const uint8_t *row, uint32_t len) { NUMBER(given(row, len), FN(base)(row, len)); }

uint32_t EXPORT(zi_identify)(zi_log *log, const uint8_t *host, uint32_t len, uint32_t pid) { NUMBER(log && given(host, len), FN(identify)(log->box, host, len, pid)); }
void EXPORT(zi_begin)(zi_log *log, uint32_t position) { ACT(log, FN(begin)(log->box, position)); }
uint32_t EXPORT(zi_length)(const zi_log *log) { NUMBER(log, FN(length)(log->box)); }
uint32_t EXPORT(zi_ingest)(zi_log *log, const uint8_t *row, uint32_t len) { NUMBER(log && given(row, len), FN(ingest)(log->box, row, len)); }
uint32_t EXPORT(zi_holder)(const zi_log *log, uint64_t now) { NUMBER(log, FN(holder)(log->box, now)); }
uint32_t EXPORT(zi_probe)(const zi_log *log, uint64_t now) { NUMBER(log, FN(probe)(log->box, now)); }
uint32_t EXPORT(zi_may_lease)(const zi_log *log, uint64_t now, uint32_t dead) { NUMBER(log, FN(may_lease)(log->box, now, dead)); }
uint32_t EXPORT(zi_owned)(zi_log *log) { NUMBER(log, FN(owned)(log->box)); }
uint32_t EXPORT(zi_crashes)(const zi_log *log) { NUMBER(log, FN(crashes)(log->box)); }
uint32_t EXPORT(zi_storing)(zi_log *log, const uint8_t *head) { NUMBER(log && head, FN(storing)(log->box, head, 16)); }
uint64_t EXPORT(zi_next)(const zi_log *log) { NUMBER(log, FN(next)(log->box)); }
uint32_t EXPORT(zi_existing)(zi_log *log, uint32_t known) { NUMBER(log, FN(existing)(log->box, known)); }
void EXPORT(zi_answered)(zi_log *log) { ACT(log, FN(answered)(log->box)); }
uint32_t EXPORT(zi_quiet)(zi_log *log) { NUMBER(log, FN(quiet)(log->box)); }
void EXPORT(zi_sent)(zi_log *log, uint32_t expected) { ACT(log, FN(sent)(log->box, expected)); }

zi_result *EXPORT(zi_lease_row)(const zi_log *log, uint64_t until) {
  if (log == NULL) return NULL;
  RESULT(zi_result, FN(lease_row)(REPLY, log->box, until));
}

zi_result *EXPORT(zi_claim_row)(zi_log *log, uint64_t seq) {
  if (log == NULL) return NULL;
  RESULT(zi_result, FN(claim_row)(REPLY, log->box, seq));
}

zi_result *EXPORT(zi_claimed)(zi_log *log, uint64_t seq) {
  if (log == NULL) return NULL;
  RESULT(zi_result, FN(claimed)(REPLY, log->box, seq));
}

zi_result *EXPORT(zi_body)(zi_log *log, uint64_t seq, const uint8_t *row, uint32_t len) {
  if (log == NULL || !given(row, len)) return NULL;
  RESULT(zi_result, FN(body)(REPLY, log->box, seq, row, len));
}

zi_result *EXPORT(zi_answer_row)(const zi_log *log, uint64_t seq, const uint8_t *text, uint32_t len) {
  if (log == NULL || !given(text, len)) return NULL;
  RESULT(zi_result, FN(answer_row)(REPLY, seq, text, len));
}

zi_result *EXPORT(zi_send)(zi_log *log, const uint8_t *command, uint32_t len, uint64_t now) {
  if (log == NULL || !given(command, len)) return NULL;
  RESULT(zi_result, FN(send)(REPLY, log->box, command, len, now));
}

#if !defined(__wasm__)
// Where a log stands, for a native host (bindings/zig/inbox.zig).
typedef struct {
  // When the last lease row ends the lease, or 0.
  uint64_t until;
  uint32_t length;
  // What this process is: idle 0, waiting 1, owning 2 or done 3.
  uint32_t role;
} zi_state;

void zi_look(const zi_log *log, zi_state *out) {
  *out = (zi_state){0};
  if (log == NULL) return;
  struct zeptos_blood_result r = {0};
  FN(look)((uint64_t)(uintptr_t)&r, log->box);
  CHECK();
  *out = (zi_state){.until = r.id, .length = r.value, .role = r.kind};
}

// The messages that wait.
uint32_t zi_unclaimed(const zi_log *log) { NUMBER(log, FN(unclaimed)(log->box)); }

// One process's side of an inbox that a native host keeps in files, without a log
// (bindings/zig/host/inbox.zig).
typedef struct {
  // The most messages that wait unclaimed.
  uint32_t limit;
  // The messages that this owner claimed and has not answered.
  uint32_t active;
  // The role as in `zi_state`, then 4 when this owner served its own request, and 8 when it read its
  // message as lost.
  uint32_t flags;
} zi_core;

// Gives the core an event of `core.inbox` and returns the number of its plan. The events: 0 tried the
// lease, `a` 1 when it holds it and `b` 1 when an owner claimed its message. 1 found the lease held with
// `a` messages waiting. 2 polled, `a` 1 for an answer. 3 is stranded. 4 listed the `count` messages at
// `seqs`. 5 handles a request, `a` 1 for its own and `b` 1 for one that the journal holds. 6 answered. 7
// asks to release with `a` messages waiting. 8 lost the lease. The plans: none 0, own 1, withdraw 2, lost
// 3, enqueue 4, inbox-full 5, try the lease 6, again 7, done 8, claim the message at `claim` 9, admit 10,
// existing 11, release 12 and stop 13.
uint32_t zi_step(zi_core *core, uint32_t event, uint32_t a, uint32_t b, const uint64_t *seqs, uint32_t count, uint64_t *claim) {
  if (core == NULL || claim == NULL || (seqs == NULL && count != 0)) return 0;
  struct zeptos_blood_result r = {0};
  uint32_t known = FN(step)((uint64_t)(uintptr_t)&r, core->limit, core->active, core->flags, event, a, b, seqs, count);
  CHECK();
  if (known == 0) return 0;
  core->active = r.value;
  core->flags = r.error;
  *claim = r.id;
  return r.kind;
}
#endif
