// Test-only exports of the schema checker, which tools/differential/oracle/probe_schema.zig has too.
//
// - `zs_check(schema)`: `good`, or the error of the schema.
// - `zs_validate(schema, value)`: the errors of the value after `holds` or `fails`, or the error that
//   ends the check.
#include "shim.h"

typedef struct zs_result zs_result;

uint32_t zeptos_blood_probe_check(uint64_t reply, const uint8_t *schema, size_t len);
uint32_t zeptos_blood_probe_validate(uint64_t reply, const uint8_t *schema, size_t schema_len, const uint8_t *value, size_t len);

MEMORY(zs)
TEXT(zs)

zs_result *EXPORT(zs_check)(const uint8_t *schema, uint32_t len) {
  RESULT(zs_result, zeptos_blood_probe_check(REPLY, schema, len));
}

zs_result *EXPORT(zs_validate)(const uint8_t *schema, uint32_t schema_len, const uint8_t *value, uint32_t len) {
  RESULT(zs_result, zeptos_blood_probe_validate(REPLY, schema, schema_len, value, len));
}
