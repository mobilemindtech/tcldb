# SQL migrations.
#
# Files are named `<number>_anything.sql` (e.g. 001.sql, 002_add_company.sql)
# and applied in numeric order. Each file runs in a transaction together with
# the record in `tcldb_migrations`, so a failing migration is not marked as
# applied (DDL is transactional on sqlite and postgres, not on mysql).

namespace eval ::tcldb::migrations {

  variable log [logger::init ::tcldb::migrations]

  variable table_create_sql {
    CREATE TABLE IF NOT EXISTS tcldb_migrations (
      version varchar(64) NOT NULL PRIMARY KEY
    )
  }

  proc DS {ds} {
    if {$ds ne ""} {
      return $ds
    }
    if {![info exists ::tcldb::ds] || $::tcldb::ds eq ""} {
      return -code error -errorcode {TCLDB DATASOURCE} "no datasource configured: set ::tcldb::ds"
    }
    return $::tcldb::ds
  }

  proc create_table {{ds {}}} {
    variable table_create_sql
    [DS $ds] exec [string trim $table_create_sql]
  }

  # Applied versions (as integers)
  proc list_migrations {{ds {}}} {
    set rows [[DS $ds] raw_sql {SELECT version FROM tcldb_migrations}]
    lmap row $rows { Version [lindex $row 0] }
  }

  # Normalize a version: "001" -> 1
  proc Version {v} {
    scan $v %d n
    return $n
  }

  # Migration files in a directory: dict version -> file, sorted by version
  proc files {migrations_path} {
    set data [dict create]
    foreach fname [glob -nocomplain -directory $migrations_path -types f *.sql] {
      if {![regexp {^([0-9]+)} [file tail $fname] -> num]} {
        return -code error -errorcode {TCLDB MIGRATION} \
          "invalid migration file name \"[file tail $fname]\", expected <number>_name.sql"
      }
      set version [Version $num]
      if {[dict exists $data $version]} {
        return -code error -errorcode {TCLDB MIGRATION} \
          "duplicated migration version $version: [file tail [dict get $data $version]], [file tail $fname]"
      }
      dict set data $version $fname
    }
    set sorted [dict create]
    foreach v [lsort -integer [dict keys $data]] {
      dict set sorted $v [dict get $data $v]
    }
    return $sorted
  }

  # Apply the pending migrations
  #
  # @param migrations_path directory with the .sql files
  # @param ds              DataSource (default ::tcldb::ds)
  # @return list of applied versions
  proc run {migrations_path {ds {}}} {
    variable log
    set ds [DS $ds]

    create_table $ds
    set done [list_migrations $ds]
    set applied {}

    dict for {version fname} [files $migrations_path] {
      if {$version in $done} {
        ${log}::debug "skip migration $version"
        continue
      }
      set fd [open $fname r]
      try {
        fconfigure $fd -encoding utf-8
        set contents [read $fd]
      } finally {
        close $fd
      }
      run_migration $version $contents $ds
      lappend applied $version
    }
    return $applied
  }

  proc run_migration {version contents {ds {}}} {
    variable log
    set ds [DS $ds]

    ${log}::info "run migration $version"

    set sqls [split_sql $contents]
    if {[llength $sqls] == 0} {
      ${log}::warn "no sqls found in migration $version"
    }

    $ds run_tx [list ::tcldb::migrations::Apply $ds $version $sqls]
  }

  proc Apply {ds version sqls conn} {
    variable log
    foreach sql $sqls {
      try {
        $ds exec $sql {} -transaction $conn
      } on error {err opts} {
        ${log}::error "migration $version failed on sql: $sql, error: $err"
        return -options $opts "migration $version failed: $err"
      }
    }
    $ds exec {INSERT INTO tcldb_migrations (version) VALUES (:version)} \
      [dict create version $version] -transaction $conn
  }

  # Split a SQL script into statements. Handles `--` and `/* */` comments
  # and `;` inside quoted strings/identifiers.
  proc split_sql {contents} {
    set sqls {}
    set cur ""
    set n [string length $contents]
    set i 0

    while {$i < $n} {
      set c [string index $contents $i]
      set c2 [string range $contents $i $i+1]

      if {$c2 eq "--"} {
        set e [string first \n $contents $i]
        if {$e < 0} { set e $n }
        set i $e
        continue
      }

      if {$c2 eq "/*"} {
        set e [string first */ $contents $i+2]
        set i [expr {$e < 0 ? $n : $e + 2}]
        append cur " "
        continue
      }

      if {$c eq "'" || $c eq "\""} {
        set j [expr {$i + 1}]
        while {$j < $n} {
          if {[string index $contents $j] eq $c} {
            # doubled quote is an escaped quote
            if {[string index $contents $j+1] eq $c} {
              incr j 2
              continue
            }
            break
          }
          incr j
        }
        append cur [string range $contents $i $j]
        set i [expr {$j + 1}]
        continue
      }

      if {$c eq ";"} {
        if {[string trim $cur] ne ""} {
          lappend sqls [string trim $cur]
        }
        set cur ""
        incr i
        continue
      }

      append cur $c
      incr i
    }

    if {[string trim $cur] ne ""} {
      lappend sqls [string trim $cur]
    }
    return $sqls
  }
}
