#!/bin/bash
# Writes /logs/verifier/reward.json with one 0 or 1 per constraint, and `reward`, 1 only when all hold.
cd /app
rm -f /tmp/checks
if python3 -c 'from roman import to_roman as r; assert [r(1),r(4),r(9),r(14),r(40),r(90),r(400),r(1994),r(3999)]==["I","IV","IX","XIV","XL","XC","CD","MCMXCIV","MMMCMXCIX"]' 2>/dev/null; then echo roman=1 >> /tmp/checks; else echo roman=0 >> /tmp/checks; fi
if python3 -c 'from words import count_words as c; assert c("The cat. the CAT, a dog!")=={"the":2,"cat":2,"a":1,"dog":1}' 2>/dev/null; then echo words=1 >> /tmp/checks; else echo words=0 >> /tmp/checks; fi
if python3 -c 'from primes import primes_below as p; assert p(2)==[] and p(20)==[2,3,5,7,11,13,17,19]' 2>/dev/null; then echo primes=1 >> /tmp/checks; else echo primes=0 >> /tmp/checks; fi
python3 - "$@" <<'EOF'
import json, os
checks = {k: int(v) for k, v in (line.split("=") for line in open("/tmp/checks").read().split())}
checks["reward"] = int(all(checks.values()))
json.dump(checks, open("/logs/verifier/reward.json", "w"))
EOF
