# ARGUS — Automated Real-time Guard for Unix Systems

Single-host Bash 5 + SQLite + `lighttpd` security monitoring, behavioural correlation, file integrity recovery, and rootless containment console built for Kali Linux.

## Quick Start

```bash
./bin/argus doctor
./bin/argus init
./bin/argus token
./bin/argus start
./bin/argus replay ssh_attack_chain
```

Open `http://127.0.0.1:8080` in a local browser and paste the 64-hex-character token from `./bin/argus token` into the unlock screen.

To stop all ARGUS processes cleanly (preserving all evidence, baselines, and SQLite records):

```bash
./bin/argus stop
```

## Dependencies (Kali / Debian)

ARGUS never runs package installations automatically. Install any missing packages manually:

| Capability | Commands | Kali / Debian Package |
|---|---|---|
| Core | `bash` (>=5), `sqlite3`, `sha256sum`, `diff`, `flock`, `od` | `bash`, `sqlite3`, `coreutils`, `diffutils`, `util-linux` |
| JSON CLI | `jq` (optional; `sqlite3` JSON fallback built in) | `sudo apt install jq` |
| Live File Monitoring | `inotifywait` | `sudo apt install inotify-tools` |
| Local Web Console | `lighttpd` (with `mod_cgi`) | `sudo apt install lighttpd` |
| Isolated Network Lab | `unshare`, `ip`, `nft`, `socat` | `util-linux`, `iproute2`, `nftables`, `socat` |

### Graceful Degradation
- **Without `journalctl` permissions**: Live journal collection reports `permission_denied` in sensor health; deterministic replay, file integrity, and the web console continue working.
- **Without rootless user/network namespaces (`unshare -U -n -r`) or `nft`**: `netlab` and `decoy` report `unavailable` and real containment fails closed; replay, scoring, file monitoring, restoration, and the web console continue working.

## Filesystem & Network Boundaries

- **Operator State (`~/argus-lab/`, `umask 077`)**: Created with `0700` permissions and an `.argus-install` ownership marker. Subdirectories: `monitored/`, `baselines/`, `evidence/`, `state/`, `run/`, `logs/`.
- **Managed Files**: Only two artificial, non-secret templates (`demo-sshd.conf` and `demo-app.conf`) are eligible for monitoring, diffing, backup, or restoration, resolved strictly by `file_id`. Symlinks, hard links, and arbitrary paths are rejected.
- **Web Console (`127.0.0.1:8080`)**: Bound to loopback only. Protected by `Host` header validation, `X-Argus-Token` header authentication, same-origin `Origin` checks on `POST`, strict CSP, and `textContent` rendering.
- **Rootless Containment (`192.0.2.10:2222` <-> `192.0.2.20`)**: Runs inside `unshare -U -n -r` with loopback aliases only (`192.0.2.10/32` decoy, `192.0.2.20/32` client), a project-owned `nftables` table (`inet argus_lab`), and a 60s timed set (`@blocked_sources`). Never modifies host firewall rules or `/etc`.

## Threat Model & Honest Limitations

- Designed for a single personal local operator inspecting untrusted log/HTTP inputs.
- Same-user malware or a compromised host OS lies outside this tool's protection.
- The dashboard token is a local operator credential, not enterprise RBAC.
- The audit log is local and persistent in SQLite, not tamper-proof hardware/remote storage.

## Bundled Replay Fixtures & Scoring Matrix (`rule_version=1.0.0`)

| Fixture | Expected Score (Risk/Conf) | Observed Score | Expected Incidents | Observed Incidents |
|---|---:|---:|---:|---:|
| `four_failures` | 0 / 0 | 0 / 0 | 0 | 0 |
| `five_failures_one_user` | 30 / 35 | 30 / 35 | 1 (medium) | 1 (medium) |
| `five_failures_three_users` | 50 / 50 | 50 / 50 | 1 (medium) | 1 (medium) |
| `bruteforce_then_success` | 75 / 70 | 75 / 70 | 1 (high) | 1 (high) |
| `ssh_attack_chain` | 95 / 90 | 95 / 90 | 1 (critical) | 1 (critical) |
| `decoy_three_users_low_fail` | 40 / 35 | 40 / 35 | 1 (medium) | 1 (medium) |
| `decoy_only` | 0 / 0 | 0 / 0 | 0 | 0 |
| `normal_service` | 0 / 0 | 0 / 0 | 0 | 0 |

Bundled corpus match rate: **8 / 8 (100%)** on the 8 hand-authored fixtures above.

## Running Acceptance Tests

```bash
./bin/argus test
```
