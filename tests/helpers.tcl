# Shared setup for the test files: loads tcldb through its pkgIndex.tcl
package require tcltest 2.5
namespace import ::tcltest::*

set ::root [file dirname [file dirname [file normalize [info script]]]]

if {[catch {package present tcldb}]} {
  set dir $::root
  source [file join $::root pkgIndex.tcl]
  unset dir
  package require tcldb 0.2
}
package require tdbc::sqlite3

# keep test output clean (some tests trigger expected errors)
logger::setlevel critical

# temporary databases outside the source tree
set ::tcldb_tmp [file join [expr {[info exists ::env(TMPDIR)] ? $::env(TMPDIR) : "/tmp"}] tcldb-tests-[pid]]
file mkdir $::tcldb_tmp
configure -tmpdir $::tcldb_tmp

namespace import -force ::tcldb::db::DataSource ::tcldb::record::DBRecord

# Path of a new temporary sqlite file
proc tmpdb {} {
  global tmpdb_counter
  incr tmpdb_counter
  set f [file join [temporaryDirectory] tcldb_test_[pid]_$tmpdb_counter.sqlite]
  file delete -force $f
  return $f
}

# New DataSource on a fresh temporary sqlite database
proc new_ds {args} {
  set f [tmpdb]
  lappend ::tmpdb_files $f
  DataSource new driver sqlite3 connection_args [list $f] {*}$args
}

proc cleanup_dbs {} {
  foreach f [lsort -unique [lappend ::tmpdb_files]] {
    file delete -force $f
  }
  set ::tmpdb_files {}
  catch {file delete $::tcldb_tmp}
}

# Error code of a script
proc errcode {script} {
  if {[catch {uplevel 1 $script} msg opts]} {
    return [dict get $opts -errorcode]
  }
  return ok
}
