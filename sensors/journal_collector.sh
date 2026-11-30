#!/usr/bin/env bash
# Journal authentication & service lifecycle collector for ARGUS.
# Can be sourced for journal_parse_json_line() / journal_ingest_file(), or executed as a daemon.

journal_update_sensor_state() {
    local status="$1" detail="$2" cursor="${3:-}" last_evt="${4:-}"
    local now_ms
    now_ms=$(argus_now_ms)
    db_exec "
        INSERT INTO sensor_state(sensor, status, detail, cursor_value, last_heartbeat_ms, last_event_ms)
        VALUES ('journal', $(db_hex "$status"), $(db_hex "$detail"), $(db_nullable_hex "$cursor"), $(db_int "$now_ms"), $(db_nullable_hex "$last_evt"))
        ON CONFLICT(sensor) DO UPDATE SET
            status=excluded.status,
            detail=excluded.detail,
            cursor_value=coalesce(excluded.cursor_value, sensor_state.cursor_value),
            last_heartbeat_ms=excluded.last_heartbeat_ms,
            last_event_ms=coalesce(excluded.last_event_ms, sensor_state.last_event_ms);
    "
}

# Parse one journalctl -o json line and ingest if it matches allowlisted shapes.
# Args: json_line run_id mode provenance
journal_parse_json_line() {
    local line="$1"
    local run_id="$2"
    local mode="${3:-live}"
    local provenance="${4:-observed}"

    json_is_valid "$line" || return 0

    local cursor rt_us host ident unit msg
    cursor=$(json_get_str "$line" ".__CURSOR")
    rt_us=$(json_get_str "$line" ".__REALTIME_TIMESTAMP")
    host=$(json_get_str "$line" "._HOSTNAME")
    ident=$(json_get_str "$line" ".SYSLOG_IDENTIFIER")
    unit=$(json_get_str "$line" "._SYSTEMD_UNIT")
    msg=$(json_get_str "$line" ".MESSAGE")

    [[ -z "$msg" ]] && return 0
    local evt_ms
    if [[ "$rt_us" =~ ^[0-9]+$ ]]; then
        evt_ms=$((rt_us / 1000))
    else
        evt_ms=$(argus_now_ms)
    fi
    [[ -z "$host" ]] && host=$(hostname -s 2>/dev/null || echo "kali-lab")
    [[ -z "$cursor" ]] && cursor="j_${evt_ms}_$(printf '%s' "$msg" | sha256sum | awk '{print substr($1,1,16)}')"

    local event_type="" user="" ip=""

    # 1. SSH authentication records
    if [[ "$ident" == "sshd" || "$unit" == "ssh.service" || "$unit" == "sshd.service" ]]; then
        if [[ "$msg" =~ Failed[[:space:]]+password[[:space:]]+for[[:space:]]+(invalid[[:space:]]+user[[:space:]]+)?([a-zA-Z0-9._-]+)[[:space:]]+from[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
            event_type="auth_failure"
            user="${BASH_REMATCH[2]}"
            ip="${BASH_REMATCH[3]}"
        elif [[ "$msg" =~ Invalid[[:space:]]+user[[:space:]]+([a-zA-Z0-9._-]+)[[:space:]]+from[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
            event_type="auth_failure"
            user="${BASH_REMATCH[1]}"
            ip="${BASH_REMATCH[2]}"
        elif [[ "$msg" =~ Accepted[[:space:]]+(password|publickey)[[:space:]]+for[[:space:]]+([a-zA-Z0-9._-]+)[[:space:]]+from[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
            event_type="auth_success"
            user="${BASH_REMATCH[2]}"
            ip="${BASH_REMATCH[3]}"
        fi
    fi

    # 2. Bounded allowlist of service lifecycle records
    if [[ -z "$event_type" && ( "$ident" == "systemd" || "$unit" == "ssh.service" || "$unit" == "sshd.service" ) ]]; then
        if [[ "$msg" =~ ^(Started|Stopped|Reloaded)[[:space:]]+(OpenBSD[[:space:]]+Secure[[:space:]]+Shell|ssh\.service|sshd\.service) ]]; then
            event_type="service_state"
        fi
    fi

    [[ -z "$event_type" ]] && return 0

    local evt_id
    evt_id=$(normalize_and_insert_event "$run_id" "$mode" "$provenance" "$evt_ms" "journal" "$host" "$event_type" "$ip" "$user" "" "$cursor" "$msg")
    if [[ -n "$evt_id" ]]; then
        if [[ "$event_type" == "auth_failure" || "$event_type" == "auth_success" ]]; then
            if argus_is_valid_ipv4 "$ip"; then
                correlate_auth_source "$run_id" "$host" "$ip"
            fi
        fi
        printf '%s\t%s\n' "$cursor" "$evt_ms"
    fi
}

journal_ingest_fixture_file() {
    local jfile="$1"
    local run_id="$2"
    local mode="${3:-replay}"
    local provenance="${4:-replay}"
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        journal_parse_json_line "$line" "$run_id" "$mode" "$provenance" >/dev/null || true
    done < "$jfile"
}

journal_collector_loop() {
    if ! command -v journalctl >/dev/null 2>&1; then
        journal_update_sensor_state "unavailable" "journalctl not installed" "" ""
        return 1
    fi
    if ! journalctl -n 1 >/dev/null 2>&1; then
        journal_update_sensor_state "permission_denied" "Current user lacks permission to read systemd journal" "" ""
        return 1
    fi

    local run_id
    run_id=$(state_ensure_live_run)
    journal_update_sensor_state "healthy_idle" "Monitoring journald SSH & service records" "" ""

    trap 'journal_update_sensor_state "stopped" "Journal collector stopped" "" ""; exit 0' TERM INT

    while true; do
        local cursor
        cursor=$(db_query_tsv "SELECT coalesce(cursor_value,'') FROM sensor_state WHERE sensor='journal';")
        local -a jargs=(-o json --no-pager)
        if [[ -n "$cursor" ]]; then
            jargs+=(--after-cursor="$cursor")
        else
            jargs+=(-n 50)
        fi

        local last_cur="$cursor" last_evt=""
        local line
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            local res
            res=$(journal_parse_json_line "$line" "$run_id" "live" "observed" || true)
            if [[ -n "$res" ]]; then
                last_cur="${res%%$'\t'*}"
                last_evt="${res#*$'\t'}"
            else
                # Still advance cursor for skipped journal lines so we don't re-read endlessly
                local c
                c=$(json_get_str "$line" ".__CURSOR")
                [[ -n "$c" ]] && last_cur="$c"
            fi
        done < <(journalctl "${jargs[@]}" 2>/dev/null || true)

        if [[ -n "$last_evt" ]]; then
            journal_update_sensor_state "active" "Receiving journal events" "$last_cur" "$last_evt"
        else
            journal_update_sensor_state "healthy_idle" "Monitoring journald (idle)" "$last_cur" ""
        fi
        sleep 3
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
    source "${ARGUS_ROOT}/lib/actions.sh"
    config_load "${ARGUS_ROOT}/config/argus.conf"
    argus_write_pidfile "${ARGUS_HOME}/run/journal_collector.pid" "$$"
    journal_collector_loop
fi
