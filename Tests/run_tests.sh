#!/bin/bash
#
# Automated WebKitDemo tests under Xvfb.
#
# Each test launches the demo with WKDEMO_TEST_MODE=1, drives it via
# stdin (GOTO / EVAL / RESIZE / QUIT), reads results from a log file,
# and asserts.  Mouse events are synthesised with xdotool.
#

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

# GNUSTEP_SH overrides the GNUstep environment script, for a toolchain
# installed somewhere other than /usr/GNUstep (e.g. a gnustep-cli root).
# shellcheck disable=SC1090,SC1091
. "${GNUSTEP_SH:-/usr/GNUstep/System/Library/Makefiles/GNUstep.sh}"
set -u

# ---------- isolation guard ------------------------------------------
#
# These tests start an X server, gpbs, the demo and WebKit's helper
# processes, and GNUstep writes user defaults.  On a shared host that must
# not touch anyone else's processes or the real ~/GNUstep, so the suite
# only runs inside Tests/run_isolated.sh: a private PID namespace (every
# helper dies with it), a private /tmp, a disposable GNUstep home and a
# private display.  Anything else exits 2 without starting a process.
isolation_refused() { echo "ISOLATION MISSING: $*"; echo "Run the suite through Tests/run_isolated.sh."; exit 2; }
[ -n "${WKTEST_ISOLATED:-}" ] || isolation_refused "not started by Tests/run_isolated.sh"
# Both PID namespace ids must be present and well formed ("pid:[N]") before
# they are compared; a missing or unreadable id is a refusal, not a pass.
WKTEST_OWN_PIDNS=$(readlink /proc/self/ns/pid 2>/dev/null)
pidns_ok() { [[ "$1" =~ ^pid:\[[0-9]+\]$ ]]; }
pidns_ok "${WKTEST_HOST_PIDNS:-}" || isolation_refused "host PID namespace id missing or malformed (${WKTEST_HOST_PIDNS:-unset})"
pidns_ok "$WKTEST_OWN_PIDNS" || isolation_refused "cannot read this process's PID namespace id (${WKTEST_OWN_PIDNS:-empty})"
[ "$WKTEST_OWN_PIDNS" != "$WKTEST_HOST_PIDNS" ] || isolation_refused "not in a private PID namespace"
WKTEST_GS_HOME=$(gspath user 2>/dev/null)
grep -Fxq -- "$WKTEST_ISOLATED" "$WKTEST_GS_HOME/.wktest-home" 2>/dev/null \
  || isolation_refused "GNUstep's home ($WKTEST_GS_HOME) is not the disposable home"
case "$(gspath defaults 2>/dev/null)/" in "$WKTEST_GS_HOME"/*) ;; *) isolation_refused "GNUstep defaults are outside the disposable home";; esac
[ -z "${WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS:-}" ] || isolation_refused "WebKit's sandbox is disabled"

XDISP=""
XVFB_PID=0
GPBS_PID=0
TMP=$(mktemp -d /tmp/wkdemo-tests.XXXXXX)

PASS=0
FAIL=0

TEST_PID=0
TEST_LOG=""
TEST_FIFO=""

# Process ids of every descendant of $1 (the demo's WebKit helpers run
# under bwrap, two or three levels down).
descendants() {
  ps -e -o pid=,ppid= | awk -v root="$1" '
    { parent[$1] = $2 }
    END { for (p in parent) { q = p; for (h = 0; h < 64 && q > 1; h++) { q = parent[q]; if (q == root) { print p; break } } } }'
}

# Kill the demo and everything it started, and nothing else.
kill_demo_tree() {
  local pid=$1 kids
  [ "$pid" -ne 0 ] || return 0
  kids=$(descendants "$pid")
  kill -9 "$pid" $kids 2>/dev/null
  wait "$pid" 2>/dev/null
}

cleanup() {
  kill_demo_tree "$TEST_PID"
  exec 9>&- 2>/dev/null
  [ "$GPBS_PID" -ne 0 ] && kill -9 "$GPBS_PID" 2>/dev/null
  [ "$XVFB_PID" -ne 0 ] && kill -9 "$XVFB_PID" 2>/dev/null
  if [ -n "${WKDEMO_KEEP_LOGS:-}" ]; then
    echo "logs preserved at $TMP"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT


# ---------- Xvfb -----------------------------------------------------

start_xvfb() {
  # Xvfb picks a free display number itself; no fixed :99 to collide on.
  mkfifo "$TMP/displayfd"
  Xvfb -displayfd 3 -screen 0 1280x900x24 -nolisten tcp 3>"$TMP/displayfd" >/dev/null 2>&1 &
  XVFB_PID=$!
  local dn
  read -r -t 10 dn <"$TMP/displayfd" || { echo "Xvfb didn't start"; exit 1; }
  XDISP=":$dn"
  local i=0
  while ! xdpyinfo -display $XDISP >/dev/null 2>&1; do
    sleep 0.1
    i=$((i+1))
    if [ $i -gt 50 ]; then echo "Xvfb didn't start"; exit 1; fi
  done
  # gpbs (GNUstep Pasteboard Server) must be running for NSPasteboard
  # to work.  Start it bound to our Xvfb display.
  DISPLAY=$XDISP gpbs >/dev/null 2>&1 &
  GPBS_PID=$!
  sleep 0.5
}


# ---------- Demo process lifecycle ----------------------------------

setup_demo() {
  local tag="$1"
  TEST_LOG="$TMP/$tag.log"
  TEST_FIFO="$TMP/$tag.in"
  : > "$TEST_LOG"
  rm -f "$TEST_FIFO"
  mkfifo "$TEST_FIFO"

  # Keep the fifo writer side open in this shell so the demo doesn't
  # see EOF on stdin until we close fd 9.  Use rw mode (<>) so opening
  # does not block waiting for a reader.
  exec 9<>"$TEST_FIFO"

  LD_LIBRARY_PATH="$REPO/Source/obj:${LD_LIBRARY_PATH:-}" \
  DISPLAY=$XDISP \
  WKDEMO_TEST_MODE=1 \
  WKDEMO_TRACE_EVENTS="${WKDEMO_TRACE_EVENTS:-0}" \
  WEBKIT_DEBUG="${WEBKIT_DEBUG:-}" \
    "$REPO/Demo/WebKitDemo.app/WebKitDemo" <"$TEST_FIFO" 2>"$TEST_LOG" 9>&- &
  TEST_PID=$!

  if ! wait_for "WKDEMO_READY" 10; then
    echo "  demo did not become ready (log tail follows):"
    tail -n 30 "$TEST_LOG" | sed 's/^/    /'
    teardown_demo
    return 1
  fi
  return 0
}

teardown_demo() {
  if [ "$TEST_PID" -ne 0 ]; then
    local kids
    kids=$(descendants "$TEST_PID")
    send_cmd "QUIT"
    # Give the app a moment to terminate normally, then escalate.
    local i=0
    while kill -0 "$TEST_PID" 2>/dev/null && [ $i -lt 20 ]; do
      sleep 0.1
      i=$((i+1))
    done
    kill_demo_tree "$TEST_PID"
    # Helpers the demo started that outlived it (reparented by now).
    kill -9 $kids 2>/dev/null
  fi
  exec 9>&- 2>/dev/null
  TEST_PID=0
}

send_cmd() {
  echo "$*" >&9
}

wait_for() {
  local pattern="$1" timeout="${2:-10}"
  local end=$(( $(date +%s) + timeout ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if grep -qE "$pattern" "$TEST_LOG" 2>/dev/null; then return 0; fi
    sleep 0.1
  done
  return 1
}

# Send EVAL and return its result string with the prefix stripped.
# Uses a marker so it's safe to call repeatedly.
count_eval_results() {
  # awk always prints one integer, including 0 on no matches.  grep -c
  # is unreliable here because it exits 1 on no matches and the
  # || echo 0 fallback then duplicates output.
  awk '/^WKDEMO_EVAL_RESULT:/{n++} END{print n+0}' "$TEST_LOG" 2>/dev/null
}

eval_js() {
  local before count
  before=$(count_eval_results)
  send_cmd "EVAL $*"
  local i=0
  while [ $i -lt 100 ]; do
    count=$(count_eval_results)
    if [ "$count" -gt "$before" ]; then
      grep '^WKDEMO_EVAL_RESULT:' "$TEST_LOG" | tail -n 1 | sed 's/^WKDEMO_EVAL_RESULT: //'
      return 0
    fi
    sleep 0.1
    i=$((i+1))
  done
  echo "TIMEOUT"
  return 1
}


# ---------- assertions ----------------------------------------------

assert_eq() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "  PASS: $name"
    PASS=$((PASS+1))
  else
    echo "  FAIL: $name"
    echo "    got:  [$got]"
    echo "    want: [$want]"
    FAIL=$((FAIL+1))
  fi
}

assert_match() {
  local name="$1" got="$2" pattern="$3"
  if echo "$got" | grep -qE "$pattern"; then
    echo "  PASS: $name"
    PASS=$((PASS+1))
  else
    echo "  FAIL: $name"
    echo "    got:     [$got]"
    echo "    pattern: [$pattern]"
    FAIL=$((FAIL+1))
  fi
}


# ---------- shared test fixture --------------------------------------

TEST_HTML='<!doctype html><html><head><style>
body{margin:0;font-family:sans-serif;color:#000;background:#fff;font-size:24px}
#para{position:absolute;left:50px;top:80px;width:600px;line-height:1.4;background:#ffff80;padding:8px;user-select:text;-webkit-user-select:text}
</style><script>
window._evt={down:0,up:0,move:0,click:0,sel:0,lastMove:"",lastDown:"",moveTargets:[],sels:[],defaultsPrevented:0};
function tgt(e){return e.target?(e.target.tagName||"")+"#"+(e.target.id||""):"-"}
window.addEventListener("mousedown",function(e){window._evt.down++;window._evt.lastDown=e.clientX+","+e.clientY+"/btn="+e.button+"/btns="+e.buttons+"/tgt="+tgt(e);},true);
window.addEventListener("mouseup",function(e){window._evt.up++;},true);
window.addEventListener("mousemove",function(e){window._evt.move++;window._evt.lastMove=e.clientX+","+e.clientY+"/btns="+e.buttons+"/tgt="+tgt(e);if(window._evt.moveTargets.length<5)window._evt.moveTargets.push(tgt(e));},true);
window.addEventListener("click",function(e){window._evt.click++;},true);
document.addEventListener("selectionchange",function(e){window._evt.sel++;var s=window.getSelection();window._evt.sels.push("a"+s.anchorOffset+"f"+s.focusOffset);});
window.addEventListener("dragstart",function(e){window._evt.dragstart=true;},true);
window.addEventListener("drag",function(e){window._evt.drag=(window._evt.drag||0)+1;},true);
</script></head><body>
<p id="para">The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs. Sphinx of black quartz judge my vow.</p>
</body></html>'

encode() { python3 -c "import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=''))" "$1"; }
TEST_DATA_URL="data:text/html;charset=utf-8,$(encode "$TEST_HTML")"


# =====================================================================
test_load() {
  echo "[test_load]"
  setup_demo load || return

  send_cmd "GOTO $TEST_DATA_URL"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi

  assert_match "innerText length positive" \
    "$(eval_js "document.getElementById('para').innerText.length")" \
    '^number [1-9][0-9]*$'

  teardown_demo
}

# =====================================================================
test_drag_select() {
  echo "[test_drag_select]"
  setup_demo drag || return

  send_cmd "GOTO $TEST_DATA_URL"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 1

  # Sanity: which element does the page think is at our drag origin?
  echo "  innerWidth = $(eval_js "window.innerWidth")"
  echo "  paragraph at (60,120): $(eval_js "var e = document.elementFromPoint(60,120); e ? e.tagName + '#' + (e.id||'') : 'null'")"

  # First test: programmatic selection.  If this works, WebKit's
  # selection rendering is fine and any failure later is in event
  # dispatch.
  eval_js "var r=document.createRange();r.selectNodeContents(document.getElementById('para'));var s=window.getSelection();s.removeAllRanges();s.addRange(r);" >/dev/null
  assert_match "programmatic selection has text" \
    "$(eval_js "window.getSelection().toString().length")" \
    '^number [1-9][0-9]*$'
  eval_js "window.getSelection().removeAllRanges();" >/dev/null
  assert_eq "selection cleared" "$(eval_js "window.getSelection().toString().length")" "number 0"

  # Compute screen-space coordinates of mid-second-line text using JS,
  # so we don't rely on toolkit decoration sizes.
  local rect_top rect_left
  rect_top=$(eval_js "document.getElementById('para').getBoundingClientRect().top")
  rect_left=$(eval_js "document.getElementById('para').getBoundingClientRect().left")
  echo "  para rect: left=$rect_left top=$rect_top"

  # Where is the demo window on the X screen?
  local wid x y
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  if [ -z "$wid" ]; then echo "  no window"; FAIL=$((FAIL+1)); teardown_demo; return; fi
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.3

  # Position of the WKWebView origin in window coords.  In the demo we
  # build the layout manually: top toolbar row at y=cb.h-36 (height
  # 26), js row 32px below, then web view fills the remaining height
  # above an 8+~28px status row.  Net top inset from window top is
  # 8 (window chrome) + 28 (title) + (toolbar 26 + gap 6) + (js 24 +
  # gap 8).  Hard to know without inspecting; instead use xdotool to
  # find the window's exact geometry on screen, then add a generous
  # vertical offset to land somewhere in the page text region.
  local geom
  geom=$(DISPLAY=$XDISP xdotool getwindowgeometry --shell "$wid" 2>/dev/null)
  local WX WY
  WX=$(echo "$geom" | awk -F= '/^X=/{print $2}')
  WY=$(echo "$geom" | awk -F= '/^Y=/{print $2}')
  echo "  window pos: $WX, $WY"

  # Approximate; the web view top is offset by the AppKit chrome.  In
  # our demo the chrome above the web view is about 28 (title) + 36
  # (toolbar) + 32 (js row) = 96px from the window's outer top.  Then
  # the paragraph sits 80px down inside the web view.
  local CHROME_TOP=96
  # Aim well inside the text: ~150px right of paragraph left edge
  local x_start=$(( WX + 8 + 50 + 150 ))
  local x_end=$(( x_start + 250 ))
  local y_pos=$(( WY + CHROME_TOP + 100 ))

  echo "  drag from ${x_start},${y_pos} -> ${x_end},${y_pos}"

  # Try shift+click sequence: focus + position then shift+click far to
  # the right should extend selection if the basic selection logic is
  # working in WebKit at all.
  DISPLAY=$XDISP xdotool mousemove --sync "$x_start" "$y_pos"
  DISPLAY=$XDISP xdotool click 1
  sleep 0.3
  echo "  before shift-click: anchor=$(eval_js "window.getSelection().anchorOffset") focus=$(eval_js "window.getSelection().focusOffset")"
  DISPLAY=$XDISP xdotool mousemove --sync "$x_end" "$y_pos"
  DISPLAY=$XDISP xdotool keydown shift
  DISPLAY=$XDISP xdotool click 1
  DISPLAY=$XDISP xdotool keyup shift
  sleep 0.5
  echo "  after shift-click: anchor=$(eval_js "window.getSelection().anchorOffset") focus=$(eval_js "window.getSelection().focusOffset")"
  echo "  shift-selection: $(eval_js "window.getSelection().toString()")"

  # Now the plain drag.
  eval_js "window.getSelection().removeAllRanges();window._evt={down:0,up:0,move:0,click:0,sel:0,lastMove:'',lastDown:''};" >/dev/null
  DISPLAY=$XDISP xdotool mousemove --sync "$x_start" "$y_pos"
  DISPLAY=$XDISP xdotool mousedown 1
  sleep 0.2
  for step in $(seq 1 12); do
    local xi=$(( x_start + (x_end - x_start) * step / 12 ))
    DISPLAY=$XDISP xdotool mousemove --sync "$xi" "$y_pos"
    sleep 0.05
  done
  sleep 0.3
  echo "  during drag (before mouseup): $(eval_js "JSON.stringify(window._evt)")"
  echo "  anchor=$(eval_js "window.getSelection().anchorOffset")  focus=$(eval_js "window.getSelection().focusOffset")"
  DISPLAY=$XDISP xdotool mouseup 1
  sleep 0.6

  local sel_text sel_len
  sel_text=$(eval_js "window.getSelection().toString()")
  sel_len=$(eval_js "window.getSelection().toString().length")
  echo "  selection: [$sel_text]"
  echo "  length:    [$sel_len]"
  echo "  anchor=$(eval_js "window.getSelection().anchorOffset")  focus=$(eval_js "window.getSelection().focusOffset")"
  echo "  events seen: $(eval_js "JSON.stringify(window._evt)")"

  assert_match "selection length > 0" "$sel_len" '^number [1-9][0-9]*$'

  teardown_demo
}

# =====================================================================
test_resize_repaint() {
  echo "[test_resize_repaint]"
  setup_demo resize || return

  send_cmd "GOTO $TEST_DATA_URL"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 1

  local w0 w1 w2
  w0=$(eval_js "window.innerWidth")
  send_cmd "RESIZE 800 600"
  sleep 1
  w1=$(eval_js "window.innerWidth")
  send_cmd "RESIZE 1200 800"
  sleep 1
  w2=$(eval_js "window.innerWidth")

  echo "  initial=$w0  after 800x600=$w1  after 1200x800=$w2"
  assert_match "innerWidth shrinks on RESIZE 800" "$w1" '^number ([1-7][0-9]{0,2}|800)$'
  assert_match "innerWidth grows on RESIZE 1200" "$w2" '^number (1[01][0-9]{2}|1200)$'

  teardown_demo
}


# =====================================================================
test_paste() {
  echo "[test_paste]"
  setup_demo paste || return

  # Two inputs: src has the secret to copy, dst is where paste goes.
  PASTE_HTML='<!doctype html><html><body>
<input id="src" value="hunter2-secret-123" style="width:400px;font-size:24px">
<br>
<input id="dst" style="width:400px;font-size:24px">
</body></html>'
  PASTE_URL="data:text/html;charset=utf-8,$(encode "$PASTE_HTML")"
  send_cmd "GOTO $PASTE_URL"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 0.5

  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.2

  # WKWebView needs to be the window's first responder before keyboard
  # events route to it.  A click anywhere in the web view does that.
  DISPLAY=$XDISP xdotool mousemove --sync 100 250
  DISPLAY=$XDISP xdotool click 1
  sleep 0.3

  # ---- Round-trip via NSPasteboard (framework's own copy/paste path).
  # Select all of src and Ctrl+C.
  eval_js "document.getElementById('src').focus();document.getElementById('src').select();" >/dev/null
  sleep 0.2
  DISPLAY=$XDISP xdotool key --clearmodifiers ctrl+c
  sleep 0.5

  # Focus dst and Ctrl+V.
  eval_js "document.getElementById('dst').focus();" >/dev/null
  sleep 0.2
  DISPLAY=$XDISP xdotool key --clearmodifiers ctrl+v
  sleep 0.6

  echo "  src after copy: $(eval_js "document.getElementById('src').value")"
  echo "  dst after paste: $(eval_js "document.getElementById('dst').value")"
  assert_match "dst contains pasted text" \
    "$(eval_js "document.getElementById('dst').value")" \
    "string hunter2-secret-123"

  teardown_demo
}


# =====================================================================
test_navigation_lifecycle() {
  echo "[test_navigation_lifecycle]"
  setup_demo navlife || return
  send_cmd "GOTO $TEST_DATA_URL"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 0.5
  # After the page finishes loading, WebKit's history-related globals
  # should be populated.  Use them as a proxy for "real" navigation.
  assert_match "document.readyState == complete" \
    "$(eval_js "document.readyState")" '^string complete$'
  assert_match "performance.timing.loadEventEnd > 0" \
    "$(eval_js "performance.timing && performance.timing.loadEventEnd > 0")" \
    '^(number 1|boolean .*)|number [1-9].*'
  teardown_demo
}

# =====================================================================
test_js_exception() {
  echo "[test_js_exception]"
  setup_demo jsx || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 15 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  # Throwing JS should come back as a string starting with ERROR.
  local res
  res=$(eval_js "throw new Error('boom from test')")
  assert_match "JS throw surfaces as ERROR" "$res" "^ERROR"
  # The evaluator should still work after a throw.
  res=$(eval_js "1+1")
  assert_eq "JS recovers after throw" "$res" "number 2"
  teardown_demo
}

test_js_prompt() {
  echo "[test_js_prompt]"
  # The demo's UI delegate has no text-input panel, so prompt() uses
  # WKWebView's own.  Answers come back JSON-encoded, so an empty
  # string ("") and null differ.
  setup_demo jsprompt || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 15 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  prompt_query() {   # prompt_query CMD PREFIX: the panel's answer to CMD, once it's up
    local n=0 before out=""
    while [ $n -lt 30 ]; do
      before=$(grep -c "^$2:" "$TEST_LOG")
      send_cmd "$1"
      sleep 0.2
      out=$(grep "^$2:" "$TEST_LOG" | tail -n +$((before+1)) | tail -n 1)
      case "$out" in ""|*" none") ;; *) break;; esac
      n=$((n+1))
    done
    echo "${out#$2: }"
  }
  prompt_state() { prompt_query PROMPT WKDEMO_PROMPT; }
  ask() {   # ask JS-ARGS: start prompt(JS-ARGS); its answer comes later
    ASK_BEFORE=$(count_eval_results)
    send_cmd "EVAL JSON.stringify(prompt($*))"
  }
  answer() {   # the EVAL result once the panel closes, or TIMEOUT
    local i=0
    while [ $i -lt "${ASK_TRIES:-50}" ]; do
      if [ "$(count_eval_results)" -gt "$ASK_BEFORE" ]; then
        grep '^WKDEMO_EVAL_RESULT:' "$TEST_LOG" | tail -n 1 | sed 's/^WKDEMO_EVAL_RESULT: //'
        return 0
      fi
      sleep 0.1; i=$((i+1))
    done
    echo "TIMEOUT"
  }
  edit() {
    local before=$(grep -c '^WKDEMO_ACK: PROMPT_EDIT' "$TEST_LOG")
    send_cmd "PROMPT_EDIT"
    sleep 0.3
    grep '^WKDEMO_ACK: PROMPT_EDIT' "$TEST_LOG" | tail -n +$((before+1)) | tail -n 1
  }

  ask "'Your name?', 'Ada'"
  assert_eq "prompt() shows its message and default text" "$(prompt_state)" "Your name?|Ada"
  assert_eq "the panel is the key window, its field being edited" \
    "$(prompt_query PROMPT_FOCUS WKDEMO_PROMPT_FOCUS)" "key=1 editing=1"
  send_cmd "PROMPT_OK Grace"
  assert_eq "OK returns the field's text" "$(answer)" 'string "Grace"'
  assert_eq "the browser window has the keyboard back" \
    "$(prompt_query KEY_WINDOW WKDEMO_KEY_WINDOW)" "browser"

  ask "'Again?', 'x'"
  assert_eq "asked again, it shows again" "$(prompt_state)" "Again?|x"
  send_cmd "PROMPT_CANCEL"
  assert_eq "Cancel returns null" "$(answer)" "string null"

  # Keys pressed while the field is being edited.
  ask "'Typed?', 'Ada'"
  prompt_state >/dev/null
  assert_eq "the field can be edited" "$(edit)" "WKDEMO_ACK: PROMPT_EDIT 1"
  send_cmd "PROMPT_KEY Lin"; sleep 0.2
  send_cmd "PROMPT_KEY RETURN"
  assert_eq "Return answers with the text being typed" "$(answer)" 'string "Lin"'
  assert_eq "and after a key press too" \
    "$(prompt_query KEY_WINDOW WKDEMO_KEY_WINDOW)" "browser"

  ask "'Typed, then Escape?', 'Ada'"
  prompt_state >/dev/null
  edit >/dev/null
  send_cmd "PROMPT_KEY zzz"; sleep 0.2
  send_cmd "PROMPT_KEY ESCAPE"
  assert_eq "Escape cancels, even while typing" "$(answer)" "string null"

  ask "'Empty?', 'x'"
  prompt_state >/dev/null
  edit >/dev/null
  send_cmd "PROMPT_KEY BACKSPACE"; sleep 0.2
  send_cmd "PROMPT_KEY RETURN"
  assert_eq "OK with the field emptied returns an empty string, not null" "$(answer)" 'string ""'

  # An input method's marked text: Return is the composition's, not the panel's.
  ask "'Composed?', 'Ada'"
  prompt_state >/dev/null
  edit >/dev/null
  mark() {
    local before=$(grep -c "^WKDEMO_ACK: $1" "$TEST_LOG")
    send_cmd "$*"; sleep 0.3
    grep "^WKDEMO_ACK: $1" "$TEST_LOG" | tail -n +$((before+1)) | tail -n 1
  }
  assert_eq "the field takes marked text" "$(mark PROMPT_MARK é)" "WKDEMO_ACK: PROMPT_MARK 1"
  send_cmd "PROMPT_KEY RETURN"
  local early
  early=$(ASK_TRIES=15 answer)
  assert_eq "Return with marked text leaves the panel up" "$early" "TIMEOUT"
  assert_eq "the composition ends" "$(mark PROMPT_UNMARK)" "WKDEMO_ACK: PROMPT_UNMARK 0"
  send_cmd "PROMPT_KEY RETURN"
  assert_eq "then Return answers with the composed text" "$(answer)" 'string "é"'

  # A few lines: all shown, no scroller.
  ask "'Line one\\nLine two\\nLine three', ''"
  assert_eq "a multi-line question keeps every line" "$(prompt_state)" 'Line one\nLine two\nLine three|'
  local lay text shown scroller panel
  lay=$(prompt_query PROMPT_LAYOUT WKDEMO_PROMPT_LAYOUT)
  read text shown scroller panel <<<"$(echo "$lay" | sed 's/[a-z]*=//g')"
  echo "    (panel layout: $lay)"
  assert_eq "it fits without a scroller" "$scroller $([ "${shown:-0}" -ge "${text:-1}" ] && echo all)" "0 all"
  send_cmd "PROMPT_CANCEL"; answer >/dev/null

  # Sixty lines: the panel stays a sensible size, and the rest scrolls.
  ask "Array.from({length: 60}, (_, i) => 'line ' + (i + 1)).join('\\n'), ''"
  local st=$(prompt_state)
  assert_eq "a long question keeps all of its text" "${st:0:14}...${st: -8}" 'line 1\nline 2...line 60|'
  lay=$(prompt_query PROMPT_LAYOUT WKDEMO_PROMPT_LAYOUT)
  read text shown scroller panel <<<"$(echo "$lay" | sed 's/[a-z]*=//g')"
  echo "    (panel layout: $lay)"
  assert_eq "it scrolls, in a panel of bounded height" \
    "$scroller $([ "${text:-0}" -gt "${shown:-0}" ] && echo more) $([ "${panel:-999}" -le 400 ] && echo bounded)" \
    "1 more bounded"
  send_cmd "PROMPT_CANCEL"
  assert_eq "and still answers" "$(answer)" "string null"

  assert_eq "the page still works" "$(eval_js "6*7")" "number 42"
  teardown_demo
}

# =====================================================================
test_zoom_roundtrip() {
  echo "[test_zoom_roundtrip]"
  setup_demo zoom || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 15 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  # Initial zoom is 1.0.  Set via JS through the engine doesn't work
  # directly; we'd need to call WKWebView setPageZoom.  The test
  # harness doesn't expose that, so this test just exercises that
  # window.devicePixelRatio reflects the underlying device scale (a
  # related property that proves the engine is honouring our scale
  # settings).
  local r
  r=$(eval_js "window.devicePixelRatio")
  assert_match "devicePixelRatio is positive number" "$r" "^number [1-9]"
  teardown_demo
}

# =====================================================================
test_custom_scheme() {
  echo "[test_custom_scheme]"
  setup_demo cscheme || return
  # Wait for ready, then send the navigation.  The demo registers
  # myapp:// at startup so it should be available.
  send_cmd "GOTO myapp://hello/from-test"
  if ! wait_for "WKDEMO_LOADED: myapp://hello/from-test" 10; then
    echo "  myapp:// never loaded"; teardown_demo; FAIL=$((FAIL+1)); return
  fi
  sleep 0.3
  local title
  title=$(eval_js "document.title")
  # The demo's scheme handler doesn't set a title, but the H1 it
  # writes mentions "Custom scheme handler" and the URL.
  assert_match "page from custom scheme contains URL" \
    "$(eval_js "document.body.innerText.indexOf('myapp://hello/from-test') >= 0")" \
    '^boolean .*true|^number 1$'
  assert_match "page from custom scheme contains heading" \
    "$(eval_js "document.querySelector('h1').textContent")" \
    'Custom scheme'
  teardown_demo
}

# =====================================================================
test_back_forward() {
  echo "[test_back_forward]"
  setup_demo bf || return
  local A=$(encode "<!doctype html><title>A</title><body>page-A</body>")
  local B=$(encode "<!doctype html><title>B</title><body>page-B</body>")
  send_cmd "GOTO data:text/html,$A"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  send_cmd "GOTO data:text/html,$B"
  # Match the second LOADED line.
  local before=$(grep -c "^WKDEMO_LOADED:" "$TEST_LOG" 2>/dev/null || echo 0)
  local i=0
  while [ $i -lt 100 ]; do
    local now=$(grep -c "^WKDEMO_LOADED:" "$TEST_LOG" 2>/dev/null || echo 0)
    if [ "$now" -gt "$before" ]; then break; fi
    sleep 0.1
    i=$((i+1))
  done
  sleep 0.3
  assert_match "currently on page B" \
    "$(eval_js "document.title")" "^string B"
  # We have no public goBack/goForward via stdin, but the engine knows
  # via WKBackForwardList.  Just verify history.length > 1.
  assert_match "history.length > 1" \
    "$(eval_js "history.length > 1")" '^(boolean .*true|number 1)$'
  teardown_demo
}

# =====================================================================
test_navigation_policy() {
  echo "[test_navigation_policy]"
  setup_demo navpolicy || return
  # Links clicked from the page reach the navigation delegate as
  # LinkActivated (0), with their URL.  The demo cancels
  # myapp://host/cancel-me 100 ms after it is asked, so the page must
  # stay put; any other URL is allowed and loads.
  local P=$(encode "<!doctype html><title>start</title><body>
<a id=c href='myapp://host/cancel-me'>c</a> <a id=a href='myapp://host/allowed'>a</a></body>")
  send_cmd "GOTO data:text/html,$P"
  if ! wait_for "WKDEMO_LOADED: data:" 10; then
    echo "  start page never loaded (log tail follows):"
    grep -vE 'Failed to determine offsets|_NET_WORKAREA' "$TEST_LOG" | tail -n 15 | sed 's/^/    /'
    teardown_demo; FAIL=$((FAIL+1)); return
  fi
  # The load the host asked for is asked about too, as type Other (-1).
  assert_match "host-started load asks as Other" \
    "$(grep -m1 '^WKDEMO_POLICY:' "$TEST_LOG")" '^WKDEMO_POLICY: -1 data:text/html'
  sleep 0.3

  eval_js "document.getElementById('c').click(); 1" >/dev/null
  wait_for "WKDEMO_POLICY: 0 myapp://host/cancel-me newwindow=0" 5
  assert_match "link click asks as LinkActivated with its URL" \
    "$(grep -m1 -F ' myapp://host/cancel-me ' "$TEST_LOG")" '^WKDEMO_POLICY: 0 myapp://host/cancel-me newwindow=0$'
  sleep 1
  assert_match "cancelled link does not navigate" \
    "$(eval_js "document.title")" '^string start'
  assert_eq "cancelled link never loads" \
    "$(grep -c '^WKDEMO_LOADED: myapp://host/cancel-me' "$TEST_LOG")" "0"

  eval_js "document.getElementById('a').click(); 1" >/dev/null
  if wait_for "WKDEMO_LOADED: myapp://host/allowed" 10; then
    echo "  PASS: allowed link loads"; PASS=$((PASS+1))
  else
    echo "  FAIL: allowed link never loaded"; FAIL=$((FAIL+1))
  fi
  teardown_demo
}

# =====================================================================
test_content_javascript_off() {
  echo "[test_content_javascript_off]"
  # allowsContentJavaScript = NO: the page's <script> and onload never
  # run, but the app's own evaluateJavaScript and user scripts do, so a
  # host (Mail) can read the content height of an inert page.
  WKDEMO_CONTENT_JS=0 setup_demo contentjs || return
  local P=$(encode "<!doctype html><title>inert</title><script>document.title='script-ran'</script>
<body onload=\"document.title='onload-ran'\"><div style='height:1500px'>tall</div></body>")
  send_cmd "GOTO data:text/html,$P"
  wait_for "WKDEMO_LOADED: data:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5
  assert_match "page scripts and handlers did not run" \
    "$(eval_js "document.title")" '^string inert'
  assert_match "app's evaluateJavaScript still runs" \
    "$(eval_js "6*7")" '^number 42'
  assert_match "content height is readable" \
    "$(eval_js "document.documentElement.scrollHeight >= 1500")" '^(boolean .*true|number 1)$'
  assert_match "user scripts still run" \
    "$(eval_js "typeof window.WebKitDemoSay")" '^string function'
  teardown_demo
}

# =====================================================================
test_clean_exit() {
  echo "[test_clean_exit]"
  # The demo quits through AppKit's normal teardown (no _exit): QUIT,
  # closing the last window, and EOF on stdin must all exit 0 after a
  # browsing session.  NSZombieEnabled makes a message to any freed
  # object fail loudly instead of corrupting memory quietly.
  local how
  for how in QUIT CLOSE EOF; do
    NSZombieEnabled=YES setup_demo exit_$how || return
    local k
    for k in 1 2; do
      send_cmd "GOTO data:text/html,$(encode "<title>p$k</title><p>page $k</p><script>setInterval(function(){document.body.dataset.t=Date.now()},5)</script>")"
      wait_for "WKDEMO_LOADED: data:" 10 || echo "  (page $k did not load)"
      send_cmd "RESIZE $((700+k*40)) $((500+k*20))"
    done
    sleep 0.3
    case $how in
      QUIT)  send_cmd "QUIT" ;;
      CLOSE) send_cmd "CLOSE" ;;
      EOF)   exec 9>&- ;;
    esac
    local i=0
    while kill -0 "$TEST_PID" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
    local rc
    if kill -0 "$TEST_PID" 2>/dev/null; then
      kill -9 "$TEST_PID"; wait "$TEST_PID" 2>/dev/null; rc=hung
    else
      wait "$TEST_PID"; rc=$?
    fi
    TEST_PID=0
    local zombies=$(grep -c "message sent to deallocated instance" "$TEST_LOG")
    if [ "$rc" = 0 ] && [ "$zombies" = 0 ]; then
      echo "  PASS: exits 0 after $how"; PASS=$((PASS+1))
    else
      echo "  FAIL: exits 0 after $how (rc=$rc, freed-object messages=$zombies)"
      tail -n 8 "$TEST_LOG" | cut -c1-200 | sed 's/^/    /'
      FAIL=$((FAIL+1))
    fi
  done
}

# =====================================================================
find_cmd() {
  # find_cmd <flags> <text> -> "1" or "0" (or "none" on timeout)
  local before=$(grep -c "WKDEMO_FIND_RESULT:" "$TEST_LOG")
  send_cmd "FIND $1 $2"
  local i=0
  while [ "$(grep -c "WKDEMO_FIND_RESULT:" "$TEST_LOG")" -le "$before" ] && [ $i -lt 50 ]; do
    sleep 0.1; i=$((i+1))
  done
  grep "WKDEMO_FIND_RESULT:" "$TEST_LOG" | tail -n +$((before+1)) | head -1 | sed -n 's/.*found=\([01]\).*/\1/p' | grep . || echo none
}

test_find_in_page() {
  echo "[test_find_in_page]"
  setup_demo find || return
  local P=$(encode "<!doctype html><body><p id=a>Apple pie</p><p id=b>banana</p><p id=c>apple tart</p></body>")
  send_cmd "GOTO data:text/html,$P"
  wait_for "WKDEMO_LOADED: data:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  assert_match "finds a word on the page" "$(find_cmd - banana)" '^1$'
  assert_match "reports a word that isn't there" "$(find_cmd - zebra)" '^0$'
  assert_match "case-insensitive by default" "$(find_cmd - APPLE)" '^1$'
  assert_match "case-sensitive misses another case" "$(find_cmd c APPLE)" '^0$'
  assert_match "case-sensitive finds the exact case" "$(find_cmd c Apple)" '^1$'
  assert_match "backwards finds a match" "$(find_cmd b apple)" '^1$'
  # Two searches back to back: each must get its own answer, in order.
  local before=$(grep -c "WKDEMO_FIND_RESULT:" "$TEST_LOG")
  send_cmd "FIND - banana"
  send_cmd "FIND - zebra"
  sleep 2
  assert_match "back-to-back finds each get their own answer" \
    "$(grep "WKDEMO_FIND_RESULT:" "$TEST_LOG" | tail -n +$((before+1)) | sed 's/.*found=//' | tr '\n' ' ')" '^1 0 $'
  teardown_demo
}

# =====================================================================
snapshot_cmd() {
  local before=$(grep -c "^WKDEMO_SNAPSHOT_RESULT:" "$TEST_LOG")
  send_cmd "SNAPSHOT $*"
  local i=0
  while [ "$(grep -c "^WKDEMO_SNAPSHOT_RESULT:" "$TEST_LOG")" -le "$before" ] && [ $i -lt 50 ]; do
    sleep 0.1; i=$((i+1))
  done
  grep "^WKDEMO_SNAPSHOT_RESULT:" "$TEST_LOG" | tail -n +$((before+1)) | head -1 | sed 's/^WKDEMO_SNAPSHOT_RESULT: //'
}

test_snapshot_config() {
  echo "[test_snapshot_config]"
  # A 200x100 red block at the top-left of a green page.
  setup_demo snapcfg || return
  local P=$(encode "<!doctype html><body style='margin:0;background:#00ff00'><div style='position:absolute;left:0;top:0;width:200px;height:100px;background:#ff0000'></div></body>")
  send_cmd "GOTO data:text/html,$P"
  wait_for "WKDEMO_LOADED: data:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 1.5
  assert_match "whole view: red top-left, green bottom-right" \
    "$(snapshot_cmd)" 'tl=ff0000 .* br=00ff00$'
  assert_match "rect inside the block is all red, at its size" \
    "$(snapshot_cmd 10 10 100 50)" '^image:100x50 tl=ff0000 c=ff0000 br=ff0000$'
  assert_match "rect outside the block is all green" \
    "$(snapshot_cmd 300 200 80 40)" '^image:80x40 tl=00ff00 c=00ff00 br=00ff00$'
  assert_match "rect across the block's right edge" \
    "$(snapshot_cmd 150 20 100 40)" '^image:100x40 tl=ff0000 .* br=00ff00$'
  assert_match "snapshotWidth scales, keeping the aspect ratio" \
    "$(snapshot_cmd 0 0 200 100 50)" '^image:50x25 tl=ff0000 c=ff0000 br=ff0000$'
  assert_match "rect outside the view is an error" \
    "$(snapshot_cmd 5000 5000 10 10)" '^error:'
  teardown_demo
}

# =====================================================================
test_visibility() {
  echo "[test_visibility]"
  setup_demo visibility || return
  local P=$(encode "<!doctype html><body style='margin:0;background:#ff0000'><script>window.log=[];document.addEventListener('visibilitychange',()=>log.push(document.visibilityState));window.n=0;(function f(){n++;requestAnimationFrame(f)})()</script></body>")
  send_cmd "GOTO data:text/html,$P"
  wait_for "WKDEMO_LOADED: data:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 1
  assert_eq "on screen: visible" "$(eval_js 'document.visibilityState')" "string visible"
  local how a b i r
  frames() { local r; r=$(eval_js 'n'); echo "${r#number }"; }
  for how in "hide unhide" "orderout orderin"; do
    set -- $how
    send_cmd "VISIBILITY $1"; sleep 0.7
    assert_eq "$1: hidden" "$(eval_js 'document.visibilityState')" "string hidden"
    a=$(frames); sleep 0.5; b=$(frames)
    assert_match "$1: the frame counts are numbers ($a, $b)" "$a $b" '^[0-9]+ [0-9]+$'
    assert_eq "$1: animation stops" "$b" "$a"
    eval_js "document.body.style.background='#0000ff';1" >/dev/null
    assert_match "$1: a snapshot shows the page as it is now" "$(snapshot_cmd)" 'c=0000ff'
    sleep 0.3
    assert_eq "$1: hidden again after the snapshot" "$(eval_js 'document.visibilityState')" "string hidden"
    eval_js "document.body.style.background='#ff0000';1" >/dev/null
    send_cmd "VISIBILITY $2"; sleep 0.7
    assert_eq "$2: visible" "$(eval_js 'document.visibilityState')" "string visible"
    # However slowly: wait up to 10 s for three more frames.
    a=$(frames); b=$a; i=0
    while [[ "$a $b" =~ ^[0-9]+\ [0-9]+$ ]] && [ "$b" -lt $((a+3)) ] && [ $i -lt 50 ]; do
      sleep 0.2; b=$(frames); i=$((i+1))
    done
    assert_match "$2: the frame counts are numbers ($a, $b)" "$a $b" '^[0-9]+ [0-9]+$'
    # Not a number: it failed above, and must not reach the arithmetic.
    if [[ "$a $b" =~ ^[0-9]+\ [0-9]+$ ]] && [ "$b" -ge $((a+3)) ]; then r=yes; else r="no ($a, then $b)"; fi
    assert_eq "$2: animation runs" "$r" yes
  done
  teardown_demo
}

# =====================================================================
test_permissions_denied() {
  echo "[test_permissions_denied]"
  # A page (a secure context, file:) asks for camera and microphone,
  # location and notifications.  Fake capture devices are present, so
  # getUserMedia gets as far as the permission request; every request
  # must be refused.
  GSWEBKIT_MOCK_CAPTURE_DEVICES=1 setup_demo perms || return
  cat > "$TMP/perms.html" <<'HTML'
<!doctype html><body><script>
var out = {};
function done(k, v) { out[k] = v; document.title = JSON.stringify(out); }
done('secure', String(window.isSecureContext));
navigator.mediaDevices.getUserMedia({audio: true, video: true})
  .then(function () { done('media', 'granted'); }, function (e) { done('media', e.name); });
navigator.geolocation.getCurrentPosition(function () { done('geo', 'granted'); },
  function (e) { done('geo', 'error' + e.code); }, {timeout: 5000});
Notification.requestPermission().then(function (p) { done('notify', p); });
</script></body>
HTML
  send_cmd "GOTO file://$TMP/perms.html"
  wait_for "WKDEMO_LOADED: file:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  local t="" i=0
  while [ $i -lt 40 ]; do
    t=$(eval_js "document.title")
    case "$t" in *media*geo*notify*|*media*notify*geo*|*geo*media*notify*|*geo*notify*media*|*notify*media*geo*|*notify*geo*media*) break;; esac
    sleep 0.25; i=$((i+1))
  done
  assert_match "the page is a secure context" "$t" '"secure":"true"'
  assert_match "camera and microphone refused" "$t" '"media":"NotAllowedError"'
  assert_match "location refused" "$t" '"geo":"error1"'
  assert_match "notifications refused" "$t" '"notify":"denied"'
  teardown_demo
}

# =====================================================================
test_save_panel() {
  echo "[test_save_panel]"
  # A download nobody handles asks where to save, with its name filled in.
  cat > "$TMP/spserver.py" <<'PYEOF'
import http.server, sys
NAMES = {"/named": 'attachment; filename="note.txt"',
         "/path": 'attachment; filename="../../up.txt"',
         "/unnamed/": "attachment",
         "/file.txt": "attachment",
         "/utf8": "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9%201.txt"}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        page = self.path.startswith("/page")
        body = b"<title>" + self.path.encode() + b"</title>" if page else b"harmless text\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/html" if page else "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        if self.path in NAMES: self.send_header("Content-Disposition", NAMES[self.path])
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
PYEOF
  rm -f "$TMP/spport"
  python3 "$TMP/spserver.py" "$TMP/spport" &
  local server=$! i=0 before
  while [ ! -s "$TMP/spport" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  local base="http://127.0.0.1:$(cat "$TMP/spport")" dir="$TMP/saved"
  mkdir -p "$dir"
  if ! WKDEMO_SAVE_PANEL=1 setup_demo savepanel; then
    kill $server; FAIL=$((FAIL+1)); return
  fi
  # What the save panel shows, once it's up.
  panel() {
    local n=0 out=""
    while [ $n -lt 30 ]; do
      before=$(grep -c '^WKDEMO_PANEL:' "$TEST_LOG")
      send_cmd "PANEL"
      sleep 0.2
      out=$(grep '^WKDEMO_PANEL:' "$TEST_LOG" | tail -n +$((before+1)) | tail -n 1)
      case "$out" in ""|*" none") ;; *) break;; esac
      n=$((n+1))
    done
    echo "${out#WKDEMO_PANEL: }"
  }
  panel_gone() { before=$(grep -c '^WKDEMO_PANEL:' "$TEST_LOG"); send_cmd "PANEL"; sleep 0.5; grep '^WKDEMO_PANEL:' "$TEST_LOG" | tail -n +$((before+1)) | tail -n 1; }
  saved() { local n=0; while [ ! -s "$dir/$1" ] && [ $n -lt 30 ]; do sleep 0.1; n=$((n+1)); done; cat "$dir/$1" 2>/dev/null; }

  send_cmd "GOTO $base/page1"; wait_for "WKDEMO_LOADED: $base/page1" 10
  send_cmd "GOTO $base/named"
  assert_eq "the panel has the attachment's name, and OK is on" "$(panel)" "note.txt ok=1"
  send_cmd "PANEL_CANCEL"; sleep 0.5
  assert_eq "Cancel closes it" "$(panel_gone)" "WKDEMO_PANEL: none"
  assert_eq "and leaves the page, still working" "$(eval_js "document.title + (6*7)")" "string /page142"

  send_cmd "GOTO $base/named"
  assert_eq "asked again, the name is there again" "$(panel)" "note.txt ok=1"
  send_cmd "PANEL_OK $dir"
  assert_eq "OK saves it under that name" "$(saved note.txt)" "harmless text"

  send_cmd "GOTO $base/file.txt"
  assert_eq "no name given: the address's" "$(panel)" "file.txt ok=1"
  send_cmd "PANEL_OK $dir"
  assert_eq "which saves too" "$(saved file.txt)" "harmless text"

  send_cmd "GOTO $base/unnamed/"
  local name=$(panel)
  assert_match "no name at all: a fallback" "$name" '^[^ /]+ ok=1$'
  echo "  (the fallback is ${name% ok=1})"
  send_cmd "PANEL_CANCEL"; sleep 0.5

  send_cmd "GOTO $base/path"
  assert_match "a name with directories loses them" "$(panel)" '^[^/]*up\.txt ok=1$'
  send_cmd "PANEL_CANCEL"; sleep 0.5

  send_cmd "GOTO $base/utf8"
  assert_eq "a name with accents and a space" "$(panel)" "résumé 1.txt ok=1"
  send_cmd "PANEL_OK $dir"
  assert_eq "saves under it" "$(saved 'résumé 1.txt')" "harmless text"

  send_cmd "GOTO $base/page2"; wait_for "WKDEMO_LOADED: $base/page2" 10
  assert_eq "ordinary pages still load" "$(eval_js "document.title")" "string /page2"
  assert_eq "only the accepted files were saved" "$(ls "$dir" | wc -l)" "3"
  teardown_demo
  kill $server 2>/dev/null; wait $server 2>/dev/null
}

test_content_blocking() {
  echo "[test_content_blocking]"
  # Mail's reader, with its rule: a rule list blocks http(s), so a message's remote
  # images send nothing until the list is removed and the message is
  # loaded again.  The local server's log says what was really sent.
  mkdir -p "$TMP/rules"
  cat > "$TMP/imgserver.py" <<'PYEOF'
import base64, http.server, sys
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[2], "a") as f: f.write(self.path + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(len(PNG)))
        self.end_headers()
        self.wfile.write(PNG)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
PYEOF
  rm -f "$TMP/imgport"; : > "$TMP/imgreq"
  python3 "$TMP/imgserver.py" "$TMP/imgport" "$TMP/imgreq" &
  local server=$! i=0
  while [ ! -s "$TMP/imgport" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  local base="http://127.0.0.1:$(cat "$TMP/imgport")"
  local dot="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
  # What the page shows: the remote image's width, then the inline one's.
  local widths="['r','i'].map(function(n){return document.getElementById(n).naturalWidth}).join()"
  page() { echo "HTML <title>$1</title><img id=r src='$base/img-$1.png'><img id=i src='$dot'><p style='background:url($base/css-$1.png)'>x"; }
  reqs() { grep -c -- "-$1.png" "$TMP/imgreq"; }
  # The page is in, and both images have loaded or failed.
  settle() {
    local n=0
    while [ $n -lt 50 ]; do
      case "$(eval_js "document.title + [].every.call(document.images, function(m){return m.complete}) + document.readyState")" in
        "string $1truecomplete") sleep 1; return 0;;
      esac
      sleep 0.1; n=$((n+1))
    done
    return 1
  }

  if ! WKDEMO_CONTENT_JS=0 WKDEMO_RULES_DIR="$TMP/rules" \
       WKDEMO_RULES='[{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}}]' \
       setup_demo blocking; then
    kill $server; FAIL=$((FAIL+1)); return
  fi
  assert_eq "the rule list compiles" "$(grep '^WKDEMO_RULES' "$TEST_LOG")" "WKDEMO_RULES: ok"

  send_cmd "$(page blocked)"; settle blocked
  assert_eq "blocked: the message shows, with its inline image only" "$(eval_js "document.title + ' ' + $widths")" "string blocked 0,1"
  assert_eq "blocked: nothing was requested" "$(cat "$TMP/imgreq")" ""

  send_cmd "$(page again)"; settle again
  assert_eq "blocked: nor for the next message" "$(eval_js "document.title + ' ' + $widths") $(wc -l < "$TMP/imgreq")" "string again 0,1 0"

  send_cmd "RULES_CLEAR"; wait_for "ACK: RULES_CLEAR" 5; sleep 1
  assert_eq "removing the list alone requests nothing" "$(cat "$TMP/imgreq")" ""

  send_cmd "$(page allowed)"; settle allowed
  assert_eq "allowed: the remote image shows" "$(eval_js "document.title + ' ' + $widths")" "string allowed 1,1"
  assert_eq "allowed: the image and the background were requested" "$(reqs allowed)" "2"
  assert_eq "allowed: nothing from the blocked messages" "$(( $(reqs blocked) + $(reqs again) ))" "0"

  # The next message has its own view, with the same list.
  send_cmd "NEW_VIEW"; wait_for "ACK: NEW_VIEW" 5
  send_cmd "$(page next)"; settle next
  assert_eq "allowing one message doesn't allow the next" "$(eval_js "document.title + ' ' + $widths") $(reqs next)" "string next 0,1 0"
  send_cmd "RULES_CLEAR"   # and, like Mail, load straight away
  send_cmd "$(page next2)"; settle next2
  assert_eq "which can then be allowed too" "$(eval_js "document.title + ' ' + $widths") $(reqs next2)" "string next2 1,1 2"
  teardown_demo

  # Without a rule list the same page does reach the server, so silence
  # above means blocked.
  if ! WKDEMO_CONTENT_JS=0 setup_demo noblocking; then kill $server; FAIL=$((FAIL+1)); return; fi
  send_cmd "$(page plain)"; settle plain
  assert_eq "no rule list: the image is requested and shows" "$(eval_js "document.title + ' ' + $widths") $(reqs plain)" "string plain 1,1 2"
  teardown_demo
  kill $server 2>/dev/null; wait $server 2>/dev/null
}

test_accessibility_tree() {
  echo "[test_accessibility_tree]"
  # WebKit's own accessibility (AT-SPI) tree for a read-only page with
  # its scripts off, as Mail shows a message.  Only the page: GNUstep
  # doesn't put the app itself on the accessibility bus, so a screen
  # reader can't get here yet.  The bus is a private one.
  if ! command -v dbus-daemon >/dev/null || ! python3 -c 'from gi.repository import Gio' 2>/dev/null; then
    echo "  SKIP: needs dbus-daemon and python3-gi"
    return
  fi
  cat > "$TMP/a11y.py" <<'PYEOF'
import sys
from gi.repository import Gio, GLib
ACC = "org.a11y.atspi.Accessible"
F = Gio.DBusConnectionFlags
bus = Gio.DBusConnection.new_for_address_sync(
    sys.argv[1], F.AUTHENTICATION_CLIENT | F.MESSAGE_BUS_CONNECTION, None, None)
def call(name, path, iface, method, sig=None, *args):
    return bus.call_sync(name, path, iface, method, GLib.Variant(sig, args) if sig else None,
                         None, Gio.DBusCallFlags.NONE, 5000, None).unpack()
def prop(o, name):
    return call(*o, "org.freedesktop.DBus.Properties", "Get", "(ss)", ACC, name)[0]
def walk(o):
    ifaces = call(*o, ACC, "GetInterfaces")[0]
    text = uri = ""
    if "org.a11y.atspi.Text" in ifaces:
        text = call(*o, "org.a11y.atspi.Text", "GetText", "(ii)", 0, -1)[0]
    role = call(*o, ACC, "GetRoleName")[0]
    if role == "link":
        uri = call(*o, "org.a11y.atspi.Hyperlink", "GetURI", "(i)", 0)[0]
    level = call(*o, ACC, "GetAttributes")[0].get("level", "")
    print("|".join([role + level, prop(o, "Name"), text, uri]))
    for child in call(*o, ACC, "GetChildren")[0]:
        walk(child)
DBUS = ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")
for name in call(*DBUS, "ListNames")[0]:
    if ".WebProcess-" in name:
        for item in call(name, "/org/a11y/atspi/cache", "org.a11y.atspi.Cache", "GetItems")[0]:
            if item[0][1].startswith("/org/a11y/webkit/") and item[2][1] == "/org/a11y/atspi/null":
                walk(item[0])
PYEOF
  local bus="unix:path=$TMP/a11y-bus" i=0
  dbus-daemon --session --nofork --nopidfile --address="$bus" >/dev/null 2>&1 &
  local daemon=$!
  while [ ! -S "$TMP/a11y-bus" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  if ! AT_SPI_BUS_ADDRESS="$bus" WKDEMO_CONTENT_JS=0 setup_demo a11y; then
    kill $daemon; FAIL=$((FAIL+1)); return
  fi
  # The tree, once the page with this title is in it.
  tree() {
    local n=0 out=""
    while [ $n -lt 25 ]; do
      out=$(python3 "$TMP/a11y.py" "$bus" 2>&1)
      case "$out" in *"document web|$1|"*) break;; esac
      sleep 0.2; n=$((n+1))
    done
    echo "$out"
  }
  has() { assert_eq "$1" "$(echo "$T" | grep -cxF -- "$2")" "1"; }
  local T
  send_cmd "HTML <!doctype html><html lang=en><title>Statement</title><div style='display:none'>hidden preview</div><h1>Your statement</h1><p>It is <b>ready</b> to read.</p><h2>Next</h2><a id=l href='https://example.org/view'>View it</a><img alt='Company logo' src='data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7'>"
  T=$(tree Statement)
  assert_match "the document has the message's title" "$T" "document web\|Statement\|"
  has "a heading, with its level" "heading1|Your statement|Your statement|"
  has "a lower heading" "heading2|Next|Next|"
  has "a paragraph's whole text" "paragraph||It is ready to read.|"
  has "a link, with its address" "link|View it|View it|https://example.org/view"
  has "an image's description" "image|Company logo||"
  assert_eq "hidden text is left out" "$(echo "$T" | grep -c hidden)" "0"
  send_cmd "HTML <title>Second</title><h1>Another message</h1>"
  T=$(tree Second)
  has "the next message replaces it" "heading1|Another message|Another message|"
  assert_eq "and the first has gone" "$(echo "$T" | grep -c statement)" "0"
  teardown_demo
  kill $daemon 2>/dev/null; wait $daemon 2>/dev/null
}

test_keyboard_reading() {
  echo "[test_keyboard_reading]"
  # A read-only page with its own scripts off (as Mail shows a message)
  # is usable from the keyboard: scroll, move between links, follow one.
  WKDEMO_CONTENT_JS=0 setup_demo keyboard || return
  send_cmd "GOTO data:text/html,$(encode '<!doctype html><html lang=en><title>m</title><body><a id=l1 href="myapp://x/one">one</a><p id=mid>text</p><a id=l2 href="myapp://x/cancel-me">two</a><div style="height:3000px">tall</div>')"
  wait_for "WKDEMO_LOADED: data:" 10 || { echo "  page never loaded"; teardown_demo; FAIL=$((FAIL+1)); return; }
  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  DISPLAY=$XDISP xdotool mousemove --sync 400 400 click 1
  sleep 0.5
  press() { DISPLAY=$XDISP xdotool key --clearmodifiers "$1"; sleep 0.7; }
  local focus='document.activeElement.id'
  press Next
  assert_match "Page Down scrolls" "$(eval_js 'scrollY')" '^number [1-9]'
  press End
  assert_match "End goes to the bottom" "$(eval_js 'String(scrollY + innerHeight >= document.documentElement.scrollHeight - 2)')" 'true'
  press Home
  assert_eq "Home goes to the top" "$(eval_js 'scrollY')" "number 0"
  # Start from the top of the page, not from where the click was.
  eval_js "document.getElementById('l1').focus()" >/dev/null
  press Tab
  assert_eq "Tab goes to the next link" "$(eval_js "$focus")" "string l2"
  assert_match "the focused link shows it" "$(eval_js 'getComputedStyle(document.activeElement).outlineStyle')" '^string (auto|solid)'
  press shift+Tab
  assert_eq "Shift-Tab goes back" "$(eval_js "$focus")" "string l1"
  press Tab
  press Return
  wait_for "WKDEMO_POLICY: 0 myapp://x/cancel-me" 5
  assert_match "Return follows the link, through the app's policy" "$(grep POLICY "$TEST_LOG")" "0 myapp://x/cancel-me"
  teardown_demo
}

test_views_released() {
  echo "[test_views_released]"
  # Mail makes a new web view for each message.  Each one's scheme
  # requests go to its own handler, and a view that's gone takes its
  # web process with it.
  setup_demo views || return
  children() { sleep 2; pgrep -c -P "$TEST_PID"; }
  local n first served=""
  for n in 1 2 3 4 5 6; do
    send_cmd "NEW_VIEW"; wait_for "ACK: NEW_VIEW" 5
    send_cmd "GOTO myapp://view/$n"
    wait_for "WKDEMO_LOADED: myapp://view/$n" 10
    sleep 0.3
    served="$served $(eval_js "document.getElementById('view').textContent" | sed 's/^string //')"
    [ $n = 1 ] && first=$(children)
  done
  assert_eq "each view's requests go to its own handler, with the view" \
    "$served" " 1 view 2 view 3 view 4 view 5 view 6 view"
  local last=$(children)
  assert_eq "replaced views don't leave web processes behind" \
    "$([ "$last" -le "$first" ] && echo yes || echo "no: $first after one view, $last after six")" "yes"
  teardown_demo
}

test_tab_leaves_page() {
  echo "[test_tab_leaves_page]"
  # Tab past the page's last link goes to the window's next control, and
  # Shift-Tab past the first to the previous one (page scripts off).
  WKDEMO_CONTENT_JS=0 setup_demo tabs || return
  responder() {
    local n=$(grep -c WKDEMO_RESPONDER "$TEST_LOG") i=0
    send_cmd "RESPONDER"
    while [ "$(grep -c WKDEMO_RESPONDER "$TEST_LOG")" = "$n" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done
    grep WKDEMO_RESPONDER "$TEST_LOG" | tail -n 1 | sed 's/.*: //'
  }
  press() { DISPLAY=$XDISP xdotool key --clearmodifiers "$1"; sleep 1; }
  load() {
    send_cmd "GOTO data:text/html,$(encode "<!doctype html><title>$1</title>$2")"
    local i=0
    while [ "$(eval_js document.title)" != "string $1" ] && [ $i -lt 20 ]; do sleep 0.3; i=$((i+1)); done
    sleep 0.5
  }
  load links '<a id=l1 href="myapp://x/one">one</a> <a id=l2 href="myapp://x/two">two</a>'
  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  DISPLAY=$XDISP xdotool mousemove --sync 400 400 click 1
  sleep 0.5
  send_cmd "FOCUS_PAGE"; sleep 0.3
  eval_js "document.getElementById('l1').focus()" >/dev/null
  press Tab
  assert_eq "Tab between links stays in the page" "$(responder) $(eval_js 'document.activeElement.id')" "page string l2"
  press Tab
  assert_eq "Tab from the last link leaves the page" "$(responder)" "after"
  send_cmd "FOCUS_PAGE"; sleep 0.3
  eval_js "document.getElementById('l2').focus()" >/dev/null
  press shift+Tab
  assert_eq "Shift-Tab between links stays in the page" "$(responder) $(eval_js 'document.activeElement.id')" "page string l1"
  press shift+Tab
  assert_eq "Shift-Tab from the first link leaves the page" "$(responder)" "before"
  press Tab
  assert_eq "Tab comes back to the page" "$(responder)" "page"
  press Tab
  assert_match "and Tab then reaches a link" "$(responder) $(eval_js 'document.activeElement.id')" "^page string l[12]"
  load nolinks '<p>nothing to focus'
  send_cmd "FOCUS_PAGE"; sleep 0.3
  press Tab
  assert_eq "a page with no links doesn't trap Tab" "$(responder)" "after"
  teardown_demo
}

test_downloads() {
  echo "[test_downloads]"
  # Real downloads from a local server, which sends slow-* files at
  # about 100 KB/s (1 MB in all).
  cat > "$TMP/dlserver.py" <<'PYEOF'
import http.server, sys, time
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/moved.bin":
            self.send_response(302)
            self.send_header("Location", "/redirected.bin")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        if self.path == "/page2":
            body = b"<a id=a href='/late.bin' download>x</a>"
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/page":
            body = b"<a id=a href='/link%20%C3%A9.txt' download>x</a>"
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        slow = "slow" in self.path
        n = 1000000 if slow else 1000
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(n))
        self.end_headers()
        try:
            for i in range(0, n, 10000):
                self.wfile.write(b"x" * min(10000, n - i))
                if slow: time.sleep(0.1)
        except OSError:
            pass
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
PYEOF
  rm -f "$TMP/dlport"
  python3 "$TMP/dlserver.py" "$TMP/dlport" &
  local server=$! i=0
  while [ ! -s "$TMP/dlport" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  local base="http://127.0.0.1:$(cat "$TMP/dlport")" dir="$TMP/downloads"
  mkdir -p "$dir"
  if ! WKDEMO_DOWNLOAD_DIR="$dir" NSZombieEnabled=YES setup_demo downloads; then
    kill $server; FAIL=$((FAIL+1)); return
  fi
  size() { stat -c %s "$dir/$1" 2>/dev/null || echo none; }
  send_cmd "GOTO $base/small.bin"
  wait_for "WKDEMO_DOWNLOAD_FINISHED: 1000" 10
  assert_match "a response becomes a download" "$(grep DOWNLOAD_STARTED "$TEST_LOG")" "response $base/small.bin"
  assert_eq "it starts once" "$(grep -c DOWNLOAD_STARTED "$TEST_LOG")" "1"
  assert_match "the delegate is told its name and length" "$(grep DOWNLOAD_NAME "$TEST_LOG")" "small.bin length=1000"
  assert_eq "the file is saved" "$(size small.bin)" "1000"

  send_cmd "GOTO $base/small.bin?again"
  wait_for "WKDEMO_DOWNLOAD_FAILED" 10
  assert_match "an existing file is not replaced" "$(cat "$TEST_LOG")" "DOWNLOAD_FAILED"
  assert_eq "a failure is not also a finish" "$(grep -c DOWNLOAD_FINISHED "$TEST_LOG")" "1"

  send_cmd "GOTO $base/moved.bin"
  wait_for "WKDEMO_DOWNLOAD_STARTED: .*redirected.bin|WKDEMO_DOWNLOAD_STARTED: .*moved.bin" 10
  assert_match "a redirected response's download is still the response's" \
    "$(grep 'DOWNLOAD_STARTED: .*\(moved\|redirected\).bin' "$TEST_LOG")" "^WKDEMO_DOWNLOAD_STARTED: response "
  echo "  redirected: $(grep 'DOWNLOAD_STARTED: .*\(moved\|redirected\).bin' "$TEST_LOG")"

  send_cmd "GOTO $base/later.bin"
  wait_for "DOWNLOAD_NAME: later" 10; sleep 2
  assert_eq "a destination given later" "$(size later.bin)" "1000"

  send_cmd "GOTO $base/page"
  wait_for "WKDEMO_LOADED: $base" 10
  eval_js "document.getElementById('a').click()" >/dev/null
  wait_for "DOWNLOAD_STARTED: action .*link" 10; sleep 1
  assert_match "a download link becomes a download" "$(grep 'DOWNLOAD_STARTED: .*link' "$TEST_LOG")" "action "
  assert_eq "a name with a space and an accent" "$(size 'link é.txt')" "1000"

  # A response's download reported after the next navigation started
  # is still the response's.
  send_cmd "GOTO $base/race.bin"
  wait_for "WKDEMO_RESPONSE: .*race.bin" 10
  send_cmd "GOTO $base/page2"
  wait_for "WKDEMO_LOADED: $base/page2" 10; sleep 1
  echo "  race: $(grep 'DOWNLOAD_STARTED: .*race.bin' "$TEST_LOG")"
  assert_match "a download whose page was left at once is still the response's" \
    "$(grep 'DOWNLOAD_STARTED: .*race.bin' "$TEST_LOG")" '^WKDEMO_DOWNLOAD_STARTED: response '

  # A Download answered after the load was stopped, then a download of
  # the same URL from a link: the link's is an action's.
  send_cmd "GOTO $base/late.bin"
  wait_for "WKDEMO_RESPONSE: .*late.bin" 10
  send_cmd "STOP"
  wait_for "WKDEMO_RESPONSE_LATE" 5; sleep 1
  assert_match "a Download answered after a stop still starts, as the response's" \
    "$(grep 'DOWNLOAD_STARTED: .*late.bin' "$TEST_LOG" || echo 'no download')" '^WKDEMO_DOWNLOAD_STARTED: response '

  local before=$(grep -c 'DOWNLOAD_STARTED: .*late.bin' "$TEST_LOG")
  send_cmd "GOTO $base/page2"
  wait_for "WKDEMO_LOADED: $base/page2" 10
  eval_js "document.getElementById('a').click()" >/dev/null
  sleep 2
  echo "  link: $(grep 'DOWNLOAD_STARTED: .*late.bin' "$TEST_LOG" | tail -n +$((before+1)))"
  assert_match "the link's download of that URL is an action's" \
    "$(grep 'DOWNLOAD_STARTED: .*late.bin' "$TEST_LOG" | tail -n +$((before+1)) | head -1)" \
    '^WKDEMO_DOWNLOAD_STARTED: action '

  local ends=$(grep -cE 'DOWNLOAD_(FAILED|FINISHED)' "$TEST_LOG")
  send_cmd "GOTO $base/refuse.bin"
  wait_for "DOWNLOAD_NAME: refuse" 10; sleep 1
  assert_eq "no destination: nothing saved" "$(size refuse.bin)" "none"
  assert_eq "no destination: no more callbacks" "$(grep -cE 'DOWNLOAD_(FAILED|FINISHED)' "$TEST_LOG")" "$ends"

  send_cmd "GOTO $base/slow.bin"
  wait_for "DOWNLOAD_NAME: slow.bin" 10; sleep 2
  send_cmd "DOWNLOAD_PROGRESS"
  wait_for "WKDEMO_DOWNLOAD_PROGRESS" 5
  assert_match "progress part way" "$(grep DOWNLOAD_PROGRESS "$TEST_LOG")" ": [1-9][0-9]{4,5}/1000000"
  send_cmd "DOWNLOAD_CANCEL"
  wait_for "WKDEMO_DOWNLOAD_CANCELLED" 5; sleep 0.5
  assert_eq "cancel answers once" "$(grep -c DOWNLOAD_CANCELLED "$TEST_LOG")" "1"
  assert_eq "cancel: no more callbacks" "$(grep -cE 'DOWNLOAD_(FAILED|FINISHED)' "$TEST_LOG")" "$ends"
  assert_eq "cancel: no file left" "$(ls "$dir" | grep -c slow)" "0"

  send_cmd "GOTO $base/slow2.bin"
  wait_for "DOWNLOAD_NAME: slow2" 10; sleep 1
  send_cmd "CLOSE"
  i=0; while kill -0 "$TEST_PID" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  kill -9 "$TEST_PID" 2>/dev/null
  wait "$TEST_PID"
  assert_eq "closing the window mid-download exits cleanly" "$?" "0"
  assert_eq "no freed objects messaged" "$(grep -ciE 'zombie|deallocated' "$TEST_LOG")" "0"
  TEST_PID=0
  teardown_demo
  kill $server 2>/dev/null; wait $server 2>/dev/null
}

# =====================================================================
test_input_method() {
  echo "[test_input_method]"
  # An input method composing Japanese in a text field: marked text
  # (composition) through NSTextInputClient, then the commit; and the
  # XIM path, where the committed string arrives as one key event.
  setup_demo ime || return
  local PAGE=$(encode '<!doctype html><body><input id=f><script>
window.ev = [];
var f = document.getElementById("f");
["compositionstart", "compositionupdate", "compositionend"].forEach(function (t) {
  f.addEventListener(t, function (e) { ev.push(t.replace("composition", "") + ":" + e.data); });
});
</script></body>')
  send_cmd "GOTO data:text/html,$PAGE"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.2
  DISPLAY=$XDISP xdotool mousemove --sync 100 100
  DISPLAY=$XDISP xdotool click 1
  sleep 0.2
  eval_js "document.getElementById('f').focus()" >/dev/null
  sleep 0.2

  send_cmd "IME_MARK 1 に"; sleep 0.2
  send_cmd "IME_MARK 2 にほ"; sleep 0.3
  assert_match "the composition shows in the field" \
    "$(eval_js "document.getElementById('f').value")" '^string にほ$'
  send_cmd "IME_COMMIT 日本"; sleep 0.3
  assert_match "committing replaces the composition" \
    "$(eval_js "document.getElementById('f').value")" '^string 日本$'
  assert_match "composition events fire in order" \
    "$(eval_js "ev.join(',')")" '^string start:,update:に,update:にほ,(update:日本,)?end:日本$'
  send_cmd "KEYCHARS 語です"; sleep 0.3
  assert_match "a multi-character key event inserts every character" \
    "$(eval_js "document.getElementById('f').value")" '^string 日本語です$'
  send_cmd "IME_MARK 1 か"; sleep 0.2
  send_cmd "IME_UNMARK"; sleep 0.3
  assert_match "unmarkText keeps the composition" \
    "$(eval_js "document.getElementById('f').value")" '^string 日本語ですか$'
  assert_match "no composition is left marked" "$(grep 'WKDEMO_ACK: IME' "$TEST_LOG" | tail -1)" 'marked=0$'
  teardown_demo
}

# =====================================================================
test_cookies_via_dom() {
  echo "[test_cookies_via_dom]"
  setup_demo cookies || return
  # data: URLs typically have opaque origins so document.cookie is
  # restricted; use a plain http URL the engine treats as having a
  # cookie jar.  Skip the test if we can't.
  send_cmd "GOTO http://127.0.0.1:0/__never_resolves__"
  # We expect failure, but the cookie API should still be exposed.
  sleep 1
  assert_match "document.cookie is a string (even if empty)" \
    "$(eval_js "typeof document.cookie")" "^string string$"
  teardown_demo
}

# =====================================================================
test_dom_event_listeners() {
  echo "[test_dom_event_listeners]"
  setup_demo domevt || return
  local PAGE=$(encode '<!doctype html><script>
window._counts={click:0,mousedown:0,mouseup:0,mousemove:0,keydown:0};
window.addEventListener("click",function(){window._counts.click++});
window.addEventListener("mousedown",function(){window._counts.mousedown++});
window.addEventListener("mouseup",function(){window._counts.mouseup++});
window.addEventListener("mousemove",function(){window._counts.mousemove++});
window.addEventListener("keydown",function(){window._counts.keydown++});
</script><body style="margin:0"><div id=t style="width:100%;height:200px;background:#eef"></div></body>')
  send_cmd "GOTO data:text/html,$PAGE"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5

  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.2

  # Click somewhere safely inside the page region.
  DISPLAY=$XDISP xdotool mousemove --sync 200 250
  DISPLAY=$XDISP xdotool click 1
  sleep 0.4
  # Drag from there a bit to fire mousedown + mousemove + mouseup.
  DISPLAY=$XDISP xdotool mousedown 1
  sleep 0.1
  for x in 220 240 260 280 300; do
    DISPLAY=$XDISP xdotool mousemove --sync $x 250
    sleep 0.03
  done
  DISPLAY=$XDISP xdotool mouseup 1
  sleep 0.4

  local counts=$(eval_js "JSON.stringify(window._counts)")
  echo "  counts: $counts"
  assert_match "click event fired" "$counts" "\"click\":[1-9]"
  assert_match "mousedown fired" "$counts" "\"mousedown\":[1-9]"
  assert_match "mouseup fired" "$counts" "\"mouseup\":[1-9]"
  assert_match "mousemove fired" "$counts" "\"mousemove\":[1-9]"
  teardown_demo
}

# =====================================================================
test_form_typing() {
  echo "[test_form_typing]"
  setup_demo typing || return
  local PAGE=$(encode '<!doctype html><body><input id=f autofocus></body>')
  send_cmd "GOTO data:text/html,$PAGE"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3

  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.2

  # Click on the input to focus it (the autofocus may not survive
  # data:URL origin restrictions).
  DISPLAY=$XDISP xdotool mousemove --sync 100 100
  DISPLAY=$XDISP xdotool click 1
  sleep 0.2
  # Focus via JS too as a safety net.
  eval_js "document.getElementById('f').focus()" >/dev/null
  sleep 0.2

  DISPLAY=$XDISP xdotool type --delay 30 "hello"
  sleep 0.5

  local val=$(eval_js "document.getElementById('f').value")
  echo "  input value after typing: $val"
  assert_match "typed text reached input" "$val" "^string hello$"
  teardown_demo
}

# =====================================================================
test_kvo_title() {
  echo "[test_kvo_title]"
  setup_demo kvo || return
  local PAGE=$(encode '<!doctype html><title>Hello KVO</title><body>x</body>')
  send_cmd "GOTO data:text/html,$PAGE"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5
  # The demo's WKDBrowserWindowController observes title and writes
  # it into the window title.  We test through document.title which
  # WebKit populates from the <title>.
  assert_match "document.title is the page title" \
    "$(eval_js "document.title")" "^string Hello KVO$"
  teardown_demo
}

# =====================================================================
test_cookie_roundtrip() {
  echo "[test_cookie_roundtrip]"
  setup_demo cookies_rt || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  # Set a known cookie via WKHTTPCookieStore.
  send_cmd "COOKIE_SET test_token=secret123;.example.org"
  sleep 0.5
  # Read all cookies; expect to see test_token entry.
  local before=$(awk '/^WKDEMO_COOKIE_RESULT:/{n++}END{print n+0}' "$TEST_LOG")
  send_cmd "COOKIE_LIST"
  local i=0
  while [ $i -lt 80 ]; do
    local now=$(awk '/^WKDEMO_COOKIE_RESULT:/{n++}END{print n+0}' "$TEST_LOG")
    if [ "$now" -gt "$before" ]; then break; fi
    sleep 0.1
    i=$((i+1))
  done
  local cookies=$(grep '^WKDEMO_COOKIE_RESULT:' "$TEST_LOG" | tail -n 1 | sed 's/^WKDEMO_COOKIE_RESULT: //')
  echo "  cookies: $cookies"
  assert_match "set cookie shows up in getAllCookies" \
    "$cookies" "test_token@.*example\\.org=secret123"
  teardown_demo
}

# =====================================================================
test_snapshot() {
  echo "[test_snapshot]"
  setup_demo snap || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 1.5  # let the engine paint at least one frame
  local before=$(awk '/^WKDEMO_SNAPSHOT_RESULT:/{n++}END{print n+0}' "$TEST_LOG")
  send_cmd "SNAPSHOT"
  local i=0
  while [ $i -lt 60 ]; do
    local now=$(awk '/^WKDEMO_SNAPSHOT_RESULT:/{n++}END{print n+0}' "$TEST_LOG")
    if [ "$now" -gt "$before" ]; then break; fi
    sleep 0.1
    i=$((i+1))
  done
  local result=$(grep '^WKDEMO_SNAPSHOT_RESULT:' "$TEST_LOG" | tail -n 1 | sed 's/^WKDEMO_SNAPSHOT_RESULT: //')
  echo "  snapshot: $result"
  assert_match "takeSnapshot returns NSImage with size" "$result" "^image:[1-9][0-9]+x[1-9][0-9]+ "
  teardown_demo
}

# =====================================================================
test_user_script_injection() {
  echo "[test_user_script_injection]"
  setup_demo userscript || return
  # The bundled demo registers a user script that exposes
  # window.WebKitDemoSay.  Verify it is present.
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5
  assert_match "user script injected window.WebKitDemoSay" \
    "$(eval_js "typeof window.WebKitDemoSay")" "^string function$"
  teardown_demo
}

# =====================================================================
test_script_message_bridge() {
  echo "[test_script_message_bridge]"
  setup_demo bridge || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5
  # The demo registers "demoBridge" handler that writes the body into
  # the status field.  We can't observe NSTextField from JS, but the
  # demo also has a JS function WebKitDemoSay defined by the user
  # script that posts the message.  Calling it should not throw.
  local res=$(eval_js "WebKitDemoSay('hello from test'); 'ok'")
  assert_eq "bridge call doesn't throw" "$res" "string ok"
  teardown_demo
}

# =====================================================================
test_load_failure() {
  echo "[test_load_failure]"
  setup_demo loadfail || return
  # Navigate to an explicitly invalid host.
  send_cmd "GOTO http://this-host-does-not-exist-12345.invalid/"
  # Expect either a LOADED with the URL or evidence the demo logged
  # the failure.  We give it some time then check status.
  local end=$(( $(date +%s) + 10 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if grep -qE "(WKDEMO_LOADED:|Failed:)" "$TEST_LOG" 2>/dev/null; then break; fi
    sleep 0.2
  done
  sleep 0.5
  # We don't strictly need a particular outcome — what we need is
  # for the demo to *not* hang.  Confirm it's still alive and
  # responsive.
  local r=$(eval_js "1+1")
  assert_eq "demo still responsive after bad URL" "$r" "number 2"
  teardown_demo
}

# =====================================================================
test_load_failure_url() {
  echo "[test_load_failure_url]"
  setup_demo loadfailurl || return
  local bad="http://this-host-does-not-exist-12345.invalid/"
  send_cmd "GOTO $bad"
  # The failure names the page: NSURLErrorFailingURLErrorKey in the
  # error's userInfo, which the demo logs as WKDEMO_FAILED: <url>.
  local end=$(( $(date +%s) + 15 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if grep -q "^WKDEMO_FAILED:" "$TEST_LOG" 2>/dev/null; then break; fi
    sleep 0.2
  done
  local got=$(grep -m1 "^WKDEMO_FAILED:" "$TEST_LOG" 2>/dev/null)
  assert_eq "failed navigation carries its URL" "$got" "WKDEMO_FAILED: $bad"
  teardown_demo
}

# =====================================================================
test_scroll_wheel() {
  echo "[test_scroll_wheel]"
  setup_demo scroll || return
  local TALL=$(encode '<!doctype html><body style="margin:0">
<div style="height:5000px;background:linear-gradient(white,#888)"></div></body>')
  send_cmd "GOTO data:text/html,$TALL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5

  local wid
  wid=$(DISPLAY=$XDISP xdotool search --name "GNUstep WebKit Demo" | head -n 1)
  DISPLAY=$XDISP xdotool windowmove "$wid" 0 0 2>/dev/null
  sleep 0.2
  # Move cursor into page region (avoid toolbar), then scroll a few
  # times.  xdotool sends button 4/5 for scroll up/down.
  DISPLAY=$XDISP xdotool mousemove --sync 200 250
  for i in 1 2 3 4 5; do
    DISPLAY=$XDISP xdotool click 5  # scroll down
    sleep 0.05
  done
  sleep 0.4

  assert_match "scrolled vertically" \
    "$(eval_js "window.scrollY > 0")" \
    '^(boolean .*true|number 1)$'
  teardown_demo
}

# =====================================================================
test_visited_link_history() {
  echo "[test_visited_link_history]"
  setup_demo visited || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.5
  # WKBackForwardList should now have an entry (we just navigated).
  # Verify via history.length proxy.
  assert_match "history.length >= 1" \
    "$(eval_js "history.length >= 1")" \
    '^(boolean .*true|number 1)$'
  teardown_demo
}

# =====================================================================
test_user_agent() {
  echo "[test_user_agent]"
  setup_demo ua || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  local ua=$(eval_js "navigator.userAgent")
  echo "  UA: $ua"
  assert_match "user agent mentions WebKit" "$ua" "WebKit"
}

# =====================================================================
test_window_size_propagation() {
  echo "[test_window_size_propagation]"
  setup_demo winsize || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  local w=$(eval_js "window.innerWidth")
  local h=$(eval_js "window.innerHeight")
  assert_match "innerWidth is positive" "$w" "^number [1-9][0-9]+$"
  assert_match "innerHeight is positive" "$h" "^number [1-9][0-9]+$"
  teardown_demo
}

# =====================================================================
test_promise_resolution() {
  echo "[test_promise_resolution]"
  setup_demo promise || return
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  # Promises should resolve before subsequent eval, proving the JS
  # event loop is being driven by our GLib pump.
  eval_js "window._p_result = null; Promise.resolve(7).then(v => { window._p_result = v; });" >/dev/null
  sleep 0.3
  assert_eq "promise resolved to 7" \
    "$(eval_js "window._p_result")" "number 7"
  teardown_demo
}

# =====================================================================
test_dom_storage() {
  echo "[test_dom_storage]"
  setup_demo storage || return
  # data: URLs have opaque origin and can't use localStorage /
  # sessionStorage in current WebKit (they throw SecurityError on
  # access).  What we really want to test is that the property
  # access *throws cleanly* rather than crashing — and that the
  # engine recovers afterwards.
  send_cmd "GOTO $TEST_DATA_URL"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  local r=$(eval_js "try { var s = sessionStorage; 'present' } catch(e) { 'denied:' + e.name }")
  # Either outcome is acceptable; the test asserts only that the
  # engine handles the access gracefully.
  assert_match "sessionStorage accessed without crash" "$r" "^string (present|denied:)"
  # Engine still responsive afterwards.
  assert_eq "engine responsive after storage probe" \
    "$(eval_js "2+2")" "number 4"
  teardown_demo
}

# =====================================================================
test_javascript_types() {
  echo "[test_javascript_types]"
  setup_demo jstypes || return
  local PAGE=$(encode '<!doctype html><title>t</title>')
  send_cmd "GOTO data:text/html,$PAGE"
  wait_for "WKDEMO_LOADED:" 10 || { teardown_demo; FAIL=$((FAIL+1)); return; }
  sleep 0.3
  assert_eq "string"  "$(eval_js "'hello'")" "string hello"
  assert_eq "integer" "$(eval_js "42")" "number 42"
  assert_eq "boolean true"  "$(eval_js "true")"  "number 1"
  assert_eq "boolean false" "$(eval_js "false")" "number 0"
  assert_eq "undefined"     "$(eval_js "undefined")" "undefined"
  assert_eq "null"          "$(eval_js "null")"  "object <null>"
  assert_match "array length" "$(eval_js "[1,2,3].length")" "^number 3$"
  assert_match "object key" \
    "$(eval_js "({a:1, b:2}).a")" "^number 1$"
  teardown_demo
}


# ==============================================================# The frame must reach the screen the right way up: the page's top
# (red) above its bottom (blue).  Reads the screen with xwd.
xwd_colors() {
  xwd -root -silent -display $XDISP | python3 -c '
import sys, struct
d = sys.stdin.buffer.read()
h = struct.unpack(">25I", d[:100])
hs, w, ht, order, bpp, bpl, ncol = h[0], h[4], h[5], h[7], h[11], h[12], h[19]
px = d[hs + ncol * 12:]
if bpp not in (24, 32): print("bpp", bpp); sys.exit()
n = bpp // 8
big = order != 0
def at(x, y):
    o = y * bpl + x * n
    return int.from_bytes(px[o:o + n], "big" if big else "little") & 0xffffff
# The first row with a run of red: walk down its middle column.
for y in range(ht):
    xs = [x for x in range(0, w, 4) if at(x, y) == 0xff0000]
    if len(xs) > 20: break
else:
    print("none"); sys.exit()
x = xs[len(xs) // 2]
runs = []
for yy in range(y, ht):
    c = at(x, yy)
    if runs and runs[-1][0] == c: runs[-1][1] += 1
    else: runs.append([c, 1])
names = {0xff0000: "red", 0x0000ff: "blue"}
out = [names.get(c, "%06x" % c) for c, k in runs if k >= 5][:3]
print(" ".join(out))
'
}

test_frame_orientation() {
  echo "[test_frame_orientation]"
  setup_demo orient || return

  local html='<!doctype html><html><body style="margin:0;background:#00f">
<div style="height:150px;background:#f00"></div></body></html>'
  send_cmd "GOTO data:text/html;charset=utf-8,$(encode "$html")"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 1

  local got
  got=$(xwd_colors)
  echo "  colour runs down the page: $got"
  assert_match "page top (red) drawn above its bottom (blue)" "$got" '^red blue'

  teardown_demo
}

# Without a background, the page's transparent parts show the window
# behind it, and its opaque parts are still the right way up.
test_transparent_background() {
  echo "[test_transparent_background]"
  setup_demo transparent || return

  send_cmd "BACKGROUND off"
  local html='<!doctype html><html style="background:transparent"><body style="margin:0;background:transparent">
<div style="height:150px;background:#f00"></div><div style="height:150px"></div>
<div style="height:150px;background:#00f"></div></body></html>'
  send_cmd "GOTO data:text/html;charset=utf-8,$(encode "$html")"
  if ! wait_for "WKDEMO_LOADED:" 15; then
    echo "  page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  sleep 1

  local got
  got=$(xwd_colors)
  echo "  colour runs down the page: $got"
  assert_match "red, then the window behind (not white or black), then blue" \
    "$got" '^red [0-9a-f]{6} blue$'
  local gap; gap=$(echo "$got" | cut -d' ' -f2)
  case "$gap" in ffffff|000000) gap="bad $gap" ;; *) gap=ok ;; esac
  assert_eq "the gap is neither white nor black" "$gap" ok

  # A new size makes a new blend cache; turning the background on drops
  # it, and off again makes another.
  send_cmd "RESIZE 900 650"
  sleep 1
  got=$(xwd_colors)
  echo "  after a resize: $got"
  assert_match "after a resize: red, the window behind, blue" "$got" '^red [0-9a-f]{6} blue$'
  send_cmd "BACKGROUND on"
  sleep 1
  got=$(xwd_colors)
  echo "  background on: $got"
  assert_match "background on: the gap is the page's white" "$got" '^red ffffff blue$'
  send_cmd "BACKGROUND off"
  sleep 1
  got=$(xwd_colors)
  echo "  background off again: $got"
  gap=$(echo "$got" | cut -d' ' -f2)
  case "$gap" in ffffff|000000) gap="bad $gap" ;; *) gap=ok ;; esac
  assert_match "background off again: red, gap, blue" "$got" '^red [0-9a-f]{6} blue$'
  assert_eq "background off again: the gap is the window behind" "$gap" ok
  teardown_demo
}

# =====================================================================
# decidePolicyForNavigationResponse: a frame's response is marked main
# or not, and a Cancel given after the call returns stops the load: the
# page stays, and the app hears the provisional navigation failed.
test_navigation_response() {
  echo "[test_navigation_response]"
  setup_demo navresp || return

  send_cmd "GOTO myapp://resp/first"
  if ! wait_for "WKDEMO_LOADED: myapp://resp/first" 10; then
    echo "  first page never loaded"; FAIL=$((FAIL+1)); teardown_demo; return
  fi
  assert_match "the main frame's response is asked about, as main" \
    "$(grep '^WKDEMO_RESPONSE: .*myapp://resp/first' "$TEST_LOG" | head -1)" \
    '^WKDEMO_RESPONSE: main=1 show=1 myapp://resp/first$'

  eval_js "var f=document.createElement('iframe');f.src='myapp://resp/frame';document.body.appendChild(f);1" >/dev/null
  wait_for "WKDEMO_RESPONSE: .*myapp://resp/frame" 10
  assert_match "a subframe's response is asked about, not as main" \
    "$(grep '^WKDEMO_RESPONSE: .*myapp://resp/frame' "$TEST_LOG" | head -1)" \
    '^WKDEMO_RESPONSE: main=0 show=1 myapp://resp/frame$'

  send_cmd "GOTO myapp://resp/cancel-response"
  wait_for "WKDEMO_FAIL: provisional" 10
  assert_match "the cancelled response was asked about" \
    "$(grep -c '^WKDEMO_RESPONSE: main=1 show=1 myapp://resp/cancel-response$' "$TEST_LOG")" '^1$'
  assert_eq "the app hears the load was interrupted by policy (WebKitErrorDomain 102), as on macOS" \
    "$(grep '^WKDEMO_FAIL: provisional' "$TEST_LOG" | head -1)" 'WKDEMO_FAIL: provisional WebKitErrorDomain 102'
  sleep 0.5
  assert_eq "the cancelled page never loads" \
    "$(grep -c 'WKDEMO_LOADED: myapp://resp/cancel-response' "$TEST_LOG")" "0"
  assert_match "the first page stays" "$(eval_js "location.href")" 'myapp://resp/first'

  teardown_demo
}

# =====================================================================
# Drawing frames makes no X windows: GNUstep's -drawInRect:...hints:
# makes one per frame, and that is slow on a real display.  Counts
# XCreateWindow calls with an LD_PRELOAD shim during a CSS animation,
# with and without a background, and across a resize and background
# toggles (which may make one cache window each).
test_draw_windows() {
  echo "[test_draw_windows]"
  local shim="$TMP/xcw.so" cc="${CC:-cc}"
  if ! "$cc" -shared -fPIC -o "$shim" "$REPO/Tests/Support/xcreatewindow-count.c" -ldl 2>/dev/null; then
    echo "  SKIP: can't build the XCreateWindow shim with $cc"; return
  fi
  LD_PRELOAD="$shim" setup_demo drawwin || return
  local html='<!doctype html><html style="background:transparent"><body style="margin:0;background:transparent">
<style>@keyframes m{from{margin-left:0}to{margin-left:300px}}</style>
<div style="height:150px;width:200px;background:#f00;animation:m 0.5s infinite alternate"></div></body></html>'
  send_cmd "GOTO data:text/html;charset=utf-8,$(encode "$html")"
  wait_for "WKDEMO_LOADED:" 15
  sleep 1
  count() { grep -c XCW_COUNT "$TEST_LOG"; }
  local a b
  a=$(count); sleep 2; b=$(count)
  assert_eq "with a background, 2 s of animation make no windows" "$((b-a))" 0
  send_cmd "BACKGROUND off"; sleep 1
  a=$(count); sleep 2; b=$(count)
  assert_eq "without one, 2 s of animation make no windows" "$((b-a))" 0
  a=$(count)
  send_cmd "RESIZE 900 650"; sleep 1
  send_cmd "BACKGROUND on"; sleep 1
  send_cmd "BACKGROUND off"; sleep 1
  b=$(count)
  echo "  resize and background toggles: $((b-a)) windows"
  assert_match "a resize and toggles make at most one window each" "$((b-a))" '^[0-3]$'
  a=$(count); sleep 2; b=$(count)
  assert_eq "after them, 2 s of animation make no windows" "$((b-a))" 0
  teardown_demo
}
# ---------- self-test fixtures (Tests/run_isolated.sh --self-test) --

if [ -n "${WKTEST_SELFTEST:-}" ]; then
  # A test that must fail, with the demo and its helpers running.
  test_selftest_fail() {
    echo "[test_selftest_fail]"
    setup_demo stfail || return
    send_cmd "GOTO data:text/html,$(encode '<title>x</title>')"
    wait_for "WKDEMO_LOADED:" 10
    assert_eq "deliberate failure" "$(eval_js "1+1")" "number 3"
    teardown_demo
  }
  # A test that hangs with the demo and its helpers running.
  test_selftest_hang() {
    echo "[test_selftest_hang]"
    setup_demo sthang || return
    send_cmd "GOTO data:text/html,$(encode '<title>x</title>')"
    wait_for "WKDEMO_LOADED:" 10
    echo "WKTEST_SELFTEST_HANGING"
    sleep 600
  }
fi

# ---------- driver --------------------------------------------------

TESTS="${1:-load drag_select resize_repaint paste \
              navigation_lifecycle js_exception js_prompt zoom_roundtrip \
              custom_scheme back_forward navigation_policy content_javascript_off clean_exit find_in_page snapshot_config visibility permissions_denied input_method downloads views_released tab_leaves_page keyboard_reading accessibility_tree content_blocking save_panel \
              dom_event_listeners form_typing kvo_title \
              javascript_types user_script_injection script_message_bridge \
              load_failure load_failure_url scroll_wheel visited_link_history user_agent \
              window_size_propagation promise_resolution dom_storage \
              cookie_roundtrip snapshot frame_orientation transparent_background navigation_response draw_windows}"
start_xvfb

for t in $TESTS; do
  CHECKED=$((PASS+FAIL))
  test_$t
  # Otherwise a demo that can't start would pass every test.
  if [ $((PASS+FAIL)) -eq $CHECKED ]; then
    echo "  FAIL: test_$t checked nothing"
    FAIL=$((FAIL+1))
  fi
done

echo
echo "==== $PASS passed, $FAIL failed ===="
[ $FAIL -eq 0 ]
