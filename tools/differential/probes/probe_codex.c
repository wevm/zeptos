// The calls of the codex, generic, grok and gemini harnesses for the differential calls
// (tools/differential/probe_codex.ts).
#include "probe.h"

uint32_t zeptos_blood_probe_codex(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);
uint32_t zeptos_blood_probe_generic(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);
uint32_t zeptos_blood_probe_grok(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);
uint32_t zeptos_blood_probe_gemini(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);

PROBE(body, 0, zeptos_blood_probe_codex)
PROBE(head, 1, zeptos_blood_probe_codex)
PROBE(prompt, 2, zeptos_blood_probe_codex)
PROBE(steer, 3, zeptos_blood_probe_codex)
PROBE(summary, 4, zeptos_blood_probe_codex)
PROBE(request, 5, zeptos_blood_probe_codex)
PROBE(hooks, 6, zeptos_blood_probe_codex)
PROBE(stop, 7, zeptos_blood_probe_codex)
PROBE(denied, 8, zeptos_blood_probe_codex)
PROBE(hands, 9, zeptos_blood_probe_codex)
PROBE(model, 10, zeptos_blood_probe_codex)
PROBE(cut, 11, zeptos_blood_probe_codex)
PROBE(effect, 12, zeptos_blood_probe_codex)
PROBE(output_id, 13, zeptos_blood_probe_codex)
PROBE(feedback, 14, zeptos_blood_probe_codex)
PROBE(generic_body, 0, zeptos_blood_probe_generic)
PROBE(generic_prompt, 1, zeptos_blood_probe_generic)
PROBE(generic_hook, 2, zeptos_blood_probe_generic)
PROBE(generic_denied, 3, zeptos_blood_probe_generic)
PROBE(generic_holds, 4, zeptos_blood_probe_generic)
PROBE(generic_feedback, 5, zeptos_blood_probe_generic)
PROBE(generic_effect, 6, zeptos_blood_probe_generic)
PROBE(grok_body, 0, zeptos_blood_probe_grok)
PROBE(grok_prompt, 1, zeptos_blood_probe_grok)
PROBE(grok_summary, 2, zeptos_blood_probe_grok)
PROBE(grok_request, 3, zeptos_blood_probe_grok)
PROBE(grok_effect, 4, zeptos_blood_probe_grok)
PROBE(gemini_body, 0, zeptos_blood_probe_gemini)
PROBE(gemini_prompt, 1, zeptos_blood_probe_gemini)
PROBE(gemini_summary, 2, zeptos_blood_probe_gemini)
PROBE(gemini_request, 3, zeptos_blood_probe_gemini)
PROBE(gemini_notice, 4, zeptos_blood_probe_gemini)
PROBE(gemini_effect, 5, zeptos_blood_probe_gemini)
