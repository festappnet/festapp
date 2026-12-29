-- Run in the pg_cron control database as the existing email job owner.
-- Pass -v target_database=... -v action=pause|activate|restore.
\set ON_ERROR_STOP on
BEGIN;
SELECT set_config('festapp.email_cron.target', :'target_database', true),
       set_config('festapp.email_cron.action', :'action', true);
DO $$
DECLARE
 target text := current_setting('festapp.email_cron.target');
 action text := current_setting('festapp.email_cron.action');
 delivery_name constant text := 'festapp_canonical_process_email_queue';
 history_name constant text := 'festapp_canonical_email_history';
 legacy_command constant text := 'SELECT public.recover_email_delivery()';
 delivery_command constant text := 'CALL public.run_email_delivery_recovery()';
 history_command constant text := 'CALL public.run_email_history_maintenance()';
 delivery cron.job;
 history cron.job;
BEGIN
 IF current_database() IS DISTINCT FROM current_setting('cron.database_name',true)
  OR NOT EXISTS(SELECT FROM pg_database WHERE datname=target)
  OR action NOT IN ('pause','activate','restore') THEN
  RAISE EXCEPTION 'verify the control database, application database and action';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtext('festapp.email.crons'));
 SELECT * INTO STRICT delivery FROM cron.job WHERE jobname=delivery_name;
 SELECT * INTO history FROM cron.job WHERE jobname=history_name;
 IF delivery.database<>target OR delivery.username<>current_user
  OR delivery.command NOT IN (legacy_command,delivery_command)
  OR (history.jobid IS NOT NULL AND
    (history.database<>target OR history.username<>current_user OR history.command<>history_command))
  OR EXISTS(SELECT FROM cron.job j WHERE j.database=target AND j.active
    AND coalesce(j.jobname,'') NOT IN (delivery_name,history_name)
    AND (j.jobname='process_email_queue'
     OR j.command ~* '(recover_email_delivery|run_email_delivery_recovery|run_email_history_maintenance|maintain_email_history|maintain_buyer_email|maintain_email_feedback_history|recover_scheduled_emails)')) THEN
  RAISE EXCEPTION 'unexpected email job or owner';
 END IF;
 IF action='pause' THEN
  PERFORM cron.alter_job(delivery.jobid,active=>false);
  IF history.jobid IS NOT NULL THEN
   PERFORM cron.alter_job(history.jobid,active=>false);
  END IF;
  RETURN;
 END IF;
 IF delivery.active OR coalesce(history.active,false) OR EXISTS(
  SELECT FROM cron.job_run_details WHERE jobid IN (delivery.jobid,history.jobid)
   AND status IN ('starting','connecting','sending','running')
 ) OR EXISTS(
  SELECT FROM pg_stat_activity a WHERE a.datname=target AND a.state='active'
   AND a.query IN (legacy_command,delivery_command,history_command)
 ) THEN
  RAISE EXCEPTION 'pause and drain the existing email jobs before changing owners';
 END IF;
 IF action='activate' THEN
  IF history.jobid IS NULL THEN
   PERFORM cron.schedule_in_database(history_name,'*/1 * * * *',history_command,target);
  ELSE
   PERFORM cron.alter_job(history.jobid,schedule=>'*/1 * * * *',active=>true);
  END IF;
  PERFORM cron.alter_job(delivery.jobid,schedule=>'*/1 * * * *',command=>delivery_command,active=>true);
 ELSE
  PERFORM cron.alter_job(delivery.jobid,schedule=>'*/1 * * * *',command=>legacy_command,active=>true);
 END IF;
END $$;
SELECT jobid,jobname,schedule,database,username,command,active
FROM cron.job WHERE jobname IN ('festapp_canonical_process_email_queue','festapp_canonical_email_history')
ORDER BY jobname;
COMMIT;
