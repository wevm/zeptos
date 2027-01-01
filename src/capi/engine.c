// The engine, `zeptos_*`: six functions, natively and in the Wasm module under the same names.
//
// A native host passes two callbacks to `zeptos_open`. A Wasm host passes NULL and provides the imports
// `env.zeptos_host_op(engine, header, payload, len)` and `env.zeptos_host_emit(engine, event, len)`, since
// JavaScript cannot pass a function pointer without a table. Neither may call back into the engine: a host
// queues each operation and answers it later with `zeptos_complete`.
//
// src/abi.golden pins the layout of every type here.
#include "shim.h"

typedef struct {
  uint64_t id;
  uint64_t node;
  uint64_t stream;
  uint32_t hand;
  uint16_t kind;
  uint16_t flags;
  uint32_t len;
  uint32_t limit;
} zeptos_op_header;

typedef struct {
  uint32_t event_bytes;
  uint32_t read_bytes;
  uint32_t scratch_bytes;
  uint32_t reply_bytes;
  uint32_t request_bytes;
  uint32_t tool_calls;
  uint32_t result_bytes;
  uint32_t queue;
  uint32_t model_calls;
} zeptos_limits;

typedef struct {
  void *ctx;
  void (*op)(void *ctx, const zeptos_op_header *header, const uint8_t *payload, size_t len);
  void (*emit)(void *ctx, const uint8_t *event, size_t len);
} zeptos_host;

// src/abi.golden, line by line.
_Static_assert(sizeof(zeptos_op_header) == 40, "OpHeader");
_Static_assert(_Alignof(zeptos_op_header) == 8, "OpHeader");
_Static_assert(offsetof(zeptos_op_header, id) == 0, "id");
_Static_assert(offsetof(zeptos_op_header, node) == 8, "node");
_Static_assert(offsetof(zeptos_op_header, stream) == 16, "stream");
_Static_assert(offsetof(zeptos_op_header, hand) == 24, "hand");
_Static_assert(offsetof(zeptos_op_header, kind) == 28, "kind");
_Static_assert(offsetof(zeptos_op_header, flags) == 30, "flags");
_Static_assert(offsetof(zeptos_op_header, len) == 32, "len");
_Static_assert(offsetof(zeptos_op_header, limit) == 36, "limit");
_Static_assert(sizeof(zeptos_limits) == 36, "Limits");
_Static_assert(_Alignof(zeptos_limits) == 4, "Limits");
_Static_assert(offsetof(zeptos_limits, event_bytes) == 0, "event_bytes");
_Static_assert(offsetof(zeptos_limits, read_bytes) == 4, "read_bytes");
_Static_assert(offsetof(zeptos_limits, scratch_bytes) == 8, "scratch_bytes");
_Static_assert(offsetof(zeptos_limits, reply_bytes) == 12, "reply_bytes");
_Static_assert(offsetof(zeptos_limits, request_bytes) == 16, "request_bytes");
_Static_assert(offsetof(zeptos_limits, tool_calls) == 20, "tool_calls");
_Static_assert(offsetof(zeptos_limits, result_bytes) == 24, "result_bytes");
_Static_assert(offsetof(zeptos_limits, queue) == 28, "queue");
_Static_assert(offsetof(zeptos_limits, model_calls) == 32, "model_calls");

#define OUT_OF_MEMORY (-1)
#define INVALID_ARGUMENT (-6)

// An engine, its host, and the buffer that `zeptos_allocate` lends.
struct handle {
  uint64_t box;
  zeptos_host host;
  uint8_t *input;
  size_t input_len;
  struct zeptos_blood_result *view;
};

// Where a host with no engine yet writes the limits that it passes to `zeptos_open`.
static zeptos_limits open_limits;

uint64_t zeptos_blood_engine_open(uint32_t event_bytes, uint32_t read_bytes, uint32_t scratch_bytes, uint32_t reply_bytes, uint32_t request_bytes, uint32_t tool_calls, uint32_t result_bytes, uint32_t queue, uint32_t model_calls);
void zeptos_blood_engine_close(uint64_t box);
int32_t zeptos_blood_engine_command(uint64_t box, uint64_t host, const uint8_t *bytes, size_t len);
int32_t zeptos_blood_engine_complete(uint64_t box, uint64_t host, uint64_t id, uint32_t status, const uint8_t *bytes, size_t len);
uint32_t zeptos_blood_engine_poll(uint64_t box, uint64_t host);
uint32_t zeptos_blood_engine_view(uint64_t box, uint64_t reply, uint32_t requests);
int32_t zeptos_blood_engine_standing(uint64_t box, const uint8_t *id, size_t len);

#if defined(__wasm__)
#define IMPORT(name) __attribute__((import_module("env"), import_name(#name)))
IMPORT(zeptos_host_op) extern void zeptos_host_op(void *engine, const zeptos_op_header *header, const uint8_t *payload, uint32_t len);
IMPORT(zeptos_host_emit) extern void zeptos_host_emit(void *engine, const uint8_t *event, uint32_t len);
#endif

void zeptos_blood_engine_op(uint64_t host, uint64_t id, uint64_t stream, uint32_t kind, uint32_t flags, uint32_t limit, const uint8_t *payload, size_t len) {
  struct handle *h = (struct handle *)(uintptr_t)host;
  zeptos_op_header header = {.id = id, .stream = stream, .kind = (uint16_t)kind, .flags = (uint16_t)flags, .len = (uint32_t)len, .limit = limit};
#if defined(__wasm__)
  zeptos_host_op(h, &header, payload, (uint32_t)len);
#else
  h->host.op(h->host.ctx, &header, payload, len);
#endif
}

void zeptos_blood_engine_emit(uint64_t host, const uint8_t *event, size_t len) {
  struct handle *h = (struct handle *)(uintptr_t)host;
#if defined(__wasm__)
  zeptos_host_emit(h, event, (uint32_t)len);
#else
  h->host.emit(h->host.ctx, event, len);
#endif
}

#if defined(__wasm__)
// A Wasm module that runs out of its 4 GB traps, where a native library returns an error. So a call that reads `len` bytes in a
// module near its end starts only when twice the largest request still fits.
#define ROOM 67108864u
static uint32_t room(size_t len) {
  if (__builtin_wasm_memory_size(0) < 49152) return 1;
  size_t size = ROOM + (len < ROOM ? len : ROOM);
  void *at = zeptos_blood_take(size);
  zeptos_blood_drop(at, size);
  return at != NULL;
}
#else
#define room(len) 1
#endif

// Opens an engine. `limits` may be NULL for the defaults. `host` is NULL in Wasm and only there. Returns NULL when
// memory runs out or the arguments are wrong.
void *EXPORT(zeptos_open)(const zeptos_limits *limits, const zeptos_host *host) {
#if defined(__wasm__)
  if (host != NULL) return NULL;
#else
  if (host == NULL) return NULL;
#endif
  static const zeptos_limits defaults = {65536, 16384, 65536, 1048576, 33554432, 64, 8388608, 16, 500};
  const zeptos_limits *l = limits == NULL ? &defaults : limits;
  if (!room(0)) return NULL;
  struct handle *h = zeptos_blood_take(sizeof *h);
  if (h == NULL) return NULL;
  *h = (struct handle){0};
  if (host != NULL) h->host = *host;
  h->box = zeptos_blood_engine_open(l->event_bytes, l->read_bytes, l->scratch_bytes, l->reply_bytes, l->request_bytes, l->tool_calls, l->result_bytes, l->queue, l->model_calls);
  CHECK();
  if (h->box == 0) {
    zeptos_blood_drop(h, sizeof *h);
    return NULL;
  }
  return h;
}

void EXPORT(zeptos_close)(void *engine) {
  struct handle *h = engine;
  if (h == NULL) return;
  zeptos_blood_engine_close(h->box);
  CHECK();
  zeptos_blood_drop(h->input, h->input_len);
  zeptos_blood_result_free(h->view);
  zeptos_blood_drop(h, sizeof *h);
}

// Returns `len` bytes for the host to write a command or an answer into, valid until the next `zeptos_allocate`. With no
// engine it returns memory for the limits of the next `zeptos_open`.
uint8_t *EXPORT(zeptos_allocate)(void *engine, size_t len) {
  struct handle *h = engine;
  if (h == NULL) return len > sizeof open_limits ? NULL : (uint8_t *)&open_limits;
  if (h->input_len < len || h->input == NULL) {
    size_t size = len > h->input_len * 2 ? len : h->input_len * 2;
    if (size == 0) size = 1;
    uint8_t *grown = zeptos_blood_take(size);
    if (grown == NULL) return NULL;
    zeptos_blood_drop(h->input, h->input_len);
    h->input = grown;
    h->input_len = size;
  }
  return h->input;
}

// Whether the engine went when memory ran out, in the last call or before it.
static uint32_t gone(struct handle *h) {
  if (LOST()) h->box = 0;
  return h->box == 0;
}

int32_t EXPORT(zeptos_command)(void *engine, const uint8_t *bytes, size_t len) {
  struct handle *h = engine;
  if (h == NULL || (bytes == NULL && len != 0)) return INVALID_ARGUMENT;
  if (!room(len)) return OUT_OF_MEMORY;
  int32_t status = zeptos_blood_engine_command(h->box, (uint64_t)(uintptr_t)h, bytes, len);
  if (gone(h)) return OUT_OF_MEMORY;
  return status;
}

int32_t EXPORT(zeptos_complete)(void *engine, uint64_t id, uint32_t status, const uint8_t *bytes, size_t len) {
  struct handle *h = engine;
  if (h == NULL || (bytes == NULL && len != 0)) return INVALID_ARGUMENT;
  if (!room(len)) return OUT_OF_MEMORY;
  int32_t answer = zeptos_blood_engine_complete(h->box, (uint64_t)(uintptr_t)h, id, status, bytes, len);
  if (gone(h)) return OUT_OF_MEMORY;
  return answer;
}

// Runs until no progress is possible. Returns how many operations the engine waits for.
uint32_t EXPORT(zeptos_poll)(void *engine) {
  struct handle *h = engine;
  if (h == NULL) return 0;
  uint32_t open = zeptos_blood_engine_poll(h->box, (uint64_t)(uintptr_t)h);
  return gone(h) ? 0 : open;
}

#if !defined(__wasm__)
static const uint8_t *view(struct handle *h, uint32_t requests, size_t *len) {
  zeptos_blood_result_free(h->view);
  h->view = zeptos_blood_result_new();
  if (h->view == NULL) return NULL;
  uint32_t done = zeptos_blood_engine_view(h->box, (uint64_t)(uintptr_t)h->view, requests);
  CHECK();
  if (done == 0) return NULL;
  *len = h->view->len;
  return h->view->text;
}

// Where the engine stands, for a native host that drives a session by it (src/engine/view.blood). The bytes are valid until the
// next of these two calls. Returns NULL when memory runs out.
const uint8_t *zeptos_state(void *engine, size_t *len) { return engine == NULL ? NULL : view(engine, 0, len); }

// The requests of the session, in the same way.
const uint8_t *zeptos_requests(void *engine, size_t *len) { return engine == NULL ? NULL : view(engine, 1, len); }

// How request `id` stands: queued 0, started 1, steered 2, dequeued 3, or -1 when the session holds none of that id.
int32_t zeptos_standing(void *engine, const uint8_t *id, size_t len) {
  struct handle *h = engine;
  if (h == NULL || (id == NULL && len != 0)) return -1;
  int32_t standing = zeptos_blood_engine_standing(h->box, id, len);
  if (LOST()) return -1;
  return standing;
}
#endif
