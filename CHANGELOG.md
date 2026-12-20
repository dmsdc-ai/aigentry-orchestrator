# Changelog

All notable changes to the aigentry-orchestrator harness are recorded here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Released versions get a `## [<x.y.z>]` section — `.github/workflows/release.yml`
extracts the matching section as the GitHub Release notes, so a publish fails
without one. Unreleased harness work is still grouped under a dated
`## [<YYYY-MM-DD>]` section beneath the ongoing `## [Unreleased]` working set.

## [0.2.9]

### Added

- Controllers can exchange requests and replies with configured peers over
  telepty (#1291). See `docs/setup/controller-link.md` for setup and pickup.
  The store retains records indefinitely.
- The reconciler checks pending requests, retries eligible sends and reminds
  controllers about replies awaiting pickup. Boot handoffs list open controller
  requests before task rows (#1294).

### Changed

- **Warp workers require tmux** on the PATH of both the launcher and cleanup
  processes (#1304). Warp displays the attached session. The terminal adapter
  uses tmux to read the screen, check liveness and close the worker. Without
  tmux, Warp launch exits with status 2. See `docs/setup/worker-focus.md`.
- Worker login guidance limits reuse of an existing CLI login to the same
  machine and user in a verified isolated worker bound to the approved task,
  session ID and attempt (#1302).

### Fixed

- A registered explicit adapter takes precedence over terminal detection.
  Workers get a usable TERM when the parent supplies an empty value or
  `dumb`. A failed spawn returns a nonzero status without a session ID (#1303).
- Cleanup checks ownership before closing a cmux workspace. Workers hosted
  elsewhere no longer inherit the controller’s cmux variables (#1304).

### Known limitations

Codex readiness remains unresolved on macOS (#1320) and Linux (#1323).
A successful launch alone does not establish readiness. Phase B is excluded.

## [0.2.8] - 2026-11-22

Hotfix for task #1293. Installing this package used to install a second, old
copy of telepty, and that copy's postinstall replaced the telepty daemon
already running on the host. This release removes the telepty dependency
entirely and states the real requirement where it is checked. It also changes
one dispatch exit code (see **Changed**). **If you use 0.2.5-0.2.7, read
"Upgrading from 0.2.5-0.2.7" before you upgrade.**

### Fixed

- **The package no longer installs a nested telepty (#1293).**
  `package.json` declared `"@dmsdc-ai/aigentry-telepty": "^0.8.0"` from 0.2.0
  onward, so every global install of this package also installed a
  telepty 0.8.x under this package. No code in this package has ever imported,
  required or resolved that package — `dispatch`, `orchestrator-boot`, the
  tracker, the reconciler and the auditors all run the `telepty` that PATH, or
  an explicit `TELEPTY`, names — but its **postinstall** ran on the host, and
  telepty's postinstall stops a running daemon whose version differs from its
  own **in both directions**, newer included. Measured on 2026-11-21:
  installing 0.2.7 on a Linux host pulled a nested telepty 0.8.5, whose
  postinstall stopped the supervised 0.11.2 daemon and started 0.8.5 in its
  place. Every tracked inject then failed with `TRACKING_PERSISTENCE_FAILED`,
  because the tracked-injection ledger became a directory store in telepty
  0.10.0 and 0.8.5 cannot write it. The dependency is gone from `dependencies`
  and from the lockfile.

### Upgrading from 0.2.5-0.2.7

Those versions declared a dependency on telepty, so npm installed a telepty
0.8.x inside the orchestrator's install directory. This version declares none.
As the user the telepty daemon runs as, do these steps in this order:

1. Install the latest telepty globally:
   `npm i -g @dmsdc-ai/aigentry-telepty@latest`. telepty 0.11.3 or newer never
   replaces a newer running daemon, and does nothing when it is installed as a
   dependency of another package.
2. Before you upgrade, know what the upgrade removes. This release no longer
   contains a telepty, so upgrading removes the copy of telepty that earlier
   versions carried inside this package's directory
   (`@dmsdc-ai/aigentry-orchestrator` under `npm root -g`). Anything that still
   runs that copy — a shell wrapper, a symlink, a `TELEPTY` variable, or a
   service definition whose program path lies inside this package's
   directory — stops working after the upgrade, until it is pointed at the
   telepty installed in step 1. It is not downgraded: its telepty command or
   daemon program is gone. A daemon already running from that copy may keep
   answering until it stops, and then cannot start again from there. One read
   helps, and it changes nothing: `command -v telepty` shows the file your
   shell runs for `telepty`; if that file lies inside this package's
   directory, your shell runs the copy the upgrade removes. On Windows, in
   PowerShell, `Get-Command telepty` shows the command PowerShell selects for
   `telepty`; in cmd, `where telepty` lists the files named telepty that it
   finds, and does not establish which one cmd runs. It does not show what
   that file runs when it is a wrapper or a symlink, and it does not show what
   a service runs. If you cannot tell whether anything on this host still runs
   that copy, upgrade at a time when a short telepty interruption is
   acceptable.
3. Upgrade the orchestrator: `npm i -g @dmsdc-ai/aigentry-orchestrator`.
4. Read what now runs. These reads change nothing:
   - `command -v telepty` shows the file your shell runs for `telepty`. On
     Windows, in PowerShell, `Get-Command telepty` shows the command
     PowerShell selects; in cmd, `where telepty` lists the files named
     telepty that it finds, not which one cmd runs. It does not show what
     that file runs when it is a wrapper or a symlink, and it does not show
     what a service starts.
   - `telepty --version` shows the version of the telepty your shell runs. It
     does not show the daemon's version.
   - The `version` that the daemon on `TELEPTY_PORT` (default 3848) reports
     from its meta endpoint:

     ```
     ( cd "$(npm root -g)/@dmsdc-ai/aigentry-orchestrator" && . bin/lib/telepty-auth.sh &&
       curl -s --noproxy '*' --max-time 5 -H "x-telepty-token: $(telepty_auth_token)" \
            "http://127.0.0.1:${TELEPTY_PORT:-3848}/api/meta" )
     ```

     This shows the version of the daemon that answers on that port now. It
     does not show which installation that daemon was started from, or what a
     service will start next time. An answer without a `version` field shows
     no version. The orchestrator does none of these steps for you.

   On Windows the commands of steps 1 and 3 and `telepty --version` are the
   same. The daemon read is a bash command that also needs `python3` and
   `curl`. This release has not verified it on Windows.

If they disagree — the CLI and the daemon report different versions, or either
reports a version older than the telepty you installed in step 1 — that alone
does not say why. The daemon may have been started before step 1 and still be
running: telepty 0.11.3 or newer leaves a newer running daemon in place on
purpose. The CLI and the daemon may come from different installations. Or your
shell or a service may still select another copy of telepty: a wrapper script
earlier on PATH, a symlink, a `TELEPTY` variable (the orchestrator runs what it
names), or a service definition written by an older install. telepty's own
documentation describes its daemon and its service. This document prescribes
no command for any of these.

After the upgrade, `aigentry-orchestrator init` (also `--dry-run`, which writes
nothing) checks only the telepty on PATH, by its `telepty boot-capabilities`
document. Where that telepty is installed is not judged. init reads no service
definition, no `TELEPTY` and no running daemon.

### Changed

- **The telepty requirement is stated where it is checked, as a capability.**
  `aigentry-orchestrator init` step 1 reads the sealed `telepty
  boot-capabilities` document instead of only testing that the command exists,
  and applies the boot door's rule (exactly `schema`/`verbs`/`viewer_detach`,
  unique string verbs, a string `viewer_detach`, one line, at most 4096 bytes)
  plus dispatch's verb. No
  telepty on PATH, or a valid document that lacks `allow-create-v1`,
  `inject-bound-v1` or `nondeleting-v1` viewer detach, produces exactly **one**
  message: what was observed, the requirement, that this is
  `@dmsdc-ai/aigentry-telepty` **0.11.1 or later**, and the command
  `npm i -g @dmsdc-ai/aigentry-telepty@latest`. "No telepty on PATH" means
  the lookup answered that there is none and every PATH entry answers ENOENT
  or ENOTDIR for it. Any other answer — a
  lookup that does not establish that, a non-zero exit, a signal, a timeout,
  output that is not a valid document — is reported as inconclusive, with the
  requirement and no install advice. init's old
  message, which called telepty a dependency installed nested under this
  package, is withdrawn.
- **A telepty command that cannot be started is refused by dispatch at once,
  with exit 78.** It used to sleep out the whole registration budget (180000 ms
  for `--spawn-and-dispatch`) and exit 6 advising a longer
  `AIGENTRY_DISPATCH_REGISTER_TIMEOUT_MS`. Now the first listing of the
  registration wait that cannot start the command (`ENOENT` or `EACCES`) exits
  **78 `TELEPTY_CLI_UNAVAILABLE`**. A failing `TELEPTY` override is named, with
  what its file is, and the instruction to correct or unset it, with no install
  command; install advice is given only with no override and when every PATH
  entry answers ENOENT or ENOTDIR for telepty. A telepty that starts keeps exit 6,
  including one whose listing overflows its buffer. **This changes an outcome:**
  a lane that read exit 6 as "not up yet, retry" must read 78 as "fix the host".
- **orchestrator-boot's install advice is given only when a fact justifies it.**
  The verdict (`boot preflight UNSUPPORTED`), exit 3 and the first stderr
  line's form are unchanged. One reason in that line changed: when bash exits
  127 and the lookup below does not establish that no telepty is on PATH, the
  reason no longer says that none is there; it says the exit may be telepty's
  own. A second stderr line names the version and install command only when
  bash exits 127 and every PATH entry answers ENOENT or ENOTDIR for
  `<entry>/telepty` (a PATH that is unset, or any other answer, establishes
  nothing; on Windows this lookup is not taken as evidence, because it has not
  been shown to match Git Bash's), or when the CLI's valid capability document
  lacks `allow-create-v1` or `nondeleting-v1` viewer detach. A daemon whose
  `/api/meta` does not list a required capability gets a line stating that,
  with no restart advice. Anything else gets no second line.

For an ordinary missing telepty the three doors therefore answer:

| Door | Answer |
|---|---|
| `aigentry-orchestrator init` | one warning, exit 0 — telepty is not a hard dependency of init |
| `orchestrator-boot` | exit 3, `boot preflight UNSUPPORTED`, plus the install line on Linux and macOS, when the boot preflight runs; a supervised boot can refuse earlier with exit 2 at its `telepty allow-check` admission |
| `dispatch` | exit 78 `TELEPTY_CLI_UNAVAILABLE` at the registration wait; a dispatch that ends before that wait keeps that branch's own outcome |

Bound delivery to a busy worker keeps exit 78 `BOUND_INJECT_UNSUPPORTED` when
the CLI does not declare `inject-bound-v1` or its answer cannot be read; only
a `telepty-boot-capabilities-v1` document that passes the boot door's own
rule (the one init applies too) and lacks the verb draws upgrade advice. Boot
does not require that verb.

### Also in this release

These changes were merged after 0.2.7 and ship here for the first time. Each
is covered by its own tests in the full suite.

- **Codex idle footer (task #1284).** The dispatch readiness reader recognises
  the idle footer of codex-cli 0.170.0, so a ready Codex worker is no longer
  reported as not ready. Fixtures for earlier footer forms are added. Two
  reader gaps remain open under the same task: a Codex "working" screen and a
  footer row that wraps onto a second line are still not recognised.
- **Opt-in settings from the local workspace line (task #1286).** Nothing
  changes unless a setting is given: a per-launch opt-out of the automatic
  cmux worker restart; two settings that keep the workspace host and the
  reconciler from taking the operator's screen; and, on macOS, a setting that
  gives a confined Codex worker the CA bundle file shipped with the operating
  system. Regression tests are added for the single-attempt submission
  arguments of the dispatch caller and for bounded screen reads and the
  readiness budget.
- **Session names across machines (task #1289).** The shared instructions now
  say that every machine runs a controller session with the same id, that a
  bare id is therefore ambiguous across machines, and how to address the local
  and the remote one. This is instruction text only; tools still address the
  local session by bare id.

### Requirements

- Unchanged from 0.2.6: the telepty daemon and every `telepty allow` bridge must
  run `@dmsdc-ai/aigentry-telepty` 0.11.1 or later for bound delivery and the
  strand report. This release only stops shipping a telepty of its own.

### Release gates

- The lockfile is regenerated without running lifecycle scripts, and a packaging
  suite fails if any dependency section, `npm:` alias, bundled list or override
  names telepty, if `package-lock.json` carries a telepty entry, edge, name,
  alias or URL, if
  any production dependency declares an install script, or if a root
  `npm-shrinkwrap.json` exists at all.
- `.github/workflows/release.yml` carries
  `RELEASE_SECURITY_POLICY_SHA256: UNREVIEWED` until the reviewed
  `release/security/0.2.8/policy.json` exists; the admission gate refuses
  `UNREVIEWED`, so nothing can publish before that review.
- The release scan covers the changed files under `bin`, `src`, `scripts` and
  `tests` and the package manifests (24 files). It completed with exit 0 and 0
  findings. It is a changed-source projection, not whole-repository or
  dependency coverage.
- Publication requires exact integrated CI, including Windows W1 (full suite,
  zero failures and zero skips) and W0 (installed package), followed by registry
  verification.

### Known limits

- Removing the dependency cannot undo an install that already happened: a host
  whose daemon was replaced stays replaced until the operator repairs it. init
  never reads the running daemon.
- A capability probe answers for the **CLI** it resolved, not for the daemon or
  the bridges already running. A bridge started by an older daemon still refuses
  bound delivery with exit 78 after the CLI is upgraded — restart it.
- All Known limits of 0.2.7 still apply.

## [0.2.7] - 2026-11-18

Release-engineering change for task #1282. The package contents are
functionally identical to 0.2.6: no file under `src/` or `bin/` changed. This
release exists to prove the new publishing path. The path scope is recorded in
`release/0.2.7-dispositions.md`; publishing this release closes no task.

### Changed

- **Publication moved from a stored `NPM_TOKEN` to npm trusted publishing
  (OIDC).** In `.github/workflows/release.yml` only the `publish` job holds
  `id-token: write`. The archive is still installed and packed on Node 20; a
  second `setup-node` (Node 24) and a step that fails unless the measured
  `npm --version` is at least 11.5.1 run immediately before the publish.
- **No token fallback.** The publish step has no `NODE_AUTH_TOKEN`, the
  publishing setup writes no `registry-url` npmrc, and the publish runs with an
  empty user-level npmrc, so a failed OIDC exchange fails the run instead of
  publishing with a token. The `NPM_TOKEN must be present` gate is removed from
  `guard`; the toolchain floor and the registry read-back keep "a green run
  means published".
- **The frozen-gate tests express this as a new approved region.** Every
  assertion that was coupled to the token is replaced by one at least as
  strong: no job, including `browser-tls`, may reference `secrets.NPM_TOKEN`;
  `id-token: write` occurs exactly once, in `publish`; the single token
  mutation is replaced by mutations that must each still be refused. The
  frozen fixtures are unchanged.

### Release gates

- No production source under `bin`, `src` or `scripts` changed since v0.2.6.
  The release scan covers the changed packaging test harnesses under
  `tests/packaging` and the package manifests; it completed with exit 0 and
  0 findings. It is a changed-source projection, not whole-repository or
  dependency coverage.
- Publication requires exact integrated CI, including Windows W1 (full
  suite) and W0 (installed package), followed by registry verification.

### Known limits

- The npm-side trusted publisher must be registered for this package
  (`dmsdc-ai/aigentry-orchestrator`, workflow `release.yml`, no environment,
  `npm publish` allowed) on the day of a release: an unused registration
  expires after 2 days.
- This workflow has no `workflow_dispatch`, so a rejected publish cannot be
  retried at the same tag with a corrected file; recovery is a new patch
  version.
- The repository secret `NPM_TOKEN` is no longer read by any workflow step. It
  is removed separately, after this release is verified.
- All Known limits of 0.2.6 still apply.

## [0.2.6] - 2026-11-18

Hotfix on top of 0.2.5, for task #1270. It makes the local boot preflight
non-destructive and lets a dispatch reach a worker that is already busy, by
delivering through telepty's bound verb instead of waiting for an idle
composer. The task disposition and the exact path scope are recorded in
`release/0.2.6-dispositions.md`. These are proposed included bytes;
publishing this release closes no task.

### Added

- **Bound delivery to a busy `--target` (#1270).** A non-spawned `--target`
  that the live probe measures as qualified current-busy with an empty
  composer is admitted at once and delivered through
  `telepty inject-bound-v1`, pinned to the session epoch and owner
  generation read from one `telepty list --json` snapshot. The admission
  criterion is the live viewport reading `surface=working`, `ready=false`,
  `ready_reason=current-busy-or-modal` and a `tracker_class` of
  `blank`/`active`/`prompt_observed`. The offline `--screen-file` answer
  carries no composer guarantee and is not admitted. Fresh
  `--spawn-and-dispatch`, modal, unsubmitted, unknown-surface, probe-error
  and `--retry-unknown` paths are unchanged and stay fail-closed.
- **`ACCEPTED_PENDING`, not a delivery receipt.** On this path exit 0 prints
  `ACCEPTED_PENDING <sid>` in place of `OK dispatched to <sid>`, and every
  outcome records transport `unknown` plus one bounded observation, never
  `write_observed`. `accepted` means both frames were handed to the pinned
  owner bridge: it is not a PTY write, not native queueing, not auto-submit
  and not model receipt. The identity is never re-sent, and the result is
  never reported as VERIFIED.
- **Named refusals before any input.** Exit 78
  `BOUND_INJECT_UNSUPPORTED` names whichever requirement is missing —
  `--from`, a loopback session, the bridge's `busy-input-v1` capability, or
  the verb in `telepty boot-capabilities` — before any record and before any
  input. Exit 3 `BOUND_INJECT_REFUSED` is used only where the answer proves
  nothing was written, and is recorded `not_delivered`, so the same ref may
  be dispatched again.
- **An unknown outcome is held, never replayed.** Exit 7
  `DELIVERY_UNKNOWN` covers a lost, truncated, mismatched-identity or any
  other non-accepted answer: input may have been queued or written, so the
  identity is held for review with no replay and no Enter.
  `--retry-unknown` does not clear a hold on a still-busy worker — the bound
  path refuses the flag, so the retry falls to the readiness wait and exits
  1 having changed nothing.
- **Stranded-composer report with the operator's own clear procedure.**
  When an answer proves the pinned session instance is stranded (a
  strand-reason `outcome_unknown`, or a `composer_stranded` refusal) or
  leaves it unknown, a bounded STRANDED block goes to stderr with the pinned
  `session_epoch`, the `owner_generation`, the `stranded_inject_id` (or
  `none`), the reason code, and the recovery procedure: empty the composer
  at the bridge's own keyboard, then run the printed
  `telepty clear-strand-v1 --from <operator-sid> …` yourself. A value the
  answer does not carry is printed as a `<placeholder>` next to the
  read-only `telepty session <sid>` lookup that shows it, never guessed.
  The reason `body_outcome_unknown` means the body write itself never
  resolved, and the block says the composer may be empty — look before
  typing. **The helper never clears:** it runs no `clear-strand-v1`, sends
  no key, and never retries, replays or takes another input route for a
  stranded session. Exit codes and markers are unchanged by the block.

### Changed

- **Exit 78 replaces a timeout on one existing path (#1270).** A
  qualified-busy `--target` whose bridge or local CLI cannot carry the bound
  verb now dies 78 by name, where before this change it fell through to the
  readiness wait and exited 1 on timeout. A lane that reads exit 1 as "busy,
  retry later" has to read 78 the same way: nothing was transported in
  either case.
- **`--verify-delivered` is a declared no-op on the bound path.** A queued
  body is not on the screen, so no screen read is attempted, a stderr NOTE
  states that verification was not performed, and the exit stays 0.
  Started-working verification runs observe-only
  (`bin/dispatch-verify.sh --observe-only`): no key, no resubmit, and it
  prints OBSERVED rather than VERIFIED, because a working spinner may
  predate the queued body.

### Fixed

- **Non-destructive local boot preflight (#1270).** Boot uses an
  exact-local preflight that preserves provider and history choices and
  boot records: automatic singleton signals and registry deletion are gone,
  and it never kills, stops, repairs or restarts an existing session or
  daemon. Versioned CLI capabilities are required, only a fresh target may
  create once, and an existing or uncertain identity fails closed. The
  duplicate and liveness readers recognise create-only bridges, and
  automatic cleanup of an observed versioned target is refused before
  capture or any destructive effect; fresh legacy kill and ancestry checks
  are retained. The session is encoded as a strict URI segment while
  keeping its original record and exec identity, and the bounded bash
  command door is reused for Windows npm shims.
- **Bounded readiness capture, no forced submit, no retry on dispatch.**
  The readiness capture is bounded, and the dispatch submit path neither
  forces a submit nor retries one.

### Requirements

- **The telepty daemon and every `telepty allow` bridge must run
  `@dmsdc-ai/aigentry-telepty` 0.11.1 or later** for the bound-delivery and
  strand-report paths. 0.11.1 is what provides `inject-bound-v1` and
  `clear-strand-v1`, and a bridge keeps the code it was started with — a
  bridge already running cannot declare the `busy-input-v1` capability this
  release's admission requires. Restart the daemon and every bridge to pick
  them up. Where either is missing, dispatch refuses with exit 78
  `BOUND_INJECT_UNSUPPORTED` rather than falling back.

### Release gates

- The release scan over the changed production source since v0.2.5 (`bin`,
  `src` and `scripts`, plus the package manifests) completed with exit 0 and
  0 findings. It is a changed-source projection, not whole-repository or
  dependency coverage.
- Publication requires exact integrated CI, including Windows W1 (full
  suite) and W0 (installed package), followed by registry verification.

### Known limits

- **Two busy viewport shapes are not bound-deliverable** (probe-side, task
  #1277): a collapsed one-line Claude viewport, and a busy codex whose
  footer is a bare `? for shortcuts` with no warnings suffix. For both
  shapes the probe reports no empty current composer, so the dispatch still
  ends in the readiness timeout. There is no caller-side workaround, and
  neither shape is ever written to.
- **`bin/dispatch-verify.sh`'s `set -e` defect is unchanged.** Its repair is
  task #1275 and is not included here.
- **No automated test proves native busy queueing or model receipt.**
  `accepted` still claims only that both frames were handed to the pinned
  owner bridge.
- **A real strand followed by a successful clear has not been measured
  outside mocks.** The sequence of a real bound delivery that strands a real
  session and a clear that restores input to it has not been run.
- **The Linux worker confinement preflight is measured on ubuntu-24.04**,
  which is the image the release and CI Linux legs now pin (#1270). On
  ubuntu-26.04 the sandbox runtime's seccomp helper is refused with
  `apply-seccomp: write /proc/self/setgroups (nested userns is
  capability-restricted; caller must provide CAP_SYS_ADMIN): Permission
  denied` and a confined worker cannot start. This is not a change in this
  release — the product and the test are unchanged — and Ubuntu 26.04
  support of the confinement is separate open work (#652).

## [0.2.5] - 2026-10-15

Candidate release for context handoff, snapshot-before-compact, bounded model
routing and catalog validation, worker confinement corrections, and mandatory
attempt-bound worker reports. The public task disposition and exact path scope
are recorded in `release/0.2.5-dispositions.md`. These are proposed included
bytes; publishing this release would not close any task.

### Added

- **Context handoff and compaction (#1201, #1203, #1204).** Boot can compose
  bounded context from supported CLI transcripts, while the orchestrator can
  snapshot context before compacting and restore it afterward.
- **Routing and catalog (#1206, #1223).** Dispatch can select a bounded
  per-purpose CLI, model and effort and seal provider domains; catalog lookup
  validates bounded literal prefixes.
- **Worker report path (#1136, #1170).** Confined workers write attempt-bound
  reports to an outbox; host-side registry and pump logic capture, surface and
  review them. A turn-end hook records status observations separately.

### Fixed

- **Confinement and worker launch (#652, #1200).** The candidate includes
  wrapper refusal, Linux preflight corrections and sealed worker settings for
  noninteractive launch.

### Release gates

- The configured source scan of the frozen candidate reported 17 findings
  (1 MEDIUM, 16 LOW; exit 1). Portable per-fingerprint records describe
  conditional eligible decisions for the local operator/control-root trust
  boundary. Publication requires controller review of the exact policy bytes
  and a literal workflow pin to the reviewed SHA-256. This is not a
  zero-findings or security-clearance claim.
- Publication requires exact integrated CI, including Windows W1 (full suite)
  and W0 (installed package), followed by registry verification. A prior
  integrated run failed; focused corrections do not replace the required run.
- The required unified CLI `@dmsdc-ai/aigentry` 0.2.0 (#1211) is a separate
  companion artifact at commit `4fc6b65a550d79ed32ef6b286499387a99dcc0b6`,
  not part of this package. Its exact CI and offline ignore-scripts install
  with inert probes passed; its publication is tracked independently.

### Unsupported or incomplete capabilities

- Native Windows anchored capture and staging, the original ACL/sharing root
  cause, and installed telepty end-to-end report ACK are not established by
  this candidate. New lower-trust callers, path and identity races, and
  installed sandbox-runtime or interpreter provenance also remain unproven.
- Focus rebind (#507), full cross-CLI context restoration proof (#1204), and
  durable provider auth refresh (#1208) are not complete. The companion CLI's
  inert probes do not establish native, systemd, live installation, or
  install-script behavior.

## [0.2.4] - 2026-10-08

Hotfix. The published 0.2.2 and 0.2.3 cannot dispatch a confined worker on
macOS 26: every spawn ended with `SANDBOX_PREFLIGHT_FAILED: 71`. Each
release-group task is recorded in `release/0.2.4-dispositions.md`. Publishing
this release closes no task.

### Fixed

- **Confined worker spawn on macOS 26 (#652).** The OS confinement preflight
  required `stat`/`lstat` of the directory canary to be denied, but
  sandbox-exec allows directory metadata (sandbox-runtime emits
  `(allow file-read-metadata (vnode-type DIRECTORY))` whenever a read deny
  exists), so the preflight refused every spawn on that platform. It now
  requires listing the canary directory and `stat`/`lstat` of the file inside
  it to be denied, which sandbox-exec does enforce. A darwin-only live test
  runs the built runner on the real sandbox-runtime and shows the old deny set
  failing with 71 on the same manifest. Linux is unchanged.

### Known limitations

- When the orchestrator runs inside cmux, dispatch may resolve `claude` to
  cmux's shell shim, which the sandbox cannot execute (exit 127); put the real
  `claude` binary first on `PATH` for dispatch. The resolver will refuse
  wrappers in a later release (#652).
- The limitations listed under 0.2.3 still apply.

## [0.2.3] - 2026-10-08

Follow-up release to 0.2.2: the control workspace's September work that
0.2.2 lacked, the release workflow defects the 0.2.2 tag runs exposed, the
three hardening items its security triage deferred, and what the installed
0.2.2 verification found. Each release-group task is recorded as shipping or
non-shipping in `release/0.2.3-dispositions.md`. Publishing this release
closes no task.

### Fixed

- **Automatic routing never selects a CLI the confinement refuses (#1199).**
  Dispatch asks the router with `--confined 1`; the profile's default rows for
  `researcher` and `logger` name codex. Before, `--cli auto` for those roles
  was routed to grok or gemini and then refused with exit 78. An explicit
  `--cli grok|gemini` keeps its refusal.
- **Task gate and ledger (#1110, #1108).** A task id that matches two rows is
  refused by the gate (rc 5) instead of answering with the first match; the
  ledger writes `state/task-queue.json` back in its committed shape (indent 2,
  trailing newline). `tq-status` tolerates non-numeric ids and `tq-track`
  treats `done` rows as closed.
- **Tracker (#1105).** A dispatch row whose session is absent from the telepty
  listing records one `session_gone` observation instead of being
  screen-classified every tick and re-emitting the same HOLD until cleanup.
- **Installer (#1069).** `bin/install-instructions.sh --force` substitutes the
  constitution and workspace path tokens, as `init` already did.
- **Reconciler (#1075).** The cmux `NODE_OPTIONS` shim file is kept alive on
  every tick, so sessions older than macOS's temporary-file purge keep it.
- **Hardening from the 0.2.2 security triage.** The HITL web metadata refresh
  is single-flight (#1151); the sandbox runner reads its manifest through the
  sealed read the binder uses (#652); the CI-only `xres-owner` probe refuses
  `--grab-delay-ms` above 60000 (#1177).
- **Installed 0.2.2 findings (#1171).** The README no longer claims the package
  is unpublished and documents the npm install; the ecosystem table names the
  real package and telepty 0.8.4; `init` names the nested telepty path, says
  when it writes the bypass-permissions default, and labels its file counts.
- **Release workflow (#1196).** The registry read-back after `npm publish`
  waits up to 12 minutes for npm's asynchronous processing and names a failed
  publish; the POSIX test job of `release.yml` is compared with `ci.yml` by
  test; four always-red observation workflows and their scripts are removed.
- **Admission fixture (#1195).** The fixture's git calls disable automatic
  maintenance, and an `ENOTEMPTY` during cleanup lists the leftovers.
- **Dispatch guard runner.** `tests/dispatch/run-all.sh` scrubs the operator's
  `AIGENTRY_*` knobs and runs each guard under a wall clock; new regression
  tests cover the shipped agy/grok probe code (#1090, #1091).

### Known limitations

- Confined workers are claude or codex only; grok and gemini workers need the
  container execution backend (#1193), not in this release.
- Windows: `tests/session/boot-prepare.test` has shown one `EBUSY` cleanup
  failure on windows-latest (#1195); the Windows gates otherwise hold.
- The `node-forge` advisories through `@anthropic-ai/sandbox-runtime` remain
  (no fixed version available).

## [0.2.2] - 2026-10-06

Publication of the work merged since `v0.2.1`. Native Windows is a supported
platform from this release, with the two limitations listed below.
Each release-group task is recorded as shipping or non-shipping in
`release/0.2.2-dispositions.md`. Publishing this release closes no task.

### Added

- **Native Windows support (#1167).** `init` and the installed entry points
  work on native Windows. CLIs are resolved through `PATH`, `PATHEXT` and npm
  cmd-shims. Configuration preservation, the worker OAuth handoff, Gemini
  shadow credentials and the web approval auth store work on Windows, on a
  private-storage primitive built on `icacls` and PowerShell.
  - Prerequisites: Git for Windows (for its `bash.exe`), `jq`, and Python 3
    run as `python`. `init` checks them and stops with exit 3, writing
    nothing, if one is missing. The WSL launcher `bash.exe` and the Microsoft
    Store `python` alias are not accepted.
  - Shell entry points (`bin/*.sh`) run from Git Bash. The
    `aigentry-orchestrator` command and the Node scripts also run from cmd or
    PowerShell.
  - Durability on Windows is file fsync plus a journaled rename. Persistence
    now accepts that level instead of refusing to write.
- **Confined workers on macOS and Linux (#652).** Dispatch and boot
  preparation spawn workers in a task-scoped sandbox from the installed
  package. Confined Claude workers get a restricted set of built-in tools and
  overrides are rejected. Worker tool admission is validated the same way on
  every platform. The opt-in Claude worker OAuth handoff is isolated, and an
  empty Claude auth seed is refused before the worker boots.
- **Request capture (#1166).** The prompt-submit hook records a verified
  receipt, `init` installs native capture, and a bounded read-only inventory
  lists what was captured.
- **Model decisions at spawn (#1148).** Worker dispatch uses managed model
  decisions and records their evidence.
- **Session metadata (#1162).** Terminal displays receive typed launch
  metadata and sealed per-session agent metadata. The configured controller
  model is recorded as display-only metadata.
- **Boot wizard (#1181).** `bin/orchestrator-boot.sh` composes an explicit
  boot plan through an interactive wizard.
- **Web approval inbox and read-only Task Console (#1151, #1177).** The HITL
  web service has passkey authentication with explicit owner provisioning, a
  deny-only approval inbox and a read-only Task Console with an accessible task
  table. The existing inbox CLI behaviour is kept.
- **Tool efficiency (#1172).** Dispatch status queries are bounded and
  structured. Report sweeps emit structured evidence after commit. Dispatch
  verifies declared worker input snapshots and bounds retest scope.
- **Release evidence tooling (#1171).** Tooling that produces the evidence the
  release admission gate checks. Admission reads the committed public task
  projection instead of the private queue, and the release is gated on a real
  browser and TLS acceptance run.

### Changed

- **Orchestration rules revised (#1194)** after the orchestrator root-cause
  analysis.
- Dispatch passes confined references, uses explicit capacity and retries
  atomically. No implicit worker count cap applies; a per-CLI quota applies
  only where `AIGENTRY_CLI_CAP_<CLI>` is set (#1171).
- The workflow delegation policy and bounded status routing are aligned
  (#1172).
- CI: a push-triggered Windows lane runs selected test files, and checks the
  tree out with LF endings (#1167).

### Fixed

- **Lock race:** a stale index lock is swept only when it is still the same
  file (#1166).
- **`apply_patch` is no longer required on `PATH`** to prepare a worker sandbox
  (#652).
- Session readiness requires a positive connected health status and
  recognizes the current and the collapsed Claude idle viewport. The reconciler
  tells error banners apart from quoted task output (#1136).
- Textual reports no longer schedule cleanup (#1170).
- `ask.sh` reports escalation failures truthfully, and listing evidence is
  validated (#836, #974).
- Cleanup enforces close failures, keeps an orphan close failure, and binds
  metadata cleanup to the captured session identity (#1162).
- Boot contains stdin pipe errors, rejects undelivered payloads and validates
  capture before dry-run output (#1162, #1181). Version probes are bounded and
  spawn errors are kept (#1167).
- Dispatch refuses uncertain SQLite transition artifacts (#1167).
- Windows: native paths are validated and canonicalized; the Python registry
  is invoked explicitly with native UTF-8 invocation, locking and snapshots;
  script arguments survive the spawn adapter; request capture keeps its flush
  barriers (#1166, #1167).
- Generated Python bytecode is excluded from the npm tarball (#1171).

### Security

- The Snyk Code scan of the candidate was triaged: no true positives and four
  hardening findings in two items. The dispatch item is fixed: the session id
  shape is checked before any sandbox target file is read (#1171). The sandbox
  runner manifest item is deferred.
- Vulnerable transitive lock entries are refreshed, including `ip-address`
  10.7.3 (#1171).
- `npm audit` still reports GHSA-86w9-cpqp-85rv in `node-forge`, a transitive
  dependency of the sandbox runtime `@anthropic-ai/sandbox-runtime`. No fixed
  `node-forge` release is offered. This package does not call `node-forge`
  itself.
- The web inbox canonicalizes its server origin (#1151).

### Known Limitations

- **Confined worker spawn is unavailable on native Windows.**
  `dispatch.sh --spawn-and-dispatch`, `ask.sh` and `dispatch-verify.sh` refuse
  with `SANDBOX_PLATFORM_UNSUPPORTED` (exit 78), before any side effect.
  Dispatch to a worker target refuses with `SANDBOX_TARGET_UNVERIFIED` (exit
  78). `bin/boot-prepare.mjs --confined` is unavailable. There is no
  unrestricted fallback. To run confined workers, install and `init` inside
  WSL2.
- **Native request capture is unavailable on native Windows.** `init
  --capture-root`, `--preservation-root`, `--inspect-native` and
  `--restore-native` refuse with exit 2 and change nothing.
- Node 20 is the only Node version measured on Windows. A Windows controller
  that dispatches into WSL2 workers is not supported.
- Not in this release, although tasks exist for them:
  - task-loop (#1151): no automatic task selection, dispatch or recording
    loop. Only the approval inbox ships.
  - jev-decision-routing (#1179), control-center-command-plane (#1182) and
    workflow-efficiency-advisor (#1185): their modules and tests are in the
    package, but no shipped entry point calls them.
  - integrated-control-center (#1177), control-center-ui (#1184) and
    registry-archive-cutover (#1183): only the local read-only Task Console
    ships, not the public console.
  - scoped-telepty (#1170): task-bound telepty transport is not enforced.
  - session-cleaner (#974): finished idle workers are not detected and reaped
    automatically.
  - isolated-runtime (#1191): only test collection and LF pinning.
  - No change for context-budget (#328), installed-parity (#404, #1169),
    ecosystem-efficiency (#526), approval-resume (#796), approval-transport
    (#888), task-admission (#1150), voice-code-core, voice-code-connectors and
    voice-code-ui (#1157-#1159), task-advisor (#1161), knowledge-benchmark
    (#1164), knowledge-platform (#1165), knowledge-session (#1173),
    telepty-issue-triage (#1175) and execution-surface-routing (#1178).

## [0.2.1] - 2026-09-12

Maintenance publication of the already-merged source through
`a536cd8b303f6781ccccc9f4817aa8a6c0416845`. This release does not include the
uncommitted or unmerged September worker implementations.

### Changed

- Publish the TypeScript orchestration CLI ports behind their existing shell
  entrypoints, including dispatch, tracking, cleanup, reconciliation and HITL.
- Include the shared-directory report sweep with its durable cursor and inbox
  (#904), host-sleep handling (#909), and the merged spawn argument quoting
  (#926), boot argument validation (#934), and follow-up fixes (#930-935).
- Include the existing dispatch/packaging regression guards and context-delta
  recording instructions. Release CI reruns its gates before publication.

### Known Limitations

- This is not the completed Task Loop, Task Advisor or Voice Code release.
- Automatic session model/effort display, the new full-process worker sandbox,
  noninteractive worker transition and confined custom-outbox collection are
  not included. Existing role/cwd separation is not a hard security sandbox.
- Native Windows installation remains unsupported. Existing Windows-specific
  tests do not establish support for the complete orchestrator.
- Registry byte identity and clean-install version checks do not prove every
  live workflow or reported issue is resolved. Installed behavior verification
  and migration of a running control workspace are separate acceptance steps;
  do not replace a live daemon or orchestrator as an installation side effect.

## [0.2.0] — 2026-08-15

`npm i -g @dmsdc-ai/aigentry-orchestrator && aigentry-orchestrator init` now reproduces the
orchestrator environment on a machine that has never seen this repo. Implements the approved
spec `docs/specs/2026-08-15-npm-init-environment.md` (#885).

### Added

- **`aigentry-orchestrator init` (`bin/init/{cli.mjs,manifest.mjs}`).** Materialises a
  *control workspace* — the governance layer copied out of the installed package into a
  directory the user owns, in the same shape as this repo, plus an empty writable `state/`.
  A global npm install cannot be the runtime location: `orchestrate-turn` and seven `bin/`
  scripts resolve `bin/**` and `state/**` relative to cwd, and the npm prefix is neither
  user-writable state nor survivable across upgrades (SPEC §2).
  - `manifest.mjs` is the single literal path list — **63 paths**: 51 governance + 12
    scaffold. `init` iterates it; nothing else enumerates the ship set.
  - Flags: `--workspace PATH` (default `~/aigentry/_orchestrator`, owner-chosen), `--yes`,
    `--dry-run`, `--force`, `--upgrade`. `--upgrade` never touches `state/`.
  - Every arm names its exit code and what it did: `2` unsupported platform · `3` missing
    hard dependency · `4` workspace refused · `5` copy failure / packaging defect · `6`
    scaffold failure · `7` substitution failure. No arm returns 0 without doing what it said.
  - `jq` and `python3` are **hard** failures, not warnings: measured, 10 and 17 shipped
    scripts invoke them unguarded, so a warning here becomes an opaque runtime failure later.
    `telepty`, `claude` and the two devkit-owned skills warn and continue; `cmux` is
    informational only — its absence is a supported configuration (Constitution §2).
  - Three independent guards keep it off a maintainer's live environment: it refuses to write
    into a git working tree (the owner's environment is a clone, so it always trips this),
    `install-instructions.sh` preserves existing files, `~/.aigentry/config.json` is merged
    key-wise and `CONSTITUTION.md` prompts. `init` never starts, stops or signals a daemon.
- **`tooling/instructions/CONSTITUTION.md`** — the aigentry 헌법 (제1조–제18조 + 최종조)
  vendored from `~/projects/aigentry/docs/CONSTITUTION.md`, which `common.md` cites but which
  lives in a repo users do not have. `init` writes it to `~/.aigentry/CONSTITUTION.md` and
  substitutes `{{CONSTITUTION_PATH}}` to point there.
- **`tooling/instructions/config.template.json`** — `roles: {}`, never the owner's 9 absolute
  project paths.
- **`tests/packaging/T96_ship_set_agreement.sh`** — three-way agreement between the init
  manifest, the **real tarball** (`npm pack --dry-run --json`, not a re-reading of `files[]`)
  and `git ls-files`. Five assertions, each naming the offending paths. This is what stops
  `files[]` and the manifest from drifting apart into an install that crashes on first run.
- **`tests/packaging/T97_constitution_vendor_current.sh`** — vendor-drift guard. Byte-identity
  when the upstream repo is present; an **announced skip** when it is not, never a silent pass.
- **`tests/packaging/smoke-init.sh`** — the acceptance test. Builds the real tarball, installs
  it globally into a throwaway prefix, inits into a throwaway `HOME`, and makes ten assertions
  including idempotence and `--upgrade` leaving `state/` untouched. Its header states what a
  green run does *not* measure (SPEC §7.2).
- **`.github/workflows/release.yml`** — tag-triggered publish, modelled on telepty's. Gates:
  tag must equal `package.json` version (never derived from the tag), `NPM_TOKEN` absent is a
  failure rather than a no-op, full suite + T96/T97/smoke on ubuntu + macOS. After publishing
  it reads the shasum back from the registry and installs from npm in a clean dir — a local
  build agreeing with itself is not evidence.

### Changed

- **`package.json`**: `version` 0.2.0 · `bin.aigentry-orchestrator` · `files[]` extended from
  3 entries to 14 (measured: 160 tarball entries, up from 100 — the dot-directories `.agents/`
  and `.claude/` were the known packing risk and they pack correctly) · `os: ["darwin","linux"]`
  so `npm i -g` on Windows fails with npm's own `EBADPLATFORM` instead of at first dispatch
  (#663 stays open for the port) · `dependencies += @dmsdc-ai/aigentry-telepty ^0.8.0`.
- **`scripts.prepack: "npm run build"`** — 0.1.0 reached npm only because the publishing tree
  happened to be built locally; a publish from a clean checkout would have shipped a missing or
  stale `dist/`. **`prepack`, not `prepublishOnly`**, and the distinction is load-bearing:
  `npm pack` runs `prepack` but *not* `prepublishOnly`, and both T96 and the smoke measure a
  packed tarball. Under `prepublishOnly` the tests would measure a different artifact than the
  one `npm publish` ships — the same class of defect as the `files[]`/manifest drift T96 exists
  to catch. With `prepack`, the measured bytes and the shipped bytes are one artifact.
- **Path defects, six lines, surgical (Rule 29).** These also change the owner's live behaviour,
  which is the point — each was wrong on every machine including the one that wrote it:
  - `bin/tq-{focus,status,track}.sh` resolve `state/task-queue.json` from the script's own
    location instead of defaulting to `$HOME/projects/aigentry-orchestrator/…`.
  - `bin/session-cleanup.sh` reads `${ORCHESTRATOR_SID:-orchestrator}` instead of hardcoding
    the sid — it was the only literal one of eight sites. (The three-name spread across
    `ORCHESTRATOR_SID` / `AIGENTRY_ORCHESTRATOR_SID` / `AIGENTRY_ORCHESTRATOR_SIDS` is
    pre-existing and deliberately **not** touched here.)
  - `bin/open-session.sh` names the devkit npm package in its error text rather than a repo
    path users lack, and the ctx-router fallback now prints what it skipped instead of
    degrading silently.
- **`tooling/instructions/{common.md,roles/orchestrator.md}`** carry `{{CONSTITUTION_PATH}}`
  and `{{CONTROL_WORKSPACE}}`, substituted by `init` into the copies it writes. Files that
  already exist are preserved unsubstituted — `install-instructions.sh`'s existing contract.
- **`.github/workflows/readme-regen.yml`**: header comment no longer claims this package is
  "internal infra (not npm-published)" — stale since 0.1.0 shipped.

### Known limitations

- Windows is **declared** unsupported, not ported. `bin/lib/platform-windows.sh` stubs every
  primitive and `bin/dispatch-registry.py` locks with `fcntl.flock`; 33 of 38 `bin/` scripts
  have no Windows interpreter. WSL2 is the supported path today (#663).
- The smoke proves the workspace `claude` would boot *into* is correct and complete. It does
  not boot it: no Claude CLI, credential or TTY exists in CI. That remains a manual acceptance
  step on a fresh user account before release.
- `init` creates five `~/.aigentry` runtime directories, not the six SPEC §2.5 lists. The
  sixth is the dedup sidecar retired by telepty#60 Stage A;
  `tests/dispatch/T69_registry_single_writer_invariant.sh` fails the build if anything under
  `bin/` names it. Creating it on every fresh install would resurrect a retired path.

## [Unreleased]

### Added

- **`@aigentry/logger` emit wiring at dispatch + inject-handler sites (#440).**
  New `src/telemetry/logger-emit.ts` wrapper exposes typed A1 helpers
  (`emitLifecycleEvent`, `emitDispatchEvent`, `emitReportEvent`) that map
  spec event names onto the closed ssot `TelemetryEventKind` enum via
  `payload.subtype` discrimination — no ssot bump. New
  `bin/emit-telemetry.mjs` CLI shim lets bash callers invoke the helpers
  without `node -e` heredoc inlining.
  - `bin/dispatch.sh` → `state-change`/`dispatch_start` after sid is
    resolved, `state-change`/`dispatch_ack` after successful inject +
    tracker append (correlated by target sid).
  - `bin/inject-handler.sh` → five per-kind emit calls covering
    REPORT / CLEANUP_REQUEST / EXTEND_LIFETIME (defer + cancel branches) /
    HOLD / TEST_REPORT envelopes.
  Wrapper falls back to `AIGENTRY_SESSION_ID=pid-${pid}` and
  `AIGENTRY_ROLE='orchestrator'` (the repo's natural Role enum value)
  when env is unset. Honors `AIGENTRY_LOGGER_DISABLED=1` and swallows
  all transport failures (§9 독립). ADR-MF #9
  `src/telemetry/spawn-events.ts` is **untouched** (decision C3 per
  #440 ACK — orchestrator's existing spawn-events emit remains the
  authoritative source for the spawn gate; consolidation deferred).
- **Wrapper unit tests** at `tests/telemetry/logger-emit.test.ts`
  (9 cases). End-to-end smoke: emit shim produced a schema-valid
  NDJSON line in `~/.aigentry/telemetry/`. Two pre-existing failures in
  `warn-mode-telemetry.test.js` / `warn-mode.test.js` (spawn-telemetry-
  report.sh aggregation path) confirmed unrelated to #440 via baseline
  `git stash` run.

## [2026-05-23] — R2 lifecycle 3-layer + R5a TestReport handoff

### Added
- **Session lifecycle 3-layer cleanup landed (#433, ADR 2026-05-20).** Owner-initiated
  cleanup with two safety nets, per the production patterns surveyed in
  `docs/reports/2026-05-20-session-mgmt-benchmark.md`:
  - **Layer A (worker self-declared).** Worker emits `REPORT: ...-DONE`, then after a
    30s grace emits `CLEANUP_REQUEST: <sid> | reason: ...`. The new `bin/dispatch.sh`
    `--keep-alive` flag opts a session out of Layer A (reusable workers, SPEC FIRST
    re-dispatch). The flag is persisted in `state/dispatch/active.json` as a boolean
    field and honored by every downstream layer.
  - **Layer D (orchestrator timeout fallback).** `bin/dispatch-cleanup-scheduler.sh`
    `schedule | cancel | defer | tick | list` maintains
    `state/dispatch/cleanup-pending.json` (atomic tmpfile+mv writes per pattern
    introduced in #114) with the schema
    `{sid, report_time, scheduled_cleanup_time, source: "layer-d-timeout" | "reconciler" | "explicit-request", preempt_reason?}`.
    Auto-armed by `bin/dispatch-tracker.sh mark-reported`; tick AT deadline invokes
    `bin/session-cleanup.sh <sid>` once (idempotent). `EXTEND_LIFETIME` envelopes
    cancel (no `defer_minutes`) or push the deadline. Skips entries flagged
    `keep_alive: true`.
  - **Layer Reconciler (level-triggered safety net).** `bin/session-reconciler.sh`
    runs every 60s via launchd. GC root = `active.json` LIVE-status entries ∪
    `{orchestrator}` (PROTECTED) ∪ `keep_alive` sids. Candidate sweep set =
    `telepty list` minus GC root, gated by `RECONCILER_AGE_FLOOR` (default 300s,
    anti-spawn-race floor) and dead-PID / `DISCONNECTED` for
    `RECONCILER_DISCONNECT_FLOOR` (default 240s). Per-sid exponential backoff in
    `state/dispatch/reconciler-backoff.json` (initial 5s, max 1000s — controller-runtime
    defaults). First step of every tick is `dispatch-cleanup-scheduler.sh tick`,
    so Layer D fires on the reconciler cadence as well.
- **`bin/lib/workspace-host.sh` adapter seam (ADR 2026-05-20 §Consequences).**
  Four-method contract — `wh_lookup` / `wh_close` / `wh_alive` / `wh_list_ids` —
  with cmux + headless adapters shipped together. Auto-select via
  `AIGENTRY_WORKSPACE_HOST` env or PATH heuristic. `bin/session-cleanup.sh` now
  routes through the seam (`close_workspace_for`) instead of hardcoding
  `cmux close-workspace`; headless is the documented degrade path for
  CI/docker/windows-terminal/zellij hosts.
- **`@aigentry/ssot` consumed via `file:` import.** Orchestrator `package.json` now
  declares `"@aigentry/ssot": "file:../aigentry-ssot/pkg"`; `npm install` symlinks
  `node_modules/@aigentry/ssot → ../aigentry-ssot/pkg`. Local path only — no registry
  dependency (Constitution §17 무의존). Pin matches ssot tag `v1.0.0-rc.0`
  (commit `7e44974`).
- **`src/session/inject-parser.ts` envelope parser.** Thin wrapper over
  `parsePtyEnvelope` from `@aigentry/ssot/envelope/pty-envelope`. Recognizes five
  envelope kinds — `report`, `hold`, `cleanup-request`, `extend-lifetime`,
  `test-report` — across both transports (fenced JSON `\`\`\`json aigentry-envelope/v1`
  and markdown line fallback). Backward-compatible with the pre-envelope markdown
  REPORT / HOLD shape; markdown forms for the three new kinds are documented in the
  module header. 18 unit tests cover positive/negative paths and the
  fenced→markdown precedence rule.
- **R5a tester→orchestrator handoff (#436).** `bin/inject-handler.sh` parses an
  inbound inject body (stdin or `--body-file`) and dispatches per kind:
  - `report` → `dispatch-tracker.sh mark-reported`
  - `cleanup-request` → scheduler `schedule --source explicit-request`
  - `extend-lifetime` → scheduler `defer` or `cancel`
  - `hold` → append to `state/dispatch/holds.log`
  - `test-report` → atomic write to `state/test-reports/<YYYY-MM-DD>/<sid>.json`
    (ssot `TestReport` schema, `_transport` field preserved for audit). Malformed
    envelopes are rejected without silent acceptance.
  `docs/templates/dispatch-ref-template.md` gains a `Tester role REPORT format`
  section with both transports + the ssot field-semantics index.
- **Integration tests.** `tests/dispatch/T17_lifecycle_3layer.sh` exercises four
  scenarios — Layer A success, Layer D timeout, EXTEND_LIFETIME defer / cancel,
  Reconciler crash sweep with `RECONCILER_AGE_FLOOR=10` override — plus the
  keep-alive opt-out across paths. `tests/dispatch/T18_test_report_handoff.sh`
  covers both TestReport transports + the negative path. Five additional unit-style
  tests (`T19`–`T23`) pin scheduler schedule / cancel / defer / tick, keep-alive
  short-circuit, reconciler GC root computation, and the workspace-host adapter
  contract. `T24` covers the inject-handler test-report write end-to-end.
- **`~/Library/LaunchAgents/com.aigentry.reconciler.plist`.** `StartInterval=60`,
  `RunAtLoad`, stdout/stderr to `~/Library/Logs/aigentry-orchestrator/reconciler.log`.
  `plutil -lint OK`. **Not auto-loaded** — operators run
  `launchctl bootstrap gui/$UID ~/Library/LaunchAgents/com.aigentry.reconciler.plist`
  once. Linux systemd equivalent is registered as a follow-up task (cross-platform §2).

### Notes
- Pre-existing test baseline before this changeset: 185 TS tests with 2 failures
  in `spawn-telemetry-report.sh` (`W4 — composed-stack events aggregate` and
  `report.sh aggregation (12)`). Both are unrelated to this change — verified by
  running the suite without the new files. They remain on the failure list and
  are NOT touched by this changeset.
- All new TypeScript passed `mcp__snyk__snyk_code_scan` with 0 findings.

### Fixed
- **cwd→role contamination at process-spawn boundary (#431, ADR 2026-05-12 enforcement).**
  Sessions spawned via `bin/dispatch.sh --spawn-and-dispatch` in another
  project's cwd (e.g. `/Users/.../aigentry-orchestrator`) absorbed the cwd's
  `CLAUDE.md` during claude's auto-discovery — self-identifying as orchestrator
  for ~minute(s) until an explicit role-corrective inject landed. Triggered by
  the 2026-05-23 `agentic-dustcraw-standards` incident. ADR-MF #4 +
  ADR-MF #13 had the design but `dispatch.sh` was shelling to
  `aigentry-devkit/bin/open-session.sh` with `claude --permission-mode
  bypassPermissions` (no `--bare`, no `--system-prompt-file`).

### Added
- **`bin/boot-prepare.mjs` (new, executable, ESM, stdlib-only).** Bridges
  `dispatch.sh` ↔ `src/session/boot-adapter/` (ADR-MF #13). Computes a
  per-session sandbox cwd `$HOME/.aigentry/role-sandbox/<role>-<sid>/`,
  ensures `~/.aigentry/instructions/` populated (auto-runs
  `bin/install-instructions.sh`), auto-trusts the sandbox in `~/.claude.json`,
  resolves the layered effective_prompt (common + role + task — the task layer
  is empty for boot; dispatch ref is injected separately), appends a
  documented session-boot-contract block, writes a per-session `launcher.sh`
  that exports `AIGENTRY_TARGET_CWD` and `exec`s claude with the staged flags,
  and emits JSON `{spawn_cli, extra_flags, spawn_cwd, env}` on stdout. Failure
  exits non-zero with a clear stderr message — never silently emits a broken
  contract.
- **`bin/dispatch.sh` `--role` flag.** When `--spawn-and-dispatch --cli claude
  --role <role>` is supplied, invokes `boot-prepare.mjs`, parses the JSON, and
  spawns via `open-session.sh --cwd <sandbox> --cli <launcher>`. Failure of
  `boot-prepare.mjs` emits a stderr WARNING and falls back to the legacy spawn
  path (no silent failure). Backward-compatible: omitting `--role` preserves
  the previous spawn behavior bit-for-bit.
- **`tests/session/boot-prepare.test.ts` (new, 9 hermetic tests).** Verifies
  launcher.sh executable + uses `--append-system-prompt-file` (not `--bare`)
  + role layer composes into effective_prompt + decoy cwd CLAUDE.md MARKER is
  never present in the staged prompt + sandbox path under role-sandbox/ has no
  CLAUDE.md + AIGENTRY_TARGET_CWD env exported with the caller's `--cwd` value
  + session-contract preamble references sandbox/target paths + codex/gemini
  rejected (UPSTREAM-GAP deferred) + unknown role rejected + missing-arg exits 4.
- **`tests/dispatch/T16_no_cwd_contamination.sh` (new, live integration).**
  Spawns a real claude worker via real `dispatch.sh --spawn-and-dispatch`
  with `--cwd $REPO_ROOT --role coder`. Asserts staged effective_prompt is
  role-only + no orchestrator AGENTS.md leakage + launcher.sh wires
  `--append-system-prompt-file` and not `--bare` + claude process cwd is the
  sandbox (`lsof`) + `AIGENTRY_TARGET_CWD` is in claude's process env
  (`ps eww`) + sandbox has no CLAUDE.md + worker self-identifies as coder in
  screen + no orchestrator-self-id keyword present. Skips gracefully when
  `claude` / `telepty` / `node` / `python3` / `dist/` are missing (CI).
  Picked up automatically by `tests/dispatch/run-all.sh` `T*.sh` glob.

### Changed
- **`src/session/boot-adapter/claude.ts` argv (Rule 29 surgical).** Replaced
  `["claude","--bare","--system-prompt-file",prompt_file]` with
  `["claude","--append-system-prompt-file",prompt_file]`. The original `--bare`
  design was auth-incompatible with OAuth/keychain users (per claude's own
  `--help`: *"Anthropic auth is strictly ANTHROPIC_API_KEY or apiKeyHelper via
  --settings (OAuth and keychain are never read)."* Empirical probe under the
  deployed user's OAuth returned "Not logged in"). The cwd→role contamination
  is closed instead by the hybrid (b-2)+(c) approach: system-prompt-level role
  override (this flag) + sandbox cwd (`bin/boot-prepare.mjs`, where the project
  CLAUDE.md cannot be auto-discovered).
- **`bin/dispatch.sh` `is_ready` regex.** Widened the placeholder/prompt
  search from `last3` (last 3 non-empty lines) to the whole captured `tail`.
  Claude 2.x renders status bars (bypass-permissions, context-budget, MCP
  notices) BELOW the prompt area, so the prompt sits in the upper-tail and the
  previous narrow search returned not-ready indefinitely for fresh sessions.
  `HARD_NEG` (Working…/Thinking) still checks `last3` only — those signals
  are reliably the bottom-most active state.
- **`tests/session/boot-adapter/adapters.test.ts` test #3.** Updated expected
  claude argv to match the new `--append-system-prompt-file` shape, with a
  rationale comment pointing at this CHANGELOG entry + the ADR addendum.

### Security
- **Snyk At-Inception** (per `~/.claude/CLAUDE.md` global rule). TARGETED
  scan on modified TS/JS files: `src/session/boot-adapter/claude.ts`,
  `bin/boot-prepare.mjs`, `tests/session/boot-prepare.test.ts`,
  `tests/session/boot-adapter/adapters.test.ts`. Shell out of Snyk language
  scope (`bin/dispatch.sh`, `tests/dispatch/T16_…`). One LOW finding (CWE-23
  Path Traversal) on `boot-prepare.mjs` chmodSync flow — fixed by
  charset-restricting `--sid`, requiring `--cwd` to be an absolute path
  without `..`, containment-checking the launcher path against
  `$HOME/.aigentry/sessions/` via `path.resolve`, and replacing `chmodSync`
  with atomic `writeFile(path, body, { mode: 0o755 })`. Rescan: 0 findings.

### Audit (informational — no action required)
- 75 existing dispatch refs scanned for relative-path assumptions that would
  break when the worker spawns in a sandbox cwd. Result: 55 fully absolute,
  19 mention `state/X` only as label text (`path:`/backticks), 1 potentially
  relative (`2026-05-12-E-coder-mf9-warn-mode-dispatch.md` — likely also
  label), 0 require explicit `cd` to project root. Sandbox cwd has near-zero
  blast radius — no migration note added to `docs/templates/dispatch-ref-template.md`.

### Deferred
- **Codex / Gemini boot-adapter wiring.** Existing `UPSTREAM-GAP` markers in
  `src/session/boot-adapter/{codex,gemini}.ts` are preserved
  (`CODEX_NO_CONTEXT_AUTOLOAD` / `GEMINI_NO_CONTEXT_AUTOLOAD` env-var names
  remain unverified upstream). `boot-prepare.mjs` rejects `--cli codex` /
  `--cli gemini` with a clear error pointing at this dispatch's claude-only
  scope. Follow-up tasks tracked by orchestrator.
- **Sentinel cwd approach (c) standalone.** Documented in the ADR addendum
  as a fallback for environments where `--append-system-prompt-file` is not
  available. Not implemented in this dispatch.
