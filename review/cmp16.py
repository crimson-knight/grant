# cmp16.py HEAD BASE [PREV]: counts and the first of each kind that differ on the head
import sys,collections,re
def load(f):
  d={};odd=collections.Counter()
  for l in open(f,errors="replace"):
    p=l.rstrip("\n").split("\t")
    if p[0]=="S":d[p[1],p[2]]=(p[3],p[4:])
    else:odd[p[0]+" "+re.sub(r"\d+","N",p[-1])[:100]]+=1
  return d,odd
D=[load(f) for f in sys.argv[1:]]
h,odd=D[0]
for f,(d,o) in zip(sys.argv[1:],D):print(f,len(d),dict(collections.Counter(s for s,_ in d.values())),"ODD",o.most_common(5))
ok=("same","order");seen=collections.Counter();first={}
for k,(s,p) in h.items():
  if s in ok:continue
  if k[0] not in first:first[k[0]]=k
  old=D[1][0].get(k,("none",))[0]
  g=p[-1]
  why="unsupported" if "UNSUPPORTED" in g else "exception" if "EXC" in g else re.sub(r"'[^']*'|\d+","_",p[0])[:70]
  key=(old in ok,s,why,first[k[0]]==k);seen[key]+=1
  if seen[key]<=3 and why!="unsupported":print("## worse than 0.32.2" if old in ok else "## there too: "+old,s,k,"first in its file" if key[3] else "later","\n   "+" | ".join(p)[:700],"\n   BASE "+" | ".join(D[1][0].get(k,("",[""]))[1][-1:])[:250])
print("KINDS (worked on 0.32.2, status, why, first fault of its file)")
for k,n in seen.most_common(40):print("  ",n,k)
