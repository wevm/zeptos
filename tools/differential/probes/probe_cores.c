// The pure cores behind test-only exports, which tools/differential/probe_cores.ts compares with the Zig
// of tools/differential/oracle/probe_cores.zig. Each takes one script of bytes and returns one text.
#include "shim.h"

typedef struct probe_result probe_result;

#define PROBE(core) \
  uint32_t zeptos_blood_probe_##core(uint64_t reply, const uint8_t *script, size_t len); \
  probe_result *EXPORT(probe_##core)(const uint8_t *script, uint32_t len) { \
    if (!given(script, len)) return NULL; \
    RESULT(probe_result, zeptos_blood_probe_##core(REPLY, script, len)); \
  }

MEMORY(probe)
TEXT(probe)

PROBE(turn)
PROBE(tools)
PROBE(queue)
PROBE(retry)
PROBE(classify)
PROBE(journal)
PROBE(record)
PROBE(compaction)
PROBE(hooks)
PROBE(cells)
PROBE(attachments)
PROBE(events)
PROBE(digest)
PROBE(price)
