// The memory behind the results and arguments that a host holds.
#include "shim.h"

void *zeptos_blood_take(size_t size) {
#if defined(__wasm__)
  return blood_alloc(size, 16);
#else
  return malloc(size);
#endif
}

void zeptos_blood_drop(void *at, size_t size) {
  if (at == NULL) return;
#if defined(__wasm__)
  blood_free(at, size);
#else
  (void)size;
  free(at);
#endif
}

// Returns 1 when memory ran out, and ends the process for any other trap.
uint32_t zeptos_blood_stop(void) {
#if defined(__wasm__)
  __builtin_trap();
#else
  // `std.rt.TRAP_ARENA_OUT_OF_MEMORY`.
  if (zeptos_last_trap_code() == 7) return 1;
  const char *text = zeptos_last_trap_msg();
  fprintf(stderr, "zeptos: %s\n", text == NULL ? "trap" : text);
  abort();
#endif
}

struct zeptos_blood_result *zeptos_blood_result_new(void) {
  struct zeptos_blood_result *r = zeptos_blood_take(sizeof *r);
  if (r != NULL) *r = (struct zeptos_blood_result){0};
  return r;
}

void zeptos_blood_result_free(struct zeptos_blood_result *r) {
  if (r == NULL) return;
  zeptos_blood_drop(r->text, r->len == 0 ? 1 : r->len);
  zeptos_blood_drop(r->extra, r->extra_len == 0 ? 1 : r->extra_len);
  zeptos_blood_drop(r, sizeof *r);
}

uint64_t zeptos_blood_handle_end(struct zeptos_blood_handle *h) {
  if (h == NULL) return 0;
  uint64_t box = h->box;
  // A handle that the host uses again finds no box.
  h->box = 0;
  zeptos_blood_drop(h, sizeof *h);
  return box;
}

// Copies `bytes` into memory that `at` and `size` name. Returns 0 when no memory is left. An empty text
// has an address too, since a host reads a NULL one as no result.
static uint32_t copy_out(uint8_t **at, uint32_t *size, const uint8_t *bytes, size_t len) {
  if (len > UINT32_MAX) return 0;
  uint8_t *text = zeptos_blood_take(len == 0 ? 1 : len);
  if (text == NULL) return 0;
  if (len > 0) memcpy(text, bytes, len);
  *at = text;
  *size = (uint32_t)len;
  return 1;
}

uint32_t zeptos_blood_give(uint64_t reply, const uint8_t *bytes, size_t len) {
  struct zeptos_blood_result *r = (struct zeptos_blood_result *)(uintptr_t)reply;
  return copy_out(&r->text, &r->len, bytes, len);
}

uint32_t zeptos_blood_give_extra(uint64_t reply, const uint8_t *bytes, size_t len) {
  struct zeptos_blood_result *r = (struct zeptos_blood_result *)(uintptr_t)reply;
  return copy_out(&r->extra, &r->extra_len, bytes, len);
}

void zeptos_blood_mark(uint64_t reply, uint32_t kind, uint32_t value, uint32_t error, uint64_t id) {
  struct zeptos_blood_result *r = (struct zeptos_blood_result *)(uintptr_t)reply;
  r->kind = kind;
  r->value = value;
  r->error = error;
  r->id = id;
}

struct zeptos_blood_handle *zeptos_blood_handle_new(uint64_t box) {
  if (box == 0) return NULL;
  struct zeptos_blood_handle *h = zeptos_blood_take(sizeof *h);
  if (h != NULL) *h = (struct zeptos_blood_handle){.box = box};
  return h;
}
