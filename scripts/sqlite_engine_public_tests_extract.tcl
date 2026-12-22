#!/usr/bin/env tclsh
# Extracts the SQL of SQLite's own Tcl tests, in the order the tests run it,
# for scripts/sqlite_engine_public_tests.cr.
#
#   tclsh scripts/sqlite_engine_public_tests_extract.tcl TEST_DIR OUT.jsonl FILE.test...
#
# Each file is evaluated by Tcl itself, in a safe interpreter (no files, no
# processes, no network) where the commands of SQLite's test harness record
# what they are given instead of running it. Loops, variables, helper procs
# and quoted SQL are therefore expanded as the suite expands them, which
# reading the brace blocks of the text (sqlite_engine_sql_tests_extract.rb)
# cannot do. A `$name` inside SQL is a bound variable in SQLite's Tcl
# interface; its value is written into the statement as a literal.
#
# No SQL runs here, so a test whose Tcl code depends on a query's result takes
# one path only. What was left out is counted, by reason, on the last line of
# each file ("kind": "omitted").
#
# One JSON object a line:
#   {"file","test","kind":"sql","sql","mode":"exec|catch|names|one",
#    "expected_rows":[...]} or {..., "expected_error":"..."}
#   {"file","test","kind":"open|delete","path"}, {"kind":"close|drop_all_tables"}

if {[llength $argv] < 3} {
  puts stderr "usage: sqlite_engine_public_tests_extract.tcl TEST_DIR OUT.jsonl FILE.test..."
  exit 2
}
set test_directory [lindex $argv 0]
set output [open [lindex $argv 1] w]
fconfigure $output -encoding utf-8 -translation lf

proc json {text} {
  set quoted ""
  foreach character [split $text ""] {
    scan $character %c code
    if {$character eq "\"" || $character eq "\\"} {
      append quoted "\\$character"
    } elseif {$code < 32 || $code == 127 || ($code >= 0xD800 && $code <= 0xDFFF)} {
      append quoted [format "\\u%04x" $code]
    } else {
      append quoted $character
    }
  }
  return "\"$quoted\""
}

# savepoint6.test generates its statements in endless variation; the first
# blocks of a file are enough, and the cut is counted.
set record_limit 10000

# The records of the file being read: a list of {test kind text mode}, and
# the expected result of a record by its index.
proc record {test kind text {mode exec}} {
  if {[llength $::records] >= $::record_limit} {
    omit "statements past the first $::record_limit blocks of a file"
    error "record limit"
  }
  lappend ::records [list $test $kind $text $mode]
  return "@@record[expr {[llength $::records] - 1}]@@"
}

proc omit {reason {count 1}} {
  if {![info exists ::omitted($reason)]} { set ::omitted($reason) 0 }
  incr ::omitted($reason) $count
}

# A do_test whose body returned one record's result checks that record.
proc expect {result expected} {
  # `set v [catch {execsql {...}} msg]; lappend v $msg` is a catchsql.
  if {[regexp {^0 @@record(\d+)@@$} $result -> index]} {
    lset ::records $index 3 catch
  } elseif {![regexp {^@@record(\d+)@@$} $result -> index]} {
    omit "expected results of a test that computes on its rows"
    return
  }
  if {[regexp {^[~#]?/.*/$} $expected] || [regexp {^~?\*.*\*$} $expected]} {
    omit "expected results given as a pattern"
    return
  }
  set ::expected($index) $expected
}

proc json_list {values} {
  set parts {}
  foreach value $values { lappend parts [json $value] }
  return "\[[join $parts ,]\]"
}

proc expected_fields {index mode} {
  if {![info exists ::expected($index)]} { return "" }
  set expected $::expected($index)
  if {$mode eq "one"} { return ",\"expected_rows\":[json_list [list $expected]]" }
  if {[catch {llength $expected} size]} {
    omit "expected results that are no Tcl list"
    return ""
  }
  if {$mode eq "catch"} {
    if {$size != 2} {
      omit "expected results that are no Tcl list"
      return ""
    }
    if {[lindex $expected 0] eq "1"} {
      return ",\"expected_error\":[json [lindex $expected 1]]"
    }
    set expected [lindex $expected 1]
    if {[catch {llength $expected}]} {
      omit "expected results that are no Tcl list"
      return ""
    }
  }
  return ",\"expected_rows\":[json_list $expected]"
}

set harness {
  set argv0 test/suite.test
  set argv {}
  set testdir test
  set testprefix ""
  set current_test start
  set SQLITE_MAX_LENGTH 1000000000
  set SQLITE_MAX_ATTACHED 10
  set SQLITE_MAX_VARIABLE_NUMBER 32766
  set SQLITE_MAX_TRIGGER_DEPTH 1000
  set SQLITE_DEFAULT_PAGE_SIZE 4096
  set AUTOVACUUM 0
  set TEMP_STORE 1
  set DB db
  array set G {isquick 0}
  array set tcl_platform {platform unix os Darwin byteOrder littleEndian wordSize 8}
  expr {srand(1)}

  # A value as an SQL literal, typed as SQLite's Tcl interface binds it.
  proc sql_literal {value} {
    if {[string is wideinteger -strict $value] && [regexp {^-?(0|[1-9][0-9]*)$} $value]} { return $value }
    if {[regexp {^-?[0-9]+\.[0-9]+([eE][-+]?[0-9]+)?$} $value]} { return $value }
    return "'[string map {' ''} $value]'"
  }

  # *sql* with each Tcl variable outside quotes and comments replaced by its
  # value in the calling frame, or NULL when it has none.
  proc bind_variables {sql level} {
    set bound ""
    set pattern {'(?:[^']|'')*'|"(?:[^"]|"")*"|`[^`]*`|\[[^\]]*\]|--[^\n]*|/\*.*?\*/|[$:@][A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z0-9_]+)*(?:\([^)\s]*\))?|\$::[A-Za-z0-9_]+(?:\([^)\s]*\))?}
    set position 0
    while {[regexp -indices -start $position -- $pattern $sql match]} {
      foreach {first last} $match {}
      append bound [string range $sql $position [expr {$first - 1}]]
      set word [string range $sql $first $last]
      if {[string index $word 0] in {$ : @}} {
        set name [string range $word 1 end]
        if {[uplevel $level [list info exists $name]] && ![catch {uplevel $level [list set $name]} value]} {
          append bound [sql_literal $value]
        } else {
          append bound NULL
        }
      } else {
        append bound $word
      }
      set position [expr {$last + 1}]
    }
    append bound [string range $sql $position end]
    return $bound
  }

  proc run_sql {handle sql mode level} {
    if {$handle ne "db"} {
      harness_omit "SQL blocks on a second connection"
      return ""
    }
    if {[string trim $sql] eq ""} { return "" }
    return [harness_record $::current_test sql [bind_variables $sql [expr {$level + 1}]] $mode]
  }

  # The database handle a `sqlite3 NAME FILE` makes.
  proc database_handle {handle method args} {
    switch -glob -- $method {
      eval {
        set sql [lindex $args 0]
        if {$sql eq "-withoutnulls"} { set sql [lindex $args 1]; set args [lrange $args 1 end] }
        set result [run_sql $handle $sql exec 2]
        if {[llength $args] > 1} {
          harness_omit "scripts run for each row of a query"
          return ""
        }
        return $result
      }
      one - onecolumn - exists {
        set mode [expr {$method eq "exists" ? "exec" : "one"}]
        set result [run_sql $handle [lindex $args 0] $mode 2]
        return [expr {$method eq "exists" ? 0 : $result}]
      }
      transaction {
        run_sql $handle BEGIN exec 2
        set code [catch {uplevel 2 [lindex $args end]} result]
        run_sql $handle [expr {$code == 1 ? "ROLLBACK" : "COMMIT"}] exec 2
        return -code $code $result
      }
      close {
        if {$handle eq "db"} { harness_record $::current_test close "" }
        catch {rename $handle {}}
        return ""
      }
      nullvalue {
        if {$handle eq "db"} { set ::null_text [lindex $args 0] }
        return ""
      }
      func* - collate - coll* {
        harness_omit "SQL functions and collations written in Tcl"
        return ""
      }
      changes - total_changes - last_insert_rowid - errorcode { return 0 }
      default {
        harness_omit "calls of the connection's $method method"
        return ""
      }
    }
  }

  proc sqlite3 {args} {
    set name [lindex $args 0]
    if {[string match -* $name]} { return 3.51.0 }
    proc $name {method args} [format {uplevel 0 [list database_handle %s $method] $args} [list $name]]
    if {$name eq "db"} { harness_record $::current_test open [lindex $args 1] }
    return ""
  }

  proc forcedelete {args} {
    foreach path $args {
      if {![string match -* $path] && ![regexp -- {-(journal|wal|shm)$} $path]} {
        harness_record $::current_test delete $path
      }
    }
  }
  proc delete_file {args} { uplevel [list forcedelete] $args }
  proc sqlite3_delete_database {path} { forcedelete $path }

  proc reset_db {} {
    catch {db close}
    forcedelete test.db
    sqlite3 db ./test.db
    if {[info exists ::SETUP_SQL]} { db eval $::SETUP_SQL }
  }
  proc db_delete_and_reopen {{file test.db}} {
    catch {db close}
    forcedelete $file
    sqlite3 db $file
  }

  proc execsql {sql {db db}} { run_sql $db $sql exec 2 }
  proc execsql_timed {sql {db db}} { run_sql $db $sql exec 2 }
  proc execsql2 {sql} { run_sql db $sql names 2 }
  proc catchsql {sql {db db}} { run_sql $db $sql catch 2 }
  proc stepsql {db sql} {
    run_sql db $sql exec 2
    return ""
  }

  proc fix_testname {name} {
    if {$::testprefix ne "" && [string is digit [string range $name 0 0]]} { return $::testprefix-$name }
    return $name
  }

  proc do_test {name body expected} {
    set ::current_test [fix_testname $name]
    if {[catch {uplevel #0 $body} result]} {
      harness_omit "test bodies that stopped on a Tcl error"
      return ""
    }
    harness_expect $result $expected
    return ""
  }
  proc do_realnum_test {name body expected} { uplevel [list do_test $name $body $expected] }
  proc do_test_with_ansi_output {name body expected} { uplevel [list do_test $name $body $expected] }

  proc do_execsql_test {args} {
    set handle db
    if {[lindex $args 0] eq "-db"} {
      set handle [lindex $args 1]
      set args [lrange $args 2 end]
    }
    set ::current_test [fix_testname [lindex $args 0]]
    harness_expect [uplevel #0 [list execsql [lindex $args 1] $handle]] [lindex $args 2]
    return ""
  }
  proc do_timed_execsql_test {args} { uplevel [list do_execsql_test] $args }
  proc do_catchsql_test {name sql expected} {
    set ::current_test [fix_testname $name]
    harness_expect [uplevel #0 [list catchsql $sql]] $expected
    return ""
  }
  proc do_eqp_test {name sql expected} {
    set ::current_test [fix_testname $name]
    uplevel #0 [list execsql "EXPLAIN QUERY PLAN $sql"]
    harness_omit "query plan graphs"
    return ""
  }
  proc integrity_check {name {db db}} {
    set ::current_test [fix_testname $name]
    harness_expect [execsql {PRAGMA integrity_check} $db] ok
    return ""
  }

  proc do_select_tests {prefix args} {
    set list_of_tests [lindex $args end]
    array set option {-errorformat "" -query "" -tclquery "" -repair "" -count 0}
    set switches [lrange $args 0 end-1]
    for {set i 0} {$i < [llength $switches]} {incr i} {
      foreach name {-errorformat -query -tclquery -repair -count} {
        if {[string equal -length [string length [lindex $switches $i]] [lindex $switches $i] $name]} {
          set option($name) [expr {$name eq "-count" ? 1 : [lindex $switches [incr i]]}]
          break
        }
      }
    }
    if {$option(-query) ne ""} { set option(-tclquery) [list execsql $option(-query)] }
    eval $option(-repair)
    foreach {number sql result} $list_of_tests {
      if {$option(-tclquery) ne ""} {
        set ::current_test [fix_testname $prefix.$number]
        execsql $sql
        uplevel [list do_test $prefix.$number $option(-tclquery) [list {*}$result]]
      } elseif {$option(-count)} {
        uplevel [list do_test $prefix.$number [list concat {} [list {*}$sql]] ""]
        execsql $sql
      } elseif {$option(-errorformat) eq ""} {
        uplevel [list do_execsql_test $prefix.$number $sql [list {*}$result]]
      } else {
        uplevel [list do_catchsql_test $prefix.$number $sql [list 1 [string trim [format $option(-errorformat) {*}$result]]]]
      }
      eval $option(-repair)
    }
  }

  # The fault tests run their body once, without the fault.
  proc run_without_fault {name options} {
    set ::current_test [fix_testname $name]
    array set option $options
    catch {db close}
    forcedelete test.db
    sqlite3 db test.db
    foreach key {-tclprep -prep} {
      if {[info exists option($key)]} { catch {uplevel #0 $option($key)} }
    }
    if {[info exists option(-sqlprep)]} { uplevel #0 [list execsql $option(-sqlprep)] }
    foreach key {-tclbody -body} {
      if {[info exists option($key)]} { catch {uplevel #0 $option($key)} }
    }
    if {[info exists option(-sqlbody)]} { uplevel #0 [list execsql $option(-sqlbody)] }
    if {[info exists option(-cleanup)]} { catch {uplevel #0 $option(-cleanup)} }
    harness_omit "fault injections (the body runs once, without the fault)"
  }
  proc do_malloc_test {name args} { run_without_fault $name $args }
  proc do_ioerr_test {name args} { run_without_fault $name $args }
  proc do_faultsim_test {name args} { run_without_fault $name $args }

  proc drop_all_tables {{db db}} {
    if {$db eq "db"} { harness_record $::current_test drop_all_tables "" }
    return ""
  }

  # The pinned library's build: the amalgamation's defaults.
  array set sqlite_options {}
  set list_of_missing_options {
    api_armor atomicwrite autovacuum_default autoreset bloblit_missing check_missing codec crashtest cursorhints
    default_autovacuum direct_read enable_persist_wal explain_comments fts1 fts2 fts3 fts5 geopoly hiddencolumns icu
    long_double_missing malloc_usable_size mem3 mem5 memdebug memorymanage mergesort_missing multiplex_ext_overwrite
    mutex_noop normalize ota percentile_missing prefer_proxy_locking preupdate rowid32 rtree schemapersist_missing
    session snapshot stat3 stat4 stmtvtab unlock_notify update_delete_limit userauth win32malloc sqllog
    unknown_sql_function uri default_ckptfullfsync curdir_missing
  }
  proc capability {name} { expr {$name ni $::list_of_missing_options} }
  proc capable {expression} {
    regsub -all {[A-Za-z_0-9]+} $expression {[capability &]} expression
    return [expr $expression]
  }
  proc ifcapable {expression code {else ""} {otherwise ""}} {
    set code [catch {uplevel 1 [expr {[capable $expression] ? $code : $otherwise}]} result]
    return -code $code $result
  }

  proc permutation {} { return "" }
  proc presql {} { return "" }
  proc isquick {} { return 0 }
  proc wal_is_wal_mode {} { return 0 }
  proc wal_is_capable {} { return 0 }
  proc wal_check_journal_mode {args} {}
  proc wal_set_journal_mode {args} {}
  proc atomic_batch_write {args} { return 0 }
  proc file {method args} {
    switch -- $method {
      dirname { return [regsub {/?[^/]*$} [lindex $args 0] ""] }
      tail { return [lindex [split [lindex $args 0] /] end] }
      join { return [join $args /] }
      delete { uplevel [list forcedelete] $args; return "" }
      default { harness_omit "commands the extraction has no part for: file $method"; return 0 }
    }
  }
  proc source {args} { return "" }
  # Nothing runs here, so there is nothing to wait for.
  proc after {args} { return "" }
  proc vwait {args} { return "" }
  proc update {args} { return "" }
  proc puts {args} { return "" }
  proc flush {args} { return "" }
  proc finish_test {args} { return "" }
  proc set_test_counter {args} { return 0 }
  proc omit_test {args} { return "" }
  proc unknown {name args} {
    harness_omit "commands the extraction has no part for: $name"
    return ""
  }
  sqlite3 db test.db
}

set total 0
foreach name [lrange $argv 2 end] {
  set records {}
  array unset expected
  array unset omitted
  set input [open [file join $test_directory $name]]
  fconfigure $input -encoding utf-8
  set script [read $input]
  close $input

  set child [interp create -safe]
  interp alias $child harness_record {} record
  interp alias $child harness_omit {} omit
  interp alias $child harness_expect {} expect
  interp eval $child $harness

  # One command at a time, so that one the harness cannot run costs only
  # itself. A `return` at the top level ends the file, as in the suite.
  set command ""
  foreach line [split $script \n] {
    append command $line \n
    if {![info complete $command]} continue
    interp limit $child commands -value {}
    interp limit $child commands -value [expr {[interp eval $child info cmdcount] + 3000000}]
    set code [catch {interp eval $child $command} message]
    set command ""
    if {$code == 1} {
      omit "top-level commands that stopped on a Tcl error"
      if {[info exists env(EXTRACT_VERBOSE)]} { puts stderr "$name: $message" }
    }
    if {$code == 2} break
  }
  if {[string trim $command] ne ""} { omit "text after the last complete command" }
  interp delete $child

  set index 0
  foreach entry $records {
    foreach {test kind text mode} $entry {}
    set line "{\"file\":[json $name],\"test\":[json $test],\"kind\":\"$kind\""
    switch -- $kind {
      sql { append line ",\"sql\":[json $text],\"mode\":\"$mode\"[expected_fields $index $mode]" }
      open - delete { append line ",\"path\":[json $text]" }
    }
    puts $output "$line}"
    incr index
  }
  set reasons {}
  foreach reason [lsort [array names omitted]] { lappend reasons "[json $reason]:$omitted($reason)" }
  puts $output "{\"file\":[json $name],\"test\":\"\",\"kind\":\"omitted\",\"list_of_omissions\":{[join $reasons ,]}}"
  incr total [llength $records]
}
close $output
puts stderr "[expr {[llength $argv] - 2}] test files, $total records"
