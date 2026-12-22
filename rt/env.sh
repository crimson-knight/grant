set -o pipefail
export PATH=/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH
ROOT="$PWD"; mkdir -p out; T=$(mktemp -d /tmp/g455.XXXX); trap 'rm -rf $T' EXIT
export TMPDIR="$T/" CRYSTAL_CACHE_DIR="$ROOT/cache" CRYSTAL_WORKERS=2 CURRENT_ADAPTER=sqlite GRANT_SQLITE_ENGINE=grant
export CRYSTAL_LIBRARY_PATH=$(bash scripts/build_reference_sqlite.sh "$ROOT/ref" 2> out/ref.txt); tail -1 out/ref.txt
C=$ROOT/ref/sqlite-amalgamation-3510000/sqlite3
inst(){ (cd $1 && shards-alpha install --frozen --skip-postinstall --skip-executables) > out/shards.log 2>&1 || { tail -20 out/shards.log; exit 1; }; }
# bv VERSION PROGRAM [flags]: a program that requires ./src of that version
bv(){ [ -d v/$1/lib ] || inst v/$1; cp rt/$2.cr v/$1/; (cd v/$1 && crystal-alpha build --threads 2 ${3:-} $2.cr -o $ROOT/$2-$1) > out/build-$2-$1.log 2>&1 || { echo "BUILD FAILED $2 $1"; tail -15 out/build-$2-$1.log; }; }
b(){ ENGINE_ROOT=../v/$1 crystal-alpha build --threads 2 ${3:-} rt/$2.cr -o $ROOT/$2-$1 > out/build-$2-$1.log 2>&1 || { echo "BUILD FAILED $2 $1"; tail -15 out/build-$2-$1.log; }; }
