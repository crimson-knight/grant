import collections,statistics as s
d=collections.defaultdict(list)
for l in open("out/perf.tsv"):
  v,o,x=l.rstrip().split("\t");d[o,v].append(float(x))
for o in dict.fromkeys(k[0] for k in d):
  b,h,x=[d[o,v] for v in("base","head","next")]
  print("%-32s base %9.1f head %9.1f next %9.1f ns; head/base %.3f min %.3f; next/head %.3f min %.3f n=%d"%(o,s.median(b),s.median(h),s.median(x),s.median(h)/s.median(b),min(h)/min(b),s.median(x)/s.median(h),min(x)/min(h),len(h)))
