#!/bin/bash
# report.sh COMMIT LOG   Waits for the run of COMMIT and prints everything that matters.
cd "$(dirname "$0")"; bash wait.sh "$1" "$2" together | grep -v json_array | cut -c1-200; sed '/^PLAIN IN UTF-16/,$d' "$2" > "$2.8"
python3 group.py "$2.8" | cut -c1-260; echo; grep -E '^(UTF-\S+ )(merged|v0).*answers differ|^#384|^      (merged|v0)' "$2" | cut -c1-300; sed -n '/^PLAIN IN UTF-16/,$p' "$2" | sed 's/^=16= /== /' > "$2.16"; echo "--- plain, UTF-16"; grep -E '^== |^plain|Trace' "$2.16"; python3 group.py "$2.16" | cut -c1-260 | head -40; grep -E 'merged.*#54[23]' "$2" | cut -c1-200
