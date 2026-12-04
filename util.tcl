# Internal helpers shared by the tcldb modules.

namespace eval ::tcldb::util {

  # Validate a SQL identifier (table, column, alias). Identifiers are
  # interpolated into SQL text, so anything else is rejected to avoid
  # SQL injection.
  #
  # @param name   identifier to validate
  # @param what   description used in the error message
  # @param dotted allow a qualified name like `alias.column`
  # @return the identifier
  proc ident {name {what identifier} {dotted 1}} {
    if {$dotted} {
      set re {^[A-Za-z_][A-Za-z0-9_$]*(\.[A-Za-z_][A-Za-z0-9_$]*)?$}
    } else {
      set re {^[A-Za-z_][A-Za-z0-9_$]*$}
    }
    if {![regexp $re $name]} {
      return -code error -errorcode {TCLDB IDENT} "invalid $what: \"$name\""
    }
    return $name
  }

  # Validate an integer option (limit/offset)
  proc int {value what} {
    if {![string is entier -strict $value]} {
      return -code error -errorcode {TCLDB ARGS} "$what must be an integer, got \"$value\""
    }
    return $value
  }

  # Split an argument list into leading positional arguments and options.
  #
  # Positional arguments are taken from the start of the list (at most
  # `npos`) until a known option is found. Options are `-name value` pairs,
  # flags are `-name` without value, multi options may be repeated and
  # accumulate their values in a list.
  #
  # @param arglist  the arguments
  # @param npos     max number of positional arguments
  # @param defaults dict option -> default value
  # @param flags    list of flag options (value 0/1)
  # @param multi    list of repeatable options (default {})
  # @return list {positionals options}
  proc parse {arglist npos defaults {flags {}} {multi {}}} {
    set known [concat [dict keys $defaults] $flags $multi]
    set pos {}
    set i 0
    set n [llength $arglist]

    while {$i < $n && [llength $pos] < $npos} {
      set a [lindex $arglist $i]
      # anything that looks like an option ends the positional arguments
      if {$a in $known || [regexp {^-[A-Za-z]} $a]} { break }
      lappend pos $a
      incr i
    }

    set opts $defaults
    foreach f $flags { dict set opts $f 0 }
    foreach m $multi { dict set opts $m {} }

    while {$i < $n} {
      set a [lindex $arglist $i]
      if {$a in $flags} {
        dict set opts $a 1
        incr i
        continue
      }
      if {$a ni $known} {
        return -code error -errorcode {TCLDB ARGS} \
          "unknown option \"$a\", expected one of: [join [lsort $known] {, }]"
      }
      if {$i + 1 >= $n} {
        return -code error -errorcode {TCLDB ARGS} "option \"$a\" requires a value"
      }
      if {$a in $multi} {
        dict lappend opts $a [lindex $arglist $i+1]
      } else {
        dict set opts $a [lindex $arglist $i+1]
      }
      incr i 2
    }

    list $pos $opts
  }

  # Validate a configuration dict (keys without dash) against defaults
  proc config {cfg defaults what} {
    if {[llength $cfg] % 2 != 0} {
      return -code error -errorcode {TCLDB ARGS} "$what: expected key/value pairs, got \"$cfg\""
    }
    set result $defaults
    dict for {k v} $cfg {
      if {![dict exists $defaults $k]} {
        return -code error -errorcode {TCLDB ARGS} \
          "$what: unknown option \"$k\", expected one of: [join [lsort [dict keys $defaults]] {, }]"
      }
      dict set result $k $v
    }
    return $result
  }
}
