package require Tcl 8.6-
package require TclOO
package require tdbc
package require logger
package require tools

namespace eval ::tcldb {
  # default DataSource used by models and migrations
  variable ds {}
  variable version 0.2

  # Create the default DataSource (::tcldb::ds)
  #
  # <code>
  # tcldb::init driver sqlite3 connection_args {app.db} pool_size 5
  # </code>
  proc init {args} {
    variable ds
    if {$ds ne "" && [info object isa object $ds]} {
      $ds destroy
    }
    set ds [::tcldb::db::DataSource new {*}$args]
  }
}

apply {{dir} {
  foreach f {util.tcl connection.tcl migrations.tcl sql.tcl db.tcl record.tcl} {
    uplevel #0 [list source [file join $dir $f]]
  }
}} [file dirname [file normalize [info script]]]

package provide tcldb $::tcldb::version
