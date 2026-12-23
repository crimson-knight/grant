"""grp.py C HEAD BASE [HOW MANY]: the first real difference of each script, grouped by kind."""
import sys, collections, re
def load(f):
    d, k = {}, None
    for l in open(f, errors='replace'):
        l = re.sub(r'  *', ' ', l.rstrip('\n')).replace(' \t', '\t').rstrip()
        l = re.sub(r'table [pqr]\.', 'table ', l); l = re.sub(r'^1 database is locked', '5 database is locked', l)
        if l.startswith('=== '): k = l[4:]; d[k] = []
        elif k: d[k].append(l)
    return d
c, h, b = map(load, sys.argv[1:4]); G = collections.defaultdict(list); same = fixed = ran = 0
def verb(l):
    q = l.split('<- ')[-1]
    if l.startswith('FILE') or l.startswith('FDS'): return ' '.join(l.split()[:3])
    q = re.sub(r'^([ox])>q? .*?(INSERT|UPDATE|DELETE|DROP|CREATE|ALTER|BEGIN|COMMIT|VACUUM|PRAGMA|SELECT|ROLLBACK).*', r'other: \2', q)
    return ' '.join(q.split()[:2]) if not re.match(r'[tnrf] ', q) else q[0]
def ans(l): 
    a = l.split('\t')[0]; return re.sub(r"[0-9]{2,}", '#', a)[:60] if not a.startswith('10') else a[:3]
def first(x, y): return next((i for i, (p, q) in enumerate(zip(x, y)) if p != q), None)
for k, w in c.items():
    if k not in b: b[k] = None
    ran += b[k] is not None
    f, g = first(w, h[k]), (first(w, b[k]) if b[k] else -1)
    if f is None: same += 1; fixed += g is not None and g >= 0; continue
    G[('NEW ' if g is None or g > f else '') + verb(w[f]), ans(w[f]), ans(h[k][f])].append((k, w[f], h[k][f], b[k][f] if b[k] and f < len(b[k]) else 'base not run'))
print(sys.argv[2], len(c), 'scripts,', same, 'same as C,', fixed, 'of them wrong on the base, which ran', ran)
for g, l in sorted(G.items(), key=lambda x: -len(x[1]))[:int(sys.argv[4])]:
    k, x, y, z = l[0]; print(f"{len(l):4} {g[0]} | C: {g[1]} | head: {g[2]}   e.g. {k}: {x[:110]!r} / {y[:110]!r}" + ('' if y == z else f" / base {z[:80]!r}"))
