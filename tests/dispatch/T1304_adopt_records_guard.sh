#!/usr/bin/env bash
# T1304A — task 1304 round 9: the review's R01, R02, R03, R06, R08 and R09, and one pin that
# keeps the bash and Python record readers on the same file-name encoding.
#
#   R01a  a cmux session with NO record identity and a valid telepty binding is cleaned up
#         for real: session-cleanup adopts it while the owner runs, its teardown then kills
#         the owner (the owner's tty can no longer be read), and the close still proves the
#         workspace — from the adopted record — and closes it.
#   R01b  an adopt that cannot prove the binding writes nothing, cleanup still refuses the
#         close as before, and the layer's refusal line reaches cleanup's output (R07).
#   R01c  adopt never overwrites a record that already holds cmux identity.
#   R01d  adopt refuses (4) for the workspace this process runs in, writing nothing.
#   R02   a failed re-open of a live warp sid leaves the earlier open's record as it was.
#   R03   a pending record whose opener is gone is replaced by the next open; one whose
#         opener runs (or is unknown) is refused, and the refusal names the file.
#   R04   (round 10) a workspace holding a SECOND terminal surface besides the binding's
#         makes both the close and the adopt refuse — the binding proves one surface, and
#         the close would remove the whole workspace.
#   R06   inside cmux, closing a ref cmux answers as invalid (gone) is 0, nothing closed.
#   R08   the owner must not have started after the session's createdAt.
#   R09   a pre-encoding record under the raw name of an upper-case sid is found (bash and
#         Python), treated as the old-format record it is (refused, with the manual command),
#         and the worker is not reported cleaned; a lower-case sid never reads it.
#   PIN   bash writes, and Python reads, the same encoded record name for a mixed-case sid.
#   round 11:
#   F01   the owner's ps answers in the caller's locale unless LC_ALL=C (measured on the
#         controller's Mac: LANG=ko_KR.UTF-8 renders lstart in Korean); a binding proof under
#         LANG=ko_KR.UTF-8 still reads the start time and closes.
#   F02   a warp refusal reaches session-cleanup's output with its manual command.
#   F03   a re-open that crashed after setting the earlier record aside does not hide it:
#         lookups (bash and Python) use the set-aside record, and the refusal names it.
#   F04   adopt refuses a row whose id is another session's, and a row without createdAt.
#   F05   a sid with a control character is refused at the door; a workspace id with one
#         is never returned or printed.
#   F06   the refusal for an old record names the record file to remove (r12: no automatic
#         retire — a v1 record carries no tmux socket, so "gone" could not be attributed).
#   N07   a quote in a handle is shell-quoted in the manual command.
#
# Hermetic: cleanup-close-lib.sh's seams (recording cmux with the cmux-tree route, telepty
# stub, curl, CLEANUP_PS_CMD and KILL_CMD fakes), a PATH `ps` that answers only the fixture
# owner, and the shared tmux model + Warp opener. Fixture sids, ids, ttys and pids only.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
. "$HERE/cleanup-close-lib.sh"

cc_setup T1304A
trap cc_teardown EXIT
cc_selfcheck

CLI="$CC_WH_CLI"
STATE="$AIGENTRY_WH_STATE_DIR"; mkdir -p "$STATE"
OWNER=41330
WS="F1304A01-0000-4000-8000-000000000001"; SURF="F1304A01-0000-4000-8000-0000000000A1"
WS2="F1304A02-0000-4000-8000-000000000002"; SURF2="F1304A02-0000-4000-8000-0000000000A2"
WS8="F1304A08-0000-4000-8000-000000000008"; SURF8="F1304A08-0000-4000-8000-0000000000A8"
WS4="F1304A04-0000-4000-8000-000000000004"; SURF4="F1304A04-0000-4000-8000-0000000000A4"
CTRL="E6BB270F-0000-4000-8000-00000000C0DE"

cc_fake_cmux <<"ARMS"
  close-workspace) exit 0;;
  sidebar-state)   printf "state: active\n"; exit 0;;
ARMS
t_cmux_tree_line "$WS" "$SURF" ttys020
t_cmux_tree_line "$WS2" "$SURF2" ttys011
t_cmux_tree_line "$WS8" "$SURF8" ttys020
# R04: WS4 holds the binding's surface (owner's tty) AND a second terminal surface
printf '%s|%s|ttys020||%s\n' "$WS4" "$SURF4" "F1304A04-0000-4000-8000-0000000000B4" >> "$T_TMP/cmux-tree.txt"

# The owner's `ps -p <pid> -o pid=,tty=,lstart=` answers only while the owner "runs".
cat > "$STUB_BIN/ps" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T_TMP/owner-ps.log"
[ "\${1:-}" = -p ] && [ "\${2:-}" = "$OWNER" ] && [ "\${4:-}" = "pid=,tty=,lstart=" ] && [ -e "$T_TMP/owner-alive" ] || exit 1
# r11 (F01): like the real ps, the start time is rendered in the caller's locale — here the
# layout measured on the controller's Mac (LANG=ko_KR.UTF-8) — unless LC_ALL=C.
if [ "\${LC_ALL:-}" = C ]; then
  printf '%s ttys020 Sun Aug 16 11:00:00 2026\n' "\$2"
else
  printf '%s ttys020 2026년 8월 16일 일요일 11시 00분 00초\n' "\$2"
fi
EOF
chmod +x "$STUB_BIN/ps"
# cleanup's process table lists r1-sid's `telepty allow` at OWNER; its kill ends the owner.
cat > "$STUB_BIN/ps-fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$PS_CALLS"
printf '%s\n' '  PID  PPID COMMAND' '  101     1 /sbin/launchd' ' $OWNER     1 node /fixture/cli.js telepty allow --id r1-sid claude'
EOF
cat > "$STUB_BIN/kill-fake" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$KILL_CALLS"
rm -f "$T_TMP/owner-alive"
exit 0
EOF
chmod +x "$STUB_BIN/ps-fake" "$STUB_BIN/kill-fake"

row() { # row <sid> <ws> <surface> [extra json fields; default: a createdAt after the owner's start]
  local extra="${4-__default__}"
  [ "$extra" = "__default__" ] && extra=',"createdAt":"2026-08-17T12:00:00.123Z"'
  printf '[{"id":"%s","command":"claude","healthStatus":"CONNECTED","cmuxWorkspaceId":"%s","cmuxSurfaceId":"%s","ownerPid":%s%s}]' \
    "$1" "$2" "$3" "$OWNER" "$extra" > "$FAKE_LIST_FILE"
}
row_json() { sed 's/^\[//; s/\]$//' "$FAKE_LIST_FILE"; }
wh() { env AIGENTRY_WORKSPACE_HOST=cmux "$CC_BASH_BIN" "$CLI" "$@" </dev/null; }
py_adapter() { python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import current_screen as c; print(c.recorded_adapter(sys.argv[2]))' "$CC_REPO_ROOT/bin" "$1"; }
ok_if() { if eval "$1"; then cc_ok "$2"; else cc_not_ok "$2" "${3:-}"; fi; }

# ════ R01a — adopt before teardown; the close after it is proven from the record ═════════
touch "$T_TMP/owner-alive"; : > "$T_TMP/owner-ps.log"
row r1-sid "$WS" "$SURF"
cc_reset_logs r01a
rc=$(cc_run_cleanup r01a r1-sid)
cc_expect_exit "$rc" 0 "R01a: cleanup of a record-less cmux session with a valid binding exits 0"
cc_assert_cmux_count "close-workspace --workspace $WS" 1 "R01a: its workspace was closed, once"
cc_has "-TERM $OWNER" "R01a: the teardown killed the owner before the close" "$KILL_CALLS"
ok_if '[ ! -e "$T_TMP/owner-alive" ]' "R01a: the owner was gone when the close ran"
ok_if 'grep -qx origin=adopted "$STATE/r1-sid.closed" 2>/dev/null || grep -qx origin=adopted "$STATE/r1-sid.rec" 2>/dev/null' \
  "R01a: the workspace was recorded as adopted from the binding" "$(ls -A "$STATE")"
ok_if 'grep -qx "cmux_surface=$SURF" "$STATE/r1-sid.closed" 2>/dev/null || grep -qx "cmux_surface=$SURF" "$STATE/r1-sid.rec" 2>/dev/null' \
  "R01a: the adopted record holds the proven surface id"
cc_has "-p $OWNER -o pid=,tty=,lstart=" "R01a: the owner's tty was read (by the adopt, before the kill)" "$T_TMP/owner-ps.log"

# ════ R01b — an unprovable adopt writes nothing; cleanup refuses as before ═══════════════
touch "$T_TMP/owner-alive"
row r1b-sid "$WS2" "$SURF2"           # tree: that surface's tty is ttys011, the owner's ttys020
cc_reset_logs r01b
rc=$(cc_run_cleanup r01b r1b-sid)
cc_expect_exit "$rc" 1 "R01b: cleanup of an unprovable cmux session still exits 1"
cc_assert_cmux_count "close-workspace" 0 "R01b: nothing was closed"
ok_if '[ ! -e "$STATE/r1b-sid.rec" ] && [ ! -e "$STATE/r1b-sid.closed" ]' "R01b: the refused adopt wrote no record" "$(ls -A "$STATE")"
cc_has "relayed from the layer: [workspace-host] adopt REFUSED" "R01b: the layer's adopt refusal reaches cleanup's output (R07)" "$CC_EVID/r01b.out"
cc_has "relayed from the layer: [workspace-host] close REFUSED" "R01b: the layer's close refusal reaches cleanup's output (R07)" "$CC_EVID/r01b.out"
cc_has "an operator closes it by hand: cmux close-workspace --workspace $WS2" "R01b: the relayed line names the operator's command" "$CC_EVID/r01b.out"

# A stale row must never borrow another SID's record, even after tombstoning.
shared=F1304A05-0000-4000-8000-000000000005
surface=F1304A05-0000-4000-8000-0000000000A5
t_cmux_tree_line "$shared" "$surface" ttys020
row owner-b "$shared" "$surface"
owner_row=$(row_json)
rc=$(cc_run_wh bind-b adopt-for-sid owner-b "$owner_row")
cc_expect_exit "$rc" 0 "SID: B adopts the single terminal"
cc_has "origin=adopted" "SID: B has an adopted record" "$STATE/owner-b.rec"
cp "$STATE/owner-b.rec" "$T_TMP/b.before"
row stale-a "$shared" OLD
for ext in rec closed; do
  cc_reset_logs "foreign-$ext"
  rc=$(cc_run_cleanup "foreign-$ext" stale-a)
  cc_expect_exit "$rc" 1 "SID: cleanup refuses A with B's $ext"
  cc_assert_cmux_count "close-workspace" 0 "SID: no foreign close via $ext"
  ok_if 'cmp -s "$T_TMP/b.before" "$STATE/owner-b.$ext"' "SID: B's $ext is untouched"
  if [ "$ext" = rec ]; then
    cc_reset_logs wrong-row
    rc=$(cc_run_wh wrong-row close-for-sid stale-a "$owner_row")
    cc_expect_exit "$rc" 1 "SID: B's supplied row cannot prove A"
    cc_assert_cmux_count "close-workspace" 0 "SID: mismatched row never closes"
    rc=$(cc_run_wh single-b close-for-sid owner-b "$owner_row")
    cc_expect_exit "$rc" 0 "SID: B can close its sole terminal"
    cc_assert_cmux_count "close-workspace --workspace $shared" 1 "SID: exactly one owned close"
  fi
done

# A second terminal appears after adoption. Exercise both record states.
sed "s/^$shared|.*/$shared|$surface|ttys020||extra/" "$T_TMP/cmux-tree.txt" > "$T_TMP/shared.tree"
mv "$T_TMP/shared.tree" "$T_TMP/cmux-tree.txt"
cc_reset_logs extra-after
rc=$(cc_run_wh extra-tomb close "$shared")
cc_expect_exit "$rc" 1 "R04: a tombstone cannot prove exclusivity"
cc_has "terminal surfaces" "R04: refusal identifies the extra terminal" "$CC_EVID/extra-tomb.err"
mv "$STATE/owner-b.closed" "$STATE/owner-b.rec"
row owner-b "$shared" "$surface"
rc=$(cc_run_cleanup extra-after owner-b)
cc_expect_exit "$rc" 1 "R04: cleanup rechecks exclusivity after adoption"
cc_assert_cmux_count "close-workspace" 0 "R04: neither path closed the shared workspace"
ok_if 'cmp -s "$T_TMP/b.before" "$STATE/owner-b.rec"' "R04: refusal retains the adopted record"

# ════ R01c — adopt never overwrites a record that holds identity ═════════════════════════
t_cmux_seed r1c-sid "F1304A0C-0000-4000-8000-00000000000C"
cp "$STATE/r1c-sid.rec" "$T_TMP/r1c.before"
touch "$T_TMP/owner-alive"; row r1c-sid "$WS" "$SURF"
wh adopt-for-sid r1c-sid "$(row_json)" > /dev/null 2> "$CC_EVID/r01c.err"; rc=$?
cc_expect_exit "$rc" 0 "R01c: adopt over a record with identity answers 0 (nothing to adopt)"
ok_if 'cmp -s "$T_TMP/r1c.before" "$STATE/r1c-sid.rec"' "R01c: that record is unchanged"
cc_has "already holds its cmux identity" "R01c: it says why" "$CC_EVID/r01c.err"

# ════ R01d — never the caller's own workspace ═════════════════════════════════════════════
row r1d-sid "$WS" "$SURF"
env CMUX_WORKSPACE_ID="$WS" AIGENTRY_WORKSPACE_HOST=cmux "$CC_BASH_BIN" "$CLI" adopt-for-sid r1d-sid "$(row_json)" \
  > /dev/null 2> "$CC_EVID/r01d.err" </dev/null; rc=$?
cc_expect_exit "$rc" 4 "R01d: adopt of the caller's own workspace is refused (4)"
ok_if '[ ! -e "$STATE/r1d-sid.rec" ]' "R01d: nothing was written"

# ════ F04 — adopt holds the row to its sid and to a usable createdAt (round 11) ═════════
touch "$T_TMP/owner-alive"
row f4-other "$WS" "$SURF"
wh adopt-for-sid f4-sid "$(row_json)" > /dev/null 2> "$CC_EVID/f04a.err"; rc=$?
cc_expect_exit "$rc" 1 "F04: adopt refuses a row whose id is another session's"
cc_has "is not that session's" "F04: and says why" "$CC_EVID/f04a.err"
ok_if '[ ! -e "$STATE/f4-sid.rec" ]' "F04: nothing was written for f4-sid"
row f4b-sid "$WS" "$SURF" ''
wh adopt-for-sid f4b-sid "$(row_json)" > /dev/null 2> "$CC_EVID/f04b.err"; rc=$?
cc_expect_exit "$rc" 1 "F04: adopt refuses a row without createdAt"
cc_has "no usable createdAt" "F04: and says why" "$CC_EVID/f04b.err"
ok_if '[ ! -e "$STATE/f4b-sid.rec" ]' "F04: nothing was written for f4b-sid"

# ════ F05 — control characters never reach the layer's messages (round 11) ══════════════
env AIGENTRY_WORKSPACE_HOST=cmux "$CC_BASH_BIN" "$CLI" close-for-sid "$(printf 'bad\nsid')" > /dev/null 2> "$CC_EVID/f05a.err" </dev/null; rc=$?
cc_expect_exit "$rc" 64 "F05: a sid with a newline is refused at the door"
cc_none "bad" "F05: the refused value is not printed" "$CC_EVID/f05a.err"
printf '%s' '[{"id":"f5-sid","command":"claude","healthStatus":"CONNECTED","cmuxWorkspaceId":"x\n[workspace-host] close REFUSED: injected"}]' > "$FAKE_LIST_FILE"
lk=$(wh lookup f5-sid 2> "$CC_EVID/f05b.err")
ok_if '[ -z "$lk" ]' "F05: a workspace id with a newline is not returned (got: $lk)"
cc_has "is not a workspace id" "F05: the lookup says why" "$CC_EVID/f05b.err"
cc_none "injected" "F05: the value is not printed" "$CC_EVID/f05b.err"

# ════ F01 — the owner's start time is read in the C locale whatever LANG is (round 11) ══
touch "$T_TMP/owner-alive"
row f1-sid "$WS8" "$SURF8"
cc_reset_logs f01
env -u LC_ALL LANG=ko_KR.UTF-8 AIGENTRY_WORKSPACE_HOST=cmux "$CC_BASH_BIN" "$CLI" close-for-sid f1-sid > /dev/null 2> "$CC_EVID/f01.err" </dev/null; rc=$?
cc_expect_exit "$rc" 0 "F01: under LANG=ko_KR.UTF-8 the binding proof still reads the owner's start and closes"
cc_assert_cmux_count "close-workspace --workspace $WS8" 1 "F01: the workspace was closed"
cc_none "start time could not be read" "F01: no start-time refusal" "$CC_EVID/f01.err"

# ════ R06 — a gone ref inside cmux is 0, nothing closed ══════════════════════════════════
cc_reset_logs r06
env CMUX_WORKSPACE_ID="$CTRL" AIGENTRY_WORKSPACE_HOST=cmux "$CC_BASH_BIN" "$CLI" close workspace:99 \
  > /dev/null 2> "$CC_EVID/r06.err" </dev/null; rc=$?
cc_expect_exit "$rc" 0 "R06: closing a ref cmux answers as an invalid workspace is 0 inside cmux"
cc_has "no longer exists" "R06: one line says it is gone" "$CC_EVID/r06.err"
cc_assert_cmux_count "close-workspace" 0 "R06: nothing was closed"
cc_none "wh_close_refused" "R06: it is not reported as a refusal" "$CC_EVID/r06.err"

# ════ R04 — the binding's surface must be the workspace's only terminal surface ══════════
touch "$T_TMP/owner-alive"
row r4-sid "$WS4" "$SURF4"
cc_reset_logs r04
wh close-for-sid r4-sid > /dev/null 2> "$CC_EVID/r04-close.err"; rc=$?
cc_expect_exit "$rc" 1 "R04: a close whose workspace holds a second terminal surface is refused"
cc_has "terminal surfaces, not only the session's" "R04: the close refusal says why" "$CC_EVID/r04-close.err"
cc_has "an operator closes it by hand: cmux close-workspace --workspace $WS4" "R04: and names the operator's command" "$CC_EVID/r04-close.err"
cc_assert_cmux_count "close-workspace" 0 "R04: nothing was closed"
wh adopt-for-sid r4-sid "$(row_json)" > /dev/null 2> "$CC_EVID/r04-adopt.err"; rc=$?
cc_expect_exit "$rc" 1 "R04: the adopt of that workspace is refused too"
cc_has "terminal surfaces, not only the session's" "R04: the adopt refusal says why" "$CC_EVID/r04-adopt.err"
ok_if '[ ! -e "$STATE/r4-sid.rec" ]' "R04: the refused adopt wrote no record"

# ════ r13 — cmux's second gone answer: "Error: not_found: Workspace not found" ══════════
# Measured on the Mac for a workspace UUID that existed and was closed. The stub answers it
# (with rc 0, as that log shows) for every tree call while cmux-tree.mode says notfound.
WSN1="F1304A0A-0000-4000-8000-000000000001"
WSN2="F1304A0B-0000-4000-8000-000000000002"; SURFN2="F1304A0B-0000-4000-8000-0000000000A2"
WSN3="F1304A0C-0000-4000-8000-000000000003"
printf 'v2\nsid=n1-sid\nattempt=n1-att\nstate=open\nadapter=cmux\nhandle=%s\ncmux_workspace=%s\ncmux_surface=%s\norigin=adopted\n' \
  "$WSN1" "$WSN1" "surf-$WSN1" > "$STATE/n1-sid.rec"
printf notfound > "$T_TMP/cmux-tree.mode"
cc_reset_logs nf1
wh close "$WSN1" > /dev/null 2> "$CC_EVID/nf1.err"; rc=$?
cc_expect_exit "$rc" 0 "not_found: a close by UUID of a gone workspace with an adopted record answers 0"
cc_has "no longer exists" "not_found: it says the workspace is gone" "$CC_EVID/nf1.err"
ok_if '[ -e "$STATE/n1-sid.closed" ] && [ ! -e "$STATE/n1-sid.rec" ]' "not_found: the record naming it is tombstoned" "$(ls -A "$STATE")"
cc_assert_cmux_count "close-workspace" 0 "not_found: nothing was closed"
touch "$T_TMP/owner-alive"; row n2-sid "$WSN2" "$SURFN2"
cc_reset_logs nf2
wh close "$WSN2" > /dev/null 2> "$CC_EVID/nf2.err"; rc=$?
cc_expect_exit "$rc" 0 "not_found: a close by UUID of a gone workspace without a record answers 0"
cc_assert_cmux_count "close-workspace" 0 "not_found: nothing was closed (no record)"
t_cmux_seed n3-sid "$WSN3" "" gone
printf '[{"id":"n3-sid","command":"claude","healthStatus":"CONNECTED","cmuxWorkspaceId":"%s"}]' "$WSN3" > "$FAKE_LIST_FILE"
cc_reset_logs nf3
rc=$(cc_run_cleanup nf3 n3-sid)
cc_expect_exit "$rc" 0 "not_found: session-cleanup of a worker whose workspace is already gone exits 0"
cc_has "workspace host closed: n3-sid" "not_found: cleanup reports the host side done" "$CC_EVID/nf3.out"
ok_if '[ -e "$STATE/n3-sid.closed" ]' "not_found: and the record is tombstoned" "$(ls -A "$STATE")"
cc_assert_cmux_count "close-workspace" 0 "not_found: nothing was closed by cleanup"
rm -f "$T_TMP/cmux-tree.mode"

# ════ R08 — the owner must not have started after the session was created ════════════════
touch "$T_TMP/owner-alive"
row r8-sid "$WS8" "$SURF8" ',"createdAt":"2026-08-16T10:00:00Z"'
cc_reset_logs r08a
TZ=UTC wh close-for-sid r8-sid > /dev/null 2> "$CC_EVID/r08a.err"; rc=$?
cc_expect_exit "$rc" 1 "R08: an owner started after createdAt is not the session's owner (refused)"
cc_has "started after the session was created" "R08: the refusal says why" "$CC_EVID/r08a.err"
cc_assert_cmux_count "close-workspace" 0 "R08: nothing was closed"
row r8-sid "$WS8" "$SURF8" ',"createdAt":"2026-08-16T12:00:00.250Z"'
cc_reset_logs r08b
TZ=UTC wh close-for-sid r8-sid > /dev/null 2> "$CC_EVID/r08b.err"; rc=$?
cc_expect_exit "$rc" 0 "R08: an owner started before createdAt passes"
cc_assert_cmux_count "close-workspace --workspace $WS8" 1 "R08: and the workspace is closed"

# ════ R03 — a crashed open does not wedge the sid ════════════════════════════════════════
"$CC_BASH_BIN" -c 'exit 0' & dead=$!; wait "$dead"
printf 'v2\nsid=r3-dead\nattempt=deadbeef\nstate=pending\nadapter=headless\nhandle=\nopener_pid=%s\n' "$dead" > "$STATE/r3-dead.rec"
env AIGENTRY_WORKSPACE_HOST=headless "$CC_BASH_BIN" "$CLI" open r3-dead "$T_TMP" claude > /dev/null 2> "$CC_EVID/r03a.err" </dev/null; rc=$?
cc_expect_exit "$rc" 0 "R03: the pending record of a gone opener is replaced by the next open"
cc_has "its opener process $dead is gone" "R03: the replacement is said" "$CC_EVID/r03a.err"
ok_if 'grep -qx state=open "$STATE/r3-dead.rec"' "R03: the new open completed its record"
printf 'v2\nsid=r3-live\nattempt=cafef00d\nstate=pending\nadapter=headless\nhandle=\nopener_pid=%s\n' "$$" > "$STATE/r3-live.rec"
env AIGENTRY_WORKSPACE_HOST=headless "$CC_BASH_BIN" "$CLI" open r3-live "$T_TMP" claude > /dev/null 2> "$CC_EVID/r03b.err" </dev/null; rc=$?
cc_expect_exit "$rc" 2 "R03: a pending record whose opener runs is not taken over"
cc_has "an operator removes $STATE/r3-live.rec" "R03: the refusal names the exact file" "$CC_EVID/r03b.err"
printf 'v2\nsid=r3-old\nattempt=0ld0ld\nstate=pending\nadapter=headless\nhandle=\n' > "$STATE/r3-old.rec"
env AIGENTRY_WORKSPACE_HOST=headless "$CC_BASH_BIN" "$CLI" open r3-old "$T_TMP" claude > /dev/null 2> "$CC_EVID/r03c.err" </dev/null; rc=$?
cc_expect_exit "$rc" 2 "R03: a pending record with no recorded opener is not taken over"
cc_has "an operator removes $STATE/r3-old.rec" "R03: that refusal names the exact file too" "$CC_EVID/r03c.err"

# ════ R02 — a failed re-open leaves the live record as it was ════════════════════════════
export AIGENTRY_WARP_TAB_CONFIG_DIR="$T_TMP/tab_configs" AIGENTRY_WARP_SURFACE_DIR="$T_TMP/warp-surfaces"
export WARP_READY_TIMEOUT_MS=2000 WARP_READY_INTERVAL_MS=10 TMUX_STUB_RUN=0
t_stub_tmux
t_warp_opener
env AIGENTRY_WORKSPACE_HOST=warp "$CC_BASH_BIN" "$CLI" open r2-w "$T_TMP" "claude --x" > /dev/null 2> "$CC_EVID/r02a.err" </dev/null; rc=$?
cc_expect_exit "$rc" 0 "R02: the first warp open succeeds"
cp "$STATE/r2-w.rec" "$T_TMP/r2.before" 2>/dev/null
env AIGENTRY_WORKSPACE_HOST=warp "$CC_BASH_BIN" "$CLI" open r2-w "$T_TMP" "claude --x" > /dev/null 2> "$CC_EVID/r02b.err" </dev/null; rc=$?
cc_expect_exit "$rc" 2 "R02: a re-open of the live sid fails (the session name exists)"
ok_if 'cmp -s "$T_TMP/r2.before" "$STATE/r2-w.rec"' "R02: the earlier open's record is back, byte for byte" "$(cat "$STATE/r2-w.rec" 2>&1)"
ok_if '[ ! -e "$STATE/r2-w.prev" ]' "R02: nothing is left aside"
cc_has "the earlier open record of it is restored" "R02: the restore is said" "$CC_EVID/r02b.err"

# ════ R09 — a pre-encoding record of an upper-case sid is still its record ═══════════════
printf 'v1\twarp\ttelepty::E-r9\n' > "$STATE/E-r9.rec"
lk=$(env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" lookup E-r9 2>/dev/null </dev/null)
ok_if '[ "$lk" = "telepty::E-r9" ]' "R09: bash finds E-r9's raw-name record (lookup=$lk)"
ok_if '! env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" lookup e-r9 2>/dev/null </dev/null | grep -q telepty::' \
  "R09: the lower-case sid e-r9 never reads E-r9's record"
ok_if '[ "$(py_adapter E-r9)" = warp ]' "R09: Python finds the same record (adapter warp)"
ok_if '[ "$(py_adapter e-r9)" = None ]' "R09: Python's lower-case sid does not read it"
env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" close-for-sid E-r9 > /dev/null 2> "$CC_EVID/r09.err" </dev/null; rc=$?
cc_expect_exit "$rc" 1 "R09: it is an old-format record: the close refuses"
cc_has "tmux kill-session -t '=aigentry-warp-E-r9'" "R09: the refusal names the manual command" "$CC_EVID/r09.err"
cc_has "then removes the record $STATE/E-r9.rec" "F06: the refusal also names the record file" "$CC_EVID/r09.err"
# r10: a NON-EMPTY listing without E-r9 (a decoy row). An empty `[]` is corroborated with the
# daemon by cleanup's #835 preflight, which the fake curl answers 404 → "not trusted" → exit 3
# before any close (round 9's failure). With a decoy row cleanup takes the orphan arm and
# reaches close-for-sid, whose refusal must be the exit 1 asserted below.
printf '%s' '[{"id":"sid-r9-decoy","command":"claude","healthStatus":"CONNECTED"}]' > "$FAKE_LIST_FILE"
cc_reset_logs r09c
# cleanup WITHOUT an adapter override (cc_run_cleanup forces cmux): the record decides.
r09_cleanup() {
  env -u AIGENTRY_WORKER_SESSION -u AIGENTRY_WORKSPACE_HOST PATH="$PATH" HOME="$HOME" TELEPTY="$TELEPTY" CURL="$CURL" \
    CLEANUP_PS_CMD="$CLEANUP_PS_CMD" KILL_CMD="$KILL_CMD" DISPATCH_REGISTRY_PY="$DISPATCH_REGISTRY_PY" \
    ORCHESTRATOR_SID="sid-repro-protected-fixture" \
    "$CC_BASH_BIN" "$CC_CLEANUP_SH" "$1" > "$CC_EVID/$2.out" 2> "$CC_EVID/$2.err" &
  cc_wait_child "$!" "$2"
}
rc=$(r09_cleanup E-r9 r09c)
cc_expect_exit "$rc" 1 "R09: cleanup of that worker is not reported as done while its surface stays"
cc_none "workspace host closed" "R09: no closed claim" "$CC_EVID/r09c.out" "$CC_EVID/r09c.err"
cc_has "session not in telepty list: E-r9" "R09: cleanup took the orphan arm (past the listing preflight)" "$CC_EVID/r09c.out" "$CC_EVID/r09c.err"
cc_has "workspace host close failed for E-r9 (by sid)" "R09: and the exit 1 is the close-for-sid refusal" "$CC_EVID/r09c.out" "$CC_EVID/r09c.err"
cc_has "relayed from the layer: [workspace-host] warp close REFUSED" "F02: the warp refusal reaches cleanup's output" "$CC_EVID/r09c.out"
cc_has "tmux kill-session -t '=aigentry-warp-E-r9'" "F02: with its manual command" "$CC_EVID/r09c.out"

# ════ F03 — a crash after the set-aside never hides the earlier record (round 11) ════════
env AIGENTRY_WORKSPACE_HOST=warp "$CC_BASH_BIN" "$CLI" open f3-w "$T_TMP" "claude --x" > /dev/null 2>&1 </dev/null
ok_if 'grep -qx state=open "$STATE/f3-w.rec"' "F03: precondition — f3-w is open and recorded"
mv "$STATE/f3-w.rec" "$STATE/f3-w.prev"     # what a re-open does first (R02)…
printf 'v2\nsid=f3-w\nattempt=crashed\nstate=pending\nadapter=tmux\nhandle=\nopener_pid=%s\n' "$dead" > "$STATE/f3-w.rec"  # …then it died (r12 G06: adapter differs from .prev's)
lk=$(env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" lookup f3-w 2> "$CC_EVID/f03a.err" </dev/null)
ok_if '[ "$lk" = "telepty::f3-w" ]' "F03: the lookup finds the earlier, set-aside record (got: $lk)"
cc_has "using the earlier open record kept at $STATE/f3-w.prev" "F03: and says so" "$CC_EVID/f03a.err"
ok_if '[ "$(py_adapter f3-w)" = warp ]' "F03: Python reads the set-aside record too"
printf 'v2\nsid=f3-w\nattempt=running\nstate=pending\nadapter=warp\nhandle=\nopener_pid=%s\n' "$$" > "$STATE/f3-w.rec"
env AIGENTRY_WORKSPACE_HOST=warp "$CC_BASH_BIN" "$CLI" open f3-w "$T_TMP" "claude --x" > /dev/null 2> "$CC_EVID/f03b.err" </dev/null; rc=$?
cc_expect_exit "$rc" 2 "F03: an open while another open of f3-w may run is refused"
cc_has "$STATE/f3-w.prev" "F03: the refusal names the set-aside record as well" "$CC_EVID/f03b.err"
# r12 (G01, G05), r13 (H01): a close BY WINDOW ID — a handle only the by-handle scan can find
# (a warp marker never reaches it) — proves from the set-aside record and retires it. The
# crash state of a tmux-adapter worker: its window (marked with its attempt) and earlier
# open record kept as .prev, and a dead re-open's pending record in front of it.
tmux __adopt aigentry-h01-t
W13=$(tmux display-message -p -t =aigentry-h01-t '#{window_id}')
tmux set-option -w -t "$W13" @aigentry_attempt h01-open
IFS='|' read -r h_sock h_pid h_start h_sess h_win h_pane <<EOF
$(tmux display-message -p -t "$W13" '#{socket_path}|#{pid}|#{start_time}|#{session_id}|#{window_id}|#{pane_id}')
EOF
printf 'v2\nsid=h01-t\nattempt=h01-open\nstate=open\nadapter=tmux\nhandle=%s\ntmux_socket=%s\ntmux_server=%s:%s\ntmux_session=%s\ntmux_window=%s\ntmux_pane=%s\n' \
  "$W13" "$h_sock" "$h_pid" "$h_start" "$h_sess" "$h_win" "$h_pane" > "$STATE/h01-t.prev"
printf 'v2\nsid=h01-t\nattempt=crashed\nstate=pending\nadapter=warp\nhandle=\nopener_pid=%s\n' "$dead" > "$STATE/h01-t.rec"
env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" close "$W13" > /dev/null 2> "$CC_EVID/h01.err" </dev/null; rc=$?
cc_expect_exit "$rc" 0 "G01: a close by window id proves the set-aside record's window and closes it"
ok_if '! tmux list-windows 2>/dev/null | grep -qx "$W13"' "G01: the window was killed"
ok_if '[ ! -e "$STATE/h01-t.prev" ] && [ -e "$STATE/h01-t.closed" ]' "G05: the set-aside record acted on is retired" "$(ls -A "$STATE")"
lk=$(env -u AIGENTRY_WORKSPACE_HOST "$CC_BASH_BIN" "$CLI" lookup h01-t 2>/dev/null </dev/null)
ok_if '[ -z "$lk" ]' "G05: the next lookup no longer returns it (got: $lk)"

# ════ N07 — a quote in a handle is quoted in the manual command (round 11) ═══════════════
man=$("$CC_BASH_BIN" -c '. "$1"; _wh_tmux_manual tmux "" "$2"' _ "$CC_REPO_ROOT/bin/lib/workspace-host.sh" "@1'x")
want_man="tmux kill-window -t '@1'\''x'"
ok_if '[ "$man" = "$want_man" ]' "N07: the handle is shell-quoted (got: $man)"

# ════ PIN — bash and Python agree on the record name of a mixed-case sid ═════════════════
env AIGENTRY_WORKSPACE_HOST=headless "$CC_BASH_BIN" "$CLI" open Mx-Pin "$T_TMP" claude > /dev/null 2>&1 </dev/null
ok_if '[ -f "$STATE/=mx-=pin.rec" ]' "PIN: bash writes Mx-Pin's record as =mx-=pin.rec" "$(ls -A "$STATE")"
ok_if '[ "$(py_adapter Mx-Pin)" = headless ]' "PIN: Python reads Mx-Pin's record from that same name"
ok_if '[ "$(py_adapter mx-pin)" = None ]' "PIN: and mx-pin is a different record for both"

cc_summary T1304A
cc_exit T1304A
