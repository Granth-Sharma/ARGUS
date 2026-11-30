#!/usr/bin/env bash
# Behavioural correlation, configurable risk/confidence scoring, and incident lifecycle.

correlate_severity_from_risk() {
    local risk="$1"
    if (( risk >= ARGUS_CFG[sev_critical_min] )); then
        printf 'critical\n'
    elif (( risk >= ARGUS_CFG[sev_high_min] )); then
        printf 'high\n'
    elif (( risk >= ARGUS_CFG[sev_medium_min] )); then
        printf 'medium\n'
    else
        printf 'low\n'
    fi
}

correlate_sev_rank() {
    case "$1" in
        low) echo 1 ;;
        medium) echo 2 ;;
        high) echo 3 ;;
        critical) echo 4 ;;
        *) echo 0 ;;
    esac
}

correlate_emit_alert() {
    local incident_id="$1"
    local run_id="$2"
    local kind="$3"
    local severity="$4"
    local risk="$5"
    local conf="$6"
    local title="$7"
    local now_ms
    now_ms=$(argus_now_ms)
    local ts_iso
    ts_iso=$(argus_format_ts_ms "$now_ms")
    argus_alert_log "${ts_iso} [${kind}] incident=${incident_id} run=${run_id} severity=${severity} risk=${risk} conf=${conf} title=${title}"
}

# Recompute all auth/decoy episodes for a given (run_id, host, source_ip).
# Handles 120s inclusive windows, overlapping window merging, late arrivals, and scoring.
correlate_auth_source() {
    local run_id="$1"
    local host="$2"
    local source_ip="$3"

    [[ -n "$run_id" && -n "$host" && -n "$source_ip" ]] || return 0
    argus_is_valid_ipv4 "$source_ip" || return 0

    local run_mode history_scope
    IFS=$'\t' read -r run_mode history_scope < <(db_query_tsv "SELECT mode, coalesce(history_scope, '') FROM runs WHERE run_id=$(db_hex "$run_id");")
    [[ -n "$run_mode" ]] || return 0
    if [[ -z "$history_scope" ]]; then
        if [[ "$run_mode" == "live" ]]; then
            history_scope="live"
        else
            history_scope="$run_id"
        fi
    fi

    local window_ms="${ARGUS_CFG[auth_window_ms]}"
    local min_fails="${ARGUS_CFG[min_failures_threshold]}"
    local min_users="${ARGUS_CFG[min_distinct_users_threshold]}"
    local rule_ver="${ARGUS_CFG[rule_version]}"
    local rep_pts="${ARGUS_CFG[ip_reputation_points_per_incident]:-5}"
    local rep_max="${ARGUS_CFG[ip_reputation_max_bonus]:-15}"
    local rep_days="${ARGUS_CFG[ip_reputation_lookback_days]:-30}"

    # Fetch relevant events sorted deterministically by event_utc_ms, event_id
    local -a evt_ids=() evt_times=() evt_types=() evt_users=() evt_ingest=()
    local eid etime etype euser eingest
    while IFS=$'\t' read -r eid etime etype euser eingest; do
        [[ -z "$eid" ]] && continue
        evt_ids+=("$eid")
        evt_times+=("$etime")
        evt_types+=("$etype")
        evt_users+=("$euser")
        evt_ingest+=("$eingest")
    done < <(db_query_tsv "
        SELECT event_id, event_utc_ms, event_type, coalesce(username, ''), ingest_utc_ms
        FROM events
        WHERE run_id=$(db_hex "$run_id")
          AND host=$(db_hex "$host")
          AND source_ip=$(db_hex "$source_ip")
          AND event_type IN ('auth_failure', 'auth_success', 'decoy_connection')
        ORDER BY event_utc_ms ASC, event_id ASC;
    ")

    (( ${#evt_ids[@]} == 0 )) && return 0

    # Partition into 120s inclusive episodes
    local -a ep_starts=() ep_ends=() ep_indices=()
    local cur_start="" cur_end="" cur_list=""
    local idx
    for (( idx=0; idx<${#evt_ids[@]}; idx++ )); do
        local t="${evt_times[$idx]}"
        if [[ -z "$cur_start" ]]; then
            cur_start="$t"
            cur_end=$((t + window_ms))
            cur_list="$idx"
        elif (( t <= cur_end )); then
            cur_list="${cur_list},${idx}"
        else
            ep_starts+=("$cur_start")
            ep_ends+=("$cur_end")
            ep_indices+=("$cur_list")
            cur_start="$t"
            cur_end=$((t + window_ms))
            cur_list="$idx"
        fi
    done
    if [[ -n "$cur_start" ]]; then
        ep_starts+=("$cur_start")
        ep_ends+=("$cur_end")
        ep_indices+=("$cur_list")
    fi

    local now_ms
    now_ms=$(argus_now_ms)
    local ep_idx
    for (( ep_idx=0; ep_idx<${#ep_starts[@]}; ep_idx++ )); do
        local w_start="${ep_starts[$ep_idx]}"
        local w_end="${ep_ends[$ep_idx]}"
        local IFS=','
        local -a members=(${ep_indices[$ep_idx]})
        unset IFS

        local fail_count=0 has_decoy=0 has_success_after_fail=0
        local first_seen="$w_start" last_seen="$w_start"
        local max_ingest=0
        local fifth_fail_ms=""
        local any_fail_seen=0
        declare -A fail_users=()
        local -a member_event_ids=()

        local m
        for m in "${members[@]}"; do
            local mid="${evt_ids[$m]}"
            local mt="${evt_times[$m]}"
            local mtype="${evt_types[$m]}"
            local muser="${evt_users[$m]}"
            local ming="${evt_ingest[$m]}"
            member_event_ids+=("$mid")
            (( mt < first_seen )) && first_seen="$mt"
            (( mt > last_seen )) && last_seen="$mt"
            (( ming > max_ingest )) && max_ingest="$ming"

            if [[ "$mtype" == "auth_failure" ]]; then
                fail_count=$((fail_count + 1))
                any_fail_seen=1
                if [[ -n "$muser" ]]; then
                    fail_users["$muser"]=1
                fi
                if (( fail_count == min_fails )); then
                    fifth_fail_ms="$mt"
                fi
            elif [[ "$mtype" == "decoy_connection" ]]; then
                has_decoy=1
            elif [[ "$mtype" == "auth_success" ]]; then
                if (( any_fail_seen == 1 )); then
                    has_success_after_fail=1
                fi
            fi
        done

        local distinct_users="${#fail_users[@]}"
        # Check incident qualification
        local qualifies=0
        if (( fail_count >= min_fails )); then
            qualifies=1
        elif (( distinct_users >= min_users && has_decoy == 1 )); then
            qualifies=1
        fi
        (( qualifies == 0 )) && continue

        # Score calculation (each contribution counted once, clamped 0..100)
        local risk=0 conf=0
        local -a reasons=()
        local c_fail_r=0 c_fail_c=0 c_user_r=0 c_user_c=0 c_succ_r=0 c_succ_c=0 c_decoy_r=0 c_decoy_c=0

        if (( fail_count >= min_fails )); then
            c_fail_r="${ARGUS_CFG[weight_risk_five_failures]}"
            c_fail_c="${ARGUS_CFG[weight_conf_five_failures]}"
            risk=$((risk + c_fail_r))
            conf=$((conf + c_fail_c))
            reasons+=("${fail_count} authentication failures (+${c_fail_r} risk, +${c_fail_c} conf)")
        fi
        if (( distinct_users >= min_users )); then
            c_user_r="${ARGUS_CFG[weight_risk_three_users]}"
            c_user_c="${ARGUS_CFG[weight_conf_three_users]}"
            risk=$((risk + c_user_r))
            conf=$((conf + c_user_c))
            reasons+=("${distinct_users} distinct usernames targeted (+${c_user_r} risk, +${c_user_c} conf)")
        fi
        if (( has_success_after_fail == 1 && fail_count >= min_fails )); then
            c_succ_r="${ARGUS_CFG[weight_risk_success_after_fail]}"
            c_succ_c="${ARGUS_CFG[weight_conf_success_after_fail]}"
            risk=$((risk + c_succ_r))
            conf=$((conf + c_succ_c))
            reasons+=("Authentication success after qualifying failures (+${c_succ_r} risk, +${c_succ_c} conf)")
        fi
        if (( has_decoy == 1 )); then
            c_decoy_r="${ARGUS_CFG[weight_risk_decoy_contact]}"
            c_decoy_c="${ARGUS_CFG[weight_conf_decoy_contact]}"
            risk=$((risk + c_decoy_r))
            conf=$((conf + c_decoy_c))
            reasons+=("SSH decoy contact from same source (+${c_decoy_r} risk, +${c_decoy_c} conf)")
        fi

        (( risk > 100 )) && risk=100
        (( conf > 100 )) && conf=100

        local current_risk="$risk"
        local ep_key="auth:${host}:${source_ip}:${w_start}"

        # Check for existing incident matching this ep_key or overlapping window on same (run_id, host, source_ip)
        local existing_row
        existing_row=$(db_query_tsv "
            SELECT incident_id, severity, containment_status
            FROM incidents
            WHERE run_id=$(db_hex "$run_id")
              AND category='auth'
              AND host=$(db_hex "$host")
              AND source_ip=$(db_hex "$source_ip")
              AND (episode_key=$(db_hex "$ep_key") OR (window_start_ms <= $(db_int "$w_end") AND window_end_ms >= $(db_int "$w_start")))
            ORDER BY created_utc_ms ASC
            LIMIT 1;
        ")

        local incident_id="" prev_sev="" prev_contain="" is_existing=0
        if [[ -n "$existing_row" ]]; then
            IFS=$'\t' read -r incident_id prev_sev prev_contain <<< "$existing_row"
            is_existing=1
        else
            incident_id=$(argus_gen_id "inc")
        fi

        # Objective 4: Local IP reputation scoring (only for qualifying incidents with valid non-loopback IPv4)
        local prior_count=0 last_prior_ms=0 prior_incident_id="" ip_bonus=0
        local lookback_ms=$((rep_days * 86400000))
        local cutoff_ms=$((last_seen - lookback_ms))
        if (( cutoff_ms < 0 )); then
            cutoff_ms=0
        fi
        local rep_eligible=1
        if argus_is_loopback_ipv4 "$source_ip"; then
            rep_eligible=0
        fi

        if (( rep_eligible == 1 && rep_days > 0 )); then
            local p_iid p_ts
            while IFS=$'\t' read -r p_iid p_ts; do
                [[ -z "$p_iid" ]] && continue
                if (( prior_count == 0 )); then
                    prior_incident_id="$p_iid"
                    last_prior_ms="$p_ts"
                fi
                prior_count=$((prior_count + 1))
            done < <(db_query_tsv "
                SELECT h.incident_id, h.event_time_ms
                FROM ip_reputation_history h
                WHERE h.history_scope=$(db_hex "$history_scope")
                  AND h.source_ip=$(db_hex "$source_ip")
                  AND h.incident_id != $(db_hex "$incident_id")
                  AND h.event_time_ms >= $(db_int "$cutoff_ms")
                  AND (
                      h.event_time_ms < $(db_int "$last_seen")
                      OR (h.event_time_ms = $(db_int "$last_seen") AND h.incident_id < $(db_hex "$incident_id"))
                  )
                ORDER BY h.event_time_ms DESC, h.incident_id DESC;
            ")
            if (( prior_count > 0 )); then
                ip_bonus=$((prior_count * rep_pts))
                (( ip_bonus > rep_max )) && ip_bonus="$rep_max"
            fi
        fi

        local uncapped_final=$((current_risk + ip_bonus))
        risk="$uncapped_final"
        (( risk > 100 )) && risk=100

        local rep_formula
        if (( ip_bonus > 0 )); then
            rep_formula="Current evidence ${current_risk} + IP history ${ip_bonus} = final risk ${risk}"
            (( uncapped_final > 100 )) && rep_formula="${rep_formula} (capped at 100)"
            reasons+=("Returning source IP ${source_ip}: ${prior_count} prior qualifying incident(s) in ${rep_days}d window (+${ip_bonus} risk)")
        else
            rep_formula="Current evidence ${current_risk} + IP history +0 = final risk ${risk}"
            if (( rep_eligible == 0 )); then
                reasons+=("Source IP ${source_ip} is loopback and excluded from IP reputation (IP history +0)")
            else
                reasons+=("Source IP ${source_ip}: no prior qualifying incidents in ${rep_days}d window (IP history +0)")
            fi
        fi

        local severity
        severity=$(correlate_severity_from_risk "$risk")

        local title="SSH brute-force activity from ${source_ip} on ${host}"
        if (( has_success_after_fail == 1 && fail_count >= min_fails )); then
            title="SSH credential compromise suspected from ${source_ip} on ${host}"
        elif (( has_decoy == 1 && fail_count < min_fails )); then
            title="Multi-account SSH probing + decoy contact from ${source_ip}"
        fi

        local summary="${fail_count} failures across ${distinct_users} account(s) from ${source_ip}"
        (( has_success_after_fail == 1 && fail_count >= min_fails )) && summary="${summary}, followed by success"
        (( has_decoy == 1 )) && summary="${summary}, corroborated by SSH decoy contact"
        (( ip_bonus > 0 )) && summary="${summary} (+${ip_bonus} IP reputation from ${prior_count} prior incident(s))"
        summary="${summary}."

        # Build score breakdown JSON (persisted with incident so future events never alter past incidents)
        local reasons_json="["
        local first_r=1 r_item
        for r_item in "${reasons[@]}"; do
            (( first_r == 0 )) && reasons_json+=","
            reasons_json+=$(json_escape "$r_item")
            first_r=0
        done
        reasons_json+="]"

        local last_prior_json="null"
        (( prior_count > 0 )) && last_prior_json="$last_prior_ms"
        local rep_json
        rep_json="{\"source_ip\":$(json_escape "$source_ip"),\"history_scope\":$(json_escape "$history_scope"),\"prior_incident_count\":${prior_count},\"last_prior_ms\":${last_prior_json},\"prior_incident_id\":$(json_nullable_str "$prior_incident_id"),\"bonus_points\":${ip_bonus},\"max_bonus\":${rep_max},\"points_per_incident\":${rep_pts},\"lookback_days\":${rep_days},\"current_risk\":${current_risk},\"final_risk\":${risk},\"formula\":$(json_escape "$rep_formula")}"

        local breakdown_json
        breakdown_json="{\"rule_version\":$(json_escape "$rule_ver"),\"fail_count\":${fail_count},\"distinct_users\":${distinct_users},\"success_after_fail\":${has_success_after_fail},\"decoy_contact\":${has_decoy},\"current_risk\":${current_risk},\"ip_history_bonus\":${ip_bonus},\"risk_total\":${risk},\"confidence_total\":${conf},\"ip_reputation\":${rep_json},\"contributions\":${reasons_json}}"

        if (( is_existing == 1 )); then
            db_exec "
                UPDATE incidents SET
                    episode_key=$(db_hex "$ep_key"),
                    title=$(db_hex "$title"),
                    summary=$(db_hex "$summary"),
                    risk_score=$(db_int "$risk"),
                    confidence_score=$(db_int "$conf"),
                    severity=$(db_hex "$severity"),
                    rule_version=$(db_hex "$rule_ver"),
                    score_breakdown_json=$(db_hex "$breakdown_json"),
                    window_start_ms=$(db_int "$w_start"),
                    window_end_ms=$(db_int "$w_end"),
                    first_seen_ms=$(db_int "$first_seen"),
                    last_seen_ms=$(db_int "$last_seen"),
                    updated_utc_ms=$(db_int "$now_ms")
                WHERE incident_id=$(db_hex "$incident_id");
            "
            local prev_rank new_rank
            prev_rank=$(correlate_sev_rank "$prev_sev")
            new_rank=$(correlate_sev_rank "$severity")
            if (( new_rank > prev_rank )); then
                correlate_emit_alert "$incident_id" "$run_id" "ESCALATED" "$severity" "$risk" "$conf" "$title"
            fi
        else
            local init_contain="none"
            if [[ "$run_mode" == "replay" ]]; then
                init_contain="simulated"
            elif [[ "$source_ip" == "192.0.2.20" ]]; then
                init_contain="eligible"
            fi
            db_exec "
                INSERT INTO incidents(
                    incident_id, run_id, mode, category, episode_key, host, source_ip,
                    title, summary, risk_score, confidence_score, severity,
                    analyst_status, containment_status, recovery_status, rule_version,
                    score_breakdown_json, window_start_ms, window_end_ms,
                    first_seen_ms, last_seen_ms, created_utc_ms, updated_utc_ms
                ) VALUES (
                    $(db_hex "$incident_id"), $(db_hex "$run_id"), $(db_hex "$run_mode"), 'auth',
                    $(db_hex "$ep_key"), $(db_hex "$host"), $(db_hex "$source_ip"),
                    $(db_hex "$title"), $(db_hex "$summary"),
                    $(db_int "$risk"), $(db_int "$conf"), $(db_hex "$severity"),
                    'Open', $(db_hex "$init_contain"), 'none', $(db_hex "$rule_ver"),
                    $(db_hex "$breakdown_json"), $(db_int "$w_start"), $(db_int "$w_end"),
                    $(db_int "$first_seen"), $(db_int "$last_seen"),
                    $(db_int "$now_ms"), $(db_int "$now_ms")
                );
            "
            correlate_emit_alert "$incident_id" "$run_id" "CREATED" "$severity" "$risk" "$conf" "$title"
        fi

        # Record qualifying incident in IP reputation history (once per history_scope)
        if (( rep_eligible == 1 )); then
            db_exec "
                INSERT INTO ip_reputation_history(history_scope, source_ip, incident_id, event_time_ms, created_utc_ms)
                VALUES ($(db_hex "$history_scope"), $(db_hex "$source_ip"), $(db_hex "$incident_id"), $(db_int "$last_seen"), $(db_int "$now_ms"))
                ON CONFLICT(history_scope, incident_id) DO UPDATE SET
                    source_ip=excluded.source_ip,
                    event_time_ms=excluded.event_time_ms;
            "
        fi

        if [[ "$run_mode" != "replay" ]] && (( risk >= ARGUS_CFG[sev_high_min] )) && type activity_record >/dev/null 2>&1; then
            local already_logged
            already_logged=$(db_query_tsv "SELECT 1 FROM console_activity WHERE incident_id=$(db_hex "$incident_id") AND action_kind='incident_high_risk' AND outcome=$(db_hex "Risk ${risk} (${severity})") LIMIT 1;" 2>/dev/null || true)
            if [[ -z "$already_logged" ]]; then
                activity_record "" "ARGUS Correlator" "sensor" "live" "incident_high_risk" \
                    "$title" "$source_ip" "Risk ${risk} (${severity})" "dangerous" \
                    "Supporting evidence qualified as high-risk incident (${rep_formula})" \
                    "" "" "" "$incident_id" "$run_id" >/dev/null
            fi
        fi

        # Link all episode events
        local sql_links=""
        for mid in "${member_event_ids[@]}"; do
            sql_links+="INSERT OR IGNORE INTO incident_events(incident_id, event_id, role) VALUES ($(db_hex "$incident_id"), $(db_hex "$mid"), 'evidence');"
        done
        db_exec "BEGIN IMMEDIATE; ${sql_links} COMMIT;"

        # Check automatic containment eligibility for live / exercise_auto runs ONLY
        # Never retroactively block from stale evidence (>30s between event time and ingest time).
        if [[ "$run_mode" == "exercise_auto" || "$run_mode" == "live" ]]; then
            local auto_enabled
            auto_enabled=$(db_query_tsv "SELECT value FROM runtime_settings WHERE key='auto_containment';")
            if [[ "$auto_enabled" == "1" && "$source_ip" == "192.0.2.20" ]]; then
                if (( risk >= ARGUS_CFG[auto_block_min_risk] && conf >= ARGUS_CFG[auto_block_min_conf] )); then
                    # Check freshness of the latest triggering event (ingest - event <= 30s)
                    local last_evt_lag
                    last_evt_lag=$((max_ingest - last_seen))
                    if (( last_evt_lag >= 0 && last_evt_lag <= ARGUS_CFG[live_freshness_ms] )); then
                        if type actions_maybe_auto_block >/dev/null 2>&1; then
                            actions_maybe_auto_block "$incident_id" "$run_id" "$source_ip" "$risk" "$conf"
                        fi
                    fi
                fi
            fi
        fi
    done
}

# Create or update a file integrity incident for baseline divergence.
correlate_file_divergence() {
    local run_id="$1"
    local host="$2"
    local file_id="$3"
    local event_id="$4"
    local file_state="$5"
    local event_ms="$6"

    local run_mode
    run_mode=$(db_query_tsv "SELECT mode FROM runs WHERE run_id=$(db_hex "$run_id");")
    [[ -n "$run_mode" ]] || return 0

    local risk="${ARGUS_CFG[file_divergence_risk]}"
    local conf="${ARGUS_CFG[file_divergence_conf]}"
    local severity
    severity=$(correlate_severity_from_risk "$risk")
    local rule_ver="${ARGUS_CFG[rule_version]}"
    local now_ms
    now_ms=$(argus_now_ms)

    local ep_key="file:${host}:${file_id}:${event_ms}"
    local title="Baseline divergence detected on ${file_id}"
    local summary="Managed file ${file_id} changed state to ${file_state} (actor unknown; baseline hash mismatch)."
    local breakdown_json
    breakdown_json="{\"rule_version\":$(json_escape "$rule_ver"),\"file_id\":$(json_escape "$file_id"),\"state\":$(json_escape "$file_state"),\"actor\":\"actor unknown\",\"risk_total\":${risk},\"confidence_total\":${conf},\"contributions\":[\"Managed file baseline divergence (+${risk} risk, +${conf} conf)\"]}"

    local existing_id
    existing_id=$(db_query_tsv "
        SELECT incident_id FROM incidents
        WHERE run_id=$(db_hex "$run_id")
          AND category='file'
          AND file_id=$(db_hex "$file_id")
          AND recovery_status != 'restored'
        ORDER BY created_utc_ms DESC LIMIT 1;
    ")

    if [[ -n "$existing_id" ]]; then
        db_exec "
            UPDATE incidents SET
                summary=$(db_hex "$summary"),
                last_seen_ms=$(db_int "$event_ms"),
                updated_utc_ms=$(db_int "$now_ms"),
                recovery_status='pending_approval'
            WHERE incident_id=$(db_hex "$existing_id");
            INSERT OR IGNORE INTO incident_events(incident_id, event_id, role) VALUES ($(db_hex "$existing_id"), $(db_hex "$event_id"), 'evidence');
        "
        CORRELATE_LAST_INCIDENT_ID="$existing_id"
    else
        local incident_id
        incident_id=$(argus_gen_id "inc")
        db_exec "
            INSERT INTO incidents(
                incident_id, run_id, mode, category, episode_key, host, file_id,
                title, summary, risk_score, confidence_score, severity,
                analyst_status, containment_status, recovery_status, rule_version,
                score_breakdown_json, window_start_ms, window_end_ms,
                first_seen_ms, last_seen_ms, created_utc_ms, updated_utc_ms
            ) VALUES (
                $(db_hex "$incident_id"), $(db_hex "$run_id"), $(db_hex "$run_mode"), 'file',
                $(db_hex "$ep_key"), $(db_hex "$host"), $(db_hex "$file_id"),
                $(db_hex "$title"), $(db_hex "$summary"),
                $(db_int "$risk"), $(db_int "$conf"), $(db_hex "$severity"),
                'Open', 'none', 'pending_approval', $(db_hex "$rule_ver"),
                $(db_hex "$breakdown_json"), $(db_int "$event_ms"), $(db_int "$event_ms"),
                $(db_int "$event_ms"), $(db_int "$event_ms"),
                $(db_int "$now_ms"), $(db_int "$now_ms")
            );
            INSERT OR IGNORE INTO incident_events(incident_id, event_id, role) VALUES ($(db_hex "$incident_id"), $(db_hex "$event_id"), 'evidence');
        "
        correlate_emit_alert "$incident_id" "$run_id" "CREATED" "$severity" "$risk" "$conf" "$title"
        CORRELATE_LAST_INCIDENT_ID="$incident_id"
    fi
}
