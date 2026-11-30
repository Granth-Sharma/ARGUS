#!/usr/bin/env bash
# Runtime CLI commands: start, stop, netlab, demo, test

cmd_netlab() {
    local sub="${1:-status}"
    config_load "${ARGUS_ROOT}/config/argus.conf"
    state_init >/dev/null
    case "$sub" in
        start)
            if argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                printf 'Netlab worker already running.\n'
                return 0
            fi
            "${ARGUS_ROOT}/sensors/netlab_worker.sh" >> "${ARGUS_HOME}/logs/netlab.log" 2>&1 &
            sleep 1
            if argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                printf 'Netlab worker started (192.0.2.10:2222).\n'
            else
                printf 'Netlab worker unavailable on this kernel/environment (see %s/logs/netlab.log).\n' "$ARGUS_HOME" >&2
                return 1
            fi
            ;;
        stop)
            argus_stop_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" "netlab_worker"
            printf 'Netlab worker stopped.\n'
            ;;
        *)
            printf 'Usage: argus netlab <start|stop>\n' >&2
            return 1
            ;;
    esac
}

cmd_start() {
    config_load "${ARGUS_ROOT}/config/argus.conf"
    state_init >/dev/null
    state_ensure_live_run >/dev/null

    local port="${ARGUS_CFG[web_bind_port]:-8080}"

    # 1. Start lighttpd if installed and not already running
    if argus_check_pidfile "${ARGUS_HOME}/run/lighttpd.pid" >/dev/null 2>&1; then
        printf 'Web console already running on http://127.0.0.1:%s\n' "$port"
    elif PATH="$PATH:/usr/sbin:/sbin" command -v lighttpd >/dev/null 2>&1; then
        # Check if port is already occupied by another process
        if (echo >/dev/tcp/127.0.0.1/"$port") 2>/dev/null; then
            printf 'Error: port 127.0.0.1:%s is already in use.\n' "$port" >&2
            return 1
        fi
        local lconf="${ARGUS_HOME}/run/lighttpd.conf"
        local lpid="${ARGUS_HOME}/run/lighttpd.pid"
        local lerr="${ARGUS_HOME}/logs/lighttpd-error.log"
        sed -e "s|__WEB_ROOT__|${ARGUS_ROOT}/web|g" \
            -e "s|__PORT__|${port}|g" \
            -e "s|__PID_FILE__|${lpid}|g" \
            -e "s|__ERROR_LOG__|${lerr}|g" \
            -e "s|__ARGUS_ROOT__|${ARGUS_ROOT}|g" \
            -e "s|__ARGUS_HOME__|${ARGUS_HOME}|g" \
            "${ARGUS_ROOT}/config/lighttpd.conf.in" > "$lconf"
        chmod 0600 "$lconf"
        PATH="$PATH:/usr/sbin:/sbin" lighttpd -f "$lconf"
        sleep 0.4
        if [[ -f "$lpid" ]]; then
            local lp
            lp=$(cat "$lpid")
            argus_write_pidfile "$lpid" "$lp"
            printf 'Web console started: http://127.0.0.1:%s\n' "$port"
        fi
    else
        printf 'Web console skipped: lighttpd not installed (install: sudo apt install lighttpd)\n'
    fi

    # 2. Start file watcher
    if ! argus_check_pidfile "${ARGUS_HOME}/run/file_watcher.pid" >/dev/null 2>&1; then
        setsid -f "${ARGUS_ROOT}/sensors/file_watcher.sh" </dev/null >> "${ARGUS_HOME}/logs/file_watcher.log" 2>&1
        sleep 0.3
        printf 'File watcher launched.\n'
    fi

    # 3. Start journal collector
    if ! argus_check_pidfile "${ARGUS_HOME}/run/journal_collector.pid" >/dev/null 2>&1; then
        setsid -f "${ARGUS_ROOT}/sensors/journal_collector.sh" </dev/null >> "${ARGUS_HOME}/logs/journal.log" 2>&1
        printf 'Journal collector launched.\n'
    fi

    # 4. Start netlab worker (best-effort; fails closed if unsupported)
    if ! argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
        setsid -f "${ARGUS_ROOT}/sensors/netlab_worker.sh" </dev/null >> "${ARGUS_HOME}/logs/netlab.log" 2>&1
        sleep 0.5
        if argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
            printf 'Netlab worker & SSH decoy started (192.0.2.10:2222).\n'
        else
            printf 'Netlab worker unavailable on this host (other features remain active).\n'
        fi
    fi
}

cmd_stop() {
    config_load "${ARGUS_ROOT}/config/argus.conf"
    local svc
    for svc in lighttpd file_watcher journal_collector netlab_worker; do
        argus_stop_pidfile "${ARGUS_HOME}/run/${svc}.pid" "$svc"
    done
    printf 'ARGUS processes stopped. Evidence, baselines, and DB preserved at %s\n' "$ARGUS_HOME"
}

_demo_send_probe() {
    local qdir="${ARGUS_HOME}/run/action_queue"
    mkdir -p -m 0700 "$qdir"
    rm -f "${qdir}/probe.res"
    touch "${qdir}/probe.req"
    local i=0
    while (( i < 20 )); do
        if [[ -f "${qdir}/probe.res" ]]; then
            cat "${qdir}/probe.res"
            rm -f "${qdir}/probe.res"
            return 0
        fi
        sleep 0.2
        i=$((i + 1))
    done
    return 1
}

cmd_demo() {
    local sub="${1:-}"
    shift || true
    config_load "${ARGUS_ROOT}/config/argus.conf"
    state_init >/dev/null

    case "$sub" in
        touch-file)
            local target="${ARGUS_HOME}/monitored/demo-app.conf"
            state_validate_managed_path "$target" || { printf 'Target validation failed\n' >&2; return 1; }
            printf '\n# demo modification at %s\nallow_debug_endpoints=true\n' "$(date -u "+%Y-%m-%dT%H:%M:%SZ")" >> "$target"
            if ! argus_check_pidfile "${ARGUS_HOME}/run/file_watcher.pid" >/dev/null 2>&1; then
                local rid
                rid=$(state_ensure_live_run)
                files_reconcile_one "demo-app.conf" 1 "$rid" "demo_touch"
            fi
            printf 'Modified %s (demo-app.conf). Check File Integrity and Incidents.\n' "$target"
            ;;

        probe)
            if ! argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                printf 'Netlab worker is not running. Start with: argus netlab start\n' >&2
                return 1
            fi
            local res
            res=$(_demo_send_probe) || { printf 'Probe timed out\n' >&2; return 1; }
            local rc="${res%%$'\t'*}"
            local out="${res#*$'\t'}"
            printf 'Probe rc=%s banner=%s\n' "$rc" "$out"
            ;;

        exercise)
            local emode="${1:-manual}"
            if [[ "$emode" != "manual" && "$emode" != "auto" ]]; then
                printf 'Usage: argus demo exercise <manual|auto>\n' >&2
                return 1
            fi
            if ! argus_check_pidfile "${ARGUS_HOME}/run/netlab_worker.pid" >/dev/null 2>&1; then
                printf 'Netlab worker is not running. Cannot run live-lab exercise.\n' >&2
                return 1
            fi

            if [[ "$emode" == "auto" ]]; then
                local auto_val
                auto_val=$(db_query_tsv "SELECT coalesce((SELECT value FROM runtime_settings WHERE key='auto_containment'),'0');")
                if [[ "$auto_val" != "1" ]]; then
                    printf 'Auto-containment is OFF. Enable it on the dashboard first.\n' >&2
                    return 1
                fi
                printf 'Confirm running AUTO containment exercise in rootless lab? [y/N]: '
                local ans
                read -r ans
                [[ "$ans" == "y" || "$ans" == "Y" ]] || { printf 'Cancelled.\n'; return 1; }
            fi

            # 1. Verify baseline connectivity BEFORE arming (stays outside exercise scoring window)
            local pre_res
            pre_res=$(_demo_send_probe) || { printf 'Baseline probe failed\n' >&2; return 1; }
            local pre_rc="${pre_res%%$'\t'*}"
            if [[ "$pre_rc" != "0" ]]; then
                printf 'Baseline connectivity check failed (rc=%s)\n' "$pre_rc" >&2
                return 1
            fi
            printf 'Baseline connectivity verified (rc=0).\n'

            # 2. Create isolated exercise run and arm decoy for 120s
            local now_ms exp_ms run_id run_mode label
            now_ms=$(argus_now_ms)
            exp_ms=$((now_ms + ARGUS_CFG[exercise_arm_ttl_ms]))
            run_mode="exercise_${emode}"
            label="Lab exercise / mixed evidence (${emode})"
            run_id=$(argus_gen_id "run_ex")

            cleanup_arm() {
                db_exec "DELETE FROM runtime_settings WHERE key IN ('armed_exercise_run_id', 'armed_exercise_expires_ms');" 2>/dev/null || true
            }
            trap cleanup_arm EXIT INT TERM

            db_exec "
                INSERT INTO runs(run_id, mode, label, started_utc_ms, status, rule_version)
                VALUES ($(db_hex "$run_id"), $(db_hex "$run_mode"), $(db_hex "$label"), $(db_int "$now_ms"), 'active', $(db_hex "${ARGUS_CFG[rule_version]}"));
                INSERT INTO runtime_settings(key, value, updated_utc_ms) VALUES ('armed_exercise_run_id', $(db_hex "$run_id"), $(db_int "$now_ms"))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_utc_ms=excluded.updated_utc_ms;
                INSERT INTO runtime_settings(key, value, updated_utc_ms) VALUES ('armed_exercise_expires_ms', $(db_hex "$exp_ms"), $(db_int "$now_ms"))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_utc_ms=excluded.updated_utc_ms;
            "

            # 3. Ingest 5 generated SSH-format failures across 3 accounts + 1 success (provenance='generated_exercise')
            local host
            host=$(hostname -s 2>/dev/null || echo "kali-lab")
            local -a users=("root" "admin" "deploy" "root" "postgres")
            local i=0
            for u in "${users[@]}"; do
                i=$((i + 1))
                normalize_and_insert_event "$run_id" "$run_mode" "generated_exercise" "$((now_ms - 5000 + i * 500))" "journal" "$host" "auth_failure" "192.0.2.20" "$u" "" "ex_fail_${i}" "Generated exercise SSH failure for ${u} from 192.0.2.20" >/dev/null
            done
            normalize_and_insert_event "$run_id" "$run_mode" "generated_exercise" "$((now_ms - 1000))" "journal" "$host" "auth_success" "192.0.2.20" "deploy" "" "ex_succ_1" "Generated exercise SSH success for deploy from 192.0.2.20" >/dev/null
            correlate_auth_source "$run_id" "$host" "192.0.2.20"

            # 4. Trigger one real decoy probe from 192.0.2.20 -> 192.0.2.10:2222
            _demo_send_probe >/dev/null || true
            cleanup_arm
            trap - EXIT INT TERM

            printf 'Exercise run %s completed (%s).\n' "$run_id" "$label"
            ;;

        *)
            printf 'Usage: argus demo <touch-file|probe|exercise manual|exercise auto>\n' >&2
            return 1
            ;;
    esac
}

cmd_test() {
    exec "${ARGUS_ROOT}/tests/run_all.sh"
}
