#!/usr/bin/env bash
# workspace-host.sh — Workspace Host adapter seam (ADR 2026-05-20 §Consequences).
#
# Source via:
#   source "$SCRIPT_DIR/lib/workspace-host.sh"
#
# Adapter selection (env override → per-sid record → auto-detect):
#   AIGENTRY_WORKSPACE_HOST=cmux     # force cmux
#   AIGENTRY_WORKSPACE_HOST=warp     # force warp (Warp shows, tmux controls — task 1304 D3;
#                                    #   lifecycle auto rule never picks it, the record does)
#   AIGENTRY_WORKSPACE_HOST=headless # no-op (CI / docker / windows-terminal fallback)
#   (unset)                          # the adapter recorded by wh_open for that sid/handle
#                                    #   (${AIGENTRY_WH_STATE_DIR:-~/.aigentry/workspace-host});
#                                    #   with no record: cmux if `cmux` on PATH, else headless,
#                                    #   plus one stderr line saying the adapter is unknown
#
# Contract (5 methods — every adapter MUST implement all five):
#
#   wh_lookup <sid> [<session_json>]
#       Print the host_id (e.g. cmux workspace id) for <sid> on stdout, or
#       empty string if the host has no mapping. Optional second arg is the
#       pre-fetched `telepty list --json` entry for <sid> — adapters MAY
#       use it to avoid an extra IPC call.
#       Exit: 0 (always — empty stdout is the "no mapping" signal).
#
#   wh_close <host_id>
#       Release the host workspace. Idempotent: 0 means "released or already
#       gone"; 1 means "real failure" (host still alive).
#
#   wh_alive <host_id>
#       Probe whether the host_id still exists.
#       Exit: 0 alive, 1 gone. Used by the reconciler to gate "orphan" claims.
#
#   wh_list_ids
#       Print every host_id the adapter currently knows about, one per line.
#       Used to detect host-side orphans (host has it, telepty doesn't).
#
#   wh_focus <host_id>
#       Bring the host workspace to the foreground (focus / raise). Best-effort
#       policy actuation owned by the orchestrator (verdict 2026-05-30 §4 — focus
#       moved off telepty). Idempotent; degrades to a logged no-op when the
#       mechanism is unavailable (§17).
#       Exit: 0 (focused or gracefully degraded).
#
# Additive sidebar-keeping methods (SPEC 2026-06-06-cmux-adaptor-prune-status;
# every adapter implements them — cmux acts, warp/headless no-op per §17):
#
#   wh_prune_orphans <live_ids_csv> <protected_refs_csv>
#       Close host workspaces whose session vanished from <live_ids_csv>, gated by
#       ownership + a seen-twice debounce ledger (SPEC §A). Prints count closed.
#       Exit: 0 (best-effort; never blocks the sweep).
#
#   wh_set_status <host_id> <state>     # state ∈ {working,idle,disconnected,connected,unknown}
#       Push session state to the host sidebar pill (SPEC §B). Exit: 0 (always).
#
#   wh_clear_status <host_id>
#       Remove the aigentry status pill. Idempotent. Exit: 0 (always).
#
# Screen read (task 1304 ADR D4 — reopens the verb boundary on purpose: dispatch
# readiness consumes it outside wh_open):
#
#   wh_read_screen <host_id|sid>
#       Print the CURRENT viewport text of the surface (no scrollback).
#       Exit: 0 text printed, 1 the read failed, 20 the adapter has no screen reader
#       (one labelled line `read_screen unsupported adapter=<name>` on stdout).
#
# Per-surface agent metadata (#1162 G2c, controller interface lock). Terminal-neutral
# verbs; cmux forwards to dist/src/session/agent-metadata.js, every other adapter is
# an explicit `unsupported` (20), never 127 and never a claimed compatibility:
#
#   wh_agent_meta_caps
#   wh_agent_meta_set <sid> --stage <abs_staging_root> --status-json <json>
#   wh_agent_meta_clear <sid> --stage <abs_staging_root>
#       [--expect-attempt <uuid> --expect-hash <hex64> --expect-surface <uuid>
#        --expect-lifecycle <uuid>]   optional exact pin, all four or none; a
#       sealed binding that no longer matches it is 10 (binding-drift), no RPC.
#       Exit: 0 applied/cleared/absent (caps: supported), 10 ownership/lifecycle
#       refusal, 20 unsupported host/capability/binding, 30 parse/transport/invalid.
#       Callers log non-zero and never gate a spawn on it.
#
# Constitution §17 (무의존): every adapter degrades gracefully when its
# underlying tool is missing (e.g., cmux not installed → headless behavior).

# Idempotent guard so multiple `source` calls don't redefine.
if [ "${WORKSPACE_HOST_SH_LOADED:-0}" = "1" ]; then
  return 0
fi
WORKSPACE_HOST_SH_LOADED=1

# _wh_log <msg> — best-effort stderr line with the standard prefix. The reconciler
# tees its own `log`; the adapter only emits to stderr so it never blocks a sweep.
_wh_log() { echo "[workspace-host] $*" >&2; }

# _wh_fail_category <text> — map a host tool's failure output to ONE generated
# token from a CLOSED vocabulary. #1162: a diagnostic must never carry an excerpt
# of host output (arbitrary terminal text: pane content, credentials, control
# sequences), but "why the close did not happen" is still what an operator needs.
# So the text is read here and never reproduced; unrecognised shapes are generic.
_wh_fail_category() {
  local t
  t=$(printf '%s' "${1-}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -d '\000-\037\177')
  case "$t" in
    "") printf 'no-output' ;;
    *"connection refused"*|*"failed to connect"*|*"connection reset"*|*"broken pipe"*|*daemon*|*"no such file or directory"*)
        printf 'host-unreachable' ;;
    *"timed out"*|*timeout*) printf 'host-timeout' ;;
    *refused*|*veto*|*busy*|*denied*|*"not permitted"*|*unsaved*) printf 'close-refused' ;;
    *) printf 'unknown-failure' ;;
  esac
}

# _wh_foreign_env_scrub <host> — task 1304 rounds 3–4 (incident 2026-11-23): the prefix
# every NON-cmux spawn puts in front of its worker command, so a worker hosted somewhere
# else never carries the controller's terminal identity. Measured: a worker in a tmux
# session inherited the tmux SERVER's environment, captured when the server was first
# started from the cmux controller's shell — first the cmux workspace/surface ids
# (telepty then attributed the worker to the controller's workspace and cleanup closed
# it), and, after round 3, still 39 other CMUX_* names (panel/tab ids, socket paths,
# agent-launch data, wrapper-shim paths, a token-file path).
#
# The prefix is `/bin/sh -c '<script>' sh <worker command…>`, run INSIDE the pane/worker
# command, so a stale tmux server environment cannot bring anything back. The script:
#   - unsets EVERY variable whose name starts with CMUX_. Names come from `env | sed`;
#     values are never printed, logged or kept;
#   - unsets TELEPTY_SESSION_ID (the controller's own session id);
#   - unsets ATERM_IPC_SOCKET unless aterm hosts the worker, and TMUX / TMUX_PANE
#     unless tmux does (a worker legitimately inside tmux keeps them: tmux sets them
#     for its own pane);
#   - keeps TERM_PROGRAM / TERM_PROGRAM_VERSION ONLY when TERM_PROGRAM is the host's own
#     value (tmux → "tmux", WezTerm → "WezTerm", iTerm → "iTerm.app"; measured on the Mac:
#     a tmux-hosted worker sees "tmux", which tmux sets for every pane). Anything else
#     — an older tmux that sets nothing, a value inherited from the controller — is
#     removed. With no visible host (headless, daemon fallback, aterm) both go;
#   - then `exec "$@"`, so the worker command runs exactly as before.
# POSIX sh, `env`, `sed` only (bash 3.2, macOS and Linux userland; no GNU-only flag).
# The script holds no single quote, so the prefix is one literal shell text that every
# spawn site embeds unchanged (#926's quoting rules are untouched). cmux spawns do not
# use it.
_wh_foreign_env_scrub() {
  local host="${1:-none}" drop="TELEPTY_SESSION_ID" own=""
  [ "$host" = "aterm" ] || drop="$drop ATERM_IPC_SOCKET"
  [ "$host" = "tmux" ] || drop="$drop TMUX TMUX_PANE"
  case "$host" in tmux) own="tmux" ;; wezterm) own="WezTerm" ;; iterm) own="iTerm.app" ;; esac
  printf '%s' "/bin/sh -c 'for v in \$(env | sed -n \"s/^\\(CMUX_[A-Za-z0-9_]*\\)=.*/\\1/p\"); do unset \"\$v\"; done; unset $drop; [ \"\${TERM_PROGRAM:-}\" = \"$own\" ] && [ -n \"$own\" ] || unset TERM_PROGRAM TERM_PROGRAM_VERSION; exec \"\$@\"' sh"
}

# _wh_refuse_own_surface cmux <host_id> — task 1304 round 3: 0, plus ONE labelled line,
# when <host_id> is the cmux workspace THIS process runs in (the caller's
# CMUX_WORKSPACE_ID, a UUID, compared case-insensitively), so the close must not happen
# (the close verbs then answer 4). r6 (F01, Q2): a handle that is not a UUID (a
# `workspace:N` ref) is first resolved to its workspace id with `cmux tree`. r9 (R06):
# when cmux answers the measured invalid-workspace text, the workspace is GONE — 3, and
# the caller answers 0 with one line (a gone workspace cannot be the caller's own); any
# other failure to resolve is 2 (the caller refuses: rc 1, one labelled line), never
# "not mine". tmux and warp prove their own target in _wh_tmux_release (round 5).
_wh_refuse_own_surface() {
  local adapter="$1" handle="${2:-}" mine="" canon
  [ -n "$handle" ] || return 1
  case "$adapter" in
    cmux)
      mine="${CMUX_WORKSPACE_ID:-}"
      [ -n "$mine" ] || return 1
      canon="$handle"
      if ! _wh_is_uuid "$handle"; then
        _wh_cmux_tree_probe "$handle" "" ""
        [ "$_WH_CX_STATE" = "gone" ] && return 3
        if [ "$_WH_CX_STATE" != "present" ]; then
          _wh_log "close REFUSED: $handle could not be resolved to a cmux workspace id (cmux tree: $_WH_CX_STATE), so it cannot be told apart from the workspace this process runs in — nothing was closed; if it is not yours, an operator closes it by hand: cmux close-workspace --workspace $handle (wh_close_refused=unresolved wh_close_category=close-refused)"
          return 2
        fi
        canon="$_WH_CX_WS"
      fi
      [ "$(_wh_lc "$canon")" = "$(_wh_lc "$mine")" ] || return 1 ;;
    *) return 1 ;;
  esac
  _wh_log "close REFUSED: $handle is the surface this process runs in (adapter=$adapter) — nothing was closed (wh_close_refused=own-surface wh_close_category=close-refused)"
  return 0
}

# ── task 1304 r6 (F01): cmux ownership proof ───────────────────────────────────────────
# A cmux workspace is closed (close, prune) only with positive proof that it is this
# session's, from one of two sources, never a weaker one:
#   (a) the RECORD wh_open wrote, holding the workspace and surface ids `cmux tree`
#       answered at open (cmux_workspace=, cmux_surface=): the handle must resolve to
#       that workspace and the surface must still be inside it;
#   (b) without such a record, telepty's (cmuxWorkspaceId, cmuxSurfaceId) pair for the
#       session: `cmux tree` must show that surface inside that workspace as the
#       workspace's ONLY terminal surface (r10, R04) AND the surface's tty must equal the
#       tty of the row's ownerPid.
# Anything else — the call unreadable, the surface absent, the tty different, the owner
# gone, no record and no row — refuses: rc 1, one labelled line, nothing closed.
# Measured on cmux 0.64.25 (task 1304 round 6): `cmux --json --id-format uuids tree
# --workspace <uuid|workspace:N>` accepts both forms; the QUERIED workspace is the entry
# under windows[].workspaces[] (top-level active/caller describe the CALLER and are never
# read); surfaces carry id, type and tty ("ttys011", no /dev/). A bogus ref answers
# `Error: invalid_params: Missing or invalid workspace_id` with rc 1.
_WH_CMUX_TREE_GONE='Error: invalid_params: Missing or invalid workspace_id'
# r13: the second gone answer, measured on the Mac for a workspace UUID that existed and was
# closed (input round13/mac-live-cmux-20261206.txt). Exact text only; accepted whatever the
# exit status, since that log shows rc=0 printed after it and it can never be a tree answer.
_WH_CMUX_TREE_NOT_FOUND='Error: not_found: Workspace not found'

_wh_lc() { printf '%s' "${1:-}" | LC_ALL=C tr '[:upper:]' '[:lower:]'; }
_wh_is_uuid() {
  case "${1:-}" in
    [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]-[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) return 0 ;;
  esac
  return 1
}

# _wh_cmux_tree_probe <handle> <want_workspace|""> <want_surface|""> [cmux-bin] — ONE tree
# call for <handle>; runs in the caller's shell and sets
#   _WH_CX_STATE  present  — the queried workspace is <want_workspace> (when given) and
#                            holds <want_surface> as a terminal (when given)
#                 gone     — cmux answered the measured invalid-workspace text
#                 absent   — the workspace answers but <want_surface> is not inside it
#                 mismatch — the handle resolves to a different workspace
#                 unreadable — anything else (no cmux, other error, malformed, ambiguous)
#   _WH_CX_WS     the queried workspace's id as cmux reports it
#   _WH_CX_SURFACE the one terminal surface's id when <want_surface> is "" and the
#                 workspace holds exactly one terminal surface (open's capture)
#   _WH_CX_TTY    that surface's tty, without /dev/
#   _WH_CX_TERMS  how many terminal surfaces the queried workspace holds (r10, R04)
_wh_cmux_tree_probe() {
  local handle="$1" want_ws="${2:-}" want_surf="${3:-}" bin="${4:-cmux}" out rc=0 rows tag val rest
  _WH_CX_STATE=unreadable; _WH_CX_WS=""; _WH_CX_SURFACE=""; _WH_CX_TTY=""; _WH_CX_TERMS=""
  command -v "$bin" >/dev/null 2>&1 || return 0
  out=$("$bin" --json --id-format uuids tree --workspace "$handle" 2>&1) || rc=$?
  [ "$out" = "$_WH_CMUX_TREE_NOT_FOUND" ] && { _WH_CX_STATE=gone; return 0; }
  if [ "$rc" -ne 0 ]; then
    [ "$out" = "$_WH_CMUX_TREE_GONE" ] && _WH_CX_STATE=gone
    return 0
  fi
  rows=$(printf '%s' "$out" | jq -r --arg s "$(_wh_lc "$want_surf")" '
    [.windows[]?.workspaces[]?] as $w
    | if ($w | length) != 1 then "n\t\($w | length)"
      else
        $w[0] as $ws
        | "w\t\(($ws.id // "") | tostring)",
          ([$ws.panes[]?.surfaces[]? | select(.type == "terminal")] as $t
           | "t\t\($t | length)",
             if $s == "" then
               (if ($t | length) == 1 then "s\t\(($t[0].id // "") | tostring)\t\(($t[0].tty // "") | tostring)" else "x\t\($t | length)" end)
             else
               ([$t[] | select(((.id // "") | tostring | ascii_downcase) == $s)] as $m
                | if ($m | length) == 1 then "s\t\(($m[0].id // "") | tostring)\t\(($m[0].tty // "") | tostring)" else "x\t\($m | length)" end)
             end)
      end' 2>/dev/null) || return 0
  while IFS=$'\t' read -r tag val rest; do
    case "$tag" in
      n) return 0 ;;
      w) _WH_CX_WS="$val" ;;
      t) _WH_CX_TERMS="$val" ;;
      s) _WH_CX_SURFACE="$val"; _WH_CX_TTY="${rest#/dev/}" ;;
    esac
  done <<EOF
$rows
EOF
  case "$_WH_CX_WS" in ''|*[!A-Za-z0-9:-]*) _WH_CX_WS=""; return 0 ;; esac
  if [ -n "$want_ws" ] && [ "$(_wh_lc "$_WH_CX_WS")" != "$(_wh_lc "$want_ws")" ]; then
    _WH_CX_STATE=mismatch; return 0
  fi
  case "$_WH_CX_SURFACE" in ''|*[!A-Za-z0-9:-]*) _WH_CX_SURFACE=""; _WH_CX_TTY="" ;; esac
  case "$_WH_CX_TTY" in *[!A-Za-z0-9/]*) _WH_CX_TTY="" ;; esac
  if [ -z "$want_surf" ] && [ -z "$want_ws" ]; then _WH_CX_STATE=present; return 0; fi
  [ -n "$_WH_CX_SURFACE" ] || { _WH_CX_STATE=absent; return 0; }
  _WH_CX_STATE=present
}

# _wh_owner_probe <pid> — read <pid>'s controlling tty (no /dev/) and start time from the
# same `ps -p <pid> -o pid=,tty=,lstart=` bin/current_screen.py reads; sets _WH_OWNER_TTY
# and _WH_OWNER_LSTART in the caller's shell. Non-zero when the process is gone or has no
# tty.
_wh_owner_probe() {
  local pid="${1:-}" out p t rest
  _WH_OWNER_TTY=""; _WH_OWNER_LSTART=""
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  # r11 (F01): ps prints lstart with the locale's %c (measured on the controller's Mac:
  # LANG=ko_KR.UTF-8 → "2026년 12월  6일 일요일 …"); only the C layout is parsed below.
  out=$(LC_ALL=C ps -p "$pid" -o pid=,tty=,lstart= 2>/dev/null) || return 1
  read -r p t rest <<EOF
$out
EOF
  [ "$p" = "$pid" ] || return 1
  t="${t#/dev/}"
  case "$t" in tty?*|pts/[0-9]*) ;; *) return 1 ;; esac
  case "$t" in *[!A-Za-z0-9/]*) return 1 ;; esac
  _WH_OWNER_TTY="$t"; _WH_OWNER_LSTART="$rest"
}

# _wh_epoch_of_lstart <ps lstart text> — seconds since the epoch, in the local time zone
# ps printed it in (BSD date, then GNU date); non-zero when neither can read it.
_wh_epoch_of_lstart() {
  local s="${1:-}" e
  [ -n "$s" ] || return 1
  e=$(LC_ALL=C date -j -f '%a %b %e %T %Y' "$s" +%s 2>/dev/null) \
    || e=$(LC_ALL=C date -d "$s" +%s 2>/dev/null) || return 1
  case "$e" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$e"
}

# _wh_cmux_record_for_handle <handle> — load THE cmux record (live or tombstone) whose
# handle or recorded workspace id is <handle> (case-insensitive). Exactly one, else none.
_wh_cmux_record_for_handle() {
  local h f hit="" n=0
  h=$(_wh_lc "${1:-}")
  [ -n "$h" ] || return 1
  for f in "$(_wh_state_dir)"/*.rec "$(_wh_state_dir)"/*.closed; do
    [ -e "$f" ] || continue
    _wh_record_read_live "$f" || continue
    [ "$_WH_REC_ADAPTER" = "cmux" ] || continue
    [ "$(_wh_lc "$_WH_REC_HANDLE")" = "$h" ] || { [ -n "$_WH_REC_CMUX_WS" ] && [ "$(_wh_lc "$_WH_REC_CMUX_WS")" = "$h" ]; } || continue
    n=$((n + 1)); hit="$_WH_REC_FILE" # r12 (G01): the file actually matched
  done
  _wh_record_clear
  [ "$n" -eq 1 ] || return 1
  _wh_record_read "$hit"
}

# _wh_cmux_prove <handle> — may this layer close <handle>? Uses _WH_CTX_SID (the sid in
# hand, from close-for-sid/prune) and _WH_CTX_INFO (its telepty row, when the caller has
# it). Sets _WH_CP_STATE=proven|gone|refused and _WH_CP_WHY (for the refusal line).
_wh_cmux_prove() {
  local handle="$1" sid="${_WH_CTX_SID:-}" info="${_WH_CTX_INFO:-}" ws surf owner otty fields
  _WH_CP_STATE=refused; _WH_CP_WHY=""; _WH_CP_RECORDED=""
  if [ -n "$sid" ]; then _wh_record_load_sid "$sid" || _wh_record_clear
  else _wh_cmux_record_for_handle "$handle" || _wh_record_clear; fi
  [ -n "$sid" ] || sid="$_WH_REC_SID"
  if [ -n "$_WH_REC_ADAPTER" ] && [ "$_WH_REC_ADAPTER" != "cmux" ]; then
    _WH_CP_WHY="the record of ${sid:-this session} names adapter=$_WH_REC_ADAPTER"; return 0
  fi
  if [ -n "$sid" ] && [ -n "$info" ] && ! printf '%s' "$info" | jq -es --arg sid "$sid" 'length == 1 and .[0].id == $sid' >/dev/null 2>&1; then
    _WH_CP_WHY="the supplied session row does not belong to $sid"; return 0
  fi
  # (a) the record's own identity decides
  if [ -n "$_WH_REC_CMUX_WS" ] && [ -n "$_WH_REC_CMUX_SURFACE" ]; then
    _wh_cmux_tree_probe "$handle" "$_WH_REC_CMUX_WS" "$_WH_REC_CMUX_SURFACE"
    case "$_WH_CX_STATE" in
      present)
        # Adoption proves ownership of one terminal only. Recheck the same
        # snapshot that matched the recorded surface, including on tombstones.
        if [ "$_WH_REC_ORIGIN" = adopted ] && [ "${_WH_CX_TERMS:-}" != 1 ]; then
          _WH_CP_WHY="$handle holds ${_WH_CX_TERMS:-an unknown number of} terminal surfaces, not only the session's"
        else
          _WH_CP_STATE=proven
        fi ;;
      gone)
        if [ "$(_wh_lc "$handle")" = "$(_wh_lc "$_WH_REC_CMUX_WS")" ] || [ "$handle" = "$_WH_REC_HANDLE" ]; then
          _WH_CP_STATE=gone; _WH_CP_RECORDED=1
        else
          _WH_CP_WHY="$handle names no workspace and is not the one recorded for $sid"
        fi ;;
      absent) _WH_CP_WHY="the surface recorded for $sid is no longer inside $handle" ;;
      mismatch) _WH_CP_WHY="$handle is not the workspace recorded for $sid" ;;
      *) _WH_CP_WHY="cmux tree gave no readable answer for $handle" ;;
    esac
    return 0
  fi
  # (b) no record identity: telepty's binding, verified against cmux and the owner's tty
  if [ -z "$info" ]; then
    if [ -n "$sid" ]; then
      info=$(telepty list --json 2>/dev/null | jq -c --arg sid "$sid" '[.[] | select(.id == $sid)] | if length == 1 then .[0] else empty end' 2>/dev/null)
    else
      info=$(telepty list --json 2>/dev/null | jq -c --arg h "$(_wh_lc "$handle")" '[.[] | select((.cmuxWorkspaceId | type) == "string" and (.cmuxWorkspaceId | ascii_downcase) == $h)] | if length == 1 then .[0] else empty end' 2>/dev/null)
    fi
  fi
  local why_rec="no record of this layer"
  [ -n "$_WH_REC_ADAPTER" ] && why_rec="the record of $sid holds no cmux identity"
  fields=$(printf '%s' "$info" | jq -r 'select((.cmuxWorkspaceId | type) == "string" and (.cmuxSurfaceId | type) == "string" and (.ownerPid | type) == "number") | [.cmuxWorkspaceId, .cmuxSurfaceId, (.ownerPid | tostring)] | @tsv' 2>/dev/null)
  IFS=$'\t' read -r ws surf owner <<EOF
$fields
EOF
  if [ -z "$ws" ] || [ -z "$surf" ] || [ -z "$owner" ]; then
    _WH_CP_WHY="$why_rec and no complete telepty binding (cmuxWorkspaceId, cmuxSurfaceId, ownerPid) for ${sid:-$handle}"
    return 0
  fi
  case "$ws$surf" in *[!A-Za-z0-9:-]*) # r11 (F05): never act on, or print, a value that is not an id
    _WH_CP_WHY="$why_rec; telepty's cmuxWorkspaceId/cmuxSurfaceId for ${sid:-it} are not ids"; return 0 ;;
  esac
  _wh_cmux_tree_probe "$handle" "$ws" "$surf"
  case "$_WH_CX_STATE" in
    present) ;;
    gone) _WH_CP_STATE=gone; return 0 ;; # r13: nothing to close
    absent) _WH_CP_WHY="$why_rec; telepty's surface is not inside $handle"; return 0 ;;
    mismatch) _WH_CP_WHY="$why_rec; $handle is not telepty's workspace for ${sid:-it}"; return 0 ;;
    *) _WH_CP_WHY="$why_rec; cmux tree gave no usable answer for $handle ($_WH_CX_STATE)"; return 0 ;;
  esac
  # r10 (R04): the binding proves ONE surface, and the close removes the whole workspace —
  # so the workspace must hold exactly one terminal surface, the binding's.
  if [ "${_WH_CX_TERMS:-}" != "1" ]; then
    _WH_CP_WHY="$why_rec; $handle holds ${_WH_CX_TERMS:-an unknown number of} terminal surfaces, not only the session's"; return 0
  fi
  if ! _wh_owner_probe "$owner"; then
    _WH_CP_WHY="$why_rec; the owner process $owner is gone or has no tty"; return 0
  fi
  otty="$_WH_OWNER_TTY"
  if [ -z "$_WH_CX_TTY" ] || [ "$otty" != "$_WH_CX_TTY" ]; then
    _WH_CP_WHY="$why_rec; the surface's tty (${_WH_CX_TTY:-none}) is not the owner's ($otty)"; return 0
  fi
  # r9 (R08): when telepty's row says when the session was created (createdAt, ISO-8601 UTC),
  # the owner process must not have started after it — a later process on that pid is
  # not the session's owner. A row without a readable createdAt leaves the check as it was.
  local created started
  created=$(printf '%s' "$info" | jq -r '.createdAt | select(type == "string") | sub("\\.[0-9]+"; "") | fromdateiso8601' 2>/dev/null)
  case "$created" in ''|*[!0-9]*) created="" ;; esac
  if [ -n "$created" ]; then
    if ! started=$(_wh_epoch_of_lstart "$_WH_OWNER_LSTART"); then
      _WH_CP_WHY="$why_rec; the owner process $owner's start time could not be read, so it cannot be compared with the session's createdAt"; return 0
    fi
    if [ "$started" -gt $((created + 1)) ]; then
      _WH_CP_WHY="$why_rec; the owner process $owner started after the session was created (a reused pid, not the session's owner)"; return 0
    fi
  fi
  _WH_CP_STATE=proven
}

# -----------------------------------------------------------------------------
# cmux adapter
# -----------------------------------------------------------------------------
_wh_cmux_lookup() {
  local sid="$1" info="${2:-}"
  if [ -z "$info" ]; then
    info=$(telepty list --json 2>/dev/null | jq -c --arg sid "$sid" '.[] | select(.id == $sid)' 2>/dev/null | head -1)
  fi
  if [ -z "$info" ]; then
    # r5 (F01): a sid whose own layer record/tombstone names another host gets no cmux
    # workspace at all — a workspace titled with it is no evidence of ownership.
    if ! _wh_record_load_sid "$sid"; then
      # r6 (F01, Q1-B): no record → no title match either. A deregistered worker this
      # layer never recorded is not closed by it (wh_close_for_sid says so, labelled).
      return 0
    fi
    if [ "$_WH_REC_ADAPTER" != "cmux" ]; then
      _wh_log "cmux lookup: $sid is hosted outside cmux (record adapter=$_WH_REC_ADAPTER) — no cmux workspace is returned for it (no title match)"
      return 0
    fi
    # FALLBACK (#523), only for a sid whose record names cmux: telepty has no row
    # (orphan) → resolve by cmux title == sid. The close still proves it (_wh_cmux_prove).
    _wh_cmux_list_titles | awk -F'\t' -v s="$sid" '$2==s {print $1; exit}'
    return 0
  fi
  # task 1304 r3: telepty attributes a session to cmux from the markers in its
  # ENVIRONMENT, and a worker hosted in tmux could inherit the controller's (incident
  # 2026-11-23: backend=cmux, terminal=tmux, cmuxWorkspaceId = the controller's). When
  # the session's own evidence says another host — its layer record/tombstone names a
  # non-cmux adapter, or telepty itself reports terminal/termProgram tmux — that id is
  # NOT this session's workspace and is not returned, and no title match replaces it.
  local elsewhere=""
  if _wh_record_load_sid "$sid" && [ "$_WH_REC_ADAPTER" != "cmux" ]; then
    elsewhere="record adapter=$_WH_REC_ADAPTER"
  elif [ "$(echo "$info" | jq -r 'if (.terminal == "tmux" or .termProgram == "tmux") then "tmux" else empty end' 2>/dev/null)" = "tmux" ]; then
    elsewhere="telepty terminal=tmux"
  fi
  if [ -n "$elsewhere" ]; then
    # r5 (F01): and NO title fallback either — a workspace titled with the sid is no
    # evidence that it belongs to a session whose own evidence names another host.
    _wh_log "cmux lookup: $sid is hosted outside cmux ($elsewhere) — no cmux workspace is returned for it (neither telepty's cmuxWorkspaceId nor a title match)"
    return 0
  fi
  # r11 (F05): telepty's workspace id is returned only when it is an id (a value with a
  # newline or another control character would otherwise become several "handles").
  local wsid
  wsid=$(printf '%s' "$info" | jq -r '.cmuxWorkspaceId // empty' 2>/dev/null) || wsid=""
  case "$wsid" in
    *[!A-Za-z0-9:-]*) _wh_log "cmux lookup: telepty's cmuxWorkspaceId for $sid is not a workspace id — none is returned" ;;
    *) [ -n "$wsid" ] && printf '%s\n' "$wsid" ;;
  esac
  return 0
}

_wh_cmux_close() {
  local host_id="$1" out fcat own=0 target
  [ -z "$host_id" ] && return 0
  _wh_refuse_own_surface cmux "$host_id" || own=$? # task 1304 r3: never the caller's own workspace
  case "$own" in
    0) return 4 ;;
    2) return 1 ;; # r6 (Q2): a ref that cannot be resolved is refused
    3) _wh_log "close: $host_id no longer exists (cmux tree answered that the workspace does not exist) — nothing to close"
       return 0 ;; # r9 (R06): a gone ref is not an error
  esac
  if ! command -v cmux >/dev/null 2>&1; then
    return 0 # cmux not installed — treat as already-gone (no-op)
  fi
  # task 1304 r6 (F01): only a workspace PROVEN to be this session's is closed.
  _wh_cmux_prove "$host_id"
  case "$_WH_CP_STATE" in
    proven) ;;
    gone)
      _wh_log "close: $host_id no longer exists (cmux tree answered that the workspace does not exist) — nothing to close"
      # r13: the record that names the gone workspace is tombstoned here (a close by UUID
      # does not always find it by handle: an open-time record's handle is the ref)
      [ -n "$_WH_CP_RECORDED" ] && _wh_record_mutate "$_WH_REC_SID" "$_WH_REC_ATTEMPT" tombstone
      return 0 ;;
    *)
      _wh_log "close REFUSED: $host_id is not proven to be this session's cmux workspace — $_WH_CP_WHY; nothing was closed; if it is this session's, an operator closes it by hand: cmux close-workspace --workspace $host_id (wh_close_refused=unproven wh_close_category=close-refused)"
      return 1 ;;
  esac
  # r9 (R05): the close names the workspace id the proof established, never the caller's
  # handle string (a ref can stop resolving between the proof and the close).
  target="$_WH_CX_WS"
  # #1162: the attempt's own output is captured to CLASSIFY it, never to republish
  # it. Still exactly one close call and one re-probe.
  if out=$(cmux close-workspace --workspace "$target" 2>&1); then
    return 0
  fi
  # Re-probe: "close failed" often means "already closed" — confirm via alive.
  if ! _wh_cmux_alive "$target"; then
    return 0
  fi
  fcat=$(_wh_fail_category "$out")
  # #1162: the alive re-probe is an ACTUATION GUARD ("may I treat this as gone?"),
  # not an observation of what the failed close did. A conservative PRESENT and an
  # unanswerable probe are equally silent about whether anything was released —
  # a close can fail partway — so neither licenses "nothing was released". One
  # verdict: the close failed and the surface was not proven gone, therefore the
  # release is UNCONFIRMED. The category is a generated hint about the FAILURE,
  # never evidence of host state.
  _wh_log "close-workspace failed for $host_id and the surface was not proven gone — release UNCONFIRMED: neither release nor retention was observed (wh_close_status=unconfirmed wh_close_category=$fcat)"
  return 1
}

_wh_cmux_alive() {
  # F9: liveness via `sidebar-state` (the only per-handle probe). The handle may be
  # a UUID (cmuxWorkspaceId from telepty) or a ref (workspace:N); cmux accepts
  # <id|ref|index>. The gone-answer is an "Error:" line, not an exit code (F7).
  #
  # #835, two corrections that only make sense together:
  #
  # (a) That "Error:" line goes to STDERR, not stdout — verified against cmux
  #     0.64.20, which answers a missing handle with `Error: ERROR: Tab not found`
  #     on fd 2 and an EMPTY stdout. The probe discarded stderr, so it never
  #     matched the arm written for it; what actually detected a gone surface was
  #     the empty-stdout fallback. Only the stub fixtures ever took the Error path,
  #     because they print it on stdout. Both streams are read now, and the match
  #     is line-anchored so a workspace whose own state text contains "Error:"
  #     cannot be mistaken for the answer.
  #
  # (b) Silence is not an answer. Relying on the empty-stdout fallback meant a cmux
  #     that crashed, hung, or was off PATH manufactured a "gone" verdict for every
  #     session it was asked about. That verdict cannot authorize a teardown on its
  #     own — policy.py refuses surface_gone as a single signal (INV-17) and still
  #     requires a pid or aged-disconnect signal — but it is a fabricated entry in
  #     a corroboration set, it lands in the sweep's reasons string and its
  #     telemetry as though it had been observed, and it pulls a session that would
  #     otherwise have been skipped outright into the policy path. The warp adapter
  #     already gets this right — _wh_warp_alive maps "cannot probe" and "Warp is
  #     down" to INDETERMINATE→alive (#486). cmux now matches: only a real answer
  #     says gone.
  #
  # #1162, (c): "an Error: line somewhere in the capture" was still not an ANSWER.
  #     cmux reports a refused daemon socket in the same `Error:` shape, and a
  #     successful multiline state reply can carry the missing-handle text as one
  #     of its lines; both were read as absence, and _wh_cmux_close turned that
  #     into a successful close of a surface still on screen. So the answer must
  #     BE the reply: a FAILED probe whose entire output is exactly the measured
  #     text `Error: ERROR: Tab not found` (cmux 0.64.20). Everything else —
  #     transport refusal, timeout, silence, malformed, mixed or conflicting
  #     output, an unknown message from a future cmux — is a probe without an
  #     answer and stays INDETERMINATE→alive. That is the fail-safe direction:
  #     claiming PRESENT costs a non-zero close the operator can see, claiming
  #     GONE loses the workspace silently. That makes this boolean an ACTUATION
  #     GUARD, not an observation: PRESENT only ever means "do not treat as
  #     gone", so no caller may restate it as evidence about what a close did or
  #     did not release. (_WH_CMUX_PROBE_KIND still records which of the three
  #     the probe was; it has no consumer now that the close verdict has stopped
  #     branching on it.)
  local host_id="$1" out rc=0
  _WH_CMUX_PROBE_KIND=indeterminate
  [ -z "$host_id" ] && return 1
  if ! command -v cmux >/dev/null 2>&1; then
    return 0 # cannot probe → INDETERMINATE→alive (INV-17), never a close signal
  fi
  out=$(cmux sidebar-state --workspace "$host_id" 2>&1) || rc=$?
  # $(...) already stripped the trailing newline. A trailing CR is NOT accepted: a
  # CRLF-framed reply has never been measured against cmux, so it stays
  # indeterminate rather than becoming a new compatibility claim.
  if [ "$rc" -ne 0 ] && [ "$out" = "Error: ERROR: Tab not found" ]; then
    _WH_CMUX_PROBE_KIND=gone
    return 1                  # cmux answered: no such workspace → genuinely gone
  fi
  if [ "$rc" -ne 0 ]; then
    _wh_log "sidebar-state failed for $host_id (rc=$rc) — not cmux's missing-handle answer, so the probe is INDETERMINATE and the surface stays PRESENT (wh_probe_category=$(_wh_fail_category "$out"))"
    return 0
  fi
  if [ -n "$out" ]; then
    _WH_CMUX_PROBE_KIND=present
    return 0                  # cmux answered with state → alive
  fi
  _wh_log "sidebar-state said nothing for $host_id (rc=$rc) — treating the surface as PRESENT; an unanswered probe is not evidence that a surface is gone"
  return 0
}

_wh_cmux_list_ids() {
  # F9 fix: the workspace listing carries NO UUID field (F3); `ref` (workspace:N)
  # is the stable per-workspace handle. wh_list_ids semantics are unchanged for
  # callers ("host_ids the adapter knows" = refs). Correct shape: `--json` is a
  # GLOBAL flag before the command (F2), and the array lives under `.workspaces`.
  command -v cmux >/dev/null 2>&1 || return 0
  cmux --json list-workspaces 2>/dev/null \
    | jq -r '.workspaces[].ref // empty' 2>/dev/null || true
}

# _wh_cmux_list_titles — emit one `ref<TAB>title<TAB>current_directory` row per
# workspace (F2/F3 correct shape). Title is the session-correlation key (F4);
# current_directory is the ownership signal (F5).
_wh_cmux_list_titles() {
  command -v cmux >/dev/null 2>&1 || return 0
  cmux --json list-workspaces 2>/dev/null \
    | jq -r '.workspaces[] | [.ref, .title, .current_directory] | @tsv' 2>/dev/null || true
}

# _wh_cmux_set_status <host_id> <state> — map an aigentry session state to the
# cmux sidebar pill under the DISTINCT key `aigentry` (F8: never clobber
# claude_code's own `claude_code` pill). Best-effort; always returns 0 (§17).
_wh_cmux_set_status() {
  # CMUX seam (${CMUX:-cmux}): same injectable binary _wh_cmux_open uses, so the #616
  # spawn-time set_status wiring is hermetically testable and NEVER reaches the live
  # cmux daemon 3848 under test (open-session.sh prepends the real cmux to PATH, so a
  # bare `cmux` here would escape the stub). Defaults to the real `cmux` in production.
  local host_id="$1" state="$2" icon color cmux_bin="${CMUX:-cmux}"
  [ -z "$host_id" ] && return 0
  command -v "$cmux_bin" >/dev/null 2>&1 || return 0
  case "$state" in
    working)      icon=hammer;          color="#ff9500" ;;
    idle)         icon=checkmark;       color="#34c759" ;;
    disconnected) icon=exclamationmark; color="#ff3b30" ;;
    # #1162: telepty CONNECTED is transport only — never idle, never working.
    connected)    icon="link";          color="#8e8e93" ;;
    # #1162 r3: legacy connection health unknown — neutral, replaces any stale
    # working/idle pill; never implies activity or completion.
    unknown)      icon=questionmark;    color="#8e8e93" ;;
    *) return 0 ;; # unrecognized state — no-op (never emit a speculative pill)
  esac
  "$cmux_bin" set-status aigentry "$state" --icon "$icon" --color "$color" \
    --workspace "$host_id" >/dev/null 2>&1 || true
  return 0
}

# _wh_cmux_clear_status <host_id> — remove the `aigentry` pill. Idempotent; 0.
_wh_cmux_clear_status() {
  local host_id="$1"
  [ -z "$host_id" ] && return 0
  command -v cmux >/dev/null 2>&1 || return 0
  cmux clear-status aigentry --workspace "$host_id" >/dev/null 2>&1 || true
  return 0
}

# _wh_cmux_agent_meta <caps|set|clear> [args...] — #1162 G2c. The structured work
# (host JSON, sealed binding, status JSON) is Node's, so no jq/eval touches it here;
# argv is forwarded 1:1 and the exit code is returned verbatim (0/10/20/30). The
# compiled entrypoint is resolved by lib/node-shim.sh — the same two-layout (repo
# tree / control workspace) resolution every bin/ shim uses — in a subshell, because
# that helper exits on a miss. A missing implementation is `unsupported` (20).
_wh_cmux_agent_meta() {
  local js
  js=$(
    AIGENTRY_SHIM_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
    # shellcheck source=node-shim.sh
    . "$AIGENTRY_SHIM_SCRIPT_DIR/lib/node-shim.sh"
    aigentry_node_shim workspace-host.sh dist/src/session/agent-metadata.js 2>/dev/null
    printf '%s' "$AIGENTRY_SHIM_JS"
  ) || js=""
  if [ -z "$js" ] || ! command -v node >/dev/null 2>&1; then
    _wh_log "agent-meta $1: UNSUPPORTED — agent-metadata implementation not resolvable (rc=20)"
    [ "$1" = "caps" ] && printf 'agent_meta caps=unsupported adapter=cmux reason=implementation-missing\n'
    return 20
  fi
  node "$js" "$@"
}
_wh_cmux_agent_meta_caps()  { _wh_cmux_agent_meta caps "$@"; }
_wh_cmux_agent_meta_set()   { _wh_cmux_agent_meta set "$@"; }
_wh_cmux_agent_meta_clear() { _wh_cmux_agent_meta clear "$@"; }

# _wh_cmux_prune_orphans <live_ids_csv> <protected_refs_csv> — close cmux
# workspaces whose session has vanished from the live set, gated per SPEC §2:
#   orphan := title ∉ live_ids  AND  owned(W)  AND  ref ∉ protected_refs
#   owned(W) := current_directory under $AIGENTRY_ROLE_SANDBOX_DIR (F5).
# Two guards before any close (INV-17 style):
#   1. caller-supplied live_ids / protected_refs corroboration;
#   2. seen-twice debounce — a candidate is closed only if it was ALSO a candidate
#      on the previous tick (persisted in the ledger), giving a freshly-spawned
#      workspace ≥1 reconcile cycle to register with telepty (replaces the missing
#      creation timestamp, F3).
# Honors DRY_RUN (log-only, never closes). Prints the count closed; always 0.
_wh_cmux_prune_orphans() {
  local live_csv="$1" protected_csv="$2"
  command -v cmux >/dev/null 2>&1 || { echo 0; return 0; }
  local sandbox="${AIGENTRY_ROLE_SANDBOX_DIR:-$HOME/.aigentry/role-sandbox}"
  local ledger="${AIGENTRY_CMUX_ORPHAN_LEDGER:-${TMPDIR:-/tmp}/aigentry-cmux-orphan-ledger.json}"
  local dry="${DRY_RUN:-0}"
  local old_ledger now new_ledger closed=0 ref title cwd
  old_ledger=$(cat "$ledger" 2>/dev/null || echo '{}')
  printf '%s' "$old_ledger" | jq -e . >/dev/null 2>&1 || old_ledger='{}'
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")
  new_ledger='{}'
  while IFS=$'\t' read -r ref title cwd; do
    [ -z "$ref" ] && continue
    [ -z "$title" ] && continue
    # live corroboration — never prune a live session's workspace.
    case ",$live_csv," in *",$title,"*) continue;; esac
    # protected refs (orchestrator) — never prune.
    case ",$protected_csv," in *",$ref,"*) continue;; esac
    # ownership gate (F5) — only aigentry-spawned role-sandbox workspaces.
    case "$cwd" in "$sandbox"/*|"$sandbox") ;; *) continue;; esac
    # ── candidate confirmed ── apply the seen-twice debounce via the ledger.
    if printf '%s' "$old_ledger" | jq -e --arg r "$ref" 'has($r)' >/dev/null 2>&1; then
      # seen on a previous tick → eligible to close.
      if [ "$dry" = "1" ]; then
        _wh_log "PRUNE would-close ref=$ref title=$title"
        # dry-run never advances the ledger past recording → carry the entry.
        new_ledger=$(printf '%s' "$new_ledger" | jq --arg r "$ref" --arg t "$now" '.[$r]=$t')
        continue
      fi
      # task 1304 r6 (F01): the title names the sid whose record/binding must PROVE the
      # workspace; a workspace nothing proves is refused (labelled) and kept on the ledger.
      local prc=0
      _WH_CTX_SID="$title"; _wh_cmux_close "$ref" || prc=$?; _WH_CTX_SID=""
      if [ "$prc" -eq 0 ]; then
        _wh_log "PRUNE closed ref=$ref title=$title"
        closed=$((closed + 1))
        # successfully closed → drop from ledger (do NOT carry forward).
      else
        _wh_log "PRUNE close-failed ref=$ref title=$title"
        # carry forward so it retries next tick.
        new_ledger=$(printf '%s' "$new_ledger" | jq --arg r "$ref" --arg t "$now" '.[$r]=$t')
      fi
    else
      # first sighting → record + skip (debounce floor).
      new_ledger=$(printf '%s' "$new_ledger" | jq --arg r "$ref" --arg t "$now" '.[$r]=$t')
    fi
  done <<EOF
$(_wh_cmux_list_titles)
EOF
  printf '%s\n' "$new_ledger" > "$ledger" 2>/dev/null || true
  echo "$closed"
  return 0
}

_wh_cmux_focus() {
  local host_id="$1"
  [ -z "$host_id" ] && return 0
  command -v cmux >/dev/null 2>&1 || return 0 # cmux not installed — no-op (§17)
  cmux select-workspace --workspace "$host_id" >/dev/null 2>&1
}

# _wh_cmux_read_screen <workspace-ref> — task 1304 D4: cmux's own current-viewport read.
# No --lines: cmux --lines implies scrollback (bin/current_screen.py). cmux's exit status
# is unreliable (it prints `Error:` with rc 0, see _wh_cmux_wait_ready), so an `Error:`
# answer is a failed read too. Dispatch readiness for a cmux session does NOT come here:
# bin/current_screen.py keeps its bound in-process reader for cmux, unchanged.
_wh_cmux_read_screen() {
  local host_id="$1" cmux_bin="${CMUX:-cmux}" out
  [ -z "$host_id" ] && return 1
  command -v "$cmux_bin" >/dev/null 2>&1 || { _wh_log "read_screen: cmux not installed — cannot read $host_id"; return 1; }
  out=$("$cmux_bin" read-screen --workspace "$host_id" 2>&1) || return 1
  case "$out" in Error:*) return 1 ;; esac
  printf '%s\n' "$out"
}

# _wh_cmux_ready_attestation — capability metadata (§12 BC2). ready_attestation ∈
# {surface,process,none}: HOW this adapter's wh_open ready-gate attests pane
# readiness. cmux reads the pane content (read-screen) → surface-attested. This is
# a declared capability FIELD, not a 10th lifecycle verb (the 9-verb boundary is
# invariant, BC2 — readiness stays an internal obligation of wh_open, D3). Note:
# warp(process/AX) + headless(none) declarations land with their phases (2/3).
_wh_cmux_ready_attestation() { printf 'surface'; }

# _wh_cmux_wait_ready <workspace-ref> [cmux-bin] — readiness barrier for a freshly
# created cmux workspace (BUG-A: close the daemon submit-race at the source, Rule 27).
# Moved byte-for-byte from open-session.sh:_cmux_wait_ready (#608 Phase 1, ADR §7) so
# the ready-gate is an internal obligation of _wh_cmux_open (D3), not a public verb.
#
# `cmux new-workspace` returns `workspace:N` on a string-parse, but the pane's surface PTY
# + `telepty allow` foreground proc come up async AFTER that. Returning the ref before the
# surface can accept `send-key` lets the daemon submit fire into a not-yet-live socket
# ("Failed to write to socket") → the worker's Enter is lost → it never starts. This gate
# makes the returned ref mean "the pane is ready to receive keys".
#
# Proof is 3-part, re-checked each poll. cmux's EXIT STATUS IS UNRELIABLE (it prints
# "Error:" lines with rc=0) and a BOGUS REF SILENTLY FALLS BACK to the caller's own surface
# — so every check inspects OUTPUT TEXT, and existence is anchored on list-workspaces (which
# never lists a bogus ref):
#   (a) list-workspaces contains the exact ref → workspace registered (fallback-immune)
#   (b) surface-health shows a `type=terminal` line and no `Error:` → pane surface exists
#   (c) read-screen returns non-empty content and no `Error:`      → surface renders/responds
# Checks short-circuit existence-first, so the fallback-prone probes are never consulted for
# an unregistered ref. The cmux branch is macOS-only, so the loop uses only portable
# primitives (awk/sleep/grep) — no OS abstraction needed (Rule 26).
_wh_cmux_wait_ready() {
  local ref="$1" cmux_bin="${2:-cmux}"
  local timeout_ms="${CMUX_READY_TIMEOUT_MS:-10000}"
  local interval_ms="${CMUX_READY_INTERVAL_MS:-200}"
  local interval_s; interval_s=$(awk -v ms="$interval_ms" 'BEGIN{printf "%.3f", ms/1000}')
  local max_iters=$(( timeout_ms / interval_ms )); [ "$max_iters" -lt 1 ] && max_iters=1
  local i=0 lw sh rs
  while [ "$i" -lt "$max_iters" ]; do
    lw=$("$cmux_bin" list-workspaces 2>/dev/null || true)
    if printf '%s\n' "$lw" | grep -qE "(^|[[:space:]])${ref}([[:space:]]|$)"; then
      sh=$("$cmux_bin" surface-health --workspace "$ref" 2>&1 || true)
      if printf '%s\n' "$sh" | grep -q 'type=terminal' \
         && ! printf '%s\n' "$sh" | grep -q '^Error:'; then
        rs=$("$cmux_bin" read-screen --workspace "$ref" --lines 1 2>&1 || true)
        if [ -n "$(printf '%s' "$rs" | tr -d '[:space:]')" ] \
           && ! printf '%s\n' "$rs" | grep -q '^Error:'; then
          return 0
        fi
      fi
    fi
    i=$((i+1))
    sleep "$interval_s"
  done
  return 1
}

# _wh_cmux_focus_option_supported <cmux-bin> — does THIS cmux document the exact option
# `new-workspace --focus <true|false>`? Called ONLY when background creation was explicitly
# opted into (AIGENTRY_CMUX_BACKGROUND_SPAWN=1), so neither answer can affect a default
# launch: an ordinary install never reaches this function.
#
# Exit: 0 = documented. 1 = the probe answered and does not document it. 2 = the probe
# itself could not be read. The caller owns the operator-facing message, so this is quiet.
#
# Why this is not `cmux --help | grep -qE 'new-workspace.*--focus'`. That form accepts three
# wrong answers:
#   (a) a longer option that merely BEGINS with `--focus` (`--focus-follows-mouse`) matches,
#       so an unrelated flag reads as support;
#   (b) it needs `new-workspace` and `--focus` on the SAME line, so a help layout that puts
#       a command's options on continuation lines reads as "unsupported" when the option is
#       there;
#   (c) the match runs inside a pipeline under `set -o pipefail` (bin/wh-cli.sh:67), so a cmux
#       that prints usable help and exits non-zero — or cannot run at all — also comes out as
#       "unsupported", i.e. "upgrade cmux" for what is really a broken probe.
# Hence: capture the help with NO pipeline (so the status is the binary's own), decline to
# interpret a failed or empty probe, cut out the `new-workspace` BLOCK (its own line plus
# every more-indented continuation line — that covers (b)), and require inside that block an
# exact `--focus` TOKEN followed DIRECTLY by a boolean value PLACEHOLDER: `<…>`, `[…]` or
# `{…}` naming true/false/bool, `=` plus a boolean word, or a bare `true|false` alternation.
# A bare switch `--focus` with no value, or a `--no-focus` spelling, is deliberately NOT
# accepted: passing `--focus false` to such a cmux would leave `false` as a positional. The
# placeholder shape is what keeps description text out: `--focus  (bool) focus it` or
# `--focus  true to focus` describes a bare switch and is refused.
#
# Limits, stated: this reads cmux's self-description, and only its TOP-LEVEL `--help`.
#   * A cmux that lists the option only under `cmux new-workspace --help` is refused as
#     UNSUPPORTED although the option exists. The subcommand's help is deliberately not run:
#     on a cmux whose new-workspace does not treat `--help` as help, that call could itself
#     create a workspace — in front of the operator who opted out of exactly that.
#   * A help layout outside the shapes above may be refused; that costs the opted-in launch
#     only, never a default one.
#   * A cmux that documents the option and then ignores it cannot be caught before spawning
#     by any check; it would need an observed selection, which costs a workspace. The
#     opted-in operator is told as much in the docs.
_wh_cmux_focus_option_supported() {
  local bin="$1" help rc=0 block
  local focus_value_re='(^|[^A-Za-z0-9_-])--focus((=|[[:space:]]+)(<[^>]*(true|false|bool|BOOL|TRUE|FALSE)[^>]*>|[[][^]]*(true|false|bool|BOOL|TRUE|FALSE)[^]]*[]]|[{][^}]*(true|false|bool|BOOL|TRUE|FALSE)[^}]*[}]|(true|false|TRUE|FALSE)[|](true|false|TRUE|FALSE))|=(true|false|bool|BOOL|TRUE|FALSE))'
  help=$("$bin" --help 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && return 2
  [ -z "$(printf '%s' "$help" | tr -d '[:space:]')" ] && return 2
  # Every `new-workspace`-anchored block, not just the first: a CLI may name the command once
  # in a command list and again in a per-command options section.
  block=$(printf '%s\n' "$help" | awk '
    { ind = match($0, /[^ \t]/) }
    found && $0 ~ /^[ \t]*$/ { print; next }
    found && ind > indent     { print; next }
    { found = 0 }
    $0 ~ /(^|[^A-Za-z0-9_-])new-workspace([^A-Za-z0-9_-]|$)/ { found = 1; indent = ind; print; next }
  ')
  [ -z "$block" ] && return 1
  printf '%s\n' "$block" \
    | grep -Eq -- "$focus_value_re" \
    || return 1
  return 0
}

# _wh_cmux_open <sid> <cwd> <cli_cmd> — spawn a visible cmux workspace wrapping
# `telepty allow --id <sid>`, BLOCK until the ready-gate passes, then emit the
# workspace ref (workspace:N) as the host_id (ADR §3 D1 contract). Moved byte-for-byte
# from open-session.sh:open_in_terminal()'s cmux branch (#608 Phase 1, ADR §7).
# Exit contract (handle emitted ⇒ pane ready; no half-spawned surface on failure):
#   0  → ref printed on stdout (surface can accept send-key).
#   2  → new-workspace produced no ref (spawn failed); or AIGENTRY_WORKER_AUTO_RESTART or
#        AIGENTRY_CMUX_BACKGROUND_SPAWN held a value other than 0/1; or background creation
#        was opted into and this cmux cannot be shown to support it. Nothing to clean up.
#   3  → ready-gate timed out; the workspace is closed, NO ref emitted.
# CMUX seam: injectable cmux binary so the readiness gate is hermetically testable
# (BUG-A); defaults to the real `cmux` in production.
#
# AIGENTRY_WORKER_AUTO_RESTART (per launch; default 1 = unchanged behaviour)
#   1 or unset → the child command keeps `telepty allow … --auto-restart`, so the bridge
#                restarts the wrapped CLI after it exits.
#   0          → the flag is omitted for THIS launch: one child launch, no automatic
#                restart after it exits. The workspace itself is unaffected.
#   anything else → refused with exit 2 BEFORE anything is spawned. An unreadable
#                   retry budget is never silently treated as the default.
#
#   SCOPE: this setting is read HERE and therefore applies to the cmux adapter ONLY,
#   despite its general name. Every other backend in this file keeps its existing launch
#   command, and those commands are NOT all alike — so "they all pass --auto-restart" would
#   be wrong: the tmux, aterm, wezterm and iTerm arms wrap the CLI in
#   `telepty allow … --auto-restart`, whereas _wh_headless_open and the no-tmux branch of
#   _wh_fallback_spawn exec the CLI under `telepty spawn --id … --` and never pass that flag
#   at all (for those two there is no flag here for this setting to remove). The opt-in
#   legacy rollback arm (src/session/open-session/legacy-spawn.ts, reached with
#   AIGENTRY_WH_LEGACY_SPAWN=1) carries a verbatim copy of the pre-seam cmux command line,
#   `--auto-restart` included. Setting this to 0 for any backend other than cmux has NO
#   effect and is not an error.
#
# AIGENTRY_CMUX_BACKGROUND_SPAWN (per launch; default 0 = unchanged behaviour)
#   0, or unset → EXACTLY what this adapter has always done, on every cmux version: the same
#                 `new-workspace --cwd … --command …` argv, no support probe, and no new way
#                 to fail. An ordinary install is untouched by this setting's existence.
#   1           → the worker workspace is created in the BACKGROUND (`--focus false`), so a
#                 spawn no longer moves the operator's selection. The workspace is still in
#                 the sidebar and its CLI is still the foreground process of its own surface.
#                 Because a cmux that does not know the flag may IGNORE it and take focus
#                 anyway (or fail), support is established FIRST
#                 (_wh_cmux_focus_option_supported) and a cmux that cannot be shown to
#                 support it is refused with exit 2 before anything is spawned. That refusal
#                 is reachable ONLY under this setting.
#   anything else → refused with exit 2 before anything is spawned.
#
#   SCOPE: read HERE, so it applies to the cmux adapter only. No other backend in this file
#   and no other adapter verb reads it, and neither does the opt-in legacy rollback arm
#   (src/session/open-session/legacy-spawn.ts, AIGENTRY_WH_LEGACY_SPAWN=1), which carries a
#   verbatim copy of the pre-seam command line. Setting it for a non-cmux backend has no
#   effect and is not an error.
_wh_cmux_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  # cmux --command sends text+Enter; telepty allow runs as the workspace's foreground process.
  # bash -c 'cd ... && exec ...' wrapper: cmux --cwd only affects workspace shell, not the
  # telepty-allow-wrapped CLI. Explicit cd inside wrapper guarantees claude inherits cwd (#311).
  # #926: cwd and sid go on ARGV and are read as "$1"/"$2" inside the single-quoted
  # script — never interpolated into it. They are ALSO %q-quoted, because --command is
  # TYPED INTO the workspace shell (text+Enter, above), so a bare append would still
  # word-split a cwd containing a space. cli_cmd stays unquoted deliberately: it is a
  # COMMAND LINE (`claude --model … --effort …`), not a value, and must word-split.
  local CMUX_BIN="${CMUX:-cmux}"
  local out ref q_cwd q_sid child restart_arg background=0 sup=0
  # Per-launch retry budget; 0 permits one child launch without automatic retries.
  # Refused before the spawn, so an invalid value never opens a workspace.
  case "${AIGENTRY_WORKER_AUTO_RESTART-1}" in
    1) restart_arg=' --auto-restart';;
    0) restart_arg='';;
    *) echo 'ERR AIGENTRY_WORKER_AUTO_RESTART must be 0 or 1' >&2; return 2;;
  esac
  # Background creation is OPT-IN. Resolved before any work, so an unreadable value cannot
  # half-open anything; 0/unset falls through to the original single call below.
  case "${AIGENTRY_CMUX_BACKGROUND_SPAWN-0}" in
    0) ;;
    1) background=1;;
    *) echo 'ERR AIGENTRY_CMUX_BACKGROUND_SPAWN must be 0 or 1' >&2; return 2;;
  esac
  printf -v q_cwd '%q' "$cwd"; printf -v q_sid '%q' "$sid"
  # One child command line, used by both arms, so the two argvs differ in nothing but the
  # opted-in `--focus false`. With AIGENTRY_WORKER_AUTO_RESTART unset or 1, $restart_arg is
  # ' --auto-restart' and this is byte-for-byte the string the single call used to build.
  child="bash -c 'cd \"\$1\" && exec telepty allow --id \"\$2\"$restart_arg $cli_cmd' _ $q_cwd $q_sid"
  if [ "$background" = 1 ]; then
    _wh_cmux_focus_option_supported "$CMUX_BIN" || sup=$?
    case "$sup" in
      0) ;;
      2) echo "ERR CMUX_FOCUS_PROBE_FAILED: '$CMUX_BIN --help' could not be read (it failed or printed nothing), so new-workspace --focus support is UNKNOWN, not absent. Refusing to spawn $sid in the background rather than guess — fix or unset AIGENTRY_CMUX_BACKGROUND_SPAWN for the default foreground launch." >&2; return 2;;
      *) echo "ERR CMUX_FOCUS_UNSUPPORTED: this cmux's top-level --help documents no 'new-workspace --focus <true|false>', and a cmux that does not know the option may ignore it (opening the workspace in front of you) or fail. Refusing to spawn $sid in the background (upgrade cmux if it predates the option, or unset AIGENTRY_CMUX_BACKGROUND_SPAWN for the default foreground launch)." >&2; return 2;;
    esac
    out=$("$CMUX_BIN" new-workspace --focus false --cwd "$cwd" --command "$child" 2>&1)
  else
    out=$("$CMUX_BIN" new-workspace --cwd "$cwd" --command "$child" 2>&1)
  fi
  ref=$(echo "$out" | grep -oE 'workspace:[0-9]+' | head -1)
  [ -z "$ref" ] && { echo "ERR cmux new-workspace failed: $out" >&2; return 2; }
  # title == sid (open-session.sh SID convention); rename to the stable handle.
  "$CMUX_BIN" rename-workspace --workspace "$ref" "$sid" >/dev/null 2>&1 || true
  # Readiness barrier (BUG-A, Rule 27): emit the ref ONLY once the pane surface can
  # accept `send-key`, so the daemon submit never races a not-yet-live socket.
  if ! _wh_cmux_wait_ready "$ref" "$CMUX_BIN"; then
    echo "ERR cmux workspace $ref pane not ready after ${CMUX_READY_TIMEOUT_MS:-10000}ms — surface cannot accept send-key (daemon submit would race 'Failed to write to socket'). Not returning a ref for a dead workspace." >&2
    "$CMUX_BIN" close-workspace --workspace "$ref" >/dev/null 2>&1 || true
    return 3
  fi
  # task 1304 r6 (F01, Q3): record the workspace's identity — its id and its one terminal
  # surface's id, as `cmux tree` answers for the ref just created — so later closes can
  # prove it. Unreadable: the open still succeeds, said once on stderr; the record then has
  # no cmux identity and close/prune need telepty's verified binding instead.
  if [ -n "${_WH_IDENT_FILE:-}" ]; then
    _wh_cmux_tree_probe "$ref" "" "" "$CMUX_BIN"
    if [ "$_WH_CX_STATE" = "present" ] && [ -n "$_WH_CX_SURFACE" ]; then
      printf 'cmux_workspace=%s\ncmux_surface=%s\n' "$_WH_CX_WS" "$_WH_CX_SURFACE" >> "$_WH_IDENT_FILE"
    else
      echo "WARN open: the workspace and surface ids of $ref could not be read from cmux tree ($_WH_CX_STATE) — $sid is recorded WITHOUT cmux identity, so close and prune will need telepty's verified binding (workspace, surface, owner tty) and refuse without it" >&2
    fi
  fi
  echo "$ref"
}

# -----------------------------------------------------------------------------
# warp adapter — Warp shows, tmux controls (task 1304 ADR D3)
# -----------------------------------------------------------------------------
# Warp exposes NO desktop CLI, AppleScript dictionary or IPC: its URI scheme can open a
# tab (warp://tab_config/<file stem>, in the active window) and nothing else. So a Warp
# worker runs inside its OWN tmux session and the Warp tab only attaches to it. Since
# task 1304 round 5 the LAYER creates that session (detached, by exact name, so an
# existing name is refused and never adopted), marks it with the open's attempt id
# (session option @aigentry_attempt) and records its identity (socket, server pid+start,
# session/window/pane ids); the tab's single command is
#   exec '<abs tmux>' -S '<socket>' attach-session -t '<$N>'
# — one line, no typed input. Every later verb proves the object first (_wh_tmux_probe):
#   - host_id   == the marker "telepty::<sid>" (also the tab title, used by focus only).
#   - tmux name == "aigentry-warp-<sid>" with '.' spelled %2E (tmux forbids '.' and ':').
#                  The name is only what tmux refuses to duplicate; it is never proof.
#   - ready     == a client is attached to the proven session.
#   - alive     == present → alive; gone (no server at the recorded socket, no such pane)
#                  → gone; anything unproven → INDETERMINATE→alive.
#   - close     == only a proven session is killed (by id, on the recorded socket); then
#                  the tab config and the pre-1304 sentinel go and the record becomes a
#                  tombstone. Measured on the Mac: Warp closes the tab when its tmux client
#                  exits, but the worker's `telepty allow` process can outlive the session.
#                  Ending that process and the registry entry is session-cleanup's job,
#                  not close's: close releases the SURFACE only, as cmux close does.
#   - list/prune== the warp RECORDS, each proven (never the name prefix; no GUI action).
#   - read      == tmux capture-pane -p of the RECORDED pane, after the proof.
#   - focus     == macOS Accessibility raise of the window whose title is EXACTLY the
#                  marker; a logged no-op where AX is unavailable.
# tmux is a REQUIREMENT of this adapter: without it `open` fails at once (exit 2) and
# leaves nothing behind — there is no silent fallback to an invisible worker.
AIGENTRY_WARP_SURFACE_DIR="${AIGENTRY_WARP_SURFACE_DIR:-$HOME/.aigentry/warp-surfaces}"
_WH_WARP_TMUX_PREFIX="aigentry-warp-"

# _wh_warp_sid_from_marker <marker> — recover sid from the "telepty::<sid>" marker.
_wh_warp_sid_from_marker() { printf '%s' "${1#telepty::}"; }

# _wh_warp_tmux_name <sid> — the tmux session name for a warp worker.
_wh_warp_tmux_name() { local sid="$1"; printf '%s%s' "$_WH_WARP_TMUX_PREFIX" "${sid//./%2E}"; }

# _wh_sq <value> — POSIX single-quoted shell word ('it'\''s'). Used for the pane command,
# which Warp hands to the user's login shell as one command LINE (no argv channel).
_wh_sq() { local s="$1" q="'\\''"; printf "'%s'" "${s//\'/$q}"; }

# _wh_toml_str <value> — a TOML basic string: backslash and double quote escaped, control
# characters as \n \t \r or \u00XX. Bytes >= 0x80 pass through, so UTF-8 (Hangul) stays
# readable. Runs in a C-locale subshell so the loop walks bytes, not characters.
_wh_toml_str() (
  LC_ALL=C
  s="$1"; out=""; i=0; n=${#s}
  while [ "$i" -lt "$n" ]; do
    c="${s:$i:1}"
    case "$c" in
      '\') out="$out\\\\" ;;
      '"') out="$out\\\"" ;;
      $'\n') out="$out\\n" ;;
      $'\t') out="$out\\t" ;;
      $'\r') out="$out\\r" ;;
      *)
        printf -v code '%d' "'$c"
        if { [ "$code" -ge 0 ] && [ "$code" -lt 32 ]; } || [ "$code" -eq 127 ]; then
          printf -v c '\\u%04X' "$code"
        fi
        out="$out$c" ;;
    esac
    i=$((i + 1))
  done
  printf '"%s"' "$out"
)

# _wh_tmux_answer_gone <tmux output> — 0 when tmux ANSWERED that the target does not exist
# (no such session/window, or no server on this socket: the sessions die with the server).
# Anything else — permission denied, an unknown message, silence — is not an answer.
_wh_tmux_answer_gone() {
  case "$1" in
    *"can't find session"*|*"can't find window"*|*"no server running"*) return 0 ;;
    *"error connecting to"*"(No such file or directory)"*|*"error connecting to"*"(Connection refused)"*) return 0 ;;
  esac
  return 1
}

# ── task 1304 r5: ownership PROOF for tmux objects (warp sessions, tmux windows) ──────
# One format reads everything an ownership check needs, from the pane this layer created:
# socket | server pid | server start | session id | window id | pane id | marker | attached.
# The marker is the user option @aigentry_attempt, set ON the tmux object at creation to
# the attempt id of the open that created it (warp: session option; tmux: window option).
_WH_TMUX_FMT='#{socket_path}|#{pid}|#{start_time}|#{session_id}|#{window_id}|#{pane_id}|#{@aigentry_attempt}|#{session_attached}'

# _wh_tmux_path — the absolute path of the tmux on PATH. Exit 1: not found; 2: found but
# not resolvable to an executable file (F11: a relative PATH entry is resolved, not refused).
_wh_tmux_path() {
  local p d
  p=$(command -v tmux 2>/dev/null) || return 1
  case "$p" in
    /*) ;;
    */*) d=$(cd "${p%/*}" 2>/dev/null && pwd -P) || return 2; p="$d/${p##*/}" ;;
    *) return 1 ;; # an alias/function/builtin named tmux is not an executable
  esac
  [ -f "$p" ] && [ -x "$p" ] || return 2
  printf '%s' "$p"
}

# _wh_tmux_parse_identity <format output> — set _WH_TI_* from one _WH_TMUX_FMT line.
_wh_tmux_parse_identity() {
  local pid start
  IFS='|' read -r _WH_TI_SOCKET pid start _WH_TI_SESSION _WH_TI_WINDOW _WH_TI_PANE _WH_TI_MARK _WH_TI_ATTACHED <<EOF
$1
EOF
  _WH_TI_SERVER="$pid:$start"
}

# _wh_tmux_probe — with a record loaded (_wh_record_read), re-read the recorded pane on the
# RECORDED socket and compare. Prints one of:
#   present  — same server incarnation, same session/window/pane ids, marker == attempt
#   gone     — tmux answered: no server at that socket, or no such pane
#   mismatch — something answers there but it is not this attempt's object (a restarted
#              server reusing ids, a marker that differs or is absent)
#   unproven — the record carries no tmux identity (v1, or an identity never read)
#   unknown  — tmux could not answer (missing binary, permission, unknown output)
# _wh_tmux_probe_set sets _WH_TP_STATE and _WH_TP_ATTACHED (attached clients when present)
# in the caller's shell; _wh_tmux_probe prints the state.
_wh_tmux_probe() { _wh_tmux_probe_set; printf '%s' "$_WH_TP_STATE"; }
_wh_tmux_probe_set() {
  local out
  _WH_TP_ATTACHED=0; _WH_TP_STATE=unknown
  if [ -z "$_WH_REC_TMUX_SOCKET" ] || [ -z "$_WH_REC_TMUX_PANE" ] || [ -z "$_WH_REC_ATTEMPT" ]; then
    _WH_TP_STATE=unproven; return 0
  fi
  command -v tmux >/dev/null 2>&1 || return 0
  if ! out=$(tmux -S "$_WH_REC_TMUX_SOCKET" display-message -p -t "$_WH_REC_TMUX_PANE" "$_WH_TMUX_FMT" 2>&1); then
    if _wh_tmux_answer_gone "$out" || case "$out" in *"can't find pane"*) true ;; *) false ;; esac; then
      _WH_TP_STATE=gone
    fi
    return 0
  fi
  _wh_tmux_parse_identity "$out"
  if [ "$_WH_TI_SERVER" = "$_WH_REC_TMUX_SERVER" ] && [ "$_WH_TI_SESSION" = "$_WH_REC_TMUX_SESSION" ] \
     && [ "$_WH_TI_WINDOW" = "$_WH_REC_TMUX_WINDOW" ] && [ "$_WH_TI_PANE" = "$_WH_REC_TMUX_PANE" ] \
     && [ "$_WH_TI_MARK" = "$_WH_REC_ATTEMPT" ]; then
    _WH_TP_STATE=present; _WH_TP_ATTACHED="${_WH_TI_ATTACHED:-0}"
  else
    _WH_TP_STATE=mismatch
  fi
}

# _wh_tmux_bind_identity <socket|""> <target> <-w|""> — set this attempt's marker (window or
# session option)
# on the object just created and append its identity to the open's ident file. Non-zero
# (nothing appended) when the marker cannot be set or read back.
_wh_tmux_bind_identity() {
  local sock="$1" target="$2" scope="$3" out
  local -a t=(tmux) o=(set-option)
  [ -n "${_WH_ATTEMPT:-}" ] || return 1
  [ -n "$sock" ] && t=(tmux -S "$sock")   # empty: the default server of this caller
  [ -n "$scope" ] && o=(set-option "$scope")
  "${t[@]}" "${o[@]}" -t "$target" @aigentry_attempt "$_WH_ATTEMPT" >/dev/null 2>&1 || return 1
  out=$("${t[@]}" display-message -p -t "$target" "$_WH_TMUX_FMT" 2>/dev/null) || return 1
  _wh_tmux_parse_identity "$out"
  [ "$_WH_TI_MARK" = "$_WH_ATTEMPT" ] && [ -n "$_WH_TI_PANE" ] || return 1
  [ -n "${_WH_IDENT_FILE:-}" ] || return 0
  printf 'tmux_socket=%s\ntmux_server=%s\ntmux_session=%s\ntmux_window=%s\ntmux_pane=%s\n' \
    "$_WH_TI_SOCKET" "$_WH_TI_SERVER" "$_WH_TI_SESSION" "$_WH_TI_WINDOW" "$_WH_TI_PANE" >> "$_WH_IDENT_FILE"
}

# _wh_tmux_own_target <session|window> — the caller's own tmux session/window id when the
# caller itself runs in a pane on the RECORDED socket; empty otherwise.
_wh_tmux_own_target() {
  local kind="$1" sock
  [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] || return 0
  sock="${TMUX%%,*}"
  [ "$sock" = "$_WH_REC_TMUX_SOCKET" ] || return 0
  if [ "$kind" = "session" ]; then
    tmux -S "$sock" display-message -p -t "$TMUX_PANE" '#{session_id}' 2>/dev/null || true
  else
    tmux -S "$sock" display-message -p -t "$TMUX_PANE" '#{window_id}' 2>/dev/null || true
  fi
}

# _wh_tmux_manual <warp|tmux> <sid> <handle> [socket] — r9 (R07): the command an operator
# runs by hand, after checking the object is the worker's, when the layer refuses to.
_wh_tmux_manual() {
  local sock=""
  [ -n "${4:-}" ] && sock=" -S $(_wh_sq "$4")" # r11 (N07): quoted, a quote in a value included
  if [ "$1" = "warp" ]; then
    printf "tmux%s kill-session -t %s" "$sock" "$(_wh_sq "=$(_wh_warp_tmux_name "$2")")"
  else
    printf "tmux%s kill-window -t %s" "$sock" "$(_wh_sq "$3")"
  fi
}

# _wh_tmux_release <adapter> <session|window> <label> — the ONE destructive tmux path
# (close, prune, open rollback): with the record loaded, kill the recorded object only
# after _wh_tmux_probe says present. 0 released or proven gone; 1 not proven ours (nothing
# killed, release UNCONFIRMED); 4 it is the caller's own (nothing killed).
_wh_tmux_release() {
  local adapter="$1" kind="$2" label="$3" state target own out manual old="a record whose open could not bind the tmux object"
  state=$(_wh_tmux_probe)
  manual=$(_wh_tmux_manual "$adapter" "$_WH_REC_SID" "$_WH_REC_HANDLE" "$_WH_REC_TMUX_SOCKET")
  case "$state" in
    gone) return 0 ;;
    present) ;;
    unproven)
      # r6 (residual 4), r11 (F06): a record without identity names what an operator runs,
      # after checking the object is the worker's, and the record file to remove then.
      [ "$_WH_REC_VER" = "v1" ] && old="a record from before task 1304 round 5"
      _wh_log "$adapter close REFUSED: $label is recorded without tmux identity ($old), so it cannot be proven to be this attempt's object — nothing was killed, release UNCONFIRMED; an operator closes it by hand after checking it: $manual, then removes the record $_WH_REC_FILE (wh_close_refused=unproven wh_close_status=unconfirmed wh_close_category=close-refused)"
      return 1 ;;
    *)
      _wh_log "$adapter close REFUSED: $label is not proven to be this attempt's object (tmux probe: $state) — nothing was killed, release UNCONFIRMED; if it is the worker's, an operator closes it by hand after checking it: $manual (wh_close_refused=unproven wh_close_status=unconfirmed wh_close_category=close-refused)"
      return 1 ;;
  esac
  if [ "$kind" = "session" ]; then target="$_WH_REC_TMUX_SESSION"; else target="$_WH_REC_TMUX_WINDOW"; fi
  own=$(_wh_tmux_own_target "$kind")
  if [ -n "$own" ] && [ "$own" = "$target" ]; then
    _wh_log "close REFUSED: $label is the surface this process runs in (adapter=$adapter) — nothing was closed (wh_close_refused=own-surface wh_close_category=close-refused)"
    return 4
  fi
  if out=$(tmux -S "$_WH_REC_TMUX_SOCKET" "kill-$kind" -t "$target" 2>&1); then return 0; fi
  [ "$(_wh_tmux_probe)" = "gone" ] && return 0
  _wh_log "$adapter close: kill-$kind failed for $label and it was not proven gone — release UNCONFIRMED (wh_close_status=unconfirmed wh_close_category=$(_wh_fail_category "$out"))"
  return 1
}

# _wh_warp_can_uiscript — 0 if macOS + osascript present (UI-scripting possible).
# AX-permission denial surfaces later as a non-zero osascript exit (degrade).
_wh_warp_can_uiscript() {
  [ "$(uname -s)" = "Darwin" ] || return 1
  command -v osascript >/dev/null 2>&1 || return 1
  return 0
}

# _wh_warp_raise_window <marker> — best-effort: activate Warp and AXRaise the window whose
# title IS <marker> (exact: `telepty::w-1` must never raise `telepty::w-10`). marker passed
# as argv (no string-interp into AppleScript → injection-safe). 0 raised, non-zero
# not-found/denied. Focus is the only Accessibility use left in this adapter.
_wh_warp_raise_window() {
  local marker="$1"
  osascript - "$marker" >/dev/null 2>&1 <<'OSA'
on run argv
  set marker to item 1 of argv
  tell application "Warp" to activate
  delay 0.3
  tell application "System Events"
    set procs to (every process whose name is "Warp" or name is "stable")
    repeat with p in procs
      try
        repeat with w in (windows of p)
          if (name of w as string) is marker then
            perform action "AXRaise" of w
            return true
          end if
        end repeat
      end try
    end repeat
  end tell
  error "window not found"
end run
OSA
}

# _wh_warp_tab_config_dir — resolve the Warp tab_config directory (ADR §5 D5
# path). Single source so the spawn-time WRITER (_wh_warp_open) and its GC dual
# (_wh_warp_rm_tab_config) can never disagree on the path. AIGENTRY_WARP_TAB_CONFIG_DIR
# overrides for hermetic tests (mirrors AIGENTRY_WARP_SURFACE_DIR). Non-zero on an
# OS with no documented Warp tab_config location.
_wh_warp_tab_config_dir() {
  if [ -n "${AIGENTRY_WARP_TAB_CONFIG_DIR:-}" ]; then
    printf '%s' "$AIGENTRY_WARP_TAB_CONFIG_DIR"; return 0
  fi
  case "$(uname -s)" in
    Darwin) printf '%s' "$HOME/.warp/tab_configs" ;;
    Linux)  printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/warp-terminal/tab_configs" ;;
    *)      return 1 ;;
  esac
}

# _wh_warp_rm_tab_config <sid> — remove the spawn-written "telepty-<sid>.toml". Only a
# regular file with the generated header and this session's marker qualifies.
_wh_warp_rm_tab_config() {
  local sid="$1" dir toml banner name title
  _wh_safe_sid "$sid" || return 0
  dir=$(_wh_warp_tab_config_dir) || return 0
  toml="$dir/telepty-$sid.toml"
  [ -f "$toml" ] && [ ! -L "$toml" ] || return 0
  {
    IFS= read -r banner && IFS= read -r name && IFS= read -r title
  } < "$toml" 2>/dev/null || return 0
  [ "$banner" = '# aigentry warp tab_config - generated by _wh_warp_open (task 1304 ADR D3/D5)' ] &&
    [ "$name" = "name = \"telepty::$sid\"" ] &&
    [ "$title" = "title = \"telepty::$sid\"" ] || return 0
  rm -f "$toml" 2>/dev/null || true
}

# _wh_warp_lookup <sid> [info] — task 1304 r5 (F02): ONLY the handle this layer recorded
# for <sid> (live record or tombstone), never a telepty-provided marker and never a
# synthesized one: a handle that no record proves is no handle.
_wh_warp_lookup() {
  local sid="${1:-}"
  _wh_record_load_sid "$sid" || return 0
  [ "$_WH_REC_ADAPTER" = "warp" ] && [ "$_WH_REC_STATE" != "pending" ] && printf '%s' "$_WH_REC_HANDLE"
  return 0
}

# _wh_warp_close <marker> — release the worker's tmux session, only with proof (r5).
# 0 released or proven gone; 1 no record / not proven ours (nothing killed); 4 own surface.
_wh_warp_close() {
  local marker="$1" sid rc
  [ -z "$marker" ] && return 0
  sid=$(_wh_warp_sid_from_marker "$marker")
  if ! _wh_record_find warp "$marker"; then
    _wh_log "warp close REFUSED: no record of this layer proves '$marker' — nothing was killed, release UNCONFIRMED; if it is the worker's, an operator closes it by hand after checking it: $(_wh_tmux_manual warp "$sid" "$marker") (wh_close_refused=unproven wh_close_status=unconfirmed wh_close_category=close-refused)"
    return 1
  fi
  if [ "$_WH_REC_STATE" = "pending" ]; then
    _wh_log "warp close REFUSED: $marker is still being opened (attempt $_WH_REC_ATTEMPT) — nothing was killed, release UNCONFIRMED; if no open of it is running, an operator closes it by hand after checking it: $(_wh_tmux_manual warp "$sid" "$marker") (wh_close_refused=unproven wh_close_status=unconfirmed)"
    return 1
  fi
  command -v tmux >/dev/null 2>&1 || {
    _wh_log "warp close REFUSED: tmux is not on this caller's PATH, so $marker cannot be released — release UNCONFIRMED; an operator closes it by hand where tmux runs: $(_wh_tmux_manual warp "$sid" "$marker" "$_WH_REC_TMUX_SOCKET") (wh_close_refused=unproven wh_close_status=unconfirmed)"
    return 1; }
  _wh_tmux_release warp session "$marker"; rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  rm -f "$AIGENTRY_WARP_SURFACE_DIR/$sid.live" 2>/dev/null || true # pre-1304 sentinel, if any
  _wh_warp_rm_tab_config "$sid"
  _wh_record_mutate "$_WH_REC_SID" "$_WH_REC_ATTEMPT" tombstone
  return 0
}

_wh_warp_alive() {
  local marker="$1" state
  [ -z "$marker" ] && return 1
  _wh_record_find warp "$marker" || return 0 # no proof either way → INDETERMINATE→alive
  state=$(_wh_tmux_probe)
  case "$state" in
    gone) return 1 ;;
    present) return 0 ;;
    *) _wh_log "warp alive: $marker not proven (tmux probe: $state) — INDETERMINATE, answering alive"; return 0 ;;
  esac
}

# _wh_warp_list_ids — the recorded warp handles whose session is proven present (r5).
_wh_warp_list_ids() {
  _wh_recorded_each warp _wh_list_if_present
  return 0
}

_wh_warp_focus() {
  local marker="$1"
  [ -z "$marker" ] && return 0
  if ! _wh_warp_can_uiscript; then
    echo "[workspace-host] warp focus no-op (UI-scripting unavailable): $marker" >&2
    return 0
  fi
  if ! _wh_warp_raise_window "$marker"; then
    # Never guess a blind Cmd+N index — a wrong index switches the user's tab
    # (design §7.2). No addressable focus → no-op.
    echo "[workspace-host] warp focus: window '$marker' not found; no-op (no blind index)" >&2
  fi
  return 0
}

# _wh_warp_prune_orphans <live_ids_csv> <protected_refs_csv> — r5 (F02/F08): walks the
# warp RECORDS, never tmux names; a session closes only through the proven release.
_wh_warp_prune_orphans() { _wh_recorded_prune warp "${1:-}" "${2:-}"; }

# Warp has no status CLI → status degrades to a no-op (§17).
_wh_warp_set_status()    { return 0; }
_wh_warp_clear_status()  { return 0; }

# _wh_warp_read_screen <marker|sid> — the current viewport of the RECORDED pane on the
# RECORDED socket, after the ownership probe (r5 F04/F05). Non-zero when not proven.
_wh_warp_read_screen() {
  local key="${1:-}" state
  case "$key" in telepty::*) ;; *) key="telepty::$key" ;; esac
  _wh_record_find warp "$key" || { _wh_log "warp read_screen: no record proves $key"; return 1; }
  state=$(_wh_tmux_probe)
  [ "$state" = "present" ] || { _wh_log "warp read_screen: $key not proven (tmux probe: $state)"; return 1; }
  tmux -S "$_WH_REC_TMUX_SOCKET" capture-pane -p -t "$_WH_REC_TMUX_PANE"
}

# _wh_warp_ready_attestation — capability metadata (§12 BC2). wh_open's gate proves the
# worker's tmux session exists, a process-level fact; the surface itself is read by
# dispatch readiness through wh_read_screen (capture-pane), not by this gate.
_wh_warp_ready_attestation() { printf 'process'; }

# _wh_warp_write_tab_config <staged_file> <marker> <cwd> <pane_cmd> — write the documented Warp
# tab config schema (ADR D5): top-level name + title, one [[panes]] with id, type =
# "terminal", directory and commands = [<one shell line>], every value a TOML basic string
# (_wh_toml_str), so a cwd with a space, an apostrophe, a double quote, a backslash or
# Hangul stays one value and can never add a key.
_wh_warp_write_tab_config() {
  local toml="$1" marker="$2" cwd="$3" pane_cmd="$4"
  {
    printf '# aigentry warp tab_config - generated by _wh_warp_open (task 1304 ADR D3/D5)\n' &&
    printf 'name = %s\n' "$(_wh_toml_str "$marker")" &&
    printf 'title = %s\n\n' "$(_wh_toml_str "$marker")" &&
    printf '[[panes]]\n' &&
    printf 'id = "main"\n' &&
    printf 'type = "terminal"\n' &&
    printf 'directory = %s\n' "$(_wh_toml_str "$cwd")" &&
    printf 'commands = [%s]\n' "$(_wh_toml_str "$pane_cmd")"
  } > "$toml" 2>/dev/null || return 1
  return 0
}

# _wh_warp_deeplink_open <config_name> — open the surface via the `warp://`
# deeplink (ADR §5 D5 step 3 — the call site G5 says is missing). macOS open(1)
# / Linux xdg-open. Non-zero when no opener is available.
_wh_warp_deeplink_open() {
  local name="$1" opener
  case "$(uname -s)" in
    Darwin) opener="open" ;;
    Linux)  opener="xdg-open" ;;
    *)      return 1 ;;
  esac
  command -v "$opener" >/dev/null 2>&1 || return 1
  "$opener" "warp://tab_config/$name" >/dev/null 2>&1
}

# _wh_warp_wait_ready — with this attempt's record identity loaded: poll up to
# WARP_READY_TIMEOUT_MS until a client is ATTACHED to the proven session (the Warp tab ran
# its attach command). Prints the last probe state; 0 attached, 1 not observed in time.
_wh_warp_wait_ready() {
  local timeout_ms="${WARP_READY_TIMEOUT_MS:-10000}"
  local interval_ms="${WARP_READY_INTERVAL_MS:-200}"
  local interval_s; interval_s=$(awk -v ms="$interval_ms" 'BEGIN{printf "%.3f", ms/1000}')
  local max_iters=$(( timeout_ms / interval_ms )); [ "$max_iters" -lt 1 ] && max_iters=1
  local i=0 state=unknown
  while [ "$i" -lt "$max_iters" ]; do
    _wh_tmux_probe_set; state="$_WH_TP_STATE"
    if [ "$state" = "present" ] && [ "${_WH_TP_ATTACHED:-0}" -ge 1 ] 2>/dev/null; then
      printf '%s' "$state"; return 0
    fi
    i=$((i+1))
    sleep "$interval_s"
  done
  printf '%s' "$state"
  return 1
}

# _wh_warp_open <sid> <cwd> <cli_cmd> — r5 (F03): the LAYER creates the worker's tmux
# session DETACHED, by exact name, so tmux refuses a name that already exists (a session
# this attempt did not create is never adopted), marks it with this attempt's id, records
# its identity, and only then opens a Warp tab whose single pane command is
#   exec '<abs tmux>' -S '<socket>' attach-session -t '<$N>'
# — one shell line, no typed input, addressing the exact session id on the exact socket.
# Ready = a client is attached to that proven session. Exit contract:
#   0  → marker "telepty::<sid>" printed (the record holds the session identity).
#   2  → nothing of ours left running: tmux not found / not resolvable; bad
#        AIGENTRY_WORKER_AUTO_RESTART; a sid that cannot name a file; no tab_config path;
#        a tmux session of that name already exists (left alone); the marker could not be
#        set (the session just created is killed); the tab config could not be written or
#        the opener exited non-zero (whether Warp opened a tab is then UNKNOWN; the
#        session is killed, which also ends any tab attached to it).
#   3  → no client attached in time; the proven session is killed, no marker emitted.
_wh_warp_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  local marker="telepty::$sid" tmux_bin trc=0 restart_arg tcdir toml name wrapper pane out state
  tmux_bin=$(_wh_tmux_path) || trc=$?
  case "$trc" in
    0) ;;
    2) echo "ERR warp adapter: the tmux found on PATH ($(command -v tmux 2>/dev/null)) does not resolve to an executable file — fix PATH, or choose another adapter with AIGENTRY_WORKSPACE_HOST; nothing was opened" >&2
       return 2 ;;
    *) echo "ERR warp adapter needs tmux, which is not on PATH (a Warp worker runs in its own tmux session that the Warp tab attaches to): install tmux, or choose another adapter with AIGENTRY_WORKSPACE_HOST — nothing was opened" >&2
       return 2 ;;
  esac
  case "${AIGENTRY_WORKER_AUTO_RESTART-1}" in
    1) restart_arg=' --auto-restart';;
    0) restart_arg='';;
    *) echo 'ERR AIGENTRY_WORKER_AUTO_RESTART must be 0 or 1' >&2; return 2;;
  esac
  if ! _wh_safe_sid "$sid"; then
    echo "ERR warp wh_open: the sid names the tab config file and the tmux session, so it must match [A-Za-z0-9][A-Za-z0-9._-]* — nothing was opened" >&2
    return 2
  fi
  tcdir=$(_wh_warp_tab_config_dir) || {
    echo "[workspace-host] warp wh_open: UNSUPPORTED — no Warp tab_config path on $(uname -s)" >&2
    return 2
  }
  toml="$tcdir/telepty-$sid.toml"
  name=$(_wh_warp_tmux_name "$sid")
  wrapper="$(_wh_foreign_env_scrub tmux) telepty allow --id $(_wh_sq "$sid")$restart_arg $cli_cmd"

  # 1. create, detached and by exact name: tmux itself refuses an existing name.
  if ! out=$("$tmux_bin" new-session -d -s "$name" -c "$cwd" -P -F "$_WH_TMUX_FMT" "$wrapper" 2>&1); then
    echo "ERR warp wh_open: tmux did not create session $name (it may already exist; an existing session is never adopted) — nothing was opened by this attempt (wh_open_category=$(_wh_fail_category "$out"))" >&2
    return 2
  fi
  _wh_tmux_parse_identity "$out"
  local sock="$_WH_TI_SOCKET" sess="$_WH_TI_SESSION"
  # 2. mark it with this attempt and record its identity (the ident file wh_open stores).
  if [ -z "$sock" ] || [ -z "$sess" ] || ! _wh_tmux_bind_identity "$sock" "$sess" ""; then
    echo "ERR warp wh_open: session $name was created but this attempt's marker could not be set or read back — killing exactly what was created; nothing is left running" >&2
    [ -n "$sock" ] && [ -n "$sess" ] && "$tmux_bin" -S "$sock" kill-session -t "$sess" >/dev/null 2>&1
    return 2
  fi
  # the probe below reads the identity this attempt just bound
  _WH_REC_TMUX_SOCKET="$_WH_TI_SOCKET"; _WH_REC_TMUX_SERVER="$_WH_TI_SERVER"
  _WH_REC_TMUX_SESSION="$_WH_TI_SESSION"; _WH_REC_TMUX_WINDOW="$_WH_TI_WINDOW"
  _WH_REC_TMUX_PANE="$_WH_TI_PANE"; _WH_REC_ATTEMPT="$_WH_ATTEMPT"
  # 3. the tab: one pane command attaching to the exact session id on the exact socket.
  pane="exec $(_wh_sq "$tmux_bin") -S $(_wh_sq "$sock") attach-session -t $(_wh_sq "$sess")"
  local stage="" staged tab_config_created=0 rc=0
  # Link into the directory by basename. The atomic link refuses any existing leaf,
  # including symlinks, directories and special files. Write through our private name.
  if mkdir -p "$tcdir" 2>/dev/null &&
     stage=$(mktemp -d "$tcdir/.telepty-tab.XXXXXXXXXX" 2>/dev/null); then
    staged="$stage/${toml##*/}"
    if (: > "$staged") 2>/dev/null && ln "$staged" "$tcdir/." 2>/dev/null; then
      tab_config_created=1
    fi
  fi
  if [ "$tab_config_created" -eq 0 ] && { [ -e "$toml" ] || [ -L "$toml" ]; }; then
    echo "ERR warp wh_open: tab_config already exists at $toml — nothing was overwritten" >&2
    rc=2
  elif [ "$tab_config_created" -eq 0 ] || ! _wh_warp_write_tab_config "$staged" "$marker" "$cwd" "$pane"; then
    echo "[workspace-host] warp wh_open: failed to write tab_config $toml — killing this attempt's session $sess" >&2
    rc=2
  elif ! _wh_warp_deeplink_open "telepty-$sid"; then
    echo "[workspace-host] warp wh_open: the Warp opener (open/xdg-open) exited non-zero or is missing — whether a tab opened is UNKNOWN; killing this attempt's session $sess (which also ends any tab attached to it)" >&2
    rc=2
  elif ! state=$(_wh_warp_wait_ready); then # 4. ready = a client is attached to the proven session.
    echo "[workspace-host] warp wh_open: no client attached to session $sess within ${WARP_READY_TIMEOUT_MS:-10000}ms (last tmux probe: $state) — killing this attempt's session only; no handle emitted." >&2
    rc=3
  fi
  if [ "$rc" -ne 0 ]; then
    if [ "$tab_config_created" -eq 1 ] && [ ! -L "$toml" ] && [ "$toml" -ef "$staged" ]; then
      rm -f "$toml" 2>/dev/null || true
    fi
    _wh_tmux_release warp session "$marker" >/dev/null 2>&1
  fi
  if [ -n "$stage" ]; then
    rm -f "$staged" 2>/dev/null || true
    rmdir "$stage" 2>/dev/null || true
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$marker"
}

# -----------------------------------------------------------------------------
# legacy terminal spawn adapters — aterm / tmux / wezterm / iterm (#608 Phase 3).
# Each _wh_<term>_open is the inline open-session.sh:open_in_terminal() spawn branch
# moved 1:1 (byte-equivalent — current behavior preserved, Rule 29). aterm/wezterm/iterm
# are SPAWN-only adapters: lifecycle verbs (lookup/close/alive/...) for them keep the
# default rule. tmux is not (task 1304 D3): its open returns the new window's id, and
# lookup/alive/close/list_ids/read_screen address that window. They consume platform.sh
# primitives (platform::spawn_*), sourced by the caller (open-session.sh) and by
# the Tier-1 contract tests; cmux/warp/headless paths never touch them.
#
# BC3 tier classification (declared per the §12 BC3 gate; mirrored in the contract
# tests): Tier 1 = full-lifecycle-IPC host (queryable/ready-gateable surface) —
# cmux, tmux, wezterm, iterm. Tier 2 = fire-and-forget spawn (no surface-ready
# proof) — aterm, warp, headless (the ghostty/generic daemon fold). The 1:1 move
# adds NO ready-gate to tmux/wezterm/iterm (none existed in the legacy branches),
# so their ready_attestation is honestly `none` (BC2 / §13) — the Tier-1 label is
# the capability ceiling (these hosts CAN be ready-gated), not a claim of one today.

# _wh_fallback_spawn <sid> <cwd> <cli_cmd> — shared spawn fallback when a preferred
# terminal CLI is unavailable (moved 1:1 from open-session.sh:fallback_spawn).
# tmux window if inside a tmux session, else a daemon PTY with attach instructions.
# Goes through platform.sh (Rule 26) so a Windows backend can satisfy the tmux
# branch natively. Caller must have sourced platform.sh (open-session.sh does).
_wh_fallback_spawn() {
  local _sid="$1" _cwd="$2" _cli_cmd="$3"
  # #926: this function is the reason the fix could not stop at cmux/warp/aterm —
  # it is where EVERY other adapter lands when its terminal CLI is missing, so the
  # hole here survives a fix everywhere else by the user simply not having cmux.
  local _q_sid; printf -v _q_sid '%q' "$_sid"
  if command -v tmux >/dev/null 2>&1 && platform::has_tmux_session; then
    # cwd is NOT in this string: platform::spawn_tmux_window takes it as its own
    # argument and hands it to `tmux new-window -c "$cwd"` — argv, never shell text.
    # The sid IS in it, because tmux runs the 3rd argument through a shell and the
    # signature offers no argv channel for it; `%q` is that guarantee here (a real
    # shell parses it, so there is no second parser to fight — unlike iTerm).
    # task 1304: spawn_tmux_window now prints the new window's id; this branch keeps
    # handing back the sid, so that id is discarded here rather than doubling stdout.
    local _out _id
    _out=$(platform::spawn_tmux_window "$_sid" "$_cwd" "$(_wh_foreign_env_scrub tmux) telepty allow --id $_q_sid --auto-restart $_cli_cmd")
    # #1303: a spawn that did not happen hands back NO handle — _wh_iterm_open's contract (2).
    local _rc=$?
    [ "$_rc" -eq 0 ] || { echo "ERR tmux spawn failed (rc=$_rc) — the spawn command did not confirm success, so no handle is returned" >&2; return 2; }
    # task 1304 r5 (F07): the worker really runs in tmux, so tmux is what gets recorded,
    # with its real window id and this attempt's marker; stdout keeps handing back the sid.
    _id=$(printf '%s\n' "$_out" | grep -E '^@[0-9]+$' | tail -n 1)
    if [ -n "$_id" ] && [ -n "${_WH_IDENT_FILE:-}" ] && _wh_tmux_bind_identity "${TMUX:+${TMUX%%,*}}" "$_id" -w; then
      printf 'adapter=tmux\nhandle=%s\n' "$_id" >> "$_WH_IDENT_FILE"
    elif [ -n "${_WH_IDENT_FILE:-}" ]; then
      _wh_log "fallback: the tmux window could not be bound to this attempt — it is recorded as adapter=tmux without proof, so close/read will refuse it"
      printf 'adapter=tmux\nhandle=%s\n' "${_id:-$_sid}" >> "$_WH_IDENT_FILE"
    fi
    echo "$_sid"
  else
    # `telepty spawn -- …` execs its argv directly, so this takes the true argv
    # shape and needs no quoting pass at all.
    local _scrub; _scrub=$(_wh_foreign_env_scrub none)
    telepty spawn --id "$_sid" -- bash -c "cd \"\$1\" && exec $_scrub $_cli_cmd" _ "$_cwd" >/dev/null
    # #1303: same contract — a failed daemon spawn returns 2 with no handle and no attach hint.
    local _rc=$?
    [ "$_rc" -eq 0 ] || { echo "ERR telepty spawn failed (rc=$_rc) — the spawn command did not confirm success, so no handle is returned" >&2; return 2; }
    echo "⚠️  Session spawned as daemon (no visible terminal). Attach: telepty attach $_sid" >&2
    echo "$_sid"
  fi
}

# _wh_aterm_open <sid> <cwd> <cli_cmd> — aterm new-session, else fallback (Tier 2).
# bash -c wrapper for cwd propagation into claude (#311).
_wh_aterm_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  # #926: same shape as _wh_cmux_open — --cmd is shell text, so cwd and sid go on
  # argv, %q-quoted; cli_cmd stays unquoted because it is a command line.
  local q_cwd q_sid
  printf -v q_cwd '%q' "$cwd"; printf -v q_sid '%q' "$sid"
  if command -v aterm >/dev/null 2>&1 \
    && aterm new-session --cwd "$cwd" --cmd "$(_wh_foreign_env_scrub aterm) bash -c 'cd \"\$1\" && exec telepty allow --id \"\$2\" --auto-restart $cli_cmd' _ $q_cwd $q_sid" 2>/dev/null; then
    echo "$sid"
  else
    _wh_fallback_spawn "$sid" "$cwd" "$cli_cmd"
  fi
}

# _wh_tmux_open <sid> <cwd> <cli_cmd> — tmux new-window via platform:: (Tier 1). The
# handle is the window id (`@N`); r5: the window is also marked with this attempt's id and
# its socket / server incarnation / session / pane are recorded, so every later verb can
# prove it is still this attempt's window (a window id alone is only unique per server).
_wh_tmux_open() {
  local sid="$1" cwd="$2" cli_cmd="$3" out id
  # #926: see _wh_fallback_spawn's tmux branch — cwd never enters this string, the
  # sid is %q-quoted because spawn_tmux_window's 3rd argument is shell text.
  local q_sid; printf -v q_sid '%q' "$sid"
  out=$(platform::spawn_tmux_window "$sid" "$cwd" "$(_wh_foreign_env_scrub tmux) telepty allow --id $q_sid --auto-restart $cli_cmd")
  # #1303: a spawn that did not happen hands back NO handle — _wh_iterm_open's contract (2).
  local rc=$?
  [ "$rc" -eq 0 ] || { echo "ERR tmux spawn failed (rc=$rc) — the spawn command did not confirm success, so no handle is returned" >&2; return 2; }
  id=$(printf '%s\n' "$out" | grep -E '^@[0-9]+$' | tail -n 1)
  [ -n "$id" ] || { echo "ERR tmux new-window printed no window id — no handle to return (a window named $sid may exist)" >&2; return 2; }
  if ! _wh_tmux_bind_identity "${TMUX:+${TMUX%%,*}}" "$id" -w; then
    _wh_log "tmux open: window $id could not be bound to this attempt (marker/identity unreadable) — it is recorded without proof, so close/read/alive will refuse or answer indeterminate"
  fi
  echo "$id"
}

# tmux lifecycle on the RECORDED window (r5): every verb loads the record and proves the
# window (server incarnation, ids, marker) before acting or answering.
_wh_tmux_lookup() {
  _wh_record_load_sid "${1:-}" || return 0
  [ "$_WH_REC_ADAPTER" = "tmux" ] && [ "$_WH_REC_STATE" != "pending" ] && printf '%s' "$_WH_REC_HANDLE"
  return 0
}

_wh_tmux_alive() {
  local id="$1" state
  _wh_record_find tmux "$id" || return 0 # no proof either way → INDETERMINATE→alive
  state=$(_wh_tmux_probe)
  case "$state" in
    gone) return 1 ;;
    present) return 0 ;;
    *) _wh_log "tmux alive: $id not proven (tmux probe: $state) — INDETERMINATE, answering alive"; return 0 ;;
  esac
}

_wh_tmux_close() {
  local id="$1" rc
  [ -z "$id" ] && return 0
  if ! _wh_record_find tmux "$id"; then
    _wh_log "tmux close REFUSED: no record of this layer proves '$id' (or several do) — nothing was killed, release UNCONFIRMED; if it is the worker's, an operator closes it by hand after checking it: $(_wh_tmux_manual tmux "" "$id") (wh_close_refused=unproven wh_close_status=unconfirmed wh_close_category=close-refused)"
    return 1
  fi
  command -v tmux >/dev/null 2>&1 || { _wh_log "tmux close REFUSED: tmux is not on this caller's PATH, so $id cannot be released — release UNCONFIRMED; an operator closes it by hand where tmux runs: $(_wh_tmux_manual tmux "" "$id" "$_WH_REC_TMUX_SOCKET") (wh_close_refused=unproven wh_close_status=unconfirmed)"; return 1; }
  _wh_tmux_release tmux window "$id"; rc=$?
  [ "$rc" -eq 0 ] && _wh_record_mutate "$_WH_REC_SID" "$_WH_REC_ATTEMPT" tombstone
  return "$rc"
}

# _wh_tmux_list_ids — the recorded tmux handles whose window is proven present.
_wh_tmux_list_ids() {
  _wh_recorded_each tmux _wh_list_if_present
  return 0
}

# _wh_tmux_prune_orphans <live_ids_csv> <protected_refs_csv> — r5 (F08): walks the tmux
# RECORDS; a window closes only through the proven release.
_wh_tmux_prune_orphans() { _wh_recorded_prune tmux "${1:-}" "${2:-}"; }

_wh_tmux_read_screen() {
  local id="$1" state
  _wh_record_find tmux "$id" || { _wh_log "tmux read_screen: no record proves $id"; return 1; }
  state=$(_wh_tmux_probe)
  [ "$state" = "present" ] || { _wh_log "tmux read_screen: $id not proven (tmux probe: $state)"; return 1; }
  tmux -S "$_WH_REC_TMUX_SOCKET" capture-pane -p -t "$_WH_REC_TMUX_PANE"
}

# _wh_wezterm_open <sid> <cwd> <cli_cmd> — wezterm cli spawn, else fallback (Tier 1).
# Explicit cd inside bash -c guarantees cwd propagation into claude (#311).
_wh_wezterm_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  if command -v wezterm >/dev/null 2>&1; then
    # #926: `wezterm cli spawn -- …` execs its argv directly (no shell re-parse),
    # so cwd and sid go on argv as-is — no %q pass needed.
    local scrub; scrub=$(_wh_foreign_env_scrub wezterm)
    wezterm cli spawn --cwd "$cwd" -- bash -c "cd \"\$1\" && exec $scrub telepty allow --id \"\$2\" --auto-restart $cli_cmd" _ "$cwd" "$sid" >/dev/null
    # #1303: a spawn that did not happen hands back NO handle — _wh_iterm_open's contract (2).
    local rc=$?
    [ "$rc" -eq 0 ] || { echo "ERR wezterm spawn failed (rc=$rc) — the spawn command did not confirm success, so no handle is returned" >&2; return 2; }
    echo "$sid"
  else
    _wh_fallback_spawn "$sid" "$cwd" "$cli_cmd"
  fi
}

# _wh_iterm_open <sid> <cwd> <cli_cmd> — iTerm tab via platform:: AppleScript (Tier 1).
# Legacy contract: spawn failure → exit 2 (here: return 2, no handle).
_wh_iterm_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  # #926: the fix for this arm is in platform::spawn_iterm_tab, NOT here, and that is
  # the point. cwd/cmd used to be interpolated into an AppleScript literal that iTerm
  # then typed into a shell — TWO parsers — so no amount of quoting at THIS call site
  # could be right for both grammars (measured: `printf %q` makes osascript reject an
  # ordinary path with a space, and its `\"` still unescapes into a live payload).
  # Rule 26: the OS primitive owns its own quoting, so platform-unix.sh takes both
  # values on argv and applies `quoted form of` to the cwd there.
  #
  # What is left here is the ordinary thing every other adapter does: %q the SID,
  # because it is a value inside a command LINE, while cli_cmd stays unquoted because
  # it IS the command line and must word-split.
  local q_sid; printf -v q_sid '%q' "$sid"
  platform::spawn_iterm_tab "$cwd" "$(_wh_foreign_env_scrub iterm) telepty allow --id $q_sid --auto-restart $cli_cmd" \
    || { echo "ERR iTerm spawn failed" >&2; return 2; }
  echo "$sid"
}

# ready_attestation declarations (BC2): the byte-equivalent moves carry no ready-gate
# → none. A declared FIELD per adapter, not a 10th verb (9-verb boundary invariant).
_wh_aterm_ready_attestation()   { printf 'none'; }
_wh_tmux_ready_attestation()    { printf 'none'; }
_wh_wezterm_ready_attestation() { printf 'none'; }
_wh_iterm_ready_attestation()   { printf 'none'; }

# -----------------------------------------------------------------------------
# headless adapter (no-op — for CI/docker/windows-terminal/zellij stubs)
# -----------------------------------------------------------------------------
# _wh_headless_open <sid> <cwd> <cli_cmd> — daemon-PTY spawn with attach instructions
# (Tier 2; moved 1:1 from open-session.sh's `ghostty|generic|*` branch — the generic
# fallback, ADR §7 Phase 3 "generic→headless adapter"). No visible UI surface.
_wh_headless_open() {
  local sid="$1" cwd="$2" cli_cmd="$3"
  # #926: argv shape — `telepty spawn -- …` execs its argv directly.
  local scrub; scrub=$(_wh_foreign_env_scrub none)
  telepty spawn --id "$sid" -- bash -c "cd \"\$1\" && exec $scrub $cli_cmd" _ "$cwd" >/dev/null
  # #1303: a spawn that did not happen hands back NO handle — _wh_iterm_open's contract (2).
  local rc=$?
  [ "$rc" -eq 0 ] || { echo "ERR telepty spawn failed (rc=$rc) — the spawn command did not confirm success, so no handle is returned" >&2; return 2; }
  echo "⚠️  Session spawned as daemon (headless: no spawn-tab CLI)." >&2
  echo "    Attach via: telepty attach $sid" >&2
  echo "$sid"
}
_wh_headless_ready_attestation() { printf 'none'; }
_wh_headless_lookup()        { echo ""; }
_wh_headless_close()         { return 0; }
_wh_headless_alive()         { return 0; } # no host to ask → INDETERMINATE→alive (task 1304 D5, INV-17)
_wh_headless_list_ids()      { :; }
_wh_headless_focus()         { return 0; }
_wh_headless_prune_orphans() { echo 0; return 0; }
_wh_headless_set_status()    { return 0; }
_wh_headless_clear_status()  { return 0; }

# -----------------------------------------------------------------------------
# agent metadata on non-cmux hosts (#1162 G2c) — explicit, labelled unsupported
# -----------------------------------------------------------------------------
# Only cmux has a per-surface agent-metadata transport. Every other adapter answers
# 20 with a generated line — a truthful `unsupported`, not parity and not a no-op
# success (a 0 here would claim a pill that was never drawn).
_wh_agent_meta_unsupported() {
  local adapter="$1" verb="$2"
  _wh_log "agent-meta $verb: UNSUPPORTED — adapter=$adapter has no agent-metadata transport (rc=20)"
  [ "$verb" = "caps" ] && printf 'agent_meta caps=unsupported adapter=%s reason=not-implemented\n' "$adapter"
  return 20
}
_wh_warp_agent_meta_caps()      { _wh_agent_meta_unsupported warp caps; }
_wh_warp_agent_meta_set()       { _wh_agent_meta_unsupported warp set; }
_wh_warp_agent_meta_clear()     { _wh_agent_meta_unsupported warp clear; }
_wh_aterm_agent_meta_caps()     { _wh_agent_meta_unsupported aterm caps; }
_wh_aterm_agent_meta_set()      { _wh_agent_meta_unsupported aterm set; }
_wh_aterm_agent_meta_clear()    { _wh_agent_meta_unsupported aterm clear; }
_wh_tmux_agent_meta_caps()      { _wh_agent_meta_unsupported tmux caps; }
_wh_tmux_agent_meta_set()       { _wh_agent_meta_unsupported tmux set; }
_wh_tmux_agent_meta_clear()     { _wh_agent_meta_unsupported tmux clear; }
_wh_wezterm_agent_meta_caps()   { _wh_agent_meta_unsupported wezterm caps; }
_wh_wezterm_agent_meta_set()    { _wh_agent_meta_unsupported wezterm set; }
_wh_wezterm_agent_meta_clear()  { _wh_agent_meta_unsupported wezterm clear; }
_wh_iterm_agent_meta_caps()     { _wh_agent_meta_unsupported iterm caps; }
_wh_iterm_agent_meta_set()      { _wh_agent_meta_unsupported iterm set; }
_wh_iterm_agent_meta_clear()    { _wh_agent_meta_unsupported iterm clear; }
_wh_headless_agent_meta_caps()  { _wh_agent_meta_unsupported headless caps; }
_wh_headless_agent_meta_set()   { _wh_agent_meta_unsupported headless set; }
_wh_headless_agent_meta_clear() { _wh_agent_meta_unsupported headless clear; }

# -----------------------------------------------------------------------------
# D2 — single terminal adapter registry (ADR §D2, #608 Phase 3). Collapses the two
# formerly-disjoint vocabularies — open-session.sh:detect_terminal() and _wh_adapter()
# (G4) — into ONE ordered data table. Each row: NAME<TAB>AUTO_DETECTABLE<TAB>TIER.
#   AUTO_DETECTABLE — may _wh_adapter pick it WITHOUT an explicit env-force? Only
#     cmux + headless (the orchestrator's spawn/lifecycle host & its fallback). warp
#     has no desktop CLI (design 2026-05-29) and aterm/tmux/wezterm/iterm are
#     reached only via detect_terminal→env-force, so all four are auto_detectable=no
#     — _wh_adapter's lifecycle selection stays cmux-or-headless (T25 §4 invariant).
#   TIER (BC3) — 1 = full-lifecycle-IPC host (cmux,tmux,wezterm,iterm);
#     2 = fire-and-forget spawn (aterm,warp,headless[=ghostty/generic fold]).
# Order = detection precedence — detect_terminal returns the FIRST row whose detect
# predicate matches; headless is the always-matching catch-all terminator. The detect
# predicate is shell (env / TERM_PROGRAM / PATH) so it cannot be a table cell — it is
# keyed by NAME in _wh_detect_match — but there is ONE list, ONE vocabulary (G4 gone).
_wh_registry() {
  cat <<'EOF'
cmux	yes	1
aterm	no	2
tmux	no	1
wezterm	no	1
iterm	no	1
warp	no	2
headless	yes	2
EOF
}

# _wh_detect_match <name> — "am I running INSIDE this terminal" (context probe, used
# by detect_terminal; byte-identical to the legacy open-session.sh:detect_terminal
# env/TERM_PROGRAM checks). cmux here is CMUX_WORKSPACE_ID (the in-pane env), NOT a
# PATH probe — _wh_adapter uses the separate host-availability probe below, so this
# stays a faithful "which terminal am I in" check.
_wh_detect_match() {
  case "$1" in
    cmux)     [ -n "${CMUX_WORKSPACE_ID:-}" ] ;;
    aterm)    [ -n "${ATERM_IPC_SOCKET:-}" ] ;;
    tmux)     [ -n "${TMUX:-}" ] ;;
    wezterm)  [ "${TERM_PROGRAM:-}" = "WezTerm" ] ;;
    iterm)    [ "${TERM_PROGRAM:-}" = "iTerm.app" ] ;;
    warp)     [ "${TERM_PROGRAM:-}" = "WarpTerminal" ] ;; # task 1304 D2: a controller started inside Warp
    headless) return 0 ;;     # always matches — folds the ghostty/generic fallback
    *)        return 1 ;;
  esac
}

# _wh_host_available <name> — "can I SPAWN into this host right now" (availability
# probe, used by _wh_adapter for auto_detectable rows). Distinct from the context
# probe above: cmux availability is the binary on PATH (what the legacy _wh_adapter
# checked, T25 §4); headless is always available (daemon-PTY fallback). The generic
# arm is future-proofing — no current auto_detectable adapter reaches it.
_wh_host_available() {
  case "$1" in
    cmux)     command -v cmux >/dev/null 2>&1 ;;
    headless) return 0 ;;
    *)        command -v "$1" >/dev/null 2>&1 ;;
  esac
}

# _wh_is_registered <name> — 0 if <name> is a registry adapter (env-force validation).
# Exit: 0 registered, 1 an explicit miss (the table was read and <name> is not in it),
# 2 the table itself could not be read (it failed or came back empty) — never a miss.
_wh_is_registered() {
  local want="$1" name rest table
  table=$(_wh_registry) || return 2
  [ -n "$table" ] || return 2
  while IFS=$'\t' read -r name rest; do
    [ "$name" = "$want" ] && return 0
  done <<EOF
$table
EOF
  return 1
}

# detect_terminal — the host terminal the caller is running inside, as a registry
# adapter NAME (ADR §D2; moved here from open-session.sh, #608 Phase 3 — both
# detect_terminal and _wh_adapter now derive from the single _wh_registry, so G4's
# two disjoint vocabularies are unrepresentable). "First adapter whose detect
# predicate matches"; headless is the catch-all (the legacy ghostty/generic daemon
# branch). open-session.sh sources this lib, so it still calls detect_terminal.
detect_terminal() {
  local name auto tier
  while IFS=$'\t' read -r name auto tier; do
    [ -z "$name" ] && continue
    if _wh_detect_match "$name"; then printf '%s\n' "$name"; return 0; fi
  done <<EOF
$(_wh_registry)
EOF
  printf '%s\n' "headless"
}

# -----------------------------------------------------------------------------
# dispatcher — selects adapter then forwards
# -----------------------------------------------------------------------------
# _wh_adapter — adapter selection for the lifecycle verbs (ADR §D2): an explicit
# AIGENTRY_WORKSPACE_HOST env-force (any REGISTERED adapter) wins; else the first
# auto_detectable adapter that is an available host; else headless. Shares the single
# registry with detect_terminal (G4 resolved). Only cmux + headless are
# auto_detectable, so auto-selection stays "cmux if on PATH, else headless" exactly
# as before (T25 §4) — terminal SPAWN routing comes from detect_terminal→env-force in
# open-session.sh, never from auto-detect here.
_wh_adapter() {
  local pref="${AIGENTRY_WORKSPACE_HOST:-}"
  if [ -n "$pref" ] && _wh_is_registered "$pref"; then
    printf '%s' "$pref"; return 0
  fi
  local name auto tier
  while IFS=$'\t' read -r name auto tier; do
    [ -z "$name" ] && continue
    [ "$auto" = "yes" ] || continue
    if _wh_host_available "$name"; then printf '%s' "$name"; return 0; fi
  done <<EOF
$(_wh_registry)
EOF
  printf '%s' "headless"
}

# -----------------------------------------------------------------------------
# per-sid adapter record (task 1304 ADR D2) — the adapter follows the session
# -----------------------------------------------------------------------------
# Record v2 (task 1304 r5, F06). wh_open writes, BEFORE it spawns, a `pending` record bound
# to a fresh attempt id, and completes it (state=open, handle, the adapter's immutable
# object identity) before it reports success; a record that cannot be written fails the
# open loudly. File: ${AIGENTRY_WH_STATE_DIR:-$HOME/.aigentry/workspace-host}/<enc>.rec
# where <enc> is the sid with every upper-case letter X written as "=x", so two sids that
# differ only in case never share a file on a case-insensitive filesystem; the file also
# carries `sid=` and is accepted only for exactly that sid. Content: `v2` then key=value
# lines (sid, attempt, state, adapter, handle, tmux_socket, tmux_server, tmux_session,
# tmux_window, tmux_pane). Every change happens under a per-sid mkdir lock and only for
# the attempt the caller resolved, so a stale close or cleanup never tombstones or deletes
# a newer attempt's record. Sids are untrusted: only [A-Za-z0-9][A-Za-z0-9._-]{0,199}
# names a file; a record is DATA — read line by line with `read -r`, each key assigned by
# a case arm, nothing evaluated; a malformed, symlinked or foreign-sid file is absent.
# v1 one-line records (rounds 1–4) are still read; they carry no identity, so a tmux/warp
# verb that needs proof refuses them.
_WH_SID_CHARS='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'

_wh_state_dir() { printf '%s' "${AIGENTRY_WH_STATE_DIR:-$HOME/.aigentry/workspace-host}"; }

# _wh_safe_sid <sid> — 0 when <sid> may name a record, a tab config or a tmux session.
_wh_safe_sid() {
  case "${1:-}" in
    ""|[!$_WH_SID_CHARS]*|*[!$_WH_SID_CHARS._-]*) return 1 ;;
  esac
  [ "${#1}" -le 200 ]
}

# _wh_rec_enc <sid> — the case-independent file stem for <sid>; non-zero when <sid> cannot
# name a file (unsafe, or longer than 240 encoded characters).
_wh_rec_enc() {
  local s="${1:-}" out="" i c
  _wh_safe_sid "$s" || return 1
  i=0
  while [ "$i" -lt "${#s}" ]; do
    c="${s:$i:1}"
    case "$c" in
      [ABCDEFGHIJKLMNOPQRSTUVWXYZ]) out="$out=$(printf '%s' "$c" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')" ;;
      *) out="$out$c" ;;
    esac
    i=$((i + 1))
  done
  [ "${#out}" -le 240 ] || return 1
  printf '%s' "$out"
}

# _wh_record_read <file> — load one record into _WH_REC_*; non-zero (all empty) when the
# file is absent, a symlink or malformed.
_wh_record_read() {
  local f="$1" first="" line k v ver="" adapter="" handle="" extra=""
  _WH_REC_VER=""; _WH_REC_SID=""; _WH_REC_ATTEMPT=""; _WH_REC_STATE=""; _WH_REC_ADAPTER=""; _WH_REC_HANDLE=""
  _WH_REC_TMUX_SOCKET=""; _WH_REC_TMUX_SERVER=""; _WH_REC_TMUX_SESSION=""; _WH_REC_TMUX_WINDOW=""; _WH_REC_TMUX_PANE=""
  _WH_REC_CMUX_WS=""; _WH_REC_CMUX_SURFACE=""; _WH_REC_OPENER=""; _WH_REC_ORIGIN=""
  _WH_REC_FILE=""
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  { IFS= read -r first || :; } < "$f" 2>/dev/null || return 1
  if [ "$first" = "v2" ]; then
    local skip=1
    while IFS= read -r line || [ -n "$line" ]; do
      [ "$skip" = 1 ] && { skip=0; continue; }
      k="${line%%=*}"; v="${line#*=}"
      [ "$k" = "$line" ] && continue
      case "$k" in
        sid) _WH_REC_SID="$v" ;;          attempt) _WH_REC_ATTEMPT="$v" ;;
        state) _WH_REC_STATE="$v" ;;      adapter) _WH_REC_ADAPTER="$v" ;;
        handle) _WH_REC_HANDLE="$v" ;;    tmux_socket) _WH_REC_TMUX_SOCKET="$v" ;;
        tmux_server) _WH_REC_TMUX_SERVER="$v" ;; tmux_session) _WH_REC_TMUX_SESSION="$v" ;;
        tmux_window) _WH_REC_TMUX_WINDOW="$v" ;; tmux_pane) _WH_REC_TMUX_PANE="$v" ;;
        cmux_workspace) _WH_REC_CMUX_WS="$v" ;; cmux_surface) _WH_REC_CMUX_SURFACE="$v" ;;
        opener_pid) _WH_REC_OPENER="$v" ;; origin) _WH_REC_ORIGIN="$v" ;;
      esac
    done < "$f"
    _WH_REC_VER=v2
    case "$_WH_REC_STATE" in pending|open|closed) ;; *) _wh_record_clear; return 1 ;; esac
    [ -n "$_WH_REC_SID" ] && [ -n "$_WH_REC_ATTEMPT" ] || { _wh_record_clear; return 1; }
    [ "$_WH_REC_STATE" = "pending" ] || [ -n "$_WH_REC_HANDLE" ] || { _wh_record_clear; return 1; }
  else
    IFS=$'\t' read -r ver adapter handle extra <<EOF
$first
EOF
    [ "$ver" = "v1" ] && [ -n "$handle" ] && [ -z "$extra" ] || return 1
    _WH_REC_VER=v1; _WH_REC_STATE=open; _WH_REC_ADAPTER="$adapter"; _WH_REC_HANDLE="$handle"
  fi
  _wh_rec_adapter_ok "$_WH_REC_ADAPTER" || { _wh_record_clear; return 1; }
  _WH_REC_FILE="$f"
  return 0
}

# _wh_rec_adapter_ok <name> — may a RECORD name <name> as its adapter? Yes when it is a plain
# lower-case name for which this layer has a spawn function (_wh_<name>_open): exactly the
# registry's adapters. Task 1304 r8: decided WITHOUT reading the registry table, so an open
# whose registry table cannot be read (_wh_is_registered → 2, a handled condition) can
# still read back and complete the record it wrote before spawning, instead of spawning
# the worker and then failing.
_wh_rec_adapter_ok() {
  case "${1:-}" in ''|*[!abcdefghijklmnopqrstuvwxyz]*) return 1 ;; esac
  declare -F "_wh_${1}_open" >/dev/null 2>&1
}
_wh_record_clear() {
  _WH_REC_VER=""; _WH_REC_SID=""; _WH_REC_ATTEMPT=""; _WH_REC_STATE=""; _WH_REC_ADAPTER=""; _WH_REC_HANDLE=""
  _WH_REC_TMUX_SOCKET=""; _WH_REC_TMUX_SERVER=""; _WH_REC_TMUX_SESSION=""; _WH_REC_TMUX_WINDOW=""; _WH_REC_TMUX_PANE=""
  _WH_REC_CMUX_WS=""; _WH_REC_CMUX_SURFACE=""; _WH_REC_OPENER=""; _WH_REC_ORIGIN=""
  _WH_REC_FILE=""
}

# _wh_record_load_sid <sid> — the live record of <sid>, else its tombstone. A v2 file is
# accepted only when its sid= is exactly <sid> (case-sensitive); a v1 file (no sid= line)
# only when its directory entry is named exactly <stem>.<ext> (r9: on a case-insensitive
# filesystem another sid's file can open under that name). r9 (R09): when the encoded
# name has nothing, a sid with upper-case letters falls back to the pre-delta raw name
# <sid>.rec / <sid>.closed under the same rules — an old-format record, so destructive
# tmux/warp verbs refuse it (no identity) instead of reporting the sid unmapped.
_wh_record_load_sid() {
  local sid="${1:-}" enc dir ext stem
  enc=$(_wh_rec_enc "$sid") || return 1
  dir=$(_wh_state_dir)
  for stem in "$enc" "$sid"; do
    [ "$stem" = "$enc" ] || [ "$sid" != "$enc" ] || break
    for ext in rec closed; do
      if _wh_record_read_live "$dir/$stem.$ext"; then
        if [ "$_WH_REC_VER" = "v1" ]; then
          _wh_dir_has_exact "$dir" "$stem.$ext" && { _WH_REC_SID="$sid"; return 0; }
        elif [ "$_WH_REC_SID" = "$sid" ]; then
          return 0
        fi
        _wh_record_clear
      fi
    done
  done
  return 1
}

# _wh_record_read_live <file> — _wh_record_read for the verbs that READ records (lookups,
# scans, prune): r11 (F03) when <file> is a live record (<stem>.rec) that is unusable or is
# a pending record whose opener is provably gone, and an earlier open record was set aside
# as <stem>.prev (R02), that earlier record is the one in force — loaded, said in one line.
# The writers (store, mutate, abandon, adopt) keep reading the raw file.
_wh_record_read_live() {
  local f="$1" prev
  if _wh_record_read "$f"; then
    [ "$_WH_REC_STATE" = "pending" ] && _wh_pid_gone "$_WH_REC_OPENER" || return 0
  fi
  case "$f" in *.rec) prev="${f%.rec}.prev" ;; *) [ -n "$_WH_REC_FILE" ]; return ;; esac
  if [ -f "$prev" ] && [ ! -L "$prev" ] && _wh_record_read "$prev"; then
    [ "${_WH_PREV_SAID:-}" = "$prev" ] || _wh_log "record: $f holds no open in progress (its opener is gone or the file is unusable) — using the earlier open record kept at $prev"
    _WH_PREV_SAID="$prev" # r12 (G08): said once per invocation
    return 0
  fi
  _wh_record_read "$f"
}

# _wh_dir_has_exact <dir> <name> — 0 when <dir> holds an entry named exactly <name>,
# compared byte for byte against the names the filesystem lists (not how it opens them).
_wh_dir_has_exact() {
  local f
  for f in "$1"/*; do
    [ "${f##*/}" = "$2" ] && return 0
  done
  return 1
}

# _wh_record_find <adapter> <host_id> — load THE record that names <host_id> for
# <adapter>: through the sid in hand (_WH_CTX_SID, set by the by-sid verbs) or in a warp
# marker when there is one, else by a scan that must find exactly one match (a tmux window
# id is only unique per server, so two matches prove nothing and the answer is no).
_wh_record_find() {
  local adapter="$1" handle="${2:-}" sid="" f hit="" n=0
  [ -n "$handle" ] || return 1
  if [ -n "${_WH_CTX_SID:-}" ]; then sid="$_WH_CTX_SID"
  elif [ "$adapter" = "warp" ]; then sid=$(_wh_warp_sid_from_marker "$handle"); fi
  if [ -n "$sid" ]; then
    _wh_record_load_sid "$sid" && [ "$_WH_REC_ADAPTER" = "$adapter" ] && [ "$_WH_REC_HANDLE" = "$handle" ] && return 0
    _wh_record_clear; return 1
  fi
  for f in "$(_wh_state_dir)"/*.rec "$(_wh_state_dir)"/*.closed; do
    [ -e "$f" ] || continue
    _wh_record_read_live "$f" || continue
    [ "$_WH_REC_ADAPTER" = "$adapter" ] && [ "$_WH_REC_HANDLE" = "$handle" ] || continue
    n=$((n + 1)); hit="$_WH_REC_FILE" # r12 (G01): the file actually matched
  done
  if [ "$n" -ne 1 ]; then
    [ "$n" -gt 1 ] && _wh_log "record: $n records name $adapter handle $handle — none is trusted"
    _wh_record_clear; return 1
  fi
  _wh_record_read "$hit"
}

# _wh_rec_lock <enc> / _wh_rec_unlock <enc> — per-sid mutual exclusion (mkdir is atomic on
# every POSIX filesystem; a lock left by a crash is taken over after 60 s).
_wh_rec_lock() {
  local d="$(_wh_state_dir)/.lock.$1" tries=0
  ( umask 077; mkdir -p "$(_wh_state_dir)" ) 2>/dev/null || return 1
  while ! mkdir "$d" 2>/dev/null; do
    if [ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then rmdir "$d" 2>/dev/null; continue; fi
    tries=$((tries + 1)); [ "$tries" -ge 50 ] && return 1
    sleep 0.1
  done
  return 0
}
_wh_rec_unlock() { rmdir "$(_wh_state_dir)/.lock.$1" 2>/dev/null || true; }

# _wh_new_attempt — a fresh attempt id (hex from /dev/urandom; pid/time if unavailable).
_wh_new_attempt() {
  local a
  a=$(od -An -tx1 -N8 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ -n "$a" ] || a="$$-${RANDOM:-0}-$(date +%s)"
  printf '%s' "$a"
}

# _wh_record_store <sid> <attempt> <pending|open> <adapter> <handle> [ident-file] — write the
# record under the sid lock. pending: refused while ANOTHER attempt's open is pending and
# its opener may still run (r9, R03: a pending record whose opener process is provably
# gone is replaced; otherwise the refusal names the file to remove); an older OPEN record
# is superseded but kept aside as <stem>.prev (r9, R02) — a failed open puts it back
# (_wh_record_abandon), a completed one drops it. open: only the attempt that wrote the
# pending record may complete it. Identity lines are taken from the ident file by known
# key only. 0 written, 1 refused/failed (caller is loud).
_wh_record_store() {
  local sid="$1" attempt="$2" state="$3" adapter="$4" handle="$5" ident="${6:-}" enc dir tmp line k
  enc=$(_wh_rec_enc "$sid") || return 1
  case "$handle" in *$'\n'*|*$'\r'*) return 1 ;; esac
  [ "$state" = "pending" ] || [ -n "$handle" ] || return 1
  dir=$(_wh_state_dir)
  _wh_rec_lock "$enc" || return 1
  if _wh_record_read "$dir/$enc.rec" && [ "$_WH_REC_VER" = "v2" ] && [ "$_WH_REC_SID" = "$sid" ]; then
    if [ "$state" = "pending" ] && [ "$_WH_REC_STATE" = "pending" ] && [ "$_WH_REC_ATTEMPT" != "$attempt" ]; then
      local prevnote=""
      [ -f "$dir/$enc.prev" ] && prevnote="; an earlier open record is kept at $dir/$enc.prev"
      if _wh_pid_gone "$_WH_REC_OPENER"; then
        _wh_log "record: replacing the pending record of $sid (attempt $_WH_REC_ATTEMPT): its opener process $_WH_REC_OPENER is gone — anything that open created is not recorded and must be checked by hand$prevnote"
      else
        _wh_rec_unlock "$enc"
        _wh_log "record: another open of $sid is in progress (attempt $_WH_REC_ATTEMPT, opener ${_WH_REC_OPENER:-unknown}) — if no open of $sid is running, an operator removes $dir/$enc.rec${prevnote:+ and puts $dir/$enc.prev back as $dir/$enc.rec}$prevnote"
        return 1
      fi
    fi
    if [ "$state" = "open" ] && [ "$_WH_REC_ATTEMPT" != "$attempt" ]; then
      _wh_rec_unlock "$enc"; _wh_log "record: the record of $sid changed under this open (attempt $attempt)"; return 1
    fi
    if [ "$state" = "pending" ] && [ "$_WH_REC_STATE" = "open" ]; then
      _wh_log "record: superseding the open record of $sid (attempt $_WH_REC_ATTEMPT) with attempt $attempt; it is kept aside until this open completes"
      mv -f "$dir/$enc.rec" "$dir/$enc.prev" 2>/dev/null || { _wh_rec_unlock "$enc"; return 1; }
    fi
  elif [ "$state" = "open" ]; then
    _wh_rec_unlock "$enc"; _wh_log "record: the pending record of $sid (attempt $attempt) is gone"; return 1
  fi
  tmp="$dir/.$enc.rec.$$"
  {
    printf 'v2\nsid=%s\nattempt=%s\nstate=%s\nadapter=%s\nhandle=%s\n' "$sid" "$attempt" "$state" "$adapter" "$handle"
    [ "$state" = "pending" ] && printf 'opener_pid=%s\n' "$$"
    if [ -n "$ident" ] && [ -f "$ident" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        k="${line%%=*}"
        case "$k" in tmux_socket|tmux_server|tmux_session|tmux_window|tmux_pane|cmux_workspace|cmux_surface) printf '%s\n' "$line" ;; esac
      done < "$ident"
    fi
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$enc.rec" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null; _wh_rec_unlock "$enc"; return 1; }
  # a completed (re-)open supersedes an old tombstone and the record it set aside
  [ "$state" = "open" ] && rm -f "$dir/$enc.closed" "$dir/$enc.prev" 2>/dev/null
  _wh_rec_unlock "$enc"
  return 0
}

# _wh_pid_gone <pid> — 0 only when the system answers that no process <pid> exists (r9,
# R03: "provably dead"). An empty or malformed pid, a live process, or a permission
# answer is not proof.
_wh_pid_gone() {
  local pid="${1:-}" out
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 1 ] || return 1
  out=$(LC_ALL=C kill -0 "$pid" 2>&1) && return 1
  case "$out" in *"No such process"*) return 0 ;; esac
  return 1
}

# _wh_record_mutate <sid> <attempt> <tombstone|drop> — change ONLY that attempt's record:
# tombstone renames its live record to the tombstone; drop removes its live record and its
# tombstone (a pending record is never dropped). A record of another attempt is untouched.
_wh_record_mutate() {
  local sid="${1:-}" attempt="${2:-}" op="$3" enc dir ext
  [ -n "$attempt" ] || return 0
  enc=$(_wh_rec_enc "$sid") || return 0
  dir=$(_wh_state_dir)
  _wh_rec_lock "$enc" || { _wh_log "record: lock for $sid not obtained — record left as it is"; return 0; }
  if [ "$op" = "tombstone" ]; then
    if _wh_record_read "$dir/$enc.rec" && [ "$_WH_REC_ATTEMPT" = "$attempt" ]; then
      mv -f "$dir/$enc.rec" "$dir/$enc.closed" 2>/dev/null
    elif _wh_record_read "$dir/$enc.prev" && [ "$_WH_REC_ATTEMPT" = "$attempt" ]; then
      mv -f "$dir/$enc.prev" "$dir/$enc.closed" 2>/dev/null # r12 (G05): the set-aside record acted on
    fi
  else
    for ext in rec closed; do
      if _wh_record_read "$dir/$enc.$ext" && [ "$_WH_REC_ATTEMPT" = "$attempt" ] && [ "$_WH_REC_STATE" != "pending" ]; then
        rm -f "$dir/$enc.$ext" 2>/dev/null
      fi
    done
  fi
  _wh_rec_unlock "$enc"
  return 0
}

# _wh_recorded_each <adapter> <fn> — call <fn> once per OPEN record of <adapter>, with the
# record loaded.
_wh_recorded_each() {
  local adapter="$1" fn="$2" f
  for f in "$(_wh_state_dir)"/*.rec; do
    [ -e "$f" ] || continue
    _wh_record_read_live "$f" || continue
    [ "$_WH_REC_ADAPTER" = "$adapter" ] && [ "$_WH_REC_STATE" = "open" ] || continue
    "$fn"
  done
  return 0
}
_wh_list_if_present() { [ "$(_wh_tmux_probe)" = "present" ] && printf '%s\n' "$_WH_REC_HANDLE"; return 0; }

# _wh_recorded_prune <adapter> <live_ids_csv> <protected_csv> — r5 (F02/F08): walk the OPEN
# records of <adapter>; a record whose sid is absent from the live set on two consecutive
# ticks (seen-twice ledger) is closed through the adapter's PROVEN close (never by name).
# Honours DRY_RUN. Prints the count closed; refusals are labelled on stderr.
_wh_recorded_prune() {
  local adapter="$1" live="${2:-}" prot="${3:-}" dry="${DRY_RUN:-0}" ledger old new="" closed=0 nl=$'\n'
  local f sid handle rc
  ledger="$(_wh_state_dir)/$adapter-orphan-ledger"
  old=$(cat "$ledger" 2>/dev/null || true)
  for f in "$(_wh_state_dir)"/*.rec; do
    [ -e "$f" ] || continue
    _wh_record_read_live "$f" || continue
    [ "$_WH_REC_ADAPTER" = "$adapter" ] && [ "$_WH_REC_STATE" = "open" ] || continue
    sid="$_WH_REC_SID"; handle="$_WH_REC_HANDLE"
    [ -n "$sid" ] || continue
    case ",$live," in *",$sid,"*) continue ;; esac
    case ",$prot," in *",$handle,"*|*",$sid,"*) continue ;; esac
    case "$nl$old$nl" in
      *"$nl$sid$nl"*)
        if [ "$dry" = "1" ]; then
          _wh_log "PRUNE would-close $adapter $handle (sid=$sid)"; new="$new$sid$nl"; continue
        fi
        rc=0; _WH_CTX_SID="$sid"; "_wh_${adapter}_close" "$handle" || rc=$?; _WH_CTX_SID=""
        if [ "$rc" -eq 0 ]; then
          _wh_log "PRUNE closed $adapter $handle (sid=$sid)"; closed=$((closed + 1))
        else
          _wh_log "PRUNE close-refused $adapter $handle (sid=$sid, rc=$rc)"; new="$new$sid$nl"
        fi ;;
      *) new="$new$sid$nl" ;;
    esac
  done
  if ( umask 077; mkdir -p "$(_wh_state_dir)" ) 2>/dev/null; then printf '%s' "$new" > "$ledger" 2>/dev/null || true; fi
  echo "$closed"
  return 0
}

# task 1304 r3 — the TOMBSTONE. A close does not forget which adapter owned the session:
# <sid>.rec is renamed to <sid>.closed (same line format), and the resolver still reads
# it. Measured incident: close-for-sid removed the record, a later session-cleanup of the
# same sid fell back to "cmux if installed", and cmux closed the CONTROLLER's workspace
# that telepty had wrongly attributed to the worker. With the tombstone that later call
# resolves the original adapter and its close is an idempotent no-op. A tombstone is
# removed by a completed re-open of the sid (_wh_record_store), when a close-for-sid finds
# no mapping at all (the session is gone from every host, so there is nothing to misroute),
# or by wh_prune_orphans once the sid has been absent from the live set on two ticks
# (_wh_tombstone_gc, round 4).

# _wh_resolve <sid|host_id> — the adapter for a verb about ONE session: an explicit,
# registered AIGENTRY_WORKSPACE_HOST wins; else the record (by sid, then by host_id);
# else today's rule (_wh_adapter) plus one stderr line saying the adapter is unknown.
# Sets _WH_ADAPTER, _WH_FROM (env|record|default) and _WH_RES_HANDLE (the recorded
# host_id when a record matched, else empty). Runs in the caller's shell.
_wh_resolve() {
  local key="${1:-}" pref="${AIGENTRY_WORKSPACE_HOST:-}" f sid
  _WH_RES_HANDLE=""; _WH_RES_SID=""; _WH_RES_ATTEMPT=""; _WH_RES_STATE=""
  if [ -n "$key" ]; then
    if _wh_record_load_sid "$key"; then :
    else
      _wh_record_clear
      for f in "$(_wh_state_dir)"/*.rec "$(_wh_state_dir)"/*.closed; do
        [ -e "$f" ] || continue
        _wh_record_read_live "$f" || continue
        [ "$_WH_REC_HANDLE" = "$key" ] && break
        _wh_record_clear
      done
    fi
    if [ -n "$_WH_REC_ADAPTER" ]; then
      _WH_RES_HANDLE="$_WH_REC_HANDLE"; _WH_RES_SID="$_WH_REC_SID"
      _WH_RES_ATTEMPT="$_WH_REC_ATTEMPT"; _WH_RES_STATE="$_WH_REC_STATE"
    fi
  fi
  if [ -n "$pref" ] && _wh_is_registered "$pref"; then
    _WH_ADAPTER="$pref"; _WH_FROM=env; return 0
  fi
  if [ -n "$_WH_RES_SID$_WH_RES_HANDLE" ] && [ -n "$_WH_REC_ADAPTER" ]; then
    _WH_ADAPTER="$_WH_REC_ADAPTER"; _WH_FROM=record; return 0
  fi
  _WH_ADAPTER=$(_wh_adapter); _WH_FROM=default
  sid=$(printf '%s' "$key" | LC_ALL=C tr -d '\000-\037\177')
  _wh_log "adapter unknown for '$sid' (no AIGENTRY_WORKSPACE_HOST, no record) — using the default rule: $_WH_ADAPTER"
  return 0
}

# _wh_resolve_verb <verb> <sid|host_id> — _wh_resolve, then make sure the adapter has
# that verb: a RECORDED adapter without it (aterm/wezterm/iterm are spawn-only, and tmux
# has no focus/status) keeps today's rule for that verb, said on stderr. An explicit
# AIGENTRY_WORKSPACE_HOST is never second-guessed.
_wh_resolve_verb() {
  local verb="$1"
  _wh_resolve "${2:-}"
  if [ "$_WH_FROM" = "record" ] && ! declare -F "_wh_${_WH_ADAPTER}_${verb}" >/dev/null 2>&1; then
    local d; d=$(_wh_adapter)
    _wh_log "adapter=$_WH_ADAPTER (recorded) has no $verb — using the default rule: $d"
    _WH_ADAPTER="$d"; _WH_FROM=default; _WH_RES_HANDLE=""
  fi
}

# wh_open <sid> <cwd> <cli_cmd> — spawn a visible surface wrapping
# `telepty allow --id <sid>`, block until the per-adapter ready-gate passes (an
# internal obligation — NOT a public verb, BC2/D3), then print the stable host_id.
# Exit 0 only when the surface can accept input; non-zero ⇒ no handle emitted.
# BC4 (observability): logs the selected adapter so a rollback can be traced.
# Migrated adapters: cmux (Phase 1), warp (Phase 2), aterm/tmux/wezterm/iterm/headless
# (Phase 3). An adapter with no `_wh_<name>_open` fails LOUDLY with a labelled
# UNSUPPORTED line rather than a raw "command not found" or a silent no-op (§2
# explicit-error policy — never a silent surface failure).
wh_open() {
  local adapter; adapter=$(_wh_adapter)
  _wh_log "open: adapter=$adapter sid=${1:-}"
  if ! declare -F "_wh_${adapter}_open" >/dev/null 2>&1; then
    _wh_log "$adapter wh_open: UNSUPPORTED — no _wh_${adapter}_open spawn adapter registered (#608: cmux/warp/aterm/tmux/wezterm/iterm/headless migrated)"
    return 64
  fi
  # task 1304 r5 (F06): the attempt is recorded BEFORE anything is spawned, and the open
  # reports success only after the completed record is stored. The adapter's stdout is
  # printed exactly as before; an adapter may name the adapter/handle that really hosts
  # the worker (the fallback's tmux, F07) and its object identity in the ident file.
  local sid="${1:-}" out rc nl=$'\n' line k v radapter handle enc
  if ! enc=$(_wh_rec_enc "$sid"); then
    echo "ERR open: the sid cannot name a record ([A-Za-z0-9][A-Za-z0-9._-]{0,199}, upper case counts twice up to 240) — nothing was opened" >&2
    return 2
  fi
  _WH_ATTEMPT=$(_wh_new_attempt)
  if ! _wh_record_store "$sid" "$_WH_ATTEMPT" pending "$adapter" ""; then
    echo "ERR open: the adapter record for $sid could not be written (state dir $(_wh_state_dir | sed 's|^'"$HOME"'|~|')) — nothing was opened" >&2
    return 2
  fi
  _WH_IDENT_FILE="$(_wh_state_dir)/.ident.$enc.$$"
  : > "$_WH_IDENT_FILE" 2>/dev/null || _WH_IDENT_FILE=""
  out=$("_wh_${adapter}_open" "$@"); rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -n "$out" ] && printf '%s\n' "$out"
    _wh_record_abandon "$sid" "$_WH_ATTEMPT"
    [ -n "$_WH_IDENT_FILE" ] && rm -f "$_WH_IDENT_FILE"
    _WH_IDENT_FILE=""
    return "$rc"
  fi
  radapter="$adapter"; handle="${out##*"$nl"}"
  if [ -n "$_WH_IDENT_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      k="${line%%=*}"; v="${line#*=}"
      case "$k" in adapter) _wh_rec_adapter_ok "$v" && radapter="$v" ;; handle) [ -n "$v" ] && handle="$v" ;; esac
    done < "$_WH_IDENT_FILE"
  fi
  if ! _wh_record_store "$sid" "$_WH_ATTEMPT" open "$radapter" "$handle" "$_WH_IDENT_FILE"; then
    echo "ERR open: $sid was spawned (adapter=$radapter handle=$handle) but its record could not be completed — no handle is returned; the surface cannot be proven ours later, close it by hand" >&2
    _wh_record_abandon "$sid" "$_WH_ATTEMPT" # r11 (F03): an earlier record set aside is put back
    [ -n "$_WH_IDENT_FILE" ] && rm -f "$_WH_IDENT_FILE"
    _WH_IDENT_FILE=""
    return 2
  fi
  [ -n "$_WH_IDENT_FILE" ] && rm -f "$_WH_IDENT_FILE"
  _WH_IDENT_FILE=""
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# _wh_record_abandon <sid> <attempt> — remove a PENDING record of that attempt (failed open)
# and put back the record it superseded, if any (r9, R02: a failed re-open never destroys
# the live record of an earlier open).
_wh_record_abandon() {
  local enc dir
  enc=$(_wh_rec_enc "${1:-}") || return 0
  dir=$(_wh_state_dir)
  _wh_rec_lock "$enc" || return 0
  if _wh_record_read "$dir/$enc.rec" && [ "$_WH_REC_ATTEMPT" = "${2:-}" ] && [ "$_WH_REC_STATE" = "pending" ]; then
    if [ -f "$dir/$enc.prev" ] && [ ! -L "$dir/$enc.prev" ]; then
      mv -f "$dir/$enc.prev" "$dir/$enc.rec" 2>/dev/null \
        && _wh_log "record: this open of ${1:-} failed — the earlier open record of it is restored"
    else
      rm -f "$dir/$enc.rec" 2>/dev/null
    fi
  fi
  _wh_rec_unlock "$enc"
  return 0
}

# The verbs about ONE session resolve their adapter per session (task 1304 D2): explicit
# AIGENTRY_WORKSPACE_HOST, else the record wh_open wrote, else the default rule + a line.
wh_lookup() {
  _wh_resolve_verb lookup "${1:-}"
  "_wh_${_WH_ADAPTER}_lookup" "$@"
}

wh_close() {
  local rc=0 rsid rattempt
  _wh_resolve_verb close "${1:-}"
  rsid="$_WH_RES_SID"; rattempt="$_WH_RES_ATTEMPT"
  "_wh_${_WH_ADAPTER}_close" "$@" || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$rsid" ] && _wh_record_mutate "$rsid" "$rattempt" tombstone
  return "$rc"
}

wh_alive() {
  _wh_resolve_verb alive "${1:-}"
  "_wh_${_WH_ADAPTER}_alive" "$@"
}

wh_list_ids() {
  local adapter; adapter=$(_wh_adapter)
  "_wh_${adapter}_list_ids" "$@"
}

wh_focus() {
  _wh_resolve_verb focus "${1:-}"
  "_wh_${_WH_ADAPTER}_focus" "$@"
}

# wh_prune_orphans <live_ids_csv> <protected_refs_csv> — close host workspaces
# whose session has vanished, gated (SPEC §A). Prints count closed; always 0.
wh_prune_orphans() {
  local adapter rc=0 n total=0 a; adapter=$(_wh_adapter)
  n=$("_wh_${adapter}_prune_orphans" "$@") || rc=$?
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  total=$((total + n))
  # task 1304 r5 (F08): also the adapters this layer RECORDED sessions for — a warp or tmux
  # worker is pruned through its records even when the default adapter is cmux/headless.
  for a in warp tmux; do
    [ "$a" = "$adapter" ] && continue
    n=$(_wh_recorded_prune "$a" "${1:-}" "${2:-}")
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    total=$((total + n))
  done
  _wh_tombstone_gc "${1:-}"
  echo "$total"
  return "$rc"
}

# _wh_tombstone_gc <live_ids_csv> — task 1304 r4: the END of a tombstone's life. A
# tombstone whose sid is absent from the live set on TWO consecutive prune ticks (the
# same seen-twice debounce the host prunes use; ledger next to the records) is removed.
# The live set is the reconciler's telepty ids, so a session telepty still lists keeps
# its tombstone: through close-for-sid, through session-cleanup (whose DELETE comes after
# its surface close) and for as long as a leftover `telepty allow` keeps it registered.
# Once telepty has no row for the sid there is no telepty-provided host id left that the
# default rule could misroute. Prints nothing (the prune count stays the host prune's);
# honours DRY_RUN; logs the sid only.
_wh_tombstone_gc() {
  local live_csv="${1:-}" dry="${DRY_RUN:-0}" dir ledger old new="" f sid nl=$'\n'
  dir=$(_wh_state_dir)
  [ -d "$dir" ] || return 0
  ledger="$dir/tombstone-ledger"
  old=$(cat "$ledger" 2>/dev/null || true)
  for f in "$dir"/*.closed; do
    [ -e "$f" ] || continue
    _wh_record_read "$f" || continue
    sid="$_WH_REC_SID"
    [ -n "$sid" ] || { sid="${f##*/}"; sid="${sid%.closed}"; }
    case ",$live_csv," in *",$sid,"*) continue ;; esac
    case "$nl$old$nl" in
      *"$nl$sid$nl"*)
        if [ "$dry" = "1" ]; then
          _wh_log "PRUNE would-remove tombstone sid=$sid"
          new="$new$sid$nl"
        elif [ -n "$_WH_REC_ATTEMPT" ]; then
          _wh_record_mutate "$sid" "$_WH_REC_ATTEMPT" drop
          _wh_log "PRUNE removed tombstone sid=$sid (absent from the live set on two ticks)"
        elif rm -f "$f" 2>/dev/null; then
          _wh_log "PRUNE removed tombstone sid=$sid (absent from the live set on two ticks)"
        else
          new="$new$sid$nl"
        fi ;;
      *) new="$new$sid$nl" ;; # first sighting → record + keep (debounce floor)
    esac
  done
  printf '%s' "$new" > "$ledger" 2>/dev/null || true
  return 0
}

# wh_set_status <host_id> <state> — push session state to the host sidebar
# (SPEC §B). state ∈ {working,idle,disconnected,connected,unknown}. Best-effort; always 0.
wh_set_status() {
  _wh_resolve_verb set_status "${1:-}"
  "_wh_${_WH_ADAPTER}_set_status" "$@"
}

# wh_clear_status <host_id> — remove the aigentry status pill. Idempotent; 0.
wh_clear_status() {
  _wh_resolve_verb clear_status "${1:-}"
  "_wh_${_WH_ADAPTER}_clear_status" "$@"
}

# wh_read_screen <host_id|sid> — task 1304 D4: the surface's CURRENT viewport text (no
# scrollback). cmux: its read-screen; warp and tmux: tmux capture-pane -p; every other
# adapter: unsupported — exit 20 and one labelled line on stdout, never a guess.
wh_read_screen() {
  local key="${1:-}" handle
  _wh_resolve "$key"
  if ! declare -F "_wh_${_WH_ADAPTER}_read_screen" >/dev/null 2>&1; then
    printf 'read_screen unsupported adapter=%s\n' "$_WH_ADAPTER"
    return 20
  fi
  handle="$_WH_RES_HANDLE"
  if [ -z "$handle" ] && declare -F "_wh_${_WH_ADAPTER}_lookup" >/dev/null 2>&1; then
    handle=$("_wh_${_WH_ADAPTER}_lookup" "$key" 2>/dev/null)
  fi
  _WH_CTX_SID="$_WH_RES_SID"
  "_wh_${_WH_ADAPTER}_read_screen" "${handle:-$key}"
  local rc=$?
  _WH_CTX_SID=""
  return "$rc"
}

# wh_agent_meta_{caps,set,clear} — #1162 G2c per-surface agent metadata; see the
# header. Forward 1:1 to the selected adapter; exit code returned verbatim. The
# declare -F guard turns an adapter with no implementation into 20, never 127.
_wh_agent_meta_dispatch() {
  local verb="$1" adapter; shift
  adapter=$(_wh_adapter)
  if ! declare -F "_wh_${adapter}_agent_meta_${verb}" >/dev/null 2>&1; then
    _wh_agent_meta_unsupported "$adapter" "$verb"
    return 20
  fi
  "_wh_${adapter}_agent_meta_${verb}" "$@"
}
wh_agent_meta_caps()  { _wh_agent_meta_dispatch caps "$@"; }
wh_agent_meta_set()   { _wh_agent_meta_dispatch set "$@"; }
wh_agent_meta_clear() { _wh_agent_meta_dispatch clear "$@"; }

# Convenience composite: lookup + close for a sid in one call.
# task 1304 D2: ONE resolution for both halves — the adapter that opened <sid> both looks
# it up and closes it — and the record goes once the session is released or unmapped.
wh_close_for_sid() {
  local sid="$1" info="${2:-}" host_id rc=0 lrc=0 rattempt rstate radapter="" ref
  _wh_resolve_verb lookup "$sid"
  rattempt="$_WH_RES_ATTEMPT"; rstate="$_WH_RES_STATE"
  [ -n "$_WH_RES_SID" ] && radapter="$_WH_REC_ADAPTER"
  host_id=$("_wh_${_WH_ADAPTER}_lookup" "$sid" "$info") || lrc=$?
  # task 1304 r3: a lookup that FAILED is not "no mapping" — nothing was closed, say so.
  if [ "$lrc" -ne 0 ]; then
    _wh_log "close-for-sid: lookup failed for $sid (adapter=$_WH_ADAPTER rc=$lrc) — nothing was closed, release UNCONFIRMED (wh_close_status=unconfirmed)"
    return 1
  fi
  # Normal cleanup needs the mapped id for its existing logs. An unmapped
  # observed row still skips close, orphan title checks and record removal.
  if [ "${3:-}" = "--report-host-id" ] && [ -n "$info" ]; then
    [ -n "$host_id" ] || return 0
    printf '%s\n' "$host_id"
  fi
  if [ -z "$host_id" ]; then
    # r6 (F01, Q1-B): a cmux workspace titled with a sid this layer never recorded is not
    # closed by the layer — refused (labelled, rc 1) so it is never reported as cleaned.
    if [ "$_WH_ADAPTER" = "cmux" ] && [ -z "$radapter" ]; then
      ref=$(_wh_cmux_list_titles | awk -F'\t' -v s="$sid" '$2==s {print $1; exit}')
      if [ -n "$ref" ]; then
        _wh_log "close-for-sid REFUSED: cmux workspace $ref is titled $sid, but no record of this layer and no telepty binding proves it is this session's — nothing was closed; an operator must close it by hand: cmux close-workspace --workspace $ref (wh_close_refused=unproven wh_close_category=close-refused)"
        return 1
      fi
    fi
    # nothing mapped: drop this attempt's record/tombstone (never a pending open's), and
    # only when the record names the adapter that answered (r6: a cmux-forced close never
    # drops a warp record's tombstone)
    [ "$rstate" = "pending" ] || [ "$radapter" != "$_WH_ADAPTER" ] || _wh_record_mutate "$sid" "$rattempt" drop
    return 0
  fi
  declare -F "_wh_${_WH_ADAPTER}_close" >/dev/null 2>&1 || _wh_resolve_verb close "$host_id"
  _WH_CTX_SID="$sid"; _WH_CTX_INFO="$info"
  "_wh_${_WH_ADAPTER}_close" "$host_id" || rc=$?
  _WH_CTX_SID=""; _WH_CTX_INFO=""
  [ "$rc" -eq 0 ] && _wh_record_mutate "$sid" "$rattempt" tombstone
  return "$rc"
}

# wh_adopt_for_sid <sid> [session_json] — task 1304 r9 (R01): record the cmux identity of a
# session that has none, while its owner process is still alive. session-cleanup calls it
# BEFORE its process teardown: the telepty binding (Q1-B — the surface inside the workspace
# per `cmux tree`, the surface's tty == the ownerPid's tty, and the owner not started after
# the session) can only be proven while the owner runs, and once it is recorded the close
# after teardown proves the workspace from the record like any open-time record.
# Exit: 0 adopted, or nothing to adopt (the record already holds identity — it is never
#        overwritten —, the session is recorded for or reported by another host, or
#        telepty names no cmux workspace for it); one line on stderr says which.
#       1 not proven: nothing was written, and the later close refuses as it would have.
#       4 the workspace is the one this process runs in: nothing was written.
wh_adopt_for_sid() {
  local sid="${1:-}" info="${2:-}" pref="${AIGENTRY_WORKSPACE_HOST:-}" ws own=0
  if ! _wh_rec_enc "$sid" >/dev/null; then
    _wh_log "adopt REFUSED: '$sid' cannot name a record — nothing was written"
    return 1
  fi
  if _wh_record_load_sid "$sid"; then
    if [ "$_WH_REC_ADAPTER" != "cmux" ]; then
      _wh_log "adopt: $sid is recorded for adapter=$_WH_REC_ADAPTER — nothing to adopt"; return 0
    fi
    if [ -n "$_WH_REC_CMUX_WS" ] && [ -n "$_WH_REC_CMUX_SURFACE" ]; then
      _wh_log "adopt: the record of $sid already holds its cmux identity — nothing to adopt"; return 0
    fi
    if [ "$_WH_REC_STATE" = "pending" ]; then
      _wh_log "adopt: an open of $sid is still in progress — nothing to adopt"; return 0
    fi
  elif [ -n "$pref" ] && [ "$pref" != "cmux" ] && _wh_is_registered "$pref"; then
    _wh_log "adopt: adapter=$pref is forced — nothing to adopt"; return 0
  fi
  if ! command -v cmux >/dev/null 2>&1; then
    _wh_log "adopt: cmux is not on this caller's PATH — nothing to adopt"; return 0
  fi
  if [ -z "$info" ]; then
    info=$(telepty list --json 2>/dev/null | jq -c --arg sid "$sid" '[.[] | select(.id == $sid)] | if length == 1 then .[0] else empty end' 2>/dev/null)
  fi
  if [ -z "$info" ]; then
    _wh_log "adopt: telepty has no row for $sid — nothing to adopt"; return 0
  fi
  # r11 (F04): the row must be this sid's own.
  if [ "$(printf '%s' "$info" | jq -r '.id | strings' 2>/dev/null)" != "$sid" ]; then
    _wh_log "adopt REFUSED: the session row given for $sid is not that session's (its id differs) — nothing was written"; return 1
  fi
  ws=$(printf '%s' "$info" | jq -r 'select((.cmuxWorkspaceId | type) == "string") | .cmuxWorkspaceId' 2>/dev/null)
  if [ -z "$ws" ]; then
    _wh_log "adopt: telepty names no cmux workspace for $sid — nothing to adopt"; return 0
  fi
  case "$ws" in *[!A-Za-z0-9:-]*)
    _wh_log "adopt REFUSED: telepty's cmuxWorkspaceId for $sid is not a workspace id — nothing was written"; return 1 ;;
  esac
  if [ "$(printf '%s' "$info" | jq -r 'if (.terminal == "tmux" or .termProgram == "tmux") then "tmux" else empty end' 2>/dev/null)" = "tmux" ]; then
    _wh_log "adopt: telepty reports $sid in tmux — its cmuxWorkspaceId is not its own; nothing to adopt"; return 0
  fi
  # r11 (F04): no adopt without the owner start check — the row must carry a usable createdAt.
  case "$(printf '%s' "$info" | jq -r '.createdAt | select(type == "string") | sub("\\.[0-9]+"; "") | fromdateiso8601' 2>/dev/null)" in
    ''|*[!0-9]*) _wh_log "adopt REFUSED: the session row for $sid has no usable createdAt, so its owner's start cannot be checked — nothing was written"; return 1 ;;
  esac
  _wh_refuse_own_surface cmux "$ws" || own=$?
  case "$own" in
    0) return 4 ;;
    2) _wh_log "adopt REFUSED: $ws could not be resolved — nothing was written"; return 1 ;;
    3) _wh_log "adopt REFUSED: $ws is gone (cmux answered that the workspace does not exist) — nothing was written"; return 1 ;;
  esac
  _WH_CTX_SID="$sid"; _WH_CTX_INFO="$info"
  _wh_cmux_prove "$ws"
  _WH_CTX_SID=""; _WH_CTX_INFO=""
  if [ "$_WH_CP_STATE" != "proven" ] || [ -z "$_WH_CX_WS" ] || [ -z "$_WH_CX_SURFACE" ]; then
    _wh_log "adopt REFUSED: $ws is not proven to be $sid's cmux workspace — ${_WH_CP_WHY:-gone}; nothing was written, and the close after teardown may refuse; if it is this session's, an operator closes it by hand: cmux close-workspace --workspace $ws (wh_close_refused=unproven)"
    return 1
  fi
  if ! _wh_record_adopt "$sid" "$ws" "$_WH_CX_WS" "$_WH_CX_SURFACE"; then
    return 1
  fi
  _wh_log "adopt: $sid's cmux workspace $_WH_CX_WS (surface $_WH_CX_SURFACE) is proven and recorded (origin=adopted)"
  return 0
}

# _wh_record_adopt <sid> <handle> <workspace-id> <surface-id> — write the v2 record of a proven
# binding (origin=adopted, so it is told apart from an open-time record), under the sid lock.
# Never over a record that holds identity, names another adapter or is pending (re-checked
# under the lock). 0 written, 1 not written (said on stderr).
_wh_record_adopt() {
  local sid="$1" handle="$2" ws="$3" surf="$4" enc dir tmp
  enc=$(_wh_rec_enc "$sid") || return 1
  dir=$(_wh_state_dir)
  _wh_rec_lock "$enc" || { _wh_log "adopt: the record lock of $sid was not obtained — nothing was written"; return 1; }
  if _wh_record_load_sid "$sid" && { [ "$_WH_REC_ADAPTER" != "cmux" ] || [ -n "$_WH_REC_CMUX_WS" ] || [ "$_WH_REC_STATE" = "pending" ]; }; then
    _wh_rec_unlock "$enc"; _wh_log "adopt: the record of $sid changed meanwhile — nothing was written"; return 1
  fi
  tmp="$dir/.$enc.rec.$$"
  printf 'v2\nsid=%s\nattempt=%s\nstate=open\nadapter=cmux\nhandle=%s\ncmux_workspace=%s\ncmux_surface=%s\norigin=adopted\n' \
    "$sid" "$(_wh_new_attempt)" "$handle" "$ws" "$surf" > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$enc.rec" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null; _wh_rec_unlock "$enc"; _wh_log "adopt: the record of $sid could not be written"; return 1; }
  rm -f "$dir/$enc.closed" 2>/dev/null
  _wh_rec_unlock "$enc"
  return 0
}
