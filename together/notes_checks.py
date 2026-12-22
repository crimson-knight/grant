# notes_checks.py NAME=PROGRAM...   The ways around that the notes give for #542 and #543.
import sys,tempfile,threading,time,lib
for n,p in (a.split('=',1) for a in sys.argv[1:]):
    for mode in ('delete','wal'):
        d=tempfile.mkdtemp(prefix='g323.'); m,x=d+'/main.db',d+'/p.db'
        lib.look(m,'PRAGMA journal_mode = wal; CREATE TABLE v(a, b);'); lib.look(x,f'PRAGMA journal_mode = {mode}; CREATE TABLE u(a INTEGER PRIMARY KEY, b); INSERT INTO u VALUES (1, 1), (2, 2); CREATE VIEW shown AS SELECT a FROM u;')
        a,b=lib.Side(m,p),lib.Side(x); a.run(f"ATTACH '{x}' AS p")
        print(n,mode,'#542 view:',a.run('SELECT * FROM p.shown'),'way around:',a.run('SELECT a FROM p.u'))
        a.run("ATTACH ':memory:' AS q"); a.run('CREATE TABLE q.v(a, b)')
        def locked():
            b.run("UPDATE u SET b = b + 1"); a.run('SELECT name FROM p.sqlite_master'); a.run('BEGIN'); b.run('BEGIN EXCLUSIVE')
        locked(); first=a.run('INSERT INTO main.v VALUES (1, 1)'); b.run('COMMIT'); again=a.run('INSERT INTO main.v VALUES (1, 1)'); end=a.run('COMMIT')
        print(n,mode,'#543 at once:',first,'again after the lock:',again,end)
        a.run('PRAGMA busy_timeout = 5000'); locked(); r=[]; t=threading.Thread(target=lambda:r.append(a.run('INSERT INTO main.v VALUES (2, 2)'))); s=time.time(); t.start(); time.sleep(1); b.run('COMMIT'); t.join()
        print(n,mode,'#543 with busy_timeout:',r[0],f'after {time.time()-s:.1f} s',a.run('COMMIT'),a.run('SELECT * FROM main.v')); a.close(); b.close()
