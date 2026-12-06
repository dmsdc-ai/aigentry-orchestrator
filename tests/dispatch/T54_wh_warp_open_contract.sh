#!/usr/bin/env bash
# T54 — per-adapter contract test for warp `wh_open` (#608 Phase 2, ADR §5 D5 + §12
# BC1/BC2/BC3; re-pinned by task 1304 ADR D3 "Warp shows, tmux controls", and by round 5:
# the layer creates the worker's session DETACHED, marks it with the open's attempt id,
# and the Warp tab only ATTACHES to that exact session). This proves the warp contract:
#   A) handle ⇒ attached, proven session + tab_config: wh_open BLOCKS until a client is
#      attached to the session this attempt created and prints exactly "telepty::<sid>";
#      the deeplink was issued; the TOML is the documented schema; the pane command is the
#      single `tmux -S <socket> attach-session -t <$N>` line; the record holds the identity.
#   B) ready-gate timeout: no client ever attaches → return 3, NO handle, tab_config GC'd
#      and the session this attempt created is killed (and only that one).
#   C) spawn failure: the opener exits non-zero → return 2, NO handle, GC'd, session killed.
#   D) handle round-trips: emitted marker == wh_lookup(sid), from the record alone.
#   E) no Accessibility in the spawn path: on Linux (xdg-open) the same open succeeds and
#      osascript is never called by an open.
#   F) BC2 — ready_attestation declared: `process`.
#   G) BC1 — no V1 code path: no `telepty allow --on-ready`; the worker command is the one
#      given to the detached `new-session`.
#   H) BC2 — the public contract: 9 verbs + 1 composite + 3 #1162 agent-meta verbs +
#      task 1304's wh_read_screen.
#
# Hermetic — osascript / uname / open / xdg-open / tmux are stubbed (tests/dispatch/stubs/
# tmux models the server); NO real Warp app, NO tmux server, NO live cmux daemon 3848.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
LIB="$REPO_ROOT/bin/lib/workspace-host.sh"
BASH_BIN="$(command -v bash)"

fail() { echo "FAIL[T54]: $*" >&2; exit 1; }

SID="t54-warp"
MARK="telepty::$SID"
TMUX_NAME="aigentry-warp-$SID"
export AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"
export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs"
mkdir -p "$AIGENTRY_WARP_TAB_CONFIG_DIR"
TOML="$AIGENTRY_WARP_TAB_CONFIG_DIR/telepty-$SID.toml"
OSA_LOG="$T_TMP/osa-calls.log"; : > "$OSA_LOG"

t_stub_tmux
t_warp_opener
cat > "$STUB_BIN/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-Darwin}"
EOF
cat > "$STUB_BIN/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OSA_LOG"
exit 0
EOF
chmod +x "$STUB_BIN/uname" "$STUB_BIN/osascript"
PATH_W="$STUB_BIN:/bin:/usr/bin"
sessions() { tmux list-sessions 2>/dev/null | grep -cxF "$TMUX_NAME" || true; }

# run_warp_open <extra-env...> → OUT RC ERRTXT (forced warp adapter, fast gate).
run_warp_open() {
  rm -f "$TOML"; : > "$T_TMP/opener-calls.log"
  local errf="$T_TMP/err.txt"
  set +e
  OUT=$(
    env "$@" PATH="$PATH_W" AIGENTRY_WORKSPACE_HOST=warp \
      WARP_READY_TIMEOUT_MS=300 WARP_READY_INTERVAL_MS=10 \
      "$BASH_BIN" -c '. "'"$LIB"'"; wh_open "'"$SID"'" "'"$T_TMP/cwd"'" "claude --x"' 2>"$errf" </dev/null
  )
  RC=$?
  set -e
  ERRTXT=$(cat "$errf" 2>/dev/null || true)
}

# --- A: a client attaches to the proven session → marker, rc 0 -------------------
run_warp_open
[ "$RC" -eq 0 ]                          || fail "A: rc=$RC want 0 (err: $ERRTXT)"
printf '%s\n' "$OUT" | grep -qx "$MARK"  || fail "A: stdout='$OUT' want exactly '$MARK'"
[ "$(sessions)" = 1 ]                    || fail "A: the worker's tmux session does not exist"
[ -f "$TOML" ]                           || fail "A: tab_config TOML not written"
grep -qF "warp://tab_config/telepty-$SID" "$T_TMP/opener-calls.log" || fail "A: deeplink not issued"
grep -qxF "title = \"$MARK\"" "$TOML"    || fail "A: TOML title != marker. TOML:
$(cat "$TOML")"
grep -qxF "name = \"$MARK\"" "$TOML"     || fail "A: TOML has no top-level name"
grep -qxF '[[panes]]' "$TOML"            || fail "A: TOML has no [[panes]] table"
grep -qxF 'type = "terminal"' "$TOML"    || fail "A: pane type is not terminal"
grep -qF '[[tabs]]' "$TOML"              && fail "A: TOML still carries the [[tabs]] schema"
grep -qF "new-session -d -s $TMUX_NAME " "$TMUX_STUB_STATE/log" || fail "A: the session was not created detached by name. log:
$(cat "$TMUX_STUB_STATE/log")"
grep -qF "attach-session -t \$" "$TMUX_STUB_STATE/log" || fail "A: the tab never attached to the exact session id"
grep -qF "set-option -t \$" "$TMUX_STUB_STATE/log" || fail "A: the attempt marker was not set on the session"
grep -qx 'state=open' "$AIGENTRY_WH_STATE_DIR/$SID.rec" && grep -q '^tmux_pane=%' "$AIGENTRY_WH_STATE_DIR/$SID.rec" \
  || fail "A: the record does not hold the session identity: $(cat "$AIGENTRY_WH_STATE_DIR/$SID.rec" 2>&1)"

# --- G: BC1 — no V1 code path; the pane command is the attach line ---------------
# (task 1304 r6: checked right after A, while the tab config A wrote still exists — D's
# close removes it, which is what made this leg read a missing file in round 5.)
grep -qF -- '--on-ready' "$TOML" "$TMUX_STUB_STATE/log" && fail "G: V1 leaked — a telepty --on-ready hook"
grep -qF "attach-session -t '\$" "$TOML" || fail "G: the pane command is not the exact-id attach line. TOML:
$(cat "$TOML")"

# --- D: handle round-trips through wh_lookup (record only) -----------------------
lk=$(PATH="$PATH_W" AIGENTRY_WORKSPACE_HOST=warp "$BASH_BIN" -c '. "'"$LIB"'"; wh_lookup "'"$SID"'"' 2>/dev/null)
[ "$lk" = "$MARK" ]                      || fail "D: wh_lookup='$lk' != emitted marker '$MARK'"
PATH="$PATH_W" AIGENTRY_WORKSPACE_HOST=warp "$BASH_BIN" -c '. "'"$LIB"'"; wh_close "'"$MARK"'"' >/dev/null 2>&1 \
  || fail "D: closing the proven session failed"
[ "$(sessions)" = 0 ]                    || fail "D: close left the session"

# --- B: no client attaches → rc 3, NO handle, GC'd, this attempt's session killed --
T_WARP_OPEN_RUN=0 run_warp_open
[ "$RC" -eq 3 ]                          || fail "B: rc=$RC want 3 (err: $ERRTXT)"
printf '%s\n' "$OUT" | grep -q 'telepty::' && fail "B: emitted a handle: '$OUT'"
printf '%s\n' "$ERRTXT" | grep -q 'no client attached' || fail "B: stderr missing the actionable message: '$ERRTXT'"
[ -f "$TOML" ]                           && fail "B: tab_config not GC'd"
[ "$(sessions)" = 0 ]                    || fail "B: the session this attempt created was not killed"

# --- C: opener fails → rc 2, NO handle, GC'd, session killed ----------------------
T_WARP_OPEN_FAIL=1 run_warp_open
[ "$RC" -eq 2 ]                          || fail "C: rc=$RC want 2 (err: $ERRTXT)"
printf '%s\n' "$OUT" | grep -q 'telepty::' && fail "C: emitted a handle: '$OUT'"
printf '%s\n' "$ERRTXT" | grep -q 'UNKNOWN' || fail "C: the opener failure claims more than it observed: '$ERRTXT'"
[ -f "$TOML" ]                           && fail "C: tab_config not GC'd"
[ "$(sessions)" = 0 ]                    || fail "C: the session this attempt created was not killed"

# --- E: Linux (xdg-open, no AX) opens the same way; no osascript ------------------
: > "$OSA_LOG"
run_warp_open FAKE_UNAME=Linux
[ "$RC" -eq 0 ]                          || fail "E: Linux open rc=$RC want 0 (err: $ERRTXT)"
printf '%s\n' "$OUT" | grep -qx "$MARK"  || fail "E: Linux stdout='$OUT'"
# r9 (R10): restored from the base — the tmux-backed open declares no DEGRADED AX gate.
printf '%s\n' "$ERRTXT" | grep -q 'DEGRADED' && fail "E: the tmux-backed open still declares a DEGRADED AX gate: '$ERRTXT'"
[ -s "$OSA_LOG" ] && fail "E: an open called osascript"

# --- F: BC2 ready_attestation declared --------------------------------------------
att=$(PATH="$PATH_W" "$BASH_BIN" -c '. "'"$LIB"'"; _wh_warp_ready_attestation')
[ "$att" = "process" ]                   || fail "F: warp ready_attestation='$att' want 'process'"
# r9 (R10): restored from the base — the same attestation on Linux.
att2=$(PATH="$PATH_W" FAKE_UNAME=Linux "$BASH_BIN" -c '. "'"$LIB"'"; _wh_warp_ready_attestation')
[ "$att2" = "process" ]                  || fail "F: warp ready_attestation(Linux)='$att2' want 'process'"

# --- H: BC2 — the public verb set --------------------------------------------------
verbs=$("$BASH_BIN" -c '. "'"$LIB"'"; declare -F | sed -n "s/^declare -f //p" | grep "^wh_" | sort | tr "\n" " "')
# task 1304 ADR D4: wh_read_screen reopens the boundary on purpose (readiness reads it).
want="wh_adopt_for_sid wh_agent_meta_caps wh_agent_meta_clear wh_agent_meta_set wh_alive wh_clear_status wh_close wh_close_for_sid wh_focus wh_list_ids wh_lookup wh_open wh_prune_orphans wh_read_screen wh_set_status "
[ "$verbs" = "$want" ] || fail "H: public verb set drift.
  got:  $verbs
  want: $want"

echo "T54 PASS"
