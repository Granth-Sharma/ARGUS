#!/usr/bin/env bash
# HTTP/CGI API handler for ARGUS.

api_json_array_or_empty() {
    local sql="$1"
    local out
    out=$(db_query_json "$sql")
    if [[ -z "$out" ]]; then
        printf '[]'
    else
        printf '%s' "$out"
    fi
}

api_respond() {
    local status_code="$1"
    local status_text="$2"
    local req_id="$3"
    local body_json="$4"
    printf 'Status: %s %s\r\n' "$status_code" "$status_text"
    printf 'Content-Type: application/json; charset=utf-8\r\n'
    printf 'Cache-Control: no-store\r\n'
    printf 'X-Content-Type-Options: nosniff\r\n'
    printf '\r\n'
    printf '%s\n' "$body_json"
}

api_error() {
    local status_code="$1"
    local status_text="$2"
    local req_id="$3"
    local msg="$4"
    api_respond "$status_code" "$status_text" "$req_id" \
        "{\"error\":$(json_escape "$msg"),\"request_id\":$(json_escape "$req_id")}"
}

api_ok() {
    local req_id="$1"
    local data_json="$2"
    api_respond 200 "OK" "$req_id" \
        "{\"data\":${data_json},\"request_id\":$(json_escape "$req_id")}"
}

api_query_param() {
    local qs="${1:-}"
    local key="${2:-}"
    local IFS='&'
    local pair k v
    for pair in $qs; do
        k="${pair%%=*}"
        v="${pair#*=}"
        [[ "$pair" == *=* ]] || v=""
        if [[ "$k" == "$key" ]]; then
            # Simple URL decode for safe chars (%20, %3A, etc.)
            v="${v//+/ }"
            printf '%b' "${v//%/\\x}"
            return 0
        fi
    done
}

api_parse_limit_offset() {
    local qs="$1"
    local lim off
    lim=$(api_query_param "$qs" "limit")
    off=$(api_query_param "$qs" "offset")
    [[ "$lim" =~ ^[0-9]+$ ]] || lim=50
    (( lim < 1 )) && lim=1
    (( lim > 100 )) && lim=100
    [[ "$off" =~ ^[0-9]+$ ]] || off=0
    printf '%s\t%s\n' "$lim" "$off"
}

api_handle_request() {
    local req_id
    req_id=$(argus_gen_id "req")

    local method="${REQUEST_METHOD:-GET}"
    local path="${PATH_INFO:-${SCRIPT_NAME:-/}}"
    # Strip /cgi-bin/api.cgi prefix if present
    path="${path#/cgi-bin/api.cgi}"
    path="${path#/api}"
    [[ -z "$path" ]] && path="/"
    local qs="${QUERY_STRING:-}"

    # 1. Validate Host header
    local host_hdr="${HTTP_HOST:-}"
    local expected_port="${ARGUS_CFG[web_bind_port]:-8080}"
    if [[ "$host_hdr" != "127.0.0.1:${expected_port}" && "$host_hdr" != "localhost:${expected_port}" ]]; then
        api_error 403 "Forbidden" "$req_id" "Invalid Host header"
        return 0
    fi

    # 2. Validate operator token (must be in X-Argus-Token header, never URL)
    if [[ "$qs" == *token=* ]]; then
        api_error 403 "Forbidden" "$req_id" "Tokens in URL are forbidden"
        return 0
    fi
    if [[ ! -f "$ARGUS_TOKEN_FILE" || -L "$ARGUS_TOKEN_FILE" ]]; then
        api_error 503 "Service Unavailable" "$req_id" "Operator token not initialized"
        return 0
    fi
    local expected_token provided_token
    expected_token=$(tr -d '\r\n' < "$ARGUS_TOKEN_FILE")
    provided_token="${HTTP_X_ARGUS_TOKEN:-}"
    if [[ -z "$provided_token" || "$provided_token" != "$expected_token" ]]; then
        api_error 401 "Unauthorized" "$req_id" "Missing or invalid operator token"
        return 0
    fi

    # 3. For POST mutations: enforce same-origin, JSON Content-Type, bounded body
    local body=""
    if [[ "$method" == "POST" ]]; then
        local origin="${HTTP_ORIGIN:-}"
        if [[ "$origin" != "http://127.0.0.1:${expected_port}" && "$origin" != "http://localhost:${expected_port}" ]]; then
            api_error 403 "Forbidden" "$req_id" "Cross-origin or missing Origin header rejected"
            return 0
        fi
        local ctype="${CONTENT_TYPE:-}"
        ctype="${ctype%%;*}"
        ctype="${ctype,,}"
        if [[ "$ctype" != "application/json" ]]; then
            api_error 400 "Bad Request" "$req_id" "Content-Type must be application/json"
            return 0
        fi
        local clen="${CONTENT_LENGTH:-0}"
        local max_clen=8192
        case "$path" in
            /files/add|/lab/preview|/lab/apply) max_clen=32768 ;;
        esac
        if [[ ! "$clen" =~ ^[0-9]+$ ]] || (( clen <= 0 || clen > max_clen )); then
            api_error 400 "Bad Request" "$req_id" "Invalid or oversized request body (max ${max_clen} bytes)"
            return 0
        fi
        IFS= read -r -n "$clen" body || true
        if ! json_is_valid "$body"; then
            api_error 400 "Bad Request" "$req_id" "Malformed JSON body"
            return 0
        fi
    elif [[ "$method" != "GET" ]]; then
        api_error 405 "Method Not Allowed" "$req_id" "Method not allowed"
        return 0
    fi

    # Resolve optional console session header
    local hdr_sess="${HTTP_X_ARGUS_SESSION:-}"
    local sess_actor="" sess_console="" valid_sess=""
    if [[ "$method" == "POST" && -z "$hdr_sess" ]]; then
        hdr_sess=$(json_get_str "$body" ".session_id")
    fi

    # 4. Route dispatch
    case "${method}:${path}" in
        GET:/health)
            local sensors_json auto_val netlab_avail="false" netlab_detail=""
            sensors_json=$(api_json_array_or_empty "SELECT sensor, status, detail, cursor_value, last_heartbeat_ms, last_event_ms FROM sensor_state ORDER BY sensor;")
            auto_val=$(db_query_tsv "SELECT coalesce((SELECT value FROM runtime_settings WHERE key='auto_containment'),'0');")
            netlab_detail=$(db_query_tsv "SELECT coalesce((SELECT detail FROM sensor_state WHERE sensor='netlab'),'Not started');")
            local f_arr="[" first_f=1 fname
            while IFS= read -r fname; do
                [[ -z "$fname" ]] && continue
                (( first_f == 0 )) && f_arr+=","
                f_arr+=$(json_escape "$fname")
                first_f=0
            done < <(replay_list_fixtures)
            f_arr+="]"
            if argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                netlab_avail="true"
            fi
            local now_ms
            now_ms=$(argus_now_ms)
            api_ok "$req_id" "{\"server_time_ms\":${now_ms},\"rule_version\":$(json_escape "${ARGUS_CFG[rule_version]}"),\"auto_containment\":$([[ "$auto_val" == "1" ]] && echo true || echo false),\"netlab_available\":${netlab_avail},\"netlab_detail\":$(json_escape "$netlab_detail"),\"sensors\":${sensors_json},\"fixtures\":${f_arr}}"
            ;;

        GET:/runs)
            local lim off
            read -r lim off < <(api_parse_limit_offset "$qs")
            local runs_json
            runs_json=$(api_json_array_or_empty "SELECT run_id, mode, label, fixture_name, started_utc_ms, ended_utc_ms, status, rule_version FROM runs ORDER BY started_utc_ms DESC, run_id DESC LIMIT ${lim} OFFSET ${off};")
            api_ok "$req_id" "$runs_json"
            ;;

        GET:/incidents)
            local lim off run_id sev status
            read -r lim off < <(api_parse_limit_offset "$qs")
            run_id=$(api_query_param "$qs" "run_id")
            sev=$(api_query_param "$qs" "severity")
            status=$(api_query_param "$qs" "status")

            local where="1=1"
            if [[ -n "$run_id" ]]; then
                argus_is_valid_id "$run_id" || { api_error 400 "Bad Request" "$req_id" "Invalid run_id"; return 0; }
                where+=" AND run_id=$(db_hex "$run_id")"
            fi
            if [[ -n "$sev" ]]; then
                case "$sev" in low|medium|high|critical) where+=" AND severity=$(db_hex "$sev")" ;; *) api_error 400 "Bad Request" "$req_id" "Invalid severity"; return 0 ;; esac
            fi
            if [[ -n "$status" ]]; then
                case "$status" in Open|Investigating|Closed) where+=" AND analyst_status=$(db_hex "$status")" ;; *) api_error 400 "Bad Request" "$req_id" "Invalid status"; return 0 ;; esac
            fi

            local inc_json
            inc_json=$(api_json_array_or_empty "
                SELECT incident_id, run_id, mode, category, host, source_ip, file_id,
                       title, summary, risk_score, confidence_score, severity,
                       analyst_status, containment_status, recovery_status, rule_version,
                       first_seen_ms, last_seen_ms, created_utc_ms, updated_utc_ms
                FROM incidents
                WHERE ${where}
                ORDER BY CASE analyst_status WHEN 'Open' THEN 1 WHEN 'Investigating' THEN 2 ELSE 3 END,
                         risk_score DESC, last_seen_ms DESC, incident_id DESC
                LIMIT ${lim} OFFSET ${off};
            ")
            api_ok "$req_id" "$inc_json"
            ;;

        GET:/incident)
            local inc_id
            inc_id=$(api_query_param "$qs" "id")
            argus_is_valid_id "$inc_id" || { api_error 400 "Bad Request" "$req_id" "Invalid incident id"; return 0; }
            local inc_row
            inc_row=$(api_json_array_or_empty "SELECT * FROM incidents WHERE incident_id=$(db_hex "$inc_id") LIMIT 1;")
            if [[ "$inc_row" == "[]" ]]; then
                api_error 404 "Not Found" "$req_id" "Incident not found"
                return 0
            fi
            local evts_json
            evts_json=$(api_json_array_or_empty "
                SELECT e.event_id, e.run_id, e.mode, e.provenance, e.event_utc_ms, e.ingest_utc_ms,
                       e.sensor, e.host, e.event_type, e.source_ip, e.username, e.file_id, e.evidence_excerpt
                FROM events e
                JOIN incident_events ie ON ie.event_id = e.event_id
                WHERE ie.incident_id=$(db_hex "$inc_id")
                ORDER BY e.event_utc_ms ASC, e.event_id ASC
                LIMIT 100;
            ")
            # Extract single object from inc_row array
            local inc_obj="${inc_row#[}"
            inc_obj="${inc_obj%]}"
            api_ok "$req_id" "{\"incident\":${inc_obj},\"events\":${evts_json}}"
            ;;

        GET:/events)
            local lim off run_id sensor etype user ip
            read -r lim off < <(api_parse_limit_offset "$qs")
            run_id=$(api_query_param "$qs" "run_id")
            sensor=$(api_query_param "$qs" "sensor")
            etype=$(api_query_param "$qs" "event_type")
            user=$(api_query_param "$qs" "username")
            ip=$(api_query_param "$qs" "source_ip")

            local where="1=1"
            if [[ -n "$run_id" ]]; then
                argus_is_valid_id "$run_id" || { api_error 400 "Bad Request" "$req_id" "Invalid run_id"; return 0; }
                where+=" AND e.run_id=$(db_hex "$run_id")"
            fi
            if [[ -n "$sensor" ]]; then
                argus_is_valid_id "$sensor" || { api_error 400 "Bad Request" "$req_id" "Invalid sensor"; return 0; }
                where+=" AND e.sensor=$(db_hex "$sensor")"
            fi
            if [[ -n "$etype" ]]; then
                argus_is_valid_id "$etype" || { api_error 400 "Bad Request" "$req_id" "Invalid event_type"; return 0; }
                where+=" AND e.event_type=$(db_hex "$etype")"
            fi
            if [[ -n "$user" ]]; then
                argus_is_valid_id "$user" || { api_error 400 "Bad Request" "$req_id" "Invalid username"; return 0; }
                where+=" AND e.username=$(db_hex "$user")"
            fi
            if [[ -n "$ip" ]]; then
                argus_is_valid_ipv4 "$ip" || { api_error 400 "Bad Request" "$req_id" "Invalid source_ip"; return 0; }
                where+=" AND e.source_ip=$(db_hex "$ip")"
            fi

            local evts_json
            evts_json=$(api_json_array_or_empty "
                SELECT e.event_id, e.run_id, e.mode, e.provenance, e.event_utc_ms, e.ingest_utc_ms,
                       e.sensor, e.host, e.event_type, e.source_ip, e.username, e.file_id, e.evidence_excerpt,
                       (SELECT ie.incident_id FROM incident_events ie WHERE ie.event_id=e.event_id LIMIT 1) AS incident_id
                FROM events e
                WHERE ${where}
                ORDER BY e.event_utc_ms DESC, e.event_id DESC
                LIMIT ${lim} OFFSET ${off};
            ")
            api_ok "$req_id" "$evts_json"
            ;;

        GET:/files)
            local f_arr="[" first_f=1 fid row_json desc fpath
            while IFS= read -r fid; do
                [[ -z "$fid" ]] && continue
                row_json=$(api_json_array_or_empty "SELECT file_id, basename, coalesce(nullif(display_name,''), basename) AS display_name, coalesce(description,'') AS description, coalesce(origin,'manifest') AS origin, added_utc_ms, baseline_hash, current_hash, state, last_checked_ms, last_changed_ms, last_verified_ms, last_verify_result, last_verify_hash, recovery_stage FROM monitored_files WHERE file_id=$(db_hex "$fid") LIMIT 1;")
                [[ "$row_json" == "[]" ]] && continue
                local obj="${row_json#[}"
                obj="${obj%]}"
                obj="${obj%\}}"
                desc=$(state_file_description "$fid")
                fpath="${ARGUS_HOME}/monitored/${fid}"
                obj+=",\"description\":$(json_escape "$desc"),\"path\":$(json_escape "$fpath")}"
                (( first_f == 0 )) && f_arr+=","
                f_arr+="$obj"
                first_f=0
            done < <(state_all_file_ids)
            f_arr+="]"
            api_ok "$req_id" "$f_arr"
            ;;

        GET:/files/preview)
            local fid
            fid=$(api_query_param "$qs" "file_id")
            state_resolve_file_id "$fid" >/dev/null 2>&1 || { api_error 400 "Bad Request" "$req_id" "Unknown or forbidden file_id"; return 0; }
            local f_row
            f_row=$(api_json_array_or_empty "SELECT file_id, basename, coalesce(nullif(display_name,''), basename) AS display_name, coalesce(description,'') AS description, coalesce(origin,'manifest') AS origin, added_utc_ms, baseline_hash, current_hash, state, last_checked_ms, last_changed_ms, last_verified_ms, last_verify_result, last_verify_hash, diff_excerpt, recovery_stage FROM monitored_files WHERE file_id=$(db_hex "$fid") LIMIT 1;")
            if [[ "$f_row" == "[]" ]]; then
                api_error 404 "Not Found" "$req_id" "File record not found"
                return 0
            fi
            local f_obj="${f_row#[}"
            f_obj="${f_obj%]}"
            f_obj="${f_obj%\}}"
            local desc fpath
            desc=$(state_file_description "$fid")
            fpath="${ARGUS_HOME}/monitored/${fid}"
            f_obj+=",\"description\":$(json_escape "$desc"),\"path\":$(json_escape "$fpath")}"
            api_ok "$req_id" "$f_obj"
            ;;

        POST:/files/add)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local fid dname desc confirm_base
            fid=$(json_get_str "$body" ".file_id")
            dname=$(json_get_str "$body" ".display_name")
            desc=$(json_get_str "$body" ".description")
            confirm_base=$(json_get_str "$body" ".confirm_baseline")
            if [[ "$confirm_base" != "true" && "$confirm_base" != "1" ]]; then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_add" \
                    "Import file ${fid:-unnamed}" "${fid:-unnamed}" "Rejected" "info" \
                    "Operator confirmation of trusted baseline is required" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "Explicit confirmation that starting contents are the trusted baseline is required"
                return 0
            fi
            local tmp_add="${ARGUS_HOME}/run/.add_upload.$$"
            rm -f "$tmp_add"
            json_write_str_to_file "$body" ".content" "$tmp_add"
            chmod 0600 "$tmp_add"
            local add_err="" add_rc=0 bhash=""
            bhash=$(files_register_imported_file "$fid" "$dname" "$desc" "$tmp_add" 2> "${tmp_add}.err") || add_rc=$?
            add_err=$(cat "${tmp_add}.err" 2>/dev/null || true)
            rm -f "$tmp_add" "${tmp_add}.err"
            if (( add_rc == 3 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_add" \
                    "Import file ${fid}" "$fid" "Rejected" "info" "${add_err:-Duplicate file name}" "" "$fid" >/dev/null
                actions_record_audit "" "" "$fid" "operator" "file_add" "Import monitored file ${fid}" "rejected" "failed" "${add_err:-Duplicate file name}"
                api_error 409 "Conflict" "$req_id" "${add_err:-Duplicate file name}"
                return 0
            elif (( add_rc == 2 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_add" \
                    "Import file ${fid:-unnamed}" "${fid:-unnamed}" "Rejected" "info" "${add_err:-Unsupported or invalid file}" "" "$fid" >/dev/null
                actions_record_audit "" "" "$fid" "operator" "file_add" "Import monitored file ${fid}" "rejected" "failed" "${add_err:-Unsupported or invalid file}"
                api_error 400 "Bad Request" "$req_id" "${add_err:-Unsupported or invalid file}"
                return 0
            elif (( add_rc != 0 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_add" \
                    "Import file ${fid}" "$fid" "Failed" "info" "${add_err:-Import failed}" "" "$fid" >/dev/null
                api_error 500 "Internal Server Error" "$req_id" "${add_err:-File import failed}"
                return 0
            fi
            local mpath="${ARGUS_HOME}/monitored/${fid}"
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_add" \
                "Imported file ${fid} (${dname})" "$fid" "Imported" "info" \
                "Imported text file copy and pinned starting SHA-256 baseline" "" "$fid" "$bhash" >/dev/null
            actions_record_audit "" "" "$fid" "operator" "file_add" "Imported file and pinned trusted baseline (${dname})" "succeeded" "verified" "path=${mpath} baseline=${bhash}"
            api_ok "$req_id" "{\"file_id\":$(json_escape "$fid"),\"display_name\":$(json_escape "$dname"),\"description\":$(json_escape "$desc"),\"path\":$(json_escape "$mpath"),\"baseline_hash\":$(json_escape "$bhash"),\"state\":\"ok\"}"
            ;;

        POST:/files/verify)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local fid
            fid=$(json_get_str "$body" ".file_id")
            state_resolve_file_id "$fid" >/dev/null 2>&1 || { api_error 400 "Bad Request" "$req_id" "Unknown or forbidden file_id"; return 0; }
            local vres="" vrc=0
            vres=$(files_verify_recovery "$fid" 2>/dev/null) || vrc=$?
            if (( vrc != 0 )); then
                api_error 500 "Internal Server Error" "$req_id" "Verification check failed"
                return 0
            fi
            local v_ms v_bhash v_ohash v_match v_code v_label v_cond
            IFS=$'\t' read -r v_ms v_bhash v_ohash v_match v_code v_label v_cond <<< "$vres"
            local mpath="${ARGUS_HOME}/monitored/${fid}"
            local sev="info"
            [[ "$v_match" != "1" ]] && sev="dangerous"
            local linked_inc
            linked_inc=$(db_query_tsv "SELECT incident_id FROM incidents WHERE category='file' AND file_id=$(db_hex "$fid") ORDER BY created_utc_ms DESC LIMIT 1;" 2>/dev/null || true)
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_verify" \
                "Verify Recovery on ${fid}" "$fid" "$v_label" "$sev" \
                "Fresh SHA-256 comparison against pinned baseline: ${v_label}" \
                "" "$fid" "$v_ohash" "$linked_inc" >/dev/null
            actions_record_audit "" "$linked_inc" "$fid" "operator" "file_verify" "Manual recovery verification check" "$([[ "$v_match" == "1" ]] && echo succeeded || echo failed)" "$([[ "$v_match" == "1" ]] && echo verified || echo failed)" "result=${v_code} observed=${v_ohash} baseline=${v_bhash}"
            api_ok "$req_id" "{\"file_id\":$(json_escape "$fid"),\"path\":$(json_escape "$mpath"),\"checked_utc_ms\":${v_ms},\"baseline_hash\":$(json_escape "$v_bhash"),\"observed_hash\":$(json_escape "$v_ohash"),\"matches\":$([[ "$v_match" == "1" ]] && echo true || echo false),\"result_code\":$(json_escape "$v_code"),\"result_label\":$(json_escape "$v_label"),\"condition\":$(json_escape "$v_cond")}"
            ;;

        POST:/sessions/register)
            local ctype_in dlbl s_out=""
            ctype_in=$(json_get_str "$body" ".console_type")
            dlbl=$(json_get_str "$body" ".display_label")
            case "$ctype_in" in lab|defender) ;; *) api_error 400 "Bad Request" "$req_id" "Invalid console_type"; return 0 ;; esac
            s_out=$(activity_register_session "$ctype_in" "$dlbl") || { api_error 500 "Internal Server Error" "$req_id" "Failed to register session"; return 0; }
            local s_id s_code s_lbl s_act
            IFS=$'\t' read -r s_id s_code s_lbl s_act <<< "$s_out"
            api_ok "$req_id" "{\"session_id\":$(json_escape "$s_id"),\"session_code\":$(json_escape "$s_code"),\"display_label\":$(json_escape "$s_lbl"),\"actor_display\":$(json_escape "$s_act"),\"console_type\":$(json_escape "$ctype_in")}"
            ;;

        POST:/sessions/label)
            local s_in dlbl s_out="" rc_lbl=0
            s_in=$(json_get_str "$body" ".session_id")
            [[ -z "$s_in" ]] && s_in="$hdr_sess"
            dlbl=$(json_get_str "$body" ".display_label")
            s_out=$(activity_update_session_label "$s_in" "$dlbl") || rc_lbl=$?
            if (( rc_lbl == 2 )); then
                api_error 404 "Not Found" "$req_id" "Session not found"
                return 0
            elif (( rc_lbl != 0 )); then
                api_error 500 "Internal Server Error" "$req_id" "Failed to update session label"
                return 0
            fi
            local s_id s_code s_lbl s_act
            IFS=$'\t' read -r s_id s_code s_lbl s_act <<< "$s_out"
            api_ok "$req_id" "{\"session_id\":$(json_escape "$s_id"),\"session_code\":$(json_escape "$s_code"),\"display_label\":$(json_escape "$s_lbl"),\"actor_display\":$(json_escape "$s_act")}"
            ;;

        GET:/activity)
            local after_seq lim sev actor_flt scope inc_flt
            after_seq=$(api_query_param "$qs" "after_seq")
            lim=$(api_query_param "$qs" "limit")
            sev=$(api_query_param "$qs" "severity")
            actor_flt=$(api_query_param "$qs" "actor")
            scope=$(api_query_param "$qs" "scope")
            inc_flt=$(api_query_param "$qs" "incident_id")

            [[ "$after_seq" =~ ^[0-9]+$ ]] || after_seq=0
            [[ "$lim" =~ ^[0-9]+$ ]] || lim=100
            (( lim < 1 )) && lim=1
            (( lim > 200 )) && lim=200

            local where="activity_seq > ${after_seq}"
            if [[ -n "$sev" ]]; then
                case "$sev" in info|suspicious|dangerous) where+=" AND severity=$(db_hex "$sev")" ;; *) api_error 400 "Bad Request" "$req_id" "Invalid severity"; return 0 ;; esac
            fi
            if [[ -n "$actor_flt" ]]; then
                actor_flt=$(argus_strip_ctrl_and_redact "$actor_flt" 80)
                where+=" AND lower(actor_display) LIKE '%' || lower($(db_hex "$actor_flt")) || '%'"
            fi
            if [[ "$scope" == "incident" ]]; then
                argus_is_valid_id "$inc_flt" || { api_error 400 "Bad Request" "$req_id" "Invalid incident_id"; return 0; }
                where+=" AND (incident_id=$(db_hex "$inc_flt") OR (operation_id IS NOT NULL AND operation_id IN (SELECT DISTINCT operation_id FROM console_activity WHERE incident_id=$(db_hex "$inc_flt") AND operation_id IS NOT NULL)))"
            fi

            local items_json latest_seq now_ms
            items_json=$(api_json_array_or_empty "
                SELECT activity_seq, activity_id, created_utc_ms, session_id, actor_display,
                       origin_console, provenance, action_kind, command_text, target,
                       outcome, severity, severity_reason, operation_id, file_id,
                       resulting_hash, incident_id, run_id
                FROM console_activity
                WHERE ${where}
                ORDER BY activity_seq ASC
                LIMIT ${lim};
            ")
            latest_seq=$(db_query_tsv "SELECT coalesce(max(activity_seq), 0) FROM console_activity;")
            [[ "$latest_seq" =~ ^[0-9]+$ ]] || latest_seq=0
            now_ms=$(argus_now_ms)
            api_ok "$req_id" "{\"latest_seq\":${latest_seq},\"server_time_ms\":${now_ms},\"items\":${items_json}}"
            ;;

        POST:/activity/client)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")
            local akind cmd_txt tgt outc reason
            akind=$(json_get_str "$body" ".action_kind")
            cmd_txt=$(json_get_str "$body" ".command_text")
            tgt=$(json_get_str "$body" ".target")
            outc=$(json_get_str "$body" ".outcome")
            reason=$(json_get_str "$body" ".severity_reason")
            case "$akind" in
                ui_help|ui_clear|exercise_select|edit_cancel) ;;
                *) api_error 400 "Bad Request" "$req_id" "Unsupported client activity action_kind"; return 0 ;;
            esac
            local act_id
            act_id=$(activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "$akind" \
                "${cmd_txt:-$akind}" "$tgt" "${outc:-Completed}" "info" "${reason:-Browser console command}")
            api_ok "$req_id" "{\"activity_id\":$(json_escape "$act_id")}"
            ;;

        GET:/lab/exercises)
            local ex_json
            ex_json=$(exercises_catalog_json)
            api_ok "$req_id" "$ex_json"
            ;;

        GET:/lab/files)
            local rec_flag
            rec_flag=$(api_query_param "$qs" "record")
            if [[ "$rec_flag" == "1" ]]; then
                IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "files_list" \
                    "files" "monitored" "Listed" "info" "Listed registered monitored files" >/dev/null
            fi
            local l_arr="[" first_l=1 fid desc dname fpath
            while IFS= read -r fid; do
                [[ -z "$fid" ]] && continue
                desc=$(state_file_description "$fid")
                dname=$(state_file_display_name "$fid")
                fpath="${ARGUS_HOME}/monitored/${fid}"
                (( first_l == 0 )) && l_arr+=","
                l_arr+="{\"file_id\":$(json_escape "$fid"),\"basename\":$(json_escape "$fid"),\"display_name\":$(json_escape "$dname"),\"description\":$(json_escape "$desc"),\"path\":$(json_escape "$fpath")}"
                first_l=0
            done < <(state_all_file_ids)
            l_arr+="]"
            api_ok "$req_id" "$l_arr"
            ;;

        GET:/lab/show)
            local fid rec_flag
            fid=$(api_query_param "$qs" "file_id")
            rec_flag=$(api_query_param "$qs" "record")
            state_resolve_file_id "$fid" >/dev/null 2>&1 || { api_error 400 "Bad Request" "$req_id" "Unknown or forbidden file_id"; return 0; }
            local mon_path="${ARGUS_HOME}/monitored/${fid}"
            state_validate_managed_path "$mon_path" 2>/dev/null || { api_error 404 "Not Found" "$req_id" "Managed file missing or invalid on disk"; return 0; }
            local cur_hash raw_content desc dname
            cur_hash=$(state_read_regular_file_fd "$mon_path" | sha256sum | awk '{print $1}')
            raw_content=$(state_read_regular_file_fd "$mon_path")
            desc=$(state_file_description "$fid")
            dname=$(state_file_display_name "$fid")
            if [[ "$rec_flag" == "1" ]]; then
                IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_show" \
                    "show ${fid}" "$fid" "Viewed" "info" "Viewed current contents of ${fid}" "" "$fid" "$cur_hash" >/dev/null
            fi
            api_ok "$req_id" "{\"file_id\":$(json_escape "$fid"),\"display_name\":$(json_escape "$dname"),\"path\":$(json_escape "$mon_path"),\"description\":$(json_escape "$desc"),\"sha256\":$(json_escape "$cur_hash"),\"content\":$(json_escape "$raw_content")}"
            ;;

        POST:/lab/preview|POST:/lab/apply)
            _api_handle_lab_mutation "$req_id" "$path" "$body" "$hdr_sess"
            ;;

        POST:/lab/exercise-replay)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")
            local ex_id
            ex_id=$(json_get_str "$body" ".exercise_id")
            local fname="" rlabel=""
            case "$ex_id" in
                ex-returning-ip|returning_ip_demo)
                    fname="returning_ip_demo"
                    rlabel="Exercise 5: Returning source IP (198.51.100.77)"
                    ex_id="ex-returning-ip"
                    ;;
                ex-fresh-ip|fresh_ip_demo)
                    fname="fresh_ip_demo"
                    rlabel="Exercise 6: Same behavior, fresh IP (203.0.113.77)"
                    ex_id="ex-fresh-ip"
                    ;;
                *)
                    api_error 400 "Bad Request" "$req_id" "Unknown replay exercise_id"
                    return 0
                    ;;
            esac
            local now_ms clean_scope run_id inc_json
            now_ms=$(argus_now_ms)
            clean_scope="ex_rep_${ex_id}_${now_ms}_$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
            run_id=$(replay_run_fixture "$fname" "replay" "$rlabel" "replay" "$now_ms" "$clean_scope")
            inc_json=$(api_json_array_or_empty "SELECT incident_id, title, risk_score, confidence_score, severity, source_ip FROM incidents WHERE run_id=$(db_hex "$run_id") ORDER BY last_seen_ms ASC;")
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "replay" "exercise_replay" \
                "exercise ${ex_id} (${fname})" "$fname" "Completed" "info" \
                "Executed replay exercise in clean history scope (${clean_scope})" \
                "" "" "" "" "$run_id" >/dev/null
            api_ok "$req_id" "{\"exercise_id\":$(json_escape "$ex_id"),\"run_id\":$(json_escape "$run_id"),\"fixture_name\":$(json_escape "$fname"),\"history_scope\":$(json_escape "$clean_scope"),\"incidents\":${inc_json}}"
            ;;

        POST:/lab/probe)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")
            if ! argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                local nl_detail
                nl_detail=$(db_query_tsv "SELECT detail FROM sensor_state WHERE sensor='netlab' LIMIT 1;")
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "decoy_probe" \
                    "probe" "192.0.2.10:2222" "Unavailable" "info" \
                    "Isolated network lab is unavailable: ${nl_detail:-netlab worker not running}" >/dev/null
                api_error 503 "Service Unavailable" "$req_id" "SSH decoy lab is unavailable: ${nl_detail:-netlab worker not running}"
                return 0
            fi
            local qdir="${ARGUS_HOME}/run/action_queue"
            mkdir -p -m 0700 "$qdir"
            rm -f "${qdir}/probe.res"
            touch "${qdir}/probe.req"
            local pi=0 p_res=""
            while (( pi < 20 )); do
                if [[ -f "${qdir}/probe.res" ]]; then
                    p_res=$(cat "${qdir}/probe.res")
                    rm -f "${qdir}/probe.res"
                    break
                fi
                sleep 0.2
                pi=$((pi + 1))
            done
            if [[ -z "$p_res" ]]; then
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "decoy_probe" \
                    "probe" "192.0.2.10:2222" "Timed out" "info" "SSH decoy probe timed out" >/dev/null
                api_error 504 "Gateway Timeout" "$req_id" "SSH decoy probe timed out"
                return 0
            fi
            local p_rc="${p_res%%$'\t'*}"
            local p_banner="${p_res#*$'\t'}"
            activity_record "$valid_sess" "$sess_actor" "lab" "live" "decoy_probe" \
                "probe" "192.0.2.10:2222" "Probed (rc=${p_rc})" "suspicious" \
                "Submitted benign TCP probe to SSH decoy listener (192.0.2.10:2222)" >/dev/null
            api_ok "$req_id" "{\"rc\":$(json_escape "$p_rc"),\"banner\":$(json_escape "$p_banner")}"
            ;;

        GET:/audit)
            local lim off
            read -r lim off < <(api_parse_limit_offset "$qs")
            local aud_json
            aud_json=$(api_json_array_or_empty "SELECT audit_id, action_id, incident_id, file_id, actor, event_type, reason, outcome, verification, detail, created_utc_ms FROM audit_log ORDER BY created_utc_ms DESC, audit_id DESC LIMIT ${lim} OFFSET ${off};")
            api_ok "$req_id" "$aud_json"
            ;;

        GET:/action)
            local aid
            aid=$(api_query_param "$qs" "id")
            argus_is_valid_id "$aid" || { api_error 400 "Bad Request" "$req_id" "Invalid action id"; return 0; }
            local a_row
            a_row=$(api_json_array_or_empty "SELECT * FROM actions WHERE action_id=$(db_hex "$aid") LIMIT 1;")
            if [[ "$a_row" == "[]" ]]; then
                api_error 404 "Not Found" "$req_id" "Action not found"
                return 0
            fi
            local a_obj="${a_row#[}"
            a_obj="${a_obj%]}"
            api_ok "$req_id" "$a_obj"
            ;;

        POST:/incidents/status)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local inc_id new_st
            inc_id=$(json_get_str "$body" ".incident_id")
            new_st=$(json_get_str "$body" ".analyst_status")
            argus_is_valid_id "$inc_id" || { api_error 400 "Bad Request" "$req_id" "Invalid incident_id"; return 0; }
            case "$new_st" in Open|Investigating|Closed) ;; *) api_error 400 "Bad Request" "$req_id" "Invalid analyst_status"; return 0 ;; esac
            local aid rc=0
            aid=$(actions_update_incident_status "$inc_id" "$new_st" "operator" "Operator updated status to ${new_st}") || rc=$?
            if (( rc == 2 )); then
                api_error 404 "Not Found" "$req_id" "Incident not found"
                return 0
            fi
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "incident_status" \
                "Set status=${new_st}" "$inc_id" "Updated" "info" "Analyst updated incident status to ${new_st}" \
                "" "" "" "$inc_id" >/dev/null
            api_ok "$req_id" "{\"action_id\":$(json_escape "$aid"),\"incident_id\":$(json_escape "$inc_id"),\"analyst_status\":$(json_escape "$new_st")}"
            ;;

        POST:/replay)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local fname
            fname=$(json_get_str "$body" ".fixture_name")
            if ! replay_resolve_fixture "$fname" >/dev/null 2>&1; then
                api_error 400 "Bad Request" "$req_id" "Unknown or invalid fixture_name"
                return 0
            fi
            local run_id
            run_id=$(replay_run_fixture "$fname")
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "replay" "replay_run" \
                "replay ${fname}" "$fname" "Completed" "info" "Executed replay fixture ${fname}" \
                "" "" "" "" "$run_id" >/dev/null
            api_ok "$req_id" "{\"run_id\":$(json_escape "$run_id"),\"fixture_name\":$(json_escape "$fname")}"
            ;;

        POST:/auto-mode)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local en
            en=$(json_get_str "$body" ".enabled")
            case "$en" in true|false|1|0) ;; *) api_error 400 "Bad Request" "$req_id" "enabled must be boolean"; return 0 ;; esac
            local aid
            aid=$(actions_set_auto_mode "$en" "operator" "Dashboard auto-containment toggle")
            local auto_lbl="OFF"
            [[ "$en" == "true" || "$en" == "1" ]] && auto_lbl="ON"
            activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "auto_mode" \
                "Auto Block ${auto_lbl}" "auto_containment" "Updated" "info" "Toggled automatic containment to ${auto_lbl}" >/dev/null
            api_ok "$req_id" "{\"action_id\":$(json_escape "$aid"),\"auto_containment\":$([[ "$en" == "true" || "$en" == "1" ]] && echo true || echo false)}"
            ;;

        POST:/containment/block|POST:/containment/unblock)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local op="block"
            [[ "$path" == "/containment/unblock" ]] && op="unblock"
            local inc_id reason confirm
            inc_id=$(json_get_str "$body" ".incident_id")
            reason=$(json_get_str "$body" ".reason")
            confirm=$(json_get_str "$body" ".confirm")
            argus_is_valid_id "$inc_id" || { api_error 400 "Bad Request" "$req_id" "Invalid incident_id"; return 0; }
            [[ "$confirm" == "true" || "$confirm" == "1" ]] || { api_error 400 "Bad Request" "$req_id" "Explicit confirmation required"; return 0; }
            reason=$(argus_strip_ctrl_and_redact "${reason:-Operator ${op} request}" 200)
            local aid rc=0
            aid=$(actions_request_containment "$op" "$inc_id" "operator" "$reason" 2>/dev/null) || rc=$?
            if (( rc == 2 )); then
                api_error 404 "Not Found" "$req_id" "Incident not found"
            elif (( rc == 3 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "containment_${op}" \
                    "containment ${op} ${inc_id}" "$inc_id" "Rejected" "info" "Incident not eligible for live containment" "" "" "" "$inc_id" >/dev/null
                api_error 409 "Conflict" "$req_id" "Incident not eligible for live containment"
            elif (( rc == 4 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "containment_${op}" \
                    "containment ${op} ${inc_id}" "$inc_id" "Unavailable" "info" "Netlab containment worker is unavailable" "" "" "" "$inc_id" >/dev/null
                api_error 503 "Service Unavailable" "$req_id" "Netlab containment worker is unavailable"
            else
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "containment_${op}" \
                    "containment ${op} ${inc_id}" "$inc_id" "Pending" "info" "$reason" "" "" "" "$inc_id" >/dev/null
                api_ok "$req_id" "{\"action_id\":$(json_escape "$aid"),\"status\":\"pending\"}"
            fi
            ;;

        POST:/files/restore)
            IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "defender")
            local fid exp_cur exp_base confirm reason
            fid=$(json_get_str "$body" ".file_id")
            exp_cur=$(json_get_str "$body" ".expected_current_hash")
            exp_base=$(json_get_str "$body" ".expected_baseline_hash")
            confirm=$(json_get_str "$body" ".confirm")
            reason=$(json_get_str "$body" ".reason")
            state_resolve_file_id "$fid" >/dev/null 2>&1 || { api_error 400 "Bad Request" "$req_id" "Invalid file_id"; return 0; }
            [[ "$confirm" == "true" || "$confirm" == "1" ]] || { api_error 400 "Bad Request" "$req_id" "Explicit confirmation required"; return 0; }
            reason=$(argus_strip_ctrl_and_redact "${reason:-Operator approved baseline restore}" 200)
            local linked_inc
            linked_inc=$(db_query_tsv "SELECT incident_id FROM incidents WHERE category='file' AND file_id=$(db_hex "$fid") ORDER BY created_utc_ms DESC LIMIT 1;" 2>/dev/null || true)
            local aid rc=0
            aid=$(files_approve_restore "$fid" "$exp_cur" "$exp_base" "operator" "$reason" 2>/dev/null) || rc=$?
            if (( rc == 3 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_restore" \
                    "restore ${fid}" "$fid" "Rejected" "info" "Stale preview or baseline mismatch" "" "$fid" "" "$linked_inc" >/dev/null
                api_error 409 "Conflict" "$req_id" "Stale preview or baseline mismatch; refresh preview and retry"
            elif (( rc != 0 )); then
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_restore" \
                    "restore ${fid}" "$fid" "Failed" "info" "Restoration failed" "" "$fid" "" "$linked_inc" >/dev/null
                api_error 500 "Internal Server Error" "$req_id" "Restoration failed"
            else
                activity_record "$valid_sess" "$sess_actor" "$sess_console" "live" "file_restore" \
                    "Approved restore on ${fid}" "$fid" "Restored & verified" "info" "Baseline restoration completed and post-restore SHA-256 verified" "" "$fid" "$exp_base" "$linked_inc" >/dev/null
                api_ok "$req_id" "{\"action_id\":$(json_escape "$aid"),\"status\":\"succeeded\",\"verification\":\"verified\"}"
            fi
            ;;

        *)
            api_error 404 "Not Found" "$req_id" "Unknown API route"
            ;;
    esac
}

_api_handle_lab_mutation() {
    local req_id="$1"
    local path="$2"
    local body="$3"
    local hdr_sess="${4:-}"

    local sess_actor sess_console valid_sess
    IFS=$'\t' read -r sess_actor sess_console valid_sess < <(activity_resolve_session "$hdr_sess" "lab")

    local fid op group member skey sval exp_hash op_id cmd_label
    fid=$(json_get_str "$body" ".file_id")
    op=$(json_get_str "$body" ".operation")
    group=$(json_get_str "$body" ".group")
    member=$(json_get_str "$body" ".member")
    skey=$(json_get_str "$body" ".setting_key")
    sval=$(json_get_str "$body" ".setting_val")
    exp_hash=$(json_get_str "$body" ".expected_hash")
    op_id=$(json_get_str "$body" ".operation_id")
    cmd_label=$(json_get_str "$body" ".command_label")
    [[ -n "$op_id" ]] && argus_is_valid_id "$op_id" || op_id=$(argus_gen_id "op")
    [[ -z "$cmd_label" ]] && cmd_label="edit ${fid} (${op})"

    state_resolve_file_id "$fid" >/dev/null 2>&1 || {
        activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit" \
            "$cmd_label" "${fid:-unknown}" "Rejected" "info" "Unknown or forbidden file_id" >/dev/null
        api_error 400 "Bad Request" "$req_id" "Unknown or forbidden file_id"
        return 0
    }
    local mon_path="${ARGUS_HOME}/monitored/${fid}"
    state_validate_managed_path "$mon_path" 2>/dev/null || {
        activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit" \
            "$cmd_label" "$fid" "Rejected" "info" "Managed file missing or invalid on disk" "" "$fid" >/dev/null
        api_error 404 "Not Found" "$req_id" "Managed file missing or invalid on disk"
        return 0
    }

    local src_tmp="${ARGUS_HOME}/run/.lab_src.$$"
    local dst_tmp="${ARGUS_HOME}/run/.lab_dst.$$"
    rm -f "$src_tmp" "$dst_tmp"

    if ! state_read_regular_file_fd "$mon_path" > "$src_tmp"; then
        rm -f "$src_tmp" "$dst_tmp"
        api_error 500 "Internal Server Error" "$req_id" "Failed to read managed file"
        return 0
    fi

    local base_hash
    base_hash=$(sha256sum "$src_tmp" | awk '{print $1}')

    if [[ "$path" == "/lab/apply" ]]; then
        if [[ -z "$exp_hash" || "$exp_hash" != "$base_hash" ]]; then
            rm -f "$src_tmp" "$dst_tmp"
            activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_save_rejected" \
                "$cmd_label" "$fid" "Rejected" "info" \
                "Stale preview rejected (file changed on disk since preview)" "$op_id" "$fid" "$base_hash" >/dev/null
            api_error 409 "Conflict" "$req_id" "File changed on disk since preview; review the updated diff before saving"
            return 0
        fi
    fi

    local cur_line="" prop_line=""
    case "$op" in
        group_add)
            [[ "$fid" == "demo-group" ]] || { rm -f "$src_tmp" "$dst_tmp"; api_error 400 "Bad Request" "$req_id" "group_add requires demo-group"; return 0; }
            [[ -z "$group" ]] && group="lab-reviewers"
            if [[ ! "$group" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]; then
                rm -f "$src_tmp" "$dst_tmp"
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit_rejected" "$cmd_label" "$fid" "Rejected" "info" "Invalid group name" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "Invalid group name (use 1-32 alphanumeric, _ or - characters)"
                return 0
            fi
            if [[ ! "$member" =~ ^[a-zA-Z0-9._-]{1,32}$ ]]; then
                rm -f "$src_tmp" "$dst_tmp"
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit_rejected" "$cmd_label" "$fid" "Rejected" "info" "Invalid member username" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "Invalid member username (use 1-32 alphanumeric, ., _ or - characters)"
                return 0
            fi
            cur_line=$(awk -F: -v g="$group" '$1 == g { print $0; exit }' "$src_tmp")
            if [[ -z "$cur_line" ]]; then
                rm -f "$src_tmp" "$dst_tmp"
                api_error 404 "Not Found" "$req_id" "Group '${group}' not found in demo-group"
                return 0
            fi
            awk -F: -v OFS=: -v g="$group" -v m="$member" '
                $1 == g && !done {
                    done = 1
                    if ($4 == "") {
                        $4 = m
                    } else {
                        n = split($4, arr, ",")
                        found = 0
                        for (i = 1; i <= n; i++) if (arr[i] == m) found = 1
                        if (!found) $4 = $4 "," m
                    }
                }
                { print }
            ' "$src_tmp" > "$dst_tmp"
            prop_line=$(awk -F: -v g="$group" '$1 == g { print $0; exit }' "$dst_tmp")
            ;;

        profile_set)
            [[ "$fid" == "demo-profile" ]] || { rm -f "$src_tmp" "$dst_tmp"; api_error 400 "Bad Request" "$req_id" "profile_set requires demo-profile"; return 0; }
            [[ -z "$skey" ]] && skey="LAB_BANNER"
            if [[ ! "$skey" =~ ^[A-Z0-9_]{1,40}$ ]]; then
                rm -f "$src_tmp" "$dst_tmp"
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit_rejected" "$cmd_label" "$fid" "Rejected" "info" "Invalid profile setting key" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "Invalid setting key (use 1-40 uppercase letters, digits, or _)"
                return 0
            fi
            if [[ ! "$sval" =~ ^[a-zA-Z0-9._\ -]{1,64}$ ]]; then
                rm -f "$src_tmp" "$dst_tmp"
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit_rejected" "$cmd_label" "$fid" "Rejected" "info" "Invalid profile setting value" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "Invalid setting value (use 1-64 safe characters without quotes)"
                return 0
            fi
            cur_line=$(awk -v k="$skey" 'index($0, k "=") == 1 { print $0; exit }' "$src_tmp")
            prop_line="${skey}=\"${sval}\""
            awk -v k="$skey" -v repl="$prop_line" '
                index($0, k "=") == 1 && !done { print repl; done = 1; next }
                { print }
                END { if (!done) print repl }
            ' "$src_tmp" > "$dst_tmp"
            ;;

        save_unchanged)
            cp -- "$src_tmp" "$dst_tmp"
            cur_line="[unchanged bytes]"
            prop_line="[unchanged bytes]"
            ;;

        text_replace)
            json_write_str_to_file "$body" ".new_content" "$dst_tmp"
            chmod 0600 "$dst_tmp"
            local val_err=""
            if ! val_err=$(files_validate_plain_text_file "$dst_tmp" "$ARGUS_MAX_TEXT_FILE_BYTES" 2>&1); then
                rm -f "$src_tmp" "$dst_tmp"
                activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_edit_rejected" "$cmd_label" "$fid" "Rejected" "info" "$val_err" "" "$fid" >/dev/null
                api_error 400 "Bad Request" "$req_id" "$val_err"
                return 0
            fi
            cur_line="[full-file edit]"
            prop_line="[preview unified diff]"
            ;;

        *)
            rm -f "$src_tmp" "$dst_tmp"
            api_error 400 "Bad Request" "$req_id" "Unknown lab operation"
            return 0
            ;;
    esac

    local new_hash unchanged="false"
    new_hash=$(sha256sum "$dst_tmp" | awk '{print $1}')
    [[ "$new_hash" == "$base_hash" ]] && unchanged="true"

    if [[ "$path" == "/lab/preview" ]]; then
        local diff_out
        diff_out=$(diff -u --label "current" --label "proposed" "$src_tmp" "$dst_tmp" 2>/dev/null || true)
        if (( ${#diff_out} > 4096 )); then
            diff_out="${diff_out:0:4090}..."
        fi
        rm -f "$src_tmp" "$dst_tmp"
        activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_preview" \
            "$cmd_label" "$fid" "Previewed" "info" "Opened diff preview before saving" "$op_id" "$fid" "$new_hash" >/dev/null
        api_ok "$req_id" "{\"file_id\":$(json_escape "$fid"),\"path\":$(json_escape "$mon_path"),\"base_hash\":$(json_escape "$base_hash"),\"current_line\":$(json_escape "$cur_line"),\"proposed_line\":$(json_escape "$prop_line"),\"diff_excerpt\":$(json_escape "$diff_out"),\"unchanged\":${unchanged},\"operation_id\":$(json_escape "$op_id")}"
        return 0
    fi

    # POST /lab/apply: atomic same-directory write; DO NOT emit any ARGUS detection/incident/audit
    local stage_path="${ARGUS_HOME}/monitored/.${fid}.lab.$$"
    rm -f "$stage_path"
    cp -- "$dst_tmp" "$stage_path"
    chmod 0600 "$stage_path"
    mv -T -f "$stage_path" "$mon_path"
    rm -f "$src_tmp" "$dst_tmp"

    local now_ms
    now_ms=$(argus_now_ms)
    if [[ "$unchanged" == "true" ]]; then
        activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_save_unchanged" \
            "$cmd_label" "$fid" "Saved unchanged" "info" \
            "Wrote identical bytes to managed file (no baseline divergence)" "$op_id" "$fid" "$new_hash" >/dev/null
    else
        activity_record "$valid_sess" "$sess_actor" "lab" "live" "file_save" \
            "$cmd_label" "$fid" "Saved" "info" \
            "Saved change to managed lab copy; awaiting independent watcher observation" "$op_id" "$fid" "$new_hash" >/dev/null
    fi
    api_ok "$req_id" "{\"file_id\":$(json_escape "$fid"),\"path\":$(json_escape "$mon_path"),\"saved_hash\":$(json_escape "$new_hash"),\"unchanged\":${unchanged},\"saved_utc_ms\":${now_ms},\"operation_id\":$(json_escape "$op_id")}"
}
