# utf16.py NAME=PROGRAM...   A file C writes in UTF-16, read by each program.
import sys,os,tempfile,lib
H=os.path.dirname(os.path.abspath(__file__)); d=tempfile.mkdtemp(prefix='g323.')+'/u.db'
make=[l.strip().rstrip(';') for l in open(H+'/utf16-make.sql') if l.strip()]; read=[l.strip().rstrip(';') for l in open(H+'/utf16-read.sql') if l.strip()]
c=lib.Side(d); [c.run(q) for q in make]; want=[c.run(q) for q in read]; c.close()
for n,p in (a.split('=',1) for a in sys.argv[1:]):
    s=lib.Side(d,p); got=[s.run(q) for q in read]; s.close(); bad=[(q,a[:5],b[:5]) for q,a,b in zip(read,want,got) if a!=b]
    print(f'{n}: {len(bad)} of {len(read)} answers differ from C'); [print('    ',*x) for x in bad]
