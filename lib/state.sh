#!/usr/bin/env bash
# Private state directory management, validation, and safe file descriptor reads.

declare -ga ARGUS_MANAGED_FILES=()
declare -gA ARGUS_FILE_DESCRIPTIONS=()

state_load_manifest() {
    local manifest="${ARGUS_ROOT}/config/manifest.tsv"
    if [[ ! -f "$manifest" || -L "$manifest" ]]; then
        printf 'State error: missing or symlinked manifest: %s\n' "$manifest" >&2
        return 1
    fi
    ARGUS_MANAGED_FILES=()
    ARGUS_FILE_DESCRIPTIONS=()
    local fid bname desc
    while IFS=$'\t' read -r fid bname desc || [[ -n "$fid" ]]; do
        [[ -z "$fid" || "$fid" == \#* ]] && continue
        ARGUS_MANAGED_FILES+=("$fid")
        ARGUS_FILE_DESCRIPTIONS["$fid"]="$desc"
    done < "$manifest"
}

state_load_manifest || true

state_file_description() {
    local fid="$1"
    if [[ -n "${ARGUS_FILE_DESCRIPTIONS[$fid]+x}" ]]; then
        printf '%s\n' "${ARGUS_FILE_DESCRIPTIONS[$fid]}"
        return 0
    fi
    if [[ -f "$ARGUS_DB" ]]; then
        local d
        d=$(db_query_tsv "SELECT coalesce(nullif(description,''), 'Monitored demonstration file') FROM monitored_files WHERE file_id=$(db_hex "$fid") LIMIT 1;")
        if [[ -n "$d" ]]; then
            printf '%s\n' "$d"
            return 0
        fi
    fi
    printf '%s\n' "Managed demonstration file"
}

state_file_display_name() {
    local fid="$1"
    if [[ -f "$ARGUS_DB" ]]; then
        local dn
        dn=$(db_query_tsv "SELECT coalesce(nullif(display_name,''), basename) FROM monitored_files WHERE file_id=$(db_hex "$fid") LIMIT 1;")
        if [[ -n "$dn" ]]; then
            printf '%s\n' "$dn"
            return 0
        fi
    fi
    printf '%s\n' "$fid"
}

state_all_file_ids() {
    local -A seen=()
    local f
    for f in "${ARGUS_MANAGED_FILES[@]}"; do
        seen["$f"]=1
        printf '%s\n' "$f"
    done
    if [[ -f "$ARGUS_DB" ]]; then
        while IFS= read -r f; do
            [[ -z "$f" ]] && continue
            if [[ -z "${seen[$f]+x}" ]]; then
                seen["$f"]=1
                printf '%s\n' "$f"
            fi
        done < <(db_query_tsv "SELECT file_id FROM monitored_files ORDER BY coalesce(added_utc_ms, 0) ASC, file_id ASC;")
    fi
}

state_validate_home_dir() {
    local dir="$1"
    if [[ -L "$dir" ]]; then
        printf 'State error: %s must not be a symlink\n' "$dir" >&2
        return 1
    fi
    if [[ ! -d "$dir" ]]; then
        return 2
    fi
    local uid perms
    uid=$(stat -c '%u' "$dir" 2>/dev/null) || return 1
    if [[ "$uid" != "$(id -u)" ]]; then
        printf 'State error: %s is owned by uid %s, expected %s\n' "$dir" "$uid" "$(id -u)" >&2
        return 1
    fi
    perms=$(stat -c '%a' "$dir" 2>/dev/null) || return 1
    # Must not have group or world permissions (must be 700 or stricter)
    if [[ "$((8#$perms & 8#077))" -ne 0 ]]; then
        printf 'State error: unsafe permissions %s on %s (expected 700)\n' "$perms" "$dir" >&2
        return 1
    fi
    if [[ ! -f "$ARGUS_INSTALL_MARKER" || -L "$ARGUS_INSTALL_MARKER" ]]; then
        printf 'State error: pre-existing directory %s lacks valid installation marker\n' "$dir" >&2
        return 1
    fi
    local marker_uid
    marker_uid=$(stat -c '%u' "$ARGUS_INSTALL_MARKER" 2>/dev/null) || return 1
    if [[ "$marker_uid" != "$(id -u)" ]]; then
        printf 'State error: installation marker owner mismatch\n' >&2
        return 1
    fi
    return 0
}

state_validate_subdir() {
    local dir="$1"
    if [[ -L "$dir" ]]; then
        printf 'State error: %s must not be a symlink\n' "$dir" >&2
        return 1
    fi
    if [[ ! -d "$dir" ]]; then
        mkdir -p -m 0700 "$dir" || return 1
    fi
    local uid perms
    uid=$(stat -c '%u' "$dir" 2>/dev/null) || return 1
    perms=$(stat -c '%a' "$dir" 2>/dev/null) || return 1
    if [[ "$uid" != "$(id -u)" ]]; then
        printf 'State error: %s owner mismatch\n' "$dir" >&2
        return 1
    fi
    if [[ "$((8#$perms & 8#077))" -ne 0 ]]; then
        printf 'State error: unsafe permissions %s on %s\n' "$perms" "$dir" >&2
        return 1
    fi
    return 0
}

# Validate a managed file path is a regular file, not a symlink, link count == 1, owned by current user.
state_validate_managed_path() {
    local path="$1"
    if [[ -L "$path" ]]; then
        printf 'Security error: symlink not allowed at %s\n' "$path" >&2
        return 1
    fi
    if [[ ! -e "$path" ]]; then
        return 2
    fi
    if [[ ! -f "$path" ]]; then
        printf 'Security error: non-regular file at %s\n' "$path" >&2
        return 1
    fi
    local info uid nlink ftype
    info=$(stat -c '%u %h %F' "$path" 2>/dev/null) || return 1
    read -r uid nlink ftype <<< "$info"
    if [[ "$uid" != "$(id -u)" ]]; then
        printf 'Security error: unexpected owner on %s\n' "$path" >&2
        return 1
    fi
    if [[ "$nlink" != "1" ]]; then
        printf 'Security error: hard-linked file (nlink=%s) rejected at %s\n' "$nlink" "$path" >&2
        return 1
    fi
    return 0
}

# Open once, validate the opened fd against expected regular file + owner + link count == 1, then output contents.
state_read_regular_file_fd() {
    local path="$1"
    [[ -L "$path" ]] && return 1
    [[ -f "$path" ]] || return 1
    local fd
    exec {fd}<"$path" || return 1
    local fd_path="/proc/self/fd/${fd}"
    local info uid nlink
    info=$(stat -L -c '%u %h' "$fd_path" 2>/dev/null) || { eval "exec ${fd}>&-"; return 1; }
    read -r uid nlink <<< "$info"
    if [[ "$uid" != "$(id -u)" || "$nlink" != "1" ]]; then
        eval "exec ${fd}>&-"
        return 1
    fi
    cat <&"$fd"
    local rc=$?
    eval "exec ${fd}>&-"
    return "$rc"
}

state_resolve_file_id() {
    local file_id="$1"
    if [[ -n "$file_id" && -n "${ARGUS_FILE_DESCRIPTIONS[$file_id]+x}" ]]; then
        printf '%s\n' "$file_id"
        return 0
    fi
    if [[ -n "$file_id" ]] && argus_is_valid_basename "$file_id" && [[ -f "$ARGUS_DB" ]]; then
        local found
        found=$(db_query_tsv "SELECT file_id FROM monitored_files WHERE file_id=$(db_hex "$file_id") LIMIT 1;")
        if [[ -n "$found" ]]; then
            printf '%s\n' "$found"
            return 0
        fi
    fi
    return 1
}

state_init() {
    if [[ "$EUID" -eq 0 ]]; then
        printf 'Refusing to run as real root (EUID 0). Run as a regular user.\n' >&2
        return 1
    fi

    local check_rc=0
    state_validate_home_dir "$ARGUS_HOME" || check_rc=$?
    if (( check_rc == 1 )); then
        return 1
    elif (( check_rc == 2 )); then
        if [[ -e "$ARGUS_HOME" ]]; then
            printf 'State error: %s exists and is not a valid directory\n' "$ARGUS_HOME" >&2
            return 1
        fi
        mkdir -p -m 0700 "$ARGUS_HOME" || return 1
        cat > "$ARGUS_INSTALL_MARKER" <<MARKER
app=ARGUS
uid=$(id -u)
created_utc=$(date -u "+%Y-%m-%dT%H:%M:%SZ")
MARKER
        chmod 0600 "$ARGUS_INSTALL_MARKER"
    fi

    local sub
    for sub in monitored baselines evidence state run logs; do
        state_validate_subdir "${ARGUS_HOME}/${sub}" || return 1
    done

    # Initialize SQLite DB (preserves existing data)
    db_init_schema || return 1

    # Generate operator token if not present
    if [[ ! -f "$ARGUS_TOKEN_FILE" ]]; then
        argus_gen_token_hex > "$ARGUS_TOKEN_FILE"
        chmod 0600 "$ARGUS_TOKEN_FILE"
    elif [[ -L "$ARGUS_TOKEN_FILE" ]]; then
        printf 'State error: token file must not be a symlink\n' >&2
        return 1
    fi

    # Seed templates and baselines ONLY if not already present (preserve existing evidence & baselines on repeated init / upgrade)
    local fname tpl baseline_path mon_path bhash now_ms
    now_ms=$(argus_now_ms)
    for fname in "${ARGUS_MANAGED_FILES[@]}"; do
        tpl="${ARGUS_ROOT}/config/${fname}"
        baseline_path="${ARGUS_HOME}/baselines/${fname}"
        mon_path="${ARGUS_HOME}/monitored/${fname}"

        if [[ ! -f "$tpl" || -L "$tpl" ]]; then
            printf 'Missing template: %s\n' "$tpl" >&2
            return 1
        fi

        local has_baseline=0 has_db_row=0
        [[ -e "$baseline_path" ]] && has_baseline=1
        if [[ -n "$(db_query_tsv "SELECT file_id FROM monitored_files WHERE file_id=$(db_hex "$fname") LIMIT 1;")" ]]; then
            has_db_row=1
        fi

        if (( has_baseline == 0 && has_db_row == 0 )) && [[ -e "$mon_path" || -L "$mon_path" ]]; then
            printf 'State error: unexpected pre-existing file at new monitored destination: %s\n' "$mon_path" >&2
            return 1
        fi

        if (( has_baseline == 1 )); then
            state_validate_managed_path "$baseline_path" || return 1
        else
            cp -- "$tpl" "$baseline_path"
            chmod 0600 "$baseline_path"
        fi

        if [[ -e "$mon_path" || -L "$mon_path" ]]; then
            state_validate_managed_path "$mon_path" || return 1
        else
            cp -- "$tpl" "$mon_path"
            chmod 0600 "$mon_path"
        fi

        bhash=$(sha256sum "$baseline_path" | awk '{print $1}')
        local cur_hash
        cur_hash=$(sha256sum "$mon_path" | awk '{print $1}')
        local fstate="ok"
        [[ "$cur_hash" != "$bhash" ]] && fstate="modified"

        local desc
        desc="${ARGUS_FILE_DESCRIPTIONS[$fname]:-Managed demonstration file}"
        db_exec "
            INSERT OR IGNORE INTO monitored_files(file_id, basename, display_name, description, origin, baseline_hash, current_hash, state, last_checked_ms, recovery_stage)
            VALUES ($(db_hex "$fname"), $(db_hex "$fname"), $(db_hex "$fname"), $(db_hex "$desc"), 'manifest', $(db_hex "$bhash"), $(db_hex "$cur_hash"), $(db_hex "$fstate"), $(db_int "$now_ms"), 'none');
            UPDATE monitored_files
            SET display_name = coalesce(nullif(display_name, ''), $(db_hex "$fname")),
                description = coalesce(nullif(description, ''), $(db_hex "$desc"))
            WHERE file_id=$(db_hex "$fname");
        "
    done

    # Initialize default sensor health rows if absent
    local s
    for s in journal file_watcher decoy netlab; do
        db_exec "INSERT OR IGNORE INTO sensor_state(sensor, status, detail, last_heartbeat_ms)
                 VALUES ($(db_hex "$s"), 'stopped', 'Not started', $(db_int "$now_ms"));"
    done

    # Default auto_containment off
    db_exec "INSERT OR IGNORE INTO runtime_settings(key, value, updated_utc_ms) VALUES ('auto_containment', '0', $(db_int "$now_ms"));"

    # Create or ensure live run exists? Live run is created when 'start' or live ingestion occurs.
    return 0
}

state_ensure_live_run() {
    local existing
    existing=$(db_query_tsv "SELECT run_id FROM runs WHERE mode='live' AND status='active' ORDER BY started_utc_ms DESC LIMIT 1;")
    if [[ -n "$existing" ]]; then
        printf '%s\n' "$existing"
        return 0
    fi
    local run_id="run_live_$(argus_now_ms)"
    local now_ms
    now_ms=$(argus_now_ms)
    db_exec "INSERT INTO runs(run_id, mode, label, history_scope, started_utc_ms, status, rule_version)
             VALUES ($(db_hex "$run_id"), 'live', 'Live host monitoring', 'live', $(db_int "$now_ms"), 'active', $(db_hex "${ARGUS_CFG[rule_version]}"));"
    printf '%s\n' "$run_id"
}
