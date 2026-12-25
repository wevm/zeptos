#!/bin/bash
# The reward is 1 when /app/hello.py prints exactly "hi", else 0.
out=$(cd /app && python3 hello.py 2>/dev/null)
if [ "$out" = "hi" ]; then echo 1 > /logs/verifier/reward.txt; else echo 0 > /logs/verifier/reward.txt; fi
