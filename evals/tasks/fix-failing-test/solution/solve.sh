#!/bin/bash
# A known-good solution, which `harbor run --agent oracle` scores.
sed -i 's/(len(xs) - 1)/len(xs)/' /app/stats.py
