// The MCP client's symbols, `zm_*`. An era is 0 for 2026-07-28 and 1 for the 2025 era.
//
// - `zm_message(era, id, method, params, a, b)`: one JSON-RPC message, a notification when `id` is
//   negative. `params` is 0 for none, 1 for `initialize`, 2 for a list's next page with cursor `a`,
//   3 for `tools/call` of tool `a` with arguments `b`, and 4 for `notifications/cancelled` of the
//   request whose id `a` holds in decimal.
// - `zm_headers(era, method, session, call, name, arguments, schema)`: a POST's headers besides its
//   content type, as a JSON array of `[name, value]` pairs. `session` is empty for none. `call` is 1
//   for `tools/call`, with the tool's own name, its arguments and its input schema.
// - `zm_read(bytes)`: one message a server sent, as the JSON line `{"id","method","error","result"}`,
//   where `result` tells whether the result's bytes follow the line's `\n`.
// - `zm_body(content_type, body)`: the messages of an HTTP response body, as a JSON array of strings.
// - `zm_instructions(result)`: the instructions an opening response gives, or empty.
// - `zm_tools(server, result)`: one page of `tools/list`, as
//   `{"next","tools":[{"name","tool","description","inputSchema"}]}`. A tool whose `x-mcp-header`
//   breaks the rules also holds `"invalidHeaders":true`.
// - `zm_valid_server(name)`: 1 when `name` can name a server.
#include "shim.h"

typedef struct zm_result zm_result;

uint32_t zeptos_blood_mcp_message(uint64_t reply, uint32_t era, int64_t id, const uint8_t *method, size_t method_len, uint32_t params, const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len);
uint32_t zeptos_blood_mcp_headers(uint64_t reply, uint32_t era, const uint8_t *method, size_t method_len, const uint8_t *session, size_t session_len, uint32_t call, const uint8_t *name, size_t name_len, const uint8_t *arguments, size_t arguments_len, const uint8_t *schema, size_t schema_len);
uint32_t zeptos_blood_mcp_read(uint64_t reply, const uint8_t *bytes, size_t len);
uint32_t zeptos_blood_mcp_body(uint64_t reply, const uint8_t *type, size_t type_len, const uint8_t *body, size_t len);
uint32_t zeptos_blood_mcp_instructions(uint64_t reply, const uint8_t *result, size_t len);
uint32_t zeptos_blood_mcp_tools(uint64_t reply, const uint8_t *server, size_t server_len, const uint8_t *result, size_t len);
uint32_t zeptos_blood_mcp_valid_server(const uint8_t *name, size_t len);

MEMORY(zm)
TEXT(zm)

zm_result *EXPORT(zm_message)(uint32_t era, int64_t id, const uint8_t *method, uint32_t method_len, uint32_t params, const uint8_t *a, uint32_t a_len, const uint8_t *b, uint32_t b_len) {
  if (!given(method, method_len) || !given(a, a_len) || !given(b, b_len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_message(REPLY, era, id, method, method_len, params, a, a_len, b, b_len));
}

zm_result *EXPORT(zm_headers)(uint32_t era, const uint8_t *method, uint32_t method_len, const uint8_t *session, uint32_t session_len, uint32_t call, const uint8_t *name, uint32_t name_len, const uint8_t *arguments, uint32_t arguments_len, const uint8_t *schema, uint32_t schema_len) {
  if (!given(method, method_len) || !given(session, session_len) || !given(name, name_len) || !given(arguments, arguments_len) || !given(schema, schema_len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_headers(REPLY, era, method, method_len, session, session_len, call, name, name_len, arguments, arguments_len, schema, schema_len));
}

zm_result *EXPORT(zm_read)(const uint8_t *bytes, uint32_t len) {
  if (!given(bytes, len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_read(REPLY, bytes, len));
}

zm_result *EXPORT(zm_body)(const uint8_t *type, uint32_t type_len, const uint8_t *body, uint32_t len) {
  if (!given(type, type_len) || !given(body, len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_body(REPLY, type, type_len, body, len));
}

zm_result *EXPORT(zm_instructions)(const uint8_t *result, uint32_t len) {
  if (!given(result, len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_instructions(REPLY, result, len));
}

zm_result *EXPORT(zm_tools)(const uint8_t *server, uint32_t server_len, const uint8_t *result, uint32_t len) {
  if (!given(server, server_len) || !given(result, len)) return NULL;
  RESULT(zm_result, zeptos_blood_mcp_tools(REPLY, server, server_len, result, len));
}

uint32_t EXPORT(zm_valid_server)(const uint8_t *name, uint32_t len) {
  if (!given(name, len)) return 0;
  uint32_t valid = zeptos_blood_mcp_valid_server(name, len);
  CHECK();
  return valid;
}
