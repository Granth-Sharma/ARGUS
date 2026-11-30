#!/usr/bin/env bash
# Real-time directory watcher (inotifywait) and baseline reconciliation for ARGUS.

file_watcher_update_state() {
    local status="$1" detail="$2" last_evt="${3:-}"
    local now_ms
    now_ms=$(argus_now_ms)
    db_exec "
        INSERT INTO sensor_state(sensor, status, detail, last_heartbeat_ms, last_event_ms)
        VALUES ('file_watcher', $(db_hex "$status"), $(db_hex "$detail"), $(db_int "$now_ms"), $(db_nullable_hex "$last_evt"))
        ON CONFLICT(sensor) DO UPDATE SET
            status=excluded.status,
            detail=excluded.detail,
            last_heartbeat_ms=excluded.last_heartbeat_ms,
            last_event_ms=coalesce(excluded.last_event_ms, sensor_state.last_event_ms);
    "
}

file_watcher_loop() {
    local run_id
    run_id=$(state_ensure_live_run)

    # Reconcile on startup
    files_reconcile_all 1 "$run_id"

    if ! command -v inotifywait >/dev/null 2>&1; then
        file_watcher_update_state "unavailable" "inotifywait not installed (install: sudo apt install inotify-tools)" ""
        return 1
    fi

    file_watcher_update_state "healthy_idle" "Watching ${ARGUS_HOME}/monitored" ""
    trap 'file_watcher_update_state "stopped" "File watcher stopped" ""; exit 0' TERM INT

    local mon_dir="${ARGUS_HOME}/monitored"
    while true; do
        while IFS='|' read -r ev_name fname; do
            if state_resolve_file_id "$fname" >/dev/null 2>&1; then
                files_reconcile_one "$fname" 1 "$run_id" "inotify" || true
                file_watcher_update_state "active" "Observed ${ev_name} on ${fname}" "$(argus_now_ms)"
            fi
        done < <(inotifywait -m -q -e close_write,moved_to,moved_from,delete --format '%e|%f' "$mon_dir" 2>/dev/null || true)

        # If inotifywait exited (watch loss), reconcile and retry
        file_watcher_update_state "stale" "Watch restarted; reconciling baselines" ""
        files_reconcile_all 1 "$run_id"
        sleep 2
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    ARGUS_ROOT="${ARGUS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    source "${ARGUS_ROOT}/lib/common.sh"
    source "${ARGUS_ROOT}/lib/json.sh"
    source "${ARGUS_ROOT}/lib/config.sh"
    source "${ARGUS_ROOT}/lib/db.sh"
    source "${ARGUS_ROOT}/lib/state.sh"
    source "${ARGUS_ROOT}/lib/normalize.sh"
    source "${ARGUS_ROOT}/lib/correlate.sh"
    source "${ARGUS_ROOT}/lib/activity.sh"
    source "${ARGUS_ROOT}/lib/files.sh"
    config_load "${ARGUS_ROOT}/config/argus.conf"
    argus_write_pidfile "${ARGUS_HOME}/run/file_watcher.pid" "$$"
    file_watcher_loop
fi
