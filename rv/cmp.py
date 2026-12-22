"""cmp.py C HEAD BASE : compares answer files script by script. A script counts as different at its first line that differs from C."""
import sys, collections
def load(f):
    d, k = {}, None
    for l in open(f, errors='replace'):
        l = l.rstrip('\n')
        if l.startswith('=== '): k = l[4:]; d[k] = []
        elif k: d[k].append(l)
    return d
c, h, b = map(load, sys.argv[1:4])
def first(x, y):
    for i, (p, q) in enumerate(zip(x, y)):
        if p != q: return i
    return None if len(x) == len(y) else min(len(x), len(y))
n = collections.Counter(); show = collections.defaultdict(list)
for k, want in c.items():
    fh, fb = first(want, h.get(k, [])), first(want, b.get(k, []))
    kind = 'same' if fh is None else 'NEW (base right)' if fb is None else 'LATER/EQUAL' if fh >= fb else 'EARLIER than base'
    if fh is None and fb is not None: kind = 'fixed'
    n[kind] += 1
    bad = [l for l in h.get(k, []) if 'EXCEPTION' in l or 'FDS left' in l or ('integrity' in l and '101  ok' not in l)]
    cbad = [l for l in want if ('integrity' in l and '101  ok' not in l)]
    if bad and not cbad: n['BAD FILE/EXCEPTION/FD'] += 1; show['BAD'].append((k, bad[0], '', ''))
    if len(h.get(k, [])) != len(want): n['length'] += 1
    if fh is not None:
        g = lambda d: (d.get(k, []) + [''] * 99)[fh] if len(d.get(k, [])) > fh else 'END'
        show[kind].append((k, g(c), g(h), g(b)))
print(sys.argv[2], dict(n), 'of', len(c))
lim = int(sys.argv[4]) if len(sys.argv) > 4 else 12
for kind, l in show.items():
    print('--', kind, len(l))
    for k, x, y, z in l[:lim]: print(f"  [{k}]\n      C    {x[:230]}\n      head {y[:230]}\n      base {z[:230]}")
