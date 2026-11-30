#!/usr/bin/env bash
# Event normalization, sanitization, redaction, and deduplicated persistence.

# Normalize and insert one event into SQLite.
# Args: run_id mode provenance event_utc_ms sensor host event_type source_ip username file_id source_key raw_evidence
# Outputs: event_id if inserted, empty string if deduplicated.
normalize_and_insert_event() {
    local run_id="$1"
    local mode="$2"
    local provenance="$3"
    local event_utc_ms="$4"
    local sensor="$5"
    local host="$6"
    local event_type="$7"
    local source_ip="$8"
    local username="$9"
    local file_id="${10}"
    local source_key="${11}"
    local raw_evidence="${12}"

    local ingest_utc_ms
    ingest_utc_ms=$(argus_now_ms)

    # Validate source_ip; unknown/invalid becomes NULL
    if [[ -n "$source_ip" && "$source_ip" != "__NULL__" ]]; then
        if ! argus_is_valid_ipv4 "$source_ip"; then
            source_ip=""
        fi
    else
        source_ip=""
    fi

    # Sanitize username & host
    if [[ -n "$username" && "$username" != "__NULL__" ]]; then
        username=$(argus_strip_ctrl_and_redact "$username" 64)
        # Reject whitespace in username
        username="${username%% *}"
    else
        username=""
    fi

    host=$(argus_strip_ctrl_and_redact "${host:-localhost}" 64)
    [[ -z "$host" ]] && host="localhost"

    if [[ -n "$file_id" && "$file_id" != "__NULL__" ]]; then
        if ! state_resolve_file_id "$file_id" >/dev/null 2>&1; then
            file_id=""
        fi
    else
        file_id=""
    fi

    local excerpt
    excerpt=$(argus_strip_ctrl_and_redact "$raw_evidence" 400)
    local event_id
    event_id=$(argus_gen_id "evt")

    local inserted
    inserted=$(db_query_tsv "
        INSERT OR IGNORE INTO events(
            event_id, run_id, mode, provenance, event_utc_ms, ingest_utc_ms,
            sensor, host, event_type, source_ip, username, file_id, source_key, evidence_excerpt
        ) VALUES (
            $(db_hex "$event_id"),
            $(db_hex "$run_id"),
            $(db_hex "$mode"),
            $(db_hex "$provenance"),
            $(db_int "$event_utc_ms"),
            $(db_int "$ingest_utc_ms"),
            $(db_hex "$sensor"),
            $(db_hex "$host"),
            $(db_hex "$event_type"),
            $(db_nullable_hex "$source_ip"),
            $(db_nullable_hex "$username"),
            $(db_nullable_hex "$file_id"),
            $(db_hex "$source_key"),
            $(db_hex "$excerpt")
        );
        SELECT changes();
    ")

    if [[ "$inserted" == "1" ]]; then
        printf '%s\n' "$event_id"
    fi
}
