export TAGS="old:5db17a4f"
. rv/env.sh
b head srv; b old srv; ls srv-*
[ -x $C ] || C=$(dirname $C)/sqlite3; ls -la $C || { cc -O1 -o "$T/sq" $(dirname $C)/shell.c $(dirname $C)/sqlite3.c -lpthread -ldl -lm && C="$T/sq"; }; $C :memory: 'select sqlite_source_id()'
python3 rv/m.py $C "$T" old,head 60 2>&1 | cut -c1-1100
python3 rv/m.py $C "$T" head 400 2>&1 | cut -c1-1100
