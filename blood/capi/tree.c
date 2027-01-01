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

struct tree { uint64_t box; };

#if defined(__wasm__)
#define HOST(name) __attribute__((import_module("env"), import_name(#name))) name
#else
#define HOST(name) name
#endif

extern uint32_t HOST(zt_host_post)(uintptr_t tree, uint32_t node);
extern void HOST(zt_host_kick)(uintptr_t tree, uint32_t node);
extern void HOST(zt_host_stop)(uintptr_t tree, uint32_t node);
extern void HOST(zt_host_save)(uintptr_t tree, const uint8_t *row, uint32_t len);

uint32_t zeptos_blood_tree_post(uint64_t host, uint32_t node) { return zt_host_post((uintptr_t)host, node); }
void zeptos_blood_tree_kick(uint64_t host, uint32_t node) { zt_host_kick((uintptr_t)host, node); }
void zeptos_blood_tree_stop(uint64_t host, uint32_t node) { zt_host_stop((uintptr_t)host, node); }
void zeptos_blood_tree_save(uint64_t host, const uint8_t *row, size_t len) { zt_host_save((uintptr_t)host, row, (uint32_t)len); }

void zeptos_blood_tree_mark(uint64_t reply, uint32_t kind, uint32_t error, uint32_t value) {
  struct zeptos_blood_result *r = (struct zeptos_blood_result *)(uintptr_t)reply;
  r->kind = kind;
  r->error = error;
  r->value = value;
}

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
uint32_t zeptos_blood_tree_close_node(uint64_t raw, uint64_t host, uint32_t node);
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

struct tree *EXPORT(zt_open)(uint32_t max_depth, uint32_t max_nodes, const uint8_t *policy, uint32_t policy_len, uint32_t flags, const uint8_t *labels, uint32_t labels_len) {
  if (!given(policy, policy_len) || !given(labels, labels_len)) return NULL;
  struct tree *t = zeptos_blood_take(sizeof *t);
  if (t == NULL) return NULL;
  t->box = zeptos_blood_tree_open(max_depth, max_nodes, policy, policy_len, flags, labels, labels_len);
  CHECK();
  if (t->box != 0) return t;
  zeptos_blood_drop(t, sizeof *t);
  return NULL;
}

void EXPORT(zt_close)(struct tree *t) {
  if (t == NULL) return;
  zeptos_blood_tree_close(t->box);
  CHECK();
  zeptos_blood_drop(t, sizeof *t);
}

zt_result *EXPORT(zt_call)(struct tree *t, uint32_t caller, const uint8_t *name, uint32_t name_len, const uint8_t *input, uint32_t input_len, const uint8_t *model, uint32_t model_len, const uint8_t *effort, uint32_t effort_len, const uint8_t *random, const uint8_t *hand, uint32_t hand_len, const uint8_t *place, uint32_t place_len) {
  if (t == NULL || !given(name, name_len) || !given(input, input_len) || !given(model, model_len) || !given(effort, effort_len) || random == NULL || !given(hand, hand_len) || !given(place, place_len)) return NULL;
  RESULT(zt_result, zeptos_blood_tree_call(REPLY, t->box, HANDLE, caller, name, name_len, input, input_len, model, model_len, effort, effort_len, random, 16, hand, hand_len, place, place_len));
}

int32_t EXPORT(zt_create_child)(struct tree *t, uint32_t parent, const uint8_t *input, uint32_t input_len, const uint8_t *model, uint32_t model_len, const uint8_t *effort, uint32_t effort_len, const uint8_t *random, const uint8_t *hand, uint32_t hand_len) {
  if (t == NULL) return -3;
  if (!given(input, input_len) || !given(model, model_len) || !given(effort, effort_len) || random == NULL || !given(hand, hand_len)) return -2;
  int32_t id = zeptos_blood_tree_create_child(t->box, HANDLE, parent, input, input_len, model, model_len, effort, effort_len, random, 16, hand, hand_len);
  CHECK();
  return id;
}

uint32_t EXPORT(zt_retain)(struct tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_retain(t->box, HANDLE, node);
  CHECK();
  return code;
}

zt_result *EXPORT(zt_report)(struct tree *t, uint32_t caller, uint32_t node) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_report(REPLY, t->box, caller, node));
}

zt_result *EXPORT(zt_serve)(struct tree *t, uint32_t node, uint32_t idle) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_serve(REPLY, t->box, HANDLE, node, idle));
}

void EXPORT(zt_run)(struct tree *t, uint32_t node, const uint8_t *event, uint32_t len) {
  if (t == NULL || !given(event, len)) return;
  zeptos_blood_tree_run(t->box, HANDLE, node, event, len);
  CHECK();
}

void EXPORT(zt_fail)(struct tree *t, uint32_t node, const uint8_t *text, uint32_t len) {
  if (t == NULL || !given(text, len)) return;
  zeptos_blood_tree_fail(t->box, HANDLE, node, text, len);
  CHECK();
}

zt_result *EXPORT(zt_settings)(struct tree *t, uint32_t node, const uint8_t *root, uint32_t len) {
  if (t == NULL || !given(root, len)) return NULL;
  RESULT(zt_result, zeptos_blood_tree_settings(REPLY, t->box, node, root, len));
}

uint32_t EXPORT(zt_restore)(struct tree *t, const uint8_t *rows, uint32_t rows_len, const uint8_t *journals, uint32_t journals_len) {
  if (t == NULL || !given(rows, rows_len) || !given(journals, journals_len)) return 1;
  uint32_t code = zeptos_blood_tree_restore(t->box, HANDLE, rows, rows_len, journals, journals_len);
  CHECK();
  return code;
}

uint32_t EXPORT(zt_retask)(struct tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_retask(t->box, node);
  CHECK();
  return code;
}

void EXPORT(zt_resumed)(struct tree *t, uint32_t node) {
  if (t == NULL) return;
  zeptos_blood_tree_resumed(t->box, HANDLE, node);
  CHECK();
}

uint32_t EXPORT(zt_close_node)(struct tree *t, uint32_t node) {
  if (t == NULL) return 1;
  uint32_t code = zeptos_blood_tree_close_node(t->box, HANDLE, node);
  CHECK();
  return code;
}

static uint32_t submit(struct tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer, uint32_t named, const uint8_t *request, uint32_t request_len, const uint8_t *completion, uint32_t completion_len) {
  if (t == NULL || !given(prompt, prompt_len) || !given(request, request_len) || !given(completion, completion_len)) return 1;
  uint32_t code = zeptos_blood_tree_submit(t->box, HANDLE, node, prompt, prompt_len, steer, named, request, request_len, completion, completion_len);
  CHECK();
  return code;
}

uint32_t EXPORT(zt_message)(struct tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer) {
  return submit(t, node, prompt, prompt_len, steer, 0, NULL, 0, NULL, 0);
}

uint32_t EXPORT(zt_submit)(struct tree *t, uint32_t node, const uint8_t *prompt, uint32_t prompt_len, uint32_t steer, const uint8_t *request, uint32_t request_len, const uint8_t *completion, uint32_t completion_len) {
  return submit(t, node, prompt, prompt_len, steer, 1, request, request_len, completion, completion_len);
}

uint32_t EXPORT(zt_withdraw)(struct tree *t, uint32_t node, const uint8_t *request, uint32_t len) {
  if (t == NULL || !given(request, len)) return 0;
  uint32_t found = zeptos_blood_tree_withdraw(t->box, HANDLE, node, request, len);
  CHECK();
  return found;
}

uint32_t EXPORT(zt_status)(struct tree *t, uint32_t node) {
  if (t == NULL) return CLOSED;
  uint32_t status = zeptos_blood_tree_status(t->box, node);
  CHECK();
  return status;
}

uint32_t EXPORT(zt_interrupting)(struct tree *t, uint32_t caller, uint32_t node) {
  if (t == NULL) return 0;
  uint32_t waits = zeptos_blood_tree_interrupting(t->box, caller, node);
  CHECK();
  return waits;
}

zt_result *EXPORT(zt_page)(struct tree *t, uint32_t start, uint32_t limit, uint32_t depth) {
  if (t == NULL) return NULL;
  RESULT(zt_result, zeptos_blood_tree_page(REPLY, t->box, start, limit, depth));
}

zt_result *EXPORT(zt_snapshot)(struct tree *t) { return zt_page(t, 0, UINT32_MAX, UINT32_MAX); }
