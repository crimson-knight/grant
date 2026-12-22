import os,re,select,sqlite3,subprocess,time
C=os.environ['C_SHELL']
class Side:
    '''One connection: C's shell (program None) or Grant's driver (a program built from repl.cr).'''
    def __init__(s,db,program=None):
        s.c=program is None
        s.p=subprocess.Popen([C,'-batch',db] if s.c else [program,db],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        s.buf=b''
        if not s.c: s.read()
        s.run('PRAGMA busy_timeout = 0')
    def read(s,limit=60):
        end=time.time()+limit
        while not re.search(rb'(^|\n)@@done\r?\n$',s.buf):
            if not select.select([s.p.stdout],[],[],max(0,end-time.time()))[0]: s.p.kill(); return ['NO ANSWER in %d s'%limit]
            piece=os.read(s.p.stdout.fileno(),65536)
            if not piece: s.buf=b''; return ['PROGRAM ENDED, exit %s'%s.p.wait()]
            s.buf+=piece
        out,s.buf=s.buf.decode('utf-8','replace'),b''
        return [tidy(l) for l in out.replace('\r','').split('\n')[:-1] if l!='@@done']
    def run(s,sql):
        if s.p.poll() is not None: return ['PROGRAM ENDED']
        try: s.p.stdin.write((sql+(';\n.print @@done\n' if s.c else '\n')).encode()); s.p.stdin.flush()
        except BrokenPipeError: return ['PROGRAM ENDED']
        return s.read()
    def close(s):
        try: s.p.stdin.close(); s.p.wait(10)
        except Exception: s.p.kill()
def tidy(l):
    l=re.sub(r'^(Runtime error|Parse error|Error)( near line \d+)?: (in prepare, |stepping, )?','ERROR ',l); return re.sub(r' \(\d+\)$','',l) if l.startswith('ERROR') else l
def look(db,sql):
    r=subprocess.run([C,'-batch',db,sql],text=True,capture_output=True); return [tidy(l) for l in (r.stdout+r.stderr).splitlines()]
def statements(text):
    '''Splits SQL as SQLite does; comments out, one line each.'''
    out,now,i,n=[],'',0,len(text)
    while i<n:
        c=text[i]
        if c in '\'"`': j=text.find(c,i+1); j=n-1 if j<0 else j; now+=text[i:j+1]; i=j+1; continue
        if text.startswith('--',i): j=text.find('\n',i); i=n if j<0 else j; continue
        now+=c; i+=1
        if c==';' and sqlite3.complete_statement(now): out.append(' '.join(now.split())[:-1].strip()); now=''
    if now.strip(): out.append(' '.join(now.split()))
    return [s for s in out if s]
