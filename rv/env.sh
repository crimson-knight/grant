set -uo pipefail; export PATH=/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH; exec </dev/null
ROOT="$PWD"; mkdir -p out; T=$(mktemp -d /tmp/g524.XXXX); trap 'rm -rf "$T"' EXIT
export TMPDIR="$T/" CRYSTAL_CACHE_DIR="$ROOT/cache" CRYSTAL_WORKERS=2 CRYSTAL=crystal-alpha
CRYSTAL_LIBRARY_PATH=$(bash scripts/build_reference_sqlite.sh "$ROOT/ref" 2> out/ref.txt); export CRYSTAL_LIBRARY_PATH; cat out/ref.txt
git clone -q https://github.com/crimson-knight/grant "$T/g" && (cd "$T/g" && for x in head:cedb2d62d131dc22b3eb89f55616f4ddfc404143 base:db1babb92c5d6ab76b08057ab7ce5b3dfaa565d6 ${TAGS:-}; do git cat-file -e ${x#*:} 2>/dev/null || git fetch -q origin ${x#*:}; mkdir -p $ROOT/v/${x%%:*}/spec; git archive ${x#*:} src shard.yml shard.lock | tar x -C $ROOT/v/${x%%:*}; cp -R $ROOT/spec/support $ROOT/v/${x%%:*}/spec/; done)
C=$ROOT/ref/sqlite-amalgamation-3510000/sqlite3
shards-alpha install --frozen --skip-postinstall --skip-executables --skip-ai-docs > out/shards.log 2>&1 || { tail -20 out/shards.log; exit 1; }
b(){ ENGINE_ROOT=../v/$1 crystal-alpha build --threads 2 ${3:-} rv/$2.cr -o $ROOT/$2-$1 2>&1 | grep -v 'ld: warn' > out/build-$2-$1.log; [ -x $ROOT/$2-$1 ] || { echo "BUILD FAILED $2 $1"; tail -15 out/build-$2-$1.log; }; }
