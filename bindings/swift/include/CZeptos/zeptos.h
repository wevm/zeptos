// The C declarations of the static library the Swift binding links (src/swift.zig). The engine's
// six functions and their types follow src/abi.zig, whose layout src/abi.golden pins. Each
// module's exports follow the comment at the top of its wasm.zig, with native pointers.
#ifndef ZEPTOS_H
#define ZEPTOS_H

#include <stddef.h>
#include <stdint.h>

// `OpHeader` in src/abi.golden: 40 bytes, aligned to 8.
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

// `Limits` in src/abi.golden: 36 bytes, aligned to 4.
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

// `Host` in src/abi.zig. Neither callback may call back into the engine.
typedef struct {
  void *ctx;
  void (*op)(void *ctx, const zeptos_op_header *header, const uint8_t *payload, size_t len);
  void (*emit)(void *ctx, const uint8_t *event, size_t len);
} zeptos_host;

void *zeptos_open(const zeptos_limits *limits, const zeptos_host *host);
void zeptos_close(void *engine);
uint8_t *zeptos_allocate(void *engine, size_t len);
int32_t zeptos_command(void *engine, const uint8_t *ptr, size_t len);
int32_t zeptos_complete(void *engine, uint64_t id, uint32_t status, const uint8_t *ptr, size_t len);
uint32_t zeptos_poll(void *engine);

// src/inbox/wasm.zig: a session's inbox and lease rows.
typedef struct zi_log zi_log;
typedef struct zi_result zi_result;
zi_log *zi_open(const uint8_t *me, uint32_t me_len, uint32_t limit);
void zi_close(zi_log *log);
uint32_t zi_identify(zi_log *log, const uint8_t *host, uint32_t len, uint32_t pid);
void zi_begin(zi_log *log, uint32_t position);
uint32_t zi_base(const uint8_t *row, uint32_t len);
uint32_t zi_length(const zi_log *log);
uint32_t zi_ingest(zi_log *log, const uint8_t *row, uint32_t len);
uint32_t zi_holder(const zi_log *log, uint64_t now);
uint32_t zi_probe(const zi_log *log, uint64_t now);
uint32_t zi_may_lease(const zi_log *log, uint64_t now, uint32_t dead);
zi_result *zi_lease_row(const zi_log *log, uint64_t until);
uint32_t zi_owned(zi_log *log);
uint32_t zi_crashes(const zi_log *log);
uint32_t zi_storing(zi_log *log, const uint8_t *head);
uint64_t zi_next(const zi_log *log);
zi_result *zi_claim_row(const zi_log *log, uint64_t seq);
zi_result *zi_claimed(zi_log *log, uint64_t seq);
zi_result *zi_body(zi_log *log, uint64_t seq, const uint8_t *row, uint32_t len);
uint32_t zi_existing(zi_log *log, uint32_t known);
zi_result *zi_answer_row(const zi_log *log, uint64_t seq, const uint8_t *text, uint32_t len);
void zi_answered(zi_log *log);
uint32_t zi_quiet(zi_log *log);
zi_result *zi_send(zi_log *log, const uint8_t *command, uint32_t len, uint64_t now);
void zi_sent(zi_log *log, uint32_t expected);
uint32_t zi_result_kind(const zi_result *result);
uint32_t zi_result_value(const zi_result *result);
const uint8_t *zi_result_ptr(const zi_result *result);
uint32_t zi_result_len(const zi_result *result);
void zi_result_free(zi_result *result);

// src/remote/wasm.zig: a device's side of a session that devices share. The store server's rules
// have no declarations, since Swift serves no store.
typedef struct zr_device zr_device;
typedef struct zr_result zr_result;
zr_device *zr_open(const uint8_t *me, uint32_t len, uint32_t pending, uint32_t inbox);
void zr_close(zr_device *device);
zr_result *zr_add(const zr_device *device, const uint8_t *command, uint32_t len, uint32_t ready);
uint32_t zr_pending_base(const uint8_t *row, uint32_t len);
void zr_pending_begin(zr_device *device, uint32_t position);
void zr_start(zr_device *device);
uint32_t zr_pending_length(const zr_device *device);
uint32_t zr_pending(zr_device *device, const uint8_t *row, uint32_t len);
void zr_inbox_begin(zr_device *device, uint32_t position);
uint32_t zr_inbox_length(const zr_device *device);
uint32_t zr_inbox(zr_device *device, const uint8_t *row, uint32_t len);
uint32_t zr_holder(const zr_device *device, uint64_t now);
void zr_hold(zr_device *device, uint32_t holding);
zr_result *zr_rows(zr_device *device, uint32_t from, uint32_t count);
void zr_copied(zr_device *device, uint32_t length);
zr_result *zr_show(zr_device *device, const uint8_t *row, uint32_t len);
zr_result *zr_direct(zr_device *device, uint64_t id);
zr_result *zr_again(const zr_device *device, const uint8_t *row, uint32_t len);
zr_result *zr_deny(zr_device *device, uint64_t id, const uint8_t *code, uint32_t len);
zr_result *zr_withdraw(const zr_device *device, const uint8_t *request, uint32_t len);
zr_result *zr_next(zr_device *device, uint64_t now, uint32_t current);
void zr_uploaded(zr_device *device, uint64_t id);
zr_result *zr_file(const uint8_t *data, uint32_t len);
uint32_t zr_result_kind(const zr_result *result);
uint64_t zr_result_id(const zr_result *result);
uint32_t zr_result_value(const zr_result *result);
const uint8_t *zr_result_ptr(const zr_result *result);
uint32_t zr_result_len(const zr_result *result);
void zr_result_free(zr_result *result);

// src/mcp/wasm.zig: every MCP message and header, and the reading of every answer. Swift owns
// the processes and the connections. Arguments need no zm_allocate natively.
typedef struct zm_result zm_result;
zm_result *zm_message(uint32_t era, int64_t id, const uint8_t *method, uint32_t method_len,
                      uint32_t params, const uint8_t *a, uint32_t a_len, const uint8_t *b,
                      uint32_t b_len);
zm_result *zm_headers(uint32_t era, const uint8_t *method, uint32_t method_len,
                      const uint8_t *session, uint32_t session_len, uint32_t call,
                      const uint8_t *name, uint32_t name_len, const uint8_t *arguments,
                      uint32_t arguments_len, const uint8_t *schema, uint32_t schema_len);
zm_result *zm_read(const uint8_t *bytes, uint32_t len);
zm_result *zm_body(const uint8_t *content_type, uint32_t type_len, const uint8_t *body,
                   uint32_t len);
zm_result *zm_instructions(const uint8_t *result, uint32_t len);
zm_result *zm_tools(const uint8_t *server, uint32_t server_len, const uint8_t *result,
                    uint32_t len);
uint32_t zm_valid_server(const uint8_t *name, uint32_t len);
const uint8_t *zm_result_ptr(const zm_result *result);
uint32_t zm_result_len(const zm_result *result);
void zm_result_free(zm_result *result);

// src/voice/wasm.zig: the voice's decisions. Swift relays the voice model's and the session's
// events into zv_step and carries out the actions it returns.
typedef struct zv_voice zv_voice;
typedef struct zv_result zv_result;
zv_voice *zv_open(uint32_t dialect);
void zv_close(zv_voice *voice);
zv_result *zv_step(zv_voice *voice, const uint8_t *input, uint32_t len);
zv_result *zv_session_config(const uint8_t *config, uint32_t len);
const uint8_t *zv_result_ptr(const zv_result *result);
uint32_t zv_result_len(const zv_result *result);
void zv_result_free(zv_result *result);

// src/workspace/wasm.zig: the harness's tools in one directory. The library calls the eight
// `zw_fs_*` functions, which the Swift binding defines with `@_cdecl`.
typedef struct zw_workspace zw_workspace;
typedef struct zw_result zw_result;
uint8_t *zw_allocate(uint32_t len);
void zw_free(uint8_t *ptr, uint32_t len);
zw_workspace *zw_open(const uint8_t *root, uint32_t len);
void zw_close(zw_workspace *workspace);
void zw_read_room(zw_workspace *workspace, uint64_t room);
zw_result *zw_run(zw_workspace *workspace, const uint8_t *name, uint32_t name_len,
                  const uint8_t *input, uint32_t input_len, uint32_t resumed);
zw_result *zw_codex_prepare(zw_workspace *workspace, const uint8_t *name, uint32_t name_len,
                            const uint8_t *input, uint32_t input_len);
uint64_t zw_codex_budget(const uint8_t *model, uint32_t model_len);
zw_result *zw_codex_finish(const zw_result *command, const uint8_t *output, uint32_t output_len,
                           uint32_t code, uint64_t elapsed_ns, uint32_t chunk,
                           const uint8_t *model, uint32_t model_len, uint64_t budget);
zw_result *zw_delegate_prepare(zw_workspace *workspace, const uint8_t *input, uint32_t input_len,
                               const uint8_t *temp, uint32_t temp_len, const uint8_t *session,
                               uint32_t session_len, uint64_t random);
zw_result *zw_delegate_finish(const zw_result *command, const uint8_t *output, uint32_t output_len,
                              uint32_t code);
zw_result *zw_bash_prepare(zw_workspace *workspace, const uint8_t *input, uint32_t input_len,
                           const uint8_t *call_id, uint32_t call_id_len, const uint8_t *temp,
                           uint32_t temp_len, const uint8_t *session, uint32_t session_len,
                           uint64_t random, uint32_t background);
zw_result *zw_bash_finish(zw_workspace *workspace, zw_result *plan, const uint8_t *stdout_ptr,
                          uint32_t stdout_len, const uint8_t *stderr_ptr, uint32_t stderr_len,
                          uint32_t status_kind, int32_t status_value, uint32_t flags,
                          const uint8_t *cwd, uint32_t cwd_len);
zw_result *zw_task_end(zw_workspace *workspace, const uint8_t *id, uint32_t end_kind,
                       int32_t end_value);
zw_result *zw_task_notice(zw_workspace *workspace, const uint8_t *id);
zw_result *zw_task_stall(zw_workspace *workspace, const uint8_t *id);
zw_result *zw_task_stop_prepare(zw_workspace *workspace, const uint8_t *input, uint32_t len);
zw_result *zw_task_stop_finish(zw_workspace *workspace, const uint8_t *id, uint32_t end_kind,
                               int32_t end_value);
zw_result *zw_bash_environment(const uint8_t *env, uint32_t len);
zw_result *zw_rules(zw_workspace *workspace, uint32_t harness, uint32_t shared_skills,
                    const uint8_t *home, uint32_t home_len, const uint8_t *codex_home,
                    uint32_t codex_home_len);
const uint8_t *zw_result_text_ptr(const zw_result *result);
uint32_t zw_result_text_len(const zw_result *result);
uint32_t zw_result_is_error(const zw_result *result);
uint32_t zw_result_keep_output(const zw_result *result);
uint32_t zw_result_kind(const zw_result *result);
const uint8_t *zw_result_cwd_ptr(const zw_result *result);
uint32_t zw_result_cwd_len(const zw_result *result);
uint64_t zw_result_timeout_ms(const zw_result *result);
uint32_t zw_result_stream_cap(const zw_result *result);
const uint8_t *zw_result_output_ptr(const zw_result *result);
uint32_t zw_result_output_len(const zw_result *result);
const uint8_t *zw_result_marker_ptr(const zw_result *result);
uint32_t zw_result_marker_len(const zw_result *result);
const uint8_t *zw_result_task_ptr(const zw_result *result);
uint32_t zw_result_background(const zw_result *result);
uint32_t zw_result_kill_on_timeout(const zw_result *result);
uint64_t zw_result_limit_ms(const zw_result *result);
uint64_t zw_result_output_cap(const zw_result *result);
const uint8_t *zw_result_output_cap_marker_ptr(const zw_result *result);
uint32_t zw_result_output_cap_marker_len(const zw_result *result);
void zw_result_free(zw_result *result);

// The tree owns node records and mail. Swift owns the engines and answers zt_host callbacks.
typedef struct zt_result zt_result;
uintptr_t zt_open(uint32_t, uint32_t, const uint8_t *, uint32_t, uint32_t, const uint8_t *, uint32_t);
void zt_close(uintptr_t);
zt_result *zt_call(uintptr_t, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t, const uint8_t *,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t);
int32_t zt_create_child(uintptr_t, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t,
                        const uint8_t *, uint32_t, const uint8_t *, const uint8_t *, uint32_t);
uint32_t zt_retain(uintptr_t, uint32_t);
zt_result *zt_report(uintptr_t, uint32_t, uint32_t);
zt_result *zt_serve(uintptr_t, uint32_t, uint32_t);
void zt_run(uintptr_t, uint32_t, const uint8_t *, uint32_t);
void zt_fail(uintptr_t, uint32_t, const uint8_t *, uint32_t);
zt_result *zt_settings(uintptr_t, uint32_t, const uint8_t *, uint32_t);
uint32_t zt_restore(uintptr_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t);
uint32_t zt_retask(uintptr_t, uint32_t);
void zt_resumed(uintptr_t, uint32_t);
uint32_t zt_close_node(uintptr_t, uint32_t);
uint32_t zt_message(uintptr_t, uint32_t, const uint8_t *, uint32_t, uint32_t);
uint32_t zt_submit(uintptr_t, uint32_t, const uint8_t *, uint32_t, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t);
uint32_t zt_withdraw(uintptr_t, uint32_t, const uint8_t *, uint32_t);
uint32_t zt_status(uintptr_t, uint32_t);
uint32_t zt_interrupting(uintptr_t, uint32_t, uint32_t);
zt_result *zt_snapshot(uintptr_t);
zt_result *zt_page(uintptr_t, uint32_t, uint32_t, uint32_t);
uint32_t zt_result_kind(const zt_result *);
uint32_t zt_result_error(const zt_result *);
uint32_t zt_result_value(const zt_result *);
const uint8_t *zt_result_ptr(const zt_result *);
uint32_t zt_result_len(const zt_result *);
void zt_result_free(zt_result *);

// The hand codec owns each frame until zh_result_free. Swift owns the connection.
typedef struct zh_result zh_result;
zh_result *zh_call(uint64_t, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t);
zh_result *zh_cell(uint64_t, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t, uint32_t,
                   const uint8_t *, uint32_t, const uint8_t *, uint32_t, const uint8_t *, uint32_t,
                   const uint8_t *, uint32_t);
zh_result *zh_callback_result(uint64_t, uint32_t, const uint8_t *, uint32_t);
zh_result *zh_cell_reply(const uint8_t *, uint32_t, uint64_t);
// One operation of a cell whose engine the brain runs (src/host/cell_steps.zig).
zh_result *zh_cell_step(uint64_t, uint32_t, const uint8_t *, uint32_t, uint64_t, uint64_t, uint64_t,
                        const uint8_t *, uint32_t, uint32_t, uint64_t, uint64_t);
zh_result *zh_cell_read(uint64_t, uint32_t, const uint8_t *, uint32_t, uint64_t, uint64_t, uint64_t);
zh_result *zh_cell_drop(uint64_t, const uint8_t *, uint32_t, uint64_t, uint64_t);
zh_result *zh_value(const uint8_t *, uint32_t, uint64_t);
zh_result *zh_cancel_turn(uint64_t, uint32_t, const uint8_t *, uint32_t);
zh_result *zh_catalog(const uint8_t *, uint32_t);
zh_result *zh_reply(const uint8_t *, uint32_t, uint64_t);
// One run_on_hand call (src/core/offload.zig), freed with zh_offload_close.
typedef struct zh_offload zh_offload;
zh_result *zh_offload_tool(const uint8_t *, uint32_t);
zh_offload *zh_offload_open(const uint8_t *, uint32_t, const uint8_t *, uint32_t, uint64_t);
zh_result *zh_offload_hand(const zh_offload *);
zh_result *zh_offload_start(zh_offload *, uint32_t, const uint8_t *, uint32_t, const uint8_t *,
                            uint32_t);
zh_result *zh_offload_next(zh_offload *, uint32_t, const uint8_t *, uint32_t);
void zh_offload_close(zh_offload *);
uint32_t zh_result_kind(const zh_result *);
uint32_t zh_result_error(const zh_result *);
uint32_t zh_result_value(const zh_result *);
const uint8_t *zh_result_ptr(const zh_result *);
uint32_t zh_result_len(const zh_result *);
uint32_t zh_result_extra(const zh_result *);
const uint8_t *zh_result_extra_ptr(const zh_result *);
uint32_t zh_result_extra_len(const zh_result *);
void zh_result_free(zh_result *);

// A hand server's decisions (src/hand/server_wasm.zig). HandServer owns the connection, runs each
// call on its workspace, and frees each result with zs_result_free.
typedef struct zs_server zs_server;
typedef struct zs_result zs_result;
zs_server *zs_server_open(const uint8_t *, uint32_t);
zs_result *zs_server_pricing_error(const uint8_t *, uint32_t);
void zs_server_close(zs_server *);
zs_result *zs_server_disconnected(zs_server *);
zs_result *zs_server_cell_answer(zs_server *, const uint8_t *, uint32_t, uint32_t,
                                 const uint8_t *, uint32_t);
zs_result *zs_server_catalog(zs_server *);
zs_result *zs_server_stamp(zs_server *, const uint8_t *, uint32_t);
zs_result *zs_server_receive(zs_server *, const uint8_t *, uint32_t);
zs_result *zs_server_finish(zs_server *, const uint8_t *, uint32_t, const uint8_t *, uint32_t);
uint32_t zs_result_kind(const zs_result *);
uint32_t zs_result_error(const zs_result *);
const uint8_t *zs_result_ptr(const zs_result *);
uint32_t zs_result_len(const zs_result *);
void zs_result_free(zs_result *);

#endif
