#!/bin/bash
#
# Run Tests/run_tests.sh isolated, so it is safe on a shared Linux host.
#
#   Tests/run_isolated.sh [--wpe-root DIR] [--bus private|none]
#                         [--timeout SECS] [--self-test] [TEST ...]
#
# Inside an unprivileged user + mount + PID namespace (no sudo):
#   - every process the suite starts (Xvfb, gpbs, gdnc, the demo, WebKit's
#     helpers) lives in the namespace and dies with it;
#   - GNUstep's home is a disposable directory: in the namespace your uid
#     maps to 0, so it is mounted over that user's passwd home, and a
#     one-time token lets run_tests.sh prove it before it starts anything;
#   - /tmp is private, Xvfb picks its own display, and the session D-Bus is
#     a bare private bus (or none with --bus none);
#   - WebKit's own bubblewrap sandbox stays on.
# Nothing outside the namespace is ever signalled.
#
#   --wpe-root DIR  lay a WPE WebKit root (e.g. unpacked .debs) over
#                   /usr/lib/x86_64-linux-gnu, /usr/bin and /usr/share/glib-2.0
#   --timeout SECS  kill the whole run after SECS (default 1800)
#   --self-test     add the fixtures test_selftest_fail / test_selftest_hang
#
# GNUSTEP_SH (and GNUSTEP_CONFIG_FILE, for a gnustep-cli root) are passed on.
# Exit: run_tests.sh's status (0 pass, 1 failures, 2 isolation missing),
#       3 timeout, 130 interrupted, 2 if the namespace cannot be set up.
set -u
set -o pipefail
refuse() { echo "ISOLATION MISSING: $*"; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)" && [ -n "$SCRIPT_DIR" ] || refuse "cannot find the Tests folder"
WPE_ROOT="" BUS=private TIMEOUT=1800 SELFTEST="" TESTS=""
# Only this script passes --inner, as the first argument (see below).
INNER=0
[ "${1:-}" = --inner ] && { INNER=1; shift; }
while [ $# -gt 0 ]; do
  case "$1" in
    --wpe-root|--bus|--timeout) [ $# -ge 2 ] || { echo "$1 needs a value"; exit 2; };;
  esac
  case "$1" in
    # readlink fails if a folder on the way is missing.  Going on without
    # the root would test the system's own WPE instead.
    --wpe-root) WPE_ROOT=$(readlink -f -- "$2") && [ -n "$WPE_ROOT" ] || refuse "no WPE root at '$2'"; shift 2;;
    --bus) BUS=$2; shift 2;;
    --timeout) TIMEOUT=$2; shift 2;;
    --self-test) SELFTEST=1; shift;;
    -*) echo "unknown option $1"; exit 2;;
    *) TESTS="$TESTS $1"; shift;;
  esac
done
# The ids of this process's PID, mount and user namespaces, one per line.
namespaces() {
  local k id
  for k in pid mnt user; do
    id=$(readlink /proc/self/ns/$k 2>/dev/null) && [[ "$id" =~ ^$k:\[[0-9]+\]$ ]] || return 1
    echo "$id"
  done
}
TOKEN_FORM='^[0-9a-f]{32}$'

if [ $INNER = 0 ]; then
  for t in unshare setpriv mount Xvfb timeout; do command -v "$t" >/dev/null || refuse "$t is not installed"; done
  [ "$BUS" = none ] || command -v dbus-daemon >/dev/null || refuse "dbus-daemon is not installed (or use --bus none)"
  [ -z "$WPE_ROOT" ] || [ -d "$WPE_ROOT/usr/lib/x86_64-linux-gnu" ] || refuse "no WPE root at $WPE_ROOT"
  unshare -Ur true 2>/dev/null || refuse "unprivileged user namespaces are not available"
  HOSTNS=$(namespaces) || refuse "cannot read the host PID namespace id (or the mount or user one)"
  # Until the namespace exists, $WORK is all that keeps us out of the real
  # /home: go no further unless it is a new folder of our own.
  case "${TMPDIR:-/tmp}" in /*) ;; *) refuse "TMPDIR is not an absolute path ('$TMPDIR')";; esac
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/wktest-isolated.XXXXXX") || refuse "cannot create a scratch directory"
  [[ "$WORK" =~ ^/.*/?wktest-isolated\.[A-Za-z0-9]{6}$ ]] && [ -d "$WORK" ] && [ ! -L "$WORK" ] && [ -O "$WORK" ] \
    || refuse "not a scratch directory: '$WORK'"
  remove_scratch() { chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"; }
  unusable() { remove_scratch; refuse "cannot set up the scratch directory ($*)"; }
  mkdir -p "$WORK/home/.run" && [ -d "$WORK/home/.run" ] || unusable "mkdir"
  chmod 700 "$WORK/home/.run" || unusable "chmod"
  TOKEN=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') && [[ "$TOKEN" =~ $TOKEN_FORM ]] || unusable "no token"
  printf %s "$TOKEN" 2>/dev/null > "$WORK/home/.wktest-home" && [ "$(cat "$WORK/home/.wktest-home")" = "$TOKEN" ] \
    || unusable "cannot write the token"
  echo "$HOSTNS" > "$WORK/host-ns" && [ "$(cat "$WORK/host-ns")" = "$HOSTNS" ] || unusable "cannot write the namespace ids"
  # A chain that cannot outlive this script, even if it is SIGKILLed:
  # setpriv --pdeathsig kills timeout when we die and unshare when timeout
  # dies; unshare --kill-child kills the namespace's first process, and with
  # it the kernel kills every process inside.
  WKTEST_WORK="$WORK" \
    setpriv --pdeathsig KILL timeout -s KILL "$TIMEOUT" \
    setpriv --pdeathsig KILL unshare -Urmpf --mount-proc --kill-child \
    "$0" --inner ${WPE_ROOT:+--wpe-root "$WPE_ROOT"} --bus "$BUS" ${SELFTEST:+--self-test} $TESTS &
  CHILD=$!
  trap 'kill -9 $CHILD 2>/dev/null; wait $CHILD 2>/dev/null; remove_scratch; echo "==== interrupted ===="; exit 130' INT TERM
  wait $CHILD; RC=$?
  STARTED=; [ -e "$WORK/home/.started" ] && STARTED=1
  remove_scratch
  # unshare itself fails with 1 (a container whose /proc has masked paths
  # won't let it mount a new one): that isn't a test failure.
  case $RC in 0|137) ;; *) [ -n "$STARTED" ] || refuse "the namespace could not be set up (exit $RC)";; esac
  [ $RC = 137 ] && { echo "==== timed out after ${TIMEOUT}s ===="; exit 3; }
  exit $RC
fi

# ---------- inside the namespace ----------
# Mount nothing until it is certain that this is the namespace made above,
# with its scratch directory: anywhere else that would be the host.
WORK=${WKTEST_WORK:-}
[[ "$WORK" =~ ^/.*/?wktest-isolated\.[A-Za-z0-9]{6}$ ]] && [ -d "$WORK/home/.run" ] && [ ! -L "$WORK" ] && [ -O "$WORK" ] \
  || refuse "--inner is only for this script itself (no scratch directory)"
TOKEN=$(cat "$WORK/home/.wktest-home" 2>/dev/null) && [[ "$TOKEN" =~ $TOKEN_FORM ]] \
  || refuse "the scratch directory has no valid token"
OWN=$(namespaces) && mapfile -t OWN <<< "$OWN" || refuse "cannot read this namespace's ids"
mapfile -t HOSTNS 2>/dev/null < "$WORK/host-ns" || refuse "the host's namespace ids are missing"
for k in 0 1 2; do
  [[ "${HOSTNS[$k]:-}" =~ ^${OWN[$k]%%:*}:\[[0-9]+\]$ ]] || refuse "the host's namespace ids are missing or malformed"
  [ "${OWN[$k]}" != "${HOSTNS[$k]}" ] || refuse "not in a new ${OWN[$k]%%:*} namespace"
done
[ $$ = 1 ] || refuse "not the first process of a new PID namespace"
GSHOME=$(getent passwd "$(id -u)" | cut -d: -f6) && [[ "$GSHOME" =~ ^/.+ ]] && [ -d "$GSHOME" ] \
  || refuse "cannot find the home folder to cover ('${GSHOME:-}')"
if [ -n "$WPE_ROOT" ]; then
  for d in usr/lib/x86_64-linux-gnu usr/bin usr/share/glib-2.0; do
    mount -t overlay overlay -o "lowerdir=$WPE_ROOT/$d:/$d" "/$d" || refuse "cannot overlay /$d"
  done
fi
mount --bind "$WORK/home" "$GSHOME" || refuse "cannot mount the disposable home over $GSHOME"
# Inputs under /tmp (this checkout, the GNUstep root, the WPE root) would
# vanish under the private /tmp: park them in the disposable home and mount
# them back at the same paths.  The scratch directory itself is only reached
# through the disposable home from here on.
REPO=$(cd "$SCRIPT_DIR/.." && pwd -P) && [ -n "$REPO" ] || refuse "cannot find the checkout"
KEEP=()
for p in "$REPO" "${GNUSTEP_SH:+$(readlink -f "$GNUSTEP_SH" | sed 's#/System/Library/Makefiles/GNUstep.sh$##')}" "$WPE_ROOT"; do
  case "$p/" in /tmp/*) KEEP+=("$p");; esac
done
i=0
for p in "${KEEP[@]}"; do
  mkdir -p "$GSHOME/.keep/$i" && mount --bind "$p" "$GSHOME/.keep/$i" || refuse "cannot keep $p"; i=$((i+1))
done
mount -t tmpfs tmpfs /tmp || refuse "cannot mount a private /tmp"
i=0
for p in "${KEEP[@]}"; do
  mkdir -p "$p" && mount --bind "$GSHOME/.keep/$i" "$p" || refuse "cannot restore $p"; i=$((i+1))
done
[ -f "$SCRIPT_DIR/run_tests.sh" ] || refuse "run_tests.sh is not visible inside the namespace"
RUN="$GSHOME/.run"
ENVV=(env -i PATH=/usr/bin:/bin HOME="$GSHOME" USER="$(id -un)" LANG=C.UTF-8
  XDG_CACHE_HOME="$GSHOME/.cache" XDG_DATA_HOME="$GSHOME/.local/share" XDG_CONFIG_HOME="$GSHOME/.config"
  XDG_RUNTIME_DIR="$RUN" WKTEST_ISOLATED="$TOKEN"
  WKTEST_HOST_PIDNS="${HOSTNS[0]}" WKTEST_SELFTEST="$SELFTEST")
for v in GNUSTEP_SH GNUSTEP_CONFIG_FILE WKDEMO_KEEP_LOGS WKDEMO_TRACE_EVENTS WEBKIT_DEBUG; do
  [ -n "${!v:-}" ] && ENVV+=("$v=${!v}")
done
if [ "$BUS" = private ]; then
  # A bare session bus: no service activation, so no portal, gvfs or AT-SPI
  # daemons start behind the tests' back.
  cat > "$RUN/bus.conf" <<BUSCONF || refuse "cannot write the session bus's configuration"
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>unix:path=$RUN/bus</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>
BUSCONF
  dbus-daemon --config-file="$RUN/bus.conf" --nofork --nopidfile >/dev/null 2>&1 &
  for i in $(seq 50); do [ -S "$RUN/bus" ] && break; sleep 0.1; done
  [ -S "$RUN/bus" ] || refuse "the private session bus did not start"
  ENVV+=(DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN/bus")
fi
echo "# isolated: PID namespace, GNUstep home $GSHOME (disposable), private /tmp, bus $BUS${WPE_ROOT:+, WPE root $WPE_ROOT}"
: > "$GSHOME/.started" || refuse "cannot write to the disposable home"   # from here on, the exit status is run_tests.sh's
"${ENVV[@]}" bash "$SCRIPT_DIR/run_tests.sh" ${TESTS:+"${TESTS# }"}
