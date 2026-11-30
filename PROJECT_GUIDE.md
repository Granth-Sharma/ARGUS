# ARGUS — Complete Project & Architecture Guide

**ARGUS** (**Automated Real-time Guard for Unix Systems**) is a single-host, offline-first security monitoring, behavioural correlation, file-integrity recovery, and rootless containment console built for Kali Linux.

This document describes every component, console, page, API endpoint, and internal workflow in the repository.

---

## 1. Tech Stack

| Layer | Technology | Notes |
|---|---|---|
| **Core Logic & CLI** | **Bash 5** | All collectors, parsers, correlation rules, scoring, action validation, CLI, CGI handlers, and tests (`bin/`, `lib/`, `sensors/`, `tests/`). |
| **Database** | **SQLite 3** (`sqlite3`) | WAL mode, foreign keys enforced, `json_extract` / `json_group_array` used as built-in JSON fallback when `jq` is absent. |
| **Web Server** | **lighttpd** + `mod_cgi` | Bound strictly to `127.0.0.1:8080`, serving static assets and rewriting `/api/*` → `/cgi-bin/api.cgi/*` and `/lab` → `/lab.html`. |
| **Frontend (Both Consoles)** | **HTML5, CSS3, Vanilla JS, Native SVG** | Zero frameworks, zero CDNs, zero build step, system fonts, strict CSP (`default-src 'self'; script-src 'self'; style-src 'self'`), XSS-safe `textContent` DOM rendering. |
| **Live File Monitoring** | **inotifywait** (`inotify-tools`) | Watches `~/argus-lab/monitored/` on `close_write,moved_to,moved_from,delete`. |
| **File Hashing & Diffing** | `sha256sum`, `diff -u`, `flock`, `stat`, `coreutils` | Open-once file descriptor validation, per-file `flock` serialization, same-directory atomic `mv -T -f` replacement. |
| **Live Auth Logs** | `journalctl` | Reads SSH authentication and service events when permitted; gracefully degrades to `permission_denied` if unprivileged. |
| **Isolated Network Lab** | `unshare -U -n -r`, `ip`, `nft` (`nftables`), `socat` | Rootless user+network namespace with loopback-only `192.0.2.10:2222` (SSH decoy) and `192.0.2.20` (demo client). Never touches host firewall or `/etc`. |

---

## 2. Repository Layout & Runtime State

### Repository Files
- **`bin/argus`** — Single CLI entry point (`doctor`, `init`, `start`, `status`, `stop`, `replay`, `token`, `demo`, `netlab`, `test`).
- **`config/`**
  - `argus.conf` — Declarative `key=value` configuration (rule weights, thresholds, 120s window, `127.0.0.1:8080`, never sourced as shell).
  - `schema.sql` — SQLite schema (`runs`, `events`, `incidents`, `incident_events`, `monitored_files`, `sensor_state`, `actions`, `audit_log`, `runtime_settings`).
  - `lighttpd.conf.in` — Web server template with security headers (`Content-Security-Policy`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`).
  - `manifest.tsv` — Single source of truth for the **12 monitored demonstration files** (`file_id`, `basename`, `description`).
  - `demo-app.conf`, `demo-sshd.conf`, `demo-passwd`, `demo-group`, `demo-shadow`, `demo-sudoers`, `demo-profile`, `demo-hosts`, `demo-sshd.pam`, `demo-crontab`, `demo-app.service`, `demo-authorized_keys` — Inert, fictional plain-text templates.
- **`lib/`**
  - `common.sh` — `umask 077`, paths (`ARGUS_HOME=~/argus-lab`), ID generation, token generation, PID helpers, string redaction.
  - `json.sh` — JSON validation/extraction (`jq` with `sqlite3` fallback) and string escaping.
  - `config.sh` — Strict declarative parser and range validator for `config/argus.conf`.
  - `db.sh` — SQLite execution helpers (`db_exec`, `db_query_tsv`, `db_query_json`, `db_hex` hex-encoding to prevent SQL injection).
  - `state.sh` — Loads `config/manifest.tsv`, initializes/upgrades `~/argus-lab/`, validates ownership/permissions/`nlink==1`/no-symlinks, and performs open-once fd reads (`state_read_regular_file_fd`).
  - `normalize.sh` — Deduplicated event insertion (`UNIQUE(run_id, sensor, source_key)`) and sensitive field redaction.
  - `correlate.sh` — 120-second sliding-window behavioural correlation, risk/confidence scoring, severity mapping, and file divergence incident creation.
  - `replay.sh` — Deterministic JSONL fixture ingestion (≤ 64 KiB) with `replay` provenance and simulated containment.
  - `files.sh` — Locked per-file reconciliation (`files_reconcile_one`), unified diff generation, and two-step hash-checked atomic restoration (`files_approve_restore`).
  - `actions.sh` — Audited operator/policy mutations (`incident_status`, `auto_mode`, `containment_block`, `containment_unblock`).
  - `api.sh` — CGI HTTP request router, `Host`/`Origin`/`X-Argus-Token` enforcement, Defender endpoints, and isolated Lab Console endpoints.
  - `cli_runtime.sh` — Process lifecycle (`start`/`stop`/`status`), `setsid -f` sensor detachment, and `demo` subcommands.
- **`sensors/`**
  - `file_watcher.sh` — `inotifywait` loop reconciling any of the 12 manifest files on disk changes.
  - `journal_collector.sh` — Live `journalctl` SSH/service collector.
  - `netlab_worker.sh` — Rootless `unshare -U -n -r` namespace manager, `nftables` `inet argus_lab` set controller, and probe queue handler.
  - `decoy_listener.sh` — `socat` SSH banner listener on `192.0.2.10:2222` logging `decoy_connection` events.
- **`fixtures/`** — 8 hand-authored `.jsonl` replay datasets (`bruteforce_then_success`, `ssh_attack_chain`, `decoy_three_users_low_fail`, `five_failures_three_users`, `five_failures_one_user`, `four_failures`, `decoy_only`, `normal_service`).
- **`web/`** — Both web consoles and `cgi-bin/api.cgi`.
- **`tests/`** — `run_all.sh`, `test_scoring_and_replay.sh`, `test_files_and_recovery.sh`, `test_api_and_security.sh`, `test_netlab.sh`.
- **`docs/demo.md`** — Five-minute classroom demonstration walkthrough.

### Runtime Directory (`~/argus-lab/`, `umask 077`, `0700`)
Created by `./bin/argus init` with an `.argus-install` ownership marker:
- `monitored/` — Live copies of the 12 fictional files.
- `baselines/` — Pinned, trusted baseline copies (`0600`).
- `evidence/` — Timestamped copies of observed file divergences (`*.observed`).
- `state/` — `argus.db` (SQLite) and `operator.token` (256-bit hex token).
- `run/` — PID files, lock files (`reconcile_*.lock`, `restore_*.lock`), `lighttpd.conf`, and `action_queue/`.
- `logs/` — `lighttpd_error.log`, `file_watcher.log`, `journal.log`, `netlab.log`, `argus.log`.

---

## 3. The Two Consoles & All Pages

ARGUS serves **two separate web consoles** from `http://127.0.0.1:8080`, each protected by the same local 256-bit operator token (`./bin/argus token`), kept in page memory only and cleared on reload or **Lock**.

### Console A: Defender Console (`http://127.0.0.1:8080/`)
Files: `web/index.html`, `web/app.css`, `web/app.js`

Designed for an analyst at `1366×768` using matte charcoal surfaces (`#161819` / `#1e2124`), warm off-white text (`#e8e4df`), a restrained blue selection accent (`#5b8def`), and amber/red only for genuine alerts.

#### Topbar Controls
- **Navigation Tabs (`1`–`4` keyboard shortcuts):** Switches between the four views below. Non-stealing amber dots appear on **Incidents** or **File Integrity** if new alerts arrive while viewing another tab.
- **Sensors Pill + Popover:** Summarizes live sensor health (`Sensors OK` or degraded sensor name/status) and expands on click to show `decoy`, `file_watcher`, `journal`, and `netlab`.
- **Viewing Dropdown:** Filters **Incidents** and **Events** by a specific run (`All runs`, `Live host monitoring`, or a specific replay run).
- **Replay Runner:** Selects any bundled fixture and triggers `POST /api/replay`, automatically switching **Viewing** to the new replay run.
- **Auto Block Toggle:** Enables/disables automatic 60s `nftables` containment for qualifying live high-confidence incidents.
- **Sync Pill, `Lab` Link, `Lock` Button:** Shows last poll timestamp (3-second polling preserves scroll, selection, open diffs, and open disclosures), opens `/lab.html` in a new tab, or locks the console.

#### Page 1: Incidents (`1`)
- **Left Triage Queue (`290px`):** Filterable by severity (`Critical`, `High`, `Medium`, `Low`) and status (`Open`, `Investigating`, `Closed`). Supports `↑`/`↓` keyboard selection and flags newly arrived incidents with `NEW`.
- **Right Detail Pane:**
  - **Evidence-Derived Headline:** Plain-English summary (e.g., *"Five failed logins across three accounts, then a successful login as deploy."*), alongside `REPLAY`/`LIVE` provenance badge, source IP, host, status, and severity badge.
  - **Risk & Confidence Bars:** Compact `0–100` horizontal SVG bars with exact scores.
  - **Analyst & Containment Actions:** `Open`, `Investigating`, `Closed` buttons; live `Block 192.0.2.20 (60s)` / `Unblock` buttons when eligible, or `Simulated containment` label in replay mode.
  - **Incident Timeline (SVG Centerpiece):** Swimlane chart with one row per username (plus an **SSH Honeypot** lane whenever a decoy contact is part of the incident), distinct markers (`×` failure, `✓` success labeled directly, `◆` honeypot contact), elapsed time axis + UTC start time, and click/`Tab`+`Enter`/`←`/`→` marker inspector showing timestamp, provenance, source, and redacted evidence.
  - **Expandable Disclosures:** **Why this fired** (rule contributions & points) and **Raw Evidence & Technical IDs** (`incident_id`, `run_id`, `rule_version`, and event table).
- **Zero-Incident / Empty-Run State:** When a run has 0 incidents (e.g., `four_failures` or `normal_service`), displays the exact processed event count (e.g., *"4 events processed. The alert threshold was not reached."*) and an **Inspect N events** button, or a **Clear incident filters** button if filters hid results.

#### Page 2: Events (`2`)
- **Filter Toolbar:** Filter by `sensor`, `event_type`, `username`, `source_ip`, plus `Apply Filters` and `Reset`.
- **Interactive Event-Count Histogram (SVG):** Auto-scales time bins (`1s` to `1h`) to the loaded data so even an 8-second replay is readable. Clicking or pressing `Enter` on a bar filters the table below to that time slice and reveals **Clear time filter**.
- **Event Table:** Displays UTC time, source badge (`REPLAY`, `LIVE`, `LIVE · DECOY`), sensor, type, host, IP, user/file, redacted excerpt, and an **Inspect** button to jump to the linked incident.

#### Page 3: File Integrity (`3`)
- **Scope Banner:** Explicitly warns when a replay run is selected in **Viewing** that File Integrity always shows **current live host file state**.
- **12-File List (`340px`):** Lists all 12 manifest files with their purpose and state (`MODIFIED`, `MISSING`, `VERIFIED`, `OK`), sorting **changed files first**.
- **Selected File Inspector:**
  - Filename, purpose, and current state badge.
  - Exact on-disk demo path (`~/argus-lab/monitored/<file_id>`) with a **Copy path** button.
  - Observation time, last check time, actor (`actor unknown` on external/unattributed writes), and recovery stage.
  - Expandable baseline & observed SHA-256 hashes.
  - Separate **Review changes** button (opens a line-numbered `+`/`-` unified diff) and **Approve restore** button. Displays **Recovery verified** only after backend restoration confirms the restored file's SHA-256 matches the pinned baseline.

#### Page 4: Audit Log (`4`)
- **Scope Banner:** Notes that the feed covers all runs chronologically.
- **Chronological Activity Feed:** Natural-language cards leading with who did what and the outcome (`OPERATOR`, `POLICY`, `REPLAY` actor badges; `SUCCEEDED`/`REJECTED` status; target; verification result; reason), with `action_id`, `audit_id`, and raw `detail` inside expandable **Technical details & IDs** disclosures.

---

### Console B: Classroom Lab Console (`http://127.0.0.1:8080/lab.html` or `/lab`)
Files: `web/lab.html`, `web/lab.css`, `web/lab.js`

A separate projector-friendly (`1366×768`) interactive terminal for the person performing the live exercise. **Strict isolation rule:** The Lab Console never inserts events, creates incidents, writes audit logs, or signals the Defender Console—it only writes to the fictional files on disk (or sends one benign TCP probe to the decoy), leaving ARGUS's real sensors (`file_watcher` / `decoy_listener`) to detect and report everything independently.

- **Left Exercise Rail (`256px`):** Four quick-start buttons that populate the terminal and focus input:
  1. **Change group membership** (`edit demo-group`)
  2. **Edit a profile setting** (`edit demo-profile`)
  3. **Save unchanged** (`save-unchanged demo-group`)
  4. **Contact SSH decoy** (`probe`)
- **Center Interactive Terminal (`argus-lab>` in muted amber):** Large (`15.5px`) monospace terminal supporting:
  - `help` — Lists available commands.
  - `files` — Lists the 12 fictional monitored files and their descriptions.
  - `show <file_id>` — Prints the current on-disk contents of a managed file.
  - `edit demo-group` — Prompts for group (`[lab-reviewers]`) and fictional member name, shows `Current:` vs `Proposed:` lines, asks `Save this change? [y/N]:`, and writes atomically (re-prompting on `409 Conflict` if the file changed on disk during preview).
  - `edit demo-profile` — Prompts for setting (`[LAB_BANNER]`) and new value, previews diff, and confirms before saving.
  - `save-unchanged [file_id]` — Writes identical bytes to disk to test watcher hash deduplication.
  - `probe` — Sends one benign connection to `192.0.2.10:2222` (or reports why the isolated lab is unavailable).
  - `clear` — Clears terminal output.
- **Bottom Activity Record:** Compact local log (e.g., `14:49:26 Saved demo-group`) with zero detection or scoring details.

---

## 4. How Everything Works Together

1. **Detection & Correlation Pipeline:**
   - Events enter via `journal_collector.sh` (live SSH), `decoy_listener.sh` (live decoy TCP banner), `file_watcher.sh` (`inotifywait` on `~/argus-lab/monitored/`), or `replay.sh` (bundled JSONL fixtures).
   - `normalize_and_insert_event()` redacts credentials (`password=[REDACTED]`), enforces `UNIQUE(run_id, sensor, source_key)`, and stores the row with provenance (`observed`, `replay`, or `generated_exercise`).
   - `correlate_auth_source()` evaluates a 120-second window (`auth_window_ms=120000`) per `(run_id, host, source_ip)`:
     - `>= 5` failures: `+30` risk / `+35` conf
     - `>= 3` distinct usernames: `+20` risk / `+15` conf
     - `auth_success` after qualifying failures: `+25` risk / `+20` conf
     - `decoy_connection` corroboration: `+20` risk / `+20` conf
     - Qualification requires `>= 5` failures OR (`>= 3` distinct users AND decoy contact). Decoy alone or 4 failures alone yields 0 incidents.
   - `correlate_file_divergence()` raises a `file` incident (`65` risk / `95` conf, `high` severity) whenever a monitored file's SHA-256 diverges from its pinned baseline.

2. **File Safety & Two-Step Recovery:**
   - Every managed read validates ownership, `0700`/`0600` permissions, no symlinks, and link count `== 1`, then reads via `/proc/self/fd/<fd>`.
   - `files_reconcile_one()` pipes the validated fd directly to `sha256sum` (preserving trailing newlines) under a per-file `flock`.
   - `files_approve_restore()` re-verifies the baseline hash and observed `expected_current_hash` before atomically replacing the monitored file (`mv -T -f` from a `0600` same-directory temp file) and verifying the post-restore SHA-256 (`recovery_stage='verified'`).

3. **HTTP/CGI API (`lib/api.sh`):**
   - **Defender routes:** `GET /health`, `GET /runs`, `GET /incidents`, `GET /incident?id=`, `GET /events`, `GET /files`, `GET /files/preview?file_id=`, `GET /audit`, `GET /action?id=`, `POST /incidents/status`, `POST /replay`, `POST /auto-mode`, `POST /containment/block`, `POST /containment/unblock`, `POST /files/restore`.
   - **Lab routes:** `GET /lab/files`, `GET /lab/show?file_id=`, `POST /lab/preview`, `POST /lab/apply`, `POST /lab/probe`.
   - **Enforcement:** Rejects non-loopback `Host` headers (`403`), tokens in URL query strings (`403`), missing/invalid `X-Argus-Token` (`401`), cross-origin `POST` (`403`), non-JSON `POST` (`400`), oversized bodies > 8192 bytes (`400`), and unknown `file_id`s (`400`).

4. **Verification Suite:**
   - `./bin/argus test` runs all 4 test scripts in isolated `mktemp -d` directories (33 automated checks + 1 rootless `netlab` integration check when the host kernel permits `unshare -U -n -r`).
