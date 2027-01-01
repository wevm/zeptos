// `zeptos_trace`, which only a traced library has: what the engine fed its cores since the last call, one JSON line for each step.
#include "shim.h"

uint32_t zeptos_blood_engine_trace(uint64_t box, uint64_t reply);

// The first field of `struct handle` in engine.c is the engine's box. The caller frees the result with `zeptos_trace_free`.
struct zeptos_blood_result *zeptos_trace(void *engine, const uint8_t **records, size_t *len) {
  struct zeptos_blood_result *result = zeptos_blood_result_new();
  if (result == NULL) return NULL;
  uint32_t done = zeptos_blood_engine_trace(*(const uint64_t *)engine, (uint64_t)(uintptr_t)result);
  CHECK();
  if (done == 0) {
    zeptos_blood_result_free(result);
    return NULL;
  }
  *records = result->text;
  *len = result->len;
  return result;
}

void zeptos_trace_free(struct zeptos_blood_result *result) { zeptos_blood_result_free(result); }
