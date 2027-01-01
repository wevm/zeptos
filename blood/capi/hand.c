// The brain's hand frames, `zh_*`. The host owns the connection, writes what these functions return, and
// passes back each frame it reads. A null result means a wrong argument or no memory left.
//
// - `zh_call(id, resumable, harness, model, session, call_id, turn, host_context, name, input)`: the
//   `request` frame of a `Call`. Bit 0 of `resumable` says that the hand's catalog is resumable, and bit 1
//   marks a `Write` of a session without a past. `turn` counts the session's turns from 1.
// - `zh_cell(id, resumable, harness, model, session, call_id, turn, host_context, name, input,
//   host_tools)`: the same of an `Execute`, or of a `Wait` when `name` is `wait`, for a Code Mode call that
//   the hand runs as a cell. `host_tools` names the brain's host tools, one on each line.
// - `zh_callback_result(id, failed, text)`: the frame that answers `callback` frame `id`.
// - `zh_cell_step(id, resumable, session, run, op, at, payload, more, max_checks, memory_bytes)`,
//   `zh_cell_read(id, resumable, session, run, op, at)` and `zh_cell_drop(id, session, run, op)`: the frames
//   that drive a cell of the brain's engine in the hand's sandbox. `op` 0 drops every cell of the session.
// - `zh_cancel_turn(id, resumable, session)`: the `request` frame of a `CancelTurn`.
// - `zh_catalog(text)`: kind 0 for a `catalog` frame, with the hand's name as the text, its tool count as
//   the value, its workspace as the extra text, and error 1 when it runs no cells. Kind 1 for anything else.
// - `zh_reply(text, id)`: kind 0 for the reply to request `id`, with what the model reads and error 1 when
//   the call failed. Kind 1 for another frame, and kind 2 for bytes that are no frame or do not rebuild.
//   `zh_cell_reply` returns a cell's output JSON as the text, and `zh_value` the reply's JSON value.
// - `zh_offload_tool(hands)`: the `run_on_hand` tool for `[{"id","description"}]`, its description as the
//   text and its input's schema as the extra text.
// - `zh_offload_open(input, own, key)`: one call of it, with the model's input, the id of the hand that runs
//   the turn and a random `key`. `zh_offload_close` frees it.
// - `zh_offload_hand(call)`: the id of the hand to reach, or error 1 with the call's result.
// - `zh_offload_start(call, found, here, there)` and `zh_offload_next(call, failed, reply)`: the next step.
//   Kind 1 runs `sh.command` with the text as input on the turn's hand and kind 2 on the other, and its
//   reply goes to `zh_offload_next`. Kind 0 ends the call with its result. `found` is 0 when no such hand
//   answers, and `here` and `there` are the workspaces' directories.
#include "shim.h"

typedef struct zh_result zh_result;
typedef struct zeptos_blood_handle zh_offload;

#define BYTES(name) const uint8_t *name, size_t name##_len
#define TEXT_IN(name) const uint8_t *name, uint32_t name##_len
#define GIVEN(name) given(name, name##_len)
#define PASS(name) name, name##_len

uint32_t zeptos_blood_hand_call(uint64_t reply, uint64_t id, uint32_t bits, uint32_t cell, BYTES(harness), BYTES(model), BYTES(session), BYTES(call_id), uint32_t turn, BYTES(host_context), BYTES(name), BYTES(input), BYTES(host_tools));
uint32_t zeptos_blood_hand_callback_result(uint64_t reply, uint64_t id, uint32_t failed, BYTES(text));
uint32_t zeptos_blood_hand_cell_step(uint64_t reply, uint64_t id, uint32_t bits, BYTES(session), uint64_t run, uint64_t op, uint64_t at, BYTES(payload), uint32_t more, uint64_t max_checks, uint64_t memory_bytes);
uint32_t zeptos_blood_hand_cell_read(uint64_t reply, uint64_t id, uint32_t bits, BYTES(session), uint64_t run, uint64_t op, uint64_t at);
uint32_t zeptos_blood_hand_cell_drop(uint64_t reply, uint64_t id, BYTES(session), uint64_t run, uint64_t op);
uint32_t zeptos_blood_hand_cancel_turn(uint64_t reply, uint64_t id, uint32_t bits, BYTES(session));
uint32_t zeptos_blood_hand_catalog(uint64_t reply, BYTES(text));
uint32_t zeptos_blood_hand_reply(uint64_t reply, uint32_t what, BYTES(text), uint64_t id);
uint32_t zeptos_blood_hand_offload_tool(uint64_t reply, BYTES(hands));
uint64_t zeptos_blood_hand_offload_open(BYTES(input), BYTES(own), uint64_t key);
void zeptos_blood_hand_offload_close(uint64_t call);
uint32_t zeptos_blood_hand_offload_hand(uint64_t reply, uint64_t call);
uint32_t zeptos_blood_hand_offload_start(uint64_t reply, uint64_t call, uint32_t found, BYTES(here), BYTES(there), BYTES(script));
uint32_t zeptos_blood_hand_offload_next(uint64_t reply, uint64_t call, uint32_t failed, BYTES(text), BYTES(script));

// The copy of src/core/offload.sh.
static const uint8_t script[] = {
#embed "offload.sh.inc"
};

// What `zeptos_blood_hand_reply` reads, as `Read` in hand.blood.
enum { OUTPUT, CELL, VALUE };

MEMORY(zh)
TEXT(zh)
EXTRA(zh)
FIELD(zh, kind, uint32_t)
FIELD(zh, value, uint32_t)
FIELD(zh, error, uint32_t)

uint32_t EXPORT(zh_result_extra)(const zh_result *r) { return zh_result_extra_ptr(r) != NULL; }

zh_result *EXPORT(zh_call)(uint64_t id, uint32_t resumable, TEXT_IN(harness), TEXT_IN(model), TEXT_IN(session), TEXT_IN(call_id), uint32_t turn, TEXT_IN(host_context), TEXT_IN(name), TEXT_IN(input)) {
  if (!GIVEN(harness) || !GIVEN(model) || !GIVEN(session) || !GIVEN(call_id) || !GIVEN(host_context) || !GIVEN(name) || !GIVEN(input)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_call(REPLY, id, resumable, 0, PASS(harness), PASS(model), PASS(session), PASS(call_id), turn, PASS(host_context), PASS(name), PASS(input), NULL, 0));
}

zh_result *EXPORT(zh_cell)(uint64_t id, uint32_t resumable, TEXT_IN(harness), TEXT_IN(model), TEXT_IN(session), TEXT_IN(call_id), uint32_t turn, TEXT_IN(host_context), TEXT_IN(name), TEXT_IN(input), TEXT_IN(host_tools)) {
  if (!GIVEN(harness) || !GIVEN(model) || !GIVEN(session) || !GIVEN(call_id) || !GIVEN(host_context) || !GIVEN(name) || !GIVEN(input) || !GIVEN(host_tools)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_call(REPLY, id, resumable, 1, PASS(harness), PASS(model), PASS(session), PASS(call_id), turn, PASS(host_context), PASS(name), PASS(input), PASS(host_tools)));
}

zh_result *EXPORT(zh_callback_result)(uint64_t id, uint32_t failed, TEXT_IN(text)) {
  if (!GIVEN(text)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_callback_result(REPLY, id, failed, PASS(text)));
}

zh_result *EXPORT(zh_cell_step)(uint64_t id, uint32_t resumable, TEXT_IN(session), uint64_t run, uint64_t op, uint64_t at, TEXT_IN(payload), uint32_t more, uint64_t max_checks, uint64_t memory_bytes) {
  if (!GIVEN(session) || !GIVEN(payload) || run == 0) return NULL;
  RESULT(zh_result, zeptos_blood_hand_cell_step(REPLY, id, resumable, PASS(session), run, op, at, PASS(payload), more, max_checks, memory_bytes));
}

zh_result *EXPORT(zh_cell_read)(uint64_t id, uint32_t resumable, TEXT_IN(session), uint64_t run, uint64_t op, uint64_t at) {
  if (!GIVEN(session) || run == 0) return NULL;
  RESULT(zh_result, zeptos_blood_hand_cell_read(REPLY, id, resumable, PASS(session), run, op, at));
}

zh_result *EXPORT(zh_cell_drop)(uint64_t id, TEXT_IN(session), uint64_t run, uint64_t op) {
  if (!GIVEN(session) || run == 0) return NULL;
  RESULT(zh_result, zeptos_blood_hand_cell_drop(REPLY, id, PASS(session), run, op));
}

zh_result *EXPORT(zh_cancel_turn)(uint64_t id, uint32_t resumable, TEXT_IN(session)) {
  if (!GIVEN(session)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_cancel_turn(REPLY, id, resumable, PASS(session)));
}

zh_result *EXPORT(zh_catalog)(TEXT_IN(text)) {
  if (!GIVEN(text)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_catalog(REPLY, PASS(text)));
}

static zh_result *read_reply(uint32_t what, TEXT_IN(text), uint64_t id) {
  if (!GIVEN(text)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_reply(REPLY, what, PASS(text), id));
}

zh_result *EXPORT(zh_reply)(TEXT_IN(text), uint64_t id) { return read_reply(OUTPUT, PASS(text), id); }
zh_result *EXPORT(zh_cell_reply)(TEXT_IN(text), uint64_t id) { return read_reply(CELL, PASS(text), id); }
zh_result *EXPORT(zh_value)(TEXT_IN(text), uint64_t id) { return read_reply(VALUE, PASS(text), id); }

zh_result *EXPORT(zh_offload_tool)(TEXT_IN(hands)) {
  if (!GIVEN(hands)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_offload_tool(REPLY, PASS(hands)));
}

zh_offload *EXPORT(zh_offload_open)(TEXT_IN(input), TEXT_IN(own), uint64_t key) {
  if (!GIVEN(input) || !GIVEN(own)) return NULL;
  uint64_t box = zeptos_blood_hand_offload_open(PASS(input), PASS(own), key);
  CHECK();
  return zeptos_blood_handle_new(box);
}

void EXPORT(zh_offload_close)(zh_offload *call) {
  if (call == NULL) return;
  zeptos_blood_hand_offload_close(call->box);
  CHECK();
  zeptos_blood_drop(call, sizeof *call);
}

zh_result *EXPORT(zh_offload_hand)(const zh_offload *call) {
  if (call == NULL) return NULL;
  RESULT(zh_result, zeptos_blood_hand_offload_hand(REPLY, call->box));
}

zh_result *EXPORT(zh_offload_start)(zh_offload *call, uint32_t found, TEXT_IN(here), TEXT_IN(there)) {
  if (call == NULL || (found != 0 && (!GIVEN(here) || !GIVEN(there)))) return NULL;
  RESULT(zh_result, zeptos_blood_hand_offload_start(REPLY, call->box, found, PASS(here), PASS(there), script, sizeof script));
}

zh_result *EXPORT(zh_offload_next)(zh_offload *call, uint32_t failed, TEXT_IN(text)) {
  if (call == NULL || !GIVEN(text)) return NULL;
  RESULT(zh_result, zeptos_blood_hand_offload_next(REPLY, call->box, failed, PASS(text), script, sizeof script));
}
