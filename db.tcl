# DataSource: SQL execution, CRUD helpers and transactions.
#
# All methods that run SQL accept an optional params dict and the option
# `-transaction $conn`. When a transaction is open (see `transaction`), the
# operations without `-transaction` run on the transaction connection.
#
# <code>
# set ds [DataSource new driver sqlite3 connection_args {app.db}]
# $ds exec {INSERT INTO person (name_) VALUES (:name)} {name Ricardo}
# $ds select {SELECT * FROM person WHERE name_ = :name} {name Ricardo}
# $ds transaction {{conn} {
#   $ds insert person {name_ Ricardo}
# }}
# </code>

namespace eval ::tcldb::db {

  variable log [logger::init ::tcldb::db]

  # Commands called after each statement of this interpreter (metrics,
  # tracing): cmd sql microseconds ok
  variable QueryHooks {}

  # on_query CMD: add a hook; on_query CMD -remove: take it out
  proc on_query {cmd args} {
    variable QueryHooks
    set QueryHooks [lsearch -all -inline -not -exact $QueryHooks $cmd]
    if {"-remove" ni $args} { lappend QueryHooks $cmd }
    return
  }
  namespace export on_query

  namespace export DataSource

  # Evaluate a transaction body in the caller frame (used by with_transaction)
  proc EvalIn {level varname body conn} {
    if {$varname ne ""} {
      uplevel #$level [list set $varname $conn]
    }
    set code [catch {uplevel #$level $body} result opts]
    switch -- $code {
      0 { return $result }
      2 {
        # return -code error -level N from a proc of the body (as a
        # validation helper does) is an error: roll back. A plain return
        # leaves the body only, and the transaction commits
        if {[dict getdef $opts -code 0] == 1} {
          return -code error -errorcode [dict getdef $opts -errorcode NONE] $result
        }
        return $result
      }
      1 { return -options $opts $result }
      default {
        return -code error -errorcode {TCLDB TX} "break/continue not allowed in transaction body"
      }
    }
  }
}

if {![info object isa class ::tcldb::db::DataSource]} {
  oo::class create ::tcldb::db::DataSource
}

oo::define ::tcldb::db::DataSource {
  variable Pool TxStack

  # Same options as ConnectionPool:
  # driver, pool_size, show_sql, connection_args
  constructor {args} {
    set Pool [::tcldb::ConnectionPool new {*}$args]
    set TxStack {}
  }

  destructor {
    if {[info exists Pool] && [info object isa object $Pool]} {
      $Pool destroy
    }
  }

  method pool {} { return $Pool }
  method driver {} { $Pool driver }

  # Acquire a connection to be used manually. Give it back with `close $conn`.
  method open {} {
    set conn [$Pool acquire]
    $conn inc_refcount
    return $conn
  }

  # close $conn: release a connection obtained with `open`
  # close:       close all connections
  method close {{conn {}}} {
    if {$conn eq ""} {
      $Pool close
    } else {
      my Release $conn
    }
  }

  method Acquire {opts} {
    if {[dict exists $opts -transaction] && [dict get $opts -transaction] ne ""} {
      set conn [dict get $opts -transaction]
    } elseif {[llength $TxStack] > 0} {
      set conn [lindex $TxStack end]
    } else {
      set conn [$Pool acquire]
    }
    $conn inc_refcount
    return $conn
  }

  method Release {conn} {
    if {[$conn dec_refcount] == 0} {
      $Pool release $conn
    }
  }

  # Parse `?params? ?-transaction conn?` (plus extra options)
  method ParseArgs {arglist {defaults {}} {npos 1}} {
    set defaults [dict merge {-transaction {}} $defaults]
    lassign [::tcldb::util::parse $arglist $npos $defaults] pos opts
    return [list $pos $opts]
  }

  method Log {conn sql params} {
    if {[$conn show_sql]} {
      variable ::tcldb::db::log
      if {[dict size $params] > 0} {
        ${log}::debug "SQL: $sql PARAMS: $params"
      } else {
        ${log}::debug "SQL: $sql"
      }
    }
  }

  # Run a statement. mode: rows | dicts | rowcount
  method Run {conn sql params mode} {
    my Log $conn $sql $params
    if {![llength $::tcldb::db::QueryHooks]} {
      return [my Execute $conn $sql $params $mode]
    }
    set t [clock microseconds]
    set ok [expr {![catch {my Execute $conn $sql $params $mode} result opts]}]
    set us [expr {[clock microseconds] - $t}]
    foreach h $::tcldb::db::QueryHooks {
      if {[catch {{*}$h $sql $us $ok} err]} {
        variable ::tcldb::db::log
        ${log}::warn "query hook $h: $err"
      }
    }
    return -options $opts $result
  }

  method Execute {conn sql params mode} {
    set rs [[$conn prepare $sql] execute $params]
    try {
      switch -- $mode {
        rows     { return [$rs allrows -as lists] }
        dicts    { return [$rs allrows -as dicts] }
        rowcount { return [$rs rowcount] }
      }
    } finally {
      $rs close
    }
  }

  method Do {sql arglist mode} {
    lassign [my ParseArgs $arglist {-list {}}] pos opts
    set params [lindex $pos 0]
    lassign [::tcldb::sqlbuilder::expand_lists $sql $params [dict get $opts -list] [my driver]] sql params
    set conn [my Acquire $opts]
    try {
      return [my Run $conn $sql $params $mode]
    } finally {
      my Release $conn
    }
  }

  # Execute a statement
  #
  # All the SQL methods accept `-list {name ...}`: params holding lists,
  # expanded in `IN (:name)` (see ::tcldb::sqlbuilder::expand_lists)
  #
  # @param sql    SQL with :named params
  # @param args   ?params? ?-list names? ?-transaction conn?
  # @return affected rows
  method exec {sql args} {
    my Do $sql $args rowcount
  }

  # Execute sql and return all rows as lists
  method raw_sql {sql args} {
    my Do $sql $args rows
  }

  # Execute sql and return only first row (or empty)
  method raw_sql_first {sql args} {
    lindex [my Do $sql $args rows] 0
  }

  method select {sql args} {
    my Do $sql $args rows
  }

  method select_one {sql args} {
    lindex [my Do $sql $args rows] 0
  }

  # Execute sql and return rows as dicts (NULL columns are omitted)
  method select_dicts {sql args} {
    my Do $sql $args dicts
  }

  # ---------------------------------------------------------------- transactions

  # true when a transaction is open
  method in_transaction {} {
    expr {[llength $TxStack] > 0}
  }

  # current transaction connection or ""
  method current_transaction {} {
    lindex $TxStack end
  }

  # Run a command prefix inside a transaction; the connection is appended
  # to the command. Commit on success, rollback on error.
  #
  # Options:
  #   -new 1             always open a new transaction in a new connection
  #   -transaction conn  join (or begin) a transaction on this connection
  #
  # Without options, joins the current transaction if one is open.
  method run_tx {cmd args} {
    lassign [::tcldb::util::parse $args 0 {-new 0 -transaction {}}] _ opts

    if {[dict get $opts -new]} {
      set conn [$Pool acquire]
    } elseif {[dict get $opts -transaction] ne ""} {
      set conn [dict get $opts -transaction]
    } elseif {[llength $TxStack] > 0} {
      set conn [lindex $TxStack end]
    } else {
      set conn [$Pool acquire]
    }

    $conn inc_refcount
    set starts [expr {![$conn in_transaction]}]
    if {$starts} {
      try {
        $conn begin
      } on error {err eopts} {
        my Release $conn
        return -options $eopts $err
      }
      if {[$conn show_sql]} {
        variable ::tcldb::db::log
        ${log}::debug "TX: begin (connection [$conn id])"
      }
    }
    lappend TxStack $conn

    try {
      set result [{*}$cmd $conn]
      if {$starts} {
        $conn commit
      }
      return $result
    } on error {err eopts} {
      if {$starts && [$conn in_transaction]} {
        catch {$conn rollback}
      }
      return -options $eopts $err
    } finally {
      set TxStack [lrange $TxStack 0 end-1]
      my Release $conn
    }
  }

  # Run a lambda in a transaction. The lambda receives the connection.
  #
  # <code>
  # $ds transaction {{conn} { ... }} ?-new 1? ?-transaction conn?
  # </code>
  method transaction {lambda args} {
    my run_tx [list apply $lambda] {*}$args
  }

  # Compatibility alias for transaction
  method exec_with_tx {lambda args} {
    my transaction $lambda {*}$args
  }

  # Run a script in the caller scope inside a transaction
  #
  # <code>
  # $ds with_transaction conn { ... } ?-new 1?
  # $ds with_transaction { ... }
  # </code>
  method with_transaction {args} {
    my WithTx [expr {[info level] - 1}] $args
  }

  # Same as with_transaction, always in a new transaction/connection
  method with_new_transaction {args} {
    my WithTx [expr {[info level] - 1}] [list {*}$args -new 1]
  }

  method WithTx {level arglist} {
    lassign [::tcldb::util::parse $arglist 2 {-new 0 -transaction {}}] pos opts
    switch -- [llength $pos] {
      1 { set varname {}; set body [lindex $pos 0] }
      2 { lassign $pos varname body }
      default {
        return -code error -errorcode {TCLDB ARGS} \
          "wrong # args: should be \"with_transaction ?varname? body ?options?\""
      }
    }
    my run_tx [list ::tcldb::db::EvalIn $level $varname $body] {*}$opts
  }

  # --------------------------------------------------------------------- CRUD

  # last generated id on this connection
  method last_id {conn} {
    switch -- [$conn driver] {
      sqlite3  { set sql {SELECT last_insert_rowid()} }
      mysql    { set sql {SELECT LAST_INSERT_ID()} }
      postgres { set sql {SELECT lastval()} }
      default  { return {} }
    }
    if {[catch {my Run $conn $sql {} rows} rows]} {
      return {}
    }
    lindex $rows 0 0
  }

  # Insert a row
  #
  # @param table  table name
  # @param entity dict column -> value
  # @param args   ?-transaction conn?
  # @return generated id (when supported by the driver)
  method insert {table entity args} {
    lassign [my ParseArgs $args {} 0] _ opts
    ::tcldb::util::ident $table table

    set columns {}
    set values {}
    set params {}
    dict for {k v} $entity {
      ::tcldb::util::ident $k column 0
      lappend columns $k
      lappend values :$k
      dict set params $k $v
    }

    if {[llength $columns] == 0} {
      set sql "INSERT INTO $table DEFAULT VALUES"
    } else {
      set sql "INSERT INTO $table ([join $columns {, }]) VALUES ([join $values {, }])"
    }

    # the insert and the last id query must run on the same connection
    set conn [my Acquire $opts]
    try {
      my Run $conn $sql $params rowcount
      return [my last_id $conn]
    } finally {
      my Release $conn
    }
  }

  # Insert several rows with multi-row INSERT statements, in a transaction
  # (all rows or none).
  #
  # <code>
  # $ds insert_many person {{name_ Ana age_ 30} {name_ Bob}}
  # </code>
  #
  # The columns are the union of the keys of all rows; a row without a
  # column gets NULL.
  #
  # @param rows list of dicts column -> value
  # @param args ?-batch n? rows per statement (default: as many as fit in
  #             999 parameters) ?-transaction conn?
  # @return number of inserted rows
  method insert_many {table rows args} {
    lassign [my ParseArgs $args {-batch 0} 0] _ opts
    ::tcldb::util::ident $table table

    set columns {}
    foreach row $rows {
      if {[llength $row] % 2 != 0} {
        return -code error -errorcode {TCLDB ARGS} "insert_many: row is not a dict: \"$row\""
      }
      foreach k [dict keys $row] {
        if {$k ni $columns} {
          ::tcldb::util::ident $k column 0
          lappend columns $k
        }
      }
    }
    if {[llength $rows] == 0} {
      return 0
    }
    if {[llength $columns] == 0} {
      return -code error -errorcode {TCLDB ARGS} "insert_many: rows have no columns"
    }

    set batch [::tcldb::util::int [dict get $opts -batch] -batch]
    if {$batch <= 0} {
      # sqlite (before 3.32) limits a statement to 999 parameters
      set batch [expr {max(1, 999 / [llength $columns])}]
    }

    set head "INSERT INTO $table ([join $columns {, }]) VALUES "
    set txopts [list -transaction [dict get $opts -transaction]]
    my run_tx [list [namespace which my] InsertBatches $head $columns $rows $batch] {*}$txopts
  }

  method InsertBatches {head columns rows batch conn} {
    set total 0
    for {set start 0} {$start < [llength $rows]} {incr start $batch} {
      set chunk [lrange $rows $start [expr {$start + $batch - 1}]]
      set tuples {}
      set params [dict create]
      set r 0
      foreach row $chunk {
        incr r
        set names {}
        set c 0
        foreach col $columns {
          set name "r${r}_c[incr c]"
          lappend names :$name
          # a parameter missing from the dict is bound as NULL by tdbc
          if {[dict exists $row $col]} {
            dict set params $name [dict get $row $col]
          }
        }
        lappend tuples "([join $names {, }])"
      }
      incr total [my Run $conn "$head[join $tuples {, }]" $params rowcount]
    }
    return $total
  }

  # Update a row
  #
  # @param table  table name
  # @param key    {column value}
  # @param entity dict column -> value (the key column is ignored)
  # @param args   ?-null_empty 1? (empty values are written as NULL)
  #               ?-transaction conn?
  # @return affected rows
  method update {table key entity args} {
    lassign [my ParseArgs $args {-null_empty 0} 0] _ opts
    set null_empty [string is true -strict [dict get $opts -null_empty]]
    dict unset opts -null_empty
    ::tcldb::util::ident $table table
    lassign $key kname kval
    ::tcldb::util::ident $kname column 0

    set sets {}
    set params [dict create]
    dict for {k v} $entity {
      if {$k eq $kname} { continue }
      ::tcldb::util::ident $k column 0
      lappend sets "$k = :$k"
      # a parameter missing from the dict is bound as NULL by tdbc
      if {!($null_empty && $v eq "")} {
        dict set params $k $v
      }
    }
    if {[llength $sets] == 0} {
      return 0
    }
    dict set params _key $kval

    set sql "UPDATE $table SET [join $sets {, }] WHERE $kname = :_key"
    my exec $sql $params {*}$opts
  }

  # Delete rows by key
  #
  # @param key {column value}
  # @return affected rows
  method delete {table key args} {
    lassign [my ParseArgs $args {} 0] _ opts
    ::tcldb::util::ident $table table
    lassign $key kname kval
    ::tcldb::util::ident $kname column 0
    my exec "DELETE FROM $table WHERE $kname = :_key" [dict create _key $kval] {*}$opts
  }

  # Count rows, optionally filtered by key {column value}
  method count {table args} {
    lassign [my ParseArgs $args {} 1] pos opts
    ::tcldb::util::ident $table table
    set key [lindex $pos 0]
    if {[llength $key] == 0} {
      set row [my raw_sql_first "SELECT COUNT(*) FROM $table" {} {*}$opts]
    } else {
      lassign $key kname kval
      ::tcldb::util::ident $kname column 0
      set row [my raw_sql_first "SELECT COUNT(*) FROM $table WHERE $kname = :_key" \
        [dict create _key $kval] {*}$opts]
    }
    lindex $row 0
  }

  method Cols {cols} {
    if {[llength $cols] == 0} {
      return *
    }
    join [lmap c $cols { ::tcldb::util::ident $c column }] {, }
  }

  method OrderBy {orderby} {
    set orderby [string map {, " "} $orderby]
    if {[llength $orderby] == 0} {
      return ""
    }
    set parts {}
    for {set i 0} {$i < [llength $orderby]} {incr i} {
      set col [::tcldb::util::ident [lindex $orderby $i] column]
      set dir ASC
      set next [string toupper [lindex $orderby $i+1]]
      if {$next in {ASC DESC}} {
        set dir $next
        incr i
      }
      lappend parts "$col $dir"
    }
    return " ORDER BY [join $parts {, }]"
  }

  # First row by key {column value}
  method first {table cols key args} {
    lassign [my ParseArgs $args {} 0] _ opts
    ::tcldb::util::ident $table table
    lassign $key kname kval
    ::tcldb::util::ident $kname column 0
    set sql "SELECT [my Cols $cols] FROM $table WHERE $kname = :_key LIMIT 1"
    my raw_sql_first $sql [dict create _key $kval] {*}$opts
  }

  # All rows
  #
  # @param args ?-orderby {col ?asc|desc?}? ?-limit n? ?-offset n? ?-transaction conn?
  method all {table cols args} {
    lassign [my ParseArgs $args {-orderby {} -order-by {} -limit -1 -offset -1} 0] _ opts
    ::tcldb::util::ident $table table
    set orderby [concat [dict get $opts -orderby] [dict get $opts -order-by]]
    set sql "SELECT [my Cols $cols] FROM $table[my OrderBy $orderby]"
    append sql [::tcldb::sqlbuilder::limit_offset \
      [dict get $opts -limit] [dict get $opts -offset] [my driver]]
    my select $sql {} -transaction [dict get $opts -transaction]
  }

  # Rows by condition
  #
  # @param cond SQL condition with :named params
  # @param args ?params? ?-orderby ...? ?-limit n? ?-offset n? ?-transaction conn?
  method where {table cols cond args} {
    lassign [my ParseArgs $args {-orderby {} -order-by {} -limit -1 -offset -1 -list {}}] pos opts
    ::tcldb::util::ident $table table
    set orderby [concat [dict get $opts -orderby] [dict get $opts -order-by]]
    set sql "SELECT [my Cols $cols] FROM $table WHERE $cond[my OrderBy $orderby]"
    append sql [::tcldb::sqlbuilder::limit_offset \
      [dict get $opts -limit] [dict get $opts -offset] [my driver]]
    my select $sql [lindex $pos 0] -transaction [dict get $opts -transaction] \
      -list [dict get $opts -list]
  }

  method where_first {table cols cond args} {
    lindex [my where $table $cols $cond {*}$args -limit 1] 0
  }
}
