#!/usr/bin/env bash
# T1304B — task 1304 round 6 (F01): a cmux workspace is closed only with POSITIVE proof that
# it is the session's (Root's decisions Q1 = B, Q3).
#
#   B1 no record + telepty's (cmuxWorkspaceId, cmuxSurfaceId) pair, cmux tree shows the
#      surface inside the workspace and its tty is the ownerPid's tty → closed; the proof
#      was actually read (tree + ps consulted).
#   B2 the tty differs → refused (1, labelled), nothing closed.
#   B3 the surface is not inside the workspace → refused.
#   B4 cmux tree unreadable (malformed reply; transport error) → refused.
#   B5 the owner process is gone → refused.
#   B6 THE INCIDENT ROW: a worker whose telepty row carries the CONTROLLER's workspace and
#      surface (no terminal=tmux hint) → refused, by close-for-sid and by a close of the
#      bare workspace id (session-cleanup's lookup-then-close shape).
#   B7 a close of the bare workspace id with a VALID binding → closed.
#   Q3a open records the workspace and surface ids cmux tree answers for the new ref; the
#       record then proves the close of a deregistered worker (title fallback + identity).
#   Q3b the record decides: its surface no longer in the workspace → refused.
#   Q3c the ids cannot be read at open → open still succeeds with one loud line; the record
#       has no identity, and without a telepty binding the close is refused.
#   P  prune closes a RECORDED orphan workspace (proved) and never an unrecorded one that
#      merely sits in the role sandbox with a dead sid as its title.
#
# Hermetic: a recording cmux stub (tree routed to stubs/cmux-tree), stubs/ps for the owner's
# tty, the suite telepty stub. Fixture ids, ttys and pids only.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
CLI="$REPO_ROOT/bin/wh-cli.sh"
BASH_BIN="$(command -v bash)"
STATE="$AIGENTRY_WH_STATE_DIR"

fail() { echo "FAIL[T1304B]: $*" >&2; exit 1; }

CMUX_LOG="$T_TMP/cmux.log"; : > "$CMUX_LOG"
WS_JSON="$T_TMP/workspaces.json"; printf '%s' '{"workspaces":[]}' > "$WS_JSON"
printf '%s' 'workspace:60' > "$T_TMP/next-ref"
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CMUX_LOG"
$T_CMUX_TREE_ROUTE
if [ "\$1" = "--json" ] && [ "\$2" = "list-workspaces" ]; then cat "$WS_JSON"; exit 0; fi
case "\$1" in
  new-workspace)   echo "OK \$(cat "$T_TMP/next-ref")" ;;
  list-workspaces) echo "  \$(cat "$T_TMP/next-ref")  fixture" ;;
  surface-health)  echo "surface:9  type=terminal in_window=false" ;;
  read-screen)     echo "  prompt" ;;
  sidebar-state)   echo "state: active" ;;
  *) : ;;
esac
exit 0
EOF
chmod +x "$STUB_BIN/cmux"
export CMUX="$STUB_BIN/cmux" CMUX_READY_TIMEOUT_MS=500 CMUX_READY_INTERVAL_MS=10
export AIGENTRY_CMUX_ORPHAN_LEDGER="$T_TMP/cmux-ledger.json"
t_cmux_tree
OWNER=41304; t_cmux_owner "$OWNER" ttys020

cli() { AIGENTRY_WORKSPACE_HOST=cmux "$BASH_BIN" "$CLI" "$@" </dev/null; }
# row <sid> <workspace> <surface> <ownerPid> — the session's telepty row
row() { printf '[{"id":"%s","command":"claude","healthStatus":"CONNECTED","backend":"cmux","cmuxWorkspaceId":"%s","cmuxSurfaceId":"%s","ownerPid":%s}]' "$1" "$2" "$3" "$4" > "$STUB_LIST_FILE"; }
closes() { grep -c '^close-workspace' "$CMUX_LOG" | tr -d ' ' || true; }
refused() { # <label> <sid> — close-for-sid answers 1, labelled, nothing closed
  local before rc=0; before=$(closes); : > "$T_TMP/r.err"
  cli close-for-sid "$2" >/dev/null 2>"$T_TMP/r.err" || rc=$?
  [ "$rc" -eq 1 ] || fail "$1: close-for-sid rc=$rc want 1. stderr: $(cat "$T_TMP/r.err")"
  grep -q 'wh_close_refused=unproven' "$T_TMP/r.err" || fail "$1: the refusal is not labelled: $(cat "$T_TMP/r.err")"
  [ "$(closes)" = "$before" ] || fail "$1: a close-workspace was sent: $(cat "$CMUX_LOG")"
}

W1="F1304B01-0000-4000-8000-000000000001"; S1="F1304B01-0000-4000-8000-0000000000A1"
W2="F1304B02-0000-4000-8000-000000000002"; S2="F1304B02-0000-4000-8000-0000000000A2"
W3="F1304B03-0000-4000-8000-000000000003"; S3="F1304B03-0000-4000-8000-0000000000A3"
CTRL="E6BB270F-0000-4000-8000-00000000C0DE"; CTRL_S="7879253D-0000-4000-8000-00000000C0DE"
t_cmux_tree_line "$W1" "$S1" ttys020
t_cmux_tree_line "$W2" "$S2" ttys011
t_cmux_tree_line "$W3" "$S3" ttys020
t_cmux_tree_line "$CTRL" "$CTRL_S" ttys011

# ── B1 the verified binding closes, and the proof was read ──────────────────────────
row b1 "$W1" "$S1" "$OWNER"; : > "$T_TMP/cmux-tree.log"; : > "$STUB_PS_LOG"
cli close-for-sid b1 >/dev/null 2>"$T_TMP/b1.err" || fail "B1: a verified binding was not closed: $(cat "$T_TMP/b1.err")"
grep -qx "close-workspace --workspace $W1" "$CMUX_LOG" || fail "B1: no close-workspace for $W1: $(cat "$CMUX_LOG")"
grep -qx "tree $W1" "$T_TMP/cmux-tree.log" || fail "B1: cmux tree was not consulted"
grep -qF -- "-p $OWNER" "$STUB_PS_LOG" || fail "B1: the owner's tty was not consulted"

# ── B2..B5 every weaker shape is refused ───────────────────────────────────────────
row b2 "$W2" "$S2" "$OWNER"; refused B2-tty-differs b2
row b3 "$W3" "F1304B03-0000-4000-8000-0000000000FF" "$OWNER"; refused B3-surface-absent b3
row b4 "$W1" "$S1" "$OWNER"
printf garbage > "$T_TMP/cmux-tree.mode"; refused B4-tree-malformed b4
printf refused > "$T_TMP/cmux-tree.mode"; refused B4-tree-transport b4
rm -f "$T_TMP/cmux-tree.mode"
row b5 "$W1" "$S1" 41399; refused B5-owner-gone b5

# ── B6 the incident row: the controller's workspace + surface on a worker's row ──────
row b6-worker "$CTRL" "$CTRL_S" "$OWNER"
refused B6-incident-by-sid b6-worker
before=$(closes); rc=0
cli close "$CTRL" >/dev/null 2>"$T_TMP/b6.err" || rc=$?
[ "$rc" -eq 1 ] || fail "B6: a close of the controller's workspace id via the incident row rc=$rc want 1"
[ "$(closes)" = "$before" ] || fail "B6: the controller's workspace was closed"

# ── B7 the bare workspace id (lookup-then-close) with a valid binding ────────────────
row b7 "$W1" "$S1" "$OWNER"; before=$(closes)
cli close "$W1" >/dev/null 2>"$T_TMP/b7.err" || fail "B7: close of a verified bare id failed: $(cat "$T_TMP/b7.err")"
[ "$(closes)" -gt "$before" ] || fail "B7: no close-workspace"

# ── Q3a open records the identity; the record proves a deregistered worker's close ───
printf '%s' '[]' > "$STUB_LIST_FILE"
printf '%s' 'workspace:61' > "$T_TMP/next-ref"
t_cmux_tree_line "F1304B61-0000-4000-8000-000000000061" "F1304B61-0000-4000-8000-0000000000A1" ttys061 workspace:61
cli open q3a "$T_TMP" "claude" >"$T_TMP/q3a.out" 2>"$T_TMP/q3a.err" || fail "Q3a: open failed: $(cat "$T_TMP/q3a.err")"
grep -qx 'cmux_workspace=F1304B61-0000-4000-8000-000000000061' "$STATE/q3a.rec" \
  && grep -qx 'cmux_surface=F1304B61-0000-4000-8000-0000000000A1' "$STATE/q3a.rec" \
  || fail "Q3a: the record does not hold the ids cmux tree answered: $(cat "$STATE/q3a.rec")"
grep -q 'WARN open' "$T_TMP/q3a.err" && fail "Q3a: a successful capture warned"
printf '%s' "{\"workspaces\":[{\"ref\":\"workspace:61\",\"title\":\"q3a\",\"current_directory\":\"$T_TMP\"}]}" > "$WS_JSON"
before=$(closes)
cli close-for-sid q3a >/dev/null 2>"$T_TMP/q3a-close.err" || fail "Q3a: the recorded workspace was not closed: $(cat "$T_TMP/q3a-close.err")"
grep -qx 'close-workspace --workspace F1304B61-0000-4000-8000-000000000061' "$CMUX_LOG" || fail "Q3a: no close-workspace for workspace:61's proven id (r9 R05)"

# ── Q3b the record decides: its surface is no longer in that workspace ───────────────
printf '%s' 'workspace:62' > "$T_TMP/next-ref"
t_cmux_tree_line "F1304B62-0000-4000-8000-000000000062" "F1304B62-0000-4000-8000-0000000000A1" ttys062 workspace:62
cli open q3b "$T_TMP" "claude" >/dev/null 2>"$T_TMP/q3b.err" || fail "Q3b: open failed: $(cat "$T_TMP/q3b.err")"
sed 's/^F1304B62-0000-4000-8000-000000000062|F1304B62-0000-4000-8000-0000000000A1|/F1304B62-0000-4000-8000-000000000062|F1304B62-0000-4000-8000-0000000000B2|/' \
  "$T_TMP/cmux-tree.txt" > "$T_TMP/cmux-tree.new" && mv "$T_TMP/cmux-tree.new" "$T_TMP/cmux-tree.txt"
printf '%s' "{\"workspaces\":[{\"ref\":\"workspace:62\",\"title\":\"q3b\",\"current_directory\":\"$T_TMP\"}]}" > "$WS_JSON"
refused Q3b-surface-replaced q3b

# ── Q3c capture fails: open succeeds, one loud line, no identity → close refused ─────
printf '%s' 'workspace:63' > "$T_TMP/next-ref"      # cmux tree does not know workspace:63
cli open q3c "$T_TMP" "claude" >"$T_TMP/q3c.out" 2>"$T_TMP/q3c.err" || fail "Q3c: open failed when only the capture failed"
[ "$(cat "$T_TMP/q3c.out")" = "workspace:63" ] || fail "Q3c: open did not print the ref"
[ "$(grep -c 'WARN open' "$T_TMP/q3c.err" | tr -d ' ')" = 1 ] || fail "Q3c: want exactly one loud line: $(cat "$T_TMP/q3c.err")"
grep -q '^cmux_' "$STATE/q3c.rec" && fail "Q3c: a record without a capture claims an identity"
printf '%s' "{\"workspaces\":[{\"ref\":\"workspace:63\",\"title\":\"q3c\",\"current_directory\":\"$T_TMP\"}]}" > "$WS_JSON"
refused Q3c-no-identity-no-binding q3c

# ── P prune: the recorded orphan closes, an unrecorded sandbox workspace never does ───
SANDBOX="$AIGENTRY_ROLE_SANDBOX_DIR"; mkdir -p "$SANDBOX"
printf '%s' 'workspace:64' > "$T_TMP/next-ref"
t_cmux_tree_line "F1304B64-0000-4000-8000-000000000064" "F1304B64-0000-4000-8000-0000000000A1" ttys064 workspace:64
cli open pr-rec "$SANDBOX/pr-rec" "claude" >/dev/null 2>&1 || fail "P: open failed"
printf '%s' "{\"workspaces\":[{\"ref\":\"workspace:64\",\"title\":\"pr-rec\",\"current_directory\":\"$SANDBOX/pr-rec\"},{\"ref\":\"workspace:65\",\"title\":\"pr-ghost\",\"current_directory\":\"$SANDBOX/pr-ghost\"}]}" > "$WS_JSON"
t_cmux_tree_line "F1304B65-0000-4000-8000-000000000065" "F1304B65-0000-4000-8000-0000000000A1" ttys065 workspace:65
rm -f "$AIGENTRY_CMUX_ORPHAN_LEDGER"
for tick in 1 2 3; do cli prune-orphans "other-live" "" >/dev/null 2>>"$T_TMP/prune.err"; done
grep -qx 'close-workspace --workspace F1304B64-0000-4000-8000-000000000064' "$CMUX_LOG" || fail "P: the recorded orphan was not pruned: $(cat "$T_TMP/prune.err")"
grep -Eq 'close-workspace --workspace (workspace:65|F1304B65-0000-4000-8000-000000000065)' "$CMUX_LOG" && fail "P: an UNRECORDED sandbox workspace was pruned"
grep -q 'wh_close_refused=unproven' "$T_TMP/prune.err" || fail "P: the unrecorded workspace's refusal is not labelled"

echo "T1304B PASS B1..B7 Q3a..Q3c P"
