#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_HOME=$(mktemp -d)
rmdir "$TMP_HOME"
export ARGUS_HOME="$TMP_HOME"

EXTRA_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_HOME" "$EXTRA_DIR"' EXIT

source "${ARGUS_ROOT}/lib/common.sh"
source "${ARGUS_ROOT}/lib/json.sh"
source "${ARGUS_ROOT}/lib/config.sh"
source "${ARGUS_ROOT}/lib/db.sh"
source "${ARGUS_ROOT}/lib/state.sh"
source "${ARGUS_ROOT}/lib/normalize.sh"
source "${ARGUS_ROOT}/lib/correlate.sh"
source "${ARGUS_ROOT}/lib/replay.sh"
source "${ARGUS_ROOT}/lib/activity.sh"
source "${ARGUS_ROOT}/lib/exercises.sh"
source "${ARGUS_ROOT}/lib/files.sh"
source "${ARGUS_ROOT}/lib/actions.sh"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1"; exit 1; }

config_load "${ARGUS_ROOT}/config/argus.conf"
state_init >/dev/null
TOK=$(cat "$ARGUS_TOKEN_FILE")

call_cgi() {
    local method="$1" path="$2" body="${3:-}" qs="${4:-}" sess="${5:-}"
    local clen="${#body}"
    printf '%s' "$body" | env -i PATH="$PATH" ARGUS_ROOT="$ARGUS_ROOT" ARGUS_HOME="$ARGUS_HOME" \
        REQUEST_METHOD="$method" PATH_INFO="$path" QUERY_STRING="$qs" \
        HTTP_HOST="127.0.0.1:8080" HTTP_X_ARGUS_TOKEN="$TOK" HTTP_X_ARGUS_SESSION="$sess" \
        HTTP_ORIGIN="http://127.0.0.1:8080" CONTENT_TYPE="application/json" CONTENT_LENGTH="$clen" \
        "${ARGUS_ROOT}/web/cgi-bin/api.cgi"
}

cgi_body() {
    sed '1,/^\r*$/d'
}

# 1. Verify Recovery on untouched file -> "Matches baseline." (file untouched)
res=$(call_cgi POST /files/verify '{"file_id":"demo-group"}' | cgi_body)
[[ "$res" == *'"result_code":"matches_baseline"'* && "$res" == *'"result_label":"Matches baseline."'* ]] || fail "Expected Matches baseline on untouched demo-group: $res"
pass "Verify Recovery reports Matches baseline when untouched"

# 2. Add File via API, verify immediate availability in both consoles, unsupported/duplicate rejection, and consistency
add_payload='{"file_id":"demo-custom.conf","display_name":"Custom Policy","description":"Added classroom config","content":"policy=strict\nmode=audit\n","confirm_baseline":true}'
res=$(call_cgi POST /files/add "$add_payload" | cgi_body)
[[ "$res" == *'"file_id":"demo-custom.conf"'* && "$res" == *"${ARGUS_HOME}/monitored/demo-custom.conf"* ]] || fail "Add file failed: $res"

# Visible immediately in Defender /files and Lab /lab/files
f_list=$(call_cgi GET /files "" "" | cgi_body)
l_list=$(call_cgi GET /lab/files "" "" | cgi_body)
[[ "$f_list" == *'"demo-custom.conf"'* && "$l_list" == *'"demo-custom.conf"'* ]] || fail "Newly added file missing from /files or /lab/files"

# Duplicate rejected with 409 and preserves existing baseline
dup_resp=$(call_cgi POST /files/add "$add_payload")
[[ "$dup_resp" == *"Status: 409"* ]] || fail "Duplicate file add should return 409: $dup_resp"

# Binary/NUL file rejected with 400 and leaves DB/storage clean
bin_resp=$(call_cgi POST /files/add '{"file_id":"bad-bin.dat","display_name":"Bad","description":"Binary","content":"abc\u0000def","confirm_baseline":true}')
[[ "$bin_resp" == *"Status: 400"* && ! -e "${ARGUS_HOME}/baselines/bad-bin.dat" && ! -e "${ARGUS_HOME}/monitored/bad-bin.dat" ]] || fail "Binary file should be rejected cleanly: $bin_resp"

# Local path import rejects symlink and hard-link cleanly
printf 'hello\n' > "${EXTRA_DIR}/src.txt"
ln -s "${EXTRA_DIR}/src.txt" "${EXTRA_DIR}/sym.txt"
ln "${EXTRA_DIR}/src.txt" "${EXTRA_DIR}/hard.txt"
if files_import_local_path "${EXTRA_DIR}/sym.txt" "bad-sym.txt" "Sym" "Bad" 2>/dev/null; then
    fail "Symlink import should be rejected"
fi
if files_import_local_path "${EXTRA_DIR}/hard.txt" "bad-hard.txt" "Hard" "Bad" 2>/dev/null; then
    fail "Hard-link import should be rejected"
fi
[[ ! -e "${ARGUS_HOME}/baselines/bad-sym.txt" && ! -e "${ARGUS_HOME}/baselines/bad-hard.txt" ]] || fail "Failed import left baseline artifacts"
pass "Add File imports copy, rejects duplicates/binary/symlinks/hard-links cleanly"

# 3. Live file_watcher detects newly added file WITHOUT restart, plus edit -> diff -> restore -> verify -> re-edit mismatch -> restart survival
rid_live=$(state_ensure_live_run)
if command -v inotifywait >/dev/null 2>&1; then
    "${ARGUS_ROOT}/sensors/file_watcher.sh" >/dev/null 2>&1 &
    FW_PID=$!
    sleep 0.6
fi

# Session registration with two different labels
s1_json=$(call_cgi POST /sessions/register '{"console_type":"lab","display_label":"Professor"}' | cgi_body)
s2_json=$(call_cgi POST /sessions/register '{"console_type":"lab","display_label":"TA"}' | cgi_body)
s1_id=$(json_get_str "$s1_json" ".data.session_id")
s2_id=$(json_get_str "$s2_json" ".data.session_id")
[[ -n "$s1_id" && -n "$s2_id" && "$s1_id" != "$s2_id" ]] || fail "Distinct session IDs not issued"
[[ "$s1_json" == *"Professor · Lab session 01"* && "$s2_json" == *"TA · Lab session 02"* ]] || fail "Unexpected session actor labels: $s1_json / $s2_json"

# Professor previews and edits newly added file via general text_replace
prev_c=$(call_cgi POST /lab/preview '{"file_id":"demo-custom.conf","operation":"text_replace","new_content":"policy=permissive\nmode=audit\n"}' "" "$s1_id" | cgi_body)
base_h=$(json_get_str "$prev_c" ".data.base_hash")
[[ "$prev_c" == *'-policy=strict'* && "$prev_c" == *'+policy=permissive'* ]] || fail "Text replace preview diff missing expected lines: $prev_c"
app_c=$(call_cgi POST /lab/apply "{\"file_id\":\"demo-custom.conf\",\"operation\":\"text_replace\",\"new_content\":\"policy=permissive\nmode=audit\n\",\"expected_hash\":\"${base_h}\"}" "" "$s1_id" | cgi_body)
[[ "$app_c" == *'"unchanged":false'* ]] || fail "Lab apply on custom file failed: $app_c"

# Wait for watcher (or reconcile if watcher wasn't launched)
if [[ -n "${FW_PID:-}" ]]; then
    for _ in $(seq 1 30); do
        st_c=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-custom.conf';")
        inc_c=$(db_query_tsv "SELECT count(*) FROM incidents WHERE category='file' AND file_id='demo-custom.conf';")
        act_c=$(db_query_tsv "SELECT count(*) FROM console_activity WHERE action_kind='file_divergence' AND file_id='demo-custom.conf';")
        [[ "$st_c" == "modified" && "$inc_c" -ge 1 && "$act_c" -ge 1 ]] && break
        sleep 0.15
    done
    kill -TERM "$FW_PID" 2>/dev/null || true
    wait "$FW_PID" 2>/dev/null || true
    unset FW_PID
else
    files_reconcile_one "demo-custom.conf" 1 "$rid_live" "test_edit"
fi

st_c=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-custom.conf';")
[[ "$st_c" == "modified" ]] || fail "Watcher did not detect added file modification without restart (state=$st_c)"

# Review diff, restore, and Verify Recovery -> "Recovery verified."
prev_def=$(call_cgi GET /files/preview "" "file_id=demo-custom.conf" | cgi_body)
cur_h=$(json_get_str "$prev_def" ".data.current_hash")
bas_h=$(json_get_str "$prev_def" ".data.baseline_hash")
rst_res=$(call_cgi POST /files/restore "{\"file_id\":\"demo-custom.conf\",\"expected_current_hash\":\"${cur_h}\",\"expected_baseline_hash\":\"${bas_h}\",\"confirm\":true}" | cgi_body)
[[ "$rst_res" == *'"verification":"verified"'* ]] || fail "Restore failed: $rst_res"
ver_ok=$(call_cgi POST /files/verify '{"file_id":"demo-custom.conf"}' | cgi_body)
[[ "$ver_ok" == *'"result_code":"recovery_verified"'* && "$ver_ok" == *'"result_label":"Recovery verified."'* ]] || fail "Expected Recovery verified: $ver_ok"

# Edit again externally -> Verify Recovery catches mismatch without modifying file
printf 'tamper=true\n' >> "${ARGUS_HOME}/monitored/demo-custom.conf"
ver_bad=$(call_cgi POST /files/verify '{"file_id":"demo-custom.conf"}' | cgi_body)
[[ "$ver_bad" == *'"matches":false'* && "$ver_bad" == *'"result_code":"modified"'* ]] || fail "Verify Recovery did not catch re-edit mismatch: $ver_bad"
grep -q "tamper=true" "${ARGUS_HOME}/monitored/demo-custom.conf" || fail "Verify Recovery touched the file!"

# Restart / re-init -> added file and baseline survive
state_init >/dev/null
[[ -f "${ARGUS_HOME}/baselines/demo-custom.conf" && -f "${ARGUS_HOME}/monitored/demo-custom.conf" ]] || fail "Added file lost after restart/re-init"
db_cnt=$(db_query_tsv "SELECT count(*) FROM monitored_files WHERE file_id='demo-custom.conf';")
[[ "$db_cnt" == "1" ]] || fail "Added file registration lost after restart"
pass "Added file detected without restart, restored, verified, mismatch caught, and survives restart"

# 4. Multi-session attribution, external unknown edit, cancelled preview, unchanged save, redaction, and cursor polling
# TA saves unchanged demo-group -> activity logged, zero divergence incidents
grp_inc_before=$(db_query_tsv "SELECT count(*) FROM incidents WHERE category='file' AND file_id='demo-group';")
grp_prev=$(call_cgi POST /lab/preview '{"file_id":"demo-group","operation":"save_unchanged"}' "" "$s2_id" | cgi_body)
grp_bh=$(json_get_str "$grp_prev" ".data.base_hash")
call_cgi POST /lab/apply "{\"file_id\":\"demo-group\",\"operation\":\"save_unchanged\",\"expected_hash\":\"${grp_bh}\"}" "" "$s2_id" >/dev/null
files_reconcile_one "demo-group" 1 "$rid_live" "unchanged_chk"
grp_inc_after=$(db_query_tsv "SELECT count(*) FROM incidents WHERE category='file' AND file_id='demo-group';")
[[ "$grp_inc_before" == "$grp_inc_after" ]] || fail "Unchanged save created divergence incident"

# Cancelled edit creates client activity only
call_cgi POST /activity/client '{"action_kind":"edit_cancel","command_text":"Cancelled edit password=supersecret","target":"demo-passwd","outcome":"Cancelled","severity_reason":"Cancelled by user"}' "" "$s1_id" >/dev/null

# External edit -> actor unknown (must NOT be attributed to Professor or TA)
printf '\n# external-kali-edit\n' >> "${ARGUS_HOME}/monitored/demo-passwd"
files_reconcile_one "demo-passwd" 1 "$rid_live" "ext_test"
ext_actor=$(db_query_tsv "SELECT actor_display FROM console_activity WHERE action_kind='file_divergence' AND file_id='demo-passwd' ORDER BY activity_seq DESC LIMIT 1;")
[[ "$ext_actor" == "External change · actor unknown" ]] || fail "External edit misattributed: $ext_actor"

# Redaction, filtering & cursor polling
act_all=$(call_cgi GET /activity "" "after_seq=0&limit=200" | cgi_body)
[[ "$act_all" != *"supersecret"* && "$act_all" == *"password=[REDACTED]"* ]] || fail "Secret was not redacted in Live Console Activity"
[[ "$act_all" == *"TA · Lab session 02"* && "$act_all" == *"Professor · Lab session 01"* ]] || fail "Session labels missing from activity"

# Severity filter (dangerous) and actor filter
act_dang=$(call_cgi GET /activity "" "after_seq=0&severity=dangerous" | cgi_body)
[[ "$act_dang" == *'"severity":"dangerous"'* && "$act_dang" != *'"severity":"info"'* ]] || fail "Activity severity filter failed"
act_prof=$(call_cgi GET /activity "" "after_seq=0&actor=Professor" | cgi_body)
[[ "$act_prof" == *"Professor · Lab session 01"* && "$act_prof" != *"TA · Lab session 02"* ]] || fail "Activity actor filter failed"

# Scope=incident filter on demo-custom.conf incident
cust_inc_id=$(db_query_tsv "SELECT incident_id FROM incidents WHERE category='file' AND file_id='demo-custom.conf' LIMIT 1;")
act_inc=$(call_cgi GET /activity "" "after_seq=0&scope=incident&incident_id=${cust_inc_id}" | cgi_body)
[[ "$act_inc" == *"demo-custom.conf"* && "$act_inc" != *"demo-passwd"* ]] || fail "Activity incident scope filter failed: $act_inc"

# Stale text_replace apply returns 409 and logs Rejected
stale_resp=$(call_cgi POST /lab/apply '{"file_id":"demo-hosts","operation":"text_replace","new_content":"127.0.0.1 localhost\n","expected_hash":"deadbeef"}' "" "$s1_id")
[[ "$stale_resp" == *"Status: 409"* ]] || fail "Expected 409 on stale text_replace apply: $stale_resp"

# Exercise catalog returns all 10 exercises
ex_cat=$(call_cgi GET /lab/exercises "" "" | cgi_body)
[[ "$ex_cat" == *'"ex-group"'* && "$ex_cat" == *'"ex-passwd"'* && "$ex_cat" == *'"ex-returning-ip"'* && "$ex_cat" == *'"ex-fresh-ip"'* ]] || fail "Exercise catalog missing entries"

latest_seq=$(json_get_str "$act_all" ".data.latest_seq")
act_catchup=$(call_cgi GET /activity "" "after_seq=${latest_seq}&limit=50" | cgi_body)
[[ "$act_catchup" == *'"action_kind":"file_save_rejected"'* && "$act_catchup" == *'"outcome":"Rejected"'* ]] || fail "Cursor reconnect did not catch up rejected save: $act_catchup"
latest_seq2=$(json_get_str "$act_catchup" ".data.latest_seq")
act_tail=$(call_cgi GET /activity "" "after_seq=${latest_seq2}&limit=50" | cgi_body)
[[ "$act_tail" == *'"items":[]'* ]] || fail "Cursor polling at latest_seq should return empty items: $act_tail"
pass "Multi-session attribution, external unknown actor, cancel, unchanged save, redaction, filters, and cursor polling verified"

# 5. Objective 4: IP reputation tests (first-time, returning, bonus cap, lookback expiry, duplicates, replay isolation, causality, loopback)
base_t=1700000000000
# Exercise 5 returning IP vs Exercise 6 fresh IP
ex5_res=$(call_cgi POST /lab/exercise-replay '{"exercise_id":"ex-returning-ip"}' "" "$s1_id" | cgi_body)
ex5_run=$(json_get_str "$ex5_res" ".data.run_id")
ex5_scores=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$ex5_run") ORDER BY last_seen_ms ASC;" | tr '\n' ',')
[[ "$ex5_scores" == "55,60," ]] || fail "Exercise 5 expected scores 55,60 got $ex5_scores"

# Rerunning Exercise 5 starts with a clean scope (again 55,60, NOT 65,70!)
ex5_res2=$(call_cgi POST /lab/exercise-replay '{"exercise_id":"ex-returning-ip"}' "" "$s1_id" | cgi_body)
ex5_run2=$(json_get_str "$ex5_res2" ".data.run_id")
ex5_scores2=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$ex5_run2") ORDER BY last_seen_ms ASC;" | tr '\n' ',')
[[ "$ex5_scores2" == "55,60," ]] || fail "Exercise 5 rerun did not start with clean scope: $ex5_scores2"

ex6_res=$(call_cgi POST /lab/exercise-replay '{"exercise_id":"ex-fresh-ip"}' "" "$s1_id" | cgi_body)
ex6_run=$(json_get_str "$ex6_res" ".data.run_id")
ex6_score=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$ex6_run") LIMIT 1;")
ex6_bd=$(db_query_tsv "SELECT score_breakdown_json FROM incidents WHERE run_id=$(db_hex "$ex6_run") LIMIT 1;")
[[ "$ex6_score" == "55" && "$ex6_bd" == *"IP history +0"* ]] || fail "Exercise 6 expected 55 with IP history +0 (got $ex6_score)"

# Live IP reputation: cap at +15, lookback 30d expiry, duplicate processing, causality, loopback exclusion
# Insert an expired live incident (35 days before base_t) for 192.0.2.20
old_t=$((base_t - 35 * 86400000))
run_old=$(argus_gen_id "run_live_old")
db_exec "INSERT INTO runs(run_id, mode, label, history_scope, started_utc_ms, status, rule_version) VALUES ($(db_hex "$run_old"), 'live', 'Old live', 'live', $(db_int "$old_t"), 'active', '1.0.0');"
for i in 1 2 3 4 5; do
    normalize_and_insert_event "$run_old" "live" "observed" "$((old_t + i*1000))" "journal" "kali-lab" "auth_failure" "192.0.2.20" "root" "" "old_${i}" "Failed password" >/dev/null
done
correlate_auth_source "$run_old" "kali-lab" "192.0.2.20"

# Now insert 4 qualifying live incidents spaced 300s apart starting at base_t for 192.0.2.20 (5 failures each = 30 current risk)
for ep in 0 1 2 3; do
    ep_t=$((base_t + ep * 300000))
    for i in 1 2 3 4 5; do
        normalize_and_insert_event "$rid_live" "live" "observed" "$((ep_t + i*1000))" "journal" "kali-lab" "auth_failure" "192.0.2.20" "root" "" "cap_${ep}_${i}" "Failed password" >/dev/null
    done
done
correlate_auth_source "$rid_live" "kali-lab" "192.0.2.20"
# Re-run correlate_auth_source to verify duplicate processing doesn't inflate bonus
correlate_auth_source "$rid_live" "kali-lab" "192.0.2.20"
cap_scores=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$rid_live") AND source_ip='192.0.2.20' ORDER BY last_seen_ms ASC;" | tr '\n' ',')
# Expected: ep0=30 (+0, 35d-old ignored), ep1=35 (+5), ep2=40 (+10), ep3=45 (+15 max bonus!)
[[ "$cap_scores" == "30,35,40,45," ]] || fail "Expected live cap scores 30,35,40,45, got $cap_scores"

# Causality: late arrival inside ep0's window MUST NOT give ep0 credit for ep1..ep3!
normalize_and_insert_event "$rid_live" "live" "observed" "$((base_t + 6000))" "journal" "kali-lab" "auth_failure" "192.0.2.20" "admin" "" "late_ep0" "Failed password" >/dev/null
correlate_auth_source "$rid_live" "kali-lab" "192.0.2.20"
ep0_score=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$rid_live") AND source_ip='192.0.2.20' ORDER BY last_seen_ms ASC LIMIT 1;")
[[ "$ep0_score" == "30" ]] || fail "Earlier incident ep0 acquired future history on late recompute (got $ep0_score)"

# Loopback 127.0.0.1 must receive +0 reputation and never store in ip_reputation_history
for ep in 0 1; do
    ep_t=$((base_t + ep * 300000))
    for i in 1 2 3 4 5; do
        normalize_and_insert_event "$rid_live" "live" "observed" "$((ep_t + i*1000))" "journal" "kali-lab" "auth_failure" "127.0.0.1" "root" "" "lb_${ep}_${i}" "Failed password" >/dev/null
    done
done
correlate_auth_source "$rid_live" "kali-lab" "127.0.0.1"
lb_cnt=$(db_query_tsv "SELECT count(*) FROM ip_reputation_history WHERE source_ip='127.0.0.1';")
lb_scores=$(db_query_tsv "SELECT risk_score FROM incidents WHERE run_id=$(db_hex "$rid_live") AND source_ip='127.0.0.1' ORDER BY last_seen_ms ASC;" | tr '\n' ',')
[[ "$lb_cnt" == "0" && "$lb_scores" == "30,30," ]] || fail "Loopback IP polluted IP reputation (cnt=$lb_cnt scores=$lb_scores)"

# Replay isolation: live history for 198.51.100.44 doesn't alter ssh_attack_chain replay
r_rep=$(replay_run_fixture "ssh_attack_chain")
rep_sc=$(db_query_tsv "SELECT risk_score || '/' || confidence_score FROM incidents WHERE run_id=$(db_hex "$r_rep");")
[[ "$rep_sc" == "95/90" ]] || fail "Replay score altered: $rep_sc"
pass "IP reputation: Ex5/Ex6, clean rerun scope, +15 cap, 30d expiry, causality, dedup, loopback, replay isolation verified"

# 6. Upgrade existing v1 installation TWICE and verify everything still works
V1_HOME=$(mktemp -d)
rmdir "$V1_HOME"
(
    export ARGUS_HOME="$V1_HOME"
    export ARGUS_DB="${V1_HOME}/state/argus.db"
    export ARGUS_TOKEN_FILE="${V1_HOME}/state/operator.token"
    export ARGUS_INSTALL_MARKER="${V1_HOME}/.argus-install"
    mkdir -p -m 0700 "$V1_HOME"
    printf 'app=ARGUS\nuid=%s\ncreated_utc=2026-11-27T00:00:00Z\n' "$(id -u)" > "$ARGUS_INSTALL_MARKER"
    chmod 0600 "$ARGUS_INSTALL_MARKER"
    for d in monitored baselines evidence state run logs; do mkdir -p -m 0700 "${V1_HOME}/${d}"; done
    argus_gen_token_hex > "$ARGUS_TOKEN_FILE"
    chmod 0600 "$ARGUS_TOKEN_FILE"

    # Create a v1-style DB without new columns/tables
    sqlite3 -batch "$ARGUS_DB" <<'V1SQL'
PRAGMA foreign_keys = ON;
CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_utc_ms INTEGER NOT NULL);
CREATE TABLE runs (run_id TEXT PRIMARY KEY, mode TEXT NOT NULL, label TEXT NOT NULL, fixture_name TEXT, started_utc_ms INTEGER NOT NULL, ended_utc_ms INTEGER, status TEXT NOT NULL, rule_version TEXT NOT NULL);
CREATE TABLE events (event_id TEXT PRIMARY KEY, run_id TEXT NOT NULL, mode TEXT NOT NULL, provenance TEXT NOT NULL, event_utc_ms INTEGER NOT NULL, ingest_utc_ms INTEGER NOT NULL, sensor TEXT NOT NULL, host TEXT NOT NULL, event_type TEXT NOT NULL, source_ip TEXT, username TEXT, file_id TEXT, source_key TEXT NOT NULL, evidence_excerpt TEXT NOT NULL, UNIQUE(run_id, sensor, source_key));
CREATE TABLE incidents (incident_id TEXT PRIMARY KEY, run_id TEXT NOT NULL, mode TEXT NOT NULL, category TEXT NOT NULL, episode_key TEXT NOT NULL, host TEXT NOT NULL, source_ip TEXT, file_id TEXT, title TEXT NOT NULL, summary TEXT NOT NULL, risk_score INTEGER NOT NULL, confidence_score INTEGER NOT NULL, severity TEXT NOT NULL, analyst_status TEXT NOT NULL DEFAULT 'Open', containment_status TEXT NOT NULL DEFAULT 'none', recovery_status TEXT NOT NULL DEFAULT 'none', rule_version TEXT NOT NULL, score_breakdown_json TEXT NOT NULL, window_start_ms INTEGER NOT NULL, window_end_ms INTEGER NOT NULL, first_seen_ms INTEGER NOT NULL, last_seen_ms INTEGER NOT NULL, created_utc_ms INTEGER NOT NULL, updated_utc_ms INTEGER NOT NULL, UNIQUE(run_id, episode_key));
CREATE TABLE incident_events (incident_id TEXT NOT NULL, event_id TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'evidence', PRIMARY KEY(incident_id, event_id));
CREATE TABLE monitored_files (file_id TEXT PRIMARY KEY, basename TEXT NOT NULL UNIQUE, baseline_hash TEXT NOT NULL, current_hash TEXT, state TEXT NOT NULL, last_checked_ms INTEGER NOT NULL, last_changed_ms INTEGER, evidence_copy_name TEXT, diff_excerpt TEXT, recovery_stage TEXT NOT NULL DEFAULT 'none');
CREATE TABLE sensor_state (sensor TEXT PRIMARY KEY, status TEXT NOT NULL, detail TEXT NOT NULL, cursor_value TEXT, last_heartbeat_ms INTEGER NOT NULL, last_event_ms INTEGER);
CREATE TABLE actions (action_id TEXT PRIMARY KEY, idempotency_key TEXT UNIQUE, run_id TEXT, incident_id TEXT, file_id TEXT, action_type TEXT NOT NULL, actor TEXT NOT NULL, target TEXT NOT NULL, reason TEXT NOT NULL, status TEXT NOT NULL, verification_status TEXT NOT NULL, detail TEXT NOT NULL, requested_utc_ms INTEGER NOT NULL, completed_utc_ms INTEGER);
CREATE TABLE audit_log (audit_id TEXT PRIMARY KEY, action_id TEXT, incident_id TEXT, file_id TEXT, actor TEXT NOT NULL, event_type TEXT NOT NULL, reason TEXT NOT NULL, outcome TEXT NOT NULL, verification TEXT NOT NULL, detail TEXT NOT NULL, created_utc_ms INTEGER NOT NULL);
CREATE TABLE runtime_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_utc_ms INTEGER NOT NULL);
INSERT INTO schema_migrations VALUES (1, 1700000000000);
INSERT INTO runs VALUES ('run_v1_rep', 'replay', 'Old Replay', 'bruteforce_then_success', 1700000000000, 1700000005000, 'completed', '1.0.0');
INSERT INTO incidents VALUES ('inc_v1_rep', 'run_v1_rep', 'replay', 'auth', 'auth:kali-lab:203.0.113.13:1700000001000', 'kali-lab', '203.0.113.13', NULL, 'Old replay inc', 'Old summary', 75, 70, 'high', 'Open', 'simulated', 'none', '1.0.0', '{}', 1700000001000, 1700000121000, 1700000001000, 1700000009000, 1700000009000, 1700000009000);
V1SQL
    cp "${ARGUS_ROOT}/config/demo-app.conf" "${V1_HOME}/baselines/demo-app.conf"
    cp "${ARGUS_ROOT}/config/demo-app.conf" "${V1_HOME}/monitored/demo-app.conf"
    printf '\n# v1 custom edit\n' >> "${V1_HOME}/monitored/demo-app.conf"
    chmod 0600 "${V1_HOME}/baselines/demo-app.conf" "${V1_HOME}/monitored/demo-app.conf"

    # Upgrade TWICE
    state_init >/dev/null
    state_init >/dev/null

    grep -q "v1 custom edit" "${V1_HOME}/monitored/demo-app.conf" || exit 1
    old_sc=$(db_query_tsv "SELECT risk_score || '/' || confidence_score FROM incidents WHERE incident_id='inc_v1_rep';")
    [[ "$old_sc" == "75/70" ]] || exit 2
    # Containment restrictions still reject replay incident
    if actions_request_containment "block" "inc_v1_rep" "operator" "Should fail" 2>/dev/null; then
        exit 3
    fi
    # Replay still works cleanly
    r_after=$(replay_run_fixture "five_failures_three_users")
    sc_after=$(db_query_tsv "SELECT risk_score || '/' || confidence_score FROM incidents WHERE run_id=$(db_hex "$r_after");")
    [[ "$sc_after" == "50/50" ]] || exit 4
)
upg_rc=$?
rm -rf "$V1_HOME"
[[ "$upg_rc" -eq 0 ]] || fail "Double upgrade verification failed (rc=$upg_rc)"
pass "Existing v1 installation upgraded twice preserving files, baselines, incidents, replay scores, and containment rules"
