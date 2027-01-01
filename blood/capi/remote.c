// The symbols of a session that several devices share, `zr_*`: a device's pending list and inbox, the
// files its prompts name, and the store server's rules. The host owns both stores and the HTTP. Times are
// wall clock milliseconds. A null device, a closed one and no memory left read as 0.
//
// - `zr_open(me, pending_limit, inbox_limit)` and `zr_close(device)`: a device for this process, whose
//   list holds 1 to 64 inputs.
// - `zr_add(device, command, ready)`: kind 0 with the pending row that adds a command, to append at
//   `zr_pending_length`, kind 1 when the list is full, kind 2 when the command is longer than a server
//   takes, or kind 3 when the list holds the request already. `ready` is 1 when the host sends it at once.
// - `zr_withdraw(device, request)`: the plan `refuse` with the row that takes back an input that no
//   attempt began, to append at `zr_pending_length`, or none.
// - `zr_pending_base(row)`: 1 when a reader of the pending list may start at the row, with
//   `zr_pending_begin(device, position)`.
// - `zr_pending(device, row)` and `zr_pending_length(device)`: reads the next pending row, and counts those
//   read.
// - `zr_start(device)`: the stored list was read to its end.
// - `zr_inbox_begin`, `zr_inbox` and `zr_inbox_length`: the same for the session's inbox, whose base rows
//   `zi_base` finds.
// - `zr_unclaimed(device)`: the messages that wait in the inbox.
// - `zr_holder(device, now)`: 0 when no process holds the session's lease, 2 when one does.
// - `zr_hold(device, holding)`: whether this device is the brain.
// - `zr_rows(device, from, count)`, `zr_copied(device, length)` and `zr_show(device, row)`: log rows read,
//   the copy's length, and a row the copy holds.
// - `zr_direct(device, id)`: the brain on this device admitted its own input.
// - `zr_deny(device, id, code)`: the server or the brain on this device refused the input.
// - `zr_again(device, row)`: the row that marks or ends an input, after rows of another process of the
//   device took its place.
// - `zr_next(device, now, current)`: the next step, with the inbox read to its end.
// - `zr_uploaded(device, id)`: the remote store holds the file that the last `upload` named.
// - `zr_file(data)`: the digest of a file from its base64, with its size in bytes as `value`. Kind 1 when
//   it is not base64.
// - `zr_route(method, path, query)`: the kind is the action, the text the session, a zero byte, and the
//   scope or topic, `value` the position to read from, and `id` the most rows. Actions are 0 not found, 1
//   invalid, 2 append, 3 read, 4 follow, 5 send, 6 wake, 7 publish, 8 subscribe and 9 socket.
// - `zr_place(namespace, scope)`: the scope in the server's store.
// - `zr_may_read(session, scope)` and `zr_may_append(session, scope, fence)`: 0 allowed, 1 forbidden, 2
//   allowed when the first row of `owner/<agent>` names the session, and 3 when the append is that row.
//
// A plan is a result whose kind is 0 none, 1 send, 2 admit, 3 wake, 4 drop, 5 refuse, 6 copy, 7 read, 8
// mark or 9 upload. `id` is the input. `value` is the rows to skip for copy, the position for read, and the
// rows of the file for upload. The text is the inbox row of send, the command of admit, the pending row of
// drop, refuse and mark, and the digest of upload.
#include "shim.h"

typedef struct zeptos_blood_handle zr_device;
typedef struct zr_result zr_result;

enum { FORBIDDEN = 1 };

#define FN(name) zeptos_blood_remote_##name
#define BYTES(name) const uint8_t *name, size_t name##_len
uint64_t FN(open)(BYTES(me), uint32_t pending, uint32_t inbox);
void FN(close)(uint64_t device);
uint32_t FN(add)(uint64_t reply, uint64_t device, BYTES(command), uint32_t ready);
uint32_t FN(withdraw)(uint64_t reply, uint64_t device, BYTES(request));
uint64_t FN(pending_base)(BYTES(row));
uint64_t FN(pending_begin)(uint64_t device, uint32_t position);
uint64_t FN(start)(uint64_t device);
uint64_t FN(pending_length)(uint64_t device);
uint64_t FN(pending)(uint64_t device, BYTES(row));
uint64_t FN(inbox_begin)(uint64_t device, uint32_t position);
uint64_t FN(inbox_length)(uint64_t device);
uint64_t FN(inbox)(uint64_t device, BYTES(row));
uint64_t FN(unclaimed)(uint64_t device);
uint64_t FN(holder)(uint64_t device, uint64_t now);
uint64_t FN(hold)(uint64_t device, uint32_t holding);
uint32_t FN(rows)(uint64_t reply, uint64_t device, uint32_t from, uint32_t count);
uint64_t FN(copied)(uint64_t device, uint32_t length);
uint32_t FN(show)(uint64_t reply, uint64_t device, BYTES(row));
uint32_t FN(direct)(uint64_t reply, uint64_t device, uint64_t id);
uint32_t FN(deny)(uint64_t reply, uint64_t device, uint64_t id, BYTES(code));
uint32_t FN(again)(uint64_t reply, uint64_t device, BYTES(row));
uint32_t FN(next)(uint64_t reply, uint64_t device, uint64_t now, uint32_t current);
uint64_t FN(uploaded)(uint64_t device, uint64_t id);
uint32_t FN(file)(uint64_t reply, BYTES(data));
uint32_t FN(route)(uint64_t reply, BYTES(method), BYTES(path), BYTES(query));
uint32_t FN(place)(uint64_t reply, BYTES(name), BYTES(scope));
uint64_t FN(copy_length)(uint64_t device);
uint32_t FN(files)(uint64_t reply, BYTES(command));
uint64_t FN(route_session)(BYTES(method), BYTES(path), BYTES(query));
uint64_t FN(may_read)(BYTES(session), BYTES(scope));
uint64_t FN(may_append)(BYTES(session), BYTES(scope), BYTES(fence));

MEMORY(zr)
TEXT(zr)
FIELD(zr, kind, uint32_t)
FIELD(zr, id, uint64_t)
FIELD(zr, value, uint32_t)

zr_device *EXPORT(zr_open)(const uint8_t *me, uint32_t len, uint32_t pending, uint32_t inbox) {
  if (!given(me, len)) return NULL;
  uint64_t box = FN(open)(me, len, pending, inbox);
  CHECK();
  zr_device *device = zeptos_blood_handle_new(box);
  if (device == NULL) FN(close)(box);
  return device;
}

void EXPORT(zr_close)(zr_device *device) {
  if (device == NULL) return;
  FN(close)(device->box);
  CHECK();
  zeptos_blood_drop(device, sizeof *device);
}

uint32_t EXPORT(zr_pending_base)(const uint8_t *row, uint32_t len) { NUMBER(given(row, len), FN(pending_base)(row, len)); }

void EXPORT(zr_pending_begin)(zr_device *device, uint32_t position) { ACT(device, FN(pending_begin)(device->box, position)); }
void EXPORT(zr_start)(zr_device *device) { ACT(device, FN(start)(device->box)); }
uint32_t EXPORT(zr_pending_length)(const zr_device *device) { NUMBER(device, FN(pending_length)(device->box)); }
uint32_t EXPORT(zr_pending)(zr_device *device, const uint8_t *row, uint32_t len) { NUMBER(device && given(row, len), FN(pending)(device->box, row, len)); }
void EXPORT(zr_inbox_begin)(zr_device *device, uint32_t position) { ACT(device, FN(inbox_begin)(device->box, position)); }
uint32_t EXPORT(zr_inbox_length)(const zr_device *device) { NUMBER(device, FN(inbox_length)(device->box)); }
uint32_t EXPORT(zr_inbox)(zr_device *device, const uint8_t *row, uint32_t len) { NUMBER(device && given(row, len), FN(inbox)(device->box, row, len)); }
uint32_t EXPORT(zr_unclaimed)(const zr_device *device) { NUMBER(device, FN(unclaimed)(device->box)); }
uint32_t EXPORT(zr_holder)(const zr_device *device, uint64_t now) { NUMBER(device, FN(holder)(device->box, now)); }
void EXPORT(zr_hold)(zr_device *device, uint32_t holding) { ACT(device, FN(hold)(device->box, holding)); }
void EXPORT(zr_copied)(zr_device *device, uint32_t length) { ACT(device, FN(copied)(device->box, length)); }
void EXPORT(zr_uploaded)(zr_device *device, uint64_t id) { ACT(device, FN(uploaded)(device->box, id)); }

zr_result *EXPORT(zr_add)(const zr_device *device, const uint8_t *command, uint32_t len, uint32_t ready) {
  if (device == NULL || !given(command, len)) return NULL;
  RESULT(zr_result, FN(add)(REPLY, device->box, command, len, ready));
}

zr_result *EXPORT(zr_withdraw)(const zr_device *device, const uint8_t *request, uint32_t len) {
  if (device == NULL || !given(request, len)) return NULL;
  RESULT(zr_result, FN(withdraw)(REPLY, device->box, request, len));
}

zr_result *EXPORT(zr_rows)(zr_device *device, uint32_t from, uint32_t count) {
  if (device == NULL) return NULL;
  RESULT(zr_result, FN(rows)(REPLY, device->box, from, count));
}

zr_result *EXPORT(zr_show)(zr_device *device, const uint8_t *row, uint32_t len) {
  if (device == NULL || !given(row, len)) return NULL;
  RESULT(zr_result, FN(show)(REPLY, device->box, row, len));
}

zr_result *EXPORT(zr_direct)(zr_device *device, uint64_t id) {
  if (device == NULL) return NULL;
  RESULT(zr_result, FN(direct)(REPLY, device->box, id));
}

zr_result *EXPORT(zr_deny)(zr_device *device, uint64_t id, const uint8_t *code, uint32_t len) {
  if (device == NULL || !given(code, len)) return NULL;
  RESULT(zr_result, FN(deny)(REPLY, device->box, id, code, len));
}

zr_result *EXPORT(zr_again)(const zr_device *device, const uint8_t *row, uint32_t len) {
  if (device == NULL || !given(row, len)) return NULL;
  RESULT(zr_result, FN(again)(REPLY, device->box, row, len));
}

zr_result *EXPORT(zr_next)(zr_device *device, uint64_t now, uint32_t current) {
  if (device == NULL) return NULL;
  RESULT(zr_result, FN(next)(REPLY, device->box, now, current));
}

zr_result *EXPORT(zr_file)(const uint8_t *data, uint32_t len) {
  if (!given(data, len)) return NULL;
  RESULT(zr_result, FN(file)(REPLY, data, len));
}

zr_result *EXPORT(zr_route)(const uint8_t *method, uint32_t method_len, const uint8_t *path, uint32_t path_len, const uint8_t *query, uint32_t query_len) {
  if (!given(method, method_len) || !given(path, path_len) || !given(query, query_len)) return NULL;
  RESULT(zr_result, FN(route)(REPLY, method, method_len, path, path_len, query, query_len));
}

zr_result *EXPORT(zr_place)(const uint8_t *name, uint32_t name_len, const uint8_t *scope, uint32_t scope_len) {
  if (!given(name, name_len) || !given(scope, scope_len)) return NULL;
  RESULT(zr_result, FN(place)(REPLY, name, name_len, scope, scope_len));
}

uint32_t EXPORT(zr_may_read)(const uint8_t *session, uint32_t session_len, const uint8_t *scope, uint32_t scope_len) {
  if (!given(session, session_len) || !given(scope, scope_len)) return FORBIDDEN;
  uint64_t verdict = FN(may_read)(session, session_len, scope, scope_len);
  if (LOST()) return FORBIDDEN;
  return verdict;
}

uint32_t EXPORT(zr_may_append)(const uint8_t *session, uint32_t session_len, const uint8_t *scope, uint32_t scope_len, const uint8_t *fence, uint32_t fence_len) {
  if (!given(session, session_len) || !given(scope, scope_len) || !given(fence, fence_len)) return FORBIDDEN;
  uint64_t verdict = FN(may_append)(session, session_len, scope, scope_len, fence, fence_len);
  if (LOST()) return FORBIDDEN;
  return verdict;
}

#if !defined(__wasm__)
// For a native host (bindings/zig/remote.zig).

// The rows that the device's copy of the log holds.
uint32_t zr_copy_length(const zr_device *device) { NUMBER(device, FN(copy_length)(device->box)); }

// The files that a command names without their data: for each the 64 digits of its digest, then its size in
// four bytes, the lowest first.
zr_result *zr_files(const uint8_t *command, uint32_t len) {
  if (!given(command, len)) return NULL;
  RESULT(zr_result, FN(files)(REPLY, command, len));
}

// The length of the session in the text of `zr_route`, for a session or a name that holds a zero byte.
uint32_t zr_route_session(const uint8_t *method, uint32_t method_len, const uint8_t *path, uint32_t path_len, const uint8_t *query, uint32_t query_len) {
  NUMBER(given(method, method_len) && given(path, path_len) && given(query, query_len), FN(route_session)(method, method_len, path, path_len, query, query_len));
}
#endif
