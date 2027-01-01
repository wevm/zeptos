// The voice's symbols, `zv_*`.
//
// - `zv_open(dialect)` and `zv_close(voice)`, with `dialect` 0 for GPT-Live and 1 for Gemini Live.
// - `zv_step(voice, input)`: one input as JSON, and the actions as a JSON array. The inputs are
//   `{"type":"live","json":TEXT}`, `{"type":"disconnected","reason":TEXT}`,
//   `{"type":"history"|"event","kind":KIND,...}` with KIND one of `prompt` (`request_id`, `text`), `steered`
//   (`request_id`, `from`), `started`, `message` (`request_id`, `text`), `tool` (`request_id`, `tool`),
//   `completed` and `failed` (`request_id`, `reason`), `{"type":"routed","id":ID,"request_id":ID}` or with
//   `failed` instead of `request_id`, and `{"type":"close"}`. The actions are `{"type":"send","event":TEXT}`,
//   `route`, `delegated`, `routed`, `settled` (`ids`, `outcome` of `answered` or `failed`, `text`),
//   `live_error`, `unexpected` (`text`) and `ended` (`reason`).
// - `zv_session_config(config)`: the session config for `{"dialect","model","voice","instructions"}`, each
//   optional, with `gpt-live` the default dialect and `gemini` the other.
#include "shim.h"

typedef struct zv_result zv_result;
typedef struct zv_voice zv_voice;

uint64_t zeptos_blood_voice_open(uint32_t dialect);
void zeptos_blood_voice_close(uint64_t box);
uint32_t zeptos_blood_voice_step(uint64_t reply, uint64_t box, const uint8_t *input, size_t len);
uint32_t zeptos_blood_voice_config(uint64_t reply, const uint8_t *config, size_t len);

MEMORY(zv)
TEXT(zv)

zv_voice *EXPORT(zv_open)(uint32_t dialect) {
  uint64_t box = zeptos_blood_voice_open(dialect);
  CHECK();
  struct zeptos_blood_handle *h = zeptos_blood_handle_new(box);
  if (h == NULL && box != 0) zeptos_blood_voice_close(box);
  return (zv_voice *)h;
}

void EXPORT(zv_close)(zv_voice *voice) {
  uint64_t box = zeptos_blood_handle_end((struct zeptos_blood_handle *)voice);
  if (box != 0) zeptos_blood_voice_close(box);
  CHECK();
}

zv_result *EXPORT(zv_step)(zv_voice *voice, const uint8_t *input, uint32_t len) {
  if (voice == NULL || !given(input, len)) return NULL;
  RESULT(zv_result, zeptos_blood_voice_step(REPLY, box_of(voice), input, len));
}

zv_result *EXPORT(zv_session_config)(const uint8_t *config, uint32_t len) {
  if (!given(config, len)) return NULL;
  RESULT(zv_result, zeptos_blood_voice_config(REPLY, config, len));
}
