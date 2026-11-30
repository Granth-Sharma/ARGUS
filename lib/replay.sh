#!/usr/bin/env bash
# Deterministic replay engine for ARGUS.
# Reads allowlisted fixtures (<= 64 KiB) and runs them through normalize + correlate.

replay_list_fixtures() {
    local f
    for f in "${ARGUS_ROOT}/fixtures/"*.jsonl; do
        [[ -f "$f" ]] || continue
        basename "$f" .jsonl
    done
}

replay_resolve_fixture() {
    local name="$1"
    # Strip optional .jsonl suffix
    name="${name%.jsonl}"
    if ! argus_is_valid_basename "$name"; then
        return 1
    fi
    local path="${ARGUS_ROOT}/fixtures/${name}.jsonl"
    if [[ ! -f "$path" || -L "$path" ]]; then
        return 1
    fi
    local size
    size=$(stat -c '%s' "$path" 2>/dev/null) || return 1
    if (( size > 65536 )); then
        printf 'Replay error: fixture %s exceeds 64 KiB limit (%s bytes)\n' "$name" "$size" >&2
        return 1
    fi
    printf '%s\n' "$path"
}

replay_run_fixture() {
    local fixture_name="$1"
    local custom_mode="${2:-replay}"
    local custom_label="${3:-}"
    local custom_provenance="${4:-replay}"
    local base_ms="${5:-}"
    local history_scope="${6:-}"

    local fpath
    fpath=$(replay_resolve_fixture "$fixture_name") || {
        printf 'Replay error: unknown or invalid fixture "%s"\n' "$fixture_name" >&2
        return 1
    }

    local clean_name="${fixture_name%.jsonl}"
    [[ -z "$base_ms" ]] && base_ms=$(argus_now_ms)
    local run_id
    run_id=$(argus_gen_id "run_rep")
    if [[ "$custom_mode" == "exercise_manual" || "$custom_mode" == "exercise_auto" ]]; then
        run_id=$(argus_gen_id "run_ex")
    fi
    if [[ -z "$history_scope" ]]; then
        if [[ "$custom_mode" == "live" ]]; then
            history_scope="live"
        else
            history_scope="$run_id"
        fi
    fi

    local label="${custom_label:-Replay: ${clean_name}}"

    db_exec "INSERT INTO runs(run_id, mode, label, fixture_name, history_scope, started_utc_ms, status, rule_version)
             VALUES ($(db_hex "$run_id"), $(db_hex "$custom_mode"), $(db_hex "$label"), $(db_hex "$clean_name"), $(db_hex "$history_scope"), $(db_int "$base_ms"), 'active', $(db_hex "${ARGUS_CFG[rule_version]}"));"

    declare -A touched_sources=()
    local line_no=0 ingested=0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue

        if ! json_is_valid "$line"; then
            argus_log WARN "Skipping invalid JSON at ${clean_name}:${line_no}"
            continue
        fi

        local offset_ms sensor host event_type source_ip username file_id source_key raw_msg
        offset_ms=$(json_get_str "$line" ".offset_ms")
        sensor=$(json_get_str "$line" ".sensor")
        host=$(json_get_str "$line" ".host")
        event_type=$(json_get_str "$line" ".event_type")
        source_ip=$(json_get_str "$line" ".source_ip")
        username=$(json_get_str "$line" ".username")
        file_id=$(json_get_str "$line" ".file_id")
        source_key=$(json_get_str "$line" ".source_key")
        raw_msg=$(json_get_str "$line" ".message")

        [[ "$offset_ms" =~ ^-?[0-9]+$ ]] || offset_ms=0
        [[ -z "$sensor" ]] && sensor="journal"
        [[ -z "$host" ]] && host="kali-lab"
        [[ -z "$source_key" ]] && source_key="${clean_name}:${line_no}"

        local evt_ms=$((base_ms + offset_ms))
        local evt_id
        evt_id=$(normalize_and_insert_event "$run_id" "$custom_mode" "$custom_provenance" "$evt_ms" "$sensor" "$host" "$event_type" "$source_ip" "$username" "$file_id" "$source_key" "$raw_msg")

        if [[ -n "$evt_id" ]]; then
            ingested=$((ingested + 1))
            if [[ "$event_type" == "auth_failure" || "$event_type" == "auth_success" || "$event_type" == "decoy_connection" ]]; then
                if argus_is_valid_ipv4 "$source_ip"; then
                    touched_sources["${host}|${source_ip}"]=1
                fi
            elif [[ "$event_type" == "file_modified" || "$event_type" == "file_deleted" ]]; then
                if [[ -n "$file_id" ]]; then
                    correlate_file_divergence "$run_id" "$host" "$file_id" "$evt_id" "modified" "$evt_ms"
                fi
            fi
        fi
    done < "$fpath"

    local pair h ip
    for pair in "${!touched_sources[@]}"; do
        h="${pair%%|*}"
        ip="${pair#*|}"
        correlate_auth_source "$run_id" "$h" "$ip"
    done

    local end_ms
    end_ms=$(argus_now_ms)
    if [[ "$custom_mode" == "replay" ]]; then
        db_exec "UPDATE runs SET status='completed', ended_utc_ms=$(db_int "$end_ms") WHERE run_id=$(db_hex "$run_id");"
    fi

    # Record replay action in audit log
    local act_id aud_id actor_name="replay"
    [[ "$custom_mode" != "replay" ]] && actor_name="operator"
    act_id=$(argus_gen_id "act")
    aud_id=$(argus_gen_id "aud")
    db_exec "
        INSERT INTO actions(action_id, run_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms, completed_utc_ms)
        VALUES ($(db_hex "$act_id"), $(db_hex "$run_id"), 'replay', $(db_hex "$actor_name"), $(db_hex "$clean_name"), $(db_hex "Fixture ingestion: ${clean_name}"), 'succeeded', 'simulated', $(db_hex "Ingested ${ingested} events"), $(db_int "$base_ms"), $(db_int "$end_ms"));
        INSERT INTO audit_log(audit_id, action_id, actor, event_type, reason, outcome, verification, detail, created_utc_ms)
        VALUES ($(db_hex "$aud_id"), $(db_hex "$act_id"), $(db_hex "$actor_name"), 'replay', $(db_hex "Fixture ingestion: ${clean_name}"), 'succeeded', 'simulated', $(db_hex "run_id=${run_id} events=${ingested}"), $(db_int "$end_ms"));
    "

    printf '%s\n' "$run_id"
}
