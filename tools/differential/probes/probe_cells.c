// The calls of blood/cells for the differential calls (tools/differential/probe_cells.ts).
#include "probe.h"

uint32_t zeptos_blood_probe_cells(uint64_t reply, uint32_t kind, const uint8_t *at, size_t len);

PROBE(run, 0, zeptos_blood_probe_cells)
PROBE(wait, 1, zeptos_blood_probe_cells)
PROBE(blocks, 2, zeptos_blood_probe_cells)
PROBE(frame, 3, zeptos_blood_probe_cells)
PROBE(nested_tool, 4, zeptos_blood_probe_cells)
