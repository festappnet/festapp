#!/usr/bin/env bash
set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly TARGET="${FESTAPP_RUNTIME_DATABASE:-}"
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ "${FESTAPP_ORGANIZER_SENDER_INSTALL_ACK:-}" == install-canonical-organizer-sender-recovery ]] ||
  fail 'organizer sender schedule acknowledgement is required'
[[ "$(id -u)" == 0 && "$(hostname -s)" == festapp-supabase-rehearsal-01 ]] || fail 'canonical host required'
[[ "$TARGET" =~ ^festapp_rehearsal_[0-9]{14}$ ]] || fail 'invalid canonical database'
cd /opt/festapp-supabase/docker
exec 9>.festapp-runtime-upgrade.lock
flock -n 9 || fail 'another runtime operation is active'
[[ "$(sed -n 's/^FESTAPP_RUNTIME_DATABASE=//p' .env)" == "$TARGET" ]] || fail 'runtime database mismatch'

readonly DNS=20261221001900_organizer_sender_dns_recovery
readonly NEWSLETTER=20261221002000_newsletter_audience_history
readonly SES=20261221002700_organizer_sender_ses_authorization
readonly MIGRATION_SOURCE=4152e2e8e2a9eafa88fa37f2929e6b407395fe66
readonly SCHEDULE="SELECT cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');"

db() { docker exec -i supabase-db psql -X -U postgres -v ON_ERROR_STOP=1 "$@"; }
[[ "$(db -d postgres -Atqc "SELECT current_setting('cron.database_name',true)='postgres' AND EXISTS(SELECT 1 FROM pg_extension WHERE extname='pg_cron')")" == t ]] ||
  fail 'pg_cron must be installed in the control database'
[[ "$(db -d "$TARGET" -Atqc "SELECT NOT EXISTS(SELECT 1 FROM pg_extension WHERE extname='pg_cron') AND EXISTS(SELECT 1 FROM public.organizations WHERE id=3 AND data->>'DEFAULT_URL'='https://vstupenky.online')")" == t ]] ||
  fail 'unexpected application database or pg_cron topology'

staging="$(mktemp -d)"
trap 'rm -rf -- "$staging"' EXIT
cd "$staging"
for migration in "$DNS" "$NEWSLETTER" "$SES"; do
  python3 "$ROOT/automation/historical_inputs.py" read "$MIGRATION_SOURCE" "supabase/migrations/$migration.sql" > "$migration.sql"
done
sha256sum -c - <<EOF
3981287f4fea5648ba6199c7313ec159979125dfecc45c2b1bddfd5e6261a285  $DNS.sql
72b203239d6a9a1aac6a673274c932ad28a7e6b95d54c6793be7f5802394d5b3  $NEWSLETTER.sql
bb48693beeeee815a7084c9a8da7efd931fa66af9ef4e35cf0c5592bc6b3e329  $SES.sql
EOF
for migration in "$DNS" "$SES"; do
  [[ "$(grep -Fxc "$SCHEDULE" "$migration.sql")" == 1 ]] || fail "unexpected schedule statement in $migration"
done

readonly VERSIONS="'${DNS%%_*}','${NEWSLETTER%%_*}','${SES%%_*}'"
installed=$(db -d "$TARGET" -Atqc "SELECT count(*) FROM supabase_migrations.schema_migrations WHERE version IN ($VERSIONS)")
case "$installed" in
  0)
    # Keep migration bytes pinned. Move only the verified top-level schedule
    # statements to the control database, where production actually runs cron.
    {
      cat <<'SQL'
BEGIN;
SET LOCAL lock_timeout='3s';
DO $guard$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.email_capacity WHERE paused) OR EXISTS (
    SELECT 1 FROM public.email_messages WHERE workflow_state IN ('preparing','sending')
  ) THEN RAISE EXCEPTION 'Pause and drain email before applying sender migrations'; END IF;
END $guard$;
SQL
      for migration in "$DNS" "$NEWSLETTER" "$SES"; do
        awk -v schedule="$SCHEDULE" '$0 != schedule' "$migration.sql"
        printf "\nINSERT INTO supabase_migrations.schema_migrations(version,statements,name) VALUES ('%s',ARRAY[]::text[],'%s');\n" \
          "${migration%%_*}" "${migration#*_}"
      done
      printf "NOTIFY pgrst, 'reload schema';\nCOMMIT;\n"
    } | db -d "$TARGET" -q
    ;;
  3) ;; # The committed schema can be reused after a failed schedule registration.
  *) fail 'partial migration ledger; reconcile before installing';;
esac
[[ "$(db -d "$TARGET" -Atqc "SELECT paused AND to_regprocedure('public.verify_organizer_email_sender(uuid,text,text)') IS NOT NULL AND to_regprocedure('public.wake_organizer_sender_dns_checks()') IS NOT NULL FROM public.email_capacity")" == t ]] ||
  fail 'verified sender migrations and an email pause are required'

db -d postgres -q -v target="$TARGET" <<'SQL'
BEGIN;
SELECT set_config('festapp.sender_recovery_target',:'target',true) AS sender_recovery_target \gset
DO $guard$ BEGIN
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname='festapp_organizer_sender_dns'
    AND (database<>current_setting('festapp.sender_recovery_target') OR username<>current_user
      OR schedule<>'*/5 * * * *' OR command<>'SELECT public.wake_organizer_sender_dns_checks()' OR NOT active))
  THEN RAISE EXCEPTION 'Existing organizer sender schedule differs from the release'; END IF;
END $guard$;
SELECT cron.schedule_in_database('festapp_organizer_sender_dns','*/5 * * * *',
  'SELECT public.wake_organizer_sender_dns_checks()',:'target')
WHERE NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname='festapp_organizer_sender_dns');
COMMIT;
SQL
[[ "$(db -d postgres -Atqc "SELECT count(*) FROM cron.job WHERE jobname='festapp_organizer_sender_dns' AND database='$TARGET' AND active AND schedule='*/5 * * * *' AND command='SELECT public.wake_organizer_sender_dns_checks()'")" == 1 ]] ||
  fail 'organizer sender schedule readback failed'
echo 'Organizer sender migrations and control-plane DNS schedule verified; email remains paused.'
