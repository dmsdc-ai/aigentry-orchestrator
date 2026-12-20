#!/usr/bin/env bash
# T25 — warp adapter: §17 graceful degrade, no-blind-close, INV-17 alive guard,
#       _wh_adapter selection (warp force-only / never auto-detected), wh_focus.
# Verdict 2026-05-30 surface-ownership. Tests source the lib + stub
# osascript/pgrep/uname/cmux/tmux on PATH or via a curated PATH. NO production edits.
# task 1304: warp alive/close are answered by tmux (ADR D3); round 5: 1)-3) open real
# recorded sessions against tests/dispatch/stubs/tmux, because the layer proves ownership.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
LIB="$REPO_ROOT/bin/lib/workspace-host.sh"
# Absolute bash so curated PATHs (used to hide pgrep/osascript) never lose the
# interpreter itself — `PATH=x bash -c` would otherwise search x for `bash`.
BASH_BIN="$(command -v bash)"

fail() { echo "FAIL[T25]: $*" >&2; exit 1; }

# Isolate all warp surface state under the tmp dir.
export AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"
mkdir -p "$AIGENTRY_WARP_SURFACE_DIR"

# ---------------------------------------------------------------------------
# Stub builders. Each records invocations so we can assert *no* destructive op.
# ---------------------------------------------------------------------------
OSA_LOG="$T_TMP/osascript-calls.log"; : > "$OSA_LOG"
PGREP_LOG="$T_TMP/pgrep-calls.log";   : > "$PGREP_LOG"

# osascript stub: logs argv, drains stdin (the heredoc), exit code from $1.
make_osascript() { # $1 = exit code to return
  cat > "$STUB_BIN/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OSA_LOG"
cat >/dev/null 2>&1 || true   # drain the AppleScript heredoc
exit ${1}
EOF
  chmod +x "$STUB_BIN/osascript"
}

# uname stub: forces the reported OS (to exercise the non-macOS degrade path).
make_uname() { # $1 = string to print
  cat > "$STUB_BIN/uname" <<EOF
#!/usr/bin/env bash
printf '%s\n' "${1}"
EOF
  chmod +x "$STUB_BIN/uname"
}

# pgrep stub: exit 0 (Warp "running") only when WARP_UP=1 and pattern matches.
make_pgrep() {
  cat > "$STUB_BIN/pgrep" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$PGREP_LOG"
if [ "\${WARP_UP:-0}" = "1" ]; then
  case "\$*" in *Warp.app*|*warp-terminal*) echo 99999; exit 0;; esac
fi
exit 1
EOF
  chmod +x "$STUB_BIN/pgrep"
}

rm_stub() { rm -f "$STUB_BIN/$1"; }

# tmux model (task 1304 r5): tests/dispatch/stubs/tmux. Warp alive/close/read prove the
# recorded session (socket, server incarnation, ids, @aigentry_attempt) before acting, so
# the sessions below are OPENED through the layer, exactly as a worker is.
t_stub_tmux
t_warp_opener
export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs"
open_warp() { # open_warp <sid> — a real warp open against the stubs (fast gate)
  PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=warp WARP_READY_TIMEOUT_MS=500 WARP_READY_INTERVAL_MS=10 \
    "$BASH_BIN" -c '. "'"$LIB"'"; wh_open "$1" "'"$T_TMP"'" "claude --x"' _ "$1" >/dev/null 2>&1 </dev/null \
    || fail "could not open warp session $1 against the stubs"
}
has_session() { tmux list-sessions 2>/dev/null | grep -qxF "aigentry-warp-$1"; }

# ===========================================================================
# 1) §17 graceful degrade — NO osascript + non-macOS uname:
#    _wh_warp_focus returns 0 (no-op + log), never throws. task 1304 r5: close of a
#    marker NO record proves is refused (1, nothing killed) — never a blind kill.
# ===========================================================================
make_uname "Linux"            # non-macOS
rm_stub osascript             # ensure NO osascript on the curated PATH
make_pgrep
DEGRADE_PATH="$STUB_BIN:/bin:/usr/bin"
out=$(PATH="$DEGRADE_PATH" AIGENTRY_WARP_SURFACE_DIR="$AIGENTRY_WARP_SURFACE_DIR" \
  "$BASH_BIN" -c '
    . "'"$LIB"'"
    _wh_warp_close "telepty::sid-deg"; echo "close=$?"
    _wh_warp_focus "telepty::sid-deg"; echo "focus=$?"
  ' 2>/dev/null)
echo "$out" | grep -q '^close=1$' || fail "warp close of an unrecorded marker was not refused (want 1): $out"
echo "$out" | grep -q '^focus=0$' || fail "warp focus did not degrade to 0 (non-macOS/no-osascript): $out"
grep -q 'kill-session' "$TMUX_STUB_STATE/log" 2>/dev/null && fail "an unrecorded marker reached tmux kill-session"

# ===========================================================================
# 2) _wh_warp_alive INV-17 mass-vanish guard (task 1304 r5: the recorded session, proven).
#    (a) tmux cannot answer (permission denied) -> INDETERMINATE -> alive (0)
#    (b) tmux ABSENT                            -> INDETERMINATE -> alive (0)
#    (c) proven present                         -> alive (0)
#    (d) its session was killed                 -> gone  (1)
#    (e) server restarted, ids reused, no marker-> INDETERMINATE -> alive (0)
#    (f) no tmux server on the recorded socket  -> gone  (1)   (r9 R10: restored)
# Never "gone" on an unprobeable or unproven path (the #486 guard).
# ===========================================================================
make_uname "Darwin"
SID_ALIVE="sid-warp-alive"; MARK_ALIVE="telepty::$SID_ALIVE"
open_warp "$SID_ALIVE"
alive_rc() { PATH="${2:-$STUB_BIN:/bin:/usr/bin}" "$BASH_BIN" -c '. "'"$LIB"'"; _wh_warp_alive "'"$1"'"; echo $?' 2>/dev/null; }
rc=$(TMUX_STUB_ANSWER="error connecting to /tmp/tmux-0/default (Permission denied)" alive_rc "$MARK_ALIVE")
[ "$rc" = "0" ] || fail "alive(tmux-unanswerable) returned '$rc', expected 0"
mv "$STUB_BIN/tmux" "$T_TMP/tmux.hidden"
rc=$(alive_rc "$MARK_ALIVE" "$STUB_BIN")
mv "$T_TMP/tmux.hidden" "$STUB_BIN/tmux"
[ "$rc" = "0" ] || fail "alive(no-tmux) returned '$rc', expected 0"
rc=$(alive_rc "$MARK_ALIVE")
[ "$rc" = "0" ] || fail "alive(proven present) returned '$rc', expected 0"
grep -qF "display-message -p -t %" "$TMUX_STUB_STATE/log" || fail "alive did not probe the recorded pane"
SID_GONE="sid-warp-gone"; MARK_GONE="telepty::$SID_GONE"
open_warp "$SID_GONE"
tmux kill-session -t "=aigentry-warp-$SID_GONE"
rc=$(alive_rc "$MARK_GONE")
[ "$rc" = "1" ] || fail "alive(its session killed) returned '$rc', expected 1 (gone)"
tmux __restart; tmux __adopt aigentry-warp-x; tmux __adopt aigentry-warp-y
rc=$(alive_rc "$MARK_ALIVE")
[ "$rc" = "0" ] || fail "alive(restarted server, ids reused) returned '$rc', expected 0 (indeterminate)"
rm -f "$TMUX_STUB_STATE"/srv.*   # the server on the recorded socket is gone: tmux answers "no server running"
rc=$(alive_rc "$MARK_ALIVE")
[ "$rc" = "1" ] || fail "alive(no tmux server) returned '$rc', expected 1 (gone)"

# ===========================================================================
# 3) No blind destructive op: _wh_warp_close never sends a key or touches a window. It
#    kills exactly the PROVEN session and removes what open wrote (tab config, pre-1304
#    sentinel). Accessibility is left to focus, which matches the window title EXACTLY
#    (`telepty::w-1` must never raise `telepty::w-10`).
# ===========================================================================
make_uname "Darwin"
cat > "$STUB_BIN/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OSA_LOG"
cat >> "$OSA_LOG.script" 2>/dev/null || true   # keep the AppleScript text
exit 1
EOF
chmod +x "$STUB_BIN/osascript"
: > "$OSA_LOG"; : > "$OSA_LOG.script"
SID_ORPH="sid-warp-orphan"; MARK_ORPH="telepty::$SID_ORPH"
open_warp "$SID_ORPH"
touch "$AIGENTRY_WARP_SURFACE_DIR/$SID_ORPH.live"
rc=$(PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WARP_SURFACE_DIR="$AIGENTRY_WARP_SURFACE_DIR" \
  "$BASH_BIN" -c '. "'"$LIB"'"; _wh_warp_close "'"$MARK_ORPH"'"; echo $?' 2>/dev/null)
[ "$rc" = "0" ] || fail "warp close returned '$rc', expected 0 (proven session released)"
grep -qF "kill-session -t \$" "$TMUX_STUB_STATE/log" || fail "close did not kill the proven session by id; log:
$(cat "$TMUX_STUB_STATE/log")"
has_session "$SID_ORPH" && fail "close left the worker's tmux session alive"
[ -s "$OSA_LOG" ] && fail "BLIND DESTRUCTIVE OP: close reached osascript:
$(cat "$OSA_LOG")"
[ -f "$AIGENTRY_WARP_SURFACE_DIR/$SID_ORPH.live" ] && fail "close did not remove the sentinel file"
# focus: one osascript call with the marker as argv, and an EXACT title comparison.
"$BASH_BIN" -c 'PATH="'"$STUB_BIN"':/bin:/usr/bin"; . "'"$LIB"'"; _wh_warp_focus "'"$MARK_ORPH"'"' >/dev/null 2>&1 \
  || fail "warp focus (window not found) did not degrade to 0"
grep -qF -- "- $MARK_ORPH" "$OSA_LOG" || fail "focus did not pass the marker as argv; log:
$(cat "$OSA_LOG")"
grep -qF '(name of w as string) is marker' "$OSA_LOG.script" || fail "focus does not match the window title EXACTLY; script:
$(cat "$OSA_LOG.script")"
grep -qF 'contains marker' "$OSA_LOG.script" && fail "focus still matches the title by substring; script:
$(cat "$OSA_LOG.script")"

# ===========================================================================
# 4) _wh_adapter selection.
# ===========================================================================
cat > "$STUB_BIN/warp" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$STUB_BIN/warp"
rm_stub cmux

a=$(PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=warp \
  "$BASH_BIN" -c '. "'"$LIB"'"; _wh_adapter' 2>/dev/null)
[ "$a" = "warp" ] || fail "_wh_adapter force-warp returned '$a', expected 'warp'"

# unset env, warp present, cmux ABSENT -> headless (warp NEVER auto-detected).
a=$(PATH="$STUB_BIN:/bin:/usr/bin" "$BASH_BIN" -c 'unset AIGENTRY_WORKSPACE_HOST; . "'"$LIB"'"; _wh_adapter' 2>/dev/null)
[ "$a" = "headless" ] || fail "_wh_adapter auto-detect (warp-on-PATH, no cmux) returned '$a', expected 'headless' (warp never auto-detected)"

# cmux present -> cmux
cat > "$STUB_BIN/cmux" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$STUB_BIN/cmux"
a=$(PATH="$STUB_BIN:/bin:/usr/bin" "$BASH_BIN" -c 'unset AIGENTRY_WORKSPACE_HOST; . "'"$LIB"'"; _wh_adapter' 2>/dev/null)
[ "$a" = "cmux" ] || fail "_wh_adapter auto-detect (cmux present) returned '$a', expected 'cmux'"

# ===========================================================================
# 5) wh_focus dispatch.
#    - cmux -> `cmux select-workspace --workspace <id>` (assert args via stub).
#    - headless -> no-op, return 0.
# ===========================================================================
CMUX_CALLS="$T_TMP/cmux-focus-calls.log"; : > "$CMUX_CALLS"
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
printf 'cmux %s\n' "\$*" >> "$CMUX_CALLS"
exit 0
EOF
chmod +x "$STUB_BIN/cmux"
rc=$(PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=cmux \
  "$BASH_BIN" -c '. "'"$LIB"'"; wh_focus ws-focus-x; echo $?' 2>/dev/null)
[ "$rc" = "0" ] || fail "wh_focus(cmux) returned '$rc', expected 0"
grep -qF "cmux select-workspace --workspace ws-focus-x" "$CMUX_CALLS" \
  || fail "wh_focus(cmux) did not call 'select-workspace --workspace ws-focus-x'; log:
$(cat "$CMUX_CALLS")"

rc=$(PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=headless \
  "$BASH_BIN" -c '. "'"$LIB"'"; wh_focus anything; echo $?' 2>/dev/null)
[ "$rc" = "0" ] || fail "wh_focus(headless) returned '$rc', expected 0 (no-op)"

echo "T25 PASS"
