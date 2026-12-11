-- SQL run by the AirWise API (supabase/functions/api/handler.js).
-- $1, $2, ... are filled in by the function; user ids always come from the
-- signed session token, never from the browser. Multi-step operations run in
-- one transaction. Every change also writes a row to audit_log.

-- ===== Sign in / register =====
-- login: find the user; the PBKDF2 password hash is checked in the function
SELECT * FROM app_user WHERE email = $1;
INSERT INTO audit_log (user_id, action) VALUES ($1, 'signed in');

-- register (transaction)
SELECT 1 FROM app_user WHERE email = $1;
INSERT INTO app_user (full_name, email, password_hash) VALUES ($1, $2, $3) RETURNING *;
-- + default health profile (see "Health profile")
INSERT INTO audit_log (user_id, action) VALUES ($1, 'registered a new account');

-- every signed-in request: the token's user must still exist and be active
SELECT * FROM app_user WHERE user_id = $1;

-- ===== Public data (no sign-in) =====
SELECT * FROM recommendation_rule ORDER BY rule_id;
SELECT activity_id, intensity FROM activity;
SELECT setting_key, value FROM system_setting;
SELECT c.*, u.full_name FROM check_in c LEFT JOIN app_user u USING (user_id)
WHERE NOT c.is_sample AND c.created_at > now() - interval '36 hours'
ORDER BY c.created_at DESC LIMIT 500;
SELECT * FROM data_source ORDER BY source_id;
SELECT m.*, u.full_name FROM prediction_model m
LEFT JOIN app_user u ON u.user_id = m.trained_by ORDER BY version;

-- ===== A user's own data =====
SELECT p.user_id, p.age_group, p.has_children, p.home_location_id, p.home_district_id, p.notify_channel,
       coalesce((SELECT array_agg(condition_id ORDER BY condition_id) FROM profile_condition c WHERE c.profile_id = p.profile_id), '{}') AS cond,
       coalesce((SELECT array_agg(activity_id ORDER BY activity_id) FROM profile_activity a WHERE a.profile_id = p.profile_id), '{}') AS acts
FROM health_profile p WHERE p.user_id = ANY($1);
SELECT user_id, location_id FROM saved_location WHERE user_id = ANY($1) ORDER BY saved_at;
SELECT * FROM alert WHERE user_id = $1 ORDER BY alert_id;          -- admin: all alerts
SELECT * FROM notification WHERE user_id = $1 ORDER BY created_at DESC LIMIT 100;
SELECT f.*, r.activity_id, r.location_id FROM feedback f JOIN recommendation r USING (rec_id)
WHERE $2 /* is admin */ OR f.user_id = $1 ORDER BY f.created_at DESC LIMIT 300;
-- admin only
SELECT * FROM app_user ORDER BY user_id;
SELECT l.*, u.full_name FROM audit_log l LEFT JOIN app_user u USING (user_id)
ORDER BY created_at DESC LIMIT 200;

-- ===== Health profile (transaction) =====
UPDATE app_user SET password_hash = $2 WHERE user_id = $1;        -- only when changing password
UPDATE app_user SET full_name = $2 WHERE user_id = $1;
INSERT INTO health_profile (user_id, age_group, has_children, home_location_id, home_district_id, notify_channel)
VALUES ($1, $2, $3, $4, $5, $6)
ON CONFLICT (user_id) DO UPDATE SET age_group = excluded.age_group, has_children = excluded.has_children,
  home_location_id = excluded.home_location_id, home_district_id = excluded.home_district_id,
  notify_channel = excluded.notify_channel
RETURNING profile_id;
DELETE FROM profile_condition WHERE profile_id = $1;
DELETE FROM profile_activity WHERE profile_id = $1;
INSERT INTO profile_condition VALUES ($1, $2);                    -- once per condition
INSERT INTO profile_activity VALUES ($1, $2);                     -- once per activity
INSERT INTO saved_location (user_id, location_id) VALUES ($1, $2) ON CONFLICT DO NOTHING;
INSERT INTO audit_log (user_id, action) VALUES ($1, 'updated health profile');

UPDATE app_user SET preferred_scale = $2 WHERE user_id = $1;       -- scale switch
UPDATE health_profile SET home_district_id = $2 WHERE user_id = $1;  -- "set as my area"

-- ===== Saved places =====
INSERT INTO saved_location (user_id, location_id) VALUES ($1, $2) ON CONFLICT DO NOTHING;
DELETE FROM saved_location WHERE user_id = $1 AND location_id = $2;

-- ===== Alerts and notifications =====
INSERT INTO alert (user_id, location_id, alert_type, threshold, trigger_mode)
VALUES ($1, $2, $3, $4, $5) RETURNING *;
UPDATE alert SET is_active = NOT is_active WHERE alert_id = $1 AND user_id = $2 RETURNING *;
DELETE FROM alert WHERE alert_id = $1 AND user_id = $2;
SELECT 1 FROM alert WHERE alert_id = $1 AND user_id = $2;         -- must be the user's own alert
INSERT INTO notification (user_id, alert_id, message, channel) VALUES ($1, $2, $3, $4) RETURNING *;
UPDATE notification SET is_read = true WHERE notification_id = $1 AND user_id = $2;
UPDATE notification SET is_read = true WHERE user_id = $1;         -- mark all read

-- ===== Recommendations and feedback =====
INSERT INTO recommendation (user_id, activity_id, location_id, status, window_start, window_end)
VALUES ($1, $2, $3, $4, $5, $6);
-- feedback (transaction)
SELECT rec_id FROM recommendation WHERE user_id = $1 AND activity_id = $2 AND location_id = $3
ORDER BY created_at DESC LIMIT 1;
INSERT INTO feedback (rec_id, user_id, rating, comment) VALUES ($1, $2, $3, $4)
ON CONFLICT (rec_id, user_id) DO UPDATE SET rating = excluded.rating, comment = excluded.comment, created_at = now();

-- ===== Daily check-in: one per user per day (transaction) =====
SELECT checkin_id FROM check_in WHERE user_id = $1 AND created_at::date = now()::date;
INSERT INTO check_in (user_id, location_id, district_id, area, air_look, smoke_smell, rain_now, flooding, breathing, danger_level)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING *;
-- or, when one already exists today
UPDATE check_in SET location_id = $2, district_id = $3, area = $4, air_look = $5, smoke_smell = $6,
  rain_now = $7, flooding = $8, breathing = $9, danger_level = $10, created_at = now()
WHERE checkin_id = $1 RETURNING *;

-- ===== Admin (role checked against app_user first) =====
UPDATE app_user SET status = coalesce($2, status), role = coalesce($3, role) WHERE user_id = $1 RETURNING *;
UPDATE check_in SET is_hidden = $2 WHERE checkin_id = $1;
UPDATE recommendation_rule SET go_max_aqi = $2, caution_max_aqi = $3, advice = $4 WHERE rule_id = $1;
UPDATE activity SET intensity = $2 WHERE activity_id = $1;
INSERT INTO system_setting (setting_key, value, updated_by) VALUES ($1, $2, $3)  -- flood_thresholds, forecast_source
ON CONFLICT (setting_key) DO UPDATE SET value = excluded.value, updated_by = excluded.updated_by, updated_at = now();
UPDATE data_source SET is_active = NOT is_active WHERE source_id = $1 RETURNING *;
UPDATE data_source SET last_sync = now(), record_count = coalesce($2, record_count) WHERE source_id = $1 RETURNING *;

-- save a trained model (transaction)
UPDATE prediction_model SET is_active = false WHERE is_active;    -- only when the new one is active
INSERT INTO prediction_model (version, window_days, trained_at, trained_by, weights, mae_ugm3, rmse_ugm3, r2, n_train, n_test, is_active)
VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
ON CONFLICT (version) DO UPDATE SET is_active = excluded.is_active RETURNING model_id;
INSERT INTO model_horizon_score VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (model_id, lead_hours) DO NOTHING;

-- activate a model version (transaction)
UPDATE prediction_model SET is_active = false WHERE is_active;
UPDATE prediction_model SET is_active = true WHERE version = $1;

-- audit trail for every change
INSERT INTO audit_log (user_id, action) VALUES ($1, $2);
