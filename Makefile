# tcldb - Tcl micro ORM over tdbc
#
#   make check-deps      check required packages
#   make test            run the test suite
#   make install         install into $(DESTDIR)$(LIBDIR)/tcldb
#   make uninstall       remove the installed package
#
# Variables:
#   TCLSH    tcl shell used to detect paths and run tests (default: tclsh)
#   LIBDIR   Tcl library directory (default: [info library] of TCLSH)
#   DESTDIR  staging root for packaging (default: empty)

TCLSH   ?= tclsh
LIBDIR  ?= $(shell echo 'puts [info library]' | $(TCLSH))
DESTDIR ?=

PACKAGE := tcldb
VERSION := $(shell sed -n 's/.*variable version \([0-9.]*\).*/\1/p' tcldb.tcl)
SOURCES := pkgIndex.tcl tcldb.tcl util.tcl connection.tcl migrations.tcl sql.tcl db.tcl record.tcl
DOCS    := README.md $(wildcard LICENSE)

INSTALL_DIR := $(DESTDIR)$(LIBDIR)/$(PACKAGE)

.PHONY: all help install uninstall test test-mysql check-deps version

all: help

help:
	@echo "$(PACKAGE) $(VERSION)"
	@echo ""
	@echo "Targets:"
	@echo "  check-deps   check that the required Tcl packages are available"
	@echo "  test         run the test suite (mysql tests only with TCLDB_MYSQL_PASSWORD)"
	@echo "  test-mysql   run the mysql integration tests (needs TCLDB_MYSQL_* variables)"
	@echo "  install      install into $(INSTALL_DIR)"
	@echo "  uninstall    remove $(INSTALL_DIR)"
	@echo "  version      print the package version"
	@echo ""
	@echo "Variables:"
	@echo "  TCLSH=$(TCLSH)"
	@echo "  LIBDIR=$(LIBDIR)"
	@echo "  DESTDIR=$(DESTDIR)"

version:
	@echo $(VERSION)

check-deps:
	@printf '%s\n' \
	  'set missing {}' \
	  'foreach p {TclOO tdbc logger json::write tools} {' \
	  '  if {[catch {package require $$p} v]} { lappend missing $$p } else { puts "ok      $$p $$v" }' \
	  '}' \
	  'foreach p {tdbc::sqlite3 tdbc::mysql tdbc::postgres} {' \
	  '  if {[catch {package require $$p} v]} { puts "absent  $$p (optional driver)" } else { puts "ok      $$p $$v" }' \
	  '}' \
	  'if {[llength $$missing]} { puts stderr "missing required packages: $$missing"; exit 1 }' \
	  | $(TCLSH)

test:
	$(TCLSH) tests/all.tcl

# TCLDB_MYSQL_USER (root), TCLDB_MYSQL_PASSWORD, TCLDB_MYSQL_DB (tcldb_test),
# TCLDB_MYSQL_HOST (localhost), TCLDB_MYSQL_PORT
test-mysql:
	@test -n "$$TCLDB_MYSQL_PASSWORD" || { echo "set TCLDB_MYSQL_PASSWORD (and TCLDB_MYSQL_USER, TCLDB_MYSQL_DB)"; exit 1; }
	$(TCLSH) tests/all.tcl -file mysql.test

install:
	@test -n "$(LIBDIR)" || { echo "could not detect LIBDIR, set it: make install LIBDIR=..."; exit 1; }
	install -d "$(INSTALL_DIR)"
	install -m 644 $(SOURCES) $(DOCS) "$(INSTALL_DIR)"
	@echo "$(PACKAGE) $(VERSION) installed in $(INSTALL_DIR)"

uninstall:
	@test -n "$(LIBDIR)" || { echo "could not detect LIBDIR, set it: make uninstall LIBDIR=..."; exit 1; }
	@if [ -f "$(INSTALL_DIR)/tcldb.tcl" ]; then \
	  rm -f $(addprefix "$(INSTALL_DIR)"/,$(SOURCES) README.md LICENSE); \
	  rmdir "$(INSTALL_DIR)" 2>/dev/null || echo "$(INSTALL_DIR) not empty, kept"; \
	  echo "$(PACKAGE) removed from $(INSTALL_DIR)"; \
	else \
	  echo "$(PACKAGE) is not installed in $(INSTALL_DIR)"; \
	fi
