# Connection pool over TDBC connections.

namespace eval ::tcldb {

  namespace export ConnectionPool Connection

  # tcldb driver name -> tdbc driver package suffix
  variable Drivers {
    sqlite3    sqlite3
    sqlite     sqlite3
    mysql      mysql
    postgres   postgres
    postgresql postgres
    odbc       odbc
  }

  proc normalize_driver {driver} {
    variable Drivers
    if {![dict exists $Drivers $driver]} {
      return -code error -errorcode {TCLDB DRIVER} \
        "unsupported driver \"$driver\", expected one of: [join [dict keys $Drivers] {, }]"
    }
    dict get $Drivers $driver
  }
}

if {![info object isa class ::tcldb::Connection]} {
  oo::class create ::tcldb::Connection
}

# A pooled connection: wraps the tdbc handle and keeps track of how many
# operations are currently using it (refcount) and of the transaction state.
oo::define ::tcldb::Connection {
  variable Handle Id Driver ShowSql RefCount InTx Immediate Stmts

  constructor {args} {
    set Handle  [dict get $args handle]
    set Id      [dict get $args id]
    set Driver  [dict get $args driver]
    set ShowSql [dict get $args show_sql]
    set Immediate [dict getdef $args immediate 0]
    set RefCount 0
    set InTx 0
    set Stmts [dict create]
  }

  # A prepared statement of the SQL, kept for the next uses (at most
  # 200; the oldest is closed). Do not close it: the connection does
  method prepare {sql} {
    if {[dict exists $Stmts $sql]} {
      return [dict get $Stmts $sql]
    }
    set stmt [$Handle prepare $sql]
    if {[dict size $Stmts] >= 200} {
      set old [lindex [dict keys $Stmts] 0]
      catch {[dict get $Stmts $old] close}
      dict unset Stmts $old
    }
    dict set Stmts $sql $stmt
    return $stmt
  }

  method handle {} { return $Handle }
  method id {} { return $Id }
  method driver {} { return $Driver }
  method show_sql {} { return $ShowSql }
  method refcount {} { return $RefCount }

  method inc_refcount {} {
    incr RefCount
  }

  method dec_refcount {} {
    if {$RefCount > 0} {
      incr RefCount -1
    }
    return $RefCount
  }

  method reset_refcount {} {
    set RefCount 0
  }

  method in_transaction {} { return $InTx }

  method begin {} {
    if {$InTx} {
      return -code error -errorcode {TCLDB TX} "connection $Id is already in a transaction"
    }
    if {$Driver eq "sqlite3" && $Immediate} {
      # IMMEDIATE takes the write lock now, waiting busy_timeout for it.
      # A deferred transaction that reads and then writes fails at once
      # with "database is locked" when another connection wrote meanwhile
      $Handle allrows {BEGIN IMMEDIATE}
    } else {
      $Handle begintransaction
    }
    set InTx 1
  }

  method commit {} {
    try {
      $Handle commit
    } finally {
      set InTx 0
    }
  }

  method rollback {} {
    try {
      $Handle rollback
    } finally {
      set InTx 0
    }
  }

  method close {} {
    dict for {sql stmt} $Stmts { catch {$stmt close} }
    set Stmts [dict create]
    catch {$Handle close}
  }
}

if {![info object isa class ::tcldb::ConnectionPool]} {
  oo::class create ::tcldb::ConnectionPool
}

# Connection pool. Connections are created lazily, up to pool_size.
#
# <code>
# ConnectionPool new driver sqlite3 pool_size 5 show_sql false \
#   connection_args {/path/db.sqlite}
# </code>
#
# Note: with sqlite `:memory:` every connection is a different database,
# so use pool_size 1 in that case.
oo::define ::tcldb::ConnectionPool {
  variable Conns Busy MaxSize Driver ConnArgs ShowSql NextId Log BusyTimeout Wal Immediate

  constructor {args} {
    set cfg [::tcldb::util::config $args {
      driver sqlite3
      pool_size 5
      show_sql false
      connection_args {db.sqlite}
      busy_timeout 5000
      sqlite_wal false
      sqlite_immediate false
    } ConnectionPool]
    set Immediate [string is true -strict [dict get $cfg sqlite_immediate]]
    set BusyTimeout [::tcldb::util::int [dict get $cfg busy_timeout] busy_timeout]
    set Wal [string is true -strict [dict get $cfg sqlite_wal]]

    set Driver [::tcldb::normalize_driver [dict get $cfg driver]]
    set MaxSize [::tcldb::util::int [dict get $cfg pool_size] pool_size]
    if {$MaxSize < 1} {
      return -code error -errorcode {TCLDB ARGS} "pool_size must be >= 1"
    }
    set ShowSql [string is true -strict [dict get $cfg show_sql]]
    set ConnArgs [dict get $cfg connection_args]
    set Conns {}
    set Busy [dict create]
    set NextId 0
    set Log [logger::init ::tcldb::connection::pool]

    package require tdbc::$Driver
  }

  destructor {
    my close
  }

  method driver {} { return $Driver }

  # number of connections created
  method size {} { llength $Conns }

  method max_size {} { return $MaxSize }

  # number of connections in use
  method busy_count {} {
    set n 0
    dict for {_ b} $Busy { if {$b} { incr n } }
    return $n
  }

  method Create {} {
    set handle [tdbc::${Driver}::connection new {*}$ConnArgs]
    if {$Driver eq "sqlite3"} {
      # wait for a lock held by another connection (thread or process)
      # instead of failing at once with "database is locked"
      $handle configure -timeout $BusyTimeout
      if {$Wal && [lindex $ConnArgs 0] ne ":memory:"} {
        # readers do not block the writer, nor the writer the readers
        $handle allrows {PRAGMA journal_mode = WAL}
      }
    }
    set conn [::tcldb::Connection new \
      handle $handle id [incr NextId] driver $Driver show_sql $ShowSql \
      immediate $Immediate]
    lappend Conns $conn
    dict set Busy $conn 0
    ${Log}::debug "connection [$conn id] created, pool size: [llength $Conns]"
    return $conn
  }

  # Acquire a free connection
  method acquire {} {
    foreach conn $Conns {
      if {![dict get $Busy $conn]} {
        dict set Busy $conn 1
        return $conn
      }
    }

    if {[llength $Conns] < $MaxSize} {
      set conn [my Create]
      dict set Busy $conn 1
      return $conn
    }

    return -code error -errorcode {TCLDB POOL EXHAUSTED} \
      "cannot acquire connection, all $MaxSize connections are busy"
  }

  # Give back a connection to the pool. A transaction left open is rolled back.
  method release {conn} {
    if {![dict exists $Busy $conn]} {
      return -code error -errorcode {TCLDB POOL} "connection $conn does not belong to this pool"
    }
    if {[$conn in_transaction]} {
      ${Log}::warn "connection [$conn id] released with open transaction, rolling back"
      catch {$conn rollback}
    }
    $conn reset_refcount
    dict set Busy $conn 0
  }

  # Close all connections
  method close {} {
    foreach conn $Conns {
      $conn close
      $conn destroy
    }
    set Conns {}
    set Busy [dict create]
  }
}
