# SQL builder: translates logical field names into physical columns,
# resolves relations into LEFT JOINs and builds SELECT statements.

namespace eval ::tcldb::sqlbuilder {
  variable debug false
  variable log [logger::init ::tcldb::sql]

  # Build a SELECT and return only the SQL text. See `query`.
  proc build {table_name columns args} {
    dict get [query $table_name $columns {*}$args] sql
  }

  # Build a SELECT.
  #
  # Columns: dict field -> {column type ?key?}
  # <code>
  #   {id {id_ int key} name {name_ string}}
  # </code>
  #
  # Options:
  #   -where expr         condition using field names, `rel.field` paths and
  #                       `:param` / `?` placeholders
  #   -params dict        named parameters (returned in the result)
  #   -replacements list  values for `?` placeholders (become :_p1, :_p2...)
  #   -orderby {f ?asc|desc? ...}
  #   -groupby {f ...}
  #   -limit n  -offset n
  #   -count              SELECT COUNT(*)
  #   -cols {f ...}       select only these fields of the base table
  #   -alias X0           base table alias
  #   -join sql           raw join (repeatable)
  #   -native sql         raw condition AND-ed with where (repeatable)
  #   -exists {rel ?cond?}      EXISTS subquery on a relation (repeatable)
  #   -not_exists {rel ?cond?}  NOT EXISTS subquery on a relation (repeatable)
  #   -list {name ...}    params holding lists, expanded in `IN (:name)`
  #   -fetch {rel rel.sub}  select the columns of related tables (eager load)
  #   -extra {sql ...}    raw select expressions added after the columns
  #                       (not in the layout; give each one an alias)
  #   -relations dict     static relation specs (see Relation below)
  #   -resolver cmd       command prefix called with a relation path (list),
  #                       returns a relation spec or "" when not a relation
  #   -dialect sqlite3|mysql|postgres
  #
  # Relation spec: dict with keys
  #   table     related table
  #   columns   related columns (same format as columns)
  #   local     column on the parent side of the join
  #   remote    column on the related side of the join
  #   relations nested relation specs (only for -relations)
  #   resolver  resolver for the relations of the related table (optional)
  #
  # @return dict {sql params layout}, layout is a list of
  #         {path fields} for each group of selected columns (base path is "")
  proc query {table_name columns args} {
    variable debug
    variable log

    lassign [::tcldb::util::parse $args 0 {
      -where {} -params {} -replacements {} -orderby {} -groupby {}
      -limit -1 -offset -1 -cols {} -alias X0 -fetch {}
      -relations {} -resolver {} -dialect sqlite3 -list {} -prefix X -extra {}
    } {-count -one} {-join -native -exists -not_exists}] _ opts

    if {$debug} {
      ${log}::debug "ARGS: $args"
    }

    set alias [::tcldb::util::ident [dict get $opts -alias] alias 0]
    ::tcldb::util::ident $table_name table

    set ctx [dict create \
      alias $alias \
      columns $columns \
      relations [dict get $opts -relations] \
      resolver [dict get $opts -resolver] \
      joins {} \
      prefix [dict get $opts -prefix] \
      next 1 \
      sub 0]

    # where
    set pn 0
    set where [TranslateExpr ctx [dict get $opts -where] pn]
    set params [dict get $opts -params]
    set replacements [dict get $opts -replacements]
    if {[llength $replacements] != $pn} {
      return -code error -errorcode {TCLDB ARGS} \
        "expected $pn replacement(s) for ? placeholders, got [llength $replacements]"
    }
    set i 0
    foreach r $replacements {
      dict set params _p[incr i] $r
    }

    set conds {}
    if {[string trim $where] ne ""} { lappend conds [string trim $where] }
    foreach native [dict get $opts -native] {
      lappend conds [string trim $native]
    }
    foreach {opt negate} {-exists 0 -not_exists 1} {
      foreach item [dict get $opts $opt] {
        lappend conds [ExistsCond ctx $item $negate $params [dict get $opts -dialect]]
      }
    }
    set where_sql ""
    if {[llength $conds] == 1} {
      set where_sql " WHERE [lindex $conds 0]"
    } elseif {[llength $conds] > 1} {
      set where_sql " WHERE ([join $conds {) AND (}])"
    }

    # group by / order by
    set group_by ""
    set groupby [string map {, " "} [dict get $opts -groupby]]
    if {[llength $groupby] > 0} {
      set parts [lmap f $groupby { ColOrRaw ctx $f }]
      set group_by " GROUP BY [join $parts {, }]"
    }

    set order_by ""
    set orderby [string map {, " "} [dict get $opts -orderby]]
    if {[llength $orderby] > 0} {
      set parts {}
      set n [llength $orderby]
      for {set i 0} {$i < $n} {incr i} {
        set col [ColOrRaw ctx [lindex $orderby $i]]
        set dir ASC
        set next [string toupper [lindex $orderby $i+1]]
        if {$next in {ASC DESC}} {
          set dir $next
          incr i
        }
        lappend parts "$col $dir"
      }
      set order_by " ORDER BY [join $parts {, }]"
    }

    # select list
    set layout {}
    if {[dict get $opts -count]} {
      set select "COUNT(*)"
    } elseif {[dict get $opts -one]} {
      set select "1"
    } else {
      set select {}
      set fields [dict get $opts -cols]
      if {[llength $fields] == 0} {
        set fields [dict keys $columns]
      }
      foreach f $fields {
        if {![dict exists $columns $f]} {
          return -code error -errorcode {TCLDB FIELD} "unknown field \"$f\" in -cols"
        }
        lappend select "$alias.[lindex [dict get $columns $f] 0]"
      }
      lappend layout [list {} $fields]

      foreach path [ExpandFetch [dict get $opts -fetch]] {
        lassign [Resolve ctx $path] ralias spec
        if {$spec eq ""} {
          return -code error -errorcode {TCLDB RELATION} "unknown relation \"[join $path .]\""
        }
        set rcols [dict get $spec columns]
        foreach {f def} $rcols {
          lappend select "$ralias.[lindex $def 0]"
        }
        lappend layout [list [join $path .] [dict keys $rcols]]
      }
      # drivers like tdbc::sqlite3 merge result columns with the same
      # name, so with joined columns every column gets a unique alias
      if {[llength $layout] > 1} {
        set select [lmap c $select { string cat $c " AS " [string map {. _} $c] }]
      }
      lappend select {*}[dict get $opts -extra]
      set select [join $select {, }]
    }

    # joins
    set joins_sql ""
    foreach {path join} [dict get $ctx joins] {
      append joins_sql " [dict get $join sql]"
    }
    foreach raw [dict get $opts -join] {
      append joins_sql " [string trim $raw]"
    }

    set sql "SELECT $select FROM $table_name $alias$joins_sql$where_sql$group_by$order_by"
    append sql [limit_offset [dict get $opts -limit] [dict get $opts -offset] [dict get $opts -dialect]]

    lassign [expand_lists $sql $params [dict get $opts -list] [dict get $opts -dialect]] sql params

    if {$debug} {
      ${log}::debug "SQL: $sql"
    }

    dict create sql $sql params $params layout $layout
  }

  # LIMIT/OFFSET clause. Negative values mean "not set". OFFSET without LIMIT
  # is not valid on sqlite and mysql, so a "no limit" value is used there.
  proc limit_offset {limit offset {dialect sqlite3}} {
    ::tcldb::util::int $limit limit
    ::tcldb::util::int $offset offset
    set sql ""
    if {$limit > -1} {
      append sql " LIMIT $limit"
    } elseif {$offset > -1} {
      switch -- $dialect {
        sqlite3 - sqlite { append sql " LIMIT -1" }
        mysql            { append sql " LIMIT 18446744073709551615" }
      }
    }
    if {$offset > -1} {
      append sql " OFFSET $offset"
    }
    return $sql
  }

  # Fetch paths including all prefixes: {a.b} -> {a} {a b}
  proc ExpandFetch {fetch} {
    set result {}
    foreach p [string map {, " "} $fetch] {
      set parts [split $p .]
      for {set i 0} {$i < [llength $parts]} {incr i} {
        set prefix [lrange $parts 0 $i]
        if {$prefix ni $result} {
          lappend result $prefix
        }
      }
    }
    return $result
  }

  # Find a relation spec for a path (list of relation names)
  proc Lookup {ctxVar path} {
    upvar 1 $ctxVar ctx
    set resolver [dict get $ctx resolver]
    if {$resolver ne ""} {
      return [{*}$resolver $path]
    }
    set rels [dict get $ctx relations]
    set spec ""
    foreach name $path {
      if {![dict exists $rels $name]} {
        return ""
      }
      set spec [dict get $rels $name]
      set rels [expr {[dict exists $spec relations] ? [dict get $spec relations] : {}}]
    }
    return $spec
  }

  # Resolve a relation path, adding the LEFT JOIN for it (and its parents).
  #
  # @return {alias spec} or {"" ""} if the first element is not a relation
  proc Resolve {ctxVar path} {
    upvar 1 $ctxVar ctx

    if {[dict exists $ctx joins $path]} {
      set j [dict get $ctx joins $path]
      return [list [dict get $j alias] [dict get $j spec]]
    }

    set spec [Lookup ctx $path]
    if {$spec eq ""} {
      if {[llength $path] > 1} {
        return -code error -errorcode {TCLDB RELATION} "unknown relation \"[join $path .]\""
      }
      return [list {} {}]
    }

    if {[llength $path] > 1} {
      lassign [Resolve ctx [lrange $path 0 end-1]] parent_alias
    } else {
      set parent_alias [dict get $ctx alias]
    }

    set table [::tcldb::util::ident [dict get $spec table] table]
    set local [::tcldb::util::ident [dict get $spec local] column 0]
    set remote [::tcldb::util::ident [dict get $spec remote] column 0]

    set n [dict get $ctx next]
    dict set ctx next [expr {$n + 1}]
    set alias [dict get $ctx prefix]$n

    dict set ctx joins $path [dict create \
      alias $alias \
      spec $spec \
      sql "LEFT JOIN $table $alias ON $alias.$remote = $parent_alias.$local"]

    list $alias $spec
  }

  # Translate a field token (`name` or `rel.sub.name`) to `alias.column`.
  # Returns "" when the token is not a known field.
  proc Col {ctxVar token} {
    upvar 1 $ctxVar ctx
    set parts [split $token .]

    if {[llength $parts] == 1} {
      set columns [dict get $ctx columns]
      if {[dict exists $columns $token]} {
        return "[dict get $ctx alias].[lindex [dict get $columns $token] 0]"
      }
      return ""
    }

    set path [lrange $parts 0 end-1]
    set field [lindex $parts end]
    lassign [Resolve ctx $path] alias spec
    if {$spec eq ""} {
      return ""
    }
    set rcols [dict get $spec columns]
    if {![dict exists $rcols $field]} {
      return -code error -errorcode {TCLDB FIELD} \
        "unknown field \"$field\" in relation \"[join $path .]\""
    }
    return "$alias.[lindex [dict get $rcols $field] 0]"
  }

  # Field to column, or a validated raw identifier
  proc ColOrRaw {ctxVar token} {
    upvar 1 $ctxVar ctx
    set col [Col ctx $token]
    if {$col ne ""} {
      return $col
    }
    ::tcldb::util::ident $token column
  }

  # Translate field names inside an SQL expression. String literals,
  # quoted identifiers, named params and function names are kept as is.
  # `?` placeholders are converted to :_p1, :_p2...
  proc TranslateExpr {ctxVar expr pnVar} {
    upvar 1 $ctxVar ctx $pnVar pn
    set out ""
    set i 0
    set n [string length $expr]

    while {$i < $n} {
      if {[regexp -start $i -indices {\A'(?:[^']|'')*'} $expr m]
          || [regexp -start $i -indices {\A"[^"]*"} $expr m]
          || [regexp -start $i -indices {\A::?[A-Za-z_][A-Za-z0-9_]*} $expr m]
          || [regexp -start $i -indices {\A[0-9]+(?:\.[0-9]+)?} $expr m]} {
        append out [string range $expr {*}$m]
        set i [expr {[lindex $m 1] + 1}]
        continue
      }

      # subqueries are kept as written (native SQL)
      if {[regexp -nocase -start $i {\A\(\s*(select|with)\M} $expr]} {
        set e [MatchParen $expr $i]
        append out [string range $expr $i $e]
        set i [expr {$e + 1}]
        continue
      }

      if {[string index $expr $i] eq "?"} {
        append out ":_p[incr pn]"
        incr i
        continue
      }

      if {[regexp -start $i -indices {\A[A-Za-z_][A-Za-z0-9_$]*(?:\.[A-Za-z_][A-Za-z0-9_$]*)*} $expr m]} {
        set token [string range $expr {*}$m]
        set i [expr {[lindex $m 1] + 1}]
        # function call: keep as is
        if {[regexp -start $i {\A\s*\(} $expr]} {
          append out $token
          continue
        }
        set col [Col ctx $token]
        append out [expr {$col eq "" ? $token : $col}]
        continue
      }

      append out [string index $expr $i]
      incr i
    }

    return $out
  }
}

namespace eval ::tcldb::sqlbuilder {

  # Index of the parenthesis closing the one at index i (quotes aware)
  proc MatchParen {expr i} {
    set depth 0
    set n [string length $expr]
    for {set j $i} {$j < $n} {incr j} {
      set c [string index $expr $j]
      if {$c eq "'" || $c eq "\""} {
        set k [expr {$j + 1}]
        while {$k < $n} {
          if {[string index $expr $k] eq $c} {
            if {[string index $expr $k+1] eq $c} { incr k 2; continue }
            break
          }
          incr k
        }
        set j $k
        continue
      }
      if {$c eq "("} {
        incr depth
      } elseif {$c eq ")"} {
        incr depth -1
        if {$depth == 0} {
          return $j
        }
      }
    }
    return -code error -errorcode {TCLDB ARGS} "unbalanced parenthesis in \"$expr\""
  }

  # EXISTS / NOT EXISTS subquery on a relation.
  #
  # @param item {relation ?condition?}, the condition uses the fields (and
  #             relations) of the related model
  proc ExistsCond {ctxVar item negate params dialect} {
    upvar 1 $ctxVar ctx
    if {[llength $item] < 1 || [llength $item] > 2} {
      return -code error -errorcode {TCLDB ARGS} \
        "invalid exists \"$item\", expected {relation ?condition?}"
    }
    lassign $item name cond
    if {[string first . $name] >= 0} {
      return -code error -errorcode {TCLDB ARGS} \
        "exists accepts a direct relation, got \"$name\" (use the condition for nested relations)"
    }
    set spec [Lookup ctx [list $name]]
    if {$spec eq ""} {
      return -code error -errorcode {TCLDB RELATION} "unknown relation \"$name\""
    }

    set k [dict get $ctx sub]
    dict set ctx sub [incr k]
    set salias "[dict get $ctx alias]E$k"
    set local [::tcldb::util::ident [dict get $spec local] column 0]
    set remote [::tcldb::util::ident [dict get $spec remote] column 0]

    set extra {}
    if {[dict exists $spec resolver]} {
      lappend extra -resolver [dict get $spec resolver]
    } elseif {[dict exists $spec relations]} {
      lappend extra -relations [dict get $spec relations]
    }

    set sub [query [dict get $spec table] [dict get $spec columns] {*}$extra \
      -one -alias $salias -prefix ${salias}_ -where $cond -params $params \
      -native "$salias.$remote = [dict get $ctx alias].$local" -dialect $dialect]

    return "[expr {$negate ? {NOT EXISTS} : {EXISTS}}] ([dict get $sub sql])"
  }

  # Expand list parameters: `IN (:ids)` with ids {1 2 3} becomes
  # `IN (:ids__1, :ids__2, :ids__3)`. An empty list becomes an empty
  # subquery, so `IN` is false and `NOT IN` is true.
  #
  # @return {sql params}
  proc expand_lists {sql params names {dialect sqlite3}} {
    if {[llength $names] == 0} {
      return [list $sql $params]
    }
    foreach name $names {
      ::tcldb::util::ident $name "list parameter" 0
      if {![dict exists $params $name]} {
        return -code error -errorcode {TCLDB ARGS} "list parameter \"$name\" not found in params"
      }
    }

    switch -- $dialect {
      mysql   { set empty "SELECT NULL FROM DUAL WHERE 1 = 0" }
      default { set empty "SELECT NULL WHERE 1 = 0" }
    }

    set out ""
    set i 0
    set n [string length $sql]
    while {$i < $n} {
      if {[regexp -start $i -indices {\A'(?:[^']|'')*'} $sql m]
          || [regexp -start $i -indices {\A"[^"]*"} $sql m]
          || [regexp -start $i -indices {\A::[A-Za-z_][A-Za-z0-9_]*} $sql m]} {
        append out [string range $sql {*}$m]
        set i [expr {[lindex $m 1] + 1}]
        continue
      }
      if {[regexp -start $i -indices {\A:([A-Za-z_][A-Za-z0-9_]*)} $sql m g]} {
        set name [string range $sql {*}$g]
        if {$name in $names} {
          set values [dict get $params $name]
          if {[llength $values] == 0} {
            append out $empty
          } else {
            set j 0
            append out [join [lmap v $values { string cat ":${name}__" [incr j] }] {, }]
          }
        } else {
          append out [string range $sql {*}$m]
        }
        set i [expr {[lindex $m 1] + 1}]
        continue
      }
      append out [string index $sql $i]
      incr i
    }

    foreach name $names {
      set values [dict get $params $name]
      dict unset params $name
      set j 0
      foreach v $values {
        dict set params ${name}__[incr j] $v
      }
    }
    list $out $params
  }
}
