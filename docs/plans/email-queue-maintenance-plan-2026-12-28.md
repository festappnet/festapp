# Festapp - jednodušší doručování a samostatná údržba e-mailové fronty

28. prosince 2026
Výchozí revize `8e8dc54187d9be8097a8b0bc59adb9e80f6751aa`. Ověření `standard`.

## Cíl a rozsah

Využijte stávající frontu `email_messages` a zpřesněte její obsluhu. Každý e-mail používá `target_time` jako nejdřívější čas dalšího pokusu. Okamžitá zpráva je splatná při zařazení a bezpečně opakovatelný pokus dostane nový termín na stejném řádku. Odesílání a obnova fronty mají krátké transakce. Anonymizace a retence historie mají samostatnou omezenou údržbu. Centra notifikací se tento plán dotýká pouze zachováním stávajících invalidací vznikajících při údržbě e-mailů.

Cílový návrh používá současný dispatcher, odesílací gateway, databázi, probuzení přes `pg_net` a plánování přes `pg_cron`. Samostatná služba, broker a pomocná fronta pro termíny zpráv jsou mimo rozsah. Plán končí lokální implementací, ověřením a postupem nasazení. Produkční úkony vyžadují samostatnou autorizaci.

## Výchozí evidence

Za 27. prosince 21:50 až 28. prosince 21:50 SEČ měl `recover_email_delivery()` 1 440 běhů, 629,398 s souhrnného času a 437,08 ms průměrně. `pg_cron` měří dobu běhu včetně čekání a režie spuštění. Tato čísla neurčují, která vnitřní větev je drahá nebo jak často čekal odesílatel. Živý vzorek našel nula kandidátů pro opakovanou anonymizaci starých newsletterů a upozornění na spuštění prodeje. Tuto větev proto nelze označit za původce nynější zátěže.

Agregované měření je v `~/source/festapp-worktrees/db-query-monitor.oyMXBq/run/day-cron-evidence.json`. Aktuální implementace je v `database/functions/emails/email_queue.sql`, `email_domain.sql`, `delivery_projection.sql`, `database/functions/buyer_email/maintenance.sql` a `supabase/functions/_shared/emailDispatcher.ts`. Stávající `recover_email_delivery()` v jedné transakci kombinuje práci s termínem, párování potvrzení a retenci. Zámek `email_capacity` drží od obnovy lease přes údržbu až do commitu. Tentýž zámek potřebuje běžný dispatcher.

## 1. Získat baseline na skutečném tvaru provozu

V izolovaném PostgreSQL založte syntetická data se stejnou distribucí stavů jako v běžném provozu a samostatně se starší historií. Změřte prázdnou minutovou údržbu, běžnou dávku a souběh údržby s claimem, odesláním a potvrzením. Rozlište režii spuštění, čekání na zámek a cenu samotných SQL kroků. Zachyťte čas držení `email_capacity`, čekání odesílatele, SQL čas, načtené bloky, WAL a dobu od splatnosti k převzetí. Ověřte také doběhnutí fronty po výpadku. Profilujte v izolaci, kde lze provádět i zapisující kroky.

Výstupem je srovnatelný reprodukční scénář a popis, které kroky v současné transakci potřebují kapacitní zámek a které mají vlastní doménové zámky. Velikost tabulky sama o sobě neurčuje prioritu indexů ani rozsah změny.

## 2. Oddělit doručování od historie

- Ponechte `recover_email_delivery()` jako krátkou zálohu pro doručení. Obslouží obnovu lease, splatný retry a expiraci čekající práce, kvótu, potvrzení poskytovatele a následné doménové akce. Rozlište tuto práci od plánovaných newsletterů a webmailových souhrnů. Zachovejte jejich termíny a izolaci chyb na úrovni jednotlivých organizací. Stávající kód spuštěný příjmem potvrzení a dispatcherem používá stejné vlastníky stavu a deduplikace.
- Vyňatou retenci spusťte v samostatných krátkých transakcích přes jeden účelový job. Splatné řádky vybírejte indexovatelně a v omezených dávkách. Auditujte zvlášť krátké lhůty pro citlivé podklady po přechodu do terminálního stavu, plánované anonymizace po expiraci a archivní mazání. Zvolte intervaly podle stávajících lhůt a ověřené kapacity dávky. Kroky vyžadující dřívější obsluhu ponechte v krátké účelové cestě. Před vymazáním podkladů uložte buyer snapshot a archivní souhrn, zachovejte potřebnou invalidaci notifikace. Opakování již dokončené anonymizace nesmí vytvářet další zápis.
- Při souběhu s přijatým potvrzením opět ověřte stav pod příslušným zámkem. Pro kroky, které skutečně potřebují koordinaci `email_capacity`, zachovejte pořadí zámků a držte zámek jen po nezbytnou krátkou transakci. Stavy `sending` a `unknown`, korelace se službou poskytovatele a ochrana před duplicitním odesláním zůstávají závazné. Údržba musí být opakovatelná i po přerušené dávce.

Tuto změnu porovnejte s baseline dřív, než upravíte výběr zpráv. Doložte úsporu v době držení zámku, čekání běžného odesílání nebo souhrnném SQL čase. Retenci započtěte do souhrnu.

## 3. Zlevnit probouzení jen tam, kde to měření podpoří

Ponechte okamžité probuzení z existujících producentů a běžný claim. Minutovou zálohu zpřesněte na levnou kontrolu proveditelné práce, která používá existující splatnost `target_time`, termín lease, kvótu, čekající potvrzení či následné akce podle jejich zdrojových stavů. `get_next_email_due()` dnes vrací hrubé minimum termínu. Při jeho případné změně nebo při přidání účelového predikátu zohledněte pauzu, kvótu, dočasné blokace, circuit breaker a stávající férovost mezi organizacemi. Termín kapacity posuňte v plánování probuzení, údaj na zprávě změňte jen při skutečném přeplánování pokusu.

Zachovejte běžnou odezvu nových zpráv a maximální běžné zpoždění plánovaného odesílání při výpadku okamžitého wake. Ověřte, že zmeškaný signál dojde obnovou a že neprůchodná zpráva nevytváří rychlou smyčku. Změřte každý přidaný index včetně nákladů na zápis. Pokud už samotné oddělení údržby přinese smysluplnou úsporu a kontrola splatnosti není významnou položkou, skončete u jednodušší změny.

## Ověření, nasazení a návrat

- Použijte `CONTRIBUTING.md` a `automation/ci/checks.json`. Výchozí lane je `seat-delivery`, podle dotčených callerů přidejte příslušné kontroly Edge, buyer e-mailů a abuse pravidel. Využijte testy `database/tests/emails/canonical_email_queue_test.sql`, `idle_quota_wake_test.sql`, `email_queue_stall_monitoring_test.sql` a skupinu `database/tests/buyer_email/`. Doplňte regresi pro souběh údržby a odesílání nebo zmeškaný wake, pokud ji současná sada nekryje.
- Porovnejte původní a výslednou verzi na stejných scénářích. Předejte SQL čas všech dotčených jobů, čekání a dobu držení zámku, zpoždění splatné zprávy, stáří čekajícího potvrzení a zpoždění retence. Doložte zachování plánovaných zpráv, opakování, potvrzení doručení, ochrany proti duplicitám a retence. Výkonnost posuzujte podle skutečného přínosu pro frontu a databázi.
- Připravte dopřednou migraci, aktualizaci `database/functions/seed/crons.sql` a úzký instalační postup pro dotčené joby v řídicí databázi. Historický `finalize-canonical-database-operations.sh` ověřte jako zdroj současné registrace. Při produkčním přechodu má každá větev právě jednoho aktivního vlastníka. Zajistěte návaznost: kompatibilní SQL a potřebné podpory, přepnutí registrovaných jobů, ověření stavu. Při změně Functions platí kanonický pause/drain/restart/probe/resume. Návrat vypne oddělený job a obnoví předchozí orchestraci po ověření, že se žádná údržba nepřekrývá. Zachovejte čekající zprávy, lease, potvrzení a záznamy o deduplikaci. Připravte i readback `get_email_delivery_health()` a srovnatelný následný 24hodinový vzorek.

## Rozhodnutí po lokálním měření

Agregát z produkce určuje četnost běhů a jejich dobu včetně čekání. Syntetická
data zkoušejí převahu terminálních stavů a samostatný krajní případ se starou
historií. Přesné produkční poměry stavů se nepodařilo načíst dostupným
bezobslužným přístupem. Lokální výsledky proto neurčují velikost úspory v
produkci. Už anonymizované řádky kampaní splňovaly původní podmínku UPDATE i
při nulovém počtu řádků s adresou ke smazání.

Výběr termínu `get_next_email_due()` měl medián 0,014 ms a jeden zásah do
bufferu. Zůstává stávající výběr nad `target_time`, bez nového indexu pro
claim nebo predikátu proveditelnosti. Změna se soustředí na oddělení transakcí,
omezené dávky retence a opakovatelnou anonymizaci. Dosavadní pravidla pro
okamžité probuzení, férovost, kvótu a chybové stavy dál vyhodnocují existující
SQL a dispatcher.

Pro reprodukci, výsledky a provozní přechod platí
[Postup pro údržbu e-mailové fronty](../operations/email-queue-maintenance.md).
