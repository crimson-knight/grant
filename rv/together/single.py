# single.py NAME=PROGRAM...   The 72 scripts and every SQL example of #382, on C and on each program; C reads each file afterward.
import sys,os,re,glob,tempfile,lib
H=os.path.dirname(os.path.abspath(__file__)); S=[]
for f in sorted(glob.glob(H+'/sql/*.sql')): S.append((os.path.basename(f),[l.strip().rstrip(';') for l in open(f) if l.strip() and not l.startswith('--')]))
for i,b in enumerate(re.findall(r'```sql\n(.*?)```',open(H+'/382.md').read(),re.S),1): S.append((f'382 example {i}',lib.statements(b)))
def one(program,script):
    db=tempfile.mkdtemp(prefix='g323.')+'/main.db'; s=lib.Side(db,program); out=[(q,s.run(q)) for q in script]; s.run('ROLLBACK'); s.close()
    out+=[('file: '+q,lib.look(db,q+';')) for q in ('PRAGMA integrity_check','PRAGMA foreign_key_check')]
    out.append(('file: rows',[l for t in lib.look(db,"SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name;") for l in [t+':']+sorted(lib.look(db,f'SELECT * FROM "{t}";'))])); return out
programs=[a.split('=',1) for a in sys.argv[1:]]; bad={n:0 for n,_ in programs}; unsound={n:0 for n,_ in programs}
for name,script in S:
    want=one(None,script); lines=[]
    for n,p in programs:
        got=one(p,script); diff=[(q,a,b) for (q,a),(_,b) in zip(want,got) if a!=b]
        broken=[(q,b) for q,b in got if (q.endswith('integrity_check') and b!=['ok']) or (q.endswith('key_check') and b)]
        if broken: unsound[n]+=1; lines.append(f'     {n}: FILE NOT SOUND {broken}')
        if diff: bad[n]+=1; lines+=[f'     {n}: {q[:110]} | C {a[:6]} | Grant {b[:6]}' for q,a,b in diff[:4]]
    print(name+('' if lines else ': same'),*lines,sep='\n',flush=True)
print('\n'.join(f'{n}: {bad[n]} of {len(S)} differ from C; {unsound[n]} leave a file with a finding' for n in bad))
