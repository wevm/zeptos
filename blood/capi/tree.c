// The agent tree's symbols, `zt_*`. The host owns the sessions: one engine for each node, each with its
// own store. It sends each agent tool call and each run event here, and runs the commands that come back
// on the node's engine. Node ids are u32, the root 0. A handle is 0 for a wrong argument.
//
// Four functions of the host, which a Wasm module imports from `env`, run while a call runs. None may
// call back into the tree.
//
// - `zt_host_post(tree, node)`: the node has mail, which `zt_serve` takes after the call. 1 when the
//   host can run the node, else 0, which closes a child just spawned.
// - `zt_host_kick(tree, node)`: the node was told to interrupt. The host serves it, so its turn gets its
//   cancel, and stops what its session waits on.
// - `zt_host_stop(tree, node)`: the node's session must have stopped when this returns.
// - `zt_host_save(tree, row, len)`: a row for the tree's log.
//
// The calls:
//
// - `zt_open(max_depth, max_nodes, policy, flags, labels)`: a tree whose root is node 0. `policy` is
//   empty, or 8 bytes: `max_up` and `max_down` for delegate, interrupt, close and budget. Bit 0 of
//   `flags` turns on the relative forms of the tools (D-7), and the bits above it hold the root's
//   harness: 0 claude, 1 codex, 2 grok, 3 generic, 4 gemini, 5 plain. `labels` is a JSON array of the
//   labels that `spawn_agent` takes, or empty. `zt_close` frees the tree.
// - `zt_call(tree, caller, name, input, model, effort, random, hand, place)`: one agent tool call, with
//   the caller's model and effort, and 16 random bytes for a child's session id. `place` is where the
//   host puts the child of a `spawn_agent` call (`place_of` of tree.blood). Kind 0 is the answer, and
//   `zt_result_error` tells an error. Kind 1 is an `interrupt_agent` of node `zt_result_value`: the host
//   waits while `zt_interrupting` returns 1, then answers with `zt_report`.
// - `zt_create_child(tree, parent, input, model, effort, random, hand)`: a child of the host's own. It
//   returns the child's id or a negative code (`tree_create_child` of tree.blood).
// - `zt_retain(tree, node)`: the host keeps the child. 0 when done, 1 for no child, 2 for a closed one.
// - `zt_serve(tree, node, idle)`: the node's mail as engine commands, each followed by a NUL byte.
//   `idle` is 1 when its engine runs no turn. Kind 1 means that a `cancel` goes first.
// - `zt_run(tree, node, event)`: run events and final assistant messages.
// - `zt_fail(tree, node, text)`: the node's session failed, so its turn fails and it closes.
// - `zt_settings(tree, node, root)`: a child's settings commands, each followed by a NUL byte, from the
//   root's `settings` command without its closing brace.
// - `zt_restore(tree, rows, journals)`: rebuilds a new tree from its log. `rows` and `journals` are
//   records of a little-endian u32 length and that many bytes, and a journal's record starts with its
//   node's id as a little-endian u32. 0 when it restored, 1 when the log is corrupt.
// - `zt_retask(tree, node)`: a restored child whose journal is empty gets its task again. 0 when done.
// - `zt_resumed(tree, node)`: a restored child's engine resumed without a turn to go on with.
// - `zt_close_node(tree, node)`, `zt_message(tree, node, prompt, steer)` and `zt_submit(tree, node,
//   prompt, steer, request, completion)`: the host closes a subtree, or prompts a child. 0 when done,
//   else 1 plus the refusal's tag.
// - `zt_withdraw(tree, node, request)`: 1 when it removed a prompt that no engine has.
// - `zt_status(tree, node)`: the tag of a `core.tree.Status`.
// - `zt_snapshot(tree)` and `zt_page(tree, start, limit, depth)`: the nodes as JSON, the root first.
#include "shim.h"

typedef struct zt_result zt_result;

typedef struct zeptos_blood_handle zt_tree;

#if defined(__wasm__)
#define HOST(name) __attribute__((import_module("env"), import_name(#name))) name
#else
// Blood's packages link as one object, so a program without a tree links these calls too, and defines none.
#define HOST(name) __attribute__((weak)) name
#endif

uint32_t HOST(zt_host_post)(uintptr_t tree, uint32_t node);
void HOST(zt_host_kick)(uintptr_t tree, uint32_t node);
void HOST(zt_host_stop)(uintptr_t tree, uint32_t node);
void HOST(zt_host_save)(uintptr_t tree, const uint8_t *row, uint32_t len);

#if !defined(__wasm__)
uint32_t zt_host_post(uintptr_t, uint32_t) { __builtin_trap(); }
void zt_host_kick(uintptr_t, uint32_t) { __builtin_trap(); }
void zt_host_stop(uintptr_t, uint32_t) { __builtin_trap(); }
void zt_host_save(uintptr_t, const uint8_t *, uint32_t) { __builtin_trap(); }
#endif

uint32_t zeptos_blood_tree_post(uint64_t host, uint32_t node) { return zt_host_post((uintptr_t)host, node); }
void zeptos_blood_tree_kick(uint64_t host, uint32_t node) { zt_host_kick((uintptr_t)host, node); }
void zeptos_blood_tree_save(uint64_t host, const uint8_t *row, size_t len) { zt_host_save((uintptr_t)host, row, (uint32_t)len); }

uint64_t zeptos_blood_tree_open(uint32_t max_depth, uint32_t max_nodes, const uint8_t *policy, size_t policy_len, uint32_t flags, const uint8_t *labels, size_t labels_len);
void zeptos_blood_tree_close(uint64_t raw);
uint32_t zeptos_blood_tree_call(uint64_t reply, uint64_t raw, uint64_t host, uint32_t caller, const uint8_t *name, size_t name_len, const uint8_t *input, size_t input_len, const uint8_t *model, size_t model_len, const uint8_t *effort, size_t effort_len, const uint8_t *random, size_t random_len, const uint8_t *hand, size_t hand_len, const uint8_t *place, size_t place_len);
int32_t zeptos_blood_tree_create_child(uint64_t raw, uint64_t host, uint32_t parent, const uint8_t *input, size_t input_len, const uint8_t *model, size_t model_len, const uint8_t *effort, size_t effort_len, const uint8_t *random, size_t random_len, const uint8_t *hand, size_t hand_len);
uint32_t zeptos_blood_tree_retain(uint64_t raw, uint64_t host, uint32_t node);
uint32_t zeptos_blood_tree_report(uint64_t reply, uint64_t raw, uint32_t caller, uint32_t node);
uint32_t zeptos_blood_tree_serve(uint64_t reply, uint64_t raw, uint64_t host, uint32_t node, uint32_t idle);
void zeptos_blood_tree_run(uint64_t raw, uint64_t host, uint32_t node, const uint8_t *event, size_t len);
void zeptos_blood_tree_fail(uint64_t raw, uint64_t host, uint32_t node, const uint8_t *text, size_t len);
uint32_t zeptos_blood_tree_settings(uint64_t reply, uint64_t raw, uint32_t node, const uint8_t *root, size_t len);
uint32_t zeptos_blood_tree_restore(uint64_t raw, uint64_t host, const uint8_t *rows, size_t rows_len, const uint8_t *journals, size_t journals_len);
uint32_t zeptos_blood_tree_retask(uint64_t raw, uint32_t node);
void zeptos_blood_tree_resumed(uint64_t raw, uint64_t host, uint32_t node);
uint32_t zeptos_blood_tree_close_node(uint64_t raw, uint32_t node);
uint32_t zeptos_blood_tree_next_stop(uint64_t raw, uint64_t host);
void zeptos_blood_tree_stopped(uint64_t raw, uint64_t host, uint32_t node);
uint32_t zeptos_blood_tree_closed(uint64_t reply, uint64_t raw, uint32_t caller, const uint8_t *stopped, size_t len);
uint32_t zeptos_blood_tree_submit(uint64_t raw, uint64_t host, uint32_t node, const uint8_t *prompt, size_t prompt_len, uint32_t steer, uint32_t named, const uint8_t *request, size_t request_len, const uint8_t *completion, size_t completion_len);
uint32_t zeptos_blood_tree_withdraw(uint64_t raw, uint64_t host, uint32_t node, const uint8_t *request, size_t len);
uint32_t zeptos_blood_tree_status(uint64_t raw, uint32_t node);
uint32_t zeptos_blood_tree_interrupting(uint64_t raw, uint32_t caller, uint32_t node);
uint32_t zeptos_blood_tree_page(uint64_t reply, uint64_t raw, uint32_t start, uint32_t limit, uint32_t depth);

MEMORY(zt)
TEXT(zt)
FIELD(zt, kind, uint32_t)
FIELD(zt, error, uint32_t)
FIELD(zt, value, uint32_t)

// The status of a node that does not exist.
#define CLOSED 6
#define HANDLE ((uint64_t)(uintptr_t)t)

zt_tree *EXPORT(zt_open)(uint32_t max_depth, uint32_t max_nodes, const uint8_t *policy, uint32_t policy_len, uint32_t flags, const uint8_t *labels, uint32_t labels_len) {
  if (!given(policy, policy_len) || !given(labels, labels_len)) return NULL;
  uint64_t box = zeptos_blood_tree_open(max_depth, max_nodes, policy, policy_len, flags, labels, labels_len);
  CHECK();
  zt_tree *t = zeptos_blood_handle_new(box);
  if (t == NULL && box != 0) zeptos_blood_tree_close(box);
  return t;
}

void EXPORT(zt_close)(zt_tree *t) {
  if (t == NULL) return;
  zeptos_blood_tree_close(t->box);
  CHECK();
  zeptos_blood_drop(t, sizeof *t);
}

// The nodes that a close stopped, as little-endian u32.
struct nodes {
  uint8_t *at;
  size_t len;
  size_t size;
};

static uint32_t add(struct nodes *nodes, uint32_t node) {
  if (nodes->len == nodes->size) {
    size_t size = nodes->size == 0 ? 64 : nodes->size * 2;
    uint8_t *grown = zeptos_blood_take(size);
    if (grown == NULL) return 0;
    if (nodes->len > 0) memcpy(grown, nodes->at, nodes->len);
    zeptos_blood_drop(nodes->at, nodes->size);
    nodes->at = grown;
    nodes->size = size;
  }
  for (int i = 0; i < 4; i++) nodes->at[nodes->len++] = (uint8_t)(node >> 8 * i);
  return 1;
}

// Goes on with a close that Blood began. No call is open while the host stops a node, so a native host may
// call the tree from `zt_host_stop`, or let another thread do so. Returns 0 when no memory is left.
static uint32_t stop_all(zt_tree *t, struct nodes *stopped) {
  uint32_t kept = 1;
  for (;;) {
    uint32_t node = zeptos_blood_tree_next_stop(t->box, HANDLE);
    if (LOST()) return 0;
    if (node == UINT32_MAX) return kept;
    zt_host_stop((uintptr_t)t, node);
    zeptos_blood_tree_stopped(t->box, HANDLE, node);
    if (LOST()) return 0;
    if (stopped != NULL) kept &= add(stopped, node);
  }
}

// What Blood returns when nodes stop before the host gets an answer (tree.blood).
#define CLOSES 2
#define ABANDONED (-100)
// What `zt_create_child` returns when the host can run no more sessions: -4 and the tag of a full table.
#define FULL (-10)

// Ends the tool call whose first half returned `done`.
static uint32_t finish(struct zeptos_blood_result *r, zt_tree *t, uint32_t caller, uint32_t done) {
  CHECK();
  if (done != CLOSES) return done;
  struct nodes stopped = {0};
  done = stop_all(t, &stopped);
  // A spawn that the host could not run has its answer already.
  if (done != 0 && r->text == NULL) done = zeptos_blood_tree_closed(REPLY, t->box, caller, stopped.at, stopped.len);
  zeptos_blood_drop(stopped.at, stopped.size);
  return done;
}

zt_result *EXPORT(zt_call)(zt_tree *t, uint32_t caller, const uint8_t *name, uint32_t name_len, const uint8_t *input, uint32_t input_len, const uint8_t *model, uint32_t model_len, const uint8_t *effort, uint32_t effort_len, const uint8_t *random, const uint8_t *hand, uint32_t hand_len, const uint8_t *place, uint32_t place_len) {
  if (t == NULL || !given(name, name_len) || !given(input, input_len) || !given(model, model_len) || !given(effort, effort_len) || random == NULL || !given(hand, hand_len) || !given(place, place_len)) return NULL;
  RESULT(zt_result, finish(r, t, caller, zeptos_blood_tree_call(REPLY, t->box, HANDLE, caller, name, name_len, input, input_len, model, model_len, effort, effort_len, random, 16, hand, hand_len, place, place_len)));
}

int32_t EXPORT(zt_create_child)(zt_tree *t, uint32_t parent, const uint8_t *input, uint32_t input_len, const uint8_t *model, uint32_t model_len, const uint8_t *effort, uint32_t effort_len, const uint8_t *random, const uint8_t *hand, uint32_t hand_len) {
  if (t == NULL) return -3;
  if (!given(input, input_len) || !given(model, model_len) || !given(effort, effort_len) || random == NULL || !given(hand, hand_len)) return -2;
  int32_t id = zeptos_blood_tree_create_child(t->box, HANDLE, parent, input, input_len, model, model_len, effort, effort_len, random, 16, hand, hand_len);
  CHECK();
  if (id != ABANDONED) return id;
  stop_all(t, NULL);
  return FULL;
}

uint32_t EXPORT(zt_retain)(zt_tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_retain(t->box, HANDLE, node);
  CHECK();
  return code;
}

zt_result *EXPORT(zt_report)(zt_tree *t, uint32_t caller, uint32_t node) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_report(REPLY, t->box, caller, node));
}

zt_result *EXPORT(zt_serve)(zt_tree *t, uint32_t node, uint32_t idle) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_serve(REPLY, t->box, HANDLE, node, idle));
}

void EXPORT(zt_run)(zt_tree *t, uint32_t node, const uint8_t *event, uint32_t len) {
  if (t == NULL || !given(event, len)) return;
  zeptos_blood_tree_run(t->box, HANDLE, node, event, len);
  CHECK();
}

void EXPORT(zt_fail)(zt_tree *t, uint32_t node, const uint8_t *text, uint32_t len) {
  if (t == NULL || !given(text, len)) return;
  zeptos_blood_tree_fail(t->box, HANDLE, node, text, len);
  CHECK();
}

zt_result *EXPORT(zt_settings)(zt_tree *t, uint32_t node, const uint8_t *root, uint32_t len) {
  if (t == NULL || !given(root, len)) return NULL;
  RESULT(zt_result, zeptos_blood_tree_settings(REPLY, t->box, node, root, len));
}

uint32_t EXPORT(zt_restore)(zt_tree *t, const uint8_t *rows, uint32_t rows_len, const uint8_t *journals, uint32_t journals_len) {
  if (t == NULL || !given(rows, rows_len) || !given(journals, journals_len)) return 1;
  uint32_t code = zeptos_blood_tree_restore(t->box, HANDLE, rows, rows_len, journals, journals_len);
  CHECK();
  return code;
}

uint32_t EXPORT(zt_retask)(zt_tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_retask(t->box, node);
  CHECK();
  return code;
}

void EXPORT(zt_resumed)(zt_tree *t, uint32_t node) {
  if (t == NULL) return;
  zeptos_blood_tree_resumed(t->box, HANDLE, node);
  CHECK();
}

uint32_t EXPORT(zt_close_node)(zt_tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_close_node(t->box, node);
  CHECK();
  if (code == 0) stop_all(t, NULL);
  return code;
}

static uint32_t submit(zt_tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer, uint32_t named, const uint8_t *request, uint32_t request_len, const uint8_t *completion, uint32_t completion_len) {
  if (t == NULL || !given(prompt, prompt_len) || !given(request, request_len) || !given(completion, completion_len)) return 1;
  uint32_t code = zeptos_blood_tree_submit(t->box, HANDLE, node, prompt, prompt_len, steer, named, request, request_len, completion, completion_len);
  CHECK();
  return code;
}

uint32_t EXPORT(zt_message)(zt_tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer) {
  return submit(t, node, prompt, prompt_len, steer, 0, NULL, 0, NULL, 0);
}

uint32_t EXPORT(zt_submit)(zt_tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer, const uint8_t *request, uint32_t request_len, const uint8_t *completion, uint32_t completion_len) {
  return submit(t, node, prompt, prompt_len, steer, 1, request, request_len, completion, completion_len);
}

uint32_t EXPORT(zt_withdraw)(zt_tree *t, uint32_t node, const uint8_t *request, uint32_t len) {
  if (t == NULL || !given(request, len)) return 0;
  uint32_t found = zeptos_blood_tree_withdraw(t->box, HANDLE, node, request, len);
  CHECK();
  return found;
}

uint32_t EXPORT(zt_status)(zt_tree *t, uint32_t node) {
  if (t == NULL) return CLOSED;
  uint32_t status = zeptos_blood_tree_status(t->box, node);
  CHECK();
  return status;
}

uint32_t EXPORT(zt_interrupting)(zt_tree *t, uint32_t caller, uint32_t node) {
  if (t == NULL) return 0;
  uint32_t waits = zeptos_blood_tree_interrupting(t->box, caller, node);
  CHECK();
  return waits;
}

zt_result *EXPORT(zt_page)(zt_tree *t, uint32_t start, uint32_t limit, uint32_t depth) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_page(REPLY, t->box, start, limit, depth));
}

zt_result *EXPORT(zt_snapshot)(zt_tree *t) { return zt_page(t, 0, UINT32_MAX, UINT32_MAX); }

#if !defined(__wasm__)
// What the Zig host needs beside the calls above (bindings/zig/tree.zig). It schedules its agents by the
// table, so it reads the table after each call, and it loads only the journals that a restore reads.
uint32_t zeptos_blood_tree_view(uint64_t reply, uint64_t raw);
uint32_t zeptos_blood_tree_record(uint64_t reply, uint64_t raw, uint32_t node);
uint32_t zeptos_blood_tree_restore_rows(uint64_t raw, const uint8_t *rows, size_t len);
uint32_t zeptos_blood_tree_wanted(uint64_t reply, uint64_t raw);
uint32_t zeptos_blood_tree_restore_mail(uint64_t raw, uint64_t host, const uint8_t *journals, size_t len);
void zeptos_blood_tree_tell(uint64_t raw, uint64_t host, uint32_t node, const uint8_t *command, size_t len);
void zeptos_blood_tree_lose(uint64_t raw, uint32_t node);
void zeptos_blood_tree_limit_unread(uint64_t raw, uint32_t unread);

// Keeps `host` with the tree, and returns it from the handle that a callback names.
void zt_set_host(zt_tree *t, void *host) { t->host = host; }
void *zt_get_host(uintptr_t tree) { return ((zt_tree *)tree)->host; }

// The nodes as they stand, and what one node keeps from its start (blood/tree/view.blood).
zt_result *zt_view(zt_tree *t) { RESULT(zt_result, zeptos_blood_tree_view(REPLY, t->box)); }
zt_result *zt_record(zt_tree *t, uint32_t node) { RESULT(zt_result, zeptos_blood_tree_record(REPLY, t->box, node)); }

// `zt_restore` in two halves, each 0 when it is done. Between them `zt_wanted` lists the nodes, as u32,
// whose journals the second half reads.
uint32_t zt_restore_rows(zt_tree *t, const uint8_t *rows, size_t len) { NUMBER(1, zeptos_blood_tree_restore_rows(t->box, rows, len)); }
zt_result *zt_wanted(zt_tree *t) { RESULT(zt_result, zeptos_blood_tree_wanted(REPLY, t->box)); }
uint32_t zt_restore_mail(zt_tree *t, const uint8_t *journals, size_t len) { NUMBER(1, zeptos_blood_tree_restore_mail(t->box, HANDLE, journals, len)); }

// Sends a command of the host's own to a node, such as the cancel of one request.
void zt_tell(zt_tree *t, uint32_t node, const uint8_t *command, size_t len) { ACT(1, zeptos_blood_tree_tell(t->box, HANDLE, node, command, len)); }
// No drive can run a restored node, so it is closed.
void zt_lose(zt_tree *t, uint32_t node) { ACT(1, zeptos_blood_tree_lose(t->box, node)); }
// The most unread messages a node holds, 64 unless a simulation lowers it.
void zt_limit_unread(zt_tree *t, uint32_t unread) { ACT(1, zeptos_blood_tree_limit_unread(t->box, unread)); }
#endif
