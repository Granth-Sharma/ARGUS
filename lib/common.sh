#!/usr/bin/env bash
# Common utilities for ARGUS (Bash 5)

umask 077

ARGUS_ROOT="${ARGUS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ARGUS_HOME="${ARGUS_HOME:-${HOME}/argus-lab}"

ARGUS_DB="${ARGUS_HOME}/state/argus.db"
ARGUS_TOKEN_FILE="${ARGUS_HOME}/state/operator.token"
ARGUS_INSTALL_MARKER="${ARGUS_HOME}/.argus-install"
ARGUS_ALERT_LOG="${ARGUS_HOME}/logs/alerts.log"
ARGUS_APP_LOG="${ARGUS_HOME}/logs/argus.log"

argus_now_ms() {
    local ts
    ts=$(date +%s%3N 2>/dev/null || true)
    if [[ "$ts" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$ts"
    else
        printf '%s000\n' "$(date +%s)"
    fi
}

argus_format_ts_ms() {
    local ms="${1:-0}"
    local sec=$((ms / 1000))
    local rem=$((ms % 1000))
    date -u -d "@${sec}" "+%Y-%m-%dT%H:%M:%S.$(printf '%03d' "$rem")Z" 2>/dev/null || printf '%sZ' "$ms"
}

argus_log() {
    local level="$1"
    shift
    local msg="$*"
    local ts
    ts=$(date -u "+%Y-%m-%dT%H:%M:%SZ")
    if [[ -d "${ARGUS_HOME}/logs" && ! -L "${ARGUS_HOME}/logs" ]]; then
        printf '%s [%s] %s\n' "$ts" "$level" "$msg" >> "${ARGUS_APP_LOG}" 2>/dev/null || true
    fi
    if [[ "${ARGUS_VERBOSE:-0}" == "1" || "$level" == "ERROR" ]]; then
        printf '%s [%s] %s\n' "$ts" "$level" "$msg" >&2
    fi
}

argus_alert_log() {
    local line="$1"
    local log_file="${ARGUS_ALERT_LOG}"
    if [[ -d "${ARGUS_HOME}/logs" && ! -L "${ARGUS_HOME}/logs" ]]; then
        printf '%s\n' "$line" >> "$log_file" 2>/dev/null || true
        # Bound alert log to last 2000 lines
        local count
        count=$(wc -l < "$log_file" 2>/dev/null || echo 0)
        if (( count > 2500 )); then
            local tmp="${log_file}.tmp.$$"
            tail -n 2000 "$log_file" > "$tmp" 2>/dev/null && mv -f "$tmp" "$log_file" || rm -f "$tmp"
        fi
    fi
}

argus_gen_id() {
    local prefix="${1:-id}"
    local rand
    rand=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    if [[ -z "$rand" ]]; then
        rand="$(printf '%08x%08x' "$$" "$RANDOM$RANDOM")"
    fi
    printf '%s_%s_%s\n' "$prefix" "$(argus_now_ms)" "${rand:0:12}"
}

argus_gen_token_hex() {
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
}

argus_strip_ctrl_and_redact() {
    local input="${1:-}"
    local max_len="${2:-512}"
    # Replace control chars/newlines/tabs with single space
    local clean
    clean=$(printf '%s' "$input" | tr '\r\n\t\000-\037\177' ' ' | sed -E 's/  +/ /g; s/^ //; s/ $//')
    # Redact password-like or token-like key=value / phrases
    clean=$(printf '%s' "$clean" | sed -E \
        -e 's/([Pp]assword|[Pp]asswd|[Tt]oken|[Ss]ecret|[Aa]pi_?[Kk]ey)[=: ]+[^ ;,"'\'']+/\1=[REDACTED]/g' \
        -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^ ;,"'\'']+/\1[REDACTED]/Ig')
    if (( ${#clean} > max_len )); then
        clean="${clean:0:$((max_len - 3))}..."
    fi
    printf '%s' "$clean"
}

argus_is_valid_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets=($ip)
    local o
    for o in "${octets[@]}"; do
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

argus_is_loopback_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^127\. ]]
}

argus_is_valid_id() {
    local val="${1:-}"
    [[ "$val" =~ ^[a-zA-Z0-9._-]{1,80}$ ]]
}

argus_is_valid_basename() {
    local val="${1:-}"
    [[ "$val" =~ ^[a-zA-Z0-9._-]{1,64}$ ]] && [[ "$val" != "." && "$val" != ".." ]]
}

argus_is_valid_added_filename() {
    local val="${1:-}"
    [[ "$val" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]] && [[ "$val" != *".."* ]]
}

argus_proc_start_ticks() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -r "/proc/${pid}/stat" ]] || return 1
    # Field 22 in /proc/<pid>/stat is starttime; comm (field 2) may contain spaces inside ()
    local stat_line after_comm
    stat_line=$(cat "/proc/${pid}/stat" 2>/dev/null) || return 1
    after_comm="${stat_line##*) }"
    local -a fields=($after_comm)
    # after_comm starts at field 3 (index 0), so field 22 is index 19
    local ticks="${fields[19]:-}"
    [[ "$ticks" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$ticks"
}

argus_write_pidfile() {
    local pidfile="$1"
    local pid="$2"
    local ticks
    ticks=$(argus_proc_start_ticks "$pid") || ticks="0"
    printf '%s:%s\n' "$pid" "$ticks" > "$pidfile"
}

argus_check_pidfile() {
    local pidfile="$1"
    [[ -f "$pidfile" && ! -L "$pidfile" ]] || return 1
    local content pid expected_ticks actual_ticks
    content=$(cat "$pidfile" 2>/dev/null) || return 1
    pid="${content%%:*}"
    expected_ticks="${content#*:}"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    actual_ticks=$(argus_proc_start_ticks "$pid" 2>/dev/null) || return 1
    [[ "$expected_ticks" == "$actual_ticks" ]] || return 1
    printf '%s\n' "$pid"
}

argus_stop_pidfile() {
    local pidfile="$1"
    local name="${2:-worker}"
    local pid
    if pid=$(argus_check_pidfile "$pidfile"); then
        kill -TERM "$pid" 2>/dev/null || true
        local i=0
        while (( i < 20 )); do
            if ! kill -0 "$pid" 2>/dev/null; then
                rm -f "$pidfile"
                return 0
            fi
            sleep 0.1
            i=$((i + 1))
        done
        kill -KILL "$pid" 2>/dev/null || true
        rm -f "$pidfile"
    else
        rm -f "$pidfile" 2>/dev/null || true
    fi
}

argus_with_lock() {
    local lockfile="$1"
    shift
    local fd
    exec {fd}>"$lockfile" || return 1
    if ! flock -w 5 "$fd"; then
        eval "exec ${fd}>&-"
        return 1
    fi
    local rc=0
    "$@" || rc=$?
    flock -u "$fd" || true
    eval "exec ${fd}>&-"
    return "$rc"
}
