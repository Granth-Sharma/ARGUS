#!/usr/bin/env bash
# Single source of truth for the Classroom Lab Console exercise catalog.

exercises_catalog_json() {
    cat <<'JSON'
[
  {
    "id": "ex-group",
    "group": "core",
    "title": "Change group membership",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Add a fictional member to demo-group using the guided editor.",
    "targets": ["demo-group"],
    "command": "edit demo-group",
    "action": "guided_group"
  },
  {
    "id": "ex-profile",
    "group": "core",
    "title": "Edit a profile setting",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Update an inert setting in demo-profile using the guided editor.",
    "targets": ["demo-profile"],
    "command": "edit demo-profile",
    "action": "guided_profile"
  },
  {
    "id": "ex-unchanged",
    "group": "core",
    "title": "Save unchanged",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Write identical bytes to demo-group to test hash deduplication.",
    "targets": ["demo-group"],
    "command": "save-unchanged demo-group",
    "action": "save_unchanged"
  },
  {
    "id": "ex-probe",
    "group": "core",
    "title": "Contact SSH decoy",
    "kind": "live_decoy",
    "kind_label": "Live file exercise",
    "description": "Send one benign TCP probe to the isolated SSH decoy listener.",
    "targets": ["192.0.2.10:2222"],
    "command": "probe",
    "action": "probe"
  },
  {
    "id": "ex-passwd",
    "group": "classroom",
    "title": "1. Unexpected account entry",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Prepare a fictional account entry in demo-passwd and review the watcher diff.",
    "targets": ["demo-passwd"],
    "command": "exercise ex-passwd",
    "action": "prepared_append",
    "prepared_line": "guest-audit:x:2099:2099:Classroom Guest Audit:/home/guest-audit:/bin/bash"
  },
  {
    "id": "ex-crontab",
    "group": "classroom",
    "title": "2. Scheduled-task change",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Prepare an inert classroom entry in demo-crontab (never schedules on host).",
    "targets": ["demo-crontab"],
    "command": "exercise ex-crontab",
    "action": "prepared_append",
    "prepared_line": "30 3 * * * lab-admin /usr/local/bin/demo-audit-check --classroom-dry-run"
  },
  {
    "id": "ex-service",
    "group": "classroom",
    "title": "3. Service configuration drift",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Modify a harmless description in demo-app.service, then restore and verify.",
    "targets": ["demo-app.service"],
    "command": "exercise ex-service",
    "action": "prepared_replace",
    "find_text": "Description=ARGUS Demo Application Service",
    "replace_text": "Description=ARGUS Demo Application Service (Modified Classroom Drift)"
  },
  {
    "id": "ex-two-files",
    "group": "classroom",
    "title": "4. Two files, one session",
    "kind": "live_file",
    "kind_label": "Live file exercise",
    "description": "Guide two separate saves (demo-profile then demo-hosts) in one Lab session.",
    "targets": ["demo-profile", "demo-hosts"],
    "command": "exercise ex-two-files",
    "action": "two_files_sequence",
    "step1_key": "LAB_BANNER",
    "step1_val": "two-file-demo",
    "step2_line": "198.51.100.99 demo-staging.example.invalid"
  },
  {
    "id": "ex-returning-ip",
    "group": "classroom",
    "title": "5. Returning source IP",
    "kind": "replay",
    "kind_label": "Replay",
    "description": "Run two spaced incidents from 198.51.100.77 in a clean replay scope.",
    "targets": ["198.51.100.77"],
    "command": "exercise ex-returning-ip",
    "action": "replay_exercise",
    "fixture": "returning_ip_demo",
    "run_label": "Exercise 5: Returning source IP (198.51.100.77)"
  },
  {
    "id": "ex-fresh-ip",
    "group": "classroom",
    "title": "6. Same behavior, fresh IP",
    "kind": "replay",
    "kind_label": "Replay",
    "description": "Replay the same evidence from fresh IP 203.0.113.77 (IP history +0).",
    "targets": ["203.0.113.77"],
    "command": "exercise ex-fresh-ip",
    "action": "replay_exercise",
    "fixture": "fresh_ip_demo",
    "run_label": "Exercise 6: Fresh source IP (203.0.113.77)"
  }
]
JSON
}
