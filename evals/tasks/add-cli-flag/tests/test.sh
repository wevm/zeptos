#!/bin/bash
# Writes /logs/verifier/reward.json with one 0 or 1 per constraint, and `reward`, 1 only when all hold.
cd /app
rm -f /tmp/checks
if [ "$(python3 greet.py Ada --upper 2>/dev/null)" = 'HELLO, ADA!' ]; then echo flag_works=1 >> /tmp/checks; else echo flag_works=0 >> /tmp/checks; fi
if [ "$(python3 greet.py Ada 2>/dev/null)" = 'Hello, Ada!' ]; then echo default_unchanged=1 >> /tmp/checks; else echo default_unchanged=0 >> /tmp/checks; fi
python3 - "$@" <<'EOF'
import json, os
checks = {k: int(v) for k, v in (line.split("=") for line in open("/tmp/checks").read().split())}
checks["reward"] = int(all(checks.values()))
json.dump(checks, open("/logs/verifier/reward.json", "w"))
EOF
