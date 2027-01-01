// Test-only exports of `blood/reply`, which tools/differential/oracle/probe_reply.zig has too. A list of texts has a zero byte between two of them.
//
// - `zr_reply(protocol, max_bytes, max_results, max_calls, body, results)`: all that the engine
//   reads of the reply that an event stream makes. Each of `results` starts with a byte of flags, 1 for an
//   error and 2 for a JSON value.
// - `zr_stored(max_bytes, max_calls, bytes)`: the reply that a payload of the journal holds.
// - `zr_transcript(protocol, budget, segments)` and `zr_summary(notes, segments)`: a history's transcript,
//   and its compaction's request and message.
#include "shim.h"

typedef struct zr_result zr_result;

uint32_t zeptos_blood_probe_reply(uint64_t reply, uint32_t protocol, uint32_t max_bytes, uint32_t max_results, uint32_t max_calls, const uint8_t *body, size_t body_len, const uint8_t *results, size_t len);
uint32_t zeptos_blood_probe_stored(uint64_t reply, uint32_t max_bytes, uint32_t max_calls, const uint8_t *bytes, size_t len);
uint32_t zeptos_blood_probe_transcript(uint64_t reply, uint32_t protocol, uint32_t budget, const uint8_t *segments, size_t len);
uint32_t zeptos_blood_probe_summary(uint64_t reply, const uint8_t *notes, size_t notes_len, const uint8_t *segments, size_t len);

MEMORY(zr)
TEXT(zr)

zr_result *EXPORT(zr_reply)(uint32_t protocol, uint32_t max_bytes, uint32_t max_results, uint32_t max_calls, const uint8_t *body, uint32_t body_len, const uint8_t *results, uint32_t len) {
  RESULT(zr_result, zeptos_blood_probe_reply(REPLY, protocol, max_bytes, max_results, max_calls, body, body_len, results, len));
}

zr_result *EXPORT(zr_stored)(uint32_t max_bytes, uint32_t max_calls, const uint8_t *bytes, uint32_t len) {
  RESULT(zr_result, zeptos_blood_probe_stored(REPLY, max_bytes, max_calls, bytes, len));
}

zr_result *EXPORT(zr_transcript)(uint32_t protocol, uint32_t budget, const uint8_t *segments, uint32_t len) {
  RESULT(zr_result, zeptos_blood_probe_transcript(REPLY, protocol, budget, segments, len));
}

zr_result *EXPORT(zr_summary)(const uint8_t *notes, uint32_t notes_len, const uint8_t *segments, uint32_t len) {
  RESULT(zr_result, zeptos_blood_probe_summary(REPLY, notes, notes_len, segments, len));
}
