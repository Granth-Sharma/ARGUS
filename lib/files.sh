#!/usr/bin/env bash
# Managed file integrity inspection, unified diff, and two-step approved baseline recovery.

files_compute_diff_excerpt() {
    local baseline_path="$1"
    local current_path="$2"
    if [[ ! -e "$current_path" ]]; then
        printf '%s' "[file missing from monitored directory]"
        return 0
    fi
    local diff_out
    diff_out=$(diff -u --label "baseline" --label "observed" "$baseline_path" "$current_path" 2>/dev/null || true)
    if (( ${#diff_out} > 4096 )); then
        diff_out="${diff_out:0:4090}..."
    fi
    printf '%s' "$diff_out"
}

# Reconcile a single managed file against its pinned baseline.
# Args: file_id [emit_event: 0|1] [run_id] [source_key_prefix]
files_reconcile_one() {
    local file_id="$1"
    local emit_event="${2:-1}"
    local run_id="${3:-}"
    local key_prefix="${4:-reconcile}"

    state_resolve_file_id "$file_id" >/dev/null 2>&1 || return 1
    local lockfile="${ARGUS_HOME}/run/reconcile_${file_id}.lock"
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        return 1
    fi

    local rc=0
    _files_reconcile_one_locked "$file_id" "$emit_event" "$run_id" "$key_prefix" || rc=$?
    flock -u "$fd" || true
    eval "exec ${fd}>&-"
    return "$rc"
}

_files_reconcile_one_locked() {
    local file_id="$1"
    local emit_event="${2:-1}"
    local run_id="${3:-}"
    local key_prefix="${4:-reconcile}"

    local baseline_path="${ARGUS_HOME}/baselines/${file_id}"
    local mon_path="${ARGUS_HOME}/monitored/${file_id}"

    state_validate_managed_path "$baseline_path" || return 1
    local pinned_bhash actual_bhash
    pinned_bhash=$(db_query_tsv "SELECT baseline_hash FROM monitored_files WHERE file_id=$(db_hex "$file_id");")
    actual_bhash=$(sha256sum "$baseline_path" | awk '{print $1}')
    if [[ -n "$pinned_bhash" && "$actual_bhash" != "$pinned_bhash" ]]; then
        argus_log ERROR "Baseline integrity mismatch for ${file_id}: pinned=${pinned_bhash} actual=${actual_bhash}"
        return 1
    fi

    local now_ms
    now_ms=$(argus_now_ms)

    local prev_state prev_hash
    IFS=$'\t' read -r prev_state prev_hash < <(db_query_tsv "SELECT state, coalesce(current_hash,'') FROM monitored_files WHERE file_id=$(db_hex "$file_id");")

    local new_state="ok" new_hash="" diff_excerpt="" ev_copy="" rec_stage="none"
    if [[ -L "$mon_path" ]]; then
        new_state="modified"
        new_hash="SYMLINK_REJECTED"
        diff_excerpt="[security: symlink rejected at monitored path]"
        rec_stage="diverged"
    elif [[ ! -e "$mon_path" ]]; then
        new_state="missing"
        new_hash=""
        diff_excerpt="[file missing from monitored directory]"
        rec_stage="diverged"
    else
        if ! state_validate_managed_path "$mon_path" 2>/dev/null; then
            new_state="modified"
            new_hash="INVALID_FILE_TYPE"
            diff_excerpt="[security: non-regular or hard-linked file rejected]"
            rec_stage="diverged"
        else
            # Safe open-once descriptor read for hashing & evidence copy
            new_hash=$(state_read_regular_file_fd "$mon_path" | sha256sum | awk '{print $1}') || {
                argus_log ERROR "Failed safe descriptor read on $mon_path"
                return 1
            }
            if [[ "$new_hash" == "$actual_bhash" ]]; then
                if [[ "$prev_state" == "restored" ]]; then
                    new_state="restored"
                    rec_stage="verified"
                else
                    new_state="ok"
                    rec_stage="none"
                fi
                diff_excerpt=""
            else
                new_state="modified"
                diff_excerpt=$(files_compute_diff_excerpt "$baseline_path" "$mon_path")
                rec_stage="diverged"
                ev_copy="${file_id}.${now_ms}.observed"
                state_read_regular_file_fd "$mon_path" > "${ARGUS_HOME}/evidence/${ev_copy}" || true
                chmod 0600 "${ARGUS_HOME}/evidence/${ev_copy}"
            fi
        fi
    fi

    # Emit once per actual transition (hash or state change)
    if [[ "$new_state" != "$prev_state" || "$new_hash" != "$prev_hash" ]]; then
        local changed_ms="$now_ms"
        db_exec "
            UPDATE monitored_files SET
                current_hash=$(db_nullable_hex "$new_hash"),
                state=$(db_hex "$new_state"),
                last_checked_ms=$(db_int "$now_ms"),
                last_changed_ms=$(db_int "$changed_ms"),
                evidence_copy_name=coalesce(NULLIF($(db_hex "$ev_copy"), ''), evidence_copy_name),
                diff_excerpt=$(db_hex "$diff_excerpt"),
                recovery_stage=$(db_hex "$rec_stage")
            WHERE file_id=$(db_hex "$file_id");
        "

        if (( emit_event == 1 )) && [[ "$new_state" == "modified" || "$new_state" == "missing" ]]; then
            [[ -z "$run_id" ]] && run_id=$(state_ensure_live_run)
            local host
            host=$(hostname -s 2>/dev/null || echo "kali-lab")
            local skey="${key_prefix}:${file_id}:${new_state}:${new_hash:-missing}:${now_ms}"
            local evt_type="file_modified"
            [[ "$new_state" == "missing" ]] && evt_type="file_deleted"
            local msg="Managed file ${file_id} state=${new_state} hash=${new_hash:-missing} (actor unknown)"
            local evt_id
            evt_id=$(normalize_and_insert_event "$run_id" "live" "observed" "$now_ms" "file_watcher" "$host" "$evt_type" "" "" "$file_id" "$skey" "$msg")
            if [[ -n "$evt_id" ]]; then
                CORRELATE_LAST_INCIDENT_ID=""
                correlate_file_divergence "$run_id" "$host" "$file_id" "$evt_id" "$new_state" "$now_ms"
                if type activity_link_watcher_divergence >/dev/null 2>&1; then
                    activity_link_watcher_divergence "$file_id" "$new_state" "$new_hash" "${CORRELATE_LAST_INCIDENT_ID:-}" "$run_id" "$now_ms"
                fi
            fi
        fi
    else
        db_exec "UPDATE monitored_files SET last_checked_ms=$(db_int "$now_ms") WHERE file_id=$(db_hex "$file_id");"
    fi
}

files_reconcile_all() {
    local emit_event="${1:-1}"
    local run_id="${2:-}"
    local f
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        files_reconcile_one "$f" "$emit_event" "$run_id" "reconcile" || true
    done < <(state_all_file_ids)
}

# Two-step approved atomic restoration.
# Args: file_id expected_current_hash expected_baseline_hash actor reason [idempotency_key]
files_approve_restore() {
    local file_id="$1"
    local expected_cur="$2"
    local expected_base="$3"
    local actor="${4:-operator}"
    local reason="${5:-Approved baseline restoration}"
    local idem_key="${6:-}"

    state_resolve_file_id "$file_id" >/dev/null 2>&1 || {
        printf 'Invalid file_id\n' >&2
        return 2
    }

    local lockfile="${ARGUS_HOME}/run/restore_${file_id}.lock"
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        printf 'Busy lock for %s\n' "$file_id" >&2
        return 1
    fi

    local rc=0
    _files_approve_restore_locked "$file_id" "$expected_cur" "$expected_base" "$actor" "$reason" "$idem_key" || rc=$?
    flock -u "$fd" || true
    eval "exec ${fd}>&-"
    return "$rc"
}

_files_approve_restore_locked() {
    local file_id="$1"
    local expected_cur="$2"
    local expected_base="$3"
    local actor="$4"
    local reason="$5"
    local idem_key="$6"

    local now_ms
    now_ms=$(argus_now_ms)
    local act_id aud_id
    act_id=$(argus_gen_id "act")
    aud_id=$(argus_gen_id "aud")

    # Idempotency check
    if [[ -n "$idem_key" ]]; then
        local existing_act
        existing_act=$(db_query_tsv "SELECT action_id FROM actions WHERE idempotency_key=$(db_hex "$idem_key");")
        if [[ -n "$existing_act" ]]; then
            printf '%s\n' "$existing_act"
            return 0
        fi
    fi

    local baseline_path="${ARGUS_HOME}/baselines/${file_id}"
    local mon_path="${ARGUS_HOME}/monitored/${file_id}"

    # Commit action request before effect
    db_exec "
        INSERT INTO actions(action_id, idempotency_key, file_id, action_type, actor, target, reason, status, verification_status, detail, requested_utc_ms)
        VALUES ($(db_hex "$act_id"), $(db_nullable_hex "$idem_key"), $(db_hex "$file_id"), 'restore', $(db_hex "$actor"), $(db_hex "$file_id"), $(db_hex "$reason"), 'pending', 'unverified', 'Validating baseline and preview state', $(db_int "$now_ms"));
    "

    # Revalidate baseline against pinned hash
    if ! state_validate_managed_path "$baseline_path" 2>/dev/null; then
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Baseline file failed safety validation"
        return 3
    fi
    local pinned_bhash actual_bhash
    pinned_bhash=$(db_query_tsv "SELECT baseline_hash FROM monitored_files WHERE file_id=$(db_hex "$file_id");")
    actual_bhash=$(sha256sum "$baseline_path" | awk '{print $1}')

    if [[ "$actual_bhash" != "$pinned_bhash" || "$actual_bhash" != "$expected_base" ]]; then
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Baseline hash mismatch (stale or tampered baseline)"
        return 3
    fi

    # Recheck current observed state against preview
    local observed_cur=""
    if [[ -L "$mon_path" ]]; then
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Refusing restore: monitored path is a symlink"
        return 3
    elif [[ ! -e "$mon_path" ]]; then
        observed_cur="MISSING"
    else
        if ! state_validate_managed_path "$mon_path" 2>/dev/null; then
            _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Refusing restore: monitored path is not a valid regular file"
            return 3
        fi
        observed_cur=$(sha256sum "$mon_path" | awk '{print $1}')
    fi

    if [[ "$observed_cur" != "$expected_cur" ]]; then
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Stale preview: observed=${observed_cur} expected=${expected_cur}"
        return 3
    fi

    # Create private temporary file in monitored/ directory, apply 0600, atomic mv -T
    local tmp_path="${ARGUS_HOME}/monitored/.${file_id}.restore.$$"
    if [[ -L "$tmp_path" || -e "$tmp_path" ]]; then
        rm -f "$tmp_path"
    fi
    cp -- "$baseline_path" "$tmp_path" || {
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Failed to copy baseline to temp file"
        return 1
    }
    chmod 0600 "$tmp_path"
    mv -T -f "$tmp_path" "$mon_path" || {
        rm -f "$tmp_path"
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Atomic replace failed"
        return 1
    }

    local final_hash
    final_hash=$(sha256sum "$mon_path" | awk '{print $1}')
    local end_ms
    end_ms=$(argus_now_ms)

    if [[ "$final_hash" != "$pinned_bhash" ]]; then
        _files_record_restore_fail "$act_id" "$aud_id" "$file_id" "$actor" "$reason" "Post-restore hash verification failed"
        return 1
    fi

    db_exec "
        UPDATE monitored_files SET
            current_hash=$(db_hex "$final_hash"),
            state='restored',
            last_checked_ms=$(db_int "$end_ms"),
            diff_excerpt='',
            recovery_stage='verified'
        WHERE file_id=$(db_hex "$file_id");
        UPDATE incidents SET
            recovery_status='restored',
            updated_utc_ms=$(db_int "$end_ms")
        WHERE category='file' AND file_id=$(db_hex "$file_id") AND recovery_status != 'restored';
        UPDATE actions SET
            status='succeeded',
            verification_status='verified',
            detail=$(db_hex "Recovery verified: final_hash=${final_hash}"),
            completed_utc_ms=$(db_int "$end_ms")
        WHERE action_id=$(db_hex "$act_id");
        INSERT INTO audit_log(audit_id, action_id, file_id, actor, event_type, reason, outcome, verification, detail, created_utc_ms)
        VALUES ($(db_hex "$aud_id"), $(db_hex "$act_id"), $(db_hex "$file_id"), $(db_hex "$actor"), 'restore', $(db_hex "$reason"), 'succeeded', 'verified', $(db_hex "in_cur=${observed_cur} base=${pinned_bhash} final=${final_hash}"), $(db_int "$end_ms"));
    "
    printf '%s\n' "$act_id"
    return 0
}

_files_record_restore_fail() {
    local act_id="$1" aud_id="$2" file_id="$3" actor="$4" reason="$5" detail="$6"
    local end_ms
    end_ms=$(argus_now_ms)
    db_exec "
        UPDATE actions SET status='rejected', verification_status='failed', detail=$(db_hex "$detail"), completed_utc_ms=$(db_int "$end_ms")
        WHERE action_id=$(db_hex "$act_id");
        INSERT INTO audit_log(audit_id, action_id, file_id, actor, event_type, reason, outcome, verification, detail, created_utc_ms)
        VALUES ($(db_hex "$aud_id"), $(db_hex "$act_id"), $(db_hex "$file_id"), $(db_hex "$actor"), 'restore', $(db_hex "$reason"), 'rejected', 'failed', $(db_hex "$detail"), $(db_int "$end_ms"));
    "
    printf '%s\n' "$detail" >&2
}

ARGUS_MAX_TEXT_FILE_BYTES=16384

# Validate that a staged or local file is small plain UTF-8 text without NUL or binary control characters.
files_validate_plain_text_file() {
    local fpath="$1"
    local max_bytes="${2:-$ARGUS_MAX_TEXT_FILE_BYTES}"

    state_validate_managed_path "$fpath" || return 1
    local size
    size=$(stat -c '%s' "$fpath" 2>/dev/null) || return 1
    if (( size > max_bytes )); then
        printf 'Unsupported file: size %s bytes exceeds %s byte limit\n' "$size" "$max_bytes" >&2
        return 1
    fi
    local non_nul
    non_nul=$(tr -d '\000' < "$fpath" | wc -c)
    if (( non_nul != size )); then
        printf 'Unsupported file: binary NUL bytes detected (plain text only)\n' >&2
        return 1
    fi
    local bad_ctrl
    bad_ctrl=$(tr -d '\011\012\015\040-\176\200-\377' < "$fpath" | wc -c)
    if (( bad_ctrl > 0 )); then
        printf 'Unsupported file: control characters detected (plain text only)\n' >&2
        return 1
    fi
    if command -v iconv >/dev/null 2>&1; then
        if ! iconv -f UTF-8 -t UTF-8 "$fpath" >/dev/null 2>&1; then
            printf 'Unsupported file: invalid UTF-8 text encoding\n' >&2
            return 1
        fi
    fi
    return 0
}

# Register and import a validated plain-text file copy as a new monitored file with trusted baseline.
# Args: file_id display_name description staged_content_file
# Return codes: 0=ok, 2=bad input/unsupported, 3=duplicate/conflict, 1=io/db failure
files_register_imported_file() {
    local file_id="$1"
    local display_name="$2"
    local description="$3"
    local content_file="$4"

    if ! argus_is_valid_added_filename "$file_id"; then
        printf 'Invalid file name (use 1-64 alphanumeric, ., _, or - characters starting with alphanumeric)\n' >&2
        return 2
    fi

    display_name=$(argus_strip_ctrl_and_redact "${display_name:-}" 80)
    description=$(argus_strip_ctrl_and_redact "${description:-}" 200)
    if [[ -z "$display_name" ]]; then
        printf 'Display name is required\n' >&2
        return 2
    fi
    if [[ -z "$description" ]]; then
        printf 'Purpose/description is required\n' >&2
        return 2
    fi

    if ! files_validate_plain_text_file "$content_file" "$ARGUS_MAX_TEXT_FILE_BYTES"; then
        return 2
    fi

    state_validate_subdir "${ARGUS_HOME}/baselines" || return 1
    state_validate_subdir "${ARGUS_HOME}/monitored" || return 1

    local lockfile="${ARGUS_HOME}/run/reconcile_${file_id}.lock"
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        printf 'Lock busy for %s\n' "$file_id" >&2
        return 1
    fi

    local rc=0
    _files_register_imported_file_locked "$file_id" "$display_name" "$description" "$content_file" || rc=$?
    flock -u "$fd" || true
    eval "exec ${fd}>&-"
    return "$rc"
}

_files_register_imported_file_locked() {
    local file_id="$1"
    local display_name="$2"
    local description="$3"
    local content_file="$4"

    if [[ -n "${ARGUS_FILE_DESCRIPTIONS[$file_id]+x}" ]]; then
        printf 'Duplicate file name: %s is already registered\n' "$file_id" >&2
        return 3
    fi
    local existing_db
    existing_db=$(db_query_tsv "SELECT file_id FROM monitored_files WHERE file_id=$(db_hex "$file_id") OR basename=$(db_hex "$file_id") LIMIT 1;")
    if [[ -n "$existing_db" ]]; then
        printf 'Duplicate file name: %s is already registered\n' "$file_id" >&2
        return 3
    fi

    local baseline_path="${ARGUS_HOME}/baselines/${file_id}"
    local mon_path="${ARGUS_HOME}/monitored/${file_id}"
    if [[ -e "$baseline_path" || -L "$baseline_path" || -e "$mon_path" || -L "$mon_path" ]]; then
        printf 'Destination conflict: %s already exists in ARGUS storage\n' "$file_id" >&2
        return 3
    fi

    local stage_base="${ARGUS_HOME}/baselines/.${file_id}.add.$$"
    local stage_mon="${ARGUS_HOME}/monitored/.${file_id}.add.$$"
    rm -f "$stage_base" "$stage_mon"

    cp -- "$content_file" "$stage_base" && chmod 0600 "$stage_base" || { rm -f "$stage_base" "$stage_mon"; return 1; }
    cp -- "$content_file" "$stage_mon" && chmod 0600 "$stage_mon" || { rm -f "$stage_base" "$stage_mon"; return 1; }

    if ! state_validate_managed_path "$stage_base" || ! state_validate_managed_path "$stage_mon"; then
        rm -f "$stage_base" "$stage_mon"
        return 1
    fi

    local bhash mhash now_ms
    bhash=$(state_read_regular_file_fd "$stage_base" | sha256sum | awk '{print $1}')
    mhash=$(state_read_regular_file_fd "$stage_mon" | sha256sum | awk '{print $1}')
    if [[ -z "$bhash" || "$bhash" != "$mhash" ]]; then
        rm -f "$stage_base" "$stage_mon"
        return 1
    fi

    if ! mv -T -n "$stage_base" "$baseline_path" || [[ ! -f "$baseline_path" ]]; then
        rm -f "$stage_base" "$stage_mon" "$baseline_path"
        return 1
    fi
    if ! mv -T -n "$stage_mon" "$mon_path" || [[ ! -f "$mon_path" ]]; then
        rm -f "$stage_base" "$stage_mon" "$baseline_path" "$mon_path"
        return 1
    fi

    now_ms=$(argus_now_ms)
    if ! db_exec "
        INSERT INTO monitored_files(
            file_id, basename, display_name, description, origin, added_utc_ms,
            baseline_hash, current_hash, state, last_checked_ms, recovery_stage
        ) VALUES (
            $(db_hex "$file_id"), $(db_hex "$file_id"), $(db_hex "$display_name"), $(db_hex "$description"),
            'imported', $(db_int "$now_ms"), $(db_hex "$bhash"), $(db_hex "$bhash"), 'ok', $(db_int "$now_ms"), 'none'
        );
    "; then
        rm -f "$baseline_path" "$mon_path"
        return 1
    fi

    printf '%s\n' "$bhash"
    return 0
}

# Import a local file path directly (validating path, ownership, symlink, hard-link, and size).
files_import_local_path() {
    local src_path="$1"
    local file_id="$2"
    local display_name="$3"
    local description="$4"

    if [[ -z "$src_path" || -L "$src_path" || ! -e "$src_path" || ! -f "$src_path" ]]; then
        printf 'Invalid or symlinked source path: %s\n' "$src_path" >&2
        return 2
    fi
    if ! state_validate_managed_path "$src_path"; then
        return 2
    fi
    if ! files_validate_plain_text_file "$src_path" "$ARGUS_MAX_TEXT_FILE_BYTES"; then
        return 2
    fi
    files_register_imported_file "$file_id" "$display_name" "$description" "$src_path"
}

# On-demand read-only recovery verification against pinned baseline.
# Outputs TSV: checked_ms\tbaseline_hash\tobserved_hash\tmatches(1|0)\tresult_code\tresult_label\tcondition
files_verify_recovery() {
    local file_id="$1"
    state_resolve_file_id "$file_id" >/dev/null 2>&1 || return 2

    local lockfile="${ARGUS_HOME}/run/reconcile_${file_id}.lock"
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        return 1
    fi

    local rc=0
    _files_verify_recovery_locked "$file_id" || rc=$?
    flock -u "$fd" || true
    eval "exec ${fd}>&-"
    return "$rc"
}

_files_verify_recovery_locked() {
    local file_id="$1"
    local baseline_path="${ARGUS_HOME}/baselines/${file_id}"
    local mon_path="${ARGUS_HOME}/monitored/${file_id}"

    state_validate_managed_path "$baseline_path" || return 1
    local pinned_bhash actual_bhash prev_state prev_stage
    IFS=$'\t' read -r pinned_bhash prev_state prev_stage < <(
        db_query_tsv "SELECT baseline_hash, state, recovery_stage FROM monitored_files WHERE file_id=$(db_hex "$file_id") LIMIT 1;"
    )
    actual_bhash=$(state_read_regular_file_fd "$baseline_path" | sha256sum | awk '{print $1}') || return 1
    if [[ -n "$pinned_bhash" && "$actual_bhash" != "$pinned_bhash" ]]; then
        argus_log ERROR "Baseline hash mismatch during verify on ${file_id}"
        return 1
    fi

    local now_ms observed_hash="" matches=0 result_code="" result_label="" condition=""
    local new_state="$prev_state" new_stage="$prev_stage"
    now_ms=$(argus_now_ms)

    if [[ -L "$mon_path" ]]; then
        observed_hash="SYMLINK_REJECTED"
        condition="symlink"
        result_code="symlink"
        result_label="Symlink rejected at monitored path."
        new_state="modified"
        new_stage="diverged"
    elif [[ ! -e "$mon_path" ]]; then
        observed_hash="MISSING"
        condition="missing"
        result_code="missing"
        result_label="File is missing from monitored directory."
        new_state="missing"
        new_stage="diverged"
    elif ! state_validate_managed_path "$mon_path" 2>/dev/null; then
        observed_hash="INVALID_FILE_TYPE"
        condition="invalid"
        result_code="invalid"
        result_label="Non-regular, wrong-owner, or hard-linked file rejected."
        new_state="modified"
        new_stage="diverged"
    else
        observed_hash=$(state_read_regular_file_fd "$mon_path" | sha256sum | awk '{print $1}') || return 1
        if [[ "$observed_hash" == "$actual_bhash" ]]; then
            matches=1
            condition="ok"
            if [[ "$prev_state" == "restored" || "$prev_stage" == "verified" ]]; then
                result_code="recovery_verified"
                result_label="Recovery verified."
                new_state="restored"
                new_stage="verified"
            else
                result_code="matches_baseline"
                result_label="Matches baseline."
                new_state="ok"
                new_stage="none"
            fi
        else
            condition="modified"
            result_code="modified"
            if [[ "$prev_state" == "restored" || "$prev_stage" == "verified" ]]; then
                result_label="File changed again — SHA-256 does not match baseline."
            else
                result_label="Modified — SHA-256 does not match baseline."
            fi
            new_state="modified"
            new_stage="diverged"
        fi
    fi

    local db_cur_hash="$observed_hash"
    [[ "$condition" == "missing" ]] && db_cur_hash=""
    db_exec "
        UPDATE monitored_files SET
            current_hash=$(db_nullable_hex "$db_cur_hash"),
            state=$(db_hex "$new_state"),
            recovery_stage=$(db_hex "$new_stage"),
            last_checked_ms=$(db_int "$now_ms"),
            last_verified_ms=$(db_int "$now_ms"),
            last_verify_result=$(db_hex "$result_label"),
            last_verify_hash=$(db_hex "$observed_hash")
        WHERE file_id=$(db_hex "$file_id");
    "

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$now_ms" "$actual_bhash" "$observed_hash" "$matches" "$result_code" "$result_label" "$condition"
}
