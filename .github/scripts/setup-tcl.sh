#!/usr/bin/env bash
# Install Tcl and the tcldb dependencies on Ubuntu.
#
#   setup-tcl.sh 8.6        Tcl 8.6, tcllib and tdbc from apt
#   setup-tcl.sh 9.0.2      Tcl 9 built from source (bundled tdbc drivers)
#                           and tcllib from source
#
# Writes TCLSH and TCLLIBPATH to $GITHUB_ENV when running on GitHub Actions,
# otherwise prints them.
set -euo pipefail

VERSION=${1:?usage: setup-tcl.sh 8.6|<tcl 9 version>}
PREFIX=${TCL_PREFIX:-$HOME/.local/tcl-$VERSION}
LIBS=${TCL_LIBS:-$HOME/.local/tcl-libs}
TCLLIB_TAG=${TCLLIB_TAG:-tcllib-2-0}
SUDO=$([ "$(id -u)" = 0 ] && echo "" || echo sudo)

export DEBIAN_FRONTEND=noninteractive
mkdir -p "$LIBS"

if [ "$VERSION" = "8.6" ]; then
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq tcl tcllib tcl8.6-tdbc tcl8.6-tdbc-sqlite3 \
    tcl8.6-tdbc-mysql git make curl ca-certificates >/dev/null
  TCLSH=tclsh8.6
else
  $SUDO apt-get update -qq
  $SUDO apt-get install -y -qq build-essential zlib1g-dev libmysqlclient-dev \
    git make curl ca-certificates >/dev/null
  if [ ! -x "$PREFIX/bin/tclsh${VERSION%.*}" ]; then
    work=$(mktemp -d)
    curl -fsSL -o "$work/tcl.tar.gz" \
      "https://downloads.sourceforge.net/project/tcl/Tcl/$VERSION/tcl$VERSION-src.tar.gz"
    tar -xzf "$work/tcl.tar.gz" -C "$work"
    (cd "$work/tcl$VERSION/unix" \
      && ./configure --prefix="$PREFIX" >/dev/null \
      && make -j"$(nproc)" >/dev/null \
      && make install >/dev/null)
    rm -rf "$work"
  fi
  TCLSH="$PREFIX/bin/tclsh${VERSION%.*}"
  if [ ! -d "$LIBS/tcllib" ]; then
    git clone -q --depth 1 --branch "$TCLLIB_TAG" https://github.com/tcltk/tcllib "$LIBS/tcllib-src"
    mv "$LIBS/tcllib-src/modules" "$LIBS/tcllib"
    rm -rf "$LIBS/tcllib-src"
  fi
fi

if [ ! -d "$LIBS/tcl-tools" ]; then
  git clone -q --depth 1 https://github.com/mobilemindtech/tcl-tools "$LIBS/tcl-tools"
fi

TCLLIBPATH="$LIBS"
[ -d "$LIBS/tcllib" ] && TCLLIBPATH="$LIBS $LIBS/tcllib"

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "TCLSH=$TCLSH" >> "$GITHUB_ENV"
  echo "TCLLIBPATH=$TCLLIBPATH" >> "$GITHUB_ENV"
else
  echo "TCLSH=$TCLSH"
  echo "TCLLIBPATH=$TCLLIBPATH"
fi
