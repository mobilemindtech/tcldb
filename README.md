# tcldb

[![tests](https://github.com/mobilemindtech/tcldb/actions/workflows/tests.yml/badge.svg)](https://github.com/mobilemindtech/tcldb/actions/workflows/tests.yml)

A Tcl micro ORM built on [TDBC](https://core.tcl-lang.org/tdbc) and TclOO.

- Connection pool with lazy connections
- `DataSource` with SQL helpers, bound parameters and real transactions (nested, joined or independent)
- Active-record models declared with a small DSL
- Relations (`belongs_to`, `has_one`): filter and order by related fields with automatic `LEFT JOIN`s, eager load in a single query (`-fetch`), or lazy load on demand
- `IN` with list parameters, `EXISTS`/`NOT EXISTS` on relations, subqueries and native conditions
- Multi-row inserts (`insert_many`)
- SQL builder that maps logical field names to physical columns
- SQL file migrations
- JSON output for models

Supported drivers: `sqlite3`, `mysql`, `postgres` (and `odbc` for plain SQL).

## Contents

- [Installation](#installation)
- [Quick start](#quick-start)
- [DataSource](#datasource)
  - [Configuration](#configuration)
  - [Running SQL](#running-sql)
  - [CRUD helpers](#crud-helpers)
  - [Transactions](#transactions)
  - [Managing connections](#managing-connections)
- [Models](#models)
  - [Defining a model](#defining-a-model)
  - [Creating, updating and deleting](#creating-updating-and-deleting)
  - [Queries](#queries)
  - [IN, EXISTS, subqueries and native conditions](#in-exists-subqueries-and-native-conditions)
  - [Relations](#relations)
  - [Transactions in models](#transactions-in-models)
  - [JSON](#json)
- [SQL builder](#sql-builder)
- [Migrations](#migrations)
- [Errors](#errors)
- [Notes and limitations](#notes-and-limitations)
- [Tests](#tests)
- [License](#license)

## Installation

Requirements:

- Tcl 8.6 or 9.0
- `tdbc` plus the driver you use (`tdbc::sqlite3`, `tdbc::mysql`, `tdbc::postgres`)
- [tcllib](https://core.tcl-lang.org/tcllib) (`logger`, `json::write`)
- [tcl-tools](https://github.com/mobilemindtech/tcl-tools) (provides `Props`, the base class of the models)

### With make

```sh
git clone git@github.com:mobilemindtech/tcldb.git
cd tcldb
make check-deps      # check that the required packages are available
make test            # run the test suite
sudo make install    # install into the Tcl library directory
```

`make install` copies the package to `$(LIBDIR)/tcldb`. By default `LIBDIR` is the Tcl library directory reported by `tclsh` (`info library`, e.g. `/usr/share/tcl9.0`), which is on the default `auto_path`. You can change it:

```sh
make install LIBDIR=$HOME/.local/lib/tcl     # user install (add this dir to TCLLIBPATH)
make install DESTDIR=/tmp/pkgroot            # staged install, for packaging
make install TCLSH=tclsh8.6                  # install for another Tcl version
sudo make uninstall
make help                                    # show every target and variable
```

### Manually

Clone the repository into a directory on your `auto_path`, or add that directory to it:

```tcl
lappend auto_path /path/to/libs   ;# the directory that contains tcldb/
package require tcldb
```

## Quick start

```tcl
package require tcldb
package require tdbc::sqlite3
namespace import ::tcldb::record::DBRecord

# default DataSource, used by models and migrations
tcldb::init driver sqlite3 connection_args {app.db}

$tcldb::ds exec {
  CREATE TABLE IF NOT EXISTS person (
    id_   integer primary key autoincrement,
    name_ text not null
  )
}

oo::class create Person {
  DBRecord {
    table_name person
    fields {
      id   {{id_ int key}  {json id int}}
      name {{name_ string} {json name string}}
    }
  }
}

set p [Person new name Ana]
$p save
puts [$p prop id]                          ;# 1

set found [Person find {name = :name} {name Ana}]
puts [$found to_json_string]               ;# {"id":1,"name":"Ana"}
```

## DataSource

### Configuration

```tcl
set ds [::tcldb::db::DataSource new \
  driver          sqlite3 \
  connection_args {app.db} \
  pool_size       5 \
  show_sql        false]
```

| Option            | Default     | Description |
|-------------------|-------------|-------------|
| `driver`          | `sqlite3`   | `sqlite3` (or `sqlite`), `mysql`, `postgres` (or `postgresql`), `odbc` |
| `connection_args` | `db.sqlite` | Arguments for `tdbc::<driver>::connection new` |
| `pool_size`       | `5`         | Maximum number of connections, created on demand |
| `show_sql`        | `false`     | Log every statement (logger service `::tcldb::db`, level debug) |
| `busy_timeout`    | `5000`      | SQLite: milliseconds to wait for a lock held by another connection, before `database is locked` |
| `sqlite_wal`      | `false`     | SQLite: `PRAGMA journal_mode = WAL` on each connection of a file database, so readers and the writer do not block each other (several threads or processes) |
| `sqlite_immediate` | `false`   | SQLite: begin transactions with `BEGIN IMMEDIATE`, which takes the write lock at once and waits `busy_timeout` for it. Without it, a transaction that reads and then writes fails at once with `database is locked` when another connection wrote meanwhile. With it, `with_new_transaction` inside a transaction of the same thread waits for the outer one and fails |

`tcldb::init ...` takes the same options. It creates the default DataSource and stores it in `::tcldb::ds`; models and migrations use that one unless told otherwise.

Connection arguments for other drivers:

```tcl
tcldb::init driver mysql connection_args {-host localhost -user app -passwd secret -db app}
tcldb::init driver postgres connection_args {-host localhost -user app -passwd secret -db app}
```

### Running SQL

Parameters are always bound with TDBC `:name` placeholders and passed as a dict. Values are never concatenated into the SQL.

```tcl
$ds exec {INSERT INTO person (name_) VALUES (:name)} {name Ana}           ;# -> affected rows
$ds select {SELECT id_, name_ FROM person WHERE name_ LIKE :n} {n A%}      ;# -> {{1 Ana} ...}
$ds select_one {SELECT name_ FROM person WHERE id_ = :id} {id 1}           ;# -> {Ana} or ""
$ds select_dicts {SELECT id_, name_ FROM person}                           ;# -> {{id_ 1 name_ Ana} ...}
```

| Method | Returns |
|--------|---------|
| `exec sql ?params? ?-transaction conn?` | number of affected rows |
| `select sql ?params? ?-transaction conn?` (alias `raw_sql`) | list of rows, each row a list |
| `select_one sql ?params? ?-transaction conn?` (alias `raw_sql_first`) | the first row, or `""` |
| `select_dicts sql ?params? ?-transaction conn?` | list of dicts (NULL columns are left out) |

`NULL` values come back as empty strings in list results.

**List parameters (`IN`).** TDBC binds a parameter as a single value. Name the parameters that hold lists with `-list`, and every `:name` is expanded into one bound parameter per value:

```tcl
$ds select {SELECT * FROM person WHERE id_ IN (:ids)} {ids {1 2 3}} -list ids
# WHERE id_ IN (:ids__1, :ids__2, :ids__3)
$ds exec {DELETE FROM person WHERE name_ IN (:names)} {names {{Ana Maria} Bob}} -list names
```

An empty list becomes an empty subquery, so `IN (:ids)` matches nothing and `NOT IN (:ids)` matches every row. `-list` is accepted by `exec`, `select`, `select_one`, `select_dicts` and `where`.

### CRUD helpers

These helpers work on physical table and column names. Table, column and `ORDER BY` names are checked against a strict identifier pattern, so they cannot be used for SQL injection.

```tcl
set id [$ds insert person {name_ Ana}]                    ;# -> generated id
$ds update person [list id_ $id] {name_ Anna}             ;# -> affected rows
$ds update person [list id_ $id] {email_ {}} -null_empty 1 ;# empty values are written as NULL
$ds delete person [list id_ $id]                          ;# -> affected rows
$ds count person                                          ;# -> all rows
$ds count person [list name_ Ana]                         ;# -> rows where name_ = 'Ana'
$ds first person {id_ name_} [list id_ $id]               ;# -> first row by key, or ""
$ds all person {id_ name_} -orderby {name_ desc} -limit 10 -offset 20
$ds where person {name_} {id_ > :min} {min 10} -orderby name_ -limit 5
$ds where_first person {name_} {id_ > :min} {min 10}
$ds where person {name_} {id_ IN (:ids)} {ids {1 2}} -list ids

$ds insert_many person {{name_ Ana age_ 30} {name_ Bob} {name_ Carl age_ 25}}   ;# -> 3
$ds insert_many person $rows -batch 500                   ;# rows per statement
```

- `insert` reads the generated id on the same connection that ran the INSERT (`last_insert_rowid()`, `LAST_INSERT_ID()` or `lastval()`).
- An empty column list (`{}`) selects `*`.
- `OFFSET` without `-limit` works on every driver.
- `insert_many` builds multi-row `INSERT ... VALUES (...), (...)` statements and runs them in one transaction: either every row is inserted or none is. It joins the current transaction if there is one. The columns are the union of the keys of all rows, and a row without a column gets `NULL`. The default batch size keeps each statement under 999 parameters, which old SQLite versions require. It returns the number of rows inserted; the generated ids are not returned.

### Transactions

```tcl
# script form: the body runs in the caller's scope
$ds with_transaction conn {
  $ds insert person {name_ Ana}
  $ds insert person {name_ Bob}
}                                   ;# commit, or rollback if the body raises an error
                                    ;# (also return -code error from a proc called in it;
                                    ;# a plain return leaves the body and commits)

# the connection variable is optional
$ds with_transaction {
  $ds exec {UPDATE person SET name_ = upper(name_)}
}

# lambda form (also available as exec_with_tx)
$ds transaction {{conn} {
  $::tcldb::ds insert person {name_ Carl}
}}
```

While a transaction is open, every DataSource operation, including the ones made by models, runs on the transaction's connection automatically. You don't need to pass `-transaction`.

- **Nested transactions join the outer one.** An error that is not caught rolls everything back.
- **`with_new_transaction`** (or `-new 1`) opens an independent transaction on a different connection. It commits or rolls back on its own, whatever happens to the outer transaction:

```tcl
$ds with_transaction {
  $ds with_new_transaction {
    $ds insert audit {msg_ attempt}   ;# kept
  }
  $ds insert person {name_ Ana}       ;# rolled back
  error "something failed"
}
```

- `-transaction $conn` runs a transaction on a connection you hold yourself (see below).
- `$ds in_transaction` returns whether a transaction is open, and `$ds current_transaction` returns its connection.

Implicit transaction propagation assumes the usual Tcl model of one interpreter per thread. Coroutines that interleave inside one interpreter share the open transaction.

### Managing connections

```tcl
set conn [$ds open]                         ;# take a connection out of the pool
$ds insert person {name_ Ana} -transaction $conn
$ds select {SELECT * FROM person} {} -transaction $conn
$ds close $conn                             ;# give it back

$ds close                                   ;# close every connection in the pool
$ds destroy                                 ;# close the pool and destroy the DataSource
```

When all `pool_size` connections are busy, `acquire` raises the error `TCLDB POOL EXHAUSTED`. A connection that goes back to the pool with an open transaction is rolled back first.

## Models

### Defining a model

Call `DBRecord` inside the class definition:

```tcl
namespace import ::tcldb::record::DBRecord

oo::class create Person {
  DBRecord {
    table_name person
    fields {
      id         {{id_ int key}        {json ID int}}
      name       {{name_ string}       {json NAME string}}
      active     {{active_ bool}       {json ACTIVE bool}}
      company_id {{company_id_ int}}
    }
    belongs_to {
      company {class Company fk company_id}
    }
    has_one {
      profile {class Profile fk person_id}
    }
  }
}
```

Each field is `name {{column type ?key?} ?{json NAME type}?}`:

- `name` is the logical name, used in Tcl and in queries.
- `column` is the physical column. `key` marks the primary key; at most one field can have it.
- The optional JSON definition sets the name and type used by `to_json*`. Fields without one are left out of the JSON.

`DBRecord` options:

| Option       | Description |
|--------------|-------------|
| `table_name` | Table name (required) |
| `fields`     | Fields (required) |
| `belongs_to` | Relations whose foreign key is in this table |
| `has_one`    | Relations whose foreign key is in the related table |
| `has_many`   | Collections whose foreign key is in the related table |
| `many_to_many` | Collections linked through a join table |
| `datasource` | DataSource object for this model (default `::tcldb::ds`) |

Models extend `Props` from tcl-tools, so all of its methods are available: `prop`, `props`, `present`, `propdef`, `to_dict`, `from_dict` and so on. Only declared fields are accepted as props.

A subclass that doesn't call `DBRecord` itself uses the model of its parent class.

### Creating, updating and deleting

```tcl
set p [Person new name Ana active 1]   ;# initial props are optional
$p prop name {Ana Maria}
$p save          ;# insert when the key is empty (sets the generated id),
                 ;# otherwise update; inserts if that key doesn't exist yet
$p update        ;# update every field by key -> affected rows
$p delete        ;# delete by key -> affected rows
```

`save` runs inside a transaction, joining the current one if there is one. `save`, `update` and `delete` accept `-transaction $conn`.

To insert many rows at once, pass entities or dicts with field names:

```tcl
Person insert_many [list [Person new name Ana] [Person new name Bob]]   ;# -> 2
Person insert_many {{name Carl active 1} {name Dave company_id 3}}
Person insert_many $people -batch 500
```

It uses the multi-row inserts of `$ds insert_many`, so it is atomic. Empty fields are written as `NULL`, and the generated keys are **not** set on the entities. Use `save` when you need them.

### Queries

```tcl
Person get 1                                      ;# by key, or ""
Person find_by_key 1                              ;# same as get
Person find {name = :name} {name Ana}             ;# first match, or ""
Person find_all                                   ;# every row
Person find_all {active = :a} {a 1} -orderby {name desc} -limit 10 -offset 20
Person find_all -where {name LIKE ?} -replacements {A%}
Person count {active = :a} {a 1}
Person exists {name = :name} {name Ana}           ;# 1 or 0
Person paginate 2 20 {active = :a} {a 1} -orderby name   ;# see Pagination
```

Arguments: `?where? ?params? ?options?`. The where clause uses **field names**, which are translated to columns: `name = :name` becomes `X0.name_ = :name`. String literals, `:params` and function names are left as they are.

| Option | Description |
|--------|-------------|
| `-where expr` | Condition (same as the first positional argument) |
| `-params dict` | Named parameters (same as the second positional argument) |
| `-replacements list` | Values for `?` placeholders, which are bound as parameters |
| `-orderby {f ?asc\|desc? ...}` | Ordering by fields or relation paths |
| `-groupby {f ...}` | Grouping |
| `-limit n` / `-offset n` | Pagination |
| `-cols {f ...}` | Load only these fields |
| `-fetch {rel rel.sub ...}` | Eager load relations |
| `-join sql` | Raw join (repeatable) |
| `-native sql` | Raw condition, combined with `AND` (repeatable) |
| `-list {name ...}` | Parameters that hold lists, expanded in `IN (:name)` |
| `-exists {rel ?cond?}` | `EXISTS` subquery on a relation (repeatable) |
| `-not_exists {rel ?cond?}` | `NOT EXISTS` subquery on a relation (repeatable) |
| `-transaction conn` | Run on this connection |

### Pagination

```tcl
set page [Person paginate 2 20 {active = :a} {a 1} -orderby {name} -fetch company]
dict get $page items    ;# entities of page 2
dict get $page total    ;# rows matching the condition
dict get $page pages    ;# max(1, ceil(total / per))
dict get $page page     ;# the page returned
dict get $page per      ;# the page size used
```

`paginate page per ?where? ?params? ?options?` takes the options of `find_all` except `-limit` and `-offset`. The total comes from `count` with the same condition, parameters, `-exists`, `-native` and so on.

- `page` starts at 1. A value that is not an integer, or is less than 1, means 1.
- A page after the last one returns the **last page** (and `page` says which one). With no rows, page 1 is returned with no items and `pages` is 1.
- `per` must be a positive integer, otherwise the error is `TCLDB ARGS`. Values above 1000 are capped at 1000.

### IN, EXISTS, subqueries and native conditions

**`IN` with a list.** Declare the parameter with `-list`. An empty list matches nothing with `IN` and everything with `NOT IN`:

```tcl
Person find_all {id IN (:ids)} {ids {1 2 3}} -list ids
Person find_all {name NOT IN (:names)} {names {Ana Bob}} -list names
Person count {company.name IN (:c)} {c {Acme Globex}} -list c
```

**`EXISTS` / `NOT EXISTS` on a relation.** These take `{relation ?condition?}`. The condition uses the **fields of the related model**, and can follow that model's own relations:

```tcl
Person find_all -exists profile                                   ;# people with a profile
Person find_all -not_exists company                               ;# people without a company
Person find_all -exists {profile {bio LIKE :b}} -params {b %tcl%}
Person find_all {active = 1} -exists {company {country.code IN (:cc)}} -params {cc {BR US}} -list cc
Person count -not_exists profile
```

```sql
-- Person find_all -exists {company {name = :c}}
SELECT ... FROM person X0
WHERE EXISTS (SELECT 1 FROM company X0E1 WHERE (X0E1.name_ = :c) AND (X0E1.id_ = X0.company_id_))
```

Unlike a `LEFT JOIN` filter, `EXISTS` never repeats rows. The relation must be a direct one (`company`, not `company.country`); use the condition to reach further.

**Subqueries.** A parenthesized subquery inside the where clause, `(SELECT ...)` or `(WITH ...)`, is kept exactly as written: field names inside it are **not** translated. Write it with physical table and column names:

```tcl
Person find_all {id IN (SELECT person_id_ FROM profile WHERE bio_ LIKE :b) AND name = :n} {b %tcl% n Ana}
```

**Native conditions.** `-native` adds raw SQL, combined with `AND`. It can be repeated and it uses the same parameters. The base table alias is `X0`:

```tcl
Person find_all {name LIKE :n} {n A%} -native {X0.created_at_ > date('now', '-7 days')}
Person find_all -native {X0.id_ % 2 = 0} -native {X0.active_ = :a} -params {a 1}
```

### Relations

There are single-entity relations, `belongs_to` and `has_one`, and collections, `has_many` and `many_to_many` (see [Collections](#collections)).

```tcl
oo::class create Country {
  DBRecord {
    table_name country
    fields {
      id   {{id_ int key}}
      code {{code_ string}}
    }
  }
}

oo::class create Company {
  DBRecord {
    table_name company
    fields {
      id         {{id_ int key}}
      name       {{name_ string}}
      country_id {{country_id_ int}}
    }
    belongs_to { country {class Country fk country_id} }
  }
}

oo::class create Profile {
  DBRecord {
    table_name profile
    fields {
      id        {{id_ int key}}
      person_id {{person_id_ int}}
      bio       {{bio_ string}}
    }
    belongs_to { person {class Person fk person_id} }
  }
}
```

- `belongs_to name {class Cls fk field}`: `field` belongs to **this** model and references the key of `Cls`.
- `has_one name {class Cls fk field}`: `field` belongs to `Cls` and references the key of this model.
- A class name without `::` is looked up first in the model's namespace, then in the global namespace. Related classes can be defined in any order.

**Filtering and ordering by related fields.** A `relation.field` path, nested to any depth, adds the needed `LEFT JOIN`s, each only once:

```tcl
Person find_all {company.name = :c} {c Acme}
Person find_all {company.country.code = :c} {c BR} -orderby {company.name name desc}
Person find_all {profile.id IS NULL}                ;# people without a profile
Person count {company.country.code = :c} {c US}
```

**Eager loading.** `-fetch` selects the related columns in the same query, so there is no N+1. A nested path also loads its parents:

```tcl
foreach p [Person find_all -fetch {company.country profile}] {
  set company [$p related company]                    ;# already loaded, no query
  if {$company ne ""} {
    puts "[$p prop name] - [$company prop name] / [[$company related country] prop code]"
  }
}
Person get 1 -fetch company
```

**Lazy loading.** A relation is loaded the first time you access it and then cached:

```tcl
set p [Person get 1]
$p related company            ;# runs one query; returns the entity or ""
$p related company            ;# from the cache
$p related company -reload    ;# query again
$p is_loaded company          ;# 1 when it is in the cache
$p clear_related              ;# drop the cache
```

**Assigning.** Setting a relation updates the foreign key:

```tcl
$p related company $acme      ;# belongs_to: sets $p's company_id to $acme's id
$p related company {}         ;# clears company_id
$p save

$p related profile $profile   ;# has_one: sets $profile's person_id to $p's id
$profile save
```

The related entity must be an instance of the declared class and, for `belongs_to`, must already be saved so that it has a key.

### Collections

```tcl
oo::class create Order {
  DBRecord {
    table_name orders
    fields {
      id   {{id_ int key}}
      code {{code_ string}}
    }
    has_many {
      items {class OrderItem fk order_id}
    }
  }
}

oo::class create OrderItem {
  DBRecord {
    table_name order_item
    fields {
      id         {{id_ int key}}
      order_id   {{order_id_ int}}
      product_id {{product_id_ int}}
      name       {{name_ string}}
    }
    belongs_to {
      product {class Product fk product_id}
    }
  }
}

oo::class create Post {
  DBRecord {
    table_name post
    fields {
      id    {{id_ int key}}
      title {{title_ string}}
    }
    many_to_many {
      tags {class Tag through post_tag fk post_id other_fk tag_id}
    }
  }
}
```

- `has_many name {class Cls fk field}`: like `has_one`, but a list. `field` belongs to `Cls` and references the key of this model.
- `many_to_many name {class Cls through table fk column other_fk column}`: `table` is a join table without a model. Its column `fk` references the key of this model and `other_fk` references the key of `Cls`. These are **column names**, used as given.
- Both need a key field in this model; `many_to_many` also in `Cls`.

**Loading.** `related` returns a list, ordered by the key of the related model, and caches it like the single relations:

```tcl
$order related items                       ;# list of OrderItem, cached
$order related items -reload               ;# query again
$order related items -orderby {name desc}  ;# custom order: always queried, not cached
$order related items -fetch product        ;# also eager load the items' relations
$post related tags                         ;# list of Tag
$order clear_related items                 ;# drop this relation from the cache
```

An entity without a key (not saved yet) has an empty collection.

**Eager loading.** `-fetch` loads a collection for every entity returned with **one extra query** per collection (`WHERE fk IN (...)`, in batches of 500 keys), not with a join. The rows are not multiplied, so `-limit` and `-offset` apply to the parent rows:

```tcl
foreach o [Order find_all -fetch {items items.product} -orderby code -limit 20] {
  foreach item [$o related items] {          ;# no query
    puts "[$o prop code]: [$item prop name] [[$item related product] prop name]"
  }
}
Post find_all -fetch tags                    ;# 2 queries: posts, then tags of all posts
OrderItem find_all -fetch order.items        ;# a collection under a single relation
Post get 1 -fetch tags.posts                 ;# collections under collections (one query each)
```

Paths can mix single relations and collections at any depth: single relations are joined, and each collection on the path costs one query.

**Conditions.** A `has_many` relation works in `-exists` and `-not_exists` like `has_one`:

```tcl
Order find_all -exists {items {product.name = :p}} -params {p pen}
Order find_all -not_exists items
```

It can also be used in a `relation.field` condition, which joins the items and so returns an order once per matching item; prefer `-exists`. A `many_to_many` relation cannot be used in conditions, ordering or `-exists` (error `TCLDB RELATION`).

**Changing many_to_many links.** These methods accept entities of the related class or keys, run in a transaction (joining the current one, or `-transaction $conn`), and clear the cached relation:

```tcl
$post link_many tags $tcl $db 7      ;# add links; existing ones are ignored -> number added
$post unlink_many tags $db           ;# remove links -> number removed
$post set_many tags [list $tcl 9]    ;# replace the whole set -> {added removed}
$post set_many tags {}               ;# remove every link
$post link_many tags $tcl -transaction $conn
```

The entity must have a key, and related entities must be saved. Only the join table is changed; the related rows are never inserted or deleted. For `has_many`, set the foreign key on the item (`$item related order $order`, or `$item prop order_id ...`) and save it.

### Transactions in models

```tcl
Person with_transaction {
  [Person new name Ana] save
  [Person new name Bob] save
}

Person with_transaction conn {
  Person with_new_transaction {
    [Log new msg attempt] save    ;# committed even if the outer block fails
  }
  error rollback
}
```

They use the model's DataSource and behave like the DataSource methods of the same names.

### JSON

```tcl
set p [Person new id 1 name Ana active 1]
$p to_json          ;# {data {ID 1 NAME Ana ACTIVE 1} tpl {ID int NAME string ACTIVE bool}}
$p to_json_data     ;# {ID 1 NAME Ana ACTIVE 1}
$p to_json_tpl      ;# {ID int NAME string ACTIVE bool}
$p to_json_string   ;# {"ID":1,"NAME":"Ana","ACTIVE":true}
```

How `to_json_string` writes each type:

- `int`, `integer`, `long`, `float`, `double`, `number`, `numeric`: JSON numbers.
- `bool`, `boolean`: `true` or `false`.
- Anything else: strings.

An empty number or boolean becomes `null`.

## SQL builder

The models use `::tcldb::sqlbuilder` internally, and you can call it directly:

```tcl
set cols {id {id_ int key} name {name_ string}}

::tcldb::sqlbuilder::build person $cols -where {name = :n} -orderby {id desc} -limit 10
# SELECT X0.id_, X0.name_ FROM person X0 WHERE X0.name_ = :n ORDER BY X0.id_ DESC LIMIT 10

::tcldb::sqlbuilder::query person $cols -where {name = ? AND id > ?} -replacements {Ana 3}
# sql {SELECT ... WHERE X0.name_ = :_p1 AND X0.id_ > :_p2} params {_p1 Ana _p2 3} layout {...}
```

It also accepts `-count`, `-groupby`, `-cols`, `-alias`, `-join`, `-native`, `-fetch`, `-list`, `-exists`, `-not_exists`, `-extra {sql ...}` (raw select expressions added after the columns, outside the layout) and `-dialect sqlite3|mysql|postgres`. `::tcldb::sqlbuilder::expand_lists sql params names ?dialect?` expands list parameters in any SQL. Relations are described either with static specs (`-relations`) or with a resolver command (`-resolver`):

```tcl
set rels {
  company {table company columns {id {id_ int key} name {name_ string}}
           local company_id_ remote id_}
}
::tcldb::sqlbuilder::build person {id {id_ int key} company_id {company_id_ int}} \
  -relations $rels -where {company.name = :c}
# SELECT X0.id_, X0.company_id_ FROM person X0
#   LEFT JOIN company X1 ON X1.id_ = X0.company_id_ WHERE X1.name_ = :c
```

## Migrations

Put the SQL files in a directory and name each one `<number>[_description].sql`:

```
migrations/
  001.sql
  002_company.sql
  003_profile.sql
```

```tcl
tcldb::migrations::run ./migrations          ;# uses ::tcldb::ds; returns the versions applied
tcldb::migrations::run ./migrations $ds      ;# another DataSource
```

- Applied versions are stored in the `tcldb_migrations` table, which is created automatically. Running again applies only the pending files.
- Files are applied in numeric order. The version comes from the file name only.
- Each file runs in a transaction along with its entry in `tcldb_migrations`. A file that fails is not marked as applied. DDL is transactional on SQLite and PostgreSQL, but not on MySQL.
- Files are split into statements on `;`, ignoring `--` and `/* */` comments and quoted strings. Statements that contain `;` themselves, such as trigger bodies, are not supported.

### Rollback

A file can have a `-- down` line (alone on its line; any case and surrounding spaces are accepted). What is before it is applied by `run`; what is after it undoes the migration. Files without it work as before, but cannot be rolled back.

```sql
CREATE TABLE tag (id_ integer primary key, name_ text not null);
CREATE INDEX tag_name ON tag (name_);
-- down
DROP INDEX tag_name;
DROP TABLE tag;
```

```tcl
tcldb::migrations::rollback ./migrations          ;# undo the last applied migration -> {3}
tcldb::migrations::rollback ./migrations 2        ;# undo the last 2 -> {3 2}
tcldb::migrations::rollback ./migrations 1 $ds    ;# another DataSource
```

- Migrations are undone from the highest applied version down. Each runs its down part in a transaction together with the removal of its entry in `tcldb_migrations`, so a failing down part leaves the migration applied.
- Every migration to undo is checked first. If one has no `-- down` part, or its file is missing, the error is `TCLDB MIGRATION` with its version and nothing is undone.
- It returns the versions undone (empty when nothing is applied).

### Status

```tcl
tcldb::migrations::status ./migrations
# {version 1 file ./migrations/001.sql applied 1 down 1} {version 2 file ... applied 0 down 0}
```

One dict per migration, in version order: `version`, `file`, `applied` (0/1) and `down` (1 when the file has a `-- down` part). A version recorded as applied whose file is missing is listed with an empty `file`.

## Errors

Errors raised by tcldb have an `-errorcode` that starts with `TCLDB`:

| Error code | When |
|------------|------|
| `TCLDB ARGS` | Unknown option, missing value, wrong argument |
| `TCLDB IDENT` | Invalid table, column or alias name |
| `TCLDB DRIVER` | Unsupported driver |
| `TCLDB POOL EXHAUSTED` | Every connection is busy |
| `TCLDB POOL` | Connection doesn't belong to the pool |
| `TCLDB TX` | Transaction misuse |
| `TCLDB MODEL` | Invalid model definition, or update/delete without a key |
| `TCLDB RELATION` | Unknown relation, related class not found, wrong entity type |
| `TCLDB FIELD` | Unknown field |
| `TCLDB DATASOURCE` | No DataSource configured |
| `TCLDB MIGRATION` | Invalid or duplicated migration file name; a migration to roll back has no down part or no file |

```tcl
try {
  [Person new name Ana] update
} trap {TCLDB MODEL} {msg} {
  puts "cannot update: $msg"
}
```

## Notes and limitations

- **Empty means NULL in models.** NULL columns are loaded as `""`. Insert leaves empty fields out, so database defaults and autoincrement apply. Update writes empty fields as NULL.
- **Entities are TclOO objects.** Call `destroy` on them when you no longer need them, for example after going through a large `find_all`.
- **SQLite `:memory:`.** Every connection is a separate database, so use `pool_size 1`.
- **Relations.** Collections (`has_many`, `many_to_many`) are loaded with separate queries, never joined into the parent rows. `many_to_many` cannot be used in conditions; the join table has no model.
- **Tested on SQLite and MySQL 8.4; PostgreSQL is untested.** Its code paths (generated ids, `OFFSET` without `LIMIT`, the empty-list subquery for `IN`) have not run against a real server. The empty-list subquery returns an untyped `NULL` and may need a cast there.
- **MySQL DDL is not transactional.** If a migration fails after a `CREATE TABLE`, the table stays even though the migration is not marked as applied.
- **Logging.** Uses tcllib's `logger` with the services `::tcldb::db`, `::tcldb::sql`, `::tcldb::record`, `::tcldb::migrations` and `::tcldb::connection::pool`. For example, `logger::setlevel warn` silences debug output.

## Tests

```sh
tclsh tests/all.tcl
```

The suite uses temporary SQLite databases and exits with a non-zero status when a test fails. To run a single file, or only the tests whose names match a pattern:

```sh
tclsh tests/record.test
tclsh tests/all.tcl -match 'rel_*'
```

**MySQL integration tests.** `tests/mysql.test` runs the same features against a real MySQL server. Its tests are skipped unless `TCLDB_MYSQL_PASSWORD` is set. The database must already exist; the tests create and drop their own tables.

```sh
mysql -u root -p -e 'CREATE DATABASE tcldb_test'
TCLDB_MYSQL_USER=root TCLDB_MYSQL_PASSWORD=secret TCLDB_MYSQL_DB=tcldb_test make test-mysql
```

Optional variables: `TCLDB_MYSQL_HOST` (default `localhost`), `TCLDB_MYSQL_PORT`, and `TCLDB_MYSQL_REQUIRED=1`, which makes the run fail instead of skipping when MySQL is unreachable.

**CI.** GitHub Actions runs the whole suite, SQLite and MySQL 8.4, on Tcl 8.6 and Tcl 9.0 for every push and pull request (`.github/workflows/tests.yml`).

## License

[Apache License 2.0](LICENSE)

## Prepared statements

Each connection keeps the statements it prepared (up to 200, by SQL text) and
runs them again with new parameters: the SQL is parsed once per connection,
not once per query. They are closed with the connection.
