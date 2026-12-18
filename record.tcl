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
# Relations:
#   belongs_to   name {class Cls fk local_field}   fk lives in this model
#   has_one      name {class Cls fk remote_field}  fk lives in the related model
#   has_many     name {class Cls fk remote_field}  like has_one, a collection
#   many_to_many name {class Cls through table fk column other_fk column}
#                the join table has a column referencing this model's key
#                (fk) and one referencing the key of Cls (other_fk)
#
# Single relations can be used in conditions and ordering (`company.name`),
# which adds a LEFT JOIN, eager loaded with `-fetch {company company.country}`
# (a single query) or lazily loaded with `$obj related company`.
# Collections are eager loaded with one extra query per collection
# (`-fetch {items items.product}`) or lazily with `$obj related items`.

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
      table_name {} fields {} belongs_to {} has_one {} has_many {}
      many_to_many {} datasource {}
    } DBRecord]

    # validate now, so a bad definition fails when the class is created
    set probe [::tcldb::record::Domain new DBRecord $cfg]
    $probe destroy

    uplevel 1 {superclass ::tcldb::record::DBModel}

    # static methods
    foreach action {get find_by_key find find_all count exists insert_many paginate} {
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
  # $order related items              ;# collection: list, cached
  # $order related items -orderby {name desc}  ;# always load, not cached
  # </code>
  #
  # Collections accept `-reload`, `-orderby {f ?asc|desc? ...}`,
  # `-fetch {rel ...}` and `-transaction conn`.
  #
  # @return the entity or "" when there is none (a list for collections)
  method related {name args} {
    set domain [my domain]
    set rel [$domain relation $name]

    if {[dict get $rel kind] in {has_many many_to_many}} {
      lassign [::tcldb::util::parse $args 0 \
        {-orderby {} -fetch {} -transaction {}} {-reload}] _ opts
      set reload [dict get $opts -reload]
      dict unset opts -reload
      set custom [expr {[dict get $opts -orderby] ne ""}]
      if {!$reload && !$custom && [dict exists $Related $name]} {
        return [dict get $Related $name]
      }
      set objs [$domain load_related [self] $name {*}$opts]
      if {!$custom} {
        dict set Related $name $objs
      }
      return $objs
    }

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

  # Forget loaded related entities (all or one relation)
  method clear_related {{name {}}} {
    if {$name eq ""} {
      set Related [dict create]
    } else {
      dict unset Related $name
    }
  }

  # Add links of a many_to_many relation (entities or keys). Links that
  # already exist are ignored.
  #
  # <code>
  # $post link_many tags $tcl $db ?-transaction conn?
  # </code>
  #
  # @return number of links added
  method link_many {name args} { [my domain] link_many [self] $name {*}$args }

  # Remove links of a many_to_many relation (entities or keys)
  # @return number of links removed
  method unlink_many {name args} { [my domain] unlink_many [self] $name {*}$args }

  # Replace the links of a many_to_many relation
  #
  # <code>
  # $post set_many tags [list $tcl $db] ?-transaction conn?
  # </code>
  #
  # @return {added removed}
  method set_many {name items args} { [my domain] set_many [self] $name $items {*}$args }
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
    foreach kind {belongs_to has_one has_many many_to_many} {
      dict for {name rdef} [dict get $cfg $kind] {
        ::tcldb::util::ident $name "relation name of $cls" 0
        if {[dict exists $Fields $name] || [dict exists $Relations $name]} {
          return -code error -errorcode {TCLDB MODEL} "$cls: duplicated name \"$name\""
        }
        if {$kind eq "many_to_many"} {
          set rdef [::tcldb::util::config $rdef {class {} through {} fk {} other_fk {}} \
            "$cls relation $name"]
          dict for {k v} $rdef {
            if {$v eq ""} {
              return -code error -errorcode {TCLDB MODEL} \
                "$cls relation $name: class, through, fk and other_fk are required"
            }
          }
          ::tcldb::util::ident [dict get $rdef through] "through table of $cls.$name"
          ::tcldb::util::ident [dict get $rdef fk] "fk column of $cls.$name" 0
          ::tcldb::util::ident [dict get $rdef other_fk] "other_fk column of $cls.$name" 0
        } else {
          set rdef [::tcldb::util::config $rdef {class {} fk {}} "$cls relation $name"]
          if {[dict get $rdef class] eq "" || [dict get $rdef fk] eq ""} {
            return -code error -errorcode {TCLDB MODEL} \
              "$cls relation $name: class and fk are required"
          }
        }
        if {$kind eq "belongs_to" && ![dict exists $Fields [dict get $rdef fk]]} {
          return -code error -errorcode {TCLDB MODEL} \
            "$cls relation $name: fk \"[dict get $rdef fk]\" is not a field of $cls"
        }
        if {$kind ne "belongs_to" && $Key eq ""} {
          return -code error -errorcode {TCLDB MODEL} \
            "$cls relation $name: $kind requires a key field"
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

  # true for has_many and many_to_many
  method is_collection {name} {
    expr {[dict get [my relation $name] kind] in {has_many many_to_many}}
  }

  # Relation spec for the sql builder (see ::tcldb::sqlbuilder::query).
  # has_many is joined like has_one (one row per related entity).
  method relation_spec {name} {
    set rel [my relation $name]
    if {[dict get $rel kind] eq "many_to_many"} {
      return -code error -errorcode {TCLDB RELATION} \
        "$Cls relation $name: many_to_many relations cannot be used in conditions, ordering or joins"
    }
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

  # Load a related entity from the database. For collections, args are
  # the options of load_collection and the result is a list.
  method load_related {entity name args} {
    set rel [my relation $name]
    set target [my related_domain $name]
    set tcls [$target cls]

    if {[my is_collection $name]} {
      set id [$entity prop $Key]
      if {$id eq ""} {
        return {}
      }
      return [dict get [my load_collection $name [list $id] {*}$args] $id]
    }

    set fk [dict get $rel fk]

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

  # Load a collection relation for several entities of this model, with
  # one query per 500 keys.
  #
  # @param name relation name (has_many or many_to_many)
  # @param keys keys of the entities of this model
  # @param args ?-orderby {...}? ?-fetch {...}? ?-transaction conn?
  #             the default order is the key of the related model
  # @return dict key -> list of related entities (every key is present)
  method load_collection {name keys args} {
    lassign [::tcldb::util::parse $args 0 {-orderby {} -fetch {} -transaction {}}] _ opts
    set rel [my relation $name]
    set target [my related_domain $name]
    set tcls [$target cls]
    set orderby [dict get $opts -orderby]
    if {$orderby eq ""} {
      set orderby [$target key]
    }
    set qopts [list -orderby $orderby -fetch [dict get $opts -fetch] \
      -transaction [dict get $opts -transaction]]

    set result [dict create]
    foreach k $keys {
      if {$k ne ""} {
        dict set result $k {}
      }
    }
    set keys [dict keys $result]

    for {set i 0} {$i < [llength $keys]} {incr i 500} {
      set chunk [lrange $keys $i [expr {$i + 499}]]
      if {[dict get $rel kind] eq "has_many"} {
        set fk [dict get $rel fk]
        if {![dict exists [$target columns] $fk]} {
          return -code error -errorcode {TCLDB RELATION} \
            "$Cls relation $name: fk \"$fk\" is not a field of $tcls"
        }
        set pairs {}
        foreach obj [$target find_all $tcls "$fk IN (:_keys)" [dict create _keys $chunk] \
                       -list _keys {*}$qopts] {
          lappend pairs [$obj prop $fk] $obj
        }
      } else {
        set pairs [$target find_linked [dict get $rel through] [dict get $rel fk] \
          [dict get $rel other_fk] $chunk {*}$qopts]
      }
      foreach {k obj} $pairs {
        dict lappend result $k $obj
      }
    }
    return $result
  }

  # Entities of this model linked through a join table, used by
  # many_to_many relations (one query).
  #
  # @param through  join table
  # @param fk       column of the join table referencing the owner key
  # @param other_fk column of the join table referencing this model's key
  # @param keys     owner keys
  # @param args     ?-orderby {...}? ?-fetch {...}? ?-transaction conn?
  # @return flat list {owner_key entity ...}
  method find_linked {through fk other_fk keys args} {
    my require_key
    set kcol [my column $Key]
    lassign [my BuildQuery [list \
      -join "INNER JOIN $through XJ ON XJ.$other_fk = X0.$kcol" \
      -native "XJ.$fk IN (:_keys)" -params [dict create _keys $keys] -list _keys {*}$args] \
      [list -extra [list "XJ.$fk AS tcldb_owner_"]]] ds q txopts colls
    set rows [$ds raw_sql [dict get $q sql] [dict get $q params] {*}$txopts]
    set layout [dict get $q layout]
    set pairs {}
    set objs {}
    foreach row $rows {
      set obj [my RowToEntity $row $layout]
      lappend pairs [lindex $row end] $obj
      lappend objs $obj
    }
    my FetchCollections $objs $colls $txopts
    return $pairs
  }

  # Split fetch paths into paths loaded with joins (single relations) and
  # collections, loaded with extra queries.
  #
  # @return {joins colls}, colls is a dict {prefix name} -> nested paths,
  #         where prefix is the path of single relations before the
  #         collection and the nested paths are fetched on its entities
  method SplitFetch {fetch} {
    set joins {}
    set colls [dict create]
    foreach p [string map {, " "} $fetch] {
      set parts [split $p .]
      set domain [self]
      set found -1
      set i 0
      foreach name $parts {
        if {![dict exists [$domain relations] $name]} {
          break
        }
        if {[$domain is_collection $name]} {
          set found $i
          break
        }
        set domain [$domain related_domain $name]
        incr i
      }
      if {$found < 0} {
        lappend joins $p
        continue
      }
      set prefix [lrange $parts 0 [expr {$found - 1}]]
      if {[llength $prefix] > 0} {
        lappend joins [join $prefix .]
      }
      set k [list $prefix [lindex $parts $found]]
      if {![dict exists $colls $k]} {
        dict set colls $k {}
      }
      set rest [join [lrange $parts [expr {$found + 1}] end] .]
      if {$rest ne ""} {
        dict lappend colls $k $rest
      }
    }
    list $joins $colls
  }

  # Load the collections (from SplitFetch) of loaded entities
  method FetchCollections {entities colls txopts} {
    if {[llength $entities] == 0} {
      return
    }
    dict for {k rest} $colls {
      lassign $k prefix name
      set owners $entities
      foreach r $prefix {
        set next {}
        foreach o $owners {
          set obj [$o related $r]
          if {$obj ne ""} {
            lappend next $obj
          }
        }
        set owners $next
      }
      if {[llength $owners] == 0} {
        continue
      }
      set domain [[lindex $owners 0] domain]
      set key [$domain key]
      set found [$domain load_collection $name [lmap o $owners { $o prop $key }] \
        -fetch $rest {*}$txopts]
      foreach o $owners {
        set id [$o prop $key]
        $o cache_related $name [expr {[dict exists $found $id] ? [dict get $found $id] : {}}]
      }
    }
  }

  # Add many_to_many links (inside a transaction)
  method AddLinks {rel id keys conn} {
    set ds [my ds]
    set through [dict get $rel through]
    set fk [dict get $rel fk]
    set ofk [dict get $rel other_fk]
    set existing [my LinkedKeys $rel $id $keys $conn]
    set rows {}
    foreach k $keys {
      if {$k ni $existing} {
        lappend rows [dict create $fk $id $ofk $k]
      }
    }
    if {[llength $rows] == 0} {
      return 0
    }
    $ds insert_many $through $rows -transaction $conn
  }

  # Keys linked to an owner, all or only those in keys (when not "")
  method LinkedKeys {rel id keys conn} {
    set ds [my ds]
    set through [dict get $rel through]
    set fk [dict get $rel fk]
    set ofk [dict get $rel other_fk]
    set sql "SELECT $ofk FROM $through WHERE $fk = :_id"
    if {$keys eq ""} {
      set rows [$ds select $sql [dict create _id $id] -transaction $conn]
      return [lmap r $rows { lindex $r 0 }]
    }
    set result {}
    for {set i 0} {$i < [llength $keys]} {incr i 500} {
      set chunk [lrange $keys $i [expr {$i + 499}]]
      foreach r [$ds select "$sql AND $ofk IN (:_keys)" [dict create _id $id _keys $chunk] \
                   -list _keys -transaction $conn] {
        lappend result [lindex $r 0]
      }
    }
    return $result
  }

  # Remove many_to_many links (inside a transaction)
  method RemoveLinks {rel id keys conn} {
    set ds [my ds]
    set n 0
    for {set i 0} {$i < [llength $keys]} {incr i 500} {
      set chunk [lrange $keys $i [expr {$i + 499}]]
      incr n [$ds exec "DELETE FROM [dict get $rel through] WHERE [dict get $rel fk] = :_id\
        AND [dict get $rel other_fk] IN (:_keys)" [dict create _id $id _keys $chunk] \
        -list _keys -transaction $conn]
    }
    return $n
  }

  # Replace many_to_many links (inside a transaction)
  method SetLinks {rel id keys conn} {
    set existing [my LinkedKeys $rel $id {} $conn]
    set remove {}
    foreach k $existing {
      if {$k ni $keys && $k ni $remove} {
        lappend remove $k
      }
    }
    set removed [my RemoveLinks $rel $id $remove $conn]
    list [my AddLinks $rel $id $keys $conn] $removed
  }

  # many_to_many relation definition, the owner key and the keys of items
  # (entities of the related model or keys)
  method LinkArgs {entity name items} {
    set rel [my relation $name]
    if {[dict get $rel kind] ne "many_to_many"} {
      return -code error -errorcode {TCLDB RELATION} \
        "$Cls relation $name is not a many_to_many relation"
    }
    set id [$entity prop $Key]
    if {$id eq ""} {
      return -code error -errorcode {TCLDB MODEL} "$Cls entity has no key: save it first"
    }
    set target [my related_domain $name]
    set tcls [$target cls]
    $target require_key
    set keys {}
    foreach item $items {
      if {[info object isa object $item]} {
        if {![info object isa typeof $item $tcls]} {
          return -code error -errorcode {TCLDB RELATION} \
            "$Cls relation $name expects an instance of $tcls or a key, got \"$item\""
        }
        set k [$item prop [$target key]]
        if {$k eq ""} {
          return -code error -errorcode {TCLDB RELATION} \
            "$Cls relation $name: $tcls entity has no key, save it first"
        }
      } else {
        set k $item
      }
      if {$k eq ""} {
        return -code error -errorcode {TCLDB RELATION} "$Cls relation $name: empty key"
      }
      if {$k ni $keys} {
        lappend keys $k
      }
    }
    list $rel $id $keys
  }

  method link_many {entity name args} {
    lassign [::tcldb::util::parse $args [llength $args] {-transaction {}}] items opts
    lassign [my LinkArgs $entity $name $items] rel id keys
    set n [[my ds] run_tx [list [namespace which my] AddLinks $rel $id $keys] {*}$opts]
    $entity clear_related $name
    return $n
  }

  method unlink_many {entity name args} {
    lassign [::tcldb::util::parse $args [llength $args] {-transaction {}}] items opts
    lassign [my LinkArgs $entity $name $items] rel id keys
    set n [[my ds] run_tx [list [namespace which my] RemoveLinks $rel $id $keys] {*}$opts]
    $entity clear_related $name
    return $n
  }

  method set_many {entity name items args} {
    set opts [my TxOpts $args]
    lassign [my LinkArgs $entity $name $items] rel id keys
    set r [[my ds] run_tx [list [namespace which my] SetLinks $rel $id $keys] {*}$opts]
    $entity clear_related $name
    return $r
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
  #
  # @return {ds query txopts colls}, colls are the collections to fetch
  #         (see SplitFetch and FetchCollections)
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

    lassign [my SplitFetch [dict get $opts -fetch]] joins colls
    dict set opts -fetch $joins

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
    list $ds $q $txopts $colls
  }

  method find_all {cls args} {
    lassign [my BuildQuery $args {}] ds q txopts colls
    set rows [$ds raw_sql [dict get $q sql] [dict get $q params] {*}$txopts]
    set layout [dict get $q layout]
    set objs [lmap row $rows { my RowToEntity $row $layout }]
    my FetchCollections $objs $colls $txopts
    return $objs
  }

  method find {cls args} {
    lassign [my BuildQuery $args {-limit 1}] ds q txopts colls
    set row [$ds raw_sql_first [dict get $q sql] [dict get $q params] {*}$txopts]
    if {[llength $row] == 0} {
      return ""
    }
    set obj [my RowToEntity $row [dict get $q layout]]
    my FetchCollections [list $obj] $colls $txopts
    return $obj
  }

  # A page of entities: Person paginate page per ?where? ?params? ?options?
  #
  # Options are the ones of find_all, except -limit and -offset. page is
  # 1-based: a value that is not an integer or is less than 1 means 1, a
  # page after the last one means the last one. per must be a positive
  # integer, at most 1000 (larger values are capped).
  #
  # @return dict {items list total n page p per k pages m},
  #         pages = max(1, ceil(total / per))
  method paginate {cls page per args} {
    if {![string is entier -strict $per] || $per < 1} {
      return -code error -errorcode {TCLDB ARGS} \
        "per must be a positive integer, got \"$per\""
    }
    set per [expr {min($per, 1000)}]
    if {![string is entier -strict $page] || $page < 1} {
      set page 1
    }

    lassign [::tcldb::util::parse $args 2 \
      $::tcldb::record::QueryOpts {} $::tcldb::record::QueryMulti] pos opts
    if {[dict get $opts -limit] != -1 || [dict get $opts -offset] != -1} {
      return -code error -errorcode {TCLDB ARGS} "paginate does not accept -limit or -offset"
    }
    set cargs $pos
    dict for {k v} $opts {
      if {$k in {-orderby -fetch -cols -limit -offset}} {
        continue
      }
      if {$k in $::tcldb::record::QueryMulti} {
        foreach item $v { lappend cargs $k $item }
      } else {
        lappend cargs $k $v
      }
    }

    set total [my count $cls {*}$cargs]
    set pages [expr {max(1, ($total + $per - 1) / $per)}]
    set page [expr {min($page, $pages)}]
    set items [my find_all $cls {*}$args -limit $per -offset [expr {($page - 1) * $per}]]
    dict create items $items total $total page $page per $per pages $pages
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
