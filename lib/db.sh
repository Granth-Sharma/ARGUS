#!/usr/bin/env bash
# SQLite persistence layer for ARGUS.
# All untrusted strings are passed as hex-encoded UTF-8 literals: CAST(X'...' AS TEXT).

db_hex() {
    local val="${1:-}"
    if [[ -z "$val" ]]; then
        printf "CAST(X'' AS TEXT)"
        return 0
    fi
    local hex
    hex=$(printf '%s' "$val" | od -An -tx1 -v | tr -d ' \n')
    printf "CAST(X'%s' AS TEXT)" "$hex"
}

db_nullable_hex() {
    local val="${1:-}"
    if [[ -z "$val" || "$val" == "__NULL__" ]]; then
        printf 'NULL'
    else
        db_hex "$val"
    fi
}

db_int() {
    local val="${1:-0}"
    if [[ "$val" =~ ^-?[0-9]+$ ]]; then
        printf '%s' "$val"
    else
        printf '0'
    fi
}

db_exec() {
    local sql="$1"
    sqlite3 -batch "$ARGUS_DB" <<SQL
.output /dev/null
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
.output stdout
${sql}
SQL
}

db_query_tsv() {
    local sql="$1"
    sqlite3 -batch -noheader -separator $'\t' "$ARGUS_DB" <<SQL
.output /dev/null
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
.output stdout
${sql}
SQL
}

db_query_json() {
    local sql="$1"
    sqlite3 -batch -json "$ARGUS_DB" <<SQL
.output /dev/null
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
.output stdout
${sql}
SQL
}

db_ensure_column() {
    local table="$1" col="$2" def="$3"
    local exists
    exists=$(db_query_tsv "SELECT 1 FROM pragma_table_info($(db_hex "$table")) WHERE name=$(db_hex "$col") LIMIT 1;")
    if [[ -z "$exists" ]]; then
        db_exec "ALTER TABLE ${table} ADD COLUMN ${col} ${def};"
    fi
}

db_migrate_schema() {
    db_ensure_column "runs" "history_scope" "TEXT NOT NULL DEFAULT ''"
    db_ensure_column "monitored_files" "display_name" "TEXT"
    db_ensure_column "monitored_files" "description" "TEXT"
    db_ensure_column "monitored_files" "origin" "TEXT NOT NULL DEFAULT 'manifest'"
    db_ensure_column "monitored_files" "added_utc_ms" "INTEGER"
    db_ensure_column "monitored_files" "last_verified_ms" "INTEGER"
    db_ensure_column "monitored_files" "last_verify_result" "TEXT"
    db_ensure_column "monitored_files" "last_verify_hash" "TEXT"

    db_exec "
        UPDATE runs
        SET history_scope = CASE WHEN mode='live' THEN 'live' ELSE run_id END
        WHERE history_scope IS NULL OR history_scope = '';

        INSERT OR IGNORE INTO ip_reputation_history(history_scope, source_ip, incident_id, event_time_ms, created_utc_ms)
        SELECT 'live', i.source_ip, i.incident_id, i.last_seen_ms, i.created_utc_ms
        FROM incidents i
        JOIN runs r ON r.run_id = i.run_id
        WHERE r.mode = 'live'
          AND i.category = 'auth'
          AND i.source_ip IS NOT NULL
          AND i.source_ip != ''
          AND i.source_ip NOT LIKE '127.%';

        INSERT OR IGNORE INTO schema_migrations(version, applied_utc_ms)
        VALUES (2, strftime('%s','now') * 1000);
    "
}

db_init_schema() {
    local schema_file="${ARGUS_ROOT}/config/schema.sql"
    [[ -f "$schema_file" ]] || return 1
    sqlite3 -batch "$ARGUS_DB" < "$schema_file" >/dev/null
    db_migrate_schema
}
