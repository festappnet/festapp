# Údržba e-mailové fronty

`recover_email_delivery()` dál obnovuje lease, expiruje čekající práci,
dokončuje postakce, páruje potvrzení a budí dispatcher. Pro retry zůstává
termínem `email_messages.target_time`. Existující deduplikační klíče a korelace
poskytovatele zůstávají na stejném řádku. `run_email_delivery_recovery()` každou
minutu commitne plánované producenty před doručovací transakcí. Newsletter
izoluje selhání kampaně. Webmail izoluje profil a po nečekané chybě profil znovu
zkusí za pět minut. Limit webmailu 10 profilů a dosavadní termíny kampaní zůstávají.

Údržba historie běží jednou za minutu ve třech transakcích. Krátké mazání
citlivých podkladů má stejnou frekvenci jako dřív. Obecná historie vybírá po
500 položkách v každé větvi a po 100 bězích newsletteru. Zahrnuje 15minutová
potvrzení, 21denní položky webmailového souhrnu a 30denní anonymizaci kampaní
s potřebnou invalidací notifikací. Hotové záznamy kampaní z výběru vypadnou.

Druhá transakce vybírá až čtyři dávky buyer e-mailů, každou nejvýše s 500
zprávami, a teprve při nalezení práce zkusí zamknout `email_capacity`. Pod tímto
zámkem znovu načte dávku a zamkne její řádky zpráv. Při kolizi ji zkusí příště.
Před mazáním ukládá dostupný snapshot a souhrn, zachovává identitu nerozhodnutého
pokusu a připouští pozdní potvrzení. Ve třetí transakci se pod stejným zámkem
maže nejvýše 500 potvrzení poskytovatele starších 90 dnů. Zámky mezi transakcemi
nedrží. Při trvalém souběhu sledujte stáří nejstarší splatné položky retence.
Přerušená transakce se zopakuje dalším minutovým během.

## Reprodukce na izolované databázi

Na zdrojové revizi `8e8dc54187d9be8097a8b0bc59adb9e80f6751aa` i v implementaci
spusťte stejný soubor `automation/email-delivery/measure-queue-maintenance.mjs`
z worktree implementace. Nejdřív v něm spusťte
`pnpm --dir web_client install --frozen-lockfile`. Jednotlivé příkazy spusťte
sekvenčně bez další zátěže na PostgreSQL. `baseline_checkout` a `checkout`
jsou absolutní cesty a `run_dir` je úložiště výsledků.

```bash
script="$checkout/automation/email-delivery/measure-queue-maintenance.mjs"
python3 "$baseline_checkout/automation/local_db/runtime.py" exec -- node "$script" > "$run_dir/before.jsonl"
python3 "$checkout/automation/local_db/runtime.py" exec -- node "$script" > "$run_dir/after.jsonl"
```

Scénáře používají 4 000 řádků běžné syntetické historie, navíc 30 000 starých
zpráv se směsí anonymizovaných a dosud identifikovatelných záznamů a 1 500
starých událostí. Podíl stavů je modelový. Z produkčního dne jsou k dispozici
agregovaná časování cronu bez přesných podílů stavů. Test zaznamenává
`EXPLAIN (ANALYZE, BUFFERS, WAL)`, klientský čas a režii `SELECT 1`.
Délku držení kapacitního zámku uvnitř doručovací funkce měří samostatný průchod
s dočasnou instrumentací uvnitř rollback transakce. Běžné běhy ji neobsahují.
Doručení jde do testovacího sinku a test wake vrátí SQL transakci před HTTP
odesláním.

| Scénář | Původní verze | Oddělená údržba |
| --- | ---: | ---: |
| Běžná historie bez splatných zpráv, SQL všech fází za minutu | 1,364 ms | 2,024 ms |
| Běžná historie, kapacitní zámek doručovací funkce | 2,471 ms | 1,962 ms |
| Stará historie po doběhnutí retence, SQL všech fází za minutu | 43,483 ms | 6,745 ms |
| Stará historie, kapacitní zámek doručovací funkce | 46,321 ms | 5,162 ms |
| Stará historie, zásahy bufferu a WAL za minutu | 76 671 / 2 346 652 B | 1 018 / 54 B |
| Zpracování staré buyer dávky 500 zpráv, SQL všech fází | 57,303 ms | 28,395 ms |
| Uměle zamčené expirované potvrzení, čas na claim | 162 ms | 8 ms |
| Dokončení odesílacího pokusu při souběhu | 164 ms | 44 ms |
| Zapsání a spárování potvrzení poskytovatele při souběhu | 159 ms | 41 ms |
| Stáří expirovaného potvrzení při dokončení scénáře retence | 10,21 s | 10,14 s |

Časy v ustáleném stavu jsou mediány dvanácti měření každé fáze. Nový součet
zahrnuje plánované producenty, doručení, obecnou historii, buyer e-maily
i retenci událostí. První běh nad starou historií stál 46,62 ms (jeden běh,
všech 1 500 událostí) proti 17,25 ms (první dávka 500 událostí, zbytek v dalších
bězích). V ustáleném stavu šlo o zahřátou cache bez fyzických čtení bloků.
Nový cron přidává vlastní režii mimo měřený SQL čas. V klidném scénáři s krátkou
historií ubylo čtení bufferů a zkrátilo se držení kapacitního zámku, součet SQL
času měl v tomto běhu mírný nárůst.

V souběžném testu je potvrzení záměrně drženo 125 ms. Nová historie ho přeskočí
a smaže při opakování. Zmeškaný okamžitý wake vytvoří jeden požadavek přes
`pg_net`. Po simulované minutě výpadku fronta převezme všech šest zpráv do
86 ms od simulovaného konce výpadku v původním běhu a do 56 ms v novém.
Scénář kontroluje, že circuit zablokuje převzetí, než se kapacita obnoví,
a že duplicitní potvrzení vytvoří jedinou událost. Proběhly i původní testy
claimu, potvrzení, férovosti, kvóty, buyer e-mailů a skutečné renderovací
cesty newsletteru s testovacím SES sinkem.

Čtení nejbližšího termínu stojí přibližně 0,02 ms a jeden zásah bufferu.
Přidané indexy slouží pouze retenci. Společný dopad na zápis 4 000 běžných řádků
byl 3 134 412 B proti 3 174 258 B WAL (+1,27 %). Ve vzorku 30 000 starých
řádků zůstal objem WAL v obou případech na 23,66 MB. Jednorázové zátěžové
časy zápisu kolísají se zatížením místní databáze a neslouží jako produkční
odhad zápisové režie.

## Nasazení po autorizaci

1. Ověřte kanonický aplikační cíl a samostatnou řídicí databázi cronu.
   Historický `finalize-canonical-database-operations.sh` ukazuje registraci
   `festapp_canonical_process_email_queue` přes `schedule_in_database` z
   databáze `postgres`. Přečtěte současné `cron.job` v ověřené řídicí databázi,
   včetně vlastníka a všech příkazů souvisejících s e-maily. Uchovejte seznam
   jobů, verzí migrací, agregovaný stav fronty a výstup
   `SELECT public.get_email_delivery_health();` z aplikační databáze. Proveďte
   běžné revizní a migrační kontroly a ověřte SHA256 konkrétního SQL souboru.
2. V řídicí databázi spusťte jako aktuální vlastník cronu
   `configure-maintenance-crons.sql` přes `psql -X -v ON_ERROR_STOP=1`,
   s `-v target_database=<ověřený-cíl> -v action=pause`. Po commitu ověřte,
   že vlastníci jsou neaktivní, plánovač změnu načetl a všechny jejich běhy
   doběhly. Zkontrolujte `cron.job_run_details` i aktivitu `pg_stat_activity`
   v cílové DB. Při chybě nebo nejasném doběhu přechod zastavte.
3. Na ověřené cílové databázi aplikujte jen
   `20261228223000_email_queue_maintenance.sql` a zapište evidenci týmž
   schváleným migračním postupem. Indexy se vytvářejí transakčně. Předem
   ověřte očekávanou dobu jejich vytvoření a plánované okno pro krátké blokování
   zápisu. Migrace používá dvousekundový limit na získání zámku. Při překročení
   se vrátí celá. Úspěch ověřte v registru migrací, v `pg_proc` a
   `pg_index.indisvalid`. Zkontrolujte oprávnění vlastníka cronu k oběma CALLům.
4. V řídicí databázi zopakujte úzký instalační soubor s `-v action=activate`.
   Oba nové příkazy se registrují atomicky. Ověřte, že existuje právě jeden
   vlastník obsluhy a jeden vlastník historie pro správnou aplikační databázi.
   V databázi s řídicím cronem držte registraci odděleně od `setup_crons()`
   a nepouštějte historický finalizační skript, který přeplánovává všechny joby.
   U této SQL změny běžné okamžité wake mohou pokračovat. Případná samostatná
   změna Functions používá kanonický pause/drain/restart/probe/resume.
5. Ověřte po dvou minutách poslední úspěšný běh obou jobů a readback
   `get_email_delivery_health()`. Srovnejte pauzu, kvótu, breaker, heartbeat,
   čekající postakce, nejstarší splatnou zprávu, počty `sending`/`unknown`
   a stáří nespárovaných potvrzení. Sledujte i nejstarší nevyřízená expirovaná
   potvrzení a 90denní události. Po rušném nebo zameškaném běhu by měla
   zpracovaná dávka posouvat nejstarší splatný záznam.

### Následný 24hodinový vzorek

Před přepnutím uložte výchozí vzorek a po celých 24 hodinách vezměte stejný
výpis. V řídicí databázi použijte tento souhrn. Časy z cronu zahrnují čekání a
režii. Pro nový stav sečtěte oba joby.

```sql
SELECT j.jobname,count(*) AS runs,count(*) FILTER (WHERE d.status='succeeded') AS ok,
 min(d.start_time) AS first_run,max(d.start_time) AS last_run,
 sum(extract(epoch FROM d.end_time-d.start_time)) AS seconds,
 avg(1000*extract(epoch FROM d.end_time-d.start_time)) AS mean_ms
FROM cron.job_run_details d JOIN cron.job j USING(jobid)
WHERE j.jobname IN ('festapp_canonical_process_email_queue','festapp_canonical_email_history')
 AND d.start_time>=now()-interval '24 hours'
GROUP BY j.jobname ORDER BY j.jobname;
```

Ve stejných časech z aplikační databáze uložte agregáty v explicitní
read-only transakci. Při srovnání uvádějte objem provozu. Aktuální
`target_time` u již odeslané zprávy může odrážet přeplánování. Přesné zpoždění
od posledního termínu k převzetí poskytuje lokální měření.

```sql
BEGIN READ ONLY;
SELECT public.get_email_delivery_health();
SELECT min(target_time) AS oldest_due, count(*) AS due
 FROM public.email_messages WHERE workflow_state IN ('pending','retry_wait') AND target_time<=now();
SELECT min(received_at) AS oldest_unmatched, count(*) AS unmatched
 FROM public.email_delivery_events WHERE message_id IS NULL;
SELECT min(expires_at) AS oldest_expired_confirmation, count(*) AS expired_confirmations
 FROM public.email_confirmation_receipts WHERE expires_at<now();
SELECT min(received_at) AS oldest_expired_event, count(*) AS expired_events
 FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
SELECT min(expires_at) AS oldest_identifiable_campaign_message, count(*) AS due_for_redaction
 FROM public.email_messages
 WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
  AND workflow_state NOT IN ('sending','unknown')
  AND (recipient IS NOT NULL OR prepared IS NOT NULL OR data IS DISTINCT FROM '{}'::jsonb);
ROLLBACK;
```

## Návrat

1. Pauzněte oba joby stejným instalačním SQL (`action=pause`) a vyčkejte na
   potvrzený doběh. Zaznamenejte frontu a stav cronu.
2. Z ověřeného checkoutu vygenerujte
   `python3 automation/email-delivery/build-maintenance-migration.py --rollback`
   do ověřeného SQL souboru a zkontrolujte obsah a otisk. V cílové databázi jej
   aplikujte jako transakci s `ON_ERROR_STOP`. Obnoví definice původního
   orchestrátoru, buyer údržby, webmailu a seedu z výchozí revize. Toto je
   provozní návrat SQL definic se zachováním migrační evidence. Indexy jsou
   kompatibilní a při návratu se znovu nebudují. Příští přechod vyžaduje novou
   dopřednou migraci obnovených definic.
3. Po ověření původních definic aktivujte pouze původního vlastníka pomocí
   `action=restore` v řídicí databázi. Zkontrolujte jeden aktivní job, běh
   první minuty a `get_email_delivery_health()`. Frontu, lease, potvrzení,
   tombstones a deduplikaci neobnovujte ze staršího snímku. Údaje smazané
   v rámci retence se při návratu neobnovují.
