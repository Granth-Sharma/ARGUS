#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_HOME=$(mktemp -d)
rmdir "$TMP_HOME"
export ARGUS_HOME="$TMP_HOME"
trap 'rm -rf "$TMP_HOME"' EXIT

source "${ARGUS_ROOT}/lib/common.sh"
source "${ARGUS_ROOT}/lib/json.sh"
source "${ARGUS_ROOT}/lib/config.sh"
source "${ARGUS_ROOT}/lib/db.sh"
source "${ARGUS_ROOT}/lib/state.sh"
source "${ARGUS_ROOT}/lib/normalize.sh"
source "${ARGUS_ROOT}/lib/correlate.sh"
source "${ARGUS_ROOT}/lib/replay.sh"
source "${ARGUS_ROOT}/lib/actions.sh"
source "${ARGUS_ROOT}/sensors/journal_collector.sh"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1"; exit 1; }

config_load "${ARGUS_ROOT}/config/argus.conf"
state_init >/dev/null

assert_replay_score() {
    local fixture="$1" exp_count="$2" exp_risk="$3" exp_conf="$4" label="$5"
    local rid
    rid=$(replay_run_fixture "$fixture")
    local cnt
    cnt=$(db_query_tsv "SELECT count(*) FROM incidents WHERE run_id=$(db_hex "$rid");")
    if [[ "$cnt" != "$exp_count" ]]; then
        fail "$label (expected count=$exp_count, got $cnt)"
    fi
    if (( exp_count > 0 )); then
        local r c
        IFS=$'\t' read -r r c < <(db_query_tsv "SELECT risk_score, confidence_score FROM incidents WHERE run_id=$(db_hex "$rid") LIMIT 1;")
        if [[ "$r" != "$exp_risk" || "$c" != "$exp_conf" ]]; then
            fail "$label (expected ${exp_risk}/${exp_conf}, got ${r}/${c})"
        fi
    fi
    pass "$label"
}

assert_replay_score "four_failures" 0 0 0 "Four failures from one account -> no incident"
assert_replay_score "five_failures_one_user" 1 30 35 "Five failures from one account -> 30/35"
assert_replay_score "five_failures_three_users" 1 50 50 "Five failures across three accounts -> 50/50"
assert_replay_score "bruteforce_then_success" 1 75 70 "Five failures across three accounts + success -> 75/70"
assert_replay_score "ssh_attack_chain" 1 95 90 "Full corroboration (5 fails, 3+ users, success, decoy) -> 95/90"
assert_replay_score "decoy_three_users_low_fail" 1 40 35 "Three usernames + decoy below 5 failures -> 40/35"
assert_replay_score "decoy_only" 0 0 0 "Decoy contact alone -> 0 incidents"
assert_replay_score "normal_service" 0 0 0 "Normal service + single success -> 0 incidents"

# Replay twice -> identical findings in distinct runs, and no live block even with auto_containment=1
actions_set_auto_mode "1" "operator" "Test enable auto" >/dev/null
r1=$(replay_run_fixture "ssh_attack_chain")
r2=$(replay_run_fixture "ssh_attack_chain")
[[ "$r1" != "$r2" ]] || fail "Replay runs must have distinct run_ids"
c1=$(db_query_tsv "SELECT risk_score || '/' || confidence_score || '/' || containment_status FROM incidents WHERE run_id=$(db_hex "$r1");")
c2=$(db_query_tsv "SELECT risk_score || '/' || confidence_score || '/' || containment_status FROM incidents WHERE run_id=$(db_hex "$r2");")
[[ "$c1" == "95/90/simulated" && "$c2" == "95/90/simulated" ]] || fail "Replay containment must stay simulated ($c1, $c2)"
pass "Replay twice produces identical findings in distinct runs with no live block"

# 120s inclusive boundary, outside-window new episode, duplicates, late arrivals, host/IP isolation
rid_b=$(argus_gen_id "run_b")
base=1700000000000
db_exec "INSERT INTO runs(run_id, mode, label, started_utc_ms, status, rule_version) VALUES ($(db_hex "$rid_b"), 'replay', 'Boundary test', $(db_int "$base"), 'active', '1.0.0');"
# 4 failures at t=0..3000, 5th failure at exact t=120000 (inclusive!)
for i in 0 1000 2000 3000 120000; do
    normalize_and_insert_event "$rid_b" "replay" "replay" "$((base + i))" "journal" "hostA" "auth_failure" "198.51.100.77" "root" "" "b_${i}" "Failed password" >/dev/null
done
# Duplicate source_key should be ignored
dup=$(normalize_and_insert_event "$rid_b" "replay" "replay" "$((base + 1000))" "journal" "hostA" "auth_failure" "198.51.100.77" "root" "" "b_1000" "Duplicate")
[[ -z "$dup" ]] || fail "Duplicate (run, sensor, source_key) was not deduplicated"
correlate_auth_source "$rid_b" "hostA" "198.51.100.77"
cnt_b=$(db_query_tsv "SELECT count(*) FROM incidents WHERE run_id=$(db_hex "$rid_b");")
[[ "$cnt_b" == "1" ]] || fail "120s inclusive boundary should produce 1 incident (got $cnt_b)"

# Late arrival inside the same window (e.g. t=50000 for user2, t=60000 for user3) -> recomputes same incident to 50/50
normalize_and_insert_event "$rid_b" "replay" "replay" "$((base + 50000))" "journal" "hostA" "auth_failure" "198.51.100.77" "admin" "" "b_late1" "Failed password" >/dev/null
normalize_and_insert_event "$rid_b" "replay" "replay" "$((base + 60000))" "journal" "hostA" "auth_failure" "198.51.100.77" "deploy" "" "b_late2" "Failed password" >/dev/null
correlate_auth_source "$rid_b" "hostA" "198.51.100.77"
IFS=$'\t' read -r cnt_b r_b c_b < <(db_query_tsv "SELECT count(*), max(risk_score), max(confidence_score) FROM incidents WHERE run_id=$(db_hex "$rid_b");")
[[ "$cnt_b" == "1" && "$r_b" == "50" && "$c_b" == "50" ]] || fail "Late arrival recompute failed (cnt=$cnt_b r=$r_b c=$c_b)"

# Outside window (t=120001) starts new episode when 5 failures occur there
for i in 120001 121000 122000 123000 124000; do
    normalize_and_insert_event "$rid_b" "replay" "replay" "$((base + i))" "journal" "hostA" "auth_failure" "198.51.100.77" "root" "" "b2_${i}" "Failed password" >/dev/null
done
correlate_auth_source "$rid_b" "hostA" "198.51.100.77"
cnt_b2=$(db_query_tsv "SELECT count(*) FROM incidents WHERE run_id=$(db_hex "$rid_b");")
[[ "$cnt_b2" == "2" ]] || fail "Outside 120s window should create 2nd episode (got $cnt_b2)"
pass "120s inclusive boundary, deduplication, late arrival recompute, and second episode"

# Host isolation: 3 failures on host1 + 3 failures on host2 from same IP -> 0 incidents
rid_iso=$(argus_gen_id "run_iso")
db_exec "INSERT INTO runs(run_id, mode, label, started_utc_ms, status, rule_version) VALUES ($(db_hex "$rid_iso"), 'replay', 'Iso test', $(db_int "$base"), 'active', '1.0.0');"
for i in 1 2 3; do
    normalize_and_insert_event "$rid_iso" "replay" "replay" "$((base + i*1000))" "journal" "host1" "auth_failure" "198.51.100.88" "root" "" "h1_${i}" "Failed" >/dev/null
    normalize_and_insert_event "$rid_iso" "replay" "replay" "$((base + i*1000))" "journal" "host2" "auth_failure" "198.51.100.88" "root" "" "h2_${i}" "Failed" >/dev/null
done
correlate_auth_source "$rid_iso" "host1" "198.51.100.88"
correlate_auth_source "$rid_iso" "host2" "198.51.100.88"
cnt_iso=$(db_query_tsv "SELECT count(*) FROM incidents WHERE run_id=$(db_hex "$rid_iso");")
[[ "$cnt_iso" == "0" ]] || fail "Separate hosts pooled evidence (got $cnt_iso incidents)"
pass "Separate hosts/IPs/runs do not pool evidence"

# Journal JSON fixture parsing
rid_j=$(argus_gen_id "run_j")
db_exec "INSERT INTO runs(run_id, mode, label, started_utc_ms, status, rule_version) VALUES ($(db_hex "$rid_j"), 'replay', 'Journal parse', $(db_int "$base"), 'active', '1.0.0');"
jline='{"__CURSOR":"cur-1","__REALTIME_TIMESTAMP":"1700000001000000","_HOSTNAME":"kali-test","SYSLOG_IDENTIFIER":"sshd","MESSAGE":"Failed password for invalid user alice from 203.0.113.99 port 55555 ssh2"}'
journal_parse_json_line "$jline" "$rid_j" "replay" "replay" >/dev/null
jcnt=$(db_query_tsv "SELECT count(*) FROM events WHERE run_id=$(db_hex "$rid_j") AND username='alice' AND source_ip='203.0.113.99' AND event_type='auth_failure';")
[[ "$jcnt" == "1" ]] || fail "Journal JSON parsing failed"
pass "Journal structured JSON parsing"

# Invalid config field surfacing
bad_cfg="${TMP_HOME}/bad.conf"
cp "${ARGUS_ROOT}/config/argus.conf" "$bad_cfg"
sed -i 's/weight_risk_five_failures=30/weight_risk_five_failures=999/' "$bad_cfg"
if err_out=$(config_load "$bad_cfg" 2>&1); then
    fail "Invalid config should have failed"
else
    [[ "$err_out" == *"weight_risk_five_failures"* ]] || fail "Config error did not surface offending field: $err_out"
fi
pass "Invalid configuration surfaces offending field"
