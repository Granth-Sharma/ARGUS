#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_HOME=$(mktemp -d)
rmdir "$TMP_HOME"
export ARGUS_HOME="$TMP_HOME"

# Harmless outside-root sentinel in a separate temp directory
SENTINEL_DIR=$(mktemp -d)
SENTINEL_FILE="${SENTINEL_DIR}/secret_sentinel.txt"
printf 'DO_NOT_TOUCH_SENTINEL\n' > "$SENTINEL_FILE"
SENTINEL_HASH=$(sha256sum "$SENTINEL_FILE" | awk '{print $1}')

trap 'rm -rf "$TMP_HOME" "$SENTINEL_DIR"' EXIT

source "${ARGUS_ROOT}/lib/common.sh"
source "${ARGUS_ROOT}/lib/json.sh"
source "${ARGUS_ROOT}/lib/config.sh"
source "${ARGUS_ROOT}/lib/db.sh"
source "${ARGUS_ROOT}/lib/state.sh"
source "${ARGUS_ROOT}/lib/normalize.sh"
source "${ARGUS_ROOT}/lib/correlate.sh"
source "${ARGUS_ROOT}/lib/files.sh"
source "${ARGUS_ROOT}/lib/actions.sh"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1"; exit 1; }

config_load "${ARGUS_ROOT}/config/argus.conf"
state_init >/dev/null
rid=$(state_ensure_live_run)

mon_app="${ARGUS_HOME}/monitored/demo-app.conf"
base_app="${ARGUS_HOME}/baselines/demo-app.conf"
orig_hash=$(sha256sum "$base_app" | awk '{print $1}')

# 1. Live edit -> divergence detected (65/95)
printf '\nallow_debug_endpoints=true\n' >> "$mon_app"
files_reconcile_one "demo-app.conf" 1 "$rid" "test_edit"
st=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-app.conf';")
[[ "$st" == "modified" ]] || fail "Expected modified state, got $st"
inc_score=$(db_query_tsv "SELECT risk_score || '/' || confidence_score FROM incidents WHERE category='file' AND file_id='demo-app.conf' LIMIT 1;")
[[ "$inc_score" == "65/95" ]] || fail "Expected 65/95 file incident, got $inc_score"
pass "File edit detected with 65/95 score"

# 2. Stale preview rejection
if files_approve_restore "demo-app.conf" "deadbeef0000" "$orig_hash" "operator" "Stale test" 2>/dev/null; then
    fail "Stale preview should be rejected"
fi
pass "Stale preview rejected"

# 3. Approved restoration -> bytes & hash match baseline
cur_hash=$(sha256sum "$mon_app" | awk '{print $1}')
act_id=$(files_approve_restore "demo-app.conf" "$cur_hash" "$orig_hash" "operator" "Approved test restore")
restored_hash=$(sha256sum "$mon_app" | awk '{print $1}')
[[ "$restored_hash" == "$orig_hash" ]] || fail "Restored hash mismatch"
rec_stage=$(db_query_tsv "SELECT recovery_stage FROM monitored_files WHERE file_id='demo-app.conf';")
[[ "$rec_stage" == "verified" ]] || fail "Expected recovery_stage=verified, got $rec_stage"
pass "Approved restoration verified with exact SHA-256 match"

# 4. Rename-over-save
tmp_save="${ARGUS_HOME}/monitored/.demo-app.conf.swp"
printf 'tampered=1\n' > "$tmp_save"
mv -f "$tmp_save" "$mon_app"
files_reconcile_one "demo-app.conf" 1 "$rid" "test_rename"
st=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-app.conf';")
[[ "$st" == "modified" ]] || fail "Rename-over-save not detected"
pass "Rename-over-save detected"

# 5. Delete and recreate
rm -f "$mon_app"
files_reconcile_one "demo-app.conf" 1 "$rid" "test_del"
st=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-app.conf';")
[[ "$st" == "missing" ]] || fail "Delete not detected (state=$st)"
printf 'recreated=1\n' > "$mon_app"
files_reconcile_one "demo-app.conf" 1 "$rid" "test_recreate"
st=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id='demo-app.conf';")
[[ "$st" == "modified" ]] || fail "Recreate not detected (state=$st)"
pass "Delete and recreate detected"

# 6. Symlink rejection
rm -f "$mon_app"
ln -s "$SENTINEL_FILE" "$mon_app"
files_reconcile_one "demo-app.conf" 1 "$rid" "test_sym"
if files_approve_restore "demo-app.conf" "SYMLINK_REJECTED" "$orig_hash" "operator" "Should fail" 2>/dev/null; then
    fail "Symlink restore should be rejected"
fi
rm -f "$mon_app"
pass "Symlink rejected and outside-root sentinel never followed"

# 7. Hard link rejection
ln "$SENTINEL_FILE" "$mon_app"
if state_validate_managed_path "$mon_app" 2>/dev/null; then
    fail "Hard-linked file should be rejected"
fi
rm -f "$mon_app"
pass "Hard-linked file rejected"

# 8. Verify sentinel untouched
after_sentinel=$(sha256sum "$SENTINEL_FILE" | awk '{print $1}')
[[ "$after_sentinel" == "$SENTINEL_HASH" ]] || fail "Sentinel file was modified!"
pass "Outside-root sentinel file completely untouched"

# 9. Verify all 12 manifest files can be monitored and restored
cp -- "$base_app" "$mon_app"
chmod 0600 "$mon_app"
files_reconcile_one "demo-app.conf" 0 "$rid" "reset"
[[ "${#ARGUS_MANAGED_FILES[@]}" -eq 12 ]] || fail "Expected 12 manifest files, got ${#ARGUS_MANAGED_FILES[@]}"
for fid in "${ARGUS_MANAGED_FILES[@]}"; do
    mpath="${ARGUS_HOME}/monitored/${fid}"
    bpath="${ARGUS_HOME}/baselines/${fid}"
    [[ -f "$mpath" && -f "$bpath" ]] || fail "Missing monitored or baseline file for $fid"
    bhash=$(sha256sum "$bpath" | awk '{print $1}')
    printf '\n# regression test edit on %s\n' "$fid" >> "$mpath"
    files_reconcile_one "$fid" 1 "$rid" "test12"
    st=$(db_query_tsv "SELECT state FROM monitored_files WHERE file_id=$(db_hex "$fid");")
    [[ "$st" == "modified" ]] || fail "Expected modified for $fid, got $st"
    chash=$(sha256sum "$mpath" | awk '{print $1}')
    files_approve_restore "$fid" "$chash" "$bhash" "operator" "Restore $fid" >/dev/null
    rhash=$(sha256sum "$mpath" | awk '{print $1}')
    [[ "$rhash" == "$bhash" ]] || fail "Restored hash mismatch for $fid"
done
pass "All 12 manifest files monitored and restored with SHA-256 verification"

# 10. Duplicate notifications & unchanged save produce zero extra transitions
grp_path="${ARGUS_HOME}/monitored/demo-group"
grp_base="${ARGUS_HOME}/baselines/demo-group"
before_ev_cnt=$(db_query_tsv "SELECT count(*) FROM events WHERE file_id='demo-group';")
cp -- "$grp_base" "${grp_path}.tmp"
mv -T -f "${grp_path}.tmp" "$grp_path"
files_reconcile_one "demo-group" 1 "$rid" "unchanged_1"
files_reconcile_one "demo-group" 1 "$rid" "unchanged_2"
after_ev_cnt=$(db_query_tsv "SELECT count(*) FROM events WHERE file_id='demo-group';")
[[ "$before_ev_cnt" == "$after_ev_cnt" ]] || fail "Unchanged save emitted unexpected events ($before_ev_cnt -> $after_ev_cnt)"
printf '\n# dup-test\n' >> "$grp_path"
files_reconcile_one "demo-group" 1 "$rid" "dup_1"
files_reconcile_one "demo-group" 1 "$rid" "dup_2"
after_dup_cnt=$(db_query_tsv "SELECT count(*) FROM events WHERE file_id='demo-group';")
[[ "$after_dup_cnt" -eq $((before_ev_cnt + 1)) ]] || fail "Duplicate notification emitted extra events ($before_ev_cnt -> $after_dup_cnt)"
pass "Duplicate notifications and unchanged saves produce exact transition counts"

# 11. In-place upgrade from 2-file installation + unexpected pre-existing file rejection
UPG_HOME=$(mktemp -d)
rmdir "$UPG_HOME"
(
    export ARGUS_HOME="$UPG_HOME"
    export ARGUS_DB_PATH="${UPG_HOME}/state/argus.db"
    export ARGUS_TOKEN_FILE="${UPG_HOME}/state/dashboard.token"
    export ARGUS_INSTALL_MARKER="${UPG_HOME}/.argus_install"
    mkdir -p -m 0700 "$UPG_HOME"
    cat > "$ARGUS_INSTALL_MARKER" <<MARKER
app=ARGUS
uid=$(id -u)
created_utc=2026-11-28T00:00:00Z
MARKER
    chmod 0600 "$ARGUS_INSTALL_MARKER"
    for d in monitored baselines evidence state run logs; do mkdir -p -m 0700 "${UPG_HOME}/${d}"; done
    db_init_schema >/dev/null
    cp "${ARGUS_ROOT}/config/demo-app.conf" "${UPG_HOME}/baselines/demo-app.conf"
    cp "${ARGUS_ROOT}/config/demo-app.conf" "${UPG_HOME}/monitored/demo-app.conf"
    printf '\n# pre-upgrade user edit\n' >> "${UPG_HOME}/monitored/demo-app.conf"
    cp "${ARGUS_ROOT}/config/demo-sshd.conf" "${UPG_HOME}/baselines/demo-sshd.conf"
    cp "${ARGUS_ROOT}/config/demo-sshd.conf" "${UPG_HOME}/monitored/demo-sshd.conf"
    chmod 0600 "${UPG_HOME}/baselines/"* "${UPG_HOME}/monitored/"*

    # Upgrade in place
    state_init >/dev/null
    grep -q "pre-upgrade user edit" "${UPG_HOME}/monitored/demo-app.conf" || exit 1
    [[ -f "${UPG_HOME}/monitored/demo-group" && -f "${UPG_HOME}/baselines/demo-authorized_keys" ]] || exit 1

    # Unexpected pre-existing file at a new destination must be rejected
    rm -f "${UPG_HOME}/baselines/demo-hosts"
    db_exec "DELETE FROM monitored_files WHERE file_id='demo-hosts';"
    printf 'unexpected\n' > "${UPG_HOME}/monitored/demo-hosts"
    if state_init >/dev/null 2>&1; then
        exit 2
    fi
)
rc_upg=$?
rm -rf "$UPG_HOME"
[[ "$rc_upg" -eq 0 ]] || fail "In-place upgrade or unexpected pre-existing file check failed (rc=$rc_upg)"
pass "In-place upgrade from 2-file installation preserves edits and rejects unexpected destination files"
