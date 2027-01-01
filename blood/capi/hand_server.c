// The hand server's decisions, `zs_*`. The host owns the connection and runs each call on its workspace. It
// passes each frame it reads here and carries out what comes back. A null result means a wrong argument or
// no memory left.
//
// - `zs_server_open(options)`: a server from the JSON `{name, workspace, platform, os_version, shell, is_git,
//   runtime_id, pricing, cells, steps, kept_bytes}`, where `pricing` is a rules file's text or null. `steps`
//   and `kept_bytes` may be left out. Null when they do not read. `zs_server_close` frees it.
// - `zs_server_pricing_error(text)`: kind 1 for a rules file that reads, or kind 0 with the text of its error.
// - `zs_server_catalog(server)`: the `catalog` frame.
// - `zs_server_receive(server, text)`: what to do with one frame from the brain, as the JSON that
//   blood/hand/action.blood writes: `send`, `start`, `stop`, `after` and `cell`.
// - `zs_server_finish(server, call, ran)`: the reply frame of `call`, the JSON that `receive` returned, which
//   ended as `ran`: `{"output","is_error","notices"}`, `{"notices","busy"}`, `{"value"}`, `{"refused"}` or
//   `{"cancelled":true}`.
// - `zs_server_stamp(server, text)`: the frame as it goes to the wire, with its charge.
// - `zs_server_cell_answer(server, op, status, text)`: cell operation `op`, a decimal string, ended with
//   `status` and `text`. The result is an action.
// - `zs_server_disconnected(server)`: the connection ended. The action's `cell` stops what its cells ran.
#include "shim.h"

typedef struct zs_result zs_result;
typedef struct zeptos_blood_handle zs_server;

#define BYTES(name) const uint8_t *name, size_t name##_len
#define TEXT_IN(name) const uint8_t *name, uint32_t name##_len
#define GIVEN(name) given(name, name##_len)
#define PASS(name) name, name##_len

uint64_t zeptos_blood_hand_server_open(BYTES(options));
void zeptos_blood_hand_server_close(uint64_t server);
uint32_t zeptos_blood_hand_server_pricing_error(uint64_t reply, BYTES(text));
uint32_t zeptos_blood_hand_server_catalog(uint64_t reply, uint64_t server, BYTES(definitions));
uint32_t zeptos_blood_hand_server_receive(uint64_t reply, uint64_t server, BYTES(text));
uint32_t zeptos_blood_hand_server_finish(uint64_t reply, uint64_t server, BYTES(call), BYTES(ran));
uint32_t zeptos_blood_hand_server_stamp(uint64_t reply, uint64_t server, BYTES(text));
uint32_t zeptos_blood_hand_server_cell_answer(uint64_t reply, uint64_t server, BYTES(op), uint32_t status, BYTES(text));
uint32_t zeptos_blood_hand_server_disconnected(uint64_t reply, uint64_t server);

// The copy of src/hand/tools.json.
static const uint8_t definitions[] = {
#embed "hand_tools.json.inc"
};

MEMORY(zs)
TEXT(zs)
FIELD(zs, kind, uint32_t)
FIELD(zs, error, uint32_t)

zs_server *EXPORT(zs_server_open)(TEXT_IN(options)) {
  if (!GIVEN(options)) return NULL;
  uint64_t box = zeptos_blood_hand_server_open(PASS(options));
  CHECK();
  return zeptos_blood_handle_new(box);
}

void EXPORT(zs_server_close)(zs_server *server) {
  ACT(server != NULL, zeptos_blood_hand_server_close(zeptos_blood_handle_end(server)));
}

zs_result *EXPORT(zs_server_pricing_error)(TEXT_IN(text)) {
  if (!GIVEN(text)) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_pricing_error(REPLY, PASS(text)));
}

zs_result *EXPORT(zs_server_catalog)(zs_server *server) {
  if (server == NULL) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_catalog(REPLY, box_of(server), definitions, sizeof definitions));
}

zs_result *EXPORT(zs_server_receive)(zs_server *server, TEXT_IN(text)) {
  if (server == NULL || !GIVEN(text)) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_receive(REPLY, box_of(server), PASS(text)));
}

zs_result *EXPORT(zs_server_finish)(zs_server *server, TEXT_IN(call), TEXT_IN(ran)) {
  if (server == NULL || !GIVEN(call) || !GIVEN(ran)) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_finish(REPLY, box_of(server), PASS(call), PASS(ran)));
}

zs_result *EXPORT(zs_server_stamp)(zs_server *server, TEXT_IN(text)) {
  if (server == NULL || !GIVEN(text)) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_stamp(REPLY, box_of(server), PASS(text)));
}

zs_result *EXPORT(zs_server_cell_answer)(zs_server *server, TEXT_IN(op), uint32_t status, TEXT_IN(text)) {
  if (server == NULL || !GIVEN(op) || !GIVEN(text)) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_cell_answer(REPLY, box_of(server), PASS(op), status, PASS(text)));
}

zs_result *EXPORT(zs_server_disconnected)(zs_server *server) {
  if (server == NULL) return NULL;
  RESULT(zs_result, zeptos_blood_hand_server_disconnected(REPLY, box_of(server)));
}
