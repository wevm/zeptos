// What tests/engine/engine.zig reads of the Blood engine past zeptos.h. Only the library of tests/engine/library.sh has it.
#include "shim.h"

uint32_t zeptos_blood_engine_internals(uint64_t box, uint64_t reply);
int32_t zeptos_blood_engine_refusal(uint32_t queue, uint32_t model_calls);

// Returns the state of tests/engine/internals.blood, which `zeptos_internals_free` releases. A handle of engine.c starts with its box.
struct zeptos_blood_result *zeptos_internals(const void *engine, const uint8_t **at, size_t *len) {
  struct zeptos_blood_result *r = zeptos_blood_result_new();
  if (r == NULL) return NULL;
  uint32_t done = zeptos_blood_engine_internals(*(const uint64_t *)engine, (uint64_t)(uintptr_t)r);
  CHECK();
  if (done == 0) {
    zeptos_blood_result_free(r);
    return NULL;
  }
  *at = r->text;
  *len = r->len;
  return r;
}

void zeptos_internals_free(struct zeptos_blood_result *r) { zeptos_blood_result_free(r); }

int32_t zeptos_open_refusal(uint32_t queue, uint32_t model_calls) {
  int32_t status = zeptos_blood_engine_refusal(queue, model_calls);
  CHECK();
  return status;
}

// The records of tests/engine/chat.blood for the stream `body`, released as above.
uint32_t zeptos_blood_chat_records(uint64_t reply, uint64_t first, uint64_t rest, const uint8_t *body, size_t len);

struct zeptos_blood_result *zeptos_chat_records(size_t first, size_t rest, const uint8_t *body, size_t body_len, const uint8_t **at, size_t *len) {
  struct zeptos_blood_result *r = zeptos_blood_result_new();
  if (r == NULL) return NULL;
  uint32_t done = zeptos_blood_chat_records((uint64_t)(uintptr_t)r, first, rest, body, body_len);
  CHECK();
  if (done == 0) {
    zeptos_blood_result_free(r);
    return NULL;
  }
  *at = r->text;
  *len = r->len;
  return r;
}
