#!/bin/bash
# wait.sh COMMIT LOG [PART]   Waits for the hosted run of COMMIT, saves its log, prints the short result.
R=crimson-knight/grant; until I=$(gh run list -R $R -b evidence/0323-together --json databaseId,headSha -q ".[]|select(.headSha==\"$1\")|.databaseId"); [ -n "$I" ]; do sleep 10; done
until [ "$(gh run view $I -R $R --json status -q .status)" = completed ]; do sleep 30; done
J=$(gh run view $I -R $R --json jobs -q ".jobs[]|select(.name|contains(\"${3:-}\"))|.databaseId" | head -1); gh api repos/$R/actions/jobs/$J/logs | sed -E 's/^[0-9TZ:.-]+ //' > "$2"
echo "run $I"; grep -nE '^(CLASH|BUILD)|differ from C|Traceback|^plain:|^== ' "$2"
