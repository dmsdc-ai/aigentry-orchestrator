#!/usr/bin/env bash
# T27 — sole surface-close + idempotency (verdict 2026-05-30 §4/§6):
#   * session-cleanup.sh routes surface-close through wh_close EXACTLY ONCE
#     (the SOLE orchestrator close path — no second/direct cmux close-workspace).
#   * a transient DOUBLE wh_close (telepty-rollout window) is an idempotent
#     no-op: an already-gone host returns 0, never a hard failure.
# Stubs telepty/cmux/curl on PATH (session-cleanup.sh does NOT override PATH).
# NO production edits.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
CLEANUP="$REPO_ROOT/bin/session-cleanup.sh"
LIB="$REPO_ROOT/bin/lib/workspace-host.sh"
BASH_BIN="$(command -v bash)"

fail() { echo "FAIL[T27]: $*" >&2; exit 1; }

# curl stub: DELETE registry → 404 (already gone). Fast + offline.
cat > "$STUB_BIN/curl" <<'EOF'
#!/usr/bin/env bash
echo 404
EOF
chmod +x "$STUB_BIN/curl"

# ===========================================================================
# 1) SOLE close: session-cleanup.sh sid-x → wh_close → exactly ONE
#    `cmux close-workspace --workspace ws-x`. No duplicate/direct close.
# ===========================================================================
CMUX_CALLS="$T_TMP/cmux-calls.log"; : > "$CMUX_CALLS"
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CMUX_CALLS"
$T_CMUX_TREE_ROUTE
case "\$1" in
  list-workspaces) [ "\${2:-}" = "--json" ] && echo '[{"id":"ws-x"}]';;
  close-workspace) exit 0;;   # close succeeds
  *) exit 0;;
esac
EOF
chmod +x "$STUB_BIN/cmux"

# telepty list maps sid-x → cmuxWorkspaceId ws-x
printf '%s' '[{"id":"sid-x","healthStatus":"CONNECTED","cmuxWorkspaceId":"ws-x"}]' > "$STUB_LIST_FILE"
# task 1304 r6 (F01): the close is proven by the record wh_open writes for a cmux session
# (workspace + surface ids) and cmux tree's answer for it — seeded here.
t_cmux_seed sid-x ws-x

AIGENTRY_WORKSPACE_HOST=cmux bash "$CLEANUP" sid-x >/dev/null 2>&1 \
  || fail "session-cleanup.sh sid-x exited non-zero on a healthy close"

n=$(grep -c "close-workspace --workspace ws-x" "$CMUX_CALLS" || true)
[ "$n" = "1" ] \
  || fail "expected EXACTLY ONE surface close-workspace call (sole-close), got $n; calls:
$(cat "$CMUX_CALLS")"

# 1b) r6 (F01): the same row with NOTHING proving it (no record; telepty gives no surface
#     or owner) is refused — session-cleanup exits non-zero and NO close-workspace is sent.
: > "$CMUX_CALLS"
printf '%s' '[{"id":"sid-y","healthStatus":"CONNECTED","cmuxWorkspaceId":"ws-y"}]' > "$STUB_LIST_FILE"
set +e
AIGENTRY_WORKSPACE_HOST=cmux bash "$CLEANUP" sid-y >/dev/null 2>&1; rc=$?
set -e
[ "$rc" -ne 0 ] || fail "1b: session-cleanup of an unproven cmux session exited 0"
grep -q "close-workspace" "$CMUX_CALLS" && fail "1b: an unproven workspace was closed; calls:
$(cat "$CMUX_CALLS")"

# ===========================================================================
# 2) Idempotent double wh_close: an already-gone host returns 0 BOTH times.
#    cmux stub: close-workspace FAILS (already gone) + the liveness re-probe
#    answers "Tab not found" → _wh_cmux_close sees a genuine gone verdict → 0.
#
#    #835: that re-probe answer used to be modelled as SILENCE (the catch-all
#    `exit 0` with no output), which the adapter read as gone. Silence is no
#    longer an answer, so the stub now gives the one a real cmux gives — an
#    `Error:` line on stderr (verified against cmux 0.64.20). The claim under
#    test is unchanged; it is now made against the shape the tool produces.
# ===========================================================================
cat > "$STUB_BIN/cmux" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = --json ] && [ "${4:-}" = tree ] && exec "${STUB_BIN:?}/cmux-tree" "$@"
case "$1" in
  list-workspaces) [ "${2:-}" = "--json" ] && echo '[]';;  # ws-gone absent
  close-workspace) exit 1;;                                  # "fails" = already gone
  sidebar-state)   echo "Error: ERROR: Tab not found" >&2; exit 1;;
  *) exit 0;;
esac
EOF
chmod +x "$STUB_BIN/cmux"

# task 1304 r6 (F01): ws-gone is RECORDED as a session's workspace (seeded record, no
# cmux tree entry), so cmux tree's invalid-workspace answer proves it gone: 0, then 0 again
# from its tombstone.
t_cmux_seed sid-gone ws-gone "" gone
out=$(AIGENTRY_WORKSPACE_HOST=cmux "$BASH_BIN" -c '
  . "'"$LIB"'"
  wh_close ws-gone; echo "first=$?"
  wh_close ws-gone; echo "second=$?"
' 2>/dev/null)
echo "$out" | grep -q '^first=0$'  || fail "first wh_close(already-gone) not 0: $out"
echo "$out" | grep -q '^second=0$' || fail "second wh_close(already-gone) not 0 (not idempotent): $out"
# 2b) r6 (F01): a handle no record and no telepty binding proves is refused (1), not 0.
out=$(AIGENTRY_WORKSPACE_HOST=cmux "$BASH_BIN" -c '
  . "'"$LIB"'"
  wh_close ws-unproven; echo "rc=$?"
' 2>"$T_TMP/2b.err")
echo "$out" | grep -q '^rc=1$' || fail "2b: wh_close of an unproven handle not 1: $out"
grep -q 'wh_close_refused=unproven' "$T_TMP/2b.err" || fail "2b: the refusal is not labelled: $(cat "$T_TMP/2b.err")"

# ===========================================================================
# 3) Idempotency across the other adapters (double-close = 0,0).
#    headless: pure no-op. warp: degrade no-op (non-macOS uname → no UI-script).
# ===========================================================================
out=$(AIGENTRY_WORKSPACE_HOST=headless "$BASH_BIN" -c '
  . "'"$LIB"'"
  wh_close any; echo "first=$?"
  wh_close any; echo "second=$?"
' 2>/dev/null)
echo "$out" | grep -q '^first=0$'  || fail "headless first wh_close not 0: $out"
echo "$out" | grep -q '^second=0$' || fail "headless second wh_close not 0: $out"

# warp: force non-macOS via uname stub (no UI-scripting is involved in close) → 0,0.
cat > "$STUB_BIN/uname" <<'EOF'
#!/usr/bin/env bash
printf 'Linux\n'
EOF
chmod +x "$STUB_BIN/uname"
# task 1304 D3/r5: warp close is a PROVEN `tmux kill-session`, so the session is opened
# through the layer against the shared tmux model first; the first close kills it, the
# second finds the tombstone and tmux's "no such pane" answer → 0,0.
t_stub_tmux
t_warp_opener
export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs"
PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=warp WARP_READY_TIMEOUT_MS=500 WARP_READY_INTERVAL_MS=10 \
  "$BASH_BIN" -c '. "'"$LIB"'"; wh_open sid-w "'"$T_TMP"'" "claude --x"' >/dev/null 2>&1 </dev/null \
  || fail "could not open the warp fixture session against the stubs"
export AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"; mkdir -p "$AIGENTRY_WARP_SURFACE_DIR"
out=$(PATH="$STUB_BIN:/bin:/usr/bin" AIGENTRY_WORKSPACE_HOST=warp \
  AIGENTRY_WARP_SURFACE_DIR="$AIGENTRY_WARP_SURFACE_DIR" "$BASH_BIN" -c '
  . "'"$LIB"'"
  wh_close "telepty::sid-w"; echo "first=$?"
  wh_close "telepty::sid-w"; echo "second=$?"
' 2>/dev/null)
echo "$out" | grep -q '^first=0$'  || fail "warp first wh_close (degrade) not 0: $out"
echo "$out" | grep -q '^second=0$' || fail "warp second wh_close (degrade) not 0: $out"

echo "T27 PASS"
