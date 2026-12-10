-- Row level security for Supabase.
--
-- Supabase serves every table in the public schema through its REST API using the
-- public "anon" key that ships in the web page. Row level security decides what that
-- key may do:
--   * Reference and environmental data (no personal information) can be read by anyone.
--   * Personal tables (users, profiles, alerts, check-ins, ...) get no policy, so they
--     are closed to the API. The SQL editor and the service-role key still see everything.
-- When the app moves to Supabase Auth, add per-user policies such as
--   USING (user_id = (SELECT id FROM app_user WHERE auth_id = auth.uid())).

BEGIN;

DO $$
DECLARE t text;
BEGIN
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    END LOOP;

    FOREACH t IN ARRAY ARRAY[
        'health_condition', 'activity', 'river_cell', 'district', 'location', 'place',
        'data_source', 'air_quality_reading', 'weather_reading', 'river_discharge', 'flood_risk',
        'prediction_model', 'model_horizon_score', 'prediction', 'recommendation_rule'
    ] LOOP
        EXECUTE format('CREATE POLICY "Public read" ON public.%I FOR SELECT TO anon, authenticated USING (true)', t);
    END LOOP;
END $$;

COMMIT;
