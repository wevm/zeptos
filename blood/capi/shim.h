// What every C file of the library shares: results, the checks of a host's pointers, and memory.
//
// A result belongs to the host from the call that returns it to its `_result_free`. Blood fills one
// through `zeptos_blood_give` and `zeptos_blood_mark`. No memory left, a wrong argument and bytes that
// do not read all give NULL.
#ifndef ZEPTOS_SHIM_H
#define ZEPTOS_SHIM_H

#include <stddef.h>
#include <stdint.h>

#if defined(__wasm__)
#define EXPORT(name) __attribute__((export_name(#name))) name
extern void *blood_alloc(size_t size, size_t align);
extern void blood_free(void *at, size_t size);
#define memcpy __builtin_memcpy
// A trap in a Wasm module ends the call by itself.
#define CHECK() do {} while (0)
#define LOST() 0
#else
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define EXPORT(name) name
extern int32_t zeptos_last_trap_code(void);
extern const char *zeptos_last_trap_msg(void);
// A call of Blood that traps returns 0. Out of memory, the object that the call worked on is gone, its handle stays empty, and the
// host gets NULL, 0 or an error. Any other trap means that the core broke an invariant, so the process ends, as a failed
// assertion does.
#define CHECK() do { if (zeptos_last_trap_code() != 0) zeptos_blood_stop(); } while (0)
// Whether memory ran out in the last call, for a function whose 0 is an answer.
#define LOST() (zeptos_last_trap_code() != 0 && zeptos_blood_stop())
#define EXTRA(prefix) \
  const uint8_t *EXPORT(prefix##_result_extra_ptr)(const prefix##_result *r) { return r == NULL ? NULL : ((const struct zeptos_blood_result *)r)->extra; } \
  uint32_t EXPORT(prefix##_result_extra_len)(const prefix##_result *r) { return r == NULL ? 0 : ((const struct zeptos_blood_result *)r)->extra_len; }

#endif

void *zeptos_blood_take(size_t size);
void zeptos_blood_drop(void *at, size_t size);
uint32_t zeptos_blood_stop(void);

struct zeptos_blood_result {
  uint8_t *text;
  uint32_t len;
  uint32_t kind;
  uint32_t value;
  uint32_t error;
  uint64_t id;
  // A second text, or NULL for none.
  uint8_t *extra;
  uint32_t extra_len;
};

struct zeptos_blood_result *zeptos_blood_result_new(void);
void zeptos_blood_result_free(struct zeptos_blood_result *r);

// What a host holds of an object that lives between calls: the box of `std.hot` with the object.
struct zeptos_blood_handle {
  uint64_t box;
#if !defined(__wasm__)
  // What a native host finds again when the library calls it.
  void *host;
#endif
};

// Returns NULL for no box. Returns the box of a handle that ends, or 0 for NULL.
struct zeptos_blood_handle *zeptos_blood_handle_new(uint64_t box);
uint64_t zeptos_blood_handle_end(struct zeptos_blood_handle *h);

static inline uint64_t box_of(const void *h) { return h == NULL ? 0 : ((const struct zeptos_blood_handle *)h)->box; }

static inline uint32_t given(const uint8_t *at, uint32_t len) { return at != NULL || len == 0; }

// Runs CALL, which fills `r` and returns 0 for a result the host does not get.
#define RESULT(type, call) \
  struct zeptos_blood_result *r = zeptos_blood_result_new(); \
  if (r == NULL) return NULL; \
  uint32_t done = (call); \
  CHECK(); \
  if (done == 0) { zeptos_blood_result_free(r); return NULL; } \
  return (type *)r

// Returns the number CALL gives when WHEN holds, and 0 otherwise.
#define NUMBER(when, call) \
  if (!(when)) return 0; \
  uint64_t number = (call); \
  CHECK(); \
  return number

// Makes CALL when WHEN holds.
#define ACT(when, call) \
  if (!(when)) return; \
  (call); \
  CHECK()

#define REPLY ((uint64_t)(uintptr_t)r)

// The functions that every module exports under its own prefix.
#define MEMORY(prefix) \
  uint8_t *EXPORT(prefix##_allocate)(uint32_t len) { return zeptos_blood_take(len == 0 ? 1 : len); } \
  void EXPORT(prefix##_free)(uint8_t *at, uint32_t len) { zeptos_blood_drop(at, len == 0 ? 1 : len); }

#define TEXT(prefix) \
  const uint8_t *EXPORT(prefix##_result_ptr)(const prefix##_result *r) { return r == NULL ? NULL : ((const struct zeptos_blood_result *)r)->text; } \
  uint32_t EXPORT(prefix##_result_len)(const prefix##_result *r) { return r == NULL ? 0 : ((const struct zeptos_blood_result *)r)->len; } \
  void EXPORT(prefix##_result_free)(prefix##_result *r) { zeptos_blood_result_free((struct zeptos_blood_result *)r); }

#define FIELD(prefix, field, type) \
  type EXPORT(prefix##_result_##field)(const prefix##_result *r) { return r == NULL ? 0 : ((const struct zeptos_blood_result *)r)->field; }

#define EXTRA(prefix) \
  const uint8_t *EXPORT(prefix##_result_extra_ptr)(const prefix##_result *r) { return r == NULL ? NULL : ((const struct zeptos_blood_result *)r)->extra; } \
  uint32_t EXPORT(prefix##_result_extra_len)(const prefix##_result *r) { return r == NULL ? 0 : ((const struct zeptos_blood_result *)r)->extra_len; }

#endif
