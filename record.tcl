# Active-record style models.
#
# <code>
# oo::class create Company {
#   DBRecord {
#     table_name company
#     fields {
#       id   {{id_ int key} {json ID int}}
#       name {{name_ string} {json NAME string}}
#     }
#   }
# }
#
# oo::class create Person {
#   DBRecord {
#     table_name person
#     fields {
#       id         {{id_ int key} {json ID int}}
#       name       {{name_ string} {json NAME string}}
#       company_id {{company_id_ int}}
#     }
#     belongs_to {
#       company {class Company fk company_id}
#     }
#   }
# }
#
# set p [Person new name Ricardo]
# $p save
# Person find_all {company.name = :n} {n Acme} -fetch company -orderby {name}
# [$p related company] prop name
# </code>
#
# Relations (single entity only):
#   belongs_to name {class Cls fk local_field}   fk lives in this model
#   has_one    name {class Cls fk remote_field}  fk lives in the related model
#
# Relations can be used in conditions and ordering (`company.name`), which
# adds a LEFT JOIN, eager loaded with `-fetch {company company.country}` (a
# single query) or lazily loaded with `$obj related company`.

namespace eval ::tcldb::record {

  variable log [logger::init ::tcldb::record]
  variable Models [dict create]

  namespace export DBRecord DBModel

  # Options accepted by the query methods (find, find_all, count, exists, get)
  variable QueryOpts {
    -where {} -params {} -replacements {} -orderby {} -groupby {}
    -limit -1 -offset -1 -cols {} -fetch {} -list {} -transaction {}
  }
  variable QueryMulti {-join -native -exists -not_exists}

  # Configure a class as a model. Must be called inside the class definition.
  #
  # The configuration is validated here and stored in the class (method
  # tcldb_model_config); the Domain is created on first use. This works on
  # Tcl 8.6, where a definition script cannot get the name of its class.
  proc DBRecord {cfg} {
    set cfg [::tcldb::util::config $cfg {
      table_name {} fields {} belongs_to {} has_one {} datasource {}
    } DBRecord]

    # validate now, so a bad definition fails when the class is created
    set probe [::tcldb::record::Domain new DBRecord $cfg]
    $probe destroy

    uplevel 1 {superclass ::tcldb::record::DBModel}

    # static methods
    foreach action {get find_by_key find find_all count exists insert_many} {
      uplevel 1 [list self method $action {args} \
        "::tcldb::record::Dispatch \[self\] $action {*}\$args"]
    }
    foreach action {with_transaction with_new_transaction} {
      uplevel 1 [list self method $action {args} \
        "::tcldb::record::WithTx \[self\] $action \[expr {\[info level\] - 1}\] {*}\$args"]
    }
    uplevel 1 [list self method domain {} "::tcldb::record::Lookup \[self\]"]
    uplevel 1 [list self method tcldb_model_config {} [list return $cfg]]
    return
  }

  # Domain object of a class (or of its closest model superclass).
  # Domains are created on first use and rebuilt when the class is
  # redefined with another configuration.
  proc Lookup {cls} {
    variable Models
    set queue [list $cls]
    while {[llength $queue] > 0} {
      set queue [lassign $queue c]
      if {![info object isa class $c]} {
        continue
      }
      if {"tcldb_model_config" in [info object methods $c]} {
        set cfg [$c tcldb_model_config]
        if {[dict exists $Models $c]} {
          lassign [dict get $Models $c] domain dcfg
          if {$dcfg eq $cfg} {
            return $domain
          }
          catch {$domain destroy}
        }
        set domain [::tcldb::record::Domain new $c $cfg]
        dict set Models $c [list $domain $cfg]
        return $domain
      }
      lappend queue {*}[info class superclasses $c]
    }
    return -code error -errorcode {TCLDB MODEL} "class $cls is not a DBRecord model"
  }

  proc Dispatch {cls action args} {
    [Lookup $cls] $action $cls {*}$args
  }

  proc WithTx {cls action level args} {
    set domain [Lookup $cls]
    lassign [::tcldb::util::parse $args 2 {-transaction {}}] pos opts
    switch -- [llength $pos] {
      1 { set varname {}; set body [lindex $pos 0] }
      2 { lassign $pos varname body }
      default {
        return -code error -errorcode {TCLDB ARGS} \
          "wrong # args: should be \"$cls $action ?varname? body ?-transaction conn?\""
      }
    }
    if {$action eq "with_new_transaction"} {
      dict set opts -new 1
    }
    [$domain ds] run_tx [list ::tcldb::db::EvalIn $level $varname $body] {*}$opts
  }
}

# ----------------------------------------------------------------------- DBModel

if {![info object isa class ::tcldb::record::DBModel]} {
  oo::class create ::tcldb::record::DBModel {
    superclass ::tools::props::Props
  }
}

oo::define ::tcldb::record::DBModel {
  variable Related

  # Person new ?field value ...?
  constructor {args} {
    set Related [dict create]
    next {*}[dict keys [[my domain] fields]]
    if {[llength $args] > 0} {
      my props {*}$args
    }
  }

  method domain {} {
    ::tcldb::record::Lookup [info object class [self]]
  }

  method get_table_name {} { [my domain] table }
  method get_fields {} { [my domain] fields }

  # Insert (key empty) or update (key set) the entity
  method save {args} { [my domain] save [self] {*}$args }
  method update {args} { [my domain] update [self] {*}$args }
  method delete {args} { [my domain] delete [self] {*}$args }

  method to_json {} { [my domain] to_json [self] }
  method to_json_data {} { dict get [my to_json] data }
  method to_json_tpl {} { dict get [my to_json] tpl }
  method to_json_string {} { [my domain] to_json_string [self] }

  # Get a related entity, loading it when needed
  #
  # <code>
  # $person related company           ;# cached or lazy loaded
  # $person related company -reload   ;# always load
  # $person related company $company  ;# set (also sets the fk field)
  # </code>
  #
  # @return the entity or "" when there is none
  method related {name args} {
    set domain [my domain]
    $domain relation $name ;# validate

    if {[llength $args] == 1 && [lindex $args 0] ne "-reload"} {
      set obj [lindex $args 0]
      $domain link [self] $name $obj
      dict set Related $name $obj
      return $obj
    }
    if {[llength $args] > 1} {
      return -code error -errorcode {TCLDB ARGS} \
        "wrong # args: should be \"related name ?-reload|entity?\""
    }

    if {[lindex $args 0] ne "-reload" && [dict exists $Related $name]} {
      return [dict get $Related $name]
    }

    set obj [$domain load_related [self] $name]
    dict set Related $name $obj
    return $obj
  }

  # true if the related entity is loaded
  method is_loaded {name} {
    dict exists $Related $name
  }

  # Store a loaded related entity (used by eager loading)
  method cache_related {name obj} {
    dict set Related $name $obj
  }

  # Forget loaded related entities
  method clear_related {} {
    set Related [dict create]
  }
}

# ----------------------------------------------------------------------- Domain

if {![info object isa class ::tcldb::record::Domain]} {
  oo::class create ::tcldb::record::Domain
}

# Model metadata and persistence logic, one instance per model class.
oo::define ::tcldb::record::Domain {
  variable Cls Table Fields Columns Key Relations Datasource

  constructor {cls cfg} {
    set Cls $cls
    set Table [::tcldb::util::ident [dict get $cfg table_name] "table_name of $cls"]
    set Datasource [dict get $cfg datasource]
    set Fields [dict create]
    set Columns [dict create]
    set Key {}

    dict for {field defs} [dict get $cfg fields] {
      ::tcldb::util::ident $field "field name of $cls" 0
      set coldef [lindex $defs 0]
      set jsondef [lindex $defs 1]
      ::tcldb::util::ident [lindex $coldef 0] "column of $cls.$field" 0
      if {$jsondef ne "" && [lindex $jsondef 0] ne "json"} {
        return -code error -errorcode {TCLDB MODEL} \
          "invalid json definition for $cls.$field: \"$jsondef\", expected {json NAME type}"
      }
      dict set Fields $field [list $coldef $jsondef]
      dict set Columns $field $coldef
      if {"key" in [lrange $coldef 1 end]} {
        if {$Key ne ""} {
          return -code error -errorcode {TCLDB MODEL} "$cls has more than one key field"
        }
        set Key $field
      }
    }

    if {[dict size $Fields] == 0} {
      return -code error -errorcode {TCLDB MODEL} "$cls has no fields"
    }

    set Relations [dict create]
    foreach kind {belongs_to has_one} {
      dict for {name rdef} [dict get $cfg $kind] {
        ::tcldb::util::ident $name "relation name of $cls" 0
        if {[dict exists $Fields $name] || [dict exists $Relations $name]} {
          return -code error -errorcode {TCLDB MODEL} "$cls: duplicated name \"$name\""
        }
        set rdef [::tcldb::util::config $rdef {class {} fk {}} "$cls relation $name"]
        if {[dict get $rdef class] eq "" || [dict get $rdef fk] eq ""} {
          return -code error -errorcode {TCLDB MODEL} \
            "$cls relation $name: class and fk are required"
        }
        if {$kind eq "belongs_to" && ![dict exists $Fields [dict get $rdef fk]]} {
          return -code error -errorcode {TCLDB MODEL} \
            "$cls relation $name: fk \"[dict get $rdef fk]\" is not a field of $cls"
        }
        if {$kind eq "has_one" && $Key eq ""} {
          return -code error -errorcode {TCLDB MODEL} \
            "$cls relation $name: has_one requires a key field"
        }
        dict set rdef kind $kind
        dict set Relations $name $rdef
      }
    }
  }

  method cls {} { return $Cls }
  method table {} { return $Table }
  method fields {} { return $Fields }
  method columns {} { return $Columns }
  method key {} { return $Key }
  method relations {} { return $Relations }

  method column {field} {
    lindex [dict get $Columns $field] 0
  }

  method ds {} {
    if {$Datasource ne ""} {
      return $Datasource
    }
    if {![info exists ::tcldb::ds] || $::tcldb::ds eq ""} {
      return -code error -errorcode {TCLDB DATASOURCE} \
        "no datasource configured: set ::tcldb::ds or use the datasource option of DBRecord"
    }
    return $::tcldb::ds
  }

  method require_key {} {
    if {$Key eq ""} {
      return -code error -errorcode {TCLDB MODEL} "$Cls has no key field"
    }
  }

  # ----------------------------------------------------------------- relations

  method relation {name} {
    if {![dict exists $Relations $name]} {
      return -code error -errorcode {TCLDB RELATION} "$Cls has no relation \"$name\""
    }
    dict get $Relations $name
  }

  # Domain of the related class. Class names are resolved relative to the
  # namespace of the model class.
  method related_domain {name} {
    set cname [dict get [my relation $name] class]
    set candidates [list $cname]
    if {![string match ::* $cname]} {
      set candidates [list [namespace qualifiers $Cls]::$cname ::$cname]
    }
    foreach c $candidates {
      if {[info object isa class $c]} {
        return [::tcldb::record::Lookup $c]
      }
    }
    return -code error -errorcode {TCLDB RELATION} \
      "$Cls relation $name: class \"$cname\" not found"
  }

  # Relation spec for the sql builder (see ::tcldb::sqlbuilder::query)
  method relation_spec {name} {
    set rel [my relation $name]
    set target [my related_domain $name]
    set fk [dict get $rel fk]

    if {[dict get $rel kind] eq "belongs_to"} {
      $target require_key
      set local [my column $fk]
      set remote [$target column [$target key]]
    } else {
      if {![dict exists [$target columns] $fk]} {
        return -code error -errorcode {TCLDB RELATION} \
          "$Cls relation $name: fk \"$fk\" is not a field of [$target cls]"
      }
      set local [my column $Key]
      set remote [$target column $fk]
    }

    dict create \
      table [$target table] \
      columns [$target columns] \
      local $local \
      remote $remote \
      domain $target \
      resolver [list $target resolve]
  }

  # Resolver used by the sql builder: path is a list of relation names
  method resolve {path} {
    set domain [self]
    set spec ""
    foreach name $path {
      if {![dict exists [$domain relations] $name]} {
        return ""
      }
      set spec [$domain relation_spec $name]
      set domain [dict get $spec domain]
    }
    return $spec
  }

  # Set a related entity: update the fk accordingly
  method link {entity name obj} {
    set rel [my relation $name]
    set fk [dict get $rel fk]
    set target [my related_domain $name]

    if {$obj ne "" && ![info object isa typeof $obj [$target cls]]} {
      return -code error -errorcode {TCLDB RELATION} \
        "$Cls relation $name expects an instance of [$target cls], got \"$obj\""
    }

    if {[dict get $rel kind] eq "belongs_to"} {
      if {$obj eq ""} {
        $entity prop $fk {}
      } else {
        $entity prop $fk [$obj prop [$target key]]
      }
    } elseif {$obj ne ""} {
      $obj prop $fk [$entity prop $Key]
    }
  }

  # Load a related entity from the database
  method load_related {entity name} {
    set rel [my relation $name]
    set fk [dict get $rel fk]
    set target [my related_domain $name]
    set tcls [$target cls]

    if {[dict get $rel kind] eq "belongs_to"} {
      set id [$entity prop $fk]
      if {$id eq ""} {
        return ""
      }
      return [$target get $tcls $id]
    }

    set id [$entity prop $Key]
    if {$id eq ""} {
      return ""
    }
    return [$target find $tcls "$fk = :_fk" [dict create _fk $id]]
  }

  # ------------------------------------------------------------------ mapping

  method Values {entity {all 0}} {
    set vals [dict create]
    foreach field [dict keys $Columns] {
      if {$all || [$entity present $field]} {
        dict set vals [my column $field] [$entity prop $field]
      }
    }
    return $vals
  }

  # Create an entity from a slice of row values
  method new_entity {fields values} {
    set entity [$Cls new]
    foreach field $fields value $values {
      $entity prop $field $value
    }
    return $entity
  }

  method RowToEntity {row layout} {
    set i 0
    set root ""
    set objs [dict create]
    foreach item $layout {
      lassign $item path fields
      set n [llength $fields]
      set values [lrange $row $i [expr {$i + $n - 1}]]
      incr i $n

      if {$path eq ""} {
        set root [my new_entity $fields $values]
        dict set objs {} $root
        continue
      }

      set parts [split $path .]
      set parent [dict get $objs [join [lrange $parts 0 end-1] .]]
      set name [lindex $parts end]
      set obj ""

      if {$parent ne ""} {
        set target [[$parent domain] related_domain $name]
        set tkey [$target key]
        if {$tkey ne ""} {
          set empty [expr {[lindex $values [lsearch -exact $fields $tkey]] eq ""}]
        } else {
          set empty [expr {[string trim [join $values ""]] eq ""}]
        }
        if {!$empty} {
          set obj [$target new_entity $fields $values]
        }
        $parent cache_related $name $obj
      }
      dict set objs $path $obj
    }
    return $root
  }

  # ------------------------------------------------------------------ queries

  # Parse `?where? ?params? ?options?` and build the query
  method BuildQuery {arglist extra} {
    lassign [::tcldb::util::parse $arglist 2 \
      $::tcldb::record::QueryOpts {} $::tcldb::record::QueryMulti] pos opts

    if {[llength $pos] > 0} {
      if {[dict get $opts -where] ne ""} {
        return -code error -errorcode {TCLDB ARGS} "where given twice"
      }
      dict set opts -where [lindex $pos 0]
    }
    if {[llength $pos] > 1} {
      dict set opts -params [dict merge [dict get $opts -params] [lindex $pos 1]]
    }

    set txopts [list -transaction [dict get $opts -transaction]]
    dict unset opts -transaction

    set bargs {}
    dict for {k v} $opts {
      if {$k in $::tcldb::record::QueryMulti} {
        foreach item $v { lappend bargs $k $item }
      } else {
        lappend bargs $k $v
      }
    }

    set ds [my ds]
    set q [::tcldb::sqlbuilder::query $Table $Columns {*}$bargs {*}$extra \
      -resolver [list [self] resolve] -dialect [$ds driver]]
    list $ds $q $txopts
  }

  method find_all {cls args} {
    lassign [my BuildQuery $args {}] ds q txopts
    set rows [$ds raw_sql [dict get $q sql] [dict get $q params] {*}$txopts]
    set layout [dict get $q layout]
    lmap row $rows { my RowToEntity $row $layout }
  }

  method find {cls args} {
    lassign [my BuildQuery $args {-limit 1}] ds q txopts
    set row [$ds raw_sql_first [dict get $q sql] [dict get $q params] {*}$txopts]
    if {[llength $row] == 0} {
      return ""
    }
    my RowToEntity $row [dict get $q layout]
  }

  method count {cls args} {
    lassign [my BuildQuery $args {-count}] ds q txopts
    set row [$ds raw_sql_first [dict get $q sql] [dict get $q params] {*}$txopts]
    if {[llength $row] == 0} {
      return 0
    }
    lindex $row 0
  }

  method exists {cls args} {
    expr {[my count $cls {*}$args] > 0}
  }

  # Find by key: Person get 1 ?-fetch {...}? ?-transaction conn?
  method get {cls id args} {
    my require_key
    my find $cls "$Key = :_key" [dict create _key $id] {*}$args
  }

  method find_by_key {cls id args} {
    my get $cls $id {*}$args
  }

  # Insert several entities with multi-row INSERTs, in a transaction.
  # Empty fields are written as NULL. Generated keys are not set on the
  # entities.
  #
  # <code>
  # Person insert_many [list [Person new name Ana] [Person new name Bob]]
  # Person insert_many {{name Ana} {name Bob}}   ;# dicts field -> value
  # </code>
  #
  # @param items entities of this model or dicts field -> value
  # @param args  ?-batch n? ?-transaction conn?
  # @return number of inserted rows
  method insert_many {cls items args} {
    set rows {}
    foreach item $items {
      if {[info object isa object $item] && [info object isa typeof $item $Cls]} {
        lappend rows [my Values $item]
        continue
      }
      if {[llength $item] % 2 != 0} {
        return -code error -errorcode {TCLDB ARGS} \
          "insert_many: expected an instance of $Cls or a dict, got \"$item\""
      }
      set row [dict create]
      dict for {field value} $item {
        if {![dict exists $Columns $field]} {
          return -code error -errorcode {TCLDB FIELD} "unknown field \"$field\" of $Cls"
        }
        if {$value ne ""} {
          dict set row [my column $field] $value
        }
      }
      lappend rows $row
    }
    [my ds] insert_many $Table $rows {*}$args
  }

  # ---------------------------------------------------------------- persistence

  method TxOpts {arglist} {
    lassign [::tcldb::util::parse $arglist 0 {-transaction {}}] _ opts
    return $opts
  }

  # Insert when the key is empty, otherwise update (or insert when the key
  # does not exist in the database).
  method save {entity args} {
    set opts [my TxOpts $args]
    [my ds] run_tx [list [self] save_entity $entity] {*}$opts
    return $entity
  }

  method save_entity {entity conn} {
    set ds [my ds]
    set tx [list -transaction $conn]

    if {$Key eq "" || ![$entity present $Key]} {
      set id [$ds insert $Table [my Values $entity] {*}$tx]
      if {$Key ne "" && $id ne ""} {
        $entity prop $Key $id
      }
      return $entity
    }

    set key [list [my column $Key] [$entity prop $Key]]
    if {[$ds count $Table $key {*}$tx] > 0} {
      $ds update $Table $key [my Values $entity 1] -null_empty 1 {*}$tx
    } else {
      $ds insert $Table [my Values $entity] {*}$tx
    }
    return $entity
  }

  # Update all fields, by key
  # @return affected rows
  method update {entity args} {
    my require_key
    if {![$entity present $Key]} {
      return -code error -errorcode {TCLDB MODEL} "cannot update $Cls without key"
    }
    set key [list [my column $Key] [$entity prop $Key]]
    [my ds] update $Table $key [my Values $entity 1] -null_empty 1 {*}[my TxOpts $args]
  }

  # Delete by key
  # @return affected rows
  method delete {entity args} {
    my require_key
    if {![$entity present $Key]} {
      return -code error -errorcode {TCLDB MODEL} "cannot delete $Cls without key"
    }
    set key [list [my column $Key] [$entity prop $Key]]
    [my ds] delete $Table $key {*}[my TxOpts $args]
  }

  # --------------------------------------------------------------------- json

  # @return dict {data {NAME value} tpl {NAME type}} for fields with json def
  method to_json {entity} {
    set data [dict create]
    set tpl [dict create]
    dict for {field defs} $Fields {
      set jsondef [lindex $defs 1]
      if {$jsondef eq ""} { continue }
      lassign $jsondef _ name type
      dict set data $name [$entity prop $field]
      dict set tpl $name $type
    }
    dict create data $data tpl $tpl
  }

  # JSON text. Types: int/integer/long/float/double/number -> number,
  # bool/boolean -> true/false, others -> string. Empty values are null,
  # except for strings.
  method to_json_string {entity} {
    package require json::write
    set json [my to_json $entity]
    set tpl [dict get $json tpl]
    set pairs {}
    dict for {name val} [dict get $json data] {
      set type [string tolower [dict get $tpl $name]]
      switch -- $type {
        int - integer - long - float - double - number - numeric {
          if {$val eq ""} {
            set out null
          } elseif {[string is double -strict $val]} {
            set out $val
          } else {
            set out [json::write string $val]
          }
        }
        bool - boolean {
          if {$val eq ""} {
            set out null
          } else {
            set out [expr {[string is true -strict $val] ? "true" : "false"}]
          }
        }
        default {
          set out [json::write string $val]
        }
      }
      lappend pairs $name $out
    }
    set indented [json::write indented]
    json::write indented false
    try {
      return [json::write object {*}$pairs]
    } finally {
      json::write indented $indented
    }
  }
}
