#!/usr/bin/env bash
# Declarative configuration loader and validator for ARGUS.
# Reads config/argus.conf as key=value data; NEVER sources it as shell.

declare -gA ARGUS_CFG=()

config_load() {
    local cfg_file="${1:-${ARGUS_ROOT}/config/argus.conf}"
    if [[ ! -f "$cfg_file" || -L "$cfg_file" ]]; then
        printf 'Config error: missing or symlinked config file: %s\n' "$cfg_file" >&2
        return 1
    fi

    ARGUS_CFG=()
    local line_no=0 line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        # Trim leading/trailing whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            printf 'Config error at line %d: expected key=value\n' "$line_no" >&2
            return 1
        fi
        key="${line%%=*}"
        val="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        val="${val#"${val%%[![:space:]]*}"}"
        if [[ ! "$key" =~ ^[a-z0-9_]+$ ]]; then
            printf 'Config error: invalid key name "%s" at line %d\n' "$key" "$line_no" >&2
            return 1
        fi
        ARGUS_CFG["$key"]="$val"
    done < "$cfg_file"

    local -a int_keys=(
        auth_window_ms
        live_freshness_ms
        exercise_arm_ttl_ms
        min_failures_threshold
        min_distinct_users_threshold
        weight_risk_five_failures
        weight_conf_five_failures
        weight_risk_three_users
        weight_conf_three_users
        weight_risk_success_after_fail
        weight_conf_success_after_fail
        weight_risk_decoy_contact
        weight_conf_decoy_contact
        file_divergence_risk
        file_divergence_conf
        ip_reputation_points_per_incident
        ip_reputation_max_bonus
        ip_reputation_lookback_days
        sev_medium_min
        sev_high_min
        sev_critical_min
        auto_block_min_risk
        auto_block_min_conf
        auto_block_ttl_sec
        web_bind_port
    )

    local k v
    for k in "${int_keys[@]}"; do
        v="${ARGUS_CFG[$k]:-}"
        if [[ ! "$v" =~ ^[0-9]+$ ]]; then
            printf 'Config error: field "%s" must be a non-negative integer (got "%s")\n' "$k" "$v" >&2
            return 1
        fi
    done

    # Validate bounded ranges
    if (( ARGUS_CFG[auth_window_ms] < 1000 )); then
        printf 'Config error: field "auth_window_ms" must be >= 1000\n' >&2
        return 1
    fi
    if (( ARGUS_CFG[min_failures_threshold] < 1 || ARGUS_CFG[min_distinct_users_threshold] < 1 )); then
        printf 'Config error: field "min_failures_threshold" and "min_distinct_users_threshold" must be >= 1\n' >&2
        return 1
    fi

    local -a score_keys=(
        weight_risk_five_failures weight_conf_five_failures
        weight_risk_three_users weight_conf_three_users
        weight_risk_success_after_fail weight_conf_success_after_fail
        weight_risk_decoy_contact weight_conf_decoy_contact
        file_divergence_risk file_divergence_conf
        ip_reputation_points_per_incident ip_reputation_max_bonus
        sev_medium_min sev_high_min sev_critical_min
        auto_block_min_risk auto_block_min_conf
    )
    for k in "${score_keys[@]}"; do
        if (( ARGUS_CFG[$k] < 0 || ARGUS_CFG[$k] > 100 )); then
            printf 'Config error: field "%s" must be between 0 and 100 (got %s)\n' "$k" "${ARGUS_CFG[$k]}" >&2
            return 1
        fi
    done

    if (( ARGUS_CFG[ip_reputation_lookback_days] < 0 || ARGUS_CFG[ip_reputation_lookback_days] > 3650 )); then
        printf 'Config error: field "ip_reputation_lookback_days" must be between 0 and 3650 (got %s)\n' "${ARGUS_CFG[ip_reputation_lookback_days]}" >&2
        return 1
    fi

    if (( ARGUS_CFG[sev_medium_min] >= ARGUS_CFG[sev_high_min] || ARGUS_CFG[sev_high_min] >= ARGUS_CFG[sev_critical_min] )); then
        printf 'Config error: severity thresholds must satisfy sev_medium_min < sev_high_min < sev_critical_min\n' >&2
        return 1
    fi

    if (( ARGUS_CFG[web_bind_port] < 1024 || ARGUS_CFG[web_bind_port] > 65535 )); then
        printf 'Config error: field "web_bind_port" must be 1024..65535\n' >&2
        return 1
    fi

    if [[ -z "${ARGUS_CFG[rule_version]:-}" ]]; then
        printf 'Config error: field "rule_version" is required\n' >&2
        return 1
    fi
    if [[ "${ARGUS_CFG[web_bind_host]:-}" != "127.0.0.1" ]]; then
        printf 'Config error: field "web_bind_host" must be 127.0.0.1\n' >&2
        return 1
    fi

    return 0
}
