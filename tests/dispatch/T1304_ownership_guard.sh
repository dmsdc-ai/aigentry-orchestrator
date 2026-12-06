#!/usr/bin/env bash
# T1304O — task 1304 round 5: no destructive or trust-bearing action on a terminal object
# without positive proof that the object belongs to this session's attempt.
#
#   (a) F01 a cmux workspace TITLED with a sid whose own record names warp is never closed
#       on that sid's behalf (no title fallback for a session hosted elsewhere).
#   (b) F02 a tmux session NAMED like ours but carrying no record/marker of ours is not
#       killed by close, not pruned, and not read for readiness.
#   (c) F03 an open over a pre-existing session of the same name fails and leaves that
#       session alone (never adopted, never killed).
#   (d) F04/F05 after a tmux server restart that reuses the ids (no marker), close
#       refuses (1, nothing killed), alive answers indeterminate (0), read refuses (1).
#   (e) F06 two sids that differ only in letter case never share a record, and a stale
#       attempt can neither tombstone nor delete a newer attempt's record.
#   (f) F07 is driven end to end in T1304_readiness_layer_reader.sh R5.
#
# Hermetic: tests/dispatch/stubs/tmux models the server, the shared Warp opener runs the
# tab command, a recording cmux stands in for cmux, the suite telepty stub answers spawn.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
source "$HERE/lib.sh"
t_setup; trap t_teardown EXIT
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
LIB="$REPO_ROOT/bin/lib/workspace-host.sh"
CLI="$REPO_ROOT/bin/wh-cli.sh"
BASH_BIN="$(command -v bash)"

fail() { echo "FAIL[T1304O]: $*" >&2; exit 1; }

export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs"
export AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"
export WARP_READY_TIMEOUT_MS=2000 WARP_READY_INTERVAL_MS=10 TMUX_STUB_RUN=0
STATE="$AIGENTRY_WH_STATE_DIR"
t_stub_tmux
t_warp_opener
CMUX_LOG="$T_TMP/cmux.log"; : > "$CMUX_LOG"
cat > "$STUB_BIN/cmux" <<EOF
#!/usr/bin/env bash
printf 'cmux %s\n' "\$*" >> "$CMUX_LOG"
if [ "\$1" = "--json" ] && [ "\$2" = "list-workspaces" ]; then
  printf '%s' '{"workspaces":[{"ref":"workspace:77","title":"t5-a","current_directory":"$AIGENTRY_ROLE_SANDBOX_DIR/t5-a"}]}'
fi
exit 0
EOF
chmod +x "$STUB_BIN/cmux"
export CMUX="$STUB_BIN/cmux"
printf '%s' '[{"id":"sid-A","command":"claude","healthStatus":"CONNECTED"}]' > "$STUB_LIST_FILE"

cli() { "$BASH_BIN" "$CLI" "$@" </dev/null; }
noenv() { env -u AIGENTRY_WORKSPACE_HOST "$BASH_BIN" "$CLI" "$@" </dev/null; }
has_session() { tmux list-sessions 2>/dev/null | grep -qxF "$1"; }
open_warp() { AIGENTRY_WORKSPACE_HOST=warp cli open "$1" "$T_TMP" "claude --x" >/dev/null 2>"$T_TMP/open-$1.err"; }
kills() { grep -c 'kill-' "$TMUX_STUB_STATE/log" 2>/dev/null | tr -d ' ' || true; }

# ════ (a) F01 — the cmux title is no evidence for a session hosted elsewhere ══════════
open_warp t5-a || fail "(a) warp open failed: $(cat "$T_TMP/open-t5-a.err")"
noenv close-for-sid t5-a >/dev/null 2>&1 || fail "(a) the warp close-for-sid failed"
[ -e "$STATE/t5-a.closed" ] || fail "(a) precondition: no tombstone for t5-a"
: > "$CMUX_LOG"
set +e
AIGENTRY_WORKSPACE_HOST=cmux cli close-for-sid t5-a >/dev/null 2>"$T_TMP/a.err"; rc=$?
lk=$(AIGENTRY_WORKSPACE_HOST=cmux cli lookup t5-a 2>/dev/null)
set -e
[ -z "$lk" ] || fail "(a) the cmux lookup returned '$lk' for a sid whose record names warp (title fallback)"
grep -q 'close-workspace' "$CMUX_LOG" && fail "(a) a cmux workspace titled with the sid was CLOSED on its behalf:
$(cat "$CMUX_LOG")"
[ "$rc" -eq 0 ] || fail "(a) close-for-sid rc=$rc (no mapping should be 0, nothing closed)"

# ════ (b) F02 — named like ours, no record/marker of ours: never killed, pruned or read ═
tmux __adopt aigentry-warp-t5-b
before=$(kills)
set +e
noenv close-for-sid t5-b >/dev/null 2>&1
AIGENTRY_WORKSPACE_HOST=warp cli close "telepty::t5-b" >/dev/null 2>"$T_TMP/b-close.err"; brc=$?
AIGENTRY_WORKSPACE_HOST=warp cli read-screen t5-b >/dev/null 2>&1; rrc=$?
set -e
[ "$brc" -eq 1 ] || fail "(b) close of an unproven warp handle rc=$brc want 1 (refused)"
grep -q 'no record of this layer proves' "$T_TMP/b-close.err" || fail "(b) the refusal is not labelled: $(cat "$T_TMP/b-close.err")"
[ "$rrc" -ne 0 ] || fail "(b) an unrecorded session was read for readiness"
for tick in 1 2 3; do AIGENTRY_WORKSPACE_HOST=warp cli prune-orphans "sid-A" "" >/dev/null 2>&1; done
has_session aigentry-warp-t5-b || fail "(b) the session named like ours was killed (close or prune)"
[ "$(kills)" = "$before" ] || fail "(b) a kill reached tmux for an unproven session: $(grep kill- "$TMUX_STUB_STATE/log")"

# ════ (c) F03 — open over a pre-existing same-name session fails, leaves it alone ══════
tmux __adopt aigentry-warp-t5-c
before=$(kills)
set +e
AIGENTRY_WORKSPACE_HOST=warp cli open t5-c "$T_TMP" "claude --x" >"$T_TMP/c.out" 2>"$T_TMP/c.err"; crc=$?
set -e
[ "$crc" -eq 2 ] || fail "(c) open over an existing session rc=$crc want 2. stderr: $(cat "$T_TMP/c.err")"
[ -s "$T_TMP/c.out" ] && fail "(c) a handle was printed: $(cat "$T_TMP/c.out")"
grep -q 'never adopted' "$T_TMP/c.err" || fail "(c) the refusal does not say why: $(cat "$T_TMP/c.err")"
has_session aigentry-warp-t5-c || fail "(c) the pre-existing session was killed"
[ "$(kills)" = "$before" ] || fail "(c) the failed open killed something"
[ -e "$STATE/t5-c.rec" ] && fail "(c) the failed open left a record"
grep -q "attach-session" "$TMUX_STUB_STATE/log" && grep -q "attach-session -t \$$(tmux display-message -p -t =aigentry-warp-t5-c '#{session_id}' | tr -d '$')" "$TMUX_STUB_STATE/log" \
  && fail "(c) a tab was attached to the pre-existing session"

# ════ (d) F04/F05 — server restart, ids reused, marker absent ════════════════════════
open_warp t5-d || fail "(d) warp open failed: $(cat "$T_TMP/open-t5-d.err")"
D_PANE=$(sed -n 's/^tmux_pane=//p' "$STATE/t5-d.rec")
tmux __restart
n=${D_PANE#%}; i=0
while [ "$i" -le "$n" ]; do tmux __adopt "aigentry-warp-other$i"; i=$((i + 1)); done   # %0..%N exist again
before=$(kills)
set +e
noenv close-for-sid t5-d >/dev/null 2>"$T_TMP/d-close.err"; drc=$?
noenv alive "telepty::t5-d" >/dev/null 2>&1; arc=$?
noenv read-screen t5-d >/dev/null 2>&1; rrc=$?
set -e
[ "$drc" -eq 1 ] || fail "(d) close after a restart with reused ids rc=$drc want 1 (refused). stderr: $(cat "$T_TMP/d-close.err")"
grep -q 'not proven' "$T_TMP/d-close.err" || fail "(d) the refusal does not say the object is not proven"
[ "$(kills)" = "$before" ] || fail "(d) a kill reached tmux after the restart"
[ "$arc" -eq 0 ] || fail "(d) alive after a restart rc=$arc want 0 (indeterminate)"
[ "$rrc" -ne 0 ] || fail "(d) a restarted server's pane was read as the worker's"
[ -e "$STATE/t5-d.rec" ] || fail "(d) a refused close tombstoned the record"

# ════ (e) F06 — case-distinct sids, attempt-bound record changes ═════════════════════
AIGENTRY_WORKSPACE_HOST=headless cli open Job "$T_TMP" "claude" >/dev/null 2>&1 || fail "(e) open Job failed"
AIGENTRY_WORKSPACE_HOST=headless cli open job "$T_TMP" "claude" >/dev/null 2>&1 || fail "(e) open job failed"
[ -f "$STATE/=job.rec" ] && [ -f "$STATE/job.rec" ] || fail "(e) Job and job do not have separate records: $(ls -A "$STATE")"
grep -qx 'sid=Job' "$STATE/=job.rec" && grep -qx 'sid=job' "$STATE/job.rec" || fail "(e) a record names the wrong sid"
AIGENTRY_WORKSPACE_HOST=headless cli close-for-sid job >/dev/null 2>&1 || true
[ -f "$STATE/=job.rec" ] || fail "(e) closing job touched Job's record"
old=$(sed -n 's/^attempt=//p' "$STATE/=job.rec")
AIGENTRY_WORKSPACE_HOST=headless cli open Job "$T_TMP" "claude" >/dev/null 2>&1 || fail "(e) re-open Job failed"
new=$(sed -n 's/^attempt=//p' "$STATE/=job.rec")
[ -n "$new" ] && [ "$new" != "$old" ] || fail "(e) the re-open did not bind a new attempt"
"$BASH_BIN" -c '. "$1"; _wh_record_mutate Job "$2" tombstone; _wh_record_mutate Job "$2" drop' _ "$LIB" "$old" 2>/dev/null
grep -qx "attempt=$new" "$STATE/=job.rec" 2>/dev/null || fail "(e) a stale attempt changed the newer attempt's record"

echo "T1304O PASS (a)title (b)unrecorded-name (c)no-adopt (d)restart (e)case+attempt"
