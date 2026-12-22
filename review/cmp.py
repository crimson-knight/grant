import sys,collections
def load(f):
  d={}
  for l in open(f,errors="replace"):
    p=l.rstrip("\n").split("\t")
    if p[0]=="S": d[p[1],p[2]]=(p[3],p[4:])
    elif p[0] in("SETUP","EXCEPTION","CLOSE"): bad.append(l[:300])
  return d
bad=[];h=load(sys.argv[1]);nb=len(bad);b=load(sys.argv[2]);lim=int(sys.argv[3])
print("SUMMARY",sys.argv[1],len(h),"odd",nb,len(bad)-nb,bad[:4])
g=collections.defaultdict(list)
for k in h: g[(b.get(k,("none",))[0],h[k][0])].append(k)
for key,l in sorted(g.items()): print(" base %-8s head %-8s %d"%(key+(len(l),)))
for key,l in sorted(g.items()):
  if key[1] in("same","order"): continue
  print("##",key)
  for k in l[:lim]: print("  ",k,"|".join(h[k][1])[:900],*(["   BASE "+"|".join(b[k][1][1:])[:300]] if key[0] not in("same","order") and k in b else []),sep="\n     ")
