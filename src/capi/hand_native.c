// What a native host needs of the hand protocol besides `zh_*` and `zs_*`, whose Wasm modules leave these out:
// the ledger of a brain's requests, the WebSocket of both sides, and a reader for a connection that many
// requests share. A JavaScript host has the WebSocket of its platform, and waits for one reply at a time.
//
// - `zh_ledger_open(calls)`: a ledger with a slot for each of `calls` requests. `zh_ledger_step(ledger, event,
//   call, value)` takes an event of `core.hands` and returns the move that follows, and both number as in
//   hand_native.blood. `zh_ledger_link` returns the number of the open connection, or 0 while it is down.
// - `zh_ack(ids, count)` and `zh_resume(ids, count)`: the frames for these request ids.
// - `zh_read(text)`: one frame of the hand, with its request id. Kind 1 is a reply whose JSON value is the text,
//   and kind 2 a refusal, with value 1 when the hand never received the request. Kind 3 is a callback, as
//   `{"name","input","call_id"}`. Kind 4 is the catalog, as `{"name","workspace","runtime_id","tools",
//   "resumable","cells"}`. Kind 0 is any other frame, and kind 5 bytes that are no frame.
// - `zh_output(value)`: what the model reads of a reply's value, and error 1 when the call failed. Kind 1 when
//   the value does not read.
// - `zh_socket_open(server, limit)`: the reading side of a WebSocket, which holds at most `limit` bytes.
//   `zh_socket_push` returns how many bytes it took, and the rest fits after `zh_socket_next` returned a message.
// - `zh_socket_next(socket)`: the next message. The kind is its opcode, 0 when it needs more bytes, or 255 when
//   the peer broke the protocol. The value is the opcode of a frame that the host owes the peer, whose payload
//   is the extra text, or 0.
// - `zh_socket_ended(socket)`: 1 when the peer may end its input now. `zh_socket_bye(socket)`: 1 when the host
//   sends a close, and 0 when one went out already.
// - `zh_socket_frame(opcode, key, payload)`: a whole frame, masked with the 4 bytes at `key` unless it is NULL.
// - `zh_socket_accept(key)`: the `Sec-WebSocket-Accept` of a key.
#include "shim.h"

typedef struct zh_result zh_result;
typedef struct zeptos_blood_handle zh_ledger;
typedef struct zeptos_blood_handle zh_socket;

#define BYTES(name) const uint8_t *name, size_t name##_len
#define TEXT_IN(name) const uint8_t *name, uint32_t name##_len
#define GIVEN(name) given(name, name##_len)
#define PASS(name) name, name##_len

uint64_t zeptos_blood_hand_native_ledger_open(uint32_t calls);
void zeptos_blood_hand_native_ledger_close(uint64_t ledger);
uint32_t zeptos_blood_hand_native_ledger_step(uint64_t ledger, uint32_t event, uint32_t call, uint64_t value);
uint32_t zeptos_blood_hand_native_ledger_link(uint64_t ledger);
uint32_t zeptos_blood_hand_native_ids(uint64_t reply, uint32_t resume, const uint64_t *ids, size_t count);
uint32_t zeptos_blood_hand_native_read(uint64_t reply, BYTES(text));
uint32_t zeptos_blood_hand_native_output(uint64_t reply, BYTES(value));
uint64_t zeptos_blood_hand_native_socket_open(uint32_t server, uint32_t limit);
void zeptos_blood_hand_native_socket_close(uint64_t socket);
uint32_t zeptos_blood_hand_native_socket_push(uint64_t socket, BYTES(bytes));
uint32_t zeptos_blood_hand_native_socket_next(uint64_t reply, uint64_t socket);
uint32_t zeptos_blood_hand_native_socket_ended(uint64_t socket);
uint32_t zeptos_blood_hand_native_socket_bye(uint64_t socket);
uint32_t zeptos_blood_hand_native_socket_frame(uint64_t reply, uint32_t opcode, BYTES(key), BYTES(payload));
uint32_t zeptos_blood_hand_native_socket_accept(uint64_t reply, BYTES(key));

uint64_t zh_result_id(const zh_result *r) { return r == NULL ? 0 : ((const struct zeptos_blood_result *)r)->id; }

zh_ledger *zh_ledger_open(uint32_t calls) {
  if (calls == 0) return NULL;
  uint64_t box = zeptos_blood_hand_native_ledger_open(calls);
  CHECK();
  return zeptos_blood_handle_new(box);
}

void zh_ledger_close(zh_ledger *ledger) {
  ACT(ledger != NULL, zeptos_blood_hand_native_ledger_close(zeptos_blood_handle_end(ledger)));
}

uint32_t zh_ledger_step(zh_ledger *ledger, uint32_t event, uint32_t call, uint64_t value) {
  NUMBER(ledger != NULL, zeptos_blood_hand_native_ledger_step(box_of(ledger), event, call, value));
}

uint32_t zh_ledger_link(const zh_ledger *ledger) {
  NUMBER(ledger != NULL, zeptos_blood_hand_native_ledger_link(box_of(ledger)));
}

static zh_result *ids_frame(uint32_t resume, const uint64_t *ids, uint32_t count) {
  if (ids == NULL && count != 0) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_ids(REPLY, resume, ids, count));
}

zh_result *zh_ack(const uint64_t *ids, uint32_t count) { return ids_frame(0, ids, count); }
zh_result *zh_resume(const uint64_t *ids, uint32_t count) { return ids_frame(1, ids, count); }

zh_result *zh_read(TEXT_IN(text)) {
  if (!GIVEN(text)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_read(REPLY, PASS(text)));
}

zh_result *zh_output(TEXT_IN(value)) {
  if (!GIVEN(value)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_output(REPLY, PASS(value)));
}

zh_socket *zh_socket_open(uint32_t server, uint32_t limit) {
  // The longest header and the longest control frame always fit.
  if (limit < 14 + 125) return NULL;
  uint64_t box = zeptos_blood_hand_native_socket_open(server, limit);
  CHECK();
  return zeptos_blood_handle_new(box);
}

void zh_socket_close(zh_socket *socket) {
  ACT(socket != NULL, zeptos_blood_hand_native_socket_close(zeptos_blood_handle_end(socket)));
}

uint32_t zh_socket_push(zh_socket *socket, TEXT_IN(bytes)) {
  NUMBER(socket != NULL && GIVEN(bytes), zeptos_blood_hand_native_socket_push(box_of(socket), PASS(bytes)));
}

zh_result *zh_socket_next(zh_socket *socket) {
  if (socket == NULL) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_socket_next(REPLY, box_of(socket)));
}

uint32_t zh_socket_ended(const zh_socket *socket) {
  NUMBER(socket != NULL, zeptos_blood_hand_native_socket_ended(box_of(socket)));
}

uint32_t zh_socket_bye(zh_socket *socket) {
  NUMBER(socket != NULL, zeptos_blood_hand_native_socket_bye(box_of(socket)));
}

zh_result *zh_socket_frame(uint32_t opcode, const uint8_t *key, TEXT_IN(payload)) {
  if (!GIVEN(payload)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_socket_frame(REPLY, opcode, key, key == NULL ? 0 : 4, PASS(payload)));
}

zh_result *zh_socket_accept(TEXT_IN(key)) {
  if (!GIVEN(key)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_native_socket_accept(REPLY, PASS(key)));
}
