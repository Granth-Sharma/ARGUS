#!/usr/bin/env bash
# Low-interaction SSH identification decoy listener for ARGUS.
# Runs inside the isolated network namespace bound to 192.0.2.10:2222.
# Sends SSH banner, reads at most one bounded client identification line, logs, and closes.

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
source "${ARGUS_ROOT}/lib/actions.sh"

config_load "${ARGUS_ROOT}/config/argus.conf"

# When invoked with --handle-conn, this handles one accepted socat connection.
if [[ "${1:-}" == "--handle-conn" ]]; then
    local_peer="${SOCAT_PEERADDR:-192.0.2.20}"
    local_port="${SOCAT_PEERPORT:-0}"

    # Send SSH identification banner
    printf 'SSH-2.0-ARGUS_Decoy_1.0\r\n'
    # Read at most one bounded line (128 chars) with 2s timeout
    client_banner=""
    IFS= read -r -t 2 -n 128 client_banner || true
    client_banner=$(argus_strip_ctrl_and_redact "${client_banner:-none}" 100)

    now_ms=$(argus_now_ms)
    host=$(hostname -s 2>/dev/null || echo "kali-lab")
    skey="decoy:${now_ms}:${local_peer}:${local_port}"
    msg="SSH decoy connection on 192.0.2.10:2222 from ${local_peer}:${local_port} banner=${client_banner}"

    # Check if an isolated exercise is currently armed (and not expired)
    armed_run=$(db_query_tsv "SELECT value FROM runtime_settings WHERE key='armed_exercise_run_id';")
    armed_exp=$(db_query_tsv "SELECT value FROM runtime_settings WHERE key='armed_exercise_expires_ms';")

    target_run=""
    target_mode="live"
    target_prov="observed"
    if [[ -n "$armed_run" && "$armed_exp" =~ ^[0-9]+$ ]] && (( now_ms <= armed_exp )); then
        target_run="$armed_run"
        target_mode=$(db_query_tsv "SELECT mode FROM runs WHERE run_id=$(db_hex "$armed_run");")
        [[ -z "$target_mode" ]] && target_mode="exercise_manual"
        target_prov="observed"
        # Consume the armed slot after claiming this probe
        db_exec "DELETE FROM runtime_settings WHERE key IN ('armed_exercise_run_id', 'armed_exercise_expires_ms');"
    else
        target_run=$(state_ensure_live_run)
    fi

    evt_id=$(normalize_and_insert_event "$target_run" "$target_mode" "$target_prov" "$now_ms" "decoy" "$host" "decoy_connection" "$local_peer" "" "" "$skey" "$msg")
    if [[ -n "$evt_id" ]] && argus_is_valid_ipv4 "$local_peer"; then
        correlate_auth_source "$target_run" "$host" "$local_peer"
    fi
    if type activity_record >/dev/null 2>&1; then
        local decoy_inc=""
        if [[ -n "$evt_id" ]]; then
            decoy_inc=$(db_query_tsv "SELECT incident_id FROM incident_events WHERE event_id=$(db_hex "$evt_id") LIMIT 1;" 2>/dev/null || true)
        fi
        activity_record "" "SSH decoy (192.0.2.10:2222)" "sensor" "live" "decoy_observed" \
            "Connection to SSH decoy from ${local_peer}:${local_port}" "192.0.2.10:2222" "Observed" "suspicious" \
            "Observed connection to SSH decoy listener (recorded even when incident threshold is not reached)" \
            "" "" "" "$decoy_inc" "$target_run" >/dev/null
    fi
    exit 0
fi

# Listener main mode (must run inside the netlab namespace)
exec socat -T 3 TCP4-LISTEN:2222,bind=192.0.2.10,reuseaddr,fork,max-children=8 \
    EXEC:"/usr/bin/env ARGUS_ROOT=${ARGUS_ROOT} ARGUS_HOME=${ARGUS_HOME} ${ARGUS_ROOT}/sensors/decoy_listener.sh --handle-conn"
