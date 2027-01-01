// The C side of a probe: a test-only module that exposes calls of a package without an ABI of its own,
// for tools/differential. Each export takes one JSON object.
#ifndef ZEPTOS_PROBE_H
#define ZEPTOS_PROBE_H
#include "shim.h"

typedef struct probe_result probe_result;

MEMORY(probe)
TEXT(probe)

// Exports `probe_NAME(json)`, which Blood answers in `entry` by the number `kind`.
#define PROBE(name, kind, entry) \
  probe_result *EXPORT(probe_##name)(const uint8_t *at, uint32_t len) { \
    if (!given(at, len)) return NULL; \
    RESULT(probe_result, entry(REPLY, kind, at, len)); \
  }

#endif
