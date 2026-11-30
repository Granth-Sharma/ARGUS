PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_utc_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS runs (
    run_id TEXT PRIMARY KEY,
    mode TEXT NOT NULL CHECK (mode IN ('live', 'replay', 'exercise_manual', 'exercise_auto')),
    label TEXT NOT NULL,
    fixture_name TEXT,
    history_scope TEXT NOT NULL DEFAULT '',
    started_utc_ms INTEGER NOT NULL,
    ended_utc_ms INTEGER,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'completed', 'expired', 'stopped')),
    rule_version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS events (
    event_id TEXT PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES runs(run_id) ON DELETE CASCADE,
    mode TEXT NOT NULL CHECK (mode IN ('live', 'replay', 'exercise_manual', 'exercise_auto')),
    provenance TEXT NOT NULL CHECK (provenance IN ('observed', 'replay', 'generated_exercise')),
    event_utc_ms INTEGER NOT NULL,
    ingest_utc_ms INTEGER NOT NULL,
    sensor TEXT NOT NULL,
    host TEXT NOT NULL,
    event_type TEXT NOT NULL,
    source_ip TEXT,
    username TEXT,
    file_id TEXT,
    source_key TEXT NOT NULL,
    evidence_excerpt TEXT NOT NULL,
    UNIQUE (run_id, sensor, source_key)
);

CREATE INDEX IF NOT EXISTS idx_events_run_time ON events(run_id, event_utc_ms, event_id);
CREATE INDEX IF NOT EXISTS idx_events_corr ON events(run_id, host, source_ip, event_utc_ms);

CREATE TABLE IF NOT EXISTS incidents (
    incident_id TEXT PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES runs(run_id) ON DELETE CASCADE,
    mode TEXT NOT NULL CHECK (mode IN ('live', 'replay', 'exercise_manual', 'exercise_auto')),
    category TEXT NOT NULL CHECK (category IN ('auth', 'file')),
    episode_key TEXT NOT NULL,
    host TEXT NOT NULL,
    source_ip TEXT,
    file_id TEXT,
    title TEXT NOT NULL,
    summary TEXT NOT NULL,
    risk_score INTEGER NOT NULL CHECK (risk_score >= 0 AND risk_score <= 100),
    confidence_score INTEGER NOT NULL CHECK (confidence_score >= 0 AND confidence_score <= 100),
    severity TEXT NOT NULL CHECK (severity IN ('low', 'medium', 'high', 'critical')),
    analyst_status TEXT NOT NULL DEFAULT 'Open' CHECK (analyst_status IN ('Open', 'Investigating', 'Closed')),
    containment_status TEXT NOT NULL DEFAULT 'none' CHECK (containment_status IN ('none', 'eligible', 'pending', 'blocked', 'expired', 'unblocked', 'failed', 'simulated')),
    recovery_status TEXT NOT NULL DEFAULT 'none' CHECK (recovery_status IN ('none', 'pending_approval', 'pending', 'restored', 'failed')),
    rule_version TEXT NOT NULL,
    score_breakdown_json TEXT NOT NULL,
    window_start_ms INTEGER NOT NULL,
    window_end_ms INTEGER NOT NULL,
    first_seen_ms INTEGER NOT NULL,
    last_seen_ms INTEGER NOT NULL,
    created_utc_ms INTEGER NOT NULL,
    updated_utc_ms INTEGER NOT NULL,
    UNIQUE (run_id, episode_key)
);

CREATE INDEX IF NOT EXISTS idx_incidents_queue ON incidents(analyst_status, risk_score DESC, last_seen_ms DESC, incident_id);

CREATE TABLE IF NOT EXISTS incident_events (
    incident_id TEXT NOT NULL REFERENCES incidents(incident_id) ON DELETE CASCADE,
    event_id TEXT NOT NULL REFERENCES events(event_id) ON DELETE CASCADE,
    role TEXT NOT NULL DEFAULT 'evidence',
    PRIMARY KEY (incident_id, event_id)
);

CREATE TABLE IF NOT EXISTS monitored_files (
    file_id TEXT PRIMARY KEY,
    basename TEXT NOT NULL UNIQUE,
    display_name TEXT,
    description TEXT,
    origin TEXT NOT NULL DEFAULT 'manifest',
    added_utc_ms INTEGER,
    baseline_hash TEXT NOT NULL,
    current_hash TEXT,
    state TEXT NOT NULL CHECK (state IN ('ok', 'modified', 'missing', 'restored')),
    last_checked_ms INTEGER NOT NULL,
    last_changed_ms INTEGER,
    last_verified_ms INTEGER,
    last_verify_result TEXT,
    last_verify_hash TEXT,
    evidence_copy_name TEXT,
    diff_excerpt TEXT,
    recovery_stage TEXT NOT NULL DEFAULT 'none' CHECK (recovery_stage IN ('none', 'diverged', 'previewed', 'pending', 'verified', 'failed'))
);

CREATE TABLE IF NOT EXISTS sensor_state (
    sensor TEXT PRIMARY KEY,
    status TEXT NOT NULL CHECK (status IN ('healthy_idle', 'active', 'permission_denied', 'unavailable', 'stale', 'stopped')),
    detail TEXT NOT NULL,
    cursor_value TEXT,
    last_heartbeat_ms INTEGER NOT NULL,
    last_event_ms INTEGER
);

CREATE TABLE IF NOT EXISTS actions (
    action_id TEXT PRIMARY KEY,
    idempotency_key TEXT UNIQUE,
    run_id TEXT REFERENCES runs(run_id) ON DELETE SET NULL,
    incident_id TEXT REFERENCES incidents(incident_id) ON DELETE SET NULL,
    file_id TEXT,
    action_type TEXT NOT NULL CHECK (action_type IN ('block', 'unblock', 'auto_block', 'restore', 'incident_status', 'auto_mode', 'replay')),
    actor TEXT NOT NULL CHECK (actor IN ('operator', 'policy', 'replay')),
    target TEXT NOT NULL,
    reason TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('pending', 'succeeded', 'failed', 'rejected', 'expired', 'indeterminate')),
    verification_status TEXT NOT NULL DEFAULT 'unverified' CHECK (verification_status IN ('unverified', 'verified', 'failed', 'simulated', 'not_applicable')),
    detail TEXT NOT NULL,
    requested_utc_ms INTEGER NOT NULL,
    completed_utc_ms INTEGER
);

CREATE INDEX IF NOT EXISTS idx_actions_time ON actions(requested_utc_ms DESC, action_id);

CREATE TABLE IF NOT EXISTS audit_log (
    audit_id TEXT PRIMARY KEY,
    action_id TEXT REFERENCES actions(action_id) ON DELETE SET NULL,
    incident_id TEXT,
    file_id TEXT,
    actor TEXT NOT NULL CHECK (actor IN ('operator', 'policy', 'replay')),
    event_type TEXT NOT NULL,
    reason TEXT NOT NULL,
    outcome TEXT NOT NULL,
    verification TEXT NOT NULL,
    detail TEXT NOT NULL,
    created_utc_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_audit_time ON audit_log(created_utc_ms DESC, audit_id);

CREATE TABLE IF NOT EXISTS runtime_settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL,
    updated_utc_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS console_sessions (
    session_id TEXT PRIMARY KEY,
    session_seq INTEGER NOT NULL,
    console_type TEXT NOT NULL CHECK (console_type IN ('lab', 'defender')),
    display_label TEXT,
    session_code TEXT NOT NULL,
    created_utc_ms INTEGER NOT NULL,
    last_seen_utc_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS console_activity (
    activity_seq INTEGER PRIMARY KEY AUTOINCREMENT,
    activity_id TEXT NOT NULL UNIQUE,
    created_utc_ms INTEGER NOT NULL,
    session_id TEXT,
    actor_display TEXT NOT NULL,
    origin_console TEXT NOT NULL CHECK (origin_console IN ('lab', 'defender', 'sensor', 'system')),
    provenance TEXT NOT NULL DEFAULT 'live' CHECK (provenance IN ('live', 'replay')),
    action_kind TEXT NOT NULL,
    command_text TEXT NOT NULL,
    target TEXT,
    outcome TEXT NOT NULL,
    severity TEXT NOT NULL CHECK (severity IN ('info', 'suspicious', 'dangerous')),
    severity_reason TEXT NOT NULL,
    operation_id TEXT,
    file_id TEXT,
    resulting_hash TEXT,
    incident_id TEXT,
    run_id TEXT
);

CREATE INDEX IF NOT EXISTS idx_console_activity_seq ON console_activity(activity_seq);
CREATE INDEX IF NOT EXISTS idx_console_activity_inc ON console_activity(incident_id, activity_seq);
CREATE INDEX IF NOT EXISTS idx_console_activity_op ON console_activity(operation_id, activity_seq);

CREATE TABLE IF NOT EXISTS ip_reputation_history (
    history_scope TEXT NOT NULL,
    source_ip TEXT NOT NULL,
    incident_id TEXT NOT NULL REFERENCES incidents(incident_id) ON DELETE CASCADE,
    event_time_ms INTEGER NOT NULL,
    created_utc_ms INTEGER NOT NULL,
    PRIMARY KEY (history_scope, incident_id)
);

CREATE INDEX IF NOT EXISTS idx_ip_rep_lookup ON ip_reputation_history(history_scope, source_ip, event_time_ms);

INSERT OR IGNORE INTO schema_migrations(version, applied_utc_ms) VALUES (1, strftime('%s','now') * 1000);
INSERT OR IGNORE INTO schema_migrations(version, applied_utc_ms) VALUES (2, strftime('%s','now') * 1000);
