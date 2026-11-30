#!/usr/bin/env bash
# Action queue, audit logging, and containment request coordination.

actions_record_audit() {
    local action_id="$1"
    local incident_id="$2"
    local file_id="$3"
    local actor="$4"
    local event_type="$5"
    local reason="$6"
    local outcome="$7"
    local verification="$8"
    local detail="$9"
    local now_ms
    now_ms=$(argus_now_ms)
    local aud_id
    aud_id=$(argus_gen_id "aud")
    db_exec "
        INSERT INTO audit_log(audit_id, action_id, incident_id, file_id, actor, event_type, reason, outcome, verification, detail, created_utc_ms)
        VALUES (
            $(db_hex "$aud_id"), $(db_nullable_hex "$action_id"), $(db_nullable_hex "$incident_id"),
            $(db_nullable_hex "$file_id"), $(db_hex "$actor"), $(db_hex "$event_type"),
            $(db_hex "$reason"), $(db_hex "$outcome"), $(db_hex "$verification"),
            $(db_hex "$detail"), $(db_int "$now_ms")
        );
    "
}

actions_set_auto_mode() {
    local enabled="$1"
    local actor="${2:-operator}"
    local reason="${3:-Operator toggled auto containment}"
    local val="0"
    [[ "$enabled" == "1" || "$enabled" == "true" ]] && val="1"
    local now_ms act_id
    now_ms=$(argus_now_ms)
    act_id=$(argus_gen_id "act")
    db_exec "
        INSERT INTO runtime_settings(key, value, updated_utc_ms) VALUES ('auto_containment', $(db_hex "$val"), $(db_int "$now_ms"))
        ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_utc_ms=excluded.updated_utc_ms;
        INSERT INTO actions(action_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
        VALUES ($(db_hex "$act_id"), 'auto_mode', $(db_hex "$actor"), 'auto_containment', $(db_hex "$reason"), 'succeeded', 'verified', $(db_hex "auto_containment=${val}"), $(db_int "$now_ms"), $(db_int "$now_ms"));
    "
    actions_record_audit "$act_id" "" "" "$actor" "auto_mode" "$reason" "succeeded" "verified" "auto_containment=${val}"
    printf '%s\n' "$act_id"
}

actions_update_incident_status() {
    local incident_id="$1"
    local new_status="$2"
    local actor="${3:-operator}"
    local reason="${4:-Analyst status update}"
    local now_ms act_id
    now_ms=$(argus_now_ms)
    act_id=$(argus_gen_id "act")

    local exists
    exists=$(db_query_tsv "SELECT incident_id FROM incidents WHERE incident_id=$(db_hex "$incident_id");")
    [[ -n "$exists" ]] || return 2

    db_exec "
        UPDATE incidents SET analyst_status=$(db_hex "$new_status"), updated_utc_ms=$(db_int "$now_ms") WHERE incident_id=$(db_hex "$incident_id");
        INSERT INTO actions(action_id, incident_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
        VALUES ($(db_hex "$act_id"), $(db_hex "$incident_id"), 'incident_status', $(db_hex "$actor"), $(db_hex "$incident_id"), $(db_hex "$reason"), 'succeeded', 'verified', $(db_hex "analyst_status=${new_status}"), $(db_int "$now_ms"), $(db_int "$now_ms"));
    "
    actions_record_audit "$act_id" "$incident_id" "" "$actor" "incident_status" "$reason" "succeeded" "verified" "analyst_status=${new_status}"
    printf '%s\n' "$act_id"
}

# Enqueue a containment block or unblock request for the netlab worker.
# Args: op(block|unblock) incident_id actor reason [idempotency_key]
actions_request_containment() {
    local op="$1"
    local incident_id="$2"
    local actor="$3"
    local reason="$4"
    local idem_key="${5:-}"

    local row
    row=$(db_query_tsv "SELECT run_id, mode, coalesce(source_ip,''), containment_status FROM incidents WHERE incident_id=$(db_hex "$incident_id");")
    [[ -n "$row" ]] || { printf 'Incident not found\n' >&2; return 2; }

    local run_id mode source_ip cstatus
    IFS=$'\t' read -r run_id mode source_ip cstatus <<< "$row"

    if [[ -n "$idem_key" ]]; then
        local existing_act
        existing_act=$(db_query_tsv "SELECT action_id FROM actions WHERE idempotency_key=$(db_hex "$idem_key");")
        if [[ -n "$existing_act" ]]; then
            printf '%s\n' "$existing_act"
            return 0
        fi
    fi

    local now_ms act_id
    now_ms=$(argus_now_ms)
    act_id=$(argus_gen_id "act")

    # Reject replay or non-eligible source IP
    if [[ "$mode" == "replay" ]]; then
        db_exec "INSERT INTO actions(action_id, idempotency_key, run_id, incident_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
                 VALUES ($(db_hex "$act_id"), $(db_nullable_hex "$idem_key"), $(db_hex "$run_id"), $(db_hex "$incident_id"), $(db_hex "$op"), $(db_hex "$actor"), $(db_hex "${source_ip:-none}"), $(db_hex "$reason"), 'rejected', 'simulated', 'Replay incidents are simulated only', $(db_int "$now_ms"), $(db_int "$now_ms"));"
        actions_record_audit "$act_id" "$incident_id" "" "$actor" "$op" "$reason" "rejected" "simulated" "Replay incidents cannot trigger live containment"
        printf 'Replay incidents cannot trigger live containment\n' >&2
        return 3
    fi

    if [[ "$source_ip" != "192.0.2.20" ]]; then
        db_exec "INSERT INTO actions(action_id, idempotency_key, run_id, incident_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
                 VALUES ($(db_hex "$act_id"), $(db_nullable_hex "$idem_key"), $(db_hex "$run_id"), $(db_hex "$incident_id"), $(db_hex "$op"), $(db_hex "$actor"), $(db_hex "${source_ip:-none}"), $(db_hex "$reason"), 'rejected', 'failed', 'Protected or non-lab source IP rejected', $(db_int "$now_ms"), $(db_int "$now_ms"));"
        actions_record_audit "$act_id" "$incident_id" "" "$actor" "$op" "$reason" "rejected" "failed" "Only lab client 192.0.2.20 is eligible for containment"
        printf 'Only lab client 192.0.2.20 is eligible for containment\n' >&2
        return 3
    fi

    # Check if netlab worker is running
    local worker_pid
    if ! worker_pid=$(argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" 2>/dev/null); then
        db_exec "INSERT INTO actions(action_id, idempotency_key, run_id, incident_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
                 VALUES ($(db_hex "$act_id"), $(db_nullable_hex "$idem_key"), $(db_hex "$run_id"), $(db_hex "$incident_id"), $(db_hex "$op"), $(db_hex "$actor"), $(db_hex "$source_ip"), $(db_hex "$reason"), 'failed', 'failed', 'Netlab worker is unavailable', $(db_int "$now_ms"), $(db_int "$now_ms"));"
        actions_record_audit "$act_id" "$incident_id" "" "$actor" "$op" "$reason" "failed" "failed" "Netlab worker unavailable"
        printf 'Netlab worker unavailable\n' >&2
        return 4
    fi

    local act_type="$op"
    [[ "$actor" == "policy" && "$op" == "block" ]] && act_type="auto_block"

    db_exec "
        INSERT INTO actions(action_id, idempotency_key, run_id, incident_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms)
        VALUES ($(db_hex "$act_id"), $(db_nullable_hex "$idem_key"), $(db_hex "$run_id"), $(db_hex "$incident_id"), $(db_hex "$act_type"), $(db_hex "$actor"), $(db_hex "$source_ip"), $(db_hex "$reason"), 'pending', 'unverified', 'Queued for netlab worker', $(db_int "$now_ms"));
        UPDATE incidents SET containment_status='pending', updated_utc_ms=$(db_int "$now_ms") WHERE incident_id=$(db_hex "$incident_id");
    "
    actions_record_audit "$act_id" "$incident_id" "" "$actor" "$act_type" "$reason" "pending" "unverified" "Queued for netlab worker (${source_ip})"

    # Write narrow ID-based request to private queue
    local qdir="${ARGUS_HOME}/run/action_queue"
    mkdir -p -m 0700 "$qdir"
    printf '%s\t%s\t%s\t%s\n' "$act_id" "$op" "$incident_id" "$source_ip" > "${qdir}/${act_id}.req"
    chmod 0600 "${qdir}/${act_id}.req"

    printf '%s\n' "$act_id"
    return 0
}

actions_maybe_auto_block() {
    local incident_id="$1"
    local run_id="$2"
    local source_ip="$3"
    local risk="$4"
    local conf="$5"

    local cstatus
    cstatus=$(db_query_tsv "SELECT containment_status FROM incidents WHERE incident_id=$(db_hex "$incident_id");")
    if [[ "$cstatus" == "blocked" || "$cstatus" == "pending" ]]; then
        return 0
    fi
    local idem="auto:${incident_id}"
    actions_request_containment "block" "$incident_id" "policy" "Auto-block policy triggered (risk=${risk}, conf=${conf})" "$idem" >/dev/null 2>&1 || true
}
