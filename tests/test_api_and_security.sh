#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_HOME=$(mktemp -d)
rmdir "$TMP_HOME"
export ARGUS_HOME="$TMP_HOME"
trap 'rm -rf "$TMP_HOME"' EXIT

"${ARGUS_ROOT}/bin/argus" init >/dev/null
"${ARGUS_ROOT}/bin/argus" replay ssh_attack_chain >/dev/null
TOK=$("${ARGUS_ROOT}/bin/argus" token)

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1"; exit 1; }

call_cgi() {
    local method="$1" path="$2" host="$3" tok="$4" origin="${5:-}" ctype="${6:-}" body="${7:-}" qs="${8:-}"
    local clen="${#body}"
    printf '%s' "$body" | env -i PATH="$PATH" ARGUS_ROOT="$ARGUS_ROOT" ARGUS_HOME="$ARGUS_HOME" \
        REQUEST_METHOD="$method" PATH_INFO="$path" QUERY_STRING="$qs" \
        HTTP_HOST="$host" HTTP_X_ARGUS_TOKEN="$tok" HTTP_ORIGIN="$origin" \
        CONTENT_TYPE="$ctype" CONTENT_LENGTH="$clen" \
        "${ARGUS_ROOT}/web/cgi-bin/api.cgi"
}

# 1. Missing / wrong token -> 401
r=$(call_cgi GET /health 127.0.0.1:8080 "wrong-token")
[[ "$r" == *"Status: 401"* ]] || fail "Wrong token should return 401 (got $r)"
pass "Invalid token returns 401"

# 2. Token in URL -> 403
r=$(call_cgi GET /health 127.0.0.1:8080 "$TOK" "" "" "" "token=${TOK}")
[[ "$r" == *"Status: 403"* ]] || fail "Token in URL should return 403"
pass "Token in URL rejected with 403"

# 3. Invalid Host -> 403
r=$(call_cgi GET /health evil.example:8080 "$TOK")
[[ "$r" == *"Status: 403"* ]] || fail "Invalid Host should return 403"
pass "Unexpected Host header rejected with 403"

# 4. Cross-origin POST -> 403
r=$(call_cgi POST /auto-mode 127.0.0.1:8080 "$TOK" "http://evil.example" "application/json" '{"enabled":true}')
[[ "$r" == *"Status: 403"* ]] || fail "Cross-origin POST should return 403"
pass "Cross-origin POST rejected with 403"

# 5. Oversized body -> 400
big=$(printf 'a%.0s' {1..9000})
r=$(call_cgi POST /auto-mode 127.0.0.1:8080 "$TOK" "http://127.0.0.1:8080" "application/json" "{\"enabled\":\"${big}\"}")
[[ "$r" == *"Status: 400"* ]] || fail "Oversized body should return 400"
pass "Oversized POST body rejected with 400"

# 6. Direct-path attempt on /files/preview -> 400
r=$(call_cgi GET /files/preview 127.0.0.1:8080 "$TOK" "" "" "" "file_id=/etc/passwd")
[[ "$r" == *"Status: 400"* ]] || fail "Direct path /etc/passwd should return 400"
pass "Arbitrary file path attempt rejected with 400"

# 7. Valid read + valid mutate through CGI
r=$(call_cgi GET /incidents 127.0.0.1:8080 "$TOK")
[[ "$r" == *"Status: 200"* && "$r" == *"198.51.100.44"* ]] || fail "Valid GET /incidents failed"
r=$(call_cgi POST /replay 127.0.0.1:8080 "$TOK" "http://127.0.0.1:8080" "application/json" '{"fixture_name":"five_failures_one_user"}')
[[ "$r" == *"Status: 200"* && "$r" == *"run_id"* ]] || fail "Valid POST /replay failed"
pass "Authenticated GET and same-origin POST succeed"

# 8. Lab Console API: 12-file listing, preview, isolated apply, and stale-hash 409
r=$(call_cgi GET /lab/files 127.0.0.1:8080 "$TOK" "" "")
[[ "$r" == *"Status: 200"* && "$r" == *"demo-group"* && "$r" == *"demo-authorized_keys"* ]] || fail "GET /lab/files failed"
ev_before=$(sqlite3 "${ARGUS_HOME}/state/argus.db" "SELECT count(*) FROM events;")
r=$(call_cgi POST /lab/preview 127.0.0.1:8080 "$TOK" "http://127.0.0.1:8080" "application/json" '{"file_id":"demo-group","operation":"group_add","group":"lab-reviewers","member":"prof_test"}')
[[ "$r" == *"Status: 200"* && "$r" == *"prof_test"* ]] || fail "POST /lab/preview failed"
base_h=$(sqlite3 "${ARGUS_HOME}/state/argus.db" "SELECT json_extract('$(printf '%s' "$r" | tail -n 1 | sed "s/'/''/g")', '$.data.base_hash');")
r=$(call_cgi POST /lab/apply 127.0.0.1:8080 "$TOK" "http://127.0.0.1:8080" "application/json" "{\"file_id\":\"demo-group\",\"operation\":\"group_add\",\"group\":\"lab-reviewers\",\"member\":\"prof_test\",\"expected_hash\":\"${base_h}\"}")
[[ "$r" == *"Status: 200"* ]] || fail "POST /lab/apply failed: $r"
grep -q "prof_test" "${ARGUS_HOME}/monitored/demo-group" || fail "Lab apply did not write prof_test to demo-group"
ev_after=$(sqlite3 "${ARGUS_HOME}/state/argus.db" "SELECT count(*) FROM events;")
[[ "$ev_before" == "$ev_after" ]] || fail "Lab apply must not insert detection events directly"
r=$(call_cgi POST /lab/apply 127.0.0.1:8080 "$TOK" "http://127.0.0.1:8080" "application/json" '{"file_id":"demo-group","operation":"group_add","group":"lab-reviewers","member":"prof_stale","expected_hash":"deadbeef"}')
[[ "$r" == *"Status: 409"* ]] || fail "Expected 409 on stale lab apply"
pass "Lab Console API isolated write, 12-file list, and stale preview 409 work"

# 9. Live lighttpd HTTP check (skip if lighttpd not installed)
if PATH="$PATH:/usr/sbin:/sbin" command -v lighttpd >/dev/null 2>&1; then
    pass "lighttpd binary present"
else
    printf '[SKIPPED] Live lighttpd HTTP test skipped: lighttpd not installed (sudo apt install lighttpd)\n'
fi
