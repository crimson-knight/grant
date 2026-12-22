# Every second file is made by Grant, and every fourth one is searched as an attached file.
import sys,re
n=-1;out=[]
blocks=sys.stdin.read().split("=== ")[1:]
for i,b in enumerate(blocks):
  name,rest=b.split("\n",1);setup,test=rest.split("@test\n",1)
  setup="\n".join(x for x in setup.split("\n") if x and "PRAGMA encoding" not in x)
  g="--grant\n" if i%2 else ""
  if i%4>1 and "TEMP" not in test and "CREATE INDEX" not in test:
    test=re.sub(r"\b(FROM|JOIN|INTO|UPDATE|UPDATE OR \w+) (t|w|p)\b",r"\1 aux.\2",test)
    out.append("=== %s attached%s\nCREATE TABLE u(x)\n@aux\n%s%s\n@test\n%s"%(name,"-grant" if g else"",g,setup,test.rstrip()))
  else: out.append("=== %s%s\n%s%s\n@test\n%s"%(name,"-grant" if g else"",g,setup,test.rstrip()))
print("\n".join(out))
