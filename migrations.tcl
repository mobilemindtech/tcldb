# SQL migrations.
#
# Files are named `<number>_anything.sql` (e.g. 001.sql, 002_add_company.sql)
# and applied in numeric order. Each file runs in a transaction together with
# the record in `tcldb_migrations`, so a failing migration is not marked as
# applied (DDL is transactional on sqlite and postgres, not on mysql).
#
# A file may have a `-- down` line: what is before it is applied by `run`,
# what is after it undoes the migration (`rollback`).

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
      run_migration $version [ReadFile $fname] $ds
      lappend applied $version
    }
    return $applied
  }

  proc ReadFile {fname} {
    set fd [open $fname r]
    try {
      fconfigure $fd -encoding utf-8
      return [read $fd]
    } finally {
      close $fd
    }
  }

  # Split a migration at its `-- down` line (alone on its line, any case,
  # spaces allowed).
  #
  # @return {up down has_down}
  proc parts {contents} {
    if {[regexp -nocase -line -indices {^[ \t]*--[ \t]*down[ \t\r]*$} $contents m]} {
      lassign $m s e
      return [list [string range $contents 0 [expr {$s - 1}]] \
        [string range $contents [expr {$e + 1}] end] 1]
    }
    list $contents {} 0
  }

  # Apply a migration (only the part before `-- down`)
  proc run_migration {version contents {ds {}}} {
    variable log
    set ds [DS $ds]

    ${log}::info "run migration $version"

    set sqls [split_sql [lindex [parts $contents] 0]]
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

  # Undo the last applied migrations, in reverse order of version. Each one
  # runs its down part in a transaction together with the removal of its
  # record. Every migration to undo is checked first: a missing file or a
  # file without `-- down` is an error and nothing is undone.
  #
  # @param migrations_path directory with the .sql files
  # @param steps           number of migrations to undo (default 1)
  # @param ds              DataSource (default ::tcldb::ds)
  # @return list of undone versions
  proc rollback {migrations_path {steps 1} {ds {}}} {
    variable log
    if {![string is entier -strict $steps] || $steps < 0} {
      return -code error -errorcode {TCLDB ARGS} \
        "steps must be a non-negative integer, got \"$steps\""
    }
    set ds [DS $ds]
    create_table $ds

    # stored version text by version (old tables keep "001")
    set stored [dict create]
    foreach row [$ds raw_sql {SELECT version FROM tcldb_migrations}] {
      dict set stored [Version [lindex $row 0]] [lindex $row 0]
    }
    set versions [lrange [lsort -integer -decreasing [dict keys $stored]] 0 [expr {$steps - 1}]]
    set files [files $migrations_path]

    set todo {}
    foreach version $versions {
      if {![dict exists $files $version]} {
        return -code error -errorcode {TCLDB MIGRATION} \
          "cannot roll back migration $version: file not found"
      }
      set fname [dict get $files $version]
      lassign [parts [ReadFile $fname]] up down has_down
      if {!$has_down} {
        return -code error -errorcode {TCLDB MIGRATION} \
          "cannot roll back migration $version: [file tail $fname] has no \"-- down\" part"
      }
      lappend todo $version $down
    }

    set undone {}
    foreach {version down} $todo {
      ${log}::info "roll back migration $version"
      set sqls [split_sql $down]
      $ds run_tx [list ::tcldb::migrations::Undo $ds $version \
        [dict get $stored $version] $sqls]
      lappend undone $version
    }
    return $undone
  }

  proc Undo {ds version stored sqls conn} {
    variable log
    foreach sql $sqls {
      try {
        $ds exec $sql {} -transaction $conn
      } on error {err opts} {
        ${log}::error "rollback of migration $version failed on sql: $sql, error: $err"
        return -options $opts "rollback of migration $version failed: $err"
      }
    }
    $ds exec {DELETE FROM tcldb_migrations WHERE version = :version} \
      [dict create version $stored] -transaction $conn
  }

  # Migrations and their state, in version order. Applied versions whose
  # file is missing are included with file "".
  #
  # @return list of dicts {version n file path applied 0|1 down 0|1}
  proc status {migrations_path {ds {}}} {
    set ds [DS $ds]
    create_table $ds
    set done [list_migrations $ds]
    set files [files $migrations_path]
    set versions [lsort -integer -unique [concat [dict keys $files] $done]]
    lmap version $versions {
      if {[dict exists $files $version]} {
        set fname [dict get $files $version]
        set down [lindex [parts [ReadFile $fname]] 2]
      } else {
        set fname ""
        set down 0
      }
      dict create version $version file $fname \
        applied [expr {$version in $done}] down $down
    }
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
