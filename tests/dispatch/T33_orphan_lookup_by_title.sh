#!/usr/bin/env bash
# T33 — _wh_cmux_lookup MUST fall back to cmux-title match for a telepty-orphan
# (#523). Motivating incident: T32 stubbed wh_close_for_sid and so MASKED the
# fact that the REAL lookup returns empty for an orphan (telepty has no record),
# leaving wh_close_for_sid with an empty host_id → silent return 0, no close.
#
# Setup (REAL lookup, NOTHING stubbed on the resolve path):
#   - `telepty list --json` returns [] → no telepty record for the sid (orphan).
#   - cmux `--json list-workspaces` reports a workspace whose TITLE == the sid.
# Assert:
#   1. `_wh_cmux_lookup <sid> ""` resolves the cmux ref via the title fallback.
#   2. `wh_close_for_sid <sid>` actually invokes `cmux close-workspace` on that ref.
# TDD: RED before the fallback exists (lookup returns empty), GREEN after.
# Throwaway sid/title only — the stub cmux records calls, never touches a live ws.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"

fail() { echo "FAIL[T33]: $*" >&2; exit 1; }

ORPHAN="orphan-sid-T33"
REF="workspace:7"
CLOSE_CALLS="$T_TMP/cmux-close.log"; : > "$CLOSE_CALLS"
WS_JSON="$T_TMP/cmux-workspaces.json"
export CLOSE_CALLS

# telepty has NO record of the orphan → list --json returns [].
printf '%s' '[]' > "$STUB_LIST_FILE"

# cmux reports exactly one workspace whose title == the orphan sid (the orphan
# title == sid invariant verified live by the orchestrator).
printf '%s' "{\"workspaces\":[{\"ref\":\"$REF\",\"title\":\"$ORPHAN\",\"current_directory\":\"$HOME/.aigentry/role-sandbox/$ORPHAN\"}]}" > "$WS_JSON"

# Stub cmux on PATH. Real call shapes: `cmux --json list-workspaces` and
# `cmux close-workspace --workspace <ref>` / `cmux sidebar-state --workspace <ref>`.
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
$T_CMUX_TREE_ROUTE
if [ "\$1" = "--json" ] && [ "\$2" = "list-workspaces" ]; then
  cat "$WS_JSON"
  exit 0
fi
case "\$1" in
  close-workspace) echo "\$3" >> "$CLOSE_CALLS"; exit 0;;
  sidebar-state)   echo "alive"; exit 0;;
  *) exit 0;;
esac
EOF
chmod +x "$STUB_BIN/cmux"

# task 1304 r6 (F01): the #523 title fallback applies only to a sid whose RECORD names cmux,
# and the close is proven by that record's workspace/surface ids against cmux tree (the
# ref resolves to the recorded workspace). Seeded: the record wh_open writes, and the tree.
t_cmux_seed "$ORPHAN" "f1330001-0000-4000-8000-000000000007" "$REF"

# 1. REAL lookup resolves the ref via the title fallback.
out=$(AIGENTRY_WORKSPACE_HOST=cmux bash -c "
  set -e
  . '$REPO_ROOT/bin/lib/workspace-host.sh'
  echo \"lookup=\$(_wh_cmux_lookup '$ORPHAN' '')\"
")
echo "$out" | grep -qx "lookup=$REF" \
  || fail "_wh_cmux_lookup did NOT resolve orphan by title==sid. got: $out"

# 2. wh_close_for_sid drives a real close on the resolved ref.
AIGENTRY_WORKSPACE_HOST=cmux bash -c "
  set -e
  . '$REPO_ROOT/bin/lib/workspace-host.sh'
  wh_close_for_sid '$ORPHAN'
"
# r9 (R05): the close names the workspace id the proof established, not the ref
grep -qx "f1330001-0000-4000-8000-000000000007" "$CLOSE_CALLS" \
  || fail "wh_close_for_sid did NOT close the orphan ref ($REF) by its proven workspace id. close log:
$(cat "$CLOSE_CALLS")"

# 3. r6 (F01): an orphan this layer NEVER recorded, titled with its sid, is neither
#    returned by the lookup nor closed — close-for-sid refuses (1), labelled with the
#    command an operator runs by hand.
UNREC="orphan-unrecorded-T33"
printf '%s' "{\"workspaces\":[{\"ref\":\"workspace:8\",\"title\":\"$UNREC\",\"current_directory\":\"$HOME/.aigentry/role-sandbox/$UNREC\"}]}" > "$WS_JSON"
: > "$CLOSE_CALLS"
out=$(AIGENTRY_WORKSPACE_HOST=cmux bash -c "
  . '$REPO_ROOT/bin/lib/workspace-host.sh'
  echo \"lookup=\$(_wh_cmux_lookup '$UNREC' '')\"
  wh_close_for_sid '$UNREC'; echo \"rc=\$?\"
" 2>"$T_TMP/unrec.err")
echo "$out" | grep -qx "lookup=" || fail "3: the lookup returned a title match for an unrecorded sid: $out"
echo "$out" | grep -qx "rc=1" || fail "3: close-for-sid of an unrecorded titled orphan not refused (1): $out"
[ -s "$CLOSE_CALLS" ] && fail "3: an unrecorded orphan was closed: $(cat "$CLOSE_CALLS")"
grep -q 'an operator must close it by hand: cmux close-workspace --workspace workspace:8' "$T_TMP/unrec.err" \
  || fail "3: the refusal does not name the operator's command: $(cat "$T_TMP/unrec.err")"

echo "T33 PASS"
