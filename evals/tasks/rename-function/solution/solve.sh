#!/bin/bash
# A known-good solution, which `harbor run --agent oracle` scores.
sed -i 's/calc_total/sum_items/g' /app/util.py /app/main.py
