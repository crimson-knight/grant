import re,sys,collections
def load(f):
    d={};k=None
    for l in open(f,errors="replace",encoding="utf-8"):
        l=l.rstrip("\r\n")
        if l.startswith("=== "): k=l[4:]; d[k]=[]
        elif k is not None: d[k].append(l)
    return d
def T(a): return re.sub(r"(no such (?:table|index|view|trigger|column|object)[^:]*): .*",r"\1",re.sub(r'(table|index|view|trigger|database) "?[\w.]+"? (already exists|is locked)',r"\1 X \2",a.partition("\t<- ")[0])).strip()
s=sys.argv[1]; c,g=load(f"out/{s}-c.txt"),load(f"out/{s}-grant.txt"); n=sum(l.startswith("=== ") for l in open(f"out/{s}.in",encoding="utf-8"))
F=lambda v:[T(x) for x in v if not x.startswith("FDS")]
same=sum(F(c[k])==F(g.get(k,[])) for k in c); print(f"SET {s}: scripts {n}, answered by C {len(c)}, by Grant {len(g)}, as C {same}, internal {sum(any('internal error' in x for x in v) for v in g.values())}, exceptions {sum(any('EXCEPTION' in x for x in v) for v in g.values())}, handles left {sum(any(x.startswith('FDS left') for x in v) for v in g.values())}, files not ok {sum(any(x.startswith('FILE') and 'integrity' in x and '101  ok' not in x for x in v) for v in g.values())}",flush=True)
