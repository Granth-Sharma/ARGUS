#!/usr/bin/env bash
# JSON helpers for ARGUS (uses jq if available, with sqlite3/Bash fallback)

ARGUS_HAS_JQ=0
if command -v jq >/dev/null 2>&1; then
    ARGUS_HAS_JQ=1
fi

json_escape() {
    local s="${1:-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '"%s"' "$s"
}

json_nullable_str() {
    local s="${1:-}"
    if [[ -z "$s" || "$s" == "__NULL__" ]]; then
        printf 'null'
    else
        json_escape "$s"
    fi
}

json_get_str() {
    local json_input="$1"
    local key_path="$2"
    if (( ARGUS_HAS_JQ == 1 )); then
        printf '%s' "$json_input" | jq -r "${key_path} // empty" 2>/dev/null
    else
        local hex
        hex=$(printf '%s' "$json_input" | od -An -tx1 -v | tr -d ' \n')
        sqlite3 -noheader -batch :memory: "SELECT coalesce(json_extract(CAST(X'${hex}' AS TEXT), '\$${key_path}'), '');" 2>/dev/null
    fi
}

# Extract a JSON string while preserving any trailing newline characters.
json_get_str_exact() {
    local json_input="$1"
    local key_path="$2"
    local out=""
    if (( ARGUS_HAS_JQ == 1 )); then
        out=$(printf '%s' "$json_input" | jq -r "(${key_path} // \"\") | tostring + \"__ARGUS_END__\"" 2>/dev/null) || out="__ARGUS_END__"
    else
        local hex
        hex=$(printf '%s' "$json_input" | od -An -tx1 -v | tr -d ' \n')
        out=$(sqlite3 -noheader -batch :memory: "SELECT coalesce(CAST(json_extract(CAST(X'${hex}' AS TEXT), '\$${key_path}') AS TEXT), '') || '__ARGUS_END__';" 2>/dev/null) || out="__ARGUS_END__"
    fi
    printf '%s' "${out%__ARGUS_END__}"
}

# Write a JSON string value directly to a file, preserving NUL bytes, control chars, and trailing newlines.
json_write_str_to_file() {
    local json_input="$1"
    local key_path="$2"
    local out_file="$3"
    if (( ARGUS_HAS_JQ == 1 )); then
        printf '%s' "$json_input" | jq -j "(${key_path} // \"\") | tostring" > "$out_file" 2>/dev/null
    else
        if command -v python3 >/dev/null 2>&1; then
            printf '%s' "$json_input" | python3 -c 'import json,sys; d=json.load(sys.stdin); k=sys.argv[1].lstrip("."); v=d.get(k,""); sys.stdout.buffer.write((v if isinstance(v,str) else str(v)).encode("utf-8"))' "$key_path" > "$out_file" 2>/dev/null
        else
            json_get_str_exact "$json_input" "$key_path" > "$out_file"
        fi
    fi
}

json_is_valid() {
    local json_input="$1"
    if (( ARGUS_HAS_JQ == 1 )); then
        printf '%s' "$json_input" | jq -e . >/dev/null 2>&1
    else
        local hex
        hex=$(printf '%s' "$json_input" | od -An -tx1 -v | tr -d ' \n')
        sqlite3 -noheader -batch :memory: "SELECT json_valid(CAST(X'${hex}' AS TEXT));" 2>/dev/null | grep -qx '1'
    fi
}
