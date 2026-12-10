-- Row level security for Supabase.
-- Public data is readable with the anon key; personal tables have no policy, so the API cannot reach them.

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
