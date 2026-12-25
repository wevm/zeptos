#!/bin/bash
# Writes /logs/verifier/reward.json with one 0 or 1 per constraint, and `reward`, 1 only when all hold.
cd /app
rm -f /tmp/checks
if ! grep -q calc_total util.py main.py; then echo old_name_gone=1 >> /tmp/checks; else echo old_name_gone=0 >> /tmp/checks; fi
if grep -q 'def sum_items' util.py; then echo new_name_defined=1 >> /tmp/checks; else echo new_name_defined=0 >> /tmp/checks; fi
if [ "$(python3 main.py 2>/dev/null)" = 6 ]; then echo output_same=1 >> /tmp/checks; else echo output_same=0 >> /tmp/checks; fi
python3 - "$@" <<'EOF'
import json, os
checks = {k: int(v) for k, v in (line.split("=") for line in open("/tmp/checks").read().split())}
checks["reward"] = int(all(checks.values()))
json.dump(checks, open("/logs/verifier/reward.json", "w"))
EOF
