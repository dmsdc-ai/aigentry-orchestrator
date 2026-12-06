#!/usr/bin/env bash
# T1304 — task 1304 ADR phase A, through the Workspace Host layer and its door
# bin/wh-cli.sh: Warp shows, tmux controls; the adapter follows the session; read_screen.
# Round 5: the layer creates the worker's tmux session DETACHED, marks it with the open's
# attempt id and records its identity; every later verb proves it before acting.
#
#   A) the tab config is the DOCUMENTED schema (name/title, one [[panes]] with id,
#      type="terminal", directory, commands) with values that survive a cwd with a space,
#      an apostrophe, a double quote, a backslash and Hangul; the layer ran exactly
#      `tmux new-session -d -s <name> -c <cwd> -P -F <identity format> <wrapper>`; the
#      wrapper started `telepty allow` for this sid in that cwd; commands[0] is the single
#      `exec <tmux> -S <socket> attach-session -t <$N>` line; the record holds the identity.
#   B) forced warp with NO tmux fails at once: exit 2, one line naming tmux and
#      AIGENTRY_WORKSPACE_HOST, and nothing left behind (no tab config, no record, the
#      opener never called).
#   C) a session opened as warp is closed by `wh-cli.sh close-for-sid <sid>` with NO
#      environment override while a cmux is on PATH: the proven session was killed, its
#      tab config removed, its record tombstoned; cmux was never touched.
#   D) read_screen: warp and tmux read the RECORDED pane through `tmux capture-pane -p`,
#      by sid and by handle; an adapter without a reader answers 20 with one labelled line.
#   E) warp alive / list / prune over the records; headless alive is INDETERMINATE→alive.
#   F) detection: TERM_PROGRAM=WarpTerminal selects warp for spawn; the lifecycle auto
#      rule still never picks warp without a record.
#   G) the door loads platform.sh: a forced tmux open THROUGH wh-cli.sh works and returns
#      the window id, whose record makes the later verbs address that window.
#
# Hermetic: tests/dispatch/stubs/tmux models the tmux server; the Warp opener runs the tab
# command; telepty is the suite stub plus a probe for the worker wrapper; cmux and
# osascript are recorders. No Warp, no tmux server, no terminal, no daemon.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
LIB="$REPO_ROOT/bin/lib/workspace-host.sh"
CLI="$REPO_ROOT/bin/wh-cli.sh"
BASH_BIN="$(command -v bash)"

fail() { echo "FAIL[T1304]: $*" >&2; exit 1; }

export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs"
export AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"
export WARP_READY_TIMEOUT_MS=3000 WARP_READY_INTERVAL_MS=20
STATE="$AIGENTRY_WH_STATE_DIR"
t_stub_tmux
t_warp_opener
export TMUX_STUB_SCREEN="$T_TMP/screen-fixture.txt"
CMUX_LOG="$T_TMP/cmux.log"; : > "$CMUX_LOG"
OSA_LOG="$T_TMP/osa.log"; : > "$OSA_LOG"
PROBE_DIR="$T_TMP/probe"; mkdir -p "$PROBE_DIR"
export TMUX_STUB_PROBE="$PROBE_DIR"
export PROBE_LOG="$T_TMP/probe.log"; : > "$PROBE_LOG"
cat > "$PROBE_DIR/telepty" <<'EOF'
#!/usr/bin/env bash
printf 'telepty %s pwd=%s\n' "$*" "$PWD" >> "${PROBE_LOG:?}"
EOF
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
printf 'cmux %s\n' "\$*" >> "$CMUX_LOG"
exit 0
EOF
cat > "$STUB_BIN/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OSA_LOG"; exit 1
EOF
chmod +x "$PROBE_DIR/telepty" "$STUB_BIN/cmux" "$STUB_BIN/osascript"
export CMUX="$STUB_BIN/cmux"
SOCK="$TMUX_STUB_STATE/default.sock"
FMT='#{socket_path}|#{pid}|#{start_time}|#{session_id}|#{window_id}|#{pane_id}|#{@aigentry_attempt}|#{session_attached}'
SCRUB=$("$BASH_BIN" -c '. "$1"; _wh_foreign_env_scrub tmux' _ "$LIB")

cli() { "$BASH_BIN" "$CLI" "$@" </dev/null; }
rec_has() { grep -qxF "$2" "$STATE/$1.rec" 2>/dev/null; }
has_session() { tmux list-sessions 2>/dev/null | grep -qxF "$1"; }

# ════ A) tab config shape + the layer's exact new-session argv ═══════════════════════
SID="t1304.w1"                                  # a '.' exercises the tmux name mapping
NAME="aigentry-warp-t1304%2Ew1"
MARK="telepty::$SID"
CWD="$T_TMP/it's a \"q\" \\ 한글 dir"
mkdir -p "$CWD"
set +e
OUT=$(AIGENTRY_WORKSPACE_HOST=warp cli open "$SID" "$CWD" "claude --x" 2>"$T_TMP/a.err"); RC=$?
set -e
[ "$RC" -eq 0 ] || fail "A: warp open rc=$RC want 0. stderr:
$(cat "$T_TMP/a.err")"
[ "$OUT" = "$MARK" ] || fail "A: stdout='$OUT' want '$MARK'"
grep -qxF "warp://tab_config/telepty-$SID" "$T_TMP/opener-calls.log" || fail "A: the deeplink was not issued for this sid"
KEPT="$T_TMP/kept-tab-config.toml"
python3 - "$KEPT" "$CWD" "$MARK" "$SOCK" <<'PY' || fail "A: the tab config is not the documented schema / attach line (see above). TOML:
$(cat "$KEPT")"
import json, re, sys
path, cwd, mark, sock = sys.argv[1:5]
text = open(path, encoding="utf-8").read()
if re.search(r"^\s*\[\[tabs\]\]", text, re.M):
    sys.exit("old [[tabs]] schema")
try:
    import tomllib
    doc = tomllib.loads(text)
except ModuleNotFoundError:
    doc, cur = {}, None
    cur = doc
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if s == "[[panes]]":
            cur = {}; doc.setdefault("panes", []).append(cur); continue
        m = re.fullmatch(r'([A-Za-z_]+) = ("(?:[^"\\]|\\.)*"|\[("(?:[^"\\]|\\.)*")\])', line)
        if m is None:
            sys.exit("line outside the documented subset: " + line)
        cur[m.group(1)] = json.loads(m.group(2))
problems = []
if set(doc) != {"name", "title", "panes"}: problems.append(f"top-level keys {sorted(doc)}")
if doc.get("name") != mark or doc.get("title") != mark: problems.append("name/title != marker")
panes = doc.get("panes") or []
if len(panes) != 1: problems.append(f"{len(panes)} panes")
else:
    p = panes[0]
    if set(p) != {"id", "type", "directory", "commands"}: problems.append(f"pane keys {sorted(p)}")
    if p.get("type") != "terminal": problems.append("type")
    if p.get("directory") != cwd: problems.append(f"directory {p.get('directory')!r}")
    cmds = p.get("commands") or []
    if len(cmds) != 1 or not re.fullmatch(r"exec '[^']*/tmux' -S '" + re.escape(sock) + r"' attach-session -t '\$[0-9]+'", cmds[0]):
        problems.append(f"commands {cmds!r} is not the single exact-id attach line")
for x in problems: print("  " + x, file=sys.stderr)
sys.exit(1 if problems else 0)
PY
python3 - "$TMUX_STUB_STATE/argv.new-session" "$NAME" "$CWD" "$SID" "$FMT" "$SCRUB" <<'PY' || fail "A: the layer did not run tmux new-session with the exact argv (see above)"
import sys
path, name, cwd, sid, fmt, scrub = sys.argv[1:7]
got = [g.decode("utf-8") for g in open(path, "rb").read().split(b"\0")[:-1]]
want = ["new-session", "-d", "-s", name, "-c", cwd, "-P", "-F", fmt,
        f"{scrub} telepty allow --id '{sid}' --auto-restart claude --x"]
if got != want:
    print(f"  got:  {got!r}\n  want: {want!r}", file=sys.stderr); sys.exit(1)
PY
grep -qxF "telepty allow --id $SID --auto-restart claude --x pwd=$CWD" "$PROBE_LOG" \
  || fail "A: the worker command did not start telepty allow for this sid in the cwd. probe log:
$(cat "$PROBE_LOG")"
has_session "$NAME" || fail "A: open returned a handle but the worker's tmux session does not exist"
for want in v2 "sid=$SID" state=open adapter=warp "handle=$MARK" "tmux_socket=$SOCK" "tmux_session=\$0" "tmux_pane=%0"; do
  rec_has "$SID" "$want" || fail "A: the record lacks '$want': $(cat "$STATE/$SID.rec" 2>&1)"
done
[ -s "$OSA_LOG" ] && fail "A: an open used Accessibility: $(cat "$OSA_LOG")"

# AIGENTRY_WORKER_AUTO_RESTART is honoured as cmux honours it.
: > "$PROBE_LOG"
AIGENTRY_WORKSPACE_HOST=warp AIGENTRY_WORKER_AUTO_RESTART=0 cli open t1304-nr "$CWD" "claude --x" >/dev/null 2>"$T_TMP/a2.err" \
  || fail "A: AUTO_RESTART=0 open failed: $(cat "$T_TMP/a2.err")"
grep -qxF "telepty allow --id t1304-nr claude --x pwd=$CWD" "$PROBE_LOG" \
  || fail "A: AIGENTRY_WORKER_AUTO_RESTART=0 did not drop --auto-restart. probe log:
$(cat "$PROBE_LOG")"
set +e
AIGENTRY_WORKSPACE_HOST=warp AIGENTRY_WORKER_AUTO_RESTART=yes cli open t1304-bad "$CWD" "claude --x" >/dev/null 2>"$T_TMP/a3.err"; rc=$?
set -e
[ "$rc" -eq 2 ] || fail "A: an unreadable AIGENTRY_WORKER_AUTO_RESTART was not refused (rc=$rc)"
[ -e "$AIGENTRY_WARP_TAB_CONFIG_DIR/telepty-t1304-bad.toml" ] && fail "A: a refused AUTO_RESTART still wrote a tab config"
[ -e "$STATE/t1304-bad.rec" ] && fail "A: a refused open left a record"

# ════ B) forced warp without tmux: exit 2, one line, nothing left behind ═════════════
NOTMUX="$T_TMP/notmux-bin"; mkdir -p "$NOTMUX"
cp "$STUB_BIN/open" "$NOTMUX/open"; cp "$STUB_BIN/xdg-open" "$NOTMUX/xdg-open"
for t in cat mkdir mv rm rmdir find od tr date sleep sed awk; do
  p=$(command -v "$t" 2>/dev/null) && ln -s "$p" "$NOTMUX/$t"
done
BSTATE="$T_TMP/b-state"; BTC="$T_TMP/b-tab-configs"; BSURF="$T_TMP/b-surfaces"
: > "$T_TMP/opener-calls.log"
set +e
OUT=$(env PATH="$NOTMUX" AIGENTRY_WORKSPACE_HOST=warp AIGENTRY_WH_STATE_DIR="$BSTATE" \
        AIGENTRY_WARP_TAB_CONFIG_DIR="$BTC" AIGENTRY_WARP_SURFACE_DIR="$BSURF" \
        "$BASH_BIN" -c '. "$1"; wh_open "$2" "$3" "claude --x"' _ "$LIB" t1304-nt "$CWD" 2>"$T_TMP/b.err" </dev/null); RC=$?
set -e
[ "$RC" -eq 2 ] || fail "B: warp open without tmux rc=$RC want 2. stderr: $(cat "$T_TMP/b.err")"
[ -z "$OUT" ] || fail "B: a handle was printed without tmux: '$OUT'"
n=$(grep -c 'tmux' "$T_TMP/b.err" | tr -d ' ')
named=$(grep 'tmux' "$T_TMP/b.err" | grep -c 'AIGENTRY_WORKSPACE_HOST' | tr -d ' ')
[ "$n" = 1 ] && [ "$named" = 1 ] || fail "B: want exactly one stderr line naming tmux and AIGENTRY_WORKSPACE_HOST. stderr:
$(cat "$T_TMP/b.err")"
[ -e "$BTC" ] && [ -n "$(ls -A "$BTC")" ] && fail "B: a tab config was left behind: $(ls -A "$BTC")"
[ -n "$(ls "$BSTATE" 2>/dev/null | grep -E '\.(rec|closed)$')" ] && fail "B: a record was left for a failed open: $(ls -A "$BSTATE")"
[ -e "$BSURF" ] && fail "B: the surface dir was created for a failed open"
[ -s "$T_TMP/opener-calls.log" ] && fail "B: the Warp deeplink was opened although tmux is missing"

# ════ C) close-for-sid with NO override, cmux on PATH: proven close, cmux untouched ═══
printf '%s' '[{"id":"sid-A","command":"claude","healthStatus":"CONNECTED"}]' > "$STUB_LIST_FILE"
: > "$CMUX_LOG"
[ -f "$AIGENTRY_WARP_TAB_CONFIG_DIR/telepty-$SID.toml" ] || fail "C: precondition — the tab config of $SID is missing"
set +e
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" close-for-sid "$SID" >/dev/null 2>"$T_TMP/c.err" </dev/null; RC=$?
set -e
[ "$RC" -eq 0 ] || fail "C: close-for-sid rc=$RC want 0. stderr: $(cat "$T_TMP/c.err")"
grep -qF "kill-session -t \$0" "$TMUX_STUB_STATE/log" || fail "C: the proven session was not killed by its id"
has_session "$NAME" && fail "C: the worker's tmux session is still alive"
[ -e "$AIGENTRY_WARP_TAB_CONFIG_DIR/telepty-$SID.toml" ] && fail "C: the tab config was not removed"
[ -e "$STATE/$SID.rec" ] && fail "C: the live record was not tombstoned on close"
[ -e "$STATE/$SID.closed" ] || fail "C: close left no tombstone"
[ -s "$CMUX_LOG" ] && fail "C: cmux was touched for a warp session:
$(cat "$CMUX_LOG")"
printf '%s' '[{"id":"t1304-nr","command":"claude","healthStatus":"CONNECTED"}]' > "$STUB_LIST_FILE"
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" close-for-sid t1304-nr >/dev/null 2>"$T_TMP/c2.err" </dev/null \
  || fail "C: close-for-sid (registered sid) failed: $(cat "$T_TMP/c2.err")"
has_session "aigentry-warp-t1304-nr" && fail "C: the registered warp session was not killed"
[ -s "$CMUX_LOG" ] && fail "C: cmux was touched for a registered warp session: $(cat "$CMUX_LOG")"

# ════ D) read_screen ═════════════════════════════════════════════════════════════════
printf 'fixture viewport line 1\n> ready\n' > "$TMUX_STUB_SCREEN"
AIGENTRY_WORKSPACE_HOST=warp cli open t1304-rs "$CWD" "claude --x" >/dev/null 2>"$T_TMP/d.err" \
  || fail "D: warp open for read_screen failed: $(cat "$T_TMP/d.err")"
RS_PANE=$(sed -n 's/^tmux_pane=//p' "$STATE/t1304-rs.rec")
got=$(env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" read-screen t1304-rs 2>/dev/null </dev/null) || fail "D: read-screen by sid failed"
[ "$got" = "$(cat "$TMUX_STUB_SCREEN")" ] || fail "D: read-screen by sid returned '$got'"
grep -qF "capture-pane -p -t $RS_PANE" "$TMUX_STUB_STATE/log" || fail "D: warp read-screen did not capture the RECORDED pane ($RS_PANE)"
got=$(env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" read-screen "telepty::t1304-rs" 2>/dev/null </dev/null) || fail "D: read-screen by handle failed"
[ "$got" = "$(cat "$TMUX_STUB_SCREEN")" ] || fail "D: read-screen by handle returned '$got'"
grep -q 'capture-pane.* -S ' "$TMUX_STUB_STATE/log" && fail "D: read-screen asked tmux for scrollback"
set +e
out=$(AIGENTRY_WORKSPACE_HOST=headless cli read-screen anything 2>/dev/null); rc=$?
set -e
[ "$rc" -eq 20 ] || fail "D: headless read-screen rc=$rc want 20 (unsupported)"
[ "$out" = "read_screen unsupported adapter=headless" ] || fail "D: unsupported answer is not one labelled line: '$out'"

# ════ G) the door loads platform.sh: forced tmux open through wh-cli.sh ═════════════
tmux new-session -d -s ctl >/dev/null
set +e
TOUT=$(AIGENTRY_WORKSPACE_HOST=tmux TMUX="$SOCK,1,0" cli open t1304-tm "$CWD" "claude --x" 2>"$T_TMP/g.err"); rc=$?
set -e
[ "$rc" -eq 0 ] || fail "G: a forced tmux open through wh-cli.sh failed (rc=$rc) — platform:: not loaded? $(cat "$T_TMP/g.err")"
case "$TOUT" in @[0-9]*) ;; *) fail "G: tmux open printed '$TOUT', want a window id" ;; esac
rec_has t1304-tm adapter=tmux && rec_has t1304-tm "handle=$TOUT" && rec_has t1304-tm "tmux_window=$TOUT" \
  || fail "G: the tmux record does not hold the window and its identity: $(cat "$STATE/t1304-tm.rec" 2>&1)"
TM_PANE=$(sed -n 's/^tmux_pane=//p' "$STATE/t1304-tm.rec")
got=$(env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" read-screen t1304-tm 2>/dev/null </dev/null) || fail "G: tmux read-screen by sid failed"
[ "$got" = "$(cat "$TMUX_STUB_SCREEN")" ] || fail "G: tmux read-screen returned '$got'"
grep -qF "capture-pane -p -t $TM_PANE" "$TMUX_STUB_STATE/log" || fail "G: tmux read-screen did not capture the recorded pane"
lk=$(env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" lookup t1304-tm 2>/dev/null </dev/null)
[ "$lk" = "$TOUT" ] || fail "G: tmux lookup='$lk' want '$TOUT'"
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" alive "$TOUT" 2>/dev/null </dev/null || fail "G: tmux alive on a live window was not 0"
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" close-for-sid t1304-tm 2>/dev/null </dev/null || fail "G: tmux close-for-sid failed"
grep -qF "kill-window -t $TOUT" "$TMUX_STUB_STATE/log" || fail "G: tmux close did not kill the window"
[ -e "$STATE/t1304-tm.rec" ] && fail "G: tmux record not tombstoned on close"
set +e
AIGENTRY_WORKSPACE_HOST=tmux cli alive "$TOUT" 2>/dev/null; rc=$?
set -e
[ "$rc" -eq 1 ] || fail "G: tmux alive on a killed window rc=$rc want 1"
[ -s "$CMUX_LOG" ] && fail "G: cmux was touched for a tmux session: $(cat "$CMUX_LOG")"

# ════ E) warp alive / list / prune; headless alive ═══════════════════════════════════
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" alive "telepty::t1304-rs" 2>/dev/null </dev/null || fail "E: warp alive on a live session was not 0"
set +e
TMUX_STUB_ANSWER="error connecting to $SOCK (Permission denied)" \
  env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" alive "telepty::t1304-rs" 2>/dev/null </dev/null; rc=$?
set -e
[ "$rc" -eq 0 ] || fail "E: a tmux that cannot answer made warp alive say gone (rc=$rc) — INV-17"
tmux __adopt aigentry-warp-ghost                 # named like ours, never opened by the layer
AIGENTRY_WORKSPACE_HOST=warp cli open t1304-dead "$CWD" "claude --x" >/dev/null 2>&1 || fail "E: second warp open failed"
ids=$(AIGENTRY_WORKSPACE_HOST=warp cli list-ids 2>/dev/null | sort | tr '\n' ' ')
[ "$ids" = "telepty::t1304-dead telepty::t1304-rs " ] || fail "E: warp list-ids='$ids' (want only the recorded, proven sessions)"
: > "$OSA_LOG"
c1=$(AIGENTRY_WORKSPACE_HOST=warp cli prune-orphans "t1304-rs,sid-A" "" 2>/dev/null)
[ "$c1" = "0" ] || fail "E: prune tick 1 closed $c1 (seen-twice debounce: want 0)"
has_session "aigentry-warp-t1304-dead" || fail "E: prune tick 1 closed a first-sighting candidate"
c2=$(AIGENTRY_WORKSPACE_HOST=warp cli prune-orphans "t1304-rs,sid-A" "" 2>/dev/null)
[ "$c2" = "1" ] || fail "E: prune tick 2 closed $c2, want 1"
has_session "aigentry-warp-t1304-dead" && fail "E: prune did not close the orphan's tmux session"
has_session "aigentry-warp-t1304-rs" || fail "E: prune closed a LIVE session"
has_session "aigentry-warp-ghost" || fail "E: prune closed a session no record proves (name prefix alone)"
[ -e "$STATE/t1304-dead.rec" ] && fail "E: prune left the closed orphan's live record"
[ -s "$OSA_LOG" ] && fail "E: prune took a GUI action: $(cat "$OSA_LOG")"
set +e
AIGENTRY_WORKSPACE_HOST=warp cli alive "telepty::t1304-dead" 2>/dev/null; rc=$?
set -e
[ "$rc" -eq 1 ] || fail "E: warp alive on a killed session rc=$rc want 1"
AIGENTRY_WORKSPACE_HOST=headless cli alive anything 2>/dev/null || fail "E: headless alive is not INDETERMINATE→alive (ADR D5)"

# ════ F) detection ═══════════════════════════════════════════════════════════════════
d=$(env -i PATH="/bin:/usr/bin" TERM_PROGRAM=WarpTerminal "$BASH_BIN" -c '. "$1"; detect_terminal' _ "$LIB" 2>/dev/null)
[ "$d" = "warp" ] || fail "F: TERM_PROGRAM=WarpTerminal detected '$d', want warp"
d=$(env -i PATH="/bin:/usr/bin" TERM_PROGRAM=WarpTerminal TMUX=/tmp/x "$BASH_BIN" -c '. "$1"; detect_terminal' _ "$LIB" 2>/dev/null)
[ "$d" = "tmux" ] || fail "F: inside tmux (in Warp) detected '$d', want tmux (registry order)"
a=$(env -i PATH="/bin:/usr/bin" TERM_PROGRAM=WarpTerminal "$BASH_BIN" -c '. "$1"; _wh_adapter' _ "$LIB" 2>/dev/null)
[ "$a" = "headless" ] || fail "F: the lifecycle auto rule picked '$a' for TERM_PROGRAM=WarpTerminal without a record"

# ════ untrusted sids/records: no traversal, no evaluation ════════════════════════════
printf 'v1\twarp\t$(touch %s)\n' "$T_TMP/pwned-record" > "$STATE/t1304-evil.rec"
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" lookup t1304-evil >/dev/null 2>&1 </dev/null || true
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" close-for-sid t1304-evil >/dev/null 2>&1 </dev/null || true
[ -e "$T_TMP/pwned-record" ] && fail "U: a record's content was evaluated"
mkdir -p "$T_TMP/outside"; printf 'v1\twarp\ttelepty::x\n' > "$T_TMP/outside/escape.rec"
set +e
env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" read-screen "../outside/escape" >/dev/null 2>"$T_TMP/u.err" </dev/null
set -e
grep -q 'adapter unknown' "$T_TMP/u.err" || fail "U: a traversing sid resolved through a record outside the state dir. stderr: $(cat "$T_TMP/u.err")"
set +e
AIGENTRY_WORKSPACE_HOST=warp cli open "../t1304-up" "$CWD" "claude --x" >/dev/null 2>&1; rc=$?
set -e
[ "$rc" -eq 2 ] || fail "U: a traversing sid was opened as warp (rc=$rc)"
[ -z "$(find "$T_TMP" -name '*t1304-up*' 2>/dev/null)" ] || fail "U: a traversing sid left a file: $(find "$T_TMP" -name '*t1304-up*')"

echo "T1304 PASS warp=schema/argv/attach/no-tmux/close-for-sid/read/alive/list/prune tmux=handle/read/close detect=WarpTerminal headless-alive=0"
