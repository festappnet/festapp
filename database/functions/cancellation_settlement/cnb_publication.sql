ALTER TABLE eshop.cancellation_cnb_rates
  ADD COLUMN publication_pending boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT cancellation_cnb_pending_uses_previous CHECK (
    NOT publication_pending OR fixing_on < requested_on
  );

CREATE OR REPLACE FUNCTION public.store_cancellation_cnb_pending_rate(
 p_requested date,p_fixing date,p_units integer,p_rate numeric,p_source text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF p_requested IS DISTINCT FROM (clock_timestamp() AT TIME ZONE 'Europe/Prague')::date
   OR p_requested-p_fixing NOT BETWEEN 1 AND 7 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;
 INSERT INTO eshop.cancellation_cnb_rates AS saved
  (requested_on,fixing_on,units,rate,source,publication_pending)
 VALUES(p_requested,p_fixing,p_units,p_rate,p_source,true)
 ON CONFLICT(requested_on) DO UPDATE SET
  fixing_on=excluded.fixing_on,units=excluded.units,rate=excluded.rate,
  source=excluded.source,verified_at=excluded.verified_at
 WHERE saved.publication_pending;
END $$;
REVOKE ALL ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) TO service_role;
