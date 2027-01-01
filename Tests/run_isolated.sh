#!/bin/bash
#
# Run Tests/run_tests.sh isolated, so it is safe on a shared Linux host.
#
#   Tests/run_isolated.sh [--wpe-root DIR] [--bus private|none]
#                         [--timeout SECS] [--self-test] [TEST ...]
#                         [--offline [--offline-check]] [--exclude TEST ...]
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
#   --offline       also a new network namespace with only a private
#                   loopback, no routes, a private /run (no host sockets:
#                   resolver, avahi, system bus, session buses), and name
#                   lookups from a private hosts file only.  Every step is
#                   checked before any test starts; if one fails the run is
#                   refused (exit 2).  It never falls back to the host network.
#   --offline-check with --offline: set up and check isolation, run no tests
#   --exclude TEST  run the default list without TEST (repeatable); each
#                   must be in the default list
#
# The list that runs is checked before the namespace is made (no duplicates,
# every name has a test, exclusions exactly as asked) and after the run
# (each selected test printed its header and a result line, exactly once,
# and nothing else ran).
#
# GNUSTEP_SH (and GNUSTEP_CONFIG_FILE, for a gnustep-cli root) are passed on.
# Exit: run_tests.sh's status (0 pass, 1 failures, 2 isolation missing),
#       3 timeout, 130 interrupted, 2 if the namespace cannot be set up.
set -u
set -o pipefail
refuse() { echo "ISOLATION MISSING: $*"; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)" && [ -n "$SCRIPT_DIR" ] || refuse "cannot find the Tests folder"
SELF=$(readlink -f -- "$0") && [ -f "$SELF" ] || refuse "cannot find this script"
WPE_ROOT="" BUS=private TIMEOUT=1800 SELFTEST="" TESTS="" OFFLINE="" OFFLINE_CHECK="" EXCLUDE="" EXPECT=""
# Only this script passes --inner, as the first argument (see below).
INNER=0
[ "${1:-}" = --inner ] && { INNER=1; shift; }
while [ $# -gt 0 ]; do
  case "$1" in
    --wpe-root|--bus|--timeout|--exclude|--expect) [ $# -ge 2 ] || { echo "$1 needs a value"; exit 2; };;
  esac
  case "$1" in
    # readlink fails if a folder on the way is missing.  Going on without
    # the root would test the system's own WPE instead.
    --wpe-root) WPE_ROOT=$(readlink -f -- "$2") && [ -n "$WPE_ROOT" ] || refuse "no WPE root at '$2'"; shift 2;;
    --bus) BUS=$2; shift 2;;
    --timeout) TIMEOUT=$2; shift 2;;
    --self-test) SELFTEST=1; shift;;
    --offline) OFFLINE=1; shift;;
    # From the outer script only: the list that must run (see below).
    --expect) [ $INNER = 1 ] || { echo "--expect is internal"; exit 2; }
              [[ "$2" =~ ^[a-z0-9_]+( [a-z0-9_]+)*$ ]] || { echo "bad --expect list"; exit 2; }
              EXPECT=" $2"; shift 2;;
    --offline-check) OFFLINE_CHECK=1; shift;;
    --exclude) [[ "$2" =~ ^[a-z0-9_]+$ ]] || { echo "not a test name: '$2'"; exit 2; }
               EXCLUDE="$EXCLUDE $2"; shift 2;;
    -*) echo "unknown option $1"; exit 2;;
    *) [[ "$1" =~ ^[a-z0-9_]+$ ]] || { echo "not a test name: '$1'"; exit 2; }
       TESTS="$TESTS $1"; shift;;
  esac
done
if [ -n "$OFFLINE_CHECK" ]; then
  [ -n "$OFFLINE" ] || { echo "--offline-check needs --offline"; exit 2; }
  # It checks isolation and nothing else: it can't be given tests to run.
  [ -z "$TESTS$EXCLUDE$SELFTEST" ] || { echo "--offline-check runs no tests: don't name tests, --exclude or --self-test"; exit 2; }
fi
# The ids of this process's PID, mount, user (and, offline, network)
# namespaces, one per line.
namespaces() {
  local k id
  for k in pid mnt user ${OFFLINE:+net}; do
    id=$(readlink /proc/self/ns/$k 2>/dev/null) && [[ "$id" =~ ^$k:\[[0-9]+\]$ ]] || return 1
    echo "$id"
  done
}
TOKEN_FORM='^[0-9a-f]{32}$'

if [ $INNER = 0 ]; then
  for t in unshare setpriv mount Xvfb timeout ${OFFLINE:+ip getent}; do command -v "$t" >/dev/null || refuse "$t is not installed"; done
  # ---- the test list: resolved and checked before anything starts ----
  # Names were checked as literals ([a-z0-9_]+) when parsed, so the
  # unquoted word splitting below can't glob or expand anything.
  DEFAULT=$(sed -n '/^TESTS="\${1:-/,/}"$/p' "$SCRIPT_DIR/run_tests.sh" \
            | sed 's/^TESTS="\${1:-//; s/}"$//; s/\\$//' | tr -s ' \t' '\n' | sed '/^$/d')
  [ -n "$DEFAULT" ] || refuse "cannot read run_tests.sh's default test list"
  ! printf '%s\n' $DEFAULT | grep -vqE '^[a-z0-9_]+$' || refuse "run_tests.sh's default list has a name that isn't [a-z0-9_]+"
  dups() { printf '%s\n' $1 | sort | uniq -d; }
  [ -z "$(dups "$DEFAULT")" ] || refuse "run_tests.sh's default list repeats: $(dups "$DEFAULT" | tr '\n' ' ')"
  [ -z "$(dups "$TESTS")" ] || refuse "a test is named twice: $(dups "$TESTS" | tr '\n' ' ')"
  [ -z "$(dups "$EXCLUDE")" ] || refuse "--exclude repeats: $(dups "$EXCLUDE" | tr '\n' ' ')"
  # PASSED is what run_tests.sh is given; EXPECT is what must run.  With no
  # names and no --exclude run_tests.sh gets no list, exactly as before,
  # and EXPECT is its default list.
  PASSED="$TESTS"
  if [ -n "$EXCLUDE" ]; then
    [ -z "$TESTS" ] || refuse "--exclude works on the default list; don't name tests as well"
    for x in $EXCLUDE; do printf '%s\n' $DEFAULT | grep -qxF -- "$x" || refuse "--exclude $x: not in the default list"; done
    PASSED=" $(printf '%s\n' $DEFAULT | grep -vxF -f <(printf '%s\n' $EXCLUDE) | tr '\n' ' ')"
    # Exactly the exclusions, nothing else, went missing, and nothing came in.
    [ "$(comm -23 <(printf '%s\n' $DEFAULT | sort) <(printf '%s\n' $PASSED | sort))" = "$(printf '%s\n' $EXCLUDE | sort)" ] \
      && [ -z "$(comm -13 <(printf '%s\n' $DEFAULT | sort) <(printf '%s\n' $PASSED | sort))" ] \
      || refuse "the selected list is not exactly the default list without the exclusions"
    EXPECT="$PASSED"
  elif [ -n "$TESTS" ]; then
    EXPECT="$TESTS"
  else
    EXPECT=" $(printf '%s\n' $DEFAULT | tr '\n' ' ')"
  fi
  [ -n "$OFFLINE_CHECK" ] && { PASSED=""; EXPECT=""; }
  # One space between names, none at the ends (the inner side checks the form).
  EXPECT=$(echo $EXPECT); PASSED=$(echo $PASSED)
  [ -n "$OFFLINE_CHECK" ] || [ -n "$(printf '%s' $EXPECT)" ] || refuse "no tests selected"
  for t in $EXPECT; do
    case "$t" in selftest_fail|selftest_hang) [ -n "$SELFTEST" ] || refuse "$t needs --self-test"; continue;; esac
    grep -q "^test_$t() {" "$SCRIPT_DIR/run_tests.sh" || refuse "no such test: $t"
  done
  echo "# default list: $(printf '%s\n' $DEFAULT | wc -l) tests"
  [ -z "$EXCLUDE" ] || echo "# excluded:${EXCLUDE}"
  echo "# selected ($(printf '%s\n' $EXPECT | sed '/^$/d' | wc -l)):${EXPECT:- none}"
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
    setpriv --pdeathsig KILL unshare -Urmpf${OFFLINE:+n} --propagation private --mount-proc --kill-child \
    "$0" --inner ${WPE_ROOT:+--wpe-root "$WPE_ROOT"} --bus "$BUS" ${SELFTEST:+--self-test} \
    ${OFFLINE:+--offline} ${OFFLINE_CHECK:+--offline-check} ${EXPECT:+--expect "${EXPECT# }"} $PASSED &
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
for k in $(seq 0 $(( ${#OWN[@]} - 1 ))); do
  [[ "${HOSTNS[$k]:-}" =~ ^${OWN[$k]%%:*}:\[[0-9]+\]$ ]] || refuse "the host's namespace ids are missing or malformed"
  [ "${OWN[$k]}" != "${HOSTNS[$k]}" ] || refuse "not in a new ${OWN[$k]%%:*} namespace"
done
[ $$ = 1 ] || refuse "not the first process of a new PID namespace"
[ ${#OWN[@]} = ${#HOSTNS[@]} ] || refuse "the host's and this namespace's id lists differ in length"

if [ -n "$OFFLINE" ]; then
  off() { refuse "offline isolation failed: $*"; }
  # 0. Inherited descriptors: nothing from outside but stdin, stdout and
  #    stderr (and bash's own handle on this script) may stay open, and
  #    none of those may be a socket.  No command substitution, pipe or
  #    subshell here: any of them would open a descriptor of its own and
  #    the check would see it.  A glob's directory handle is closed before
  #    the loop body runs, so an entry that no longer exists is skipped.
  FDDIR=/proc/$$/fd
  [ -d "$FDDIR" ] && [ -r "$FDDIR" ] && [ -x "$FDDIR" ] || off "cannot read $FDDIR"
  shopt -s nullglob
  n=0
  for p in "$FDDIR"/*; do                       # pass 1: close all but 0-2, 255
    n=$((n+1)); fd=${p##*/}
    case $fd in
      0|1|2|255) ;;
      *[!0-9]*) off "unexpected entry in $FDDIR: $fd";;
      *) eval "exec $fd>&-" 2>/dev/null;;
    esac
  done
  [ $n -ge 3 ] || off "the listing of $FDDIR found $n entries, not even stdin, stdout and stderr"
  seen=""
  for p in "$FDDIR"/*; do                       # pass 2: what is left
    fd=${p##*/}
    # -L tests the descriptor's own link, so an open file that was deleted,
    # or one whose target can't be reached, still counts.
    [ -L "$p" ] || continue                     # the glob's own handle, gone
    case $fd in
      0|1|2) seen="$seen $fd"; [ ! -S "$p" ] || off "descriptor $fd is a socket";;
      255) [ "$p" -ef "$SELF" ] || off "descriptor 255 is not this script";;
      *) off "descriptor $fd is still open";;
    esac
  done
  [ "$seen" = " 0 1 2" ] || off "stdin, stdout and stderr are not all open (found:${seen:- none})"
  shopt -u nullglob
  # 1. Mounts stay in this namespace: no mount here may propagate to the host.
  mount --make-rprivate / || off "cannot make the mounts private"
  awk '{for (i = 7; $i != "-"; i++) if ($i ~ /^shared:/) { print $5; bad = 1 }} END {exit bad}' /proc/self/mountinfo >/dev/null \
    || off "a mount is still shared with the host: $(awk '{for (i = 7; $i != "-"; i++) if ($i ~ /^shared:/) print $5}' /proc/self/mountinfo | head -3 | tr '\n' ' ')"
  case "$WORK/" in /run/*|/var/run/*) off "the scratch directory $WORK is under /run, which is masked";; esac
  # 2. No host sockets: a private /run hides the resolver (nss-resolve's
  #    varlink socket), avahi, nscd, the system bus, and every session bus
  #    under /run/user.  /var/run is the same folder, or is masked too.
  mount -t tmpfs -o mode=755 tmpfs /run || off "cannot mount a private /run"
  mkdir -p /run/lock || off "cannot make /run/lock"
  if [ "$(readlink -f /var/run)" != /run ]; then
    mount -t tmpfs -o mode=755 tmpfs /var/run || off "cannot mount a private /var/run"
  fi
  for s in /run/systemd/resolve/io.systemd.Resolve /run/avahi-daemon/socket /run/nscd/socket \
           /run/dbus/system_bus_socket "/run/user/$(id -u)/bus" /var/run/dbus/system_bus_socket; do
    [ ! -e "$s" ] || off "$s is still reachable"
  done
  # 3. Name lookups from a private hosts file only.
  printf 'hosts: files\nnetworks: files\n' > "$WORK/nsswitch.conf" || off "cannot write nsswitch.conf"
  printf '127.0.0.1 localhost wktest-offline-v4.test\n::1 localhost wktest-offline-v6.test\n' > "$WORK/hosts" \
    || off "cannot write hosts"
  mount --bind "$WORK/nsswitch.conf" /etc/nsswitch.conf || off "cannot cover /etc/nsswitch.conf"
  mount --bind "$WORK/hosts" /etc/hosts || off "cannot cover /etc/hosts"
  [ "$(sed -n 's/^hosts:[[:space:]]*//p' /etc/nsswitch.conf)" = files ] || off "the hosts line is not 'files'"
  # 4. A private loopback, nothing else, and no route out (both families).
  #    Each command's own status is checked apart from what it reports, so
  #    a failing command can't pass for an empty table or "unreachable".
  ip link set lo up || off "cannot bring up the private loopback"
  links=$(ip -o link show) || off "ip link show failed"
  [ "$(printf '%s\n' "$links" | awk -F': ' '{print $2}')" = lo ] || off "interfaces other than lo: $(printf '%s\n' "$links" | awk -F': ' '{print $2}' | tr '\n' ' ')"
  r4=$(ip -4 route show table main) || off "ip -4 route show failed"
  [ -z "$r4" ] || off "an IPv4 route exists: $(printf '%s\n' "$r4" | head -1)"
  r6=$(ip -6 route show table main) || off "ip -6 route show failed"
  [ -z "$(printf '%s\n' "$r6" | grep -v '^::1 dev lo ' | sed '/^$/d')" ] || off "an IPv6 route exists: $(printf '%s\n' "$r6" | grep -v '^::1 dev lo ' | head -1)"
  unreachable() {   # exit status non-zero AND the kernel's own "unreachable"
    local out rc
    out=$(ip "$1" route get "$2" 2>&1); rc=$?
    [ $rc != 0 ] || off "$2 is routable: $out"
    printf '%s' "$out" | grep -q 'Network is unreachable' || off "ip route get $2 failed for another reason (exit $rc): $out"
  }
  unreachable -4 192.0.2.1      # TEST-NET-1
  unreachable -6 2001:db8::1    # documentation range
  # 5. Controls, only now that nothing can leave.  gethostbyname-style
  #    lookups (getent hosts) aren't filtered by AI_ADDRCONFIG; the
  #    getaddrinfo ones are, with only a loopback, so they use -A.
  getent --help 2>&1 | grep -q -- '--no-addrconfig' || off "getent has no -A (--no-addrconfig); the getaddrinfo controls can't be made reliable"
  want() {   # want EXPECTED-FIRST-ADDRESS getent-args...
    local exp=$1 out rc; shift
    out=$(getent "$@"); rc=$?
    [ $rc = 0 ] || off "positive control 'getent $*' exited $rc, not 0"
    [ "$(printf '%s\n' "$out" | awk 'NR==1{print $1}')" = "$exp" ] || off "positive control 'getent $*' gave '$(printf '%s' "$out" | head -1)', not $exp"
  }
  want 127.0.0.1 hosts wktest-offline-v4.test
  want ::1       hosts wktest-offline-v6.test
  want 127.0.0.1 -A ahostsv4 wktest-offline-v4.test
  want ::1       -A ahostsv6 wktest-offline-v6.test
  for args in "hosts" "-A ahostsv4" "-A ahostsv6" "ahostsv4" "ahostsv6"; do
    getent $args this-host-does-not-exist-12345.invalid >/dev/null 2>&1; rc=$?
    [ $rc = 2 ] || off "negative control 'getent $args' exited $rc, not 2 (not found)"
  done
  echo "# offline: network namespace $(readlink /proc/self/ns/net), lo only, no routes (v4/v6), private /run, hosts from a private file; controls passed"
  [ -z "$OFFLINE_CHECK" ] || { echo "==== offline isolation checked; no tests run ===="; exit 0; }
fi
# Past this point tests start: never for --offline-check, whatever happened above.
[ -z "$OFFLINE_CHECK" ] || refuse "--offline-check reached the test stage"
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
"${ENVV[@]}" bash "$SCRIPT_DIR/run_tests.sh" ${TESTS:+"${TESTS# }"} 2>&1 | tee "$RUN/out"
ST=("${PIPESTATUS[@]}"); RC=${ST[0]}
[ "${ST[1]}" = 0 ] || { echo "LIST CHECK: tee exited ${ST[1]}; the log is incomplete"; [ $RC = 0 ] && RC=1; }
# The list that ran is exactly EXPECT: each selected test printed one header
# and one result, no other header or result appears, and every result is an
# explicit pass or fail with at least one check.  A test with no result
# counts as failed, never skipped; for exit 0 every result must be a pass.
BAD=0
name='[a-z0-9_]+'
got_h=$(grep -oxE "\[test_$name\]" "$RUN/out" | sed 's/^\[test_//; s/\]$//' | sort)
got_r=$(grep -oE "^RESULT test_$name: " "$RUN/out" | sed 's/^RESULT test_//; s/: $//' | sort)
want_l=$(printf '%s\n' $EXPECT | sed '/^$/d' | sort)
[ -n "$want_l" ] || { echo "LIST CHECK: no tests were expected"; BAD=1; }
[ "$got_h" = "$want_l" ] || { echo "LIST CHECK: headers differ from the selected list:"; diff <(echo "$want_l") <(echo "$got_h") | grep '^[<>]'; BAD=1; }
[ "$got_r" = "$want_l" ] || { echo "LIST CHECK: results differ from the selected list:"; diff <(echo "$want_l") <(echo "$got_r") | grep '^[<>]'; BAD=1; }
bad_r=$(grep '^RESULT test_' "$RUN/out" | grep -vE "^RESULT test_$name: (pass|fail) \([1-9][0-9]* checks\)$" || true)
[ -z "$bad_r" ] || { echo "LIST CHECK: results without an explicit pass/fail and checks: $bad_r"; BAD=1; }
if [ $RC = 0 ] && grep -qE "^RESULT test_$name: fail " "$RUN/out"; then
  echo "LIST CHECK: run_tests.sh exited 0 with a failed test"; BAD=1
fi
[ $BAD = 0 ] || { echo "==== list check failed ===="; [ $RC = 0 ] && RC=1; }
exit $RC
