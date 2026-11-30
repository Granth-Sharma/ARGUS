#!/usr/bin/env bash
# Console session management and Live Console Activity tracking for ARGUS.
# Kept strictly separate from sensor evidence (events table).

activity_format_actor() {
    local session_code="$1"
    local display_label="${2:-}"
    if [[ -n "$display_label" ]]; then
        printf '%s · %s\n' "$display_label" "$session_code"
    else
        printf '%s\n' "$session_code"
    fi
}

activity_record() {
    local session_id="${1:-}"
    local actor_display="${2:-System}"
    local origin_console="${3:-system}"
    local provenance="${4:-live}"
    local action_kind="${5:-action}"
    local command_text="${6:-}"
    local target="${7:-}"
    local outcome="${8:-Recorded}"
    local severity="${9:-info}"
    local severity_reason="${10:-}"
    local operation_id="${11:-}"
    local file_id="${12:-}"
    local resulting_hash="${13:-}"
    local incident_id="${14:-}"
    local run_id="${15:-}"

    [[ -f "$ARGUS_DB" ]] || return 0

    case "$origin_console" in lab|defender|sensor|system) ;; *) origin_console="system" ;; esac
    case "$provenance" in live|replay) ;; *) provenance="live" ;; esac
    case "$severity" in info|suspicious|dangerous) ;; *) severity="info" ;; esac

    actor_display=$(argus_strip_ctrl_and_redact "${actor_display:-System}" 80)
    command_text=$(argus_strip_ctrl_and_redact "${command_text:-}" 300)
    target=$(argus_strip_ctrl_and_redact "${target:-}" 120)
    outcome=$(argus_strip_ctrl_and_redact "${outcome:-Recorded}" 80)
    severity_reason=$(argus_strip_ctrl_and_redact "${severity_reason:-}" 240)

    local act_id now_ms
    act_id=$(argus_gen_id "actv")
    now_ms=$(argus_now_ms)

    db_exec "
        INSERT INTO console_activity(
            activity_id, created_utc_ms, session_id, actor_display, origin_console, provenance,
            action_kind, command_text, target, outcome, severity, severity_reason,
            operation_id, file_id, resulting_hash, incident_id, run_id
        ) VALUES (
            $(db_hex "$act_id"), $(db_int "$now_ms"), $(db_nullable_hex "$session_id"),
            $(db_hex "$actor_display"), $(db_hex "$origin_console"), $(db_hex "$provenance"),
            $(db_hex "$action_kind"), $(db_hex "$command_text"), $(db_nullable_hex "$target"),
            $(db_hex "$outcome"), $(db_hex "$severity"), $(db_hex "$severity_reason"),
            $(db_nullable_hex "$operation_id"), $(db_nullable_hex "$file_id"),
            $(db_nullable_hex "$resulting_hash"), $(db_nullable_hex "$incident_id"),
            $(db_nullable_hex "$run_id")
        );
    " >/dev/null 2>&1 || true
    printf '%s\n' "$act_id"
}

activity_register_session() {
    local console_type="$1"
    local display_label="${2:-}"

    case "$console_type" in lab|defender) ;; *) return 1 ;; esac
    display_label=$(argus_strip_ctrl_and_redact "$display_label" 32)

    local lockfile="${ARGUS_HOME}/run/sessions.lock"
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        return 1
    fi

    local prefix="Lab session"
    [[ "$console_type" == "defender" ]] && prefix="Defender session"

    local next_seq session_code session_id now_ms
    next_seq=$(db_query_tsv "SELECT coalesce(max(session_seq), 0) + 1 FROM console_sessions WHERE console_type=$(db_hex "$console_type");")
    [[ "$next_seq" =~ ^[0-9]+$ ]] || next_seq=1
    session_code=$(printf '%s %02d' "$prefix" "$next_seq")
    session_id=$(argus_gen_id "sess_${console_type}")
    now_ms=$(argus_now_ms)

    db_exec "
        INSERT INTO console_sessions(session_id, session_seq, console_type, display_label, session_code, created_utc_ms, last_seen_utc_ms)
        VALUES ($(db_hex "$session_id"), $(db_int "$next_seq"), $(db_hex "$console_type"), $(db_nullable_hex "$display_label"), $(db_hex "$session_code"), $(db_int "$now_ms"), $(db_int "$now_ms"));
    "

    flock -u "$fd" || true
    eval "exec ${fd}>&-"

    local actor_display
    actor_display=$(activity_format_actor "$session_code" "$display_label")
    activity_record "$session_id" "$actor_display" "$console_type" "live" "session_unlock" \
        "Unlocked ${console_type} console" "$session_code" "Unlocked" "info" \
        "Issued server session identifier ${session_code}" >/dev/null

    printf '%s\t%s\t%s\t%s\n' "$session_id" "$session_code" "$display_label" "$actor_display"
}

activity_update_session_label() {
    local session_id="$1"
    local display_label="${2:-}"
    argus_is_valid_id "$session_id" || return 2

    local row
    row=$(db_query_tsv "SELECT console_type, session_code FROM console_sessions WHERE session_id=$(db_hex "$session_id") LIMIT 1;")
    [[ -n "$row" ]] || return 2

    local console_type session_code
    IFS=$'\t' read -r console_type session_code <<< "$row"
    display_label=$(argus_strip_ctrl_and_redact "$display_label" 32)
    local now_ms
    now_ms=$(argus_now_ms)

    db_exec "
        UPDATE console_sessions
        SET display_label=$(db_nullable_hex "$display_label"), last_seen_utc_ms=$(db_int "$now_ms")
        WHERE session_id=$(db_hex "$session_id");
    "
    local actor_display
    actor_display=$(activity_format_actor "$session_code" "$display_label")
    activity_record "$session_id" "$actor_display" "$console_type" "live" "session_label" \
        "Updated session label" "$session_code" "Updated" "info" \
        "Session display label updated" >/dev/null

    printf '%s\t%s\t%s\t%s\n' "$session_id" "$session_code" "$display_label" "$actor_display"
}

# Resolve session_id -> "<actor_display>\t<console_type>\t<valid_session_id>"
activity_resolve_session() {
    local session_id="${1:-}"
    local default_console="${2:-lab}"
    local default_actor="Lab API client"
    [[ "$default_console" == "defender" ]] && default_actor="Defender API client"

    if [[ -n "$session_id" ]] && argus_is_valid_id "$session_id" 2>/dev/null; then
        local row
        row=$(db_query_tsv "SELECT console_type, session_code, coalesce(display_label, '') FROM console_sessions WHERE session_id=$(db_hex "$session_id") LIMIT 1;")
        if [[ -n "$row" ]]; then
            local ctype scode dlbl actor now_ms
            IFS=$'\t' read -r ctype scode dlbl <<< "$row"
            now_ms=$(argus_now_ms)
            db_exec "UPDATE console_sessions SET last_seen_utc_ms=$(db_int "$now_ms") WHERE session_id=$(db_hex "$session_id");" >/dev/null 2>&1 || true
            actor=$(activity_format_actor "$scode" "$dlbl")
            printf '%s\t%s\t%s\n' "$actor" "$ctype" "$session_id"
            return 0
        fi
    fi
    printf '%s\t%s\t\n' "$default_actor" "$default_console"
}

# Link a watcher-observed file divergence to a matching Lab save by (file_id, resulting_hash) ONLY.
# External terminal edits or mismatched hashes remain explicitly unattributed ("External change · actor unknown").
activity_link_watcher_divergence() {
    local file_id="$1"
    local new_state="$2"
    local new_hash="$3"
    local incident_id="$4"
    local run_id="$5"
    local obs_ms="$6"

    local linked_row=""
    if [[ "$new_state" == "modified" && -n "$new_hash" && "$new_hash" != "SYMLINK_REJECTED" && "$new_hash" != "INVALID_FILE_TYPE" ]]; then
        local min_ms=$((obs_ms - 60000))
        (( min_ms < 0 )) && min_ms=0
        linked_row=$(db_query_tsv "
            SELECT ca.operation_id, coalesce(ca.session_id, ''), ca.actor_display
            FROM console_activity ca
            WHERE ca.action_kind='file_save'
              AND ca.file_id=$(db_hex "$file_id")
              AND ca.resulting_hash=$(db_hex "$new_hash")
              AND ca.created_utc_ms >= $(db_int "$min_ms")
              AND ca.operation_id IS NOT NULL
              AND NOT EXISTS (
                  SELECT 1 FROM console_activity d
                  WHERE d.operation_id = ca.operation_id
                    AND d.action_kind = 'file_divergence'
              )
            ORDER BY ca.activity_seq DESC
            LIMIT 1;
        ")
    fi

    if [[ -n "$linked_row" ]]; then
        local op_id sess_id sess_actor
        IFS=$'\t' read -r op_id sess_id sess_actor <<< "$linked_row"
        activity_record "$sess_id" "$sess_actor" "sensor" "live" "file_divergence" \
            "Watcher observed ${new_state} on ${file_id}" "$file_id" "Divergence detected" "dangerous" \
            "Confirmed protected-file divergence from baseline (linked to ${op_id} via SHA-256)" \
            "$op_id" "$file_id" "$new_hash" "$incident_id" "$run_id" >/dev/null
    else
        activity_record "" "External change · actor unknown" "sensor" "live" "file_divergence" \
            "Watcher observed ${new_state} on ${file_id}" "$file_id" "Divergence detected" "dangerous" \
            "Confirmed protected-file divergence from baseline (external or unattributed disk change)" \
            "" "$file_id" "$new_hash" "$incident_id" "$run_id" >/dev/null
    fi
}
