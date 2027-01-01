// The symbols of the Claude Code bridge, `zk_*`.
//
// - `zk_constants()`: `{"probeArgs","probeLine","env","unset"}`, the probe's arguments and its one line, the
//   variables each process gets as `[name, value]` pairs, and the ones it never inherits.
// - `zk_new()` and `zk_delete(bridge)`: one session's bridge.
// - `zk_request(bridge, body, fresh)`: one Messages request. `fresh` points at 72 bytes, two random UUIDs in
//   their text form. The result is a JSON line `{"stop","start","failure","stdin"}`, then the bytes for
//   stdin. `stop` asks the host to stop the running process, `start` is null or the arguments of a process
//   to start after the program's name, `failure` is null or the failed response, and `stdin` counts the
//   bytes after the line.
// - `zk_line(bridge, bytes)`: one line the process wrote. The result is a JSON line
//   `{"event","failure","stdin"}`, then `stdin` bytes for stdin, then the response's next bytes. `event` is
//   `none`, `head` (the response opened with status 200), `end` (its body ended), or `failed` (it failed
//   before it opened, with `failure`).
// - `zk_exited(bridge)`: the process exited, in the form of `zk_line`.
// - `zk_close(bridge)`: the host closed the response. The result is the bytes for stdin, which interrupt a
//   turn that had not ended.
// - `zk_probe(bytes)`: one line a probe read, as `null`, or as
//   `{"version","signedIn","email","subscription"}` once it is the answer to `initialize`.
//
// A failure is `{"status","body","resetsAt"}`: the HTTP status, the error body the Messages API sends, and
// when the provider asked to wait, in Unix seconds, or null.
#include "shim.h"

typedef struct zk_result zk_result;
typedef struct zk_bridge zk_bridge;

uint32_t zeptos_blood_claude_code_constants(uint64_t reply);
uint64_t zeptos_blood_claude_code_new(void);
void zeptos_blood_claude_code_delete(uint64_t box);
uint32_t zeptos_blood_claude_code_request(uint64_t reply, uint64_t box, const uint8_t *body, size_t len, const uint8_t *fresh, size_t fresh_len);
uint32_t zeptos_blood_claude_code_line(uint64_t reply, uint64_t box, const uint8_t *line, size_t len);
uint32_t zeptos_blood_claude_code_exited(uint64_t reply, uint64_t box);
uint32_t zeptos_blood_claude_code_close(uint64_t reply, uint64_t box);
uint32_t zeptos_blood_claude_code_probe(uint64_t reply, const uint8_t *line, size_t len);

MEMORY(zk)
TEXT(zk)

zk_result *EXPORT(zk_constants)(void) {
  RESULT(zk_result, zeptos_blood_claude_code_constants(REPLY));
}

zk_bridge *EXPORT(zk_new)(void) {
  uint64_t box = zeptos_blood_claude_code_new();
  CHECK();
  struct zeptos_blood_handle *h = zeptos_blood_handle_new(box);
  if (h == NULL && box != 0) zeptos_blood_claude_code_delete(box);
  return (zk_bridge *)h;
}

void EXPORT(zk_delete)(zk_bridge *bridge) {
  uint64_t box = zeptos_blood_handle_end((struct zeptos_blood_handle *)bridge);
  if (box != 0) zeptos_blood_claude_code_delete(box);
  CHECK();
}

zk_result *EXPORT(zk_request)(zk_bridge *bridge, const uint8_t *body, uint32_t len, const uint8_t *fresh) {
  if (bridge == NULL || !given(body, len) || fresh == NULL) return NULL;
  RESULT(zk_result, zeptos_blood_claude_code_request(REPLY, box_of(bridge), body, len, fresh, 72));
}

zk_result *EXPORT(zk_line)(zk_bridge *bridge, const uint8_t *line, uint32_t len) {
  if (bridge == NULL || !given(line, len)) return NULL;
  RESULT(zk_result, zeptos_blood_claude_code_line(REPLY, box_of(bridge), line, len));
}

zk_result *EXPORT(zk_exited)(zk_bridge *bridge) {
  if (bridge == NULL) return NULL;
  RESULT(zk_result, zeptos_blood_claude_code_exited(REPLY, box_of(bridge)));
}

zk_result *EXPORT(zk_close)(zk_bridge *bridge) {
  if (bridge == NULL) return NULL;
  RESULT(zk_result, zeptos_blood_claude_code_close(REPLY, box_of(bridge)));
}

zk_result *EXPORT(zk_probe)(const uint8_t *line, uint32_t len) {
  if (!given(line, len)) return NULL;
  RESULT(zk_result, zeptos_blood_claude_code_probe(REPLY, line, len));
}
