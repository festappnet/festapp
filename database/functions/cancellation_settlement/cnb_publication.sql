ALTER TABLE eshop.cancellation_cnb_fetches
  ADD COLUMN publication_pending_checked_at timestamptz;

CREATE OR REPLACE FUNCTION public.store_cancellation_cnb_pending_rate(
 p_requested date,p_fixing date,p_units integer,p_rate numeric,p_source text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE checked_at timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_requested IS DISTINCT FROM (checked_at AT TIME ZONE 'Europe/Prague')::date
   OR p_requested-p_fixing NOT BETWEEN 1 AND 7 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;
 -- This rate covers yesterday, even when the fixing itself is from before a
 -- holiday. Leave today's exact cache empty so its scheduled refresh still runs.
 PERFORM public.store_cancellation_cnb_rate(p_requested-1,p_fixing,p_units,p_rate,p_source);
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates r
   WHERE r.requested_on=p_requested-1 AND r.fixing_on=p_fixing
    AND r.units=p_units AND r.rate=p_rate) THEN
  RAISE data_exception USING MESSAGE='CANCELLATION_FIXING_CONFLICT'; END IF;
 INSERT INTO eshop.cancellation_cnb_fetches AS saved
  (requested_on,attempted_at,publication_pending_checked_at)
 VALUES(p_requested,checked_at,checked_at)
 ON CONFLICT(requested_on) DO UPDATE SET publication_pending_checked_at=
  greatest(saved.publication_pending_checked_at,excluded.publication_pending_checked_at);
END $$;
REVOKE ALL ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) TO service_role;
