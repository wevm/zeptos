// Test-only exports of the provider protocols, which tools/differential/oracle/probe_protocol.zig has too. A
// protocol is 0 for Messages, 1 for Responses, 2 for Chat Completions and 3 for Interactions.
//
// - `zp_stream(protocol, split, max_calls, max_bytes, body)`: the outputs of an event stream that arrives
//   in two parts, one for each line, its errors, and a Chat reply's echo.
// - `zp_bench(protocol, rounds, body)`: reduces the stream `rounds` times, and returns the bytes of text.
// - `zp_write(kind, flags, n, a, b, c)`: what one of the request writers appends.
// - `zp_echo(content)`, `zp_segment(provider, segment)` and `zp_tag(provider, model)`: the parts of an
//   echo, a history segment as its provider reads it, and the tag of a writer.
#include "shim.h"

typedef struct zp_result zp_result;

uint32_t zeptos_blood_probe_stream(uint64_t reply, uint32_t protocol, uint32_t split, uint32_t max_calls, uint32_t max_bytes, const uint8_t *body, size_t len);
uint32_t zeptos_blood_probe_bench(uint32_t protocol, uint32_t rounds, const uint8_t *body, size_t len);
uint32_t zeptos_blood_probe_write(uint64_t reply, uint32_t kind, uint32_t flags, uint32_t n, const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len, const uint8_t *c, size_t c_len);
uint32_t zeptos_blood_probe_echo(uint64_t reply, const uint8_t *content, size_t len);
uint32_t zeptos_blood_probe_segment(uint64_t reply, const uint8_t *provider, size_t provider_len, const uint8_t *segment, size_t len);
uint32_t zeptos_blood_probe_tag(uint64_t reply, const uint8_t *provider, size_t provider_len, const uint8_t *model, size_t len);

MEMORY(zp)
TEXT(zp)

zp_result *EXPORT(zp_stream)(uint32_t protocol, uint32_t split, uint32_t max_calls, uint32_t max_bytes, const uint8_t *body, uint32_t len) {
  RESULT(zp_result, zeptos_blood_probe_stream(REPLY, protocol, split, max_calls, max_bytes, body, len));
}

uint32_t EXPORT(zp_bench)(uint32_t protocol, uint32_t rounds, const uint8_t *body, uint32_t len) {
  return zeptos_blood_probe_bench(protocol, rounds, body, len);
}

zp_result *EXPORT(zp_write)(uint32_t kind, uint32_t flags, uint32_t n, const uint8_t *a, uint32_t a_len, const uint8_t *b, uint32_t b_len, const uint8_t *c, uint32_t c_len) {
  RESULT(zp_result, zeptos_blood_probe_write(REPLY, kind, flags, n, a, a_len, b, b_len, c, c_len));
}

zp_result *EXPORT(zp_echo)(const uint8_t *content, uint32_t len) {
  RESULT(zp_result, zeptos_blood_probe_echo(REPLY, content, len));
}

zp_result *EXPORT(zp_segment)(const uint8_t *provider, uint32_t provider_len, const uint8_t *segment, uint32_t len) {
  RESULT(zp_result, zeptos_blood_probe_segment(REPLY, provider, provider_len, segment, len));
}

zp_result *EXPORT(zp_tag)(const uint8_t *provider, uint32_t provider_len, const uint8_t *model, uint32_t len) {
  RESULT(zp_result, zeptos_blood_probe_tag(REPLY, provider, provider_len, model, len));
}
