// The workspace tools' symbols, `zw_*`, whose contract is the comment of src/workspace/wasm.zig at
// 1ae7751b: the kinds of a result, and what a host runs for a plan.
#include "workspace.h"

// The texts and numbers of a result, by the indexes that workspace.blood names.
enum { CWD, OUTPUT, MARKER, TASK, TEXTS };
enum { KIND, IS_ERROR, KEEP_OUTPUT, TIMEOUT, STREAM_CAP, BACKGROUND, KILL_ON_TIMEOUT, LIMIT, OUTPUT_CAP, HELD, NUMBERS };

typedef struct zw_result {
  struct zeptos_blood_result base;
  struct { uint8_t *at; uint32_t len; } texts[TEXTS];
  uint64_t numbers[NUMBERS];
  // The workspace of a delegated command, whose files its finish reads. It must still be open then.
  const zw_workspace *home;
} zw_result;

#if defined(__wasm__)
// A Wasm module has one host, whose functions it imports.
#define IMPORT(name) __attribute__((import_module("env"), import_name(#name))) name
extern int32_t IMPORT(zw_fs_real_path)(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_stat)(const uint8_t *path, uint32_t len, uint32_t follow, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_read_link)(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_read)(const uint8_t *path, uint32_t len, uint64_t offset, uint32_t max, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_list)(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_make_path)(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_write_atomic)(const uint8_t *path, uint32_t len, const uint8_t *data, uint32_t data_len, uint8_t *out, uint32_t cap);
extern int32_t IMPORT(zw_fs_remove)(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
#define ASK(name, ...) ((void)host, zw_fs_##name(__VA_ARGS__))
#else
#define ASK(name, ...) ((const zw_workspace *)(uintptr_t)host)->files->name(((const zw_workspace *)(uintptr_t)host)->ctx, __VA_ARGS__)
#endif

int32_t zeptos_blood_fs_real_path(uint64_t host, const uint8_t *path, size_t len, uint8_t *out, size_t cap) { return ASK(real_path, path, (uint32_t)len, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_stat(uint64_t host, const uint8_t *path, size_t len, uint32_t follow, uint8_t *out, size_t cap) { return ASK(stat, path, (uint32_t)len, follow, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_read_link(uint64_t host, const uint8_t *path, size_t len, uint8_t *out, size_t cap) { return ASK(read_link, path, (uint32_t)len, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_read(uint64_t host, const uint8_t *path, size_t len, uint64_t offset, uint32_t max, uint8_t *out, size_t cap) { return ASK(read, path, (uint32_t)len, offset, max, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_list(uint64_t host, const uint8_t *path, size_t len, uint8_t *out, size_t cap) { return ASK(list, path, (uint32_t)len, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_make_path(uint64_t host, const uint8_t *path, size_t len, uint8_t *out, size_t cap) { return ASK(make_path, path, (uint32_t)len, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_write_atomic(uint64_t host, const uint8_t *path, size_t len, const uint8_t *data, size_t data_len, uint8_t *out, size_t cap) { return ASK(write_atomic, path, (uint32_t)len, data, (uint32_t)data_len, out, (uint32_t)cap); }
int32_t zeptos_blood_fs_remove(uint64_t host, const uint8_t *path, size_t len, uint8_t *out, size_t cap) { return ASK(remove, path, (uint32_t)len, out, (uint32_t)cap); }

uint64_t zeptos_blood_workspace_open(const uint8_t *root, size_t len);
void zeptos_blood_workspace_close(uint64_t box);
void zeptos_blood_workspace_release(uint64_t held);
uint32_t zeptos_blood_workspace_run(uint64_t reply, uint64_t host, uint64_t box, const uint8_t *name, size_t name_len, const uint8_t *input, size_t input_len, uint32_t resumed);
void zeptos_blood_workspace_read_room(uint64_t box, uint64_t room);
uint32_t zeptos_blood_workspace_bash_prepare(uint64_t reply, uint64_t host, uint64_t box, const uint8_t *input, size_t input_len, const uint8_t *call, size_t call_len, const uint8_t *temp, size_t temp_len, const uint8_t *session, size_t session_len, uint64_t random, uint32_t background);
uint32_t zeptos_blood_workspace_bash_finish(uint64_t reply, uint64_t host, uint64_t box, uint64_t held, const uint8_t *out, size_t out_len, const uint8_t *err, size_t err_len, uint32_t kind, int32_t value, uint32_t flags, const uint8_t *cwd, size_t cwd_len);
uint32_t zeptos_blood_workspace_task_end(uint64_t reply, uint64_t box, const uint8_t *id, size_t id_len, uint32_t kind, int32_t value);
uint32_t zeptos_blood_workspace_task_notice(uint64_t reply, uint64_t host, uint64_t box, const uint8_t *id, size_t id_len);
uint32_t zeptos_blood_workspace_task_stall(uint64_t reply, uint64_t host, uint64_t box, const uint8_t *id, size_t id_len);
uint32_t zeptos_blood_workspace_stop_prepare(uint64_t reply, uint64_t box, const uint8_t *input, size_t input_len);
uint32_t zeptos_blood_workspace_stop_finish(uint64_t reply, uint64_t box, const uint8_t *id, size_t id_len, uint32_t kind, int32_t value);
uint32_t zeptos_blood_workspace_codex_prepare(uint64_t reply, uint64_t host, uint64_t box, const uint8_t *name, size_t name_len, const uint8_t *input, size_t input_len);
uint32_t zeptos_blood_workspace_codex_finish(uint64_t reply, uint64_t held, const uint8_t *output, size_t output_len, uint32_t code, uint64_t elapsed, uint32_t chunk, const uint8_t *model, size_t model_len, uint64_t budget);
uint64_t zeptos_blood_workspace_codex_budget(const uint8_t *model, size_t len);
uint32_t zeptos_blood_workspace_delegate_prepare(uint64_t reply, uint64_t host, const uint8_t *input, size_t input_len, const uint8_t *temp, size_t temp_len, const uint8_t *session, size_t session_len, uint64_t random);
uint32_t zeptos_blood_workspace_delegate_finish(uint64_t reply, uint64_t host, uint64_t held, const uint8_t *output, size_t output_len, uint32_t code);
uint32_t zeptos_blood_workspace_environment(uint64_t reply, const uint8_t *block, size_t len);
uint32_t zeptos_blood_workspace_rules(uint64_t reply, uint64_t host, uint64_t box, uint32_t harness, const uint8_t *home, size_t home_len, const uint8_t *codex, size_t codex_len);
#if !defined(__wasm__)
uint32_t zeptos_blood_workspace_busy(uint64_t box);
uint32_t zeptos_blood_workspace_task_stalled(uint64_t reply, uint64_t box, const uint8_t *id, size_t id_len, const uint8_t *tail, size_t tail_len);
uint32_t zeptos_blood_workspace_lossy(uint64_t reply, const uint8_t *bytes, size_t len);
uint32_t zeptos_blood_workspace_without_escapes(uint64_t reply, const uint8_t *text, size_t len);
uint32_t zeptos_blood_workspace_is_prompt(const uint8_t *text, size_t len);
#endif

MEMORY(zw)

uint32_t zeptos_blood_workspace_text(uint64_t reply, uint32_t part, const uint8_t *bytes, size_t len) {
  zw_result *r = (zw_result *)(uintptr_t)reply;
  uint8_t *text = zeptos_blood_take(len == 0 ? 1 : len);
  if (text == NULL) return 0;
  if (len > 0) memcpy(text, bytes, len);
  r->texts[part].at = text;
  r->texts[part].len = (uint32_t)len;
  return 1;
}

void zeptos_blood_workspace_number(uint64_t reply, uint32_t part, uint64_t value) { ((zw_result *)(uintptr_t)reply)->numbers[part] = value; }

static zw_result *result_new(void) {
  zw_result *r = zeptos_blood_take(sizeof *r);
  if (r != NULL) *r = (zw_result){0};
  return r;
}

void EXPORT(zw_result_free)(zw_result *r) {
  if (r == NULL) return;
  if (r->numbers[HELD] != 0) zeptos_blood_workspace_release(r->numbers[HELD]);
  for (uint32_t i = 0; i < TEXTS; i++) zeptos_blood_drop(r->texts[i].at, r->texts[i].len == 0 ? 1 : r->texts[i].len);
  zeptos_blood_drop(r->base.text, r->base.len == 0 ? 1 : r->base.len);
  zeptos_blood_drop(r, sizeof *r);
}

#define HOST(w) ((uint64_t)(uintptr_t)(w))

// Runs CALL, which fills `r` and returns 0 for a result the host does not get.
#define ANSWER(call) \
  zw_result *r = result_new(); \
  if (r == NULL) return NULL; \
  uint32_t done = (call); \
  CHECK(); \
  if (done == 0) { zw_result_free(r); return NULL; } \
  return r

zw_workspace *zw_open_on(const uint8_t *root, uint32_t len, const zw_files *files) {
  if (!given(root, len)) return NULL;
  uint64_t box = zeptos_blood_workspace_open(root, len);
  CHECK();
  if (box == 0) return NULL;
  zw_workspace *w = zeptos_blood_take(sizeof *w);
  if (w == NULL) zeptos_blood_workspace_close(box); else *w = (zw_workspace){.box = box, .files = files};
  return w;
}

#if defined(__wasm__)
zw_workspace *EXPORT(zw_open)(const uint8_t *root, uint32_t len) { return zw_open_on(root, len, NULL); }
#endif

void EXPORT(zw_close)(zw_workspace *w) {
  if (w == NULL) return;
  zeptos_blood_workspace_close(w->box);
  zeptos_blood_drop(w, sizeof *w);
}

zw_result *EXPORT(zw_run)(zw_workspace *w, const uint8_t *name, uint32_t name_len, const uint8_t *input, uint32_t input_len, uint32_t resumed) {
  if (w == NULL || !given(name, name_len) || !given(input, input_len)) return NULL;
  ANSWER(zeptos_blood_workspace_run(REPLY, HOST(w), w->box, name, name_len, input, input_len, resumed));
}

void EXPORT(zw_read_room)(zw_workspace *w, uint64_t room) { if (w != NULL) zeptos_blood_workspace_read_room(w->box, room); }

zw_result *EXPORT(zw_bash_prepare)(zw_workspace *w, const uint8_t *input, uint32_t input_len, const uint8_t *call, uint32_t call_len, const uint8_t *temp, uint32_t temp_len, const uint8_t *session, uint32_t session_len, uint64_t random, uint32_t background) {
  if (w == NULL || !given(input, input_len) || !given(call, call_len) || !given(temp, temp_len) || !given(session, session_len)) return NULL;
  ANSWER(zeptos_blood_workspace_bash_prepare(REPLY, HOST(w), w->box, input, input_len, call, call_len, temp, temp_len, session, session_len, random, background));
}

zw_result *EXPORT(zw_bash_finish)(zw_workspace *w, const zw_result *plan, const uint8_t *out, uint32_t out_len, const uint8_t *err, uint32_t err_len, uint32_t kind, int32_t value, uint32_t flags, const uint8_t *cwd, uint32_t cwd_len) {
  if (w == NULL || plan == NULL || !given(out, out_len) || !given(err, err_len) || !given(cwd, cwd_len)) return NULL;
  ANSWER(zeptos_blood_workspace_bash_finish(REPLY, HOST(w), w->box, plan->numbers[HELD], out, out_len, err, err_len, kind, value, flags, cwd, cwd_len));
}

// A task id has 9 bytes.
zw_result *EXPORT(zw_task_end)(zw_workspace *w, const uint8_t *id, uint32_t kind, int32_t value) {
  if (w == NULL || id == NULL) return NULL;
  ANSWER(zeptos_blood_workspace_task_end(REPLY, w->box, id, 9, kind, value));
}

zw_result *EXPORT(zw_task_notice)(zw_workspace *w, const uint8_t *id) {
  if (w == NULL || id == NULL) return NULL;
  ANSWER(zeptos_blood_workspace_task_notice(REPLY, HOST(w), w->box, id, 9));
}

zw_result *EXPORT(zw_task_stall)(zw_workspace *w, const uint8_t *id) {
  if (w == NULL || id == NULL) return NULL;
  ANSWER(zeptos_blood_workspace_task_stall(REPLY, HOST(w), w->box, id, 9));
}

zw_result *EXPORT(zw_task_stop_prepare)(zw_workspace *w, const uint8_t *input, uint32_t input_len) {
  if (w == NULL || !given(input, input_len)) return NULL;
  ANSWER(zeptos_blood_workspace_stop_prepare(REPLY, w->box, input, input_len));
}

zw_result *EXPORT(zw_task_stop_finish)(zw_workspace *w, const uint8_t *id, uint32_t kind, int32_t value) {
  if (w == NULL || id == NULL) return NULL;
  ANSWER(zeptos_blood_workspace_stop_finish(REPLY, w->box, id, 9, kind, value));
}

zw_result *EXPORT(zw_codex_prepare)(zw_workspace *w, const uint8_t *name, uint32_t name_len, const uint8_t *input, uint32_t input_len) {
  if (w == NULL || !given(name, name_len) || !given(input, input_len)) return NULL;
  ANSWER(zeptos_blood_workspace_codex_prepare(REPLY, HOST(w), w->box, name, name_len, input, input_len));
}

zw_result *EXPORT(zw_codex_finish)(const zw_result *command, const uint8_t *output, uint32_t output_len, uint32_t code, uint64_t elapsed, uint32_t chunk, const uint8_t *model, uint32_t model_len, uint64_t budget) {
  if (command == NULL || !given(output, output_len) || !given(model, model_len)) return NULL;
  ANSWER(zeptos_blood_workspace_codex_finish(REPLY, command->numbers[HELD], output, output_len, code, elapsed, chunk, model, model_len, budget));
}

uint64_t EXPORT(zw_codex_budget)(const uint8_t *model, uint32_t len) { return given(model, len) ? zeptos_blood_workspace_codex_budget(model, len) : 0; }

zw_result *EXPORT(zw_delegate_prepare)(zw_workspace *w, const uint8_t *input, uint32_t input_len, const uint8_t *temp, uint32_t temp_len, const uint8_t *session, uint32_t session_len, uint64_t random) {
  if (w == NULL || !given(input, input_len) || !given(temp, temp_len) || !given(session, session_len)) return NULL;
  zw_result *r = result_new();
  if (r == NULL) return NULL;
  r->home = w;
  uint32_t done = zeptos_blood_workspace_delegate_prepare(REPLY, HOST(w), input, input_len, temp, temp_len, session, session_len, random);
  CHECK();
  if (done == 0) { zw_result_free(r); return NULL; }
  return r;
}

zw_result *EXPORT(zw_delegate_finish)(const zw_result *command, const uint8_t *output, uint32_t output_len, uint32_t code) {
  if (command == NULL || command->home == NULL || !given(output, output_len)) return NULL;
  ANSWER(zeptos_blood_workspace_delegate_finish(REPLY, HOST(command->home), command->numbers[HELD], output, output_len, code));
}

zw_result *EXPORT(zw_bash_environment)(const uint8_t *block, uint32_t len) {
  if (!given(block, len)) return NULL;
  ANSWER(zeptos_blood_workspace_environment(REPLY, block, len));
}

zw_result *EXPORT(zw_rules)(zw_workspace *w, uint32_t harness, const uint8_t *home, uint32_t home_len, const uint8_t *codex, uint32_t codex_len) {
  if (w == NULL || !given(home, home_len) || !given(codex, codex_len)) return NULL;
  ANSWER(zeptos_blood_workspace_rules(REPLY, HOST(w), w->box, harness, home, home_len, codex, codex_len));
}

const uint8_t *EXPORT(zw_result_text_ptr)(const zw_result *r) { return r == NULL ? NULL : r->base.text; }
uint32_t EXPORT(zw_result_text_len)(const zw_result *r) { return r == NULL ? 0 : r->base.len; }

#define PART(field, part) \
  const uint8_t *EXPORT(zw_result_##field##_ptr)(const zw_result *r) { return r == NULL ? NULL : r->texts[part].at; } \
  uint32_t EXPORT(zw_result_##field##_len)(const zw_result *r) { return r == NULL ? 0 : r->texts[part].len; }
#define NUMBER(field, part, type) \
  type EXPORT(zw_result_##field)(const zw_result *r) { return r == NULL ? 0 : (type)r->numbers[part]; }

PART(cwd, CWD)
PART(output, OUTPUT)
PART(marker, MARKER)
const uint8_t *EXPORT(zw_result_task_ptr)(const zw_result *r) { return r == NULL ? NULL : r->texts[TASK].at; }

NUMBER(kind, KIND, uint32_t)
NUMBER(is_error, IS_ERROR, uint32_t)
NUMBER(keep_output, KEEP_OUTPUT, uint32_t)
NUMBER(timeout_ms, TIMEOUT, uint64_t)
NUMBER(stream_cap, STREAM_CAP, uint32_t)
NUMBER(background, BACKGROUND, uint32_t)
NUMBER(kill_on_timeout, KILL_ON_TIMEOUT, uint32_t)
NUMBER(limit_ms, LIMIT, uint64_t)
NUMBER(output_cap, OUTPUT_CAP, uint64_t)

// What a host writes in place of the chunk that passes the cap of a task file.
static const uint8_t cap_marker[] = " [output truncated: exceeded 5GB disk cap] ";
const uint8_t *EXPORT(zw_result_output_cap_marker_ptr)(const zw_result *r) { return r != NULL && r->numbers[KIND] == 1 ? cap_marker : NULL; }
uint32_t EXPORT(zw_result_output_cap_marker_len)(const zw_result *r) { return r != NULL && r->numbers[KIND] == 1 ? sizeof cap_marker - 1 : 0; }

#if !defined(__wasm__)
// What a native host needs and no Wasm host does. A Wasm module leaves these out.

void zw_set_context(zw_workspace *w, void *ctx) { if (w != NULL) w->ctx = ctx; }

// Whether a background task runs or has an end that no notice reported.
uint32_t zw_busy(const zw_workspace *w) {
  uint32_t busy = w == NULL ? 0 : zeptos_blood_workspace_busy(w->box);
  CHECK();
  return busy;
}

// The stall notice of a background task whose file ends in `tail`, which the host found to be a prompt.
// The text is empty for any other task.
zw_result *zw_task_stalled(zw_workspace *w, const uint8_t *id, const uint8_t *tail, uint32_t tail_len) {
  if (w == NULL || id == NULL || !given(tail, tail_len)) return NULL;
  ANSWER(zeptos_blood_workspace_task_stalled(REPLY, w->box, id, 9, tail, tail_len));
}

// The three steps by which a host reads the tail of a task file, on any thread: `bytes` as UTF-8 with
// U+FFFD for what is not, a text without its terminal escapes, and whether a text ends at a prompt.
zw_result *zw_lossy(const uint8_t *bytes, uint32_t len) {
  if (!given(bytes, len)) return NULL;
  ANSWER(zeptos_blood_workspace_lossy(REPLY, bytes, len));
}

zw_result *zw_without_escapes(const uint8_t *text, uint32_t len) {
  if (!given(text, len)) return NULL;
  ANSWER(zeptos_blood_workspace_without_escapes(REPLY, text, len));
}

uint32_t zw_is_prompt(const uint8_t *text, uint32_t len) {
  uint32_t prompt = given(text, len) ? zeptos_blood_workspace_is_prompt(text, len) : 0;
  CHECK();
  return prompt;
}
#endif
