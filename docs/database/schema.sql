-- AirWise database schema (PostgreSQL 15+; on Supabase run supabase.sql, which adds row level security)
--
-- Five areas:
--   A. Users and personalisation   app_user, health_profile, health_condition, profile_condition,
--                                  activity, profile_activity, saved_location
--   B. Geography                   river_cell, district, location, place
--   C. Environmental data          data_source, air_quality_reading, weather_reading,
--                                  river_discharge, flood_risk
--   D. Forecasting                 prediction_model, model_horizon_score, prediction
--   E. Alerts, advice, community   alert, notification, recommendation_rule, recommendation,
--                                  feedback, check_in, audit_log, system_setting
--
-- Conventions
--   * Pollutant concentrations are stored in µg/m³ as delivered by CAMS. Index values
--     (Malaysia API, US AQI) are derived from PM2.5 when shown and are not stored.
--   * Air-quality thresholds (alerts, rules) are stored in US AQI; the app converts them
--     to and from the Malaysia API for display.
--   * All timestamps are timestamptz (UTC).

BEGIN;

-- ============ A. Users and personalisation ============

CREATE TABLE app_user (
    user_id          serial       PRIMARY KEY,
    full_name        varchar(100) NOT NULL,
    email            varchar(254) NOT NULL UNIQUE,
    password_hash    varchar(255) NOT NULL,
    role             varchar(10)  NOT NULL DEFAULT 'user'   CHECK (role IN ('user', 'admin')),
    status           varchar(10)  NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'inactive')),
    preferred_scale  varchar(2)   NOT NULL DEFAULT 'my'     CHECK (preferred_scale IN ('my', 'us')),
    created_at       timestamptz  NOT NULL DEFAULT now()
);

CREATE TABLE health_condition (
    condition_id  varchar(20)  PRIMARY KEY,           -- 'asthma', 'heart', ...
    name          varchar(60)  NOT NULL UNIQUE
);

CREATE TABLE activity (
    activity_id   varchar(20)  PRIMARY KEY,           -- 'run', 'walk', ...
    name          varchar(60)  NOT NULL UNIQUE,
    intensity     varchar(10)  NOT NULL CHECK (intensity IN ('Low', 'Moderate', 'High')),
    is_outdoor    boolean      NOT NULL,
    for_children  boolean      NOT NULL DEFAULT false
);

-- ============ B. Geography ============

-- A GloFAS river grid cell (about 5 km) and its long-term daily discharge percentiles.
-- The flood score compares today's discharge with these.
-- latitude/longitude stay null until scripts/update_data.py --calibrate-districts has found
-- which cell the stored percentiles belong to; uncalibrated cells get no new discharge rows.
CREATE TABLE river_cell (
    cell_id      serial        PRIMARY KEY,
    latitude     numeric(7,4),
    longitude    numeric(7,4),
    period       varchar(9),                         -- years the percentiles cover, e.g. '1995-2026'
    p50_m3s      numeric(10,2) NOT NULL,
    p75_m3s      numeric(10,2) NOT NULL,
    p90_m3s      numeric(10,2) NOT NULL,
    p95_m3s      numeric(10,2) NOT NULL,
    p99_m3s      numeric(10,2) NOT NULL,
    max_m3s      numeric(10,2) NOT NULL,
    UNIQUE (latitude, longitude),
    CHECK ((latitude IS NULL) = (longitude IS NULL)),
    CHECK (p50_m3s <= p75_m3s AND p75_m3s <= p90_m3s AND p90_m3s <= p95_m3s
           AND p95_m3s <= p99_m3s AND p99_m3s <= max_m3s)
);

CREATE TABLE district (
    district_id     varchar(40)  PRIMARY KEY,
    name            varchar(80)  NOT NULL,
    state           varchar(40)  NOT NULL,
    centroid_lat    numeric(7,4) NOT NULL,
    centroid_lng    numeric(7,4) NOT NULL,
    boundary        jsonb        NOT NULL,           -- GeoJSON polygon(s) from geoBoundaries
    river_cell_id   integer      NOT NULL REFERENCES river_cell (cell_id),
    UNIQUE (name, state)
);

-- The 13 monitored cities that have full hourly history and forecasts.
CREATE TABLE location (
    location_id    varchar(4)   PRIMARY KEY,         -- 'kl', 'pj', ...
    name           varchar(60)  NOT NULL UNIQUE,
    state          varchar(40)  NOT NULL,
    latitude       numeric(7,4) NOT NULL,
    longitude      numeric(7,4) NOT NULL,
    district_id    varchar(40)  NOT NULL REFERENCES district (district_id),
    river_cell_id  integer      NOT NULL REFERENCES river_cell (cell_id)
);

-- Gazetteer used by the search box (GeoNames, about 21 000 places).
CREATE TABLE place (
    place_id     serial       PRIMARY KEY,
    name         varchar(100) NOT NULL,
    latitude     numeric(7,4) NOT NULL,
    longitude    numeric(7,4) NOT NULL,
    district_id  varchar(40)  NOT NULL REFERENCES district (district_id),
    population   integer      NOT NULL DEFAULT 0 CHECK (population >= 0)
);
CREATE INDEX place_name_idx ON place (lower(name));

-- ============ A. Users and personalisation (continued) ============

CREATE TABLE health_profile (
    profile_id        serial       PRIMARY KEY,
    user_id           integer      NOT NULL UNIQUE REFERENCES app_user (user_id) ON DELETE CASCADE,
    age_group         varchar(10)  NOT NULL DEFAULT 'adult' CHECK (age_group IN ('child', 'adult', 'senior')),
    has_children      boolean      NOT NULL DEFAULT false,
    home_location_id  varchar(4)   NOT NULL REFERENCES location (location_id),
    home_district_id  varchar(40)  REFERENCES district (district_id),
    notify_channel    varchar(10)  NOT NULL DEFAULT 'inapp' CHECK (notify_channel IN ('inapp', 'email'))
);

CREATE TABLE profile_condition (
    profile_id    integer     NOT NULL REFERENCES health_profile (profile_id) ON DELETE CASCADE,
    condition_id  varchar(20) NOT NULL REFERENCES health_condition (condition_id),
    PRIMARY KEY (profile_id, condition_id)
);

CREATE TABLE profile_activity (
    profile_id   integer     NOT NULL REFERENCES health_profile (profile_id) ON DELETE CASCADE,
    activity_id  varchar(20) NOT NULL REFERENCES activity (activity_id),
    PRIMARY KEY (profile_id, activity_id)
);

CREATE TABLE saved_location (
    user_id      integer     NOT NULL REFERENCES app_user (user_id) ON DELETE CASCADE,
    location_id  varchar(4)  NOT NULL REFERENCES location (location_id),
    saved_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, location_id)
);

-- ============ C. Environmental data ============

CREATE TABLE data_source (
    source_id     serial       PRIMARY KEY,
    name          varchar(100) NOT NULL UNIQUE,
    source_type   varchar(20)  NOT NULL CHECK (source_type IN ('Air quality', 'Weather', 'Flood')),
    endpoint      varchar(255) NOT NULL,
    interval_min  integer      NOT NULL CHECK (interval_min > 0),
    is_active     boolean      NOT NULL DEFAULT true,
    last_sync     timestamptz,
    record_count  bigint       NOT NULL DEFAULT 0
);

-- Hourly readings belong to either a city (location) or a district, never both.
CREATE TABLE air_quality_reading (
    reading_id   bigserial    PRIMARY KEY,
    location_id  varchar(4)   REFERENCES location (location_id),
    district_id  varchar(40)  REFERENCES district (district_id),
    source_id    integer      NOT NULL REFERENCES data_source (source_id),
    observed_at  timestamptz  NOT NULL,
    is_forecast  boolean      NOT NULL DEFAULT false,
    pm25         numeric(6,1) CHECK (pm25 >= 0),
    pm10         numeric(6,1) CHECK (pm10 >= 0),
    o3           numeric(6,1) CHECK (o3 >= 0),
    no2          numeric(6,1) CHECK (no2 >= 0),
    co           numeric(7,1) CHECK (co >= 0),
    so2          numeric(6,1) CHECK (so2 >= 0),
    CHECK ((location_id IS NULL) <> (district_id IS NULL))
);
CREATE UNIQUE INDEX aq_location_time_uq ON air_quality_reading (location_id, observed_at) WHERE location_id IS NOT NULL;
CREATE UNIQUE INDEX aq_district_time_uq ON air_quality_reading (district_id, observed_at) WHERE district_id IS NOT NULL;

CREATE TABLE weather_reading (
    weather_id      bigserial    PRIMARY KEY,
    location_id     varchar(4)   REFERENCES location (location_id),
    district_id     varchar(40)  REFERENCES district (district_id),
    source_id       integer      NOT NULL REFERENCES data_source (source_id),
    observed_at     timestamptz  NOT NULL,
    is_forecast     boolean      NOT NULL DEFAULT false,
    temperature_c   numeric(4,1),
    humidity_pct    numeric(4,1) CHECK (humidity_pct BETWEEN 0 AND 100),
    wind_speed_ms   numeric(5,2) CHECK (wind_speed_ms >= 0),
    rainfall_mm     numeric(6,2) CHECK (rainfall_mm >= 0),
    CHECK ((location_id IS NULL) <> (district_id IS NULL))
);
CREATE UNIQUE INDEX wx_location_time_uq ON weather_reading (location_id, observed_at) WHERE location_id IS NOT NULL;
CREATE UNIQUE INDEX wx_district_time_uq ON weather_reading (district_id, observed_at) WHERE district_id IS NOT NULL;

CREATE TABLE river_discharge (
    cell_id        integer       NOT NULL REFERENCES river_cell (cell_id),
    flow_date      date          NOT NULL,
    source_id      integer       NOT NULL REFERENCES data_source (source_id),
    discharge_m3s  numeric(10,2) NOT NULL CHECK (discharge_m3s >= 0),
    is_forecast    boolean       NOT NULL DEFAULT false,
    PRIMARY KEY (cell_id, flow_date)
);

-- Daily flood score per city or district (score = river part up to 60 + rain up to 25
-- + community reports up to 30, capped at 100).
CREATE TABLE flood_risk (
    flood_id          bigserial    PRIMARY KEY,
    location_id       varchar(4)   REFERENCES location (location_id),
    district_id       varchar(40)  REFERENCES district (district_id),
    forecast_date     date         NOT NULL,
    discharge_m3s     numeric(10,2),
    river_percentile  numeric(5,2) CHECK (river_percentile BETWEEN 0 AND 100),
    rain_mm           numeric(6,2) CHECK (rain_mm >= 0),
    report_boost      smallint     NOT NULL DEFAULT 0 CHECK (report_boost BETWEEN 0 AND 30),
    score             smallint     NOT NULL CHECK (score BETWEEN 0 AND 100),
    level             varchar(10)  NOT NULL CHECK (level IN ('Low', 'Moderate', 'High', 'Severe')),
    computed_at       timestamptz  NOT NULL DEFAULT now(),
    CHECK ((location_id IS NULL) <> (district_id IS NULL))
);
CREATE UNIQUE INDEX flood_location_day_uq ON flood_risk (location_id, forecast_date) WHERE location_id IS NOT NULL;
CREATE UNIQUE INDEX flood_district_day_uq ON flood_risk (district_id, forecast_date) WHERE district_id IS NOT NULL;

-- ============ D. Forecasting ============

CREATE TABLE prediction_model (
    model_id     serial       PRIMARY KEY,
    version      integer      NOT NULL UNIQUE,
    algorithm    varchar(60)  NOT NULL DEFAULT 'Ridge linear regression (autoregressive)',
    window_days  smallint     NOT NULL CHECK (window_days IN (7, 14, 30)),
    trained_at   timestamptz  NOT NULL DEFAULT now(),
    trained_by   integer      REFERENCES app_user (user_id) ON DELETE SET NULL,
    weights      jsonb        NOT NULL,              -- one coefficient per input feature
    mae_ugm3     numeric(6,2) NOT NULL,
    rmse_ugm3    numeric(6,2) NOT NULL,
    r2           numeric(5,3),
    n_train      integer      NOT NULL,
    n_test       integer      NOT NULL,
    is_active    boolean      NOT NULL DEFAULT false
);
-- At most one model is active at a time.
CREATE UNIQUE INDEX one_active_model ON prediction_model (is_active) WHERE is_active;

-- The admin page's "accuracy by lead time" table: mean absolute error in US AQI points.
CREATE TABLE model_horizon_score (
    model_id         integer      NOT NULL REFERENCES prediction_model (model_id) ON DELETE CASCADE,
    lead_hours       smallint     NOT NULL CHECK (lead_hours BETWEEN 1 AND 72),
    test_runs        integer      NOT NULL,
    model_mae        numeric(6,2) NOT NULL,
    persistence_mae  numeric(6,2) NOT NULL,
    same_hour_mae    numeric(6,2) NOT NULL,
    PRIMARY KEY (model_id, lead_hours)
);

CREATE TABLE prediction (
    prediction_id  bigserial    PRIMARY KEY,
    model_id       integer      NOT NULL REFERENCES prediction_model (model_id) ON DELETE CASCADE,
    location_id    varchar(4)   NOT NULL REFERENCES location (location_id),
    issued_at      timestamptz  NOT NULL,
    target_time    timestamptz  NOT NULL,
    pred_pm25      numeric(6,1) NOT NULL,
    lower_pm25     numeric(6,1) NOT NULL,
    upper_pm25     numeric(6,1) NOT NULL,
    UNIQUE (model_id, location_id, issued_at, target_time),
    CHECK (target_time > issued_at AND lower_pm25 <= pred_pm25 AND pred_pm25 <= upper_pm25)
);

-- ============ E. Alerts, advice, community ============

CREATE TABLE alert (
    alert_id      serial      PRIMARY KEY,
    user_id       integer     NOT NULL REFERENCES app_user (user_id) ON DELETE CASCADE,
    location_id   varchar(4)  NOT NULL REFERENCES location (location_id),
    alert_type    varchar(5)  NOT NULL CHECK (alert_type IN ('air', 'flood')),
    threshold     smallint    NOT NULL,              -- air: US AQI; flood: level 1-3
    trigger_mode  varchar(10) NOT NULL CHECK (trigger_mode IN ('current', 'forecast')),
    is_active     boolean     NOT NULL DEFAULT true,
    created_at    timestamptz NOT NULL DEFAULT now(),
    CHECK ((alert_type = 'air'   AND threshold BETWEEN 0 AND 500)
        OR (alert_type = 'flood' AND threshold BETWEEN 1 AND 3))
);

CREATE TABLE notification (
    notification_id  bigserial    PRIMARY KEY,
    user_id          integer      NOT NULL REFERENCES app_user (user_id) ON DELETE CASCADE,
    alert_id         integer      REFERENCES alert (alert_id) ON DELETE SET NULL,
    message          varchar(300) NOT NULL,
    channel          varchar(10)  NOT NULL CHECK (channel IN ('inapp', 'email')),
    created_at       timestamptz  NOT NULL DEFAULT now(),
    is_read          boolean      NOT NULL DEFAULT false
);
CREATE INDEX notification_user_unread_idx ON notification (user_id) WHERE NOT is_read;

CREATE TABLE recommendation_rule (
    rule_id          serial       PRIMARY KEY,
    health_group     varchar(10)  NOT NULL CHECK (health_group IN ('General', 'Sensitive')),
    intensity        varchar(10)  NOT NULL CHECK (intensity IN ('Low', 'Moderate', 'High')),
    go_max_aqi       smallint     NOT NULL,          -- US AQI
    caution_max_aqi  smallint     NOT NULL,
    advice           varchar(300) NOT NULL,
    UNIQUE (health_group, intensity),
    CHECK (0 < go_max_aqi AND go_max_aqi < caution_max_aqi AND caution_max_aqi <= 500)
);

CREATE TABLE recommendation (
    rec_id        bigserial   PRIMARY KEY,
    user_id       integer     NOT NULL REFERENCES app_user (user_id) ON DELETE CASCADE,
    activity_id   varchar(20) NOT NULL REFERENCES activity (activity_id),
    location_id   varchar(4)  NOT NULL REFERENCES location (location_id),
    rule_id       integer     REFERENCES recommendation_rule (rule_id) ON DELETE SET NULL,
    status        varchar(10) NOT NULL CHECK (status IN ('go', 'caution', 'avoid')),
    window_start  timestamptz,                       -- best time window, if there is one
    window_end    timestamptz,
    created_at    timestamptz NOT NULL DEFAULT now(),
    CHECK (window_end IS NULL OR window_end > window_start)
);

CREATE TABLE feedback (
    feedback_id  bigserial    PRIMARY KEY,
    rec_id       bigint       NOT NULL REFERENCES recommendation (rec_id) ON DELETE CASCADE,
    user_id      integer      NOT NULL REFERENCES app_user (user_id) ON DELETE CASCADE,
    rating       smallint     NOT NULL CHECK (rating IN (0, 1)),   -- 0 = not helpful, 1 = helpful
    comment      varchar(500),
    created_at   timestamptz  NOT NULL DEFAULT now(),
    UNIQUE (rec_id, user_id)
);

-- Daily community check-in. Demo samples have no user and are excluded from scores.
CREATE TABLE check_in (
    checkin_id    bigserial   PRIMARY KEY,
    user_id       integer     REFERENCES app_user (user_id) ON DELETE SET NULL,
    location_id   varchar(4)  NOT NULL REFERENCES location (location_id),
    district_id   varchar(40) REFERENCES district (district_id),
    area          varchar(80),
    air_look      smallint    NOT NULL CHECK (air_look BETWEEN 0 AND 2),   -- clear / hazy / very hazy
    smoke_smell   boolean     NOT NULL,
    rain_now      smallint    NOT NULL CHECK (rain_now BETWEEN 0 AND 2),   -- none / light / heavy
    flooding      smallint    NOT NULL CHECK (flooding BETWEEN 0 AND 3),   -- none ... severe
    breathing     smallint    NOT NULL CHECK (breathing BETWEEN 0 AND 2),  -- fine / some / bad
    danger_level  smallint    NOT NULL CHECK (danger_level BETWEEN 0 AND 3),
    is_sample     boolean     NOT NULL DEFAULT false,
    is_hidden     boolean     NOT NULL DEFAULT false,  -- hidden by an admin
    created_at    timestamptz NOT NULL DEFAULT now(),
    CHECK (is_sample OR user_id IS NOT NULL)
);
CREATE INDEX check_in_location_day_idx ON check_in (location_id, created_at);

CREATE TABLE audit_log (
    log_id      bigserial    PRIMARY KEY,
    user_id     integer      REFERENCES app_user (user_id) ON DELETE SET NULL,
    action      varchar(200) NOT NULL,
    created_at  timestamptz  NOT NULL DEFAULT now()
);

-- System-wide settings an admin can change, e.g. forecast_source = 'cams' | 'model',
-- flood_thresholds = '[25,50,75]'.
CREATE TABLE system_setting (
    setting_key  varchar(40)  PRIMARY KEY,
    value        jsonb        NOT NULL,
    updated_by   integer      REFERENCES app_user (user_id) ON DELETE SET NULL,
    updated_at   timestamptz  NOT NULL DEFAULT now()
);

-- ============ Derived values ============

-- Malaysia API sub-index for PM2.5 (DOE breakpoints) and US AQI (EPA, 2024 breakpoints).
-- Concentration is rounded to 0.1 µg/m³ first, as both agencies do. The inner round(…, 6)
-- stops division noise turning an exact .5 (e.g. PM2.5 43.8 -> API 75.5) into .4999.
CREATE FUNCTION pm25_index(pm numeric, scale text) RETURNS integer
LANGUAGE sql IMMUTABLE STRICT SET search_path = '' AS $$
    SELECT CASE WHEN c <= ch THEN round(round((ih - il) / (ch - cl) * (c - cl) + il, 6))::int ELSE 500 END
    FROM (SELECT round(greatest(pm, 0), 1) AS c) x,
    LATERAL (
        SELECT * FROM (VALUES
            ('my', 0.0, 12.0, 0, 50), ('my', 12.1, 75.5, 51, 100), ('my', 75.6, 150.4, 101, 200),
            ('my', 150.5, 250.4, 201, 300), ('my', 250.5, 350.4, 301, 400), ('my', 350.5, 500.4, 401, 500),
            ('us', 0.0, 9.0, 0, 50), ('us', 9.1, 35.4, 51, 100), ('us', 35.5, 55.4, 101, 150),
            ('us', 55.5, 125.4, 151, 200), ('us', 125.5, 225.4, 201, 300), ('us', 225.5, 325.4, 301, 500)
        ) b(sc, cl, ch, il, ih)
        WHERE sc = scale AND (c <= ch OR ch = CASE scale WHEN 'my' THEN 500.4 ELSE 325.4 END)
        ORDER BY ch LIMIT 1
    ) bp
$$;

CREATE FUNCTION api_category(api integer) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path = '' AS $$
    SELECT CASE WHEN api <= 50 THEN 'Good' WHEN api <= 100 THEN 'Moderate' WHEN api <= 200 THEN 'Unhealthy'
                WHEN api <= 300 THEN 'Very unhealthy' ELSE 'Hazardous' END
$$;

-- Latest measured (not forecast) air quality per city, as on the dashboard.
-- security_invoker: the view uses the caller's permissions, so row level security still applies.
CREATE VIEW current_air WITH (security_invoker = true) AS
SELECT DISTINCT ON (r.location_id)
       r.location_id, l.name, r.observed_at, r.pm25,
       public.pm25_index(r.pm25, 'my') AS malaysia_api,
       public.api_category(public.pm25_index(r.pm25, 'my')) AS category,
       public.pm25_index(r.pm25, 'us') AS us_aqi
FROM air_quality_reading r
JOIN location l USING (location_id)
WHERE r.location_id IS NOT NULL AND NOT r.is_forecast
ORDER BY r.location_id, r.observed_at DESC;

COMMIT;
