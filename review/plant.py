# Plants faults in Grant's engine, each switched on by MUTANT=name. plant.py CHECKOUT GATE
import sys
root,gate=sys.argv[1:3]
p=root+"/src/grant/sqlite_engine/query/statements/write_run.cr";s=open(p).read()
def sub(a,b,after=None):
  global s
  i=s.index(after) if after else 0
  assert s.count(a,i)>=1,a
  if not after:assert s.count(a)==1,(s.count(a),a)
  j=s.index(a,i);s=s[:j]+b+s[j+len(a):]
CA="private def child_added("
sub("        next if lookup.self_reference?(row, values)\n","""        # v1: a valid UPDATE of a row that names itself is refused
        next if !(PLANTED == "v1" && updating) && lookup.self_reference?(row, values)
        # o1: a missing parent in the row's own table; o2: a deferred key; o5: in a trigger or an action
        next if PLANTED == "o1" && updating && same_table?(rule.parent_table, table.name)
        next if PLANTED == "o2" && updating && rule.deferred?
        next if PLANTED == "o5" && @nested > 0
""",CA)
sub("        next if no_violations_counted?(rule)\n","""        next if PLANTED == "v2" && updating && rule.deferred?
        next if no_violations_counted?(rule)
""","private def parent_added(")
sub("        parent_removed(table, rowid, row)\n","""        # k1, k2: a trigger changed the row's key, and the children of the key it has now are forgotten
        moved = PLANTED == "k1" && row != original_row
        parent_removed(table, rowid, row) unless moved || (PLANTED == "o3" && replace)
""","def delete_row(")
sub("        count_violation(rule, count.to_i64) if count > 0\n","""        count = 1 if PLANTED == "o4" && count > 1
        count_violation(rule, count.to_i64) if count > 0
""","private def parent_removed(")
sub("        table.database.remove_row(table.layout, rowid, row, index_entries_into(entry_list, table, row, rowid))\n","""        entries = index_entries_into(entry_list, table, row, rowid)
        entries = entries[0...-1] if entries.size > 1 && ((PLANTED == "d1" && replace) || (PLANTED == "d2" && @nested > 0))
        table.database.remove_row(table.layout, rowid, row, entries)
""","def delete_row(")
sub("              update_row(child_table, child_rowid, current, updated, nil, ConflictAction::Abort, child_positions)\n            end\n          rescue","""              if PLANTED == "w1" && (other = child_positions.max + 1) < updated.size
                updated[other] = nil
              end
              update_row(child_table, child_rowid, current, updated, nil, ConflictAction::Abort, PLANTED == "w1" ? child_positions + [child_positions.max + 1] : child_positions)
            end
          rescue""","private def parent_actions(")
sub("      parent_actions(table, row, nil) if foreign_keys?\n","      parent_actions(table, moved ? original_row : row, nil) if foreign_keys?\n","def delete_row(")
sub("      write_updated_row(table, old_rowid, stored_row, rowid","      @planted_original = PLANTED == \"k2\" && stored_row != original_old_row ? original_old_row : nil\n      write_updated_row(table, old_rowid, stored_row, rowid","def update_row(")
sub("      acts = !requirement.none?\n","      acts = !requirement.none?\n      planted = @planted_original\n","private def write_updated_row(")
sub("        parent_removed(table, old_rowid, stored_row, list_of_checked)\n","        parent_removed(table, old_rowid, stored_row, list_of_checked) unless planted\n","private def write_updated_row(")
sub("      parent_actions(table, stored_row, new_row, changes.list_of_changed) if acts\n","      parent_actions(table, planted || stored_row, new_row, changes.list_of_changed) if acts\n","private def write_updated_row(")
sub("        next if children.empty?\n","""        next if children.empty?
        raise Error.new("database disk image is malformed") if PLANTED == "r1" && children.size > 1
""","private def parent_actions(")
sub("      unless replace\n        count_change\n","""      count_change if PLANTED == "c1" && replace
      unless replace
        count_change
""","def delete_row(")
sub("      return if old && refreshed(table, old[0], old[1]).nil?\n","""      return if PLANTED == "e1"
      return if old && refreshed(table, old[0], old[1]).nil?
""","private def refuse_duplicate(")
sub("      ordered.each do |rule|\n","""      return if PLANTED == "e1"
      ordered.each do |rule|
""","private def recheck_replaced_keys(")
sub("    private def compute_keys_before_replace(","""    PLANTED = ENV["MUTANT"]? || ""
    @planted_original : Array(Value)? = nil

    private def compute_keys_before_replace(""")
open(p,"w").write(s)
p=gate+"/known_faults.cr";s=open(p).read()
sub('LIST = parse({{ read_file("#{__DIR__}/known_faults.txt") }})','LIST = ENV["NOLIST"]? ? [] of Known : parse({{ read_file("#{__DIR__}/known_faults.txt") }})')
open(p,"w").write(s)
