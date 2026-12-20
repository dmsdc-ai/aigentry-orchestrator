// session-cleanup.sh's implementation, ported to TypeScript (#899 tranche 2a).
//
// This is a PORT, not a redesign (Rule 29 + Constitution Art. 1): every flag, exit
// code, stdout/stderr line and subprocess argv is the shell script's, preserved
// deliberately. bin/session-cleanup.sh is now an exec shim onto this file, so
// bin/session-reconciler.sh's scheduled cleanup, bin/dispatch-cleanup-scheduler.sh,
// bin/open-session.sh --auto-cleanup-on-exit and the operator's own hand-run
// (Rule 28) are unchanged. The behavioural documentation lives in ./usage.ts (what
// --help prints) and in the shell script's git history.
//
// THE THREE LIBS THIS SCRIPT USED TO SOURCE, and what each became:
//
//   lib/workspace-host.sh   → bin/wh-cli.sh (#899 pre-tranche-2). A TS process
//     cannot source bash, so wh_lookup / wh_close / wh_close_for_sid are reached
//     as the subprocess door built for exactly this, with the SAME exit codes and
//     the SAME stdout (tests/dispatch/T104 pins CLI == sourced function). The lib
//     itself is untouched and stays bash: it is #899's last item by design.
//   lib/telepty-auth.sh     → invoked as the shell function it is, the same way
//     src/tracker/cli.ts does. tests/dispatch/T87 asserts there is exactly ONE
//     `authToken` reader under bin/, and re-implementing the config read here is
//     precisely the second copy it exists to forbid.
//   lib/telepty-listing.sh  → same subprocess door. The #835 corroborated-listing
//     verdict is ALSO sourced by bin/session-reconciler.sh, which stays bash until
//     tranche 2c; a TS re-implementation would be a second copy of the one rule
//     that decides whether an absence may authorize destruction, free to drift
//     from the reconciler's copy. One implementation, two callers, no drift.
//
// NO `process.platform` BRANCH EXISTS HERE, because the shell had no OS arm. The
// one place an OS difference could have lived — the ps/kill ancestry walk — was
// already written portable: `ps -eo pid,ppid,command` is the same column set on
// BSD/macOS and GNU/Linux (session-cleanup.sh:190, same as orchestrator-boot.sh:48),
// and `kill -TERM` is POSIX. Article 17 holds without a branch to name.
//
// PATH IS DELIBERATELY NOT OVERRIDDEN — see the shim's header. A hardcoded
// PATH here would re-open task #400 (stale homebrew telepty vs running daemon).
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";

import { registryAvailable, registryEnvironment, registryInvocation } from "../dispatch/registry-command.js";
import { captureForSid, defaultPumpDeps, recordCleaned, type PumpDeps } from "../report/pump.js";
import { defaultPathConfig } from "../session/persist-context.js";

import { USAGE } from "./usage.js";

const env = process.env;

const PROTECTED_SID = env.ORCHESTRATOR_SID || "orchestrator";

// Test seams (#606, mirrors orchestrator-boot.sh:40-42): override the process
// lister + killer + self pid so the self/ancestor guard is exercisable with NO
// real process touched. Same names, same defaults as the shell.
const CLEANUP_PS_CMD = env.CLEANUP_PS_CMD || "ps";
// Task 1304 r11 (F01): every ps table this file parses is read in the C locale, so no field
// it splits on is ever rendered in the caller's language (measured: LANG=ko_KR.UTF-8 on
// the controller's Mac).
const PS_ENV: NodeJS.ProcessEnv = { ...env, LC_ALL: "C" };
const KILL_CMD = env.KILL_CMD || "kill";
const CLEANUP_SELF_PID = env.CLEANUP_SELF_PID || String(process.pid); // `$$`

// SCRIPT_DIR was `cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P` — the repo's (or
// the init workspace's) bin/. The shim exports it so a symlinked entrypoint still
// locates bin/ helpers; the fallback keeps a direct
// `node dist/src/cleanup/cli.js` working.
const SCRIPT_DIR =
  env.AIGENTRY_SHIM_SCRIPT_DIR ||
  path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..", "..", "bin");

// Test seam (#540): the registry component is called to take a cleaned session out
// of the pollers' way. telepty#60 Stage A — lifecycle only; there is no operation
// here that could mark a dispatch reported, because a session vanishing is not a
// task completing.
const DISPATCH_REGISTRY_PY = env.DISPATCH_REGISTRY_PY || path.join(SCRIPT_DIR, "dispatch-registry.py");

const WH_CLI = path.join(SCRIPT_DIR, "wh-cli.sh");
const TELEPTY_AUTH_SH = path.join(SCRIPT_DIR, "lib/telepty-auth.sh");
const TELEPTY_LISTING_SH = path.join(SCRIPT_DIR, "lib/telepty-listing.sh");
// #1162 G2b sealed reader, compiled next to this file (dist/src/session/).
const AGENT_BINDING_JS = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "session", "agent-binding.js");

// ── small process helpers (the tracker's, unchanged) ────────────────────────
/** bash `$(cmd)`: command substitution strips every trailing newline. */
function chomp(s: string): string {
  return s.replace(/\n+$/, "");
}

/**
 * stdout captured, stderr discarded (`2>/dev/null`). Status 127 for an unrunnable command, as bash.
 * Task 1270: an OPTIONAL bound for THIS call's own spawned child only; absent (every legacy caller) = unchanged.
 */
function capture(cmd: string, args: string[], bound?: { timeout?: number; killSignal?: NodeJS.Signals; env?: NodeJS.ProcessEnv }): { status: number; stdout: string } {
  const r = spawnSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], ...bound });
  if (r.error) return { status: 127, stdout: "" };
  return { status: r.status ?? 1, stdout: r.stdout ?? "" };
}

/** `cmd >/dev/null 2>&1` — status only. */
function runQuiet(cmd: string, args: string[], childEnv?: NodeJS.ProcessEnv): number {
  const r = spawnSync(cmd, args, { stdio: ["ignore", "ignore", "ignore"], shell: false, ...(childEnv ? { env: childEnv } : {}) });
  if (r.error) return 127;
  return r.status ?? 1;
}

/** `[ -x <path> ]` for a regular file. */
function executable(p: string): boolean {
  try {
    fs.accessSync(p, fs.constants.X_OK);
    return fs.statSync(p).isFile();
  } catch {
    return false;
  }
}

/** `command -v <cmd>`: an absolute/relative path is tested directly, a bare name on PATH. */
function commandExists(cmd: string): boolean {
  if (cmd.includes("/")) return executable(cmd);
  for (const dir of (env.PATH || "").split(path.delimiter)) {
    if (dir && executable(path.join(dir, cmd))) return true;
  }
  return false;
}

/**
 * `sleep 0.5` — the brief settle between the parent kill and the registry DELETE,
 * so the daemon has noticed the parent's death before the backup fires. Everything
 * in this file is synchronous (spawnSync), so the wait is too; no guard overrides
 * it, unlike dispatch.sh's `sleep 5`, so it stays a literal half second.
 */
function sleepMs(ms: number): void {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

// ── the three lib seams ─────────────────────────────────────────────────────
/**
 * The ONE credential resolver, called as the shell function it is
 * (bin/lib/telepty-auth.sh) — identical to src/tracker/cli.ts. Degrades to ""
 * (no credential presented) exactly as the lib does, which is what keeps a
 * teardown working instead of aborting it.
 */
function teleptyAuthToken(): string {
  return chomp(capture("bash", ["-c", '. "$1"; telepty_auth_token', "_", TELEPTY_AUTH_SH]).stdout);
}

/**
 * `telepty_listing_trusted <raw>` from bin/lib/telepty-listing.sh, as a subprocess:
 * 0 when <raw> may be used as evidence that a session is ABSENT, 1 with the
 * disqualifying verdict on stdout when it may not. Only the EMPTY array pays for
 * the corroboration probe — that is the lib's rule and it is not restated here.
 */
function listingTrusted(raw: string): { trusted: boolean; verdict: string } {
  const r = capture("bash", ["-c", '. "$1"; telepty_listing_trusted "$2"', "_", TELEPTY_LISTING_SH, raw]);
  return { trusted: r.status === 0, verdict: chomp(r.stdout) };
}

/** A wh-cli.sh verb: 1:1 with the shell function the script used to source. */
function wh(args: string[]): { status: number; stdout: string } {
  return capture(WH_CLI, args);
}

/**
 * A wh-cli.sh verb whose stderr is read as well (#1162). `capture` drops it,
 * which is right for `lookup` — a handle is either printed or it is not — but the
 * adapter's close outcome tokens are on fd 2, and without them this command
 * reported a status code with no reason attached anywhere in its output.
 */
function captureBoth(cmd: string, args: string[]): { status: number; stdout: string; stderr: string } {
  const r = spawnSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  if (r.error) return { status: 127, stdout: "", stderr: "" };
  return { status: r.status ?? 1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}

/**
 * Read the adapter's generated close tokens out of its stderr, through a CLOSED
 * vocabulary this file owns. #1162 containment: the stream is NEVER relayed, not
 * even bounded — this command also drives warp and headless adapters, whose
 * stderr is arbitrary subprocess output (pane text, credentials, control
 * sequences). An absent or unrecognised token means UNCONFIRMED with a generic
 * category, which is the fail-safe reading. The one exception (task 1304 r9, R07) is
 * the layer's own labelled refusal line, selected and sanitised by whRefusalLines.
 */
const WH_CLOSE_CATEGORIES = new Set([
  "host-unreachable",
  "host-timeout",
  "close-refused",
  "no-output",
  "unknown-failure",
]);
/**
 * #1162: only the CATEGORY is read. There is no status branch any more — a
 * failed close whose surface was not proven gone is UNCONFIRMED, full stop, so
 * no token from the host can promote the report to "nothing was released".
 *
 * Provenance of the boundary rule, kept straight because the two seams differed:
 * what R5 measured was the removed STATUS read, an unanchored ALTERNATION
 * (`wh_close_status=(unreleased|unconfirmed)`), which accepted `unreleasedXYZ`
 * as `unreleased`. That seam is gone, not re-armed. The CATEGORY read has always
 * been a character class and no defect in it was reproduced; the widening below
 * is the same boundary discipline applied here PRECAUTIONARILY, not a fix for a
 * measured category bug.
 *
 * The rule: a token counts only as a COMPLETE word. The class deliberately spans
 * more than the vocabulary (letters, digits, `-`, `_`) so a token carrying a
 * suffix is captured WHOLE and then fails the allow-list; a class limited to the
 * vocabulary's own characters could instead stop at the suffix and hand back a
 * valid prefix. It stops at `)` so the adapter's parenthesised diagnostic still
 * parses. Two different category tokens in one stream are contradictory evidence
 * and degrade to unknown-failure rather than letting first-match win.
 *
 * None of this makes the category authoritative: it stays an informational hint
 * about the FAILURE, never evidence of host state, and the verdict is UNCONFIRMED
 * regardless of what it says.
 */
function whCloseCategory(stderr: string): string {
  const seen = new Set<string>();
  for (const m of stderr.matchAll(/wh_close_category=([A-Za-z0-9_-]+)/g)) {
    seen.add(m[1]);
  }
  if (seen.size !== 1) return "unknown-failure";
  const only = [...seen][0];
  return WH_CLOSE_CATEGORIES.has(only) ? only : "unknown-failure";
}

/**
 * Task 1304 r3: the layer REFUSED the close because the handle is the surface this
 * controller runs in (exit 4, token `wh_close_refused=own-surface`). Nothing was closed,
 * and that is said as such — never as a success, and never as an unconfirmed release.
 * Same closed-vocabulary rule as whCloseCategory: only the exact token is read.
 */
function whCloseRefused(status: number, stderr: string): boolean {
  return status === 4 && /(^|[^A-Za-z0-9_-])wh_close_refused=own-surface([^A-Za-z0-9_-]|$)/m.test(stderr);
}

/**
 * Task 1304 r9 (R07): the layer's OWN refusal lines are relayed, so the operator learns that
 * nothing was closed because the surface is not proven this session's, and which command
 * closes it by hand. Only lines the layer generated are taken — `[workspace-host] …
 * REFUSED … wh_close_refused=unproven|unresolved` — never the rest of the stream, which
 * stays unrelayed (#1162: adapter stderr can carry pane text or credentials). Control,
 * line-separator and bidi characters are removed and each line is bounded.
 */
function whRefusalLines(stderr: string): string[] {
  return stderr.split("\n")
    .filter((l) => /^\[workspace-host\] .*REFUSED.*wh_close_refused=(unproven|unresolved)([^A-Za-z0-9_-]|$)/.test(l))
    .map((l) => l.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]/g, "").slice(0, 600));
}

// ── output ──────────────────────────────────────────────────────────────────
function err(msg: string): void {
  process.stderr.write(`ERR ${msg}\n`);
}

function log(msg: string): void {
  process.stdout.write(`[session-cleanup] ${msg}\n`);
}

function usage(code: number): never {
  process.stdout.write(USAGE + "\n");
  process.exit(code);
}

function requireDeps(): void {
  for (const c of ["telepty", "jq"]) {
    // jq is no longer used by THIS file (JSON.parse replaced it), but it is still
    // used by bin/lib/telepty-listing.sh below and by bin/wh-cli.sh's adapters, and
    // the exit-2 contract is the same either way. Dropping the check would turn a
    // named missing dependency into an unexplained empty verdict two layers down.
    if (!commandExists(c)) {
      err(`${c} not found in PATH`);
      process.exit(2);
    }
  }
}

// ── the single choke point for this script's evidence ───────────────────────
/**
 * `telepty list --json`, fail-fast if the result is not parseable JSON. Prevents
 * silent "session not found" reports when the real cause is a contaminated stdout
 * (e.g. a daemon-version-mismatch banner from the wrong telepty binary on PATH —
 * task #400 root cause).
 *
 * It is also the SINGLE choke point for this script's evidence: killParent,
 * closeWorkspaceFor, wh close-for-sid and deleteSessionRegistry are all downstream
 * of it, on both the single-sid and the batch paths. That is why the #835 trust
 * check belongs here and nowhere else — one guard covers every destructive step,
 * and no path can reach a teardown without passing it.
 *
 * `telepty` is invoked bare, as the shell did: PATH is the seam (this script does
 * not harden it), which is what lets the guards put a stub in front.
 */
function teleptyListJson(): string {
  const r = spawnSync("telepty", ["list", "--json"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  if (r.error || (r.status ?? 1) !== 0) {
    err("telepty list --json exited non-zero");
    process.exit(3);
  }
  const raw = chomp(r.stdout ?? "");
  if (!isJson(raw)) {
    err("telepty list --json returned non-JSON output (telepty binary/daemon version mismatch?)");
    err("first 200 bytes of stdout:");
    process.stderr.write(Buffer.from(raw, "utf8").subarray(0, 200).toString("utf8"));
    process.stderr.write("\n");
    err(`PATH=${env.PATH ?? ""}`);
    err(`which telepty: ${whichTelepty()}`);
    process.exit(3);
  }
  // `jq -e .` is loud on empty input (exit 4) but exits 0 on `[]`, so the check
  // above passes a refusal straight through — the #400 guard was built for the
  // THROW-shaped failure and an auth refusal is not that shape. An empty list is
  // the only ambiguous answer, and it is precisely the answer that authorizes
  // destruction, so it has to be corroborated before it is believed.
  const { trusted, verdict } = listingTrusted(raw);
  if (!trusted) {
    err(
      `telepty list --json returned [] but the daemon answered '${verdict}' — that is a refusal/failure, not an absence, and an absence is the only thing that may authorize closing a surface or deleting a registry entry. Refusing to clean anything.`,
    );
    switch (verdict) {
      case "unauthorized":
        err("the daemon rejected the credential — check authToken in ~/.telepty/config.json is readable, then re-run");
        break;
      case "unreachable":
        err(
          `no answer from the daemon on 127.0.0.1:${env.TELEPTY_PORT || "3848"} — every live session is its child, so 'unreachable' is not evidence that any session is gone`,
        );
        break;
      case "broken":
        err("the daemon answered with an error status — treat the listing as unusable, not as empty");
        break;
      default:
        break;
    }
    process.exit(3);
  }
  return raw;
}

/** `jq -e .` — valid JSON of any type, and loud (false) on empty input. */
function isJson(raw: string): boolean {
  if (raw === "") return false;
  try {
    JSON.parse(raw);
    return true;
  } catch {
    return false;
  }
}

/** `command -v telepty || echo NOT_FOUND`, for the #400 diagnostic. */
function whichTelepty(): string {
  for (const dir of (env.PATH || "").split(path.delimiter)) {
    if (dir && executable(path.join(dir, "telepty"))) return path.join(dir, "telepty");
  }
  return "NOT_FOUND";
}

/** The parsed listing, or [] for any shape that is not an array (jq `.[]` on a non-array yields nothing). */
function listing(): Array<Record<string, unknown>> {
  const parsed: unknown = JSON.parse(teleptyListJson());
  return Array.isArray(parsed) ? (parsed as Array<Record<string, unknown>>) : [];
}

/**
 * Every listing row for <sid>, from ONE listing. rows[0] is exactly the legacy
 * session_info record (JSON'd by the caller; empty when absent). #1162: the rest
 * are kept only so a duplicate can deny the pinned metadata clear.
 */
function sessionRows(sid: string): Array<Record<string, unknown>> {
  return listing().filter((s) => s && s.id === sid);
}

/** disconnected_sids → DISCONNECTED sessions, excluding PROTECTED. */
function disconnectedSids(): string[] {
  return listing()
    .filter((s) => s && s.healthStatus === "DISCONNECTED" && s.id !== PROTECTED_SID)
    .map((s) => String(s.id));
}

// ── the destructive steps ───────────────────────────────────────────────────
/**
 * Routes through the Workspace Host adapter seam, now via bin/wh-cli.sh.
 * Adapters: cmux / warp / headless(no-op). ADR 2026-05-20. Per verdict 2026-05-30
 * this is the SOLE surface-close path — telepty no longer actuates surface close
 * (it probes liveness + emits surface_orphaned only). The adapter's wh_close is
 * idempotent, so a transient double-close during the telepty-side rollout is
 * harmless (re-probe → already-gone → 0).
 *
 * #1162: returns FALSE for an observed non-zero close and TRUE otherwise, so the
 * failure reaches the process exit status instead of dying in a log line. "No
 * host id mapped" stays TRUE: no close was attempted, so there is no close result
 * to propagate — that gap is a separate open limitation, not a failure measured
 * here.
 */
/**
 * Task 1304 r9 (R01): `wh adopt-for-sid <sid> <json>` — the layer proves the session's
 * telepty binding (surface in workspace, the owner's tty and start) while the owner is
 * alive and records it, so the close after Step 1's teardown can prove the workspace from
 * the record. 0 = adopted or nothing to adopt (said only by the layer); anything else is
 * logged and changes nothing.
 */
function adoptBeforeTeardown(sid: string, json: string): void {
  const r = captureBoth(WH_CLI, ["adopt-for-sid", sid, json]);
  if (r.status === 0) return;
  for (const line of whRefusalLines(r.stderr)) log(`relayed from the layer: ${line}`);
  log(`workspace host could not record ${sid}'s workspace before teardown (rc ${r.status}) — nothing was written; the close below decides as before`);
}

function closeWorkspaceFor(sid: string, json: string): boolean {
  // Keep the SID and saved row through proof and mutation. A handle alone
  // can resolve to another session after teardown.
  const closed = captureBoth(WH_CLI, ["close-for-sid", sid, json, "--report-host-id"]);
  const mapped = chomp(closed.stdout);
  if (closed.status === 0 && !mapped) {
    log(`no workspace host id mapped for ${sid}; skipping`);
    return true;
  }
  const hostId = mapped || "by sid";
  if (closed.status === 0) {
    log(`workspace host closed: ${sid} (${hostId})`);
    return true;
  }
  if (whCloseRefused(closed.status, closed.stderr)) {
    log(`workspace host close REFUSED for ${sid} (${hostId}): that surface is this controller's own — nothing was closed`);
    err(`workspace host close refused for ${sid} (${hostId}): own surface`);
    return false;
  }
  // #1162: a non-zero close is not "already closed?" — that asserted an absence no
  // adapter reported. Nor is it "nothing was released": the adapter's liveness
  // boolean is an actuation guard, not an observation of what the close did, so
  // the only honest verdict is UNCONFIRMED with the adapter's bounded category
  // and none of its text.
  const category = whCloseCategory(closed.stderr);
  for (const line of whRefusalLines(closed.stderr)) log(`relayed from the layer: ${line}`);
  log(`workspace host close failed for ${sid} (${hostId}): release UNCONFIRMED — neither release nor retention was observed [${category}]`);
  err(`workspace host close non-zero for ${sid} (${hostId}) [${category}]`);
  return false;
}

/**
 * `ps -eo pid,ppid,command` rows. The -o set is portable across BSD/macOS +
 * GNU/Linux (same columns as orchestrator-boot.sh:48 / session-reconciler.sh) —
 * this is the one place an OS branch could have lived and the shell did not need
 * one either. Routed through CLEANUP_PS_CMD so tests can inject a fixed table
 * without touching the real process list.
 */
function psSnapshot(): string {
  return capture(CLEANUP_PS_CMD, ["-eo", "pid,ppid,command"], { env: PS_ENV }).stdout;
}

/** awk's default field splitting: runs of whitespace, leading whitespace ignored. */
function fields(line: string): string[] {
  return line.trim().split(/\s+/);
}

/**
 * SELF pid plus every ancestor pid (walk the ppid chain up to pid 1). Mirrors
 * orchestrator-boot.sh:54 (#539): used to never SIGTERM the bridge we are running
 * inside. The 64-hop cap is the shell's cycle / runaway guard.
 */
function selfAncestry(snap: string): string[] {
  const rows = snap.split("\n");
  const out: string[] = [];
  let pid = CLEANUP_SELF_PID;
  let hops = 0;
  while (pid !== "" && Number(pid) > 1) {
    out.push(pid);
    let ppid = "";
    for (const row of rows) {
      const f = fields(row);
      if (f[0] === pid) {
        ppid = f[1] ?? "";
        break;
      }
    }
    if (ppid === "") break;
    pid = ppid;
    hops += 1;
    if (hops > 64) break;
  }
  return out;
}

/**
 * True when <pid> is the cleanup process itself, one of its ancestors, or an
 * explicitly env-provided orchestrator bridge PID (ORCHESTRATOR_BRIDGE_PIDS,
 * comma/space separated). #606 (cleanup side of #539): SIGTERMing such a PID fires
 * inside the orchestrator's own process tree and cascades a DELETE 'Session
 * destroyed' close to the live control tower. This happens when <sid> was spawned
 * surface-less (forbidden) so its `telepty allow` process is a sibling/child under
 * the tower.
 */
function pidIsSelfOrAncestor(pid: string): boolean {
  return selfOrAncestorIn(psSnapshot(), pid);
}

/** pidIsSelfOrAncestor against a snapshot the caller already holds (#1162). */
function selfOrAncestorIn(snap: string, pid: string): boolean {
  if (!pid) return false;
  if (/[^0-9]/.test(pid)) return false; // numeric pids only
  if (selfAncestry(snap).includes(pid)) return true;
  // `${bridge_pids//,/ }` then word-splitting: commas AND whitespace separate.
  for (const bp of (env.ORCHESTRATOR_BRIDGE_PIDS || "").split(/[,\s]+/)) {
    if (bp && pid === bp) return true;
  }
  return false;
}

/**
 * Task 1270 C3-B: is an exact `[node] <…/>telepty allow-create-v1 … --id <sid>` bridge (the boot's
 * versioned create-only verb) running? Detection ONLY — its result is never a kill target; the caller
 * refuses the whole cleanup. Its own read; the kill below keeps its fresh read and ancestry check.
 * C3 (PS-UNKNOWN): the view is KNOWN only when the existing capture transport reports exit 0 (a spawn
 * error, the default output bound or a signal is nonzero there) AND stdout is a newline-terminated table
 * headed `PID PPID COMMAND`; header-only is a known EMPTY view. Anything else is unknown, never absence.
 */
type InitialView = "known-versioned" | "known-no-versioned" | "unknown:query-failed" | "unknown:malformed";
function initialProcessView(sid: string): InitialView {
  // The initial query ONLY: a 2000 ms deadline; its own child is ended with SIGKILL (a timeout is r.error → 127 → unknown).
  const r = capture(CLEANUP_PS_CMD, ["-eo", "pid,ppid,command"], { timeout: 2000, killSignal: "SIGKILL", env: PS_ENV });
  if (r.status !== 0) return "unknown:query-failed";
  const rows = r.stdout.split("\n");
  if (!r.stdout.endsWith("\n") || !/^\s*PID\s+PPID\s+COMMAND\s*$/.test(rows[0]!)) return "unknown:malformed";
  for (const row of rows.slice(1)) {
    const cmd = fields(row).slice(2); // pid ppid command…
    const i = cmd.length > 0 && ["node", "nodejs"].includes(path.basename(cmd[0]!)) ? 1 : 0;
    if (cmd[i] === undefined || path.basename(cmd[i]!) !== "telepty" || cmd[i + 1] !== "allow-create-v1") continue;
    for (let j = i + 2; j + 1 < cmd.length; j++) if (cmd[j] === "--id" && cmd[j + 1] === sid) return "known-versioned";
  }
  return "known-no-versioned";
}

/**
 * Find the `node ... telepty allow --id <sid> ...` process and SIGTERM it. Its
 * child wrapped CLI (claude/codex/gemini/...) dies with it.
 *
 * The shell matched with awk's `$0 ~ ("telepty allow --id " s " ")`, which builds
 * an ERE from the sid. This is a LITERAL substring match instead: identical for
 * every sid without a regex metacharacter, and strictly NARROWER for one that has
 * a `.` — where the ERE could select a different session's process. Narrower is
 * the safe direction on a kill selector: a miss falls through to the existing
 * "already exited?" arm and the surface close + registry DELETE still run, whereas
 * an over-match SIGTERMs the wrong session.
 */
function killParentTeleptyAllow(sid: string): void {
  const needle = `telepty allow --id ${sid} `;
  let pid = "";
  for (const row of psSnapshot().split("\n")) {
    if (row.includes(needle)) {
      pid = fields(row)[0] ?? "";
      break;
    }
  }
  if (!pid) {
    log(`no parent telepty-allow process for ${sid} (already exited?)`);
    return;
  }
  // #606/#539 self/ancestor guard — refuse to SIGTERM a PID inside the
  // orchestrator's own process tree. Skip the kill ONLY; cleanupOne still runs the
  // surface close + registry DELETE. Applies regardless of --force, because force
  // only gates the PROTECTED_SID string check in cleanupOne, never this kill — so
  // no force path can ever signal our own tree.
  if (pidIsSelfOrAncestor(pid)) {
    err(
      `refusing to SIGTERM PID ${pid} for ${sid} — it is in the orchestrator's own process tree; this session was spawned surface-less (forbidden). Close it from the user's terminal.`,
    );
    return;
  }
  if (runQuiet(KILL_CMD, ["-TERM", pid]) === 0) {
    log(`killed parent telepty-allow PID ${pid} for ${sid}`);
  } else {
    log(`kill -TERM PID ${pid} failed for ${sid} (may be exiting)`);
  }
}

/**
 * DELETE /api/sessions/<sid> on the local daemon (daemon.js:2367).
 * 200 = removed, 404 = already gone (after parent kill).
 */
function deleteSessionRegistry(sid: string): void {
  const port = env.TELEPTY_PORT || "3848";
  // The status is discarded, the bytes are not — bash's `$(curl … || true)`. NOT
  // `|| echo "000"`: with -w '%{http_code}' curl prints `000` on a connect failure
  // and ALSO exits non-zero, so the echo idiom appended a second copy and produced
  // `000000` — matching no arm and reaching the catch-all. That is why the
  // no-answer case never had a voice here even after it was given one.
  const http = chomp(
    capture("curl", [
      "-s", "-o", "/dev/null", "-w", "%{http_code}",
      // With no token the header carries no content, and curl DROPS such a header
      // rather than sending an empty one — degraded means "no credential
      // presented", never "empty credential presented as if it were valid".
      "-H", `x-telepty-token: ${teleptyAuthToken()}`,
      "-X", "DELETE", `http://127.0.0.1:${port}/api/sessions/${sid}`,
    ]).stdout,
  );
  switch (http) {
    case "200":
      log(`DELETE /api/sessions/${sid} → 200 (removed from registry)`);
      break;
    case "404":
      log(`DELETE /api/sessions/${sid} → 404 (already gone — parent kill propagated)`);
      break;
    // A refusal is not an unexpected status. Folded into the catch-all it read as
    // "unexpected; manual verify", which says nothing about what to verify — while
    // the actual consequence is a session left in the daemon registry forever,
    // accumulating exactly the way the 21 stale entries of 2026-05-17 did. Named
    // separately, and on stderr, because the operator has to act on it.
    case "401":
    case "403":
      err(
        `DELETE /api/sessions/${sid} → ${http} (daemon refused the credential — the entry STAYS in the daemon registry; check authToken in ~/.telepty/config.json is readable, then re-run)`,
      );
      break;
    // curl's own failure lands here as the literal "000" it printed before exiting
    // non-zero. It shares the refusal's consequence — the entry stays in the
    // registry — but not its cause, and "unexpected" told the operator neither. (#835)
    case "000":
      err(
        `DELETE /api/sessions/${sid} → no answer from the daemon (the entry STAYS in the daemon registry; nothing was removed — re-run once the daemon answers)`,
      );
      break;
    default:
      log(`DELETE /api/sessions/${sid} → ${http} (unexpected; manual verify)`);
  }
}

/**
 * Best-effort: a cleaned session often has no dispatch record at all (a
 * hand-spawned or already-pruned one), and that must not fail the cleanup.
 *
 * --all (#853): a sid carries ONE RECORD PER DISPATCH, and this is a fact about the
 * SESSION — it is gone, so every live record for it is gone. Without --all the
 * registry's singular lookup retired exactly one and left the rest in the --live
 * set permanently, polled forever and HOLDing on every reconcile tick. The more a
 * worker was talked to, the more ghosts its cleanup left behind; the only way to
 * drain them was to re-run this by hand, once per ghost.
 */
function registryCleaned(sid: string): void {
  if (!registryAvailable(DISPATCH_REGISTRY_PY)) return;
  const observe = registryInvocation(DISPATCH_REGISTRY_PY, ["observe", "--sid", sid, "--kind", "session_absent_observed", "--all"], process.platform);
  if (runQuiet(observe.cmd, observe.args, registryEnvironment()) !== 0) {
    return;
  }
  const lifecycle = registryInvocation(DISPATCH_REGISTRY_PY, ["set-lifecycle", "--sid", sid, "--state", "cleaned", "--all"], process.platform);
  runQuiet(lifecycle.cmd, lifecycle.args, registryEnvironment());
}

// ── #1170 report capture before teardown ────────────────────────────────────
// `cleaned` is a retired lifecycle and prune reclaims retired rows, so a report a
// confined worker wrote but nobody captured would vanish with the session. Every
// complete item is captured into the inbox FIRST, in-process (no telepty, no
// notice); a capture that fails refuses the cleanup and changes nothing. There is
// deliberately no flag that skips this.
function reportDeps(): PumpDeps {
  return defaultPumpDeps({
    stateDir: env.DISPATCH_STATE_DIR || path.join(path.dirname(path.dirname(path.resolve(DISPATCH_REGISTRY_PY))), "state", "dispatch"),
    registryScript: DISPATCH_REGISTRY_PY, telepty: env.TELEPTY || "telepty", orchestratorSid: PROTECTED_SID, nowIso: "",
  });
}

/** true = every complete item is captured (or the registry is absent); false = refuse the cleanup. */
function captureReportsBeforeCleanup(sid: string): boolean {
  if (!registryAvailable(DISPATCH_REGISTRY_PY)) return true; // same absence rule as registryCleaned
  let summary: ReturnType<typeof captureForSid>;
  try {
    summary = captureForSid(sid, reportDeps());
  } catch {
    summary = { ok: false, records: 0, captured: 0, failed: 1, errors: ["capture_exception"] };
  }
  if (summary.captured > 0) log(`report capture: ${sid} captured=${summary.captured}`);
  if (summary.ok) return true;
  err(`REPORT_CAPTURE_FAILED for ${sid}: ${summary.errors.join(" ") || "unknown"} — cleanup refused; ` +
    "worker files and registry records are preserved (see bin/dispatch-tracker.sh report-status)");
  return false;
}

/** After a successful cleanup: an obligation with no REPORT becomes a `cleaned` failure notice, never done. */
function reportCleaned(sid: string): void {
  if (!registryAvailable(DISPATCH_REGISTRY_PY)) return;
  try {
    const n = recordCleaned(sid, reportDeps());
    if (n > 0) log(`report obligation: ${sid} cleaned with no REPORT captured (${n} record(s); failure notice pending)`);
  } catch {
    log(`report obligation: ${sid} cleaned-failure record not written (report-pump will raise exited/gone)`);
  }
}

// ── #1162 pinned agent-metadata clear (display-only) ────────────────────────
// A fixed tuple captured ONCE before the listing, corroborated against the listed
// owner in ONE ps snapshot, then handed to the adapter as an exact pin that it
// revalidates before its RPC. It is never kill/close/DELETE authority, and no
// outcome here changes closeOk, the DELETE, registryCleaned or the exit status.
const SID_V1 = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$/;
const UUID_RE = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;
const HASH_RE = /^[0-9a-f]{64}$/;
const BINDING_KEYS = ["v", "sid", "task", "attempt", "manifest_hash", "workspace_id", "surface_id", "terminal_lifecycle_id"];

interface MetaCapture {
  stage: string;
  attempt: string;
  hash: string;
  surface: string;
  lifecycle: string;
  supervisor: number;
  child: number;
}

const plainObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const exactKeys = (o: Record<string, unknown>, keys: readonly string[]): boolean =>
  Object.keys(o).length === keys.length && keys.every((k) => Object.prototype.hasOwnProperty.call(o, k));
const safePid = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v > 1;

/** The sealed binding + running owner of <sid>, or the reason it could not be captured. Never throws. */
function captureAgentBinding(sid: string): MetaCapture | string {
  try {
    if (!SID_V1.test(sid)) return "invalid-sid";
    if (!fs.existsSync(AGENT_BINDING_JS)) return "reader-missing";
    const stage = path.join(defaultPathConfig().sessionsRoot, sid);
    const r = spawnSync(process.execPath, [AGENT_BINDING_JS, "--stage", stage, "--sid", sid, "--with-owner"], {
      encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 10000, maxBuffer: 1 << 20,
    });
    if (r.error) return (r.error as NodeJS.ErrnoException).code === "ETIMEDOUT" ? "capture-timeout" : "capture-failed";
    if (r.status === 20) return "binding-missing";
    if (r.status !== 0) return "binding-invalid";
    let out: unknown;
    try { out = JSON.parse(r.stdout ?? ""); } catch { return "capture-invalid"; }
    if (!plainObject(out) || !exactKeys(out, ["binding", "launch", "owner"])) return "capture-invalid";
    const b = out.binding, o = out.owner;
    if (!plainObject(b) || !exactKeys(b, BINDING_KEYS) || b.v !== 1 || b.sid !== sid ||
        typeof b.manifest_hash !== "string" || !HASH_RE.test(b.manifest_hash) ||
        typeof b.attempt !== "string" || !UUID_RE.test(b.attempt) ||
        typeof b.surface_id !== "string" || !UUID_RE.test(b.surface_id) ||
        typeof b.terminal_lifecycle_id !== "string" || !UUID_RE.test(b.terminal_lifecycle_id) ||
        !plainObject(o) || !exactKeys(o, ["supervisor_pid", "child_pid"]) ||
        !safePid(o.supervisor_pid) || !safePid(o.child_pid) || o.supervisor_pid === o.child_pid) {
      return "capture-invalid";
    }
    return { stage, attempt: b.attempt, hash: b.manifest_hash, surface: b.surface_id,
      lifecycle: b.terminal_lifecycle_id, supervisor: o.supervisor_pid, child: o.child_pid };
  } catch {
    return "capture-failed";
  }
}

/** The one reason the pinned clear may not run, or "" when it may. */
function metaClearVeto(rows: Array<Record<string, unknown>>, cap: MetaCapture | string): string {
  if (rows.length > 1) return "listing-duplicate";
  if (typeof cap === "string") return cap;
  const owner = rows[0]?.ownerPid;
  if (owner === undefined || owner === null) return "owner-missing";
  if (!safePid(owner)) return "owner-malformed";
  // ONE snapshot for every identity and for the self/ancestor guard. Rows whose
  // first two fields are not decimal (the header, garbage) are not identities.
  const snap = psSnapshot();
  const ppids = new Map<number, number[]>();
  for (const row of snap.split("\n")) {
    const [p, pp] = fields(row);
    if (p === undefined || pp === undefined || !/^[0-9]+$/.test(p) || !/^[0-9]+$/.test(pp)) continue;
    ppids.set(Number(p), [...(ppids.get(Number(p)) ?? []), Number(pp)]);
  }
  for (const pid of [owner, cap.supervisor, cap.child]) {
    const n = ppids.get(pid)?.length ?? 0;
    if (n === 0) return "ps-missing";
    if (n > 1) return "ps-duplicate";
  }
  if (ppids.get(cap.supervisor)![0] !== owner || ppids.get(cap.child)![0] !== cap.supervisor) return "owner-mismatch";
  if ([owner, cap.supervisor, cap.child].some((pid) => selfOrAncestorIn(snap, String(pid)))) return "self-or-ancestor";
  return "";
}

/** Log-only: the exact captured pin goes through the existing wh-cli door; its rc changes nothing else. */
function clearAgentMetaPinned(sid: string, rows: Array<Record<string, unknown>>, cap: MetaCapture | string): void {
  let veto: string;
  try { veto = metaClearVeto(rows, cap); } catch { veto = "check-failed"; }
  if (veto || typeof cap === "string") {
    log(`agent-meta clear skipped: ${sid} (${veto || "capture-failed"})`);
    return;
  }
  const r = wh(["agent-meta-clear", sid, "--stage", cap.stage, "--expect-attempt", cap.attempt,
    "--expect-hash", cap.hash, "--expect-surface", cap.surface, "--expect-lifecycle", cap.lifecycle]);
  const done = r.status === 0 ? /^agent_meta clear=(cleared|absent)\n$/.exec(r.stdout) : null;
  if (done) log(`agent-meta clear: ${sid} (${done[1]})`);
  else log(`agent-meta clear not applied: ${sid} rc=${r.status}`);
}

/**
 * 0 on success (including the idempotent no-op), 1 on the Rule 28 protected
 * refusal, and 1 on an observed non-zero workspace-host close (#1162).
 *
 * A failed close does not shorten the teardown: the settle, the registry DELETE
 * and every guard above them still run exactly as before, because the surface
 * being in an unknown state is a reason to finish draining the session, not to
 * abandon it half-done. What it does withhold is the CLAIM — registryCleaned is
 * not called, so no dispatch record is marked `cleaned` on the strength of a
 * teardown whose central step was never observed to succeed. That is the
 * withholding of an assertion, not a rollback: nothing done here is undone, and
 * nothing about the surface is retained or asserted to be retained.
 */
function cleanupOne(sid: string, force: boolean): number {
  if (sid === PROTECTED_SID && !force) {
    err(`refusing to clean protected session '${PROTECTED_SID}' (pass --force to override)`);
    return 1;
  }
  // Task 1270 C3-B: BEFORE capture/listing/kill/close/DELETE/retirement, and --force does not override it.
  // Provisional no-kill mode pending an operator-clear/custody design; not an identity proof.
  const view = initialProcessView(sid);
  if (view === "known-versioned") {
    err(`refusing to clean '${sid}': a versioned 'telepty allow-create-v1' bridge for it is running; nothing was captured, signalled, closed or deleted`);
    return 1;
  }
  // #1170: reports before any kill/close/DELETE; a failed capture refuses the whole cleanup.
  if (!captureReportsBeforeCleanup(sid)) return 1;
  // C3 (PS-UNKNOWN): an unverified initial view authorizes no teardown, --force included; reports stay captured.
  if (view !== "known-no-versioned") {
    err(`refusing to clean '${sid}': process-view-unverified (${view.slice("unknown:".length)}) — reports were captured first; nothing was listed, signalled, closed, deleted or retired`);
    return 1;
  }
  // #1162: capture strictly BEFORE the one listing; its failure is only a skip reason.
  const cap = captureAgentBinding(sid);
  const rows = sessionRows(sid);
  const info = rows[0] ? JSON.stringify(rows[0]) : "";
  if (!info) {
    // telepty-orphan: gone from telepty but the terminal surface may still be
    // alive (idle worker deregistered → cmux workspace lingers, #323/#340). Step 4
    // requires BOTH surfaces cleaned regardless of telepty state. `info` is EMPTY
    // here, so allow the orphan lookup and title checks in close-for-sid.
    // DELETE backup still runs to drop any registry residue.
    log(`session not in telepty list: ${sid} (already cleaned or never registered); closing terminal surface by sid`);
    // #1162: no observed session, so no owner to corroborate — never a metadata clear.
    log(`agent-meta clear skipped: ${sid} (no-observed-session)`);
    // #1162: this arm DID attempt a close, so bind its status exactly as the
    // normal arm binds the closeWorkspaceFor result — discarding it reported a
    // success the adapter never gave. captureBoth rather than wh because the
    // category token is on fd 2; the stream itself is still never relayed, only
    // the closed vocabulary that whCloseCategory owns and the layer's own labelled
    // refusal lines (whRefusalLines, task 1304 r9). The no-mapping case is
    // unaffected: the adapter returns 0 when the lookup found no host id, so
    // there is no close and no failure to propagate.
    const closed = captureBoth(WH_CLI, ["close-for-sid", sid]);
    const closeOk = closed.status === 0;
    if (!closeOk && whCloseRefused(closed.status, closed.stderr)) {
      log(`workspace host close REFUSED for ${sid} (by sid): that surface is this controller's own — nothing was closed`);
      err(`workspace host close-for-sid refused for ${sid}: own surface`);
    } else if (!closeOk) {
      const category = whCloseCategory(closed.stderr);
      for (const line of whRefusalLines(closed.stderr)) log(`relayed from the layer: ${line}`);
      log(`workspace host close failed for ${sid} (by sid): release UNCONFIRMED — neither release nor retention was observed [${category}]`);
      err(`workspace host close-for-sid non-zero for ${sid} [${category}]`);
    }
    deleteSessionRegistry(sid);
    if (!closeOk) return 1;
    // #540 — take the cleaned session out of the pollers' way. telepty#60 Stage A:
    // this is LIFECYCLE only. A session disappearing is not a task completing, so
    // the outcome stays unknown and the record keeps its history.
    registryCleaned(sid);
    reportCleaned(sid);
    return 0;
  }
  // #1162 — pinned, display-only metadata clear BEFORE the legacy kill (log-only).
  clearAgentMetaPinned(sid, rows, cap);
  // Task 1304 r9 (R01): BEFORE the process teardown, while the session's owner still runs,
  // the layer may record a cmux session's proven workspace when it has no record identity
  // yet. Never fatal: a refusal writes nothing, and the close below decides as it would have.
  adoptBeforeTeardown(sid, info);
  // Step 1 — kill parent (load-bearing; auto-deregisters most cases)
  killParentTeleptyAllow(sid);
  // Step 2 — workspace host close via adapter seam (best-effort)
  const closeOk = closeWorkspaceFor(sid, info);
  // Brief settle so daemon notices parent death
  sleepMs(500);
  // Step 3 — DELETE registry (force-remove residue)
  deleteSessionRegistry(sid);
  if (!closeOk) return 1;
  // #540 — same lifecycle-only mark on the normal kill+close+DELETE path.
  registryCleaned(sid);
  reportCleaned(sid);
  return 0;
}

/**
 * #1162: 0 when every eligible sid was cleaned, 1 when at least one was not.
 * One failure never stops the sweep — the remaining sids are still eligible and
 * still get their teardown — but it is no longer absorbed: `cleaned:` counts the
 * sids that actually succeeded, and the failures reach the exit status.
 */
function cleanupAllDisconnected(): number {
  const sids = disconnectedSids();
  if (sids.length === 0) {
    process.stdout.write("cleaned: 0 disconnected sessions\n");
    return 0;
  }
  let count = 0;
  let failed = 0;
  for (const sid of sids) {
    if (!sid) continue;
    // The shell's `|| true` kept the LOOP going, which still holds; what it must
    // not keep doing is counting an unfinished teardown as a cleaned session.
    if (cleanupOne(sid, false) === 0) count += 1;
    else failed += 1;
  }
  process.stdout.write(`cleaned: ${count} disconnected sessions\n`);
  return failed > 0 ? 1 : 0;
}

/**
 * jq's `[.id] | inside($keep)` is `$keep | contains([.id])`, and for STRINGS
 * jq's `contains` is SUBSTRING containment, not equality — measured:
 * `["foo"] | inside(["foobar"])` is `true`. So `--keep foobar` also protects the
 * sid `foo`. Reproduced rather than tightened: tightening it to equality would
 * make this port kill sessions the shell script kept, which is the one direction
 * a cleanup tool may not drift in.
 */
function keptByList(id: string, keep: string[]): boolean {
  return keep.some((k) => k.includes(id));
}

/**
 * Every session not in the keep-list and not protected. #1162: same aggregation
 * as cleanupAllDisconnected — 0 when all succeeded, 1 when any did not.
 */
function cleanupAllUnused(keepCsv: string): number {
  const keep = keepCsv.split(",").filter((s) => s.length > 0);
  const sids = listing()
    .filter((s) => s && s.id !== PROTECTED_SID && !keptByList(String(s.id), keep))
    .map((s) => String(s.id));
  if (sids.length === 0) {
    process.stdout.write("cleaned: 0 unused sessions\n");
    return 0;
  }
  let count = 0;
  let failed = 0;
  for (const sid of sids) {
    if (!sid) continue;
    if (cleanupOne(sid, false) === 0) count += 1;
    else failed += 1;
  }
  process.stdout.write(`cleaned: ${count} unused sessions\n`);
  return failed > 0 ? 1 : 0;
}

function main(argv: string[]): void {
  if (argv.length === 0) usage(1);
  requireDeps();

  let modeAllDisc = false;
  let modeAllUnused = false;
  let force = false;
  let sid = "";
  let keepList = "";
  let i = 0;
  while (i < argv.length) {
    const a = argv[i]!;
    if (a === "-h" || a === "--help") usage(0);
    else if (a === "--all-disconnected") { modeAllDisc = true; i += 1; }
    else if (a === "--all-unused") { modeAllUnused = true; i += 1; }
    else if (a === "--keep") {
      if (argv.length - i < 2) { err("--keep requires <sid>"); process.exit(1); }
      keepList = (keepList ? keepList + "," : "") + argv[i + 1]!;
      i += 2;
    } else if (a === "--force") { force = true; i += 1; }
    else if (a.startsWith("--")) { err(`unknown flag: ${a}`); process.exit(1); }
    else {
      if (sid) { err(`unexpected positional arg: ${a}`); process.exit(1); }
      sid = a;
      i += 1;
    }
  }

  // Worker-guard (#524, Defense in Depth): session lifecycle (spawn + de-spawn) is
  // the orchestrator's exclusive domain. A spawned worker carries
  // AIGENTRY_WORKER_SESSION=1 (dispatch.sh:97); refuse fail-fast before any
  // kill/close so a worker can never mass-kill peers via --all-unused. The
  // orchestrator and the autonomous reconciler daemon run WITHOUT this marker, so
  // both pass. Precedent: dispatch.sh:70 install_worker_git_guard.
  if (env.AIGENTRY_WORKER_SESSION) {
    err(
      "session-cleanup.sh is orchestrator-only — refusing to run from a worker session (AIGENTRY_WORKER_SESSION set). Session lifecycle is the orchestrator's domain.",
    );
    process.exit(4);
  }

  if (modeAllDisc) {
    if (sid) { err("--all-disconnected does not take a sid argument"); process.exit(1); }
    process.exit(cleanupAllDisconnected());
  }

  if (modeAllUnused) {
    if (sid) { err("--all-unused does not take a sid argument"); process.exit(1); }
    process.exit(cleanupAllUnused(keepList));
  }

  if (!sid) { err("<sid> required (or use --all-disconnected / --all-unused)"); usage(1); }
  // `set -e` on the shell's last statement: a protected refusal (1) is the
  // script's exit status — and since #1162 so is an observed non-zero workspace
  // host close, which used to be reported on both streams and then exited 0.
  process.exit(cleanupOne(sid, force));
}

// ── __probe: the test seam that replaced `source session-cleanup.sh` ────────
// tests/dispatch/T52 used to source this script and call kill_parent_telepty_allow
// / pid_is_self_or_ancestor as bash functions. An exec shim exports no shell
// functions, so those behaviours are reachable here instead — same seams
// (CLEANUP_PS_CMD / KILL_CMD / CLEANUP_SELF_PID), same fixtures, same assertions,
// now measuring the code production actually runs. Internal surface: not a flag,
// not in --help, no caller outside tests/dispatch/.
function probe(argv: string[]): never {
  const sub = argv[0];
  if (sub === "kill-parent") {
    // __probe kill-parent <sid> — always 0, as the shell function was.
    killParentTeleptyAllow(argv[1] ?? "");
    process.exit(0);
  }
  if (sub === "pid-is-self-or-ancestor") {
    // __probe pid-is-self-or-ancestor <pid> → 0 self/ancestor/bridge, 1 unrelated.
    process.exit(pidIsSelfOrAncestor(argv[1] ?? "") ? 0 : 1);
  }
  process.stderr.write(`session-cleanup.sh: unknown __probe subcommand: ${String(sub)}\n`);
  process.exit(4);
}

const argv = process.argv.slice(2);
if (argv[0] === "__probe") {
  probe(argv.slice(1));
} else {
  main(argv);
}
