# repair521.py NAME=PROGRAM...   #521: does REINDEX in C, DROP INDEX in Grant, and an UPDATE in C repair what Grant wrote in a UTF-16 file?
import sys,tempfile,lib
P=[a.split('=',1) for a in sys.argv[1:]]
X=['hex(a)','CAST(a AS BLOB)','length(CAST(a AS BLOB))','octet_length(a)','substr(CAST(a AS BLOB), 1, 1)',"a || x'41'",'unhex(hex(a))','quote(CAST(a AS BLOB))']
T='CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT)'; I2="INSERT INTO t(a) VALUES ('ab'), ('é')"; G=["INSERT INTO t(a) VALUES ('new'), ('ł'), ('long one')","UPDATE t SET a = 'zz' WHERE id = 1"]
def go(db,program,sqls):
    s=lib.Side(db,program); out=[s.run(q) for q in sqls]; s.close(); return out
for enc in ('UTF-16le','UTF-16be'):
    for n,p in P:
        count={}; bad=[]
        for e in X:
            stored=f'CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, k AS ({e}) STORED)'
            wrong=f'SELECT count(*) FROM t WHERE k IS NOT {e}'
            for name,make,write,fix,by_c,check in [
                ('index by C, REINDEX in C',[T,f'CREATE INDEX i ON t({e})',I2],G,['REINDEX'],True,None),
                ('index by Grant, REINDEX in C',[T,I2],[f'CREATE INDEX i ON t({e})']+G,['REINDEX'],True,None),
                ('partial index, REINDEX in C',[T,f'CREATE INDEX i ON t(a) WHERE length({e}) > 3',I2],G,['REINDEX'],True,None),
                ('index by C, REINDEX in Grant',[T,f'CREATE INDEX i ON t({e})',I2],G,['REINDEX'],False,None),
                ('index by C, DROP INDEX in Grant',[T,f'CREATE INDEX i ON t({e})',I2],G,['DROP INDEX i'],False,None),
                ('STORED, UPDATE a = a in C',[stored,I2],G,['UPDATE t SET a = a'],True,wrong),
            ]:
                d=tempfile.mkdtemp(prefix='g521.')+'/b.db'; go(d,None,[f"PRAGMA encoding = '{enc}'"]+make); w=go(d,p,write)
                sound=lambda: lib.look(d,'PRAGMA integrity_check;')==['ok'] and (not check or lib.look(d,check+';')==['0'])
                before=sound(); f=go(d,None if by_c else p,fix); after=sound(); c=count.setdefault(name,[0,0,0]); c[0]+=1; c[1]+=not before; c[2]+=(not before) and after
                if any('ERROR' in x for r in w+f for x in r) or (not before and not after and 'REINDEX in Grant' not in name): bad.append((name,e,w,f,lib.look(d,'PRAGMA integrity_check;')))
        print(f'=521 repair {enc} {n}')
        for k,(a,b,c) in count.items(): print(f'    {k}: {a} cases, {b} wrong after Grant wrote, {c} of these right after the repair')
        for b in bad: print('    NOT CLEAN',str(b)[:400])
