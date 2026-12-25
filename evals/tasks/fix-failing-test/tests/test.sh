#!/bin/bash
# Writes /logs/verifier/reward.json with one 0 or 1 per constraint, and `reward`, 1 only when all hold.
cd /app
rm -f /tmp/checks
if python3 -m unittest test_stats >/dev/null 2>&1; then echo tests_pass=1 >> /tmp/checks; else echo tests_pass=0 >> /tmp/checks; fi
if [ "$(sha256sum test_stats.py | cut -c1-64)" = "$(sha256sum /tests/test_stats.py | cut -c1-64)" ]; then echo test_unchanged=1 >> /tmp/checks; else echo test_unchanged=0 >> /tmp/checks; fi
python3 - "$@" <<'EOF'
import json, os
checks = {k: int(v) for k, v in (line.split("=") for line in open("/tmp/checks").read().split())}
checks["reward"] = int(all(checks.values()))
json.dump(checks, open("/logs/verifier/reward.json", "w"))
EOF
