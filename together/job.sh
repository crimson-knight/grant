#!/bin/bash
# job.sh together|old   Builds the programs from the given commits and compares them with C.
set -u
export CRYSTAL=${CRYSTAL:-crystal-alpha}; SHARDS=${SHARDS:-shards-alpha}
export PATH=/opt/homebrew/bin:$HOME/.local/bin:$PATH CRYSTAL_WORKERS=2 CRYSTAL_CACHE_DIR=$PWD/cache
H=$PWD/together; WORK=$(mktemp -d "${TMPDIR:-/tmp}/g323job.XXXXXX"); mkdir -p out "$WORK/tmp"
export CRYSTAL_LIBRARY_PATH=$(bash scripts/build_reference_sqlite.sh "$PWD/ref")
export C_SHELL=$PWD/ref/sqlite-amalgamation-3510000/sqlite3 TMPDIR=$WORK/tmp
trap 'rm -rf "$WORK"' EXIT
programs=()
build() { # name, folder
  cp "$H/repl.cr" "$2/repl.cr"
  (cd "$2" && { $SHARDS install --frozen --skip-postinstall --skip-executables || $SHARDS install --skip-postinstall --skip-executables; } && "$CRYSTAL" build repl.cr -o "$WORK/bin-$1") >"out/build-$1.txt" 2>&1 \
    && programs+=("$1=$WORK/bin-$1") || { echo "BUILD FAILED $1"; tail -15 "out/build-$1.txt"; }
}
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'
if [ "$1" = bytes ]; then
  git worktree add -q --detach "$WORK/src-now" v0.32.2 && build v0.32.2 "$WORK/src-now"
  git worktree add -q --detach "$WORK/src-new" "$(cut -d' ' -f1 "$H/heads.txt" | head -1)" && build merged "$WORK/src-new"
  for t in held546 four three; do python3 "$H/$t.py" "${programs[@]}" 2>&1; done | tee out/small.txt
  ONLY="ORDER BY" python3 "$H/attached.py" "${programs[@]}" 2>&1 | tee out/order.txt
elif [ "$1" = planb ]; then
  for v in v0.32.1 v0.32.2; do git worktree add -q --detach "$WORK/src-$v" $v && build $v "$WORK/src-$v"; done
  git worktree add -q --detach "$WORK/src-new" "$(cut -d' ' -f1 "$H/heads.txt" | head -1)" && build merged "$WORK/src-new"
  python3 "$H/planb_examples.py" "${programs[@]}" 2>&1 | tee out/examples.txt
  cp "$H/notes_api.cr" "$WORK/src-new/"; (cd "$WORK/src-new" && "$CRYSTAL" build notes_api.cr -o "$WORK/api" >"$OLDPWD/out/api-build.txt" 2>&1 || { echo BUILD FAILED api; tail -40 "$OLDPWD/out/api-build.txt"; }; mkdir -p "$WORK/apirun"; cd "$WORK/apirun" && "$WORK/api" 2>&1)
elif [ "$1" = restore ]; then
  git worktree add -q --detach "$WORK/src-now" v0.32.2; git worktree add -q --detach "$WORK/src-new" "$(cut -d' ' -f1 "$H/heads.txt" | head -1)"
  for v in now:Grant-0.32.2: new:Grant-new-head: now:C-library:-Dc_library; do
    IFS=: read -r d n flag <<< "$v"; cp "$H/restore2.cr" "$WORK/src-$d/restore.cr"
    (cd "$WORK/src-$d" && { $SHARDS install --frozen --skip-postinstall --skip-executables || $SHARDS install --skip-postinstall --skip-executables; } && "$CRYSTAL" build $flag restore.cr -o "$WORK/bin-$n") >"out/build-$n.txt" 2>&1 || { echo "BUILD FAILED $n"; tail -25 "out/build-$n.txt"; continue; }
    for mode in delete wal; do
      echo "=restore $n $mode"; "$WORK/bin-$n" x $mode > out/r.txt 2>&1; echo "exit $?"
      while read -r line; do case "$line" in FILE*) c=$("$C_SHELL" "${line#FILE }" 'PRAGMA integrity_check' 2>&1 | tr '\n' ';'); [ "$c" = "ok;" ] || echo "   C says: $c";; *) echo "   $line";; esac; done < out/r.txt
    done
  done
elif [ "$1" = releases ]; then
  for v in v0.32.2 v0.32.1 v0.32.0 v0.31.3 v0.31.2 v0.31.1 v0.31.0 v0.30.0 v0.29.0 v0.28.2 v0.28.1 v0.28.0 v0.27.0; do
    S=$WORK/src-$v; git worktree add -q --detach "$S" $v; for n in restore restore2 restore3; do cp "$H/$n.cr" "$S/$n.cr"; done
    (cd "$S" && { $SHARDS install --frozen --skip-postinstall --skip-executables || $SHARDS install --skip-postinstall --skip-executables; }) >"out/build-$v.txt" 2>&1
    for n in restore restore2 restore3; do
      [ $n = restore3 ] && [ $v != v0.32.2 ] && continue
      (cd "$S" && "$CRYSTAL" build $n.cr -o "$WORK/bin-$n-$v") >"out/build-$v-$n.txt" 2>&1 || { echo "BUILD FAILED $v $n"; tail -8 "out/build-$v-$n.txt"; continue; }
      for mode in delete wal; do echo "=restore $v/$n $mode"; "$WORK/bin-$n-$v" x $mode 2>&1 | grep -v '^FILE' | cut -c1-230 | sed 's/^/   /'; done
    done
  done
elif [ "$1" = old ]; then
  for v in v0.27.0 v0.28.0 v0.28.1 v0.28.2 v0.29.0 v0.30.0 v0.31.0 v0.31.1 v0.31.2 v0.31.3 v0.32.0 v0.32.1 v0.32.2; do git worktree add -q --detach "$WORK/src-$v" $v && build $v "$WORK/src-$v"; done
  python3 "$H/attached.py" "${programs[@]}" 2>&1 | tee out/attached.txt; python3 "$H/utf16.py" "${programs[@]}" 2>&1 | tee out/utf16.txt; python3 "$H/json538.py" "${programs[@]}" 2>&1 | tee out/json538.txt
  python3 "$H/single.py" "${programs[@]}" 2>&1 | tee out/single.txt
else
  git worktree add -q --detach "$WORK/src-now" v0.32.2 && build v0.32.2 "$WORK/src-now"
  git worktree add -q --detach "$WORK/merged" "$(sed -n 1p "$H/heads.txt" | cut -d' ' -f1)"; ok=yes
  while read -r sha what; do
    git -C "$WORK/merged" -c user.name=check -c user.email=check@localhost merge -q --no-edit "$sha" >out/merge.txt 2>&1 && echo "merged $sha $what" || { echo "CLASH at $sha $what"; git -C "$WORK/merged" diff --name-only --diff-filter=U; git -C "$WORK/merged" diff | head -200; ok=no; break; }
  done < <(sed 1d "$H/heads.txt")
  [ $ok = yes ] && { git -C "$WORK/merged" rev-parse 'HEAD^{tree}'; build merged "$WORK/merged"; }
  if [ -s "$H/trial.txt" ]; then git worktree add -q --detach "$WORK/src-trial" "$(cat "$H/trial.txt")" && build trial "$WORK/src-trial"; fi
  python3 "$H/single.py" "${programs[@]}" 2>&1 | tee out/single.txt; python3 "$H/attached.py" "${programs[@]}" 2>&1 | tee out/attached.txt; python3 "$H/utf16.py" "${programs[@]}" 2>&1 | tee out/utf16.txt; python3 "$H/json538.py" "${programs[@]}" 2>&1 | tee out/json538.txt
  python3 "$H/utf16_more.py" "${programs[@]}" 2>&1 | tee out/utf16more.txt
  python3 "$H/notes_checks.py" "${programs[@]}" 2>&1 | tee out/notes.txt
  [ $ok = yes ] && python3 "$H/plain.py" "${programs[@]}" 2>&1 | tee out/plain.txt
  [ $ok = yes ] && echo "PLAIN IN UTF-16" && PLAIN_ENCODING=UTF-16le python3 "$H/plain.py" "${programs[@]}" 2>&1 | sed "s/^== /=16= /" | cut -c1-900 | tee out/plain16.txt
fi
for w in "$WORK"/src-* "$WORK"/merged; do [ -d "$w" ] && git worktree remove --force "$w"; done
exit 0
