# held546.py NAME=PROGRAM...   #546: PRAGMA journal_mode while a SELECT that reads an attached or the main file is open. 0.32.2 answered as C.
import sys,tempfile,lib
for hold in ('SELECT x FROM aux.far','SELECT a FROM main.t','SELECT a FROM main.t, aux.far'):
    for start,to in (('delete','wal'),('wal','delete')):
        for tx in (False,True):
            print('=546',hold,start,'to',to,'in a transaction' if tx else '')
            for n,p in (a.split('=',1) for a in sys.argv[1:]):
                d=tempfile.mkdtemp(prefix='g5.'); m,q=d+'/main.db',d+'/q.db'
                lib.look(m,f'PRAGMA journal_mode={start}; CREATE TABLE t(a); INSERT INTO t VALUES(1),(2),(3);'); lib.look(q,f'PRAGMA journal_mode={start}; CREATE TABLE far(x); INSERT INTO far VALUES(7),(8),(9);')
                s=lib.Side(m,p); s.run(f"ATTACH '{q}' AS aux"); r=[s.run('BEGIN')] if tx else []
                r+=[s.run('@@hold '+hold),s.run(f'PRAGMA main.journal_mode = {to}'),s.run(f'PRAGMA journal_mode = {to}'),s.run('@@release')]+([s.run('COMMIT')] if tx else [])+[s.run(f'PRAGMA journal_mode = {to}')]; s.close()
                print(f'   {n}:',r,lib.look(m,'PRAGMA journal_mode; PRAGMA integrity_check;'))
