#!/usr/bin/env bash
# Rootless user+network namespace containment worker & decoy host for ARGUS.
# Never falls back to host firewall commands.

set -euo pipefail

ARGUS_ROOT="${ARGUS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ARGUS_ROOT}/lib/common.sh"
source "${ARGUS_ROOT}/lib/json.sh"
source "${ARGUS_ROOT}/lib/config.sh"
source "${ARGUS_ROOT}/lib/db.sh"
source "${ARGUS_ROOT}/lib/state.sh"
source "${ARGUS_ROOT}/lib/actions.sh"

config_load "${ARGUS_ROOT}/config/argus.conf"
export PATH="$PATH:/sbin:/usr/sbin"

netlab_update_sensor() {
    local status="$1" detail="$2"
    local now_ms
    now_ms=$(argus_now_ms)
    db_exec "
        INSERT INTO sensor_state(sensor, status, detail, last_heartbeat_ms)
        VALUES ('netlab', $(db_hex "$status"), $(db_hex "$detail"), $(db_int "$now_ms"))
        ON CONFLICT(sensor) DO UPDATE SET
            status=excluded.status, detail=excluded.detail, last_heartbeat_ms=excluded.last_heartbeat_ms;
        INSERT INTO sensor_state(sensor, status, detail, last_heartbeat_ms)
        VALUES ('decoy', $(db_hex "$status"), $(db_hex "$detail"), $(db_int "$now_ms"))
        ON CONFLICT(sensor) DO UPDATE SET
            status=excluded.status, detail=excluded.detail, last_heartbeat_ms=excluded.last_heartbeat_ms;
    "
}

# Reconcile any DB 'blocked' incidents if worker just started (since namespace rules are ephemeral)
netlab_reconcile_on_startup() {
    local now_ms
    now_ms=$(argus_now_ms)
    db_exec "
        UPDATE incidents SET containment_status='expired', updated_utc_ms=$(db_int "$now_ms")
        WHERE containment_status IN ('blocked', 'pending');
    "
}

# Inner worker running inside unshare -U -n -r
netlab_inner_main() {
    local host_ns="$1"
    local cur_ns
    cur_ns=$(readlink /proc/self/ns/net 2>/dev/null || echo "")
    if [[ -z "$cur_ns" || "$cur_ns" == "$host_ns" ]]; then
        netlab_update_sensor "unavailable" "Namespace isolation verification failed (cur_ns == host_ns)"
        exit 1
    fi
    printf '%s\n' "$cur_ns" > "${ARGUS_HOME}/run/netlab.ns"
    chmod 0600 "${ARGUS_HOME}/run/netlab.ns"

    # Verify only loopback interface exists
    local ifaces
    ifaces=$(ip -o link show | awk -F': ' '{print $2}' | tr '\n' ' ')
    if [[ "$ifaces" != "lo " && "$ifaces" != "lo" ]]; then
        netlab_update_sensor "unavailable" "Unexpected interfaces in lab namespace: ${ifaces}"
        exit 1
    fi

    # Configure loopback with lab decoy (.10) and demo client (.20)
    ip link set lo up
    ip addr add 192.0.2.10/32 dev lo
    ip addr add 192.0.2.20/32 dev lo

    # Create project-owned nft table, timed set, and scoped input rule
    local ttl="${ARGUS_CFG[auto_block_ttl_sec]:-60}"
    nft -f - <<NFT
add table inet argus_lab
add set inet argus_lab blocked_sources { type ipv4_addr; flags timeout; timeout ${ttl}s; }
add chain inet argus_lab input { type filter hook input priority 0; policy accept; }
add rule inet argus_lab input ip daddr 192.0.2.10 tcp dport 2222 ip saddr @blocked_sources drop
NFT

    # Start decoy listener in background inside this namespace
    "${ARGUS_ROOT}/sensors/decoy_listener.sh" &
    local decoy_pid=$!

    cleanup_inner() {
        kill -TERM "$decoy_pid" 2>/dev/null || true
        wait "$decoy_pid" 2>/dev/null || true
        rm -f "${ARGUS_HOME}/run/netlab.ns" "${ARGUS_HOME}/run/netlab_worker.pid"
        netlab_update_sensor "stopped" "Netlab namespace exited cleanly"
        exit 0
    }
    trap cleanup_inner TERM INT

    netlab_reconcile_on_startup
    netlab_update_sensor "active" "Rootless namespace active (${cur_ns}); decoy 192.0.2.10:2222"

    local qdir="${ARGUS_HOME}/run/action_queue"
    mkdir -p -m 0700 "$qdir"

    local tick=0
    while true; do
        # Process queued requests
        local req_file
        for req_file in "${qdir}/"*.req; do
            [[ -f "$req_file" ]] || continue
            local act_id op inc_id src_ip
            IFS=$'\t' read -r act_id op inc_id src_ip < "$req_file" || true
            rm -f "$req_file"
            [[ -n "$act_id" && -n "$op" ]] || continue

            local now_ms
            now_ms=$(argus_now_ms)
            if [[ "$src_ip" != "192.0.2.20" ]]; then
                db_exec "UPDATE actions SET status='rejected', verification_status='failed', detail='Protected IP rejected by worker', completed_utc_ms=$(db_int "$now_ms") WHERE action_id=$(db_hex "$act_id");"
                continue
            fi

            if [[ "$op" == "block" ]]; then
                if nft add element inet argus_lab blocked_sources "{ 192.0.2.20 timeout ${ttl}s }" 2>/dev/null; then
                    if nft get element inet argus_lab blocked_sources "{ 192.0.2.20 }" >/dev/null 2>&1; then
                        db_exec "
                            UPDATE actions SET status='succeeded', verification_status='verified', detail=$(db_hex "nftables element 192.0.2.20 verified for ${ttl}s"), completed_utc_ms=$(db_int "$now_ms") WHERE action_id=$(db_hex "$act_id");
                            UPDATE incidents SET containment_status='blocked', updated_utc_ms=$(db_int "$now_ms") WHERE incident_id=$(db_hex "$inc_id");
                        "
                        actions_record_audit "$act_id" "$inc_id" "" "policy" "block" "Netlab containment applied" "succeeded" "verified" "nftables @blocked_sources contains 192.0.2.20"
                    else
                        db_exec "UPDATE actions SET status='failed', verification_status='failed', detail='nft membership check failed after add', completed_utc_ms=$(db_int "$now_ms") WHERE action_id=$(db_hex "$act_id");"
                    fi
                else
                    db_exec "UPDATE actions SET status='failed', verification_status='failed', detail='nft add element failed', completed_utc_ms=$(db_int "$now_ms") WHERE action_id=$(db_hex "$act_id");"
                fi
            elif [[ "$op" == "unblock" ]]; then
                nft delete element inet argus_lab blocked_sources "{ 192.0.2.20 }" 2>/dev/null || true
                if ! nft get element inet argus_lab blocked_sources "{ 192.0.2.20 }" >/dev/null 2>&1; then
                    db_exec "
                        UPDATE actions SET status='succeeded', verification_status='verified', detail='nftables element 192.0.2.20 removed', completed_utc_ms=$(db_int "$now_ms") WHERE action_id=$(db_hex "$act_id");
                        UPDATE incidents SET containment_status='unblocked', updated_utc_ms=$(db_int "$now_ms") WHERE incident_id=$(db_hex "$inc_id");
                    "
                    actions_record_audit "$act_id" "$inc_id" "" "operator" "unblock" "Netlab containment released" "succeeded" "verified" "192.0.2.20 removed from @blocked_sources"
                fi
            fi
        done

        # Handle probe requests
        if [[ -f "${qdir}/probe.req" ]]; then
            rm -f "${qdir}/probe.req"
            local probe_out="" probe_rc=0
            probe_out=$(printf 'SSH-2.0-ARGUS_Probe_1.0\r\n' | socat -T 2 STDIO TCP4:192.0.2.10:2222,bind=192.0.2.20 2>&1) || probe_rc=$?
            printf '%s\t%s\n' "$probe_rc" "$probe_out" > "${qdir}/probe.res"
        fi

        # Periodic expiry & heartbeat check (every ~2s)
        tick=$((tick + 1))
        if (( tick % 4 == 0 )); then
            local now_ms
            now_ms=$(argus_now_ms)
            if ! nft get element inet argus_lab blocked_sources "{ 192.0.2.20 }" >/dev/null 2>&1; then
                db_exec "UPDATE incidents SET containment_status='expired', updated_utc_ms=$(db_int "$now_ms") WHERE containment_status='blocked' AND source_ip='192.0.2.20';"
            fi
            netlab_update_sensor "active" "Rootless namespace active (${cur_ns}); decoy 192.0.2.10:2222"
        fi

        if ! kill -0 "$decoy_pid" 2>/dev/null; then
            "${ARGUS_ROOT}/sensors/decoy_listener.sh" &
            decoy_pid=$!
        fi
        sleep 0.5
    done
}

if [[ "${1:-}" == "--inner" ]]; then
    netlab_inner_main "$2"
    exit 0
fi

# Outer entry point: verify prerequisites and launch unshare
for bin in unshare ip nft socat; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        netlab_update_sensor "unavailable" "Missing dependency: ${bin}"
        printf 'Netlab unavailable: missing %s\n' "$bin" >&2
        exit 1
    fi
done

host_ns=$(readlink /proc/self/ns/net 2>/dev/null || echo "")
if ! err=$(unshare -U -n -r /bin/true 2>&1); then
    netlab_update_sensor "unavailable" "Rootless namespace unsupported: ${err}"
    printf 'Netlab unavailable: %s\n' "$err" >&2
    exit 1
fi

argus_write_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" "$$"
exec unshare -U -n -r "$0" --inner "$host_ns"
