# json538.py NAME=PROGRAM...   The index of #538 as it is and with json() around the inner part: written by one side, read and changed by the other.
import sys,tempfile,lib
for n,p in (a.split('=',1) for a in sys.argv[1:]):
  for form in ("json_array(nullif(json(doc), 'x'))","json_array(json(nullif(json(doc), 'x')))","json_array(json(min(json(doc), '~')))","json_array(json(CAST(json(doc) AS TEXT)))","json_array(json(+json(doc)))"):
    for who,w,r in (('C writes',None,p),('Grant writes',p,None)):
      d=tempfile.mkdtemp(prefix='g323.')+'/j.db'; s=lib.Side(d,w)
      made=[s.run(q) for q in ('CREATE TABLE t(id INTEGER PRIMARY KEY, doc TEXT)',f'CREATE INDEX t_e ON t({form})',"INSERT INTO t VALUES (1, '[1]'), (2, '[2]'), (3, NULL)")]; s.close(); s=lib.Side(d,r)
      got=[s.run(q) for q in ('PRAGMA integrity_check',f"SELECT id FROM t WHERE {form} = '[[1]]'",'DELETE FROM t WHERE id = 1')]; s.close()
      print(n,form,who,'|',[m for m in made if m],got,lib.look(d,'PRAGMA integrity_check;'))
