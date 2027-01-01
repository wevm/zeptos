// The calls of blood/core/harness/claude for the differential calls (tools/differential/probe_claude.ts).
#include "probe.h"

uint32_t zeptos_blood_probe_claude(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);

PROBE(agents, 0, zeptos_blood_probe_claude)
PROBE(nested, 1, zeptos_blood_probe_claude)
PROBE(body, 2, zeptos_blood_probe_claude)
PROBE(head, 3, zeptos_blood_probe_claude)
PROBE(prompt, 4, zeptos_blood_probe_claude)
PROBE(steer, 5, zeptos_blood_probe_claude)
PROBE(notices, 6, zeptos_blood_probe_claude)
PROBE(held, 7, zeptos_blood_probe_claude)
PROBE(hook, 8, zeptos_blood_probe_claude)
PROBE(denied, 9, zeptos_blood_probe_claude)
PROBE(stop, 10, zeptos_blood_probe_claude)
PROBE(feedback, 11, zeptos_blood_probe_claude)
PROBE(enforcement, 12, zeptos_blood_probe_claude)
PROBE(holds, 13, zeptos_blood_probe_claude)
PROBE(moved, 14, zeptos_blood_probe_claude)
PROBE(request, 15, zeptos_blood_probe_claude)
PROBE(compaction, 16, zeptos_blood_probe_claude)
PROBE(summary, 17, zeptos_blood_probe_claude)
PROBE(defaults, 18, zeptos_blood_probe_claude)
PROBE(effect, 19, zeptos_blood_probe_claude)
