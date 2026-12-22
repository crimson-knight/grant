# Trial resolution of #535 (ours) and #539 (theirs); run in the merge's working folder.
import re
def fix(path,choices):
    s=open(path).read(); parts=re.split(r'<<<<<<< [^\n]*\n(.*?)=======\n(.*?)>>>>>>> [^\n]*\n',s,flags=re.S)
    assert len(parts)//3==len(choices),(path,len(parts)//3)
    out=parts[0]
    for i,c in enumerate(choices): o,t,after=parts[1+3*i:4+3*i]; out+=(c(o,t) if callable(c) else c)+after
    assert '<<<<<<<' not in out; open(path,'w').write(out)
D='src/grant/sqlite_engine/query/statements/'
fix('CHANGELOG.md',[lambda o,t:o+t])
fix(D+'pragma_extras.cr',[lambda o,t:'''    # The files looked through for keys are not read by that alone
    # (`#note_files_read`).
    # collar: none, only the PRAGMAs make one; attached_schema_change_differential_spec.cr covers it through SQL
'''+o])
fix(D+'session_writes.cr',[
 lambda o,t:o.replace("the pager's","the pagers'"),
 lambda o,t:o,
 lambda o,t:'      @savepoint_depth = 0\n'+o,
 lambda o,t:'      @list_of_savepoints << SavepointMark.new(name, open_savepoint_everywhere, @lost_parents.mark)\n',
 lambda o,t:'      uncount_statement if autocommit\n      saved_lost_parents = @lost_parents.mark\n',
 lambda o,t:o.replace('pager.in_write_transaction?','writing?'),
 lambda o,t:t.replace('saved_deferred : DeferredViolations','saved_lost_parents : UInt32')])
