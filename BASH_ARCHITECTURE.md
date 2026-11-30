# ARGUS — Bash Architecture & File-by-File Reference

This document maps **every Bash file** in `/home/granth-kali/Desktop/Project`, its exact path, its internal functions, what it sources, and how the **master CLI (`bin/argus`)**, **background sensors**, **CGI API (`web/cgi-bin/api.cgi`)**, and **test suite** connect at runtime.

---

## 1. The Master Bash File & Execution Entry Points

### Master Entry Point: `/home/granth-kali/Desktop/Project/bin/argus`
`bin/argus` is the **master Bash script** for the entire project. It:
1. Resolves `ARGUS_ROOT` (the repository root).
2. Sources the core libraries in dependency order:
   - `lib/common.sh`
   - `lib/json.sh`
   - `lib/config.sh`
   - `lib/db.sh`
   - `lib/state.sh`
   - `lib/normalize.sh`
   - `lib/correlate.sh`
   - `lib/replay.sh`
   - `lib/files.sh` (optional load guard)
   - `lib/actions.sh` (optional load guard)
3. Refuses execution as real `root` (`EUID == 0`).
4. Dispatches subcommands in `main()`:
   - **Direct commands (handled inside `bin/argus`):** `doctor`, `init`, `token`, `replay`, `status`.
   - **Runtime commands (lazy-sources `lib/cli_runtime.sh`):** `start`, `stop`, `demo`, `netlab`, `test`.

### The 5 Runtime Processes Launched/Connected by ARGUS
Once `./bin/argus start` runs, **five independent processes** work together around `~/argus-lab/state/argus.db` (SQLite WAL):

```text
bin/argus (CLI master)
 ├── lighttpd (web server on 127.0.0.1:8080)
 │     └── spawns per-HTTP-request: web/cgi-bin/api.cgi -> sources lib/* -> lib/api.sh
 ├── setsid -f sensors/file_watcher.sh       (watches ~/argus-lab/monitored/ via inotifywait)
 ├── setsid -f sensors/journal_collector.sh  (polls journalctl -o json)
 └── setsid -f sensors/netlab_worker.sh      (runs inside unshare -U -n -r)
       └── spawns sensors/decoy_listener.sh  (socat TCP4-LISTEN:2222 on 192.0.2.10)
```

---

## 2. How the Bash Modules Connect

1. **Shared State & Persistence (`lib/common.sh` + `lib/db.sh` + `lib/state.sh`):**
   - Every standalone entrypoint (`bin/argus`, `web/cgi-bin/api.cgi`, `sensors/*.sh`) sources `lib/common.sh` first (`umask 077`, `ARGUS_HOME=~/argus-lab`, `ARGUS_DB=~/argus-lab/state/argus.db`).
   - All SQLite writes/reads go through `lib/db.sh` (`db_hex` hex-encodes untrusted strings into `CAST(X'...' AS TEXT)`).
   - `lib/state.sh` loads `config/manifest.tsv` into `ARGUS_MANAGED_FILES` and `ARGUS_FILE_DESCRIPTIONS`, so `bin/argus`, `file_watcher.sh`, `files.sh`, and `api.sh` share one 12-file manifest.
2. **Event Pipeline (`sensors/*` / `lib/replay.sh` → `lib/normalize.sh` → `lib/correlate.sh`):**
   - `journal_collector.sh`, `decoy_listener.sh`, and `replay.sh` call `normalize_and_insert_event()` (`lib/normalize.sh`) and then `correlate_auth_source()` (`lib/correlate.sh`).
   - `file_watcher.sh` calls `files_reconcile_one()` (`lib/files.sh`), which calls `normalize_and_insert_event()` and `correlate_file_divergence()` (`lib/correlate.sh`).
3. **IPC Between Web/CLI and Rootless Netlab (`~/argus-lab/run/action_queue/`):**
   - Because `netlab_worker.sh` runs inside an isolated `unshare -U -n -r` namespace, `lib/actions.sh` and `lib/api.sh` do **not** run `nft` or `socat` directly.
   - Instead, `actions_request_containment()` writes `<action_id>.req` (`act_id<TAB>op<TAB>inc_id<TAB>ip`), and `api.sh` (`POST /lab/probe`) / `cli_runtime.sh` (`_demo_send_probe`) write `probe.req` into `~/argus-lab/run/action_queue/`.
   - `netlab_worker.sh` polls `action_queue/` every `0.5s`, executes `nft` or `socat` inside the namespace, writes `probe.res`, and updates SQLite `actions`, `incidents`, and `audit_log`.
4. **Lab Console Isolation:**
   - `web/lab.html` calls `POST /api/lab/apply` in `lib/api.sh`. That handler writes atomically to `~/argus-lab/monitored/<file_id>` and intentionally **never** calls `files_reconcile_one()`, `normalize_and_insert_event()`, or `correlate_file_divergence()`. `sensors/file_watcher.sh` independently detects the disk change via `inotifywait`.

---

## 3. Complete File-by-File Reference (All 23 Bash Files)

### A. Entry Points

#### 1. `/home/granth-kali/Desktop/Project/bin/argus`
- **Role:** Master CLI dispatcher.
- **Sources:** `lib/common.sh`, `lib/json.sh`, `lib/config.sh`, `lib/db.sh`, `lib/state.sh`, `lib/normalize.sh`, `lib/correlate.sh`, `lib/replay.sh`, `lib/files.sh`, `lib/actions.sh`; lazy-sources `lib/cli_runtime.sh` for `start|stop|demo|netlab|test`.
- **Key Functions:**
  - `usage()` — Prints CLI help.
  - `cmd_doctor()` — Read-only check of `bash`, `sqlite3`, `sha256sum`, `diff`, `flock`, `od`, `jq`, `inotifywait`, `journalctl`, `lighttpd`, `unshare`, `ip`, `nft`, `socat`, and `config/argus.conf`.
  - `cmd_init()` — Loads config and runs `state_init()`.
  - `cmd_token()` — Prints `~/argus-lab/state/operator.token`.
  - `cmd_replay()` — Runs `replay_run_fixture()` for a fixture name and prints resulting incidents.
  - `cmd_status()` — Checks PID files for `lighttpd`, `file_watcher`, `journal_collector`, `netlab_worker` and prints top 10 open incidents.
  - `main()` — Enforces non-root (`EUID != 0`) and routes subcommands.

#### 2. `/home/granth-kali/Desktop/Project/web/cgi-bin/api.cgi`
- **Role:** CGI wrapper invoked by `lighttpd` (`mod_cgi`) for every `/api/*` HTTP request.
- **Sources:** `common.sh`, `json.sh`, `config.sh`, `db.sh`, `state.sh`, `normalize.sh`, `correlate.sh`, `replay.sh`, `files.sh`, `actions.sh`, `api.sh`.
- **Execution:** Loads `config/argus.conf` and calls `api_handle_request`.

---

### B. Core Libraries (`lib/`)

#### 3. `/home/granth-kali/Desktop/Project/lib/common.sh`
- **Role:** Base environment, timestamps, logging, redaction, validation, PID-file & lock helpers.
- **Key Globals:** `ARGUS_ROOT`, `ARGUS_HOME`, `ARGUS_DB`, `ARGUS_TOKEN_FILE`, `ARGUS_INSTALL_MARKER`, `ARGUS_ALERT_LOG`, `ARGUS_APP_LOG`. Sets `umask 077`.
- **Key Functions:**
  - `argus_now_ms()`, `argus_format_ts_ms()` — Millisecond epoch and ISO-8601 UTC formatting.
  - `argus_log()`, `argus_alert_log()` — Writes `argus.log` and bounded (last 2000 lines) `alerts.log`.
  - `argus_gen_id()`, `argus_gen_token_hex()` — `/dev/urandom`-backed IDs and 256-bit hex tokens.
  - `argus_strip_ctrl_and_redact()` — Strips control chars/newlines and redacts `password=`, `token=`, `secret=`, `api_key=`, `Authorization: Bearer ...`.
  - `argus_is_valid_ipv4()`, `argus_is_valid_id()`, `argus_is_valid_basename()` — Strict input validators.
  - `argus_proc_start_ticks()`, `argus_write_pidfile()`, `argus_check_pidfile()`, `argus_stop_pidfile()` — PID-reuse-safe process tracking via `/proc/<pid>/stat` start ticks.
  - `argus_with_lock()` — `flock -w 5` helper.

#### 4. `/home/granth-kali/Desktop/Project/lib/json.sh`
- **Role:** JSON parsing and serialization without requiring `jq`.
- **Key Functions:**
  - `json_escape()`, `json_nullable_str()` — Safe JSON string quoting.
  - `json_get_str()`, `json_is_valid()` — Uses `jq` if installed (`ARGUS_HAS_JQ=1`), otherwise falls back to `sqlite3 :memory:` `json_extract` / `json_valid`.

#### 5. `/home/granth-kali/Desktop/Project/lib/config.sh`
- **Role:** Declarative parser and bounds validator for `config/argus.conf` (never `source`d).
- **Key Globals:** Associative array `ARGUS_CFG`.
- **Key Functions:** `config_load()` — Parses `key=value`, validates non-negative integers, `0..100` score bounds, `sev_medium_min < sev_high_min < sev_critical_min`, `web_bind_port` (`1024..65535`), `web_bind_host == 127.0.0.1`, and `rule_version`.

#### 6. `/home/granth-kali/Desktop/Project/lib/db.sh`
- **Role:** SQLite persistence wrapper (`sqlite3 -batch`).
- **Key Functions:**
  - `db_hex()`, `db_nullable_hex()`, `db_int()` — Encodes strings via `od` into `CAST(X'...' AS TEXT)` to eliminate SQL injection.
  - `db_exec()`, `db_query_tsv()`, `db_query_json()` — Executes SQL with `PRAGMA foreign_keys = ON` and `PRAGMA busy_timeout = 5000`.
  - `db_init_schema()` — Applies `config/schema.sql`.

#### 7. `/home/granth-kali/Desktop/Project/lib/state.sh`
- **Role:** Private state lifecycle, 12-file manifest management, and descriptor-safe file reads.
- **Key Globals:** `ARGUS_MANAGED_FILES` (array), `ARGUS_FILE_DESCRIPTIONS` (associative array).
- **Key Functions:**
  - `state_load_manifest()` — Reads `config/manifest.tsv` at load time.
  - `state_file_description()`, `state_resolve_file_id()` — Manifest lookup and allowlist validation.
  - `state_validate_home_dir()`, `state_validate_subdir()` — Enforces `0700` permissions, owner UID, no symlinks, and `.argus-install` marker.
  - `state_validate_managed_path()` — Rejects symlinks, non-regular files, wrong owner, and `nlink != 1` (hard links).
  - `state_read_regular_file_fd()` — Opens path once, validates `/proc/self/fd/<fd>` (`uid`, `nlink == 1`), and streams contents.
  - `state_init()` — Initializes/upgrades `~/argus-lab/`, preserves existing baselines/edits, and rejects unexpected pre-existing files at new monitored destinations.
  - `state_ensure_live_run()` — Returns or creates the active `live` run in `runs`.

#### 8. `/home/granth-kali/Desktop/Project/lib/normalize.sh`
- **Role:** Event sanitization and deduplicated insertion.
- **Key Functions:** `normalize_and_insert_event()` — Validates IPv4, sanitizes username/host, resolves `file_id`, redacts evidence excerpt, and runs `INSERT OR IGNORE INTO events` (deduplicated on `(run_id, sensor, source_key)`). Returns `event_id` only if inserted.

#### 9. `/home/granth-kali/Desktop/Project/lib/correlate.sh`
- **Role:** Behavioural correlation, risk/confidence scoring, and incident creation/re-scoring.
- **Key Functions:**
  - `correlate_severity_from_risk()` — Maps risk score to `low`/`medium`/`high`/`critical`.
  - `correlate_auth_source()` — Evaluates a `120000ms` window per `(run_id, host, source_ip)`, computes risk/confidence contributions (`>=5` failures, `>=3` distinct users, success after failures, decoy contact), upserts `incidents`, links `incident_events`, logs alerts, and calls `actions_maybe_auto_block()` if live + `auto_containment == 1` + thresholds met.
  - `correlate_file_divergence()` — Creates/updates `file` incidents (`65/95` by default) and links file events.

#### 10. `/home/granth-kali/Desktop/Project/lib/replay.sh`
- **Role:** Deterministic JSONL fixture replay engine.
- **Key Functions:**
  - `replay_list_fixtures()`, `replay_resolve_fixture()` — Lists and validates `fixtures/*.jsonl` (`<= 65536` bytes, no symlinks).
  - `replay_run_fixture()` — Creates a `replay` (or `exercise_*`) run, feeds each JSONL record into `normalize_and_insert_event()`, runs `correlate_auth_source()` / `correlate_file_divergence()`, marks run `completed`, and records a `simulated` audit entry.

#### 11. `/home/granth-kali/Desktop/Project/lib/files.sh`
- **Role:** File baseline reconciliation, unified diffing, and two-step atomic restoration.
- **Key Functions:**
  - `files_compute_diff_excerpt()` — Runs `diff -u --label baseline --label observed` (capped at 4096 chars).
  - `files_reconcile_one()` / `_files_reconcile_one_locked()` — Acquires `reconcile_<file_id>.lock`, validates paths, hashes via `state_read_regular_file_fd | sha256sum`, saves `evidence/*.observed` on divergence, and emits `file_modified` / `file_deleted` + `correlate_file_divergence()` only on actual `(state, hash)` transitions.
  - `files_reconcile_all()` — Reconciles all 12 manifest files.
  - `files_approve_restore()` / `_files_approve_restore_locked()` — Acquires `restore_<file_id>.lock`, re-verifies pinned baseline hash and `expected_current_hash` (returning `3` on stale preview), copies baseline to a `0600` temp file in `monitored/`, atomically swaps via `mv -T -f`, verifies post-restore SHA-256 (`recovery_stage='verified'`), updates `file` incidents to `restored`, and records `actions` + `audit_log`.

#### 12. `/home/granth-kali/Desktop/Project/lib/actions.sh`
- **Role:** Audited operator/policy mutations and containment queue writer.
- **Key Functions:**
  - `actions_record_audit()` — Inserts into `audit_log`.
  - `actions_set_auto_mode()` — Updates `runtime_settings` (`auto_containment`).
  - `actions_update_incident_status()` — Updates `incidents.analyst_status` (`Open`/`Investigating`/`Closed`).
  - `actions_request_containment()` — Rejects `replay` mode or any IP other than `192.0.2.20`, checks `netlab_worker.pid`, writes `<act_id>.req` to `~/argus-lab/run/action_queue/`, and logs pending action.
  - `actions_maybe_auto_block()` — Idempotent (`auto:<incident_id>`) policy auto-block wrapper.

#### 13. `/home/granth-kali/Desktop/Project/lib/api.sh`
- **Role:** HTTP/CGI router and JSON API implementation.
- **Key Functions:**
  - `api_respond()`, `api_error()`, `api_ok()`, `api_query_param()`, `api_parse_limit_offset()`.
  - `api_handle_request()` — Enforces `Host` (`127.0.0.1:8080`/`localhost:8080`), forbids `?token=` in URL (`403`), validates `X-Argus-Token` (`401`), enforces `Origin`, `application/json`, and `<= 8192` byte body on `POST`, and dispatches routes:
    - Defender `GET`: `/health`, `/runs`, `/incidents`, `/incident`, `/events`, `/files`, `/files/preview`, `/audit`, `/action`.
    - Defender `POST`: `/incidents/status`, `/replay`, `/auto-mode`, `/containment/block`, `/containment/unblock`, `/files/restore`.
    - Lab `GET`: `/lab/files`, `/lab/show`.
    - Lab `POST`: `/lab/preview`, `/lab/apply` (via `_api_handle_lab_mutation()` — atomic disk write with `409` stale-hash check, zero ARGUS alert writes), `/lab/probe`.

#### 14. `/home/granth-kali/Desktop/Project/lib/cli_runtime.sh`
- **Role:** Runtime commands sourced on demand by `bin/argus`.
- **Key Functions:**
  - `cmd_netlab()` — Starts/stops `sensors/netlab_worker.sh`.
  - `cmd_start()` — Renders `config/lighttpd.conf.in`, starts `lighttpd`, and launches `file_watcher.sh`, `journal_collector.sh`, and `netlab_worker.sh` detached via `setsid -f`.
  - `cmd_stop()` — Cleanly stops all 4 services via `argus_stop_pidfile()`.
  - `_demo_send_probe()` — Sends `probe.req` to `action_queue/` and reads `probe.res`.
  - `cmd_demo()` — Implements `demo touch-file`, `demo probe`, and `demo exercise <manual|auto>`.
  - `cmd_test()` — Executes `tests/run_all.sh`.

---

### C. Background Sensors (`sensors/`)

#### 15. `/home/granth-kali/Desktop/Project/sensors/file_watcher.sh`
- **Role:** Real-time file integrity monitor (`inotifywait`).
- **Sources (when run directly):** `common.sh`, `json.sh`, `config.sh`, `db.sh`, `state.sh`, `normalize.sh`, `correlate.sh`, `files.sh`.
- **Behavior:** Reconciles all 12 files on startup (`files_reconcile_all`), then streams `inotifywait -m -q -e close_write,moved_to,moved_from,delete` on `~/argus-lab/monitored/`. Calls `state_resolve_file_id()` + `files_reconcile_one()` for any matching manifest file and updates `sensor_state` (`file_watcher`).

#### 16. `/home/granth-kali/Desktop/Project/sensors/journal_collector.sh`
- **Role:** Live `journalctl` SSH/service event collector (also sourceable for `journal_parse_json_line()`).
- **Sources (when run directly):** `common.sh`, `json.sh`, `config.sh`, `db.sh`, `state.sh`, `normalize.sh`, `correlate.sh`, `actions.sh`.
- **Behavior:** Checks `journalctl` availability/permissions, polls `journalctl -o json` every `3s` using persisted cursor (`sensor_state.cursor_value`), parses `auth_failure`, `auth_success`, and `service_state` records, and runs `normalize_and_insert_event()` + `correlate_auth_source()`.

#### 17. `/home/granth-kali/Desktop/Project/sensors/netlab_worker.sh`
- **Role:** Rootless `unshare -U -n -r` network namespace controller.
- **Sources:** `common.sh`, `json.sh`, `config.sh`, `db.sh`, `state.sh`, `actions.sh`.
- **Behavior:** Verifies `unshare`, `ip`, `nft`, `socat` and rootless namespace support, re-execs itself with `--inner`, configures `lo` with `192.0.2.10/32` and `192.0.2.20/32`, creates `nftables` table `inet argus_lab` + timed set `@blocked_sources`, spawns `sensors/decoy_listener.sh`, processes `action_queue/*.req` (`block`/`unblock`) and `probe.req`, and tracks 60s rule expiry.

#### 18. `/home/granth-kali/Desktop/Project/sensors/decoy_listener.sh`
- **Role:** Low-interaction SSH banner decoy listener on `192.0.2.10:2222`.
- **Sources:** `common.sh`, `json.sh`, `config.sh`, `db.sh`, `state.sh`, `normalize.sh`, `correlate.sh`, `actions.sh`.
- **Behavior:** Runs `socat TCP4-LISTEN:2222,bind=192.0.2.10,reuseaddr,fork,max-children=8` invoking itself with `--handle-conn`; sends `SSH-2.0-ARGUS_Decoy_1.0`, reads one bounded client line, attributes to an armed exercise run or live run, inserts `decoy_connection`, and calls `correlate_auth_source()`.

---

### D. Test Suite (`tests/`)

#### 19. `/home/granth-kali/Desktop/Project/tests/run_all.sh`
- **Role:** Master test runner invoked by `./bin/argus test` (runs the 4 test scripts below and tallies `PASS`/`FAIL`/`SKIPPED`).

#### 20. `/home/granth-kali/Desktop/Project/tests/test_scoring_and_replay.sh`
- **Role:** Verifies all 8 replay fixtures, scoring weights, 120s window boundary, host/IP/run isolation, journal JSON parsing, and invalid config rejection in an isolated `mktemp -d` `ARGUS_HOME`.

#### 21. `/home/granth-kali/Desktop/Project/tests/test_files_and_recovery.sh`
- **Role:** Verifies file edit detection (`65/95`), stale preview rejection, SHA-256 verified restore, rename-over-save, delete+recreate, symlink/hard-link rejection, outside-root sentinel safety, 12-file monitoring+restore, duplicate/unchanged save deduplication, and in-place 2-file upgrade + unexpected destination rejection.

#### 22. `/home/granth-kali/Desktop/Project/tests/test_api_and_security.sh`
- **Role:** Invokes `web/cgi-bin/api.cgi` directly to verify `401` invalid token, `403` URL token, `403` bad `Host`, `403` cross-origin `POST`, `400` oversized body, `400` arbitrary `file_id`, authenticated `GET`/`POST`, isolated Lab Console `/lab/files` + `/lab/preview` + `/lab/apply` + `409` stale preview, and `lighttpd` presence.

#### 23. `/home/granth-kali/Desktop/Project/tests/test_netlab.sh`
- **Role:** Verifies rootless `unshare` + `netlab_worker.sh` + `decoy_listener.sh` + `nftables` `block`/`unblock` if the host kernel permits `unshare -U -n -r` (otherwise emits `[SKIPPED]`).
