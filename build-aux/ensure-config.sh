#!/bin/sh
#
# ensure-config.sh - write config.make once, for a plain `make`.
#
# The makefiles run this while they are read, before anything is built,
# when config.make is missing.  It runs ./configure with the options in
# GS_WEBKIT_CONFIGURE_FLAGS (for example --with-zeroing-weak=no, or
# --host=... when cross-compiling).  An existing config.make, written by
# an explicit ./configure, is never replaced.  A lock directory keeps two
# makes from configuring at once; configure itself writes the file whole
# (to a temporary name, then renamed), so nobody reads half of one.

set -eu

top="$(cd "$(dirname "$0")/.." && pwd)"
config="$top/config.make"
lock="$top/.config.lock"

[ -f "$config" ] && exit 0

tries=0
until mkdir "$lock" 2>/dev/null; do
  [ -f "$config" ] && exit 0
  tries=$((tries + 1))
  if [ "$tries" -ge 300 ]; then
    echo "gnustep-webkit: still waiting for $lock after 300 s;" \
         "remove it if no configure is running" >&2
    exit 1
  fi
  sleep 1
done
trap 'rmdir "$lock" 2>/dev/null || true' EXIT INT TERM

[ -f "$config" ] && exit 0
echo "gnustep-webkit: no config.make yet; running ./configure ${GS_WEBKIT_CONFIGURE_FLAGS:-}" >&2
# shellcheck disable=SC2086
"$top/configure" ${GS_WEBKIT_CONFIGURE_FLAGS:-} >&2
