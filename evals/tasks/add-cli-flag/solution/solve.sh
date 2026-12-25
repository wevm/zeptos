#!/bin/bash
# A known-good solution, which `harbor run --agent oracle` scores.
cat > /app/greet.py <<'EOF'
import argparse

parser = argparse.ArgumentParser()
parser.add_argument("name")
parser.add_argument("--upper", action="store_true")
args = parser.parse_args()
text = f"Hello, {args.name}!"
print(text.upper() if args.upper else text)
EOF
