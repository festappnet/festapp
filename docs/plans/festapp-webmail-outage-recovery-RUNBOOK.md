# Pilot příjmu pošty při výpadku Festappu

Worker zapíná odolný příjem pro přesné domény v seznamu `WEBMAIL_DURABLE_INBOUND_DOMAINS`. Každá doména musí mít vlastní schválenou verzi tras v D1. Při inventuře produkce 14. prosince 2026 zpracovával Festapp Webmail příchozí poštu hlavní domény `absolventskyvelehrad.cz`. Oddělená testovací subdoména neměla aktivní vlastní schránku. Úložiště, konzument a obnova evidence fungují i bez aktivní domény.

## Příprava po samostatném schválení

1. Aplikujte migraci `20261214143100_webmail_inbound_receipts.sql` standardním postupem Festappu. Aktualizujte `webmail-transport` a ověřte, že stávající volání `webmail_receive` bez transportního ID funguje. Transportní token zůstává u stávajícího Workeru a Edge Function. Pro obsluhu zaveďte samostatný dlouhý náhodný secret `WEBMAIL_INBOUND_OPERATIONS_TOKEN`. Přístup k `/internal/inbound/*` omezte na obsluhu a monitor. Token nemá být dostupný klientům webmailu.
2. V účtu Workeru zřiďte samostatný privátní R2 bucket bez veřejného přístupu a bez pravidla expirace, D1 databázi a Queue. Přiřaďte následující vazby do kanonické konfigurace Workeru před prvním nasazením pilotu. Uchovejte stávající `MAIL`, domény, assety, proměnné a cron pro mazání. Změna musí být součástí i následujících nasazení sdíleného Workeru. Spusťte D1 migraci z adresáře `apps/webmail/d1`. Zkontrolujte skutečné ID D1 a název účtu před použitím vzdálené migrace.

   ```jsonc
   "vars": {
     "SUPABASE_URL": "https://api.festapp.net",
     "WEBMAIL_DURABLE_INBOUND_DOMAINS": "",
     "WEBMAIL_INBOUND_RAW_BUCKET": "<privátní-bucket>"
   },
   "r2_buckets": [
     { "binding": "MAIL", "bucket_name": "festapp-images-private" },
     { "binding": "INBOUND_RAW", "bucket_name": "<privátní-bucket>" }
   ],
   "d1_databases": [
     { "binding": "INBOUND_DB", "database_name": "<D1>", "database_id": "<ID>", "migrations_dir": "d1" }
   ],
   "queues": {
     "producers": [{ "binding": "INBOUND_SIGNAL", "queue": "festapp-webmail-inbound" }],
     "consumers": [
       { "queue": "festapp-webmail-inbound", "max_batch_size": 1, "max_concurrency": 2 },
       { "queue": "festapp-webmail-inbound-recovery", "max_batch_size": 1, "max_concurrency": 2, "max_retries": 8, "retry_delay": 30 }
     ]
   },
   "triggers": { "crons": ["7,27,47 * * * *", "* * * * *"] }
   ```

3. Ověřte kanonickou organizaci podle aktivace tenanta. Pod oprávněním produkční správy exportujte přesné povolené adresy, aliasy a UUID schránek z databáze. Pro export použijte níže uvedený dotaz s parametrem schválené organizace. Porovnejte s existujícími Cloudflare pravidly. Při neúplném exportu pilot neaktivujte.

   ```sql
   SELECT a.address, a.mailbox FROM mail.webmail_addresses a
   JOIN mail.webmail_domains d USING (organization, domain)
   JOIN mail.webmail_settings s USING (organization)
   WHERE a.organization = :verified_organization
     AND a.domain = 'absolventskyvelehrad.cz' AND d.receive AND s.receive
   ORDER BY a.address;
   ```

4. Každý schválený export domény publikujte jako nové globálně unikátní rostoucí číslo verze v jedné transakční D1 dávce. Vložte verzi s doménou a očekávaným počtem adres, všechny trasy a až potom přepněte aktivní verzi dané domény v `inbound_route_domains`. Používejte parametrizované hodnoty. Publikované řádky ponechte neměnné. Ukázka používá syntetická data. Worker u nového SMTP doručení ověří přesného příjemce v kanonickém PostgreSQL, i když je ve snímku. Při dostupném registru neplatnou adresu odmítne a u změněné nebo nové trasy uloží do příjmové obálky zdroj `canonical` a verzi pozorovaného snímku. Při nedostupnosti registru použije trasy obsažené v úplném snímku. Pro chybějící adresu vrátí dočasnou SMTP chybu, aby odesílatel doručení zopakoval. Pokud se mezitím trasa změnila nebo zanikla, zpracování zadrží přijatou zprávu pro kontrolu příjemce. Publikaci opakujte při odebrání nebo přesměrování adresy obsažené v aktivním snímku a při změně oprávnění příjmu. Nové aliasy lze do snímku zahrnout při běžné aktualizaci. Pro okamžité pozastavení adresy vložte její normalizovanou hodnotu do `inbound_paused_addresses`. Tím zastavíte nové příjmy na této adrese. Opakování již uložené zprávy použije původní obálku. Pokud měníte přiřazení adresy, nejprve ji pozastavte, doručte čekající zprávy do původní schránky, změňte mapování v PostgreSQL a D1 a pak pozastavení zrušte.

   ```sql
   INSERT INTO inbound_route_versions VALUES (1, 'absolventskyvelehrad.cz', 1);
   INSERT INTO inbound_routes VALUES
     (1, 'absolventskyvelehrad.cz', 'fixture@absolventskyvelehrad.cz', '00000000-0000-4000-8000-000000000001');
   INSERT INTO inbound_route_domains (domain, active_version) VALUES ('absolventskyvelehrad.cz', 1)
   ON CONFLICT(domain) DO UPDATE SET active_version=excluded.active_version
   WHERE active_version<excluded.active_version;
   ```

5. Před přidáním domény do seznamu `WEBMAIL_DURABLE_INBOUND_DOMAINS` porovnejte konfiguraci a proveďte standardní release gates. Pro aktuální rozsah nastavte `absolventskyvelehrad.cz`. Další domény oddělte čárkou. Pro každou doménu ověřte, že již přijímá do Festapp Webmailu, a připravte její schválený snímek tras. Pokud zvolená doména nemá kompletní snímek, Worker vyvolá dočasnou SMTP chybu. Nastavte monitor běžící mimo Festapp webmail. Sledujte nedostupnost endpointu obsluhy, počet blokovaných položek, vývoj stáří nejstarší čekající zprávy a chyby `webmail_scheduled_scan_failed` a `webmail_inbound_invalid_orphan`. Cíl je zahájit vybavování čekajících položek do pěti minut po obnově PostgreSQL. Před pilotem schvalte retenční okno R2 a evidence tak, aby pokrývalo podporované okno obnovy PostgreSQL a respektovalo pravidla mazání. Bucket drží originály a citlivé obálky odděleně od R2 objektů používaných webmailem. Při budoucí retenci vyřazujte jednotlivé ověřené doručené položky podle schváleného postupu. Počítejte s tím, že prosté smazání originálu při ponechání evidence znemožní potvrdit nový totožný SMTP pokus. Nikdy automaticky neodstraňujte záznamy ve stavu `pending` nebo `blocked`, ani originály bez známého výsledku.
6. Živý SMTP test vyžaduje samostatný souhlas. Jeho rozsah je nejvýše dvě minuty v izolovaném Workeru, se samostatnými vazbami, jedinou testovací adresou pilotní domény a záměrně nedostupným testovacím endpointem. Použijte testovací SMTP transkript k ověření finální odpovědi po `DATA`, potvrzení obou zápisů, reakce na vyhozenou výjimku a dalšího pokusu odesílajícího serveru. Ověřte také neznámou adresu, samostatné obálkové příjemce a velikostní limit. Ponechte produkční MX, databázi i příjem skutečné pošty v provozu. Chování poskytovatele při výjimce v Email Workeru je podmínka aktivace pilotu. [Cloudflare Email Worker](https://developers.cloudflare.com/workers/runtime-apis/handlers/email/)

## Produkční provoz pro Absolventský Velehrad

Příjem používá privátní `festapp-webmail-inbound-raw`, D1 a Queue `festapp-webmail-inbound`. Nezávislý `festapp-self-hosted-monitor` signalizuje blokovanou položku, čekání delší než pět minut a nedostupnou evidenci nebo konfiguraci do stávajícího provozního projektu Monitoring. Posílá pouze kód důvodu. Pro doručené originály držte alespoň 35 dní a celé podporované okno obnovy PostgreSQL, podle toho, která lhůta je delší. Na bucketu nezapínejte plošnou expiraci. Každé vyřazení doručeného originálu spojte s kontrolou časového okna obnovy, práv na smazání a zachováním databázového potvrzení. Blokované a čekající originály se tímto postupem nevyřazují.

## Obsluha a jednotlivé opravy

- `GET /internal/inbound/status` s bearer tokenem vrací počet čekajících a blokovaných položek, čas nejstarší čekající, poslední úspěch a důvody. Ukazuje prvních 50 blokovaných ID. Další lze dohledat v D1 v `inbound_deliveries`. Časy jsou v milisekundách od Unix epochy. Výpisy neobsahují text, obálku ani přílohy.
- U `quota` uvolněte nebo rozšiřte kapacitu konkrétní schránky. U `route_changed` ověřte původní schránku proti schválené verzi trasy a PostgreSQL. Kazící se nebo nedostupný originál obnovte byte po bytu z důvěryhodné zálohy se stejnou obálkou a hashem. Konflikty potvrzení vyžadují dohledání původu ID. Po odstranění příčiny použijte `POST /internal/inbound/retry/<id>` s týmž tokenem. Endpoint přijme pouze blokovanou položku a cron ji znovu zpracuje. Pokud je příčina neznámá, uchovejte originál i evidenci k šetření.
- Výpadek fronty kompenzuje minutový cron. D1 rozhoduje o dalším pokusu a pronájmu položky. Signál má pouze ID. Obnova z R2 stránkuje postupně prefix `inbound/v1/` a zvládne pokračovat i při prázdném seznamu signálů. Nález poškozeného osamoceného originálu se hlásí podle ID bez zveřejnění obálky. Při delším výpadku sledujte i průchod kurzoru a kapacitu obnovy vůči objemu pilotu.

## Obnova z událostí R2 a kontrola průchodu

1. V izolovaném prostředí nejprve ověřte migraci PostgreSQL `20261226120000_webmail_inbound_inventory.sql`, aktualizaci `webmail-transport` a migraci D1 `0002_inbound_recovery.sql`. V D1 ověřte, že zůstal původní kurzor, stav pozastavení i rozpracované pronájmy. Původní Worker snese nová pole, nový Worker migraci vyžaduje.
2. Před nasazením Workeru zřiďte samostatnou frontu `festapp-webmail-inbound-recovery`. Ověřte, že `WEBMAIL_INBOUND_RAW_BUCKET` odpovídá vazbě `INBOUND_RAW`. Zachovejte i frontu exportů, původní frontu příjmu, oba crony, routy a ostatní vazby ve `wrangler.jsonc`. Dočasný test musí mít vlastní oddělené prostředky. V kódu izolované kopie nahraďte názvy obou front názvy testovacích front.
3. Po registraci konzumenta projděte stávající [pravidla událostí R2](https://developers.cloudflare.com/r2/buckets/event-notifications/). Pro privátní bucket originálů nastavte právě jedno pravidlo `object-create` pro prefix `inbound/v1/` a příponu `.eml`, směrované do obnovovací fronty. Nekombinujte je s překrývajícím se pravidlem. Wrangler konfigurace Workeru sama pravidlo nevytváří. Příklad pro schválený cílový bucket spuštěný z `apps/webmail` používá stávající přihlášení.

   ```bash
   pnpm exec wrangler r2 bucket notification create "$WEBMAIL_INBOUND_RAW_BUCKET" \
     --event-type object-create --queue festapp-webmail-inbound-recovery \
     --prefix 'inbound/v1/' --suffix '.eml'
   ```

4. SMTP dál čeká na ověřený originál v R2 a zápis D1. Zpráva z obnovovací fronty určuje pouze klíč k ověření. Při chybějícím řádku konzument ověřuje původní obálku v R2. Existující záznam si ponechá svou schránku, stav a pronájem. Doručení podléhá pauze, kontrole potvrzení PostgreSQL a ověření obsahu. Při výpadku fronty zůstává minutový průchod R2. U `webmail_inbound_event_failed` prověřte dostupnost D1 a originálu a počet opakování fronty. `invalid_payload` značí blokovanou položku po zamítnutí dat. `delivery_unavailable` zůstává ve frontě D1 k automatickému opakování.
5. Na `/internal/inbound/status` zkontrolujte `scan_progress_at` po prvním úspěšném cronu. `scan_completed_at` označuje poslední dokončený průchod celým prefixem, který může kvůli objemu trvat déle. `oldest_pending_age_ms` měří stáří nejstarší čekající zprávy. Ověřte na syntetické zprávě `last_event_at` a `max_event_lag_ms_24h`, tedy největší rozestup od přijetí po první evidovanou událost za posledních 24 hodin. Vyzkoušejte nedostupnou D1 po zápisu objektu, opakovanou událost i ztrátu běžného signálu. Ověřte jedinou položku a jediné oznámení.
6. Teprve poté v D1 nastavte `UPDATE inbound_control SET events_enabled_at=unixepoch()*1000 WHERE singleton=1 AND events_enabled_at IS NULL` a nasaďte nezávislý monitor. Po pěti minutách bez posunu kontrolního průchodu ohlásí `inbound_scan_stalled`. Zpráva přijatá po aktivaci bez zaznamenané události po pěti minutách vyvolá `inbound_event_overdue` i při úspěšném běžném doručení. Čas první takové položky ukazuje `oldest_unseen_at`. Při výpadku ověřte pravidlo, frontu a pronájmy. Po obnovení zpracujte ztracené události jen pro ověřené klíče a kontrolujte stav v D1. Nikdy nerušte potvrzení doručení kvůli chybějícímu signálu.
7. Při návratu ke starší verzi nejdříve pozastavte očekávání nových událostí nastavením `events_enabled_at=NULL`, pak zrušte pouze konkrétní nové pravidlo, nechte frontu doběhnout a zachovejte oba crony. Před návratem k verzi bez evidence průchodu vraťte i odpovídající verzi monitoru. Zachovejte D1, všechna potvrzení a oba buckety.

### Inventura bez mazání

Použijte stejný chráněný přístup jako pro `compare`. `GET /internal/inbound/inventory?from=<ms>&to=<ms>` čte po deseti položkách D1 podle času přijetí v intervalu včetně dolní a bez horní meze. Pokračujte parametrem `after=<next>` do prázdného kurzoru. Zkontrolujte `state` (D1), `raw` (obálka a kontrolní součet v metadatech R2), `receipt` a `item` (PostgreSQL včetně smazaných položek), `derived` (přítomnost originálu, počet souborů a celková velikost složky v MAIL). U duplicit může položka odkazovat na originál jiné doručovací obálky. Výpis neobsahuje adresy ani cesty k souborům.

Výsledek `unverified` znamená, že chybí důvěryhodný odkaz na kopii. Při neúplném výpisu souborů se vrací `incomplete`. Záznamy bez D1 dohledává pravidelný průchod R2. Inventura neskenuje nesouvisející objekty v MAIL a nepotvrzuje integritu všech bajtů příloh. Při souběžné změně kontrolu zopakujte. Výsledky neopravňují k odstranění objektů. Před případným zavedením retence samostatně ověřte chování totožného SMTP pokusu po vyřazení originálu se zachovaným potvrzením. Do té doby nezapínejte expiraci ani nevyřazujte originály.

## Obnova PostgreSQL ke staršímu času

1. Před zpřístupněním obnoveného backendu nastavte v D1 `delivery_paused=1` v `inbound_control`. Počkejte na ukončení běžících konzumentů a expiraci jejich pronájmů. Pilot může nadále ukládat nové zprávy do R2 a D1. Nedovolte, aby mezitím stará cesta zapisovala do obnovovaného backendu.
2. Na obnovené databázi spusťte `GET /internal/inbound/compare?from=<ms>&to=<ms>` a pokračujte s `after=<next>` do prázdného kurzoru. Rozsah je podle času potvrzení v D1, zahrnuje dolní mez. Začněte před bodem obnovy kvůli ztraceným odpovědím. Tento endpoint porovnává potvrzená ID, schránku, ID výsledné položky a hash. Záznam `present` je závazný i po smazání položky. `missing` a `conflict` jsou podklady k ověření. Před odblokováním porovnejte i čekající ID s pokusy v dotčeném okně proti potvrzením nebo auditní evidenci z doby před obnovou. Jejich transakce mohla doběhnout se ztracenou odpovědí. Pokud nelze ověřit, zda už měly vedlejší účinky, ponechte tato ID zablokovaná k ruční kontrole.
3. Pro jednotlivé skutečně ztracené zprávy ověřte vlastnictví schránky, původní R2 kopii, případné smazání a předchozí notifikace. Po samostatném schválení změňte právě jedno doložené ID v D1 na `pending`, nastavte `recovery_silent=1`, `next_at` na aktuální čas a vynulujte pronájem, `item_id`, `delivered_at` a `last_error`. Kontrolujte, že podmínka změny zahrnuje ID i očekávaný původní stav. Tichá obnova potlačí novou push notifikaci, položku denního přehledu a automatickou odpověď. Evidujte původní ID a výsledky porovnání mimo změněný záznam. Konfliktní a historicky smazané zprávy neobnovujte automaticky. Po dokončení kontroly vraťte `delivery_paused=0` a ověřte cílovou schránku a závěrečné potvrzení.

## Návrat ke starému příjmu

Odeberte příslušnou doménu ze seznamu `WEBMAIL_DURABLE_INBOUND_DOMAINS`, když je stará cesta a databáze zdravá. Ponechte PostgreSQL potvrzení, Edge Function, všechny vazby, konzumenta a oba crony. Přijaté zprávy ještě ve frontě tím zůstávají doručitelné. Při přechodu může odesílatel opakovat zprávu přes druhou cestu. Stávající věcná deduplikace se uplatní u zpráv s použitelným Message-ID nebo datem. Při reprocesu beze spolehlivých hlaviček přepínejte cestu až po vyprázdnění čekajících položek, případně taková ID zkontrolujte ručně. Návrat celé dřívější verze Workeru připadá v úvahu až po vyřízení evidence, posledním úplném průchodu R2 bez nových nálezů a zajištění retenčního okna.

## Lokální ověření

Použijte běžné `pnpm --dir apps/webmail run typecheck`, `run test`, `run build` a `run worker:check`. Pro ověření se skutečným PostgreSQL je nutná jednorázová databáze z lokálního runtime Festappu. Test volá Worker a skutečný handler Edge Function přes lokální adaptéry. Schránky, zprávy i obsah příloh jsou syntetické.

```bash
python3 automation/local_db/runtime.py exec -- bash -ec '
  psql "$DATABASE_URL" -Xq -v ON_ERROR_STOP=1 \
    -f database/tests/emails/webmail_test.sql \
    -f database/tests/emails/webmail_unread_digest_test.sql
  FESTAPP_INBOUND_TEST_DB=1 pnpm --dir apps/webmail exec tsx --test worker/inbound.test.ts
'
```

## Záznam izolované SMTP zkoušky 14. prosince 2026

Zkouška použila jednu syntetickou adresu na existující testovací subdoméně `posta-pilot.absolventskyvelehrad.cz`. Samostatný Worker, Queue, R2 a D1 měly vlastní testovací konfiguraci. Kopie Workeru používala testovací subdoménu místo hlavní domény a obal pro cílené chyby R2 a D1. Backendový endpoint byl záměrně nedostupný. Dočasné doslovné pravidlo bylo aktivní souhrnně přibližně 44 sekund. Při prvním pokusu před propagací pravidla vrátilo SMTP `555` a izolovaný Worker nezaznamenal volání. Opakování po propagaci potvrdilo zásah izolovaného Workeru. Po zkoušce bylo ověřeno odstranění dočasného pravidla, Workeru, fronty, D1 databáze a R2 bucketu včetně obou syntetických originálů.

- Po `DATA` vrátilo Cloudflare `250 2.0.0` u zprávy se zapsaným R2 originálem, obnovitelnou obálkou a čekajícím potvrzením v D1. Živý konzument při nedostupném endpointu nastavil `delivery_unavailable` a zprávu ponechal čekající.
- Při simulované nedostupnosti R2 a zápisu do D1 vrátilo Cloudflare v obou případech `421 4.3.0`. U případu D1 kontrola obnovila chybějící evidenci z osamoceného originálu. U obou uložených originálů souhlasil SHA-256, obálkový příjemce i bajty přílohy.
- U pozastaveného příjemce vrátilo Cloudflare `555 5.7.1` po `DATA`. Zkouška ověřila odpověď, kterou odesílající server dostane. Automatické opakování konkrétního odesílajícího serveru a více skutečných obálkových příjemců v jedné relaci nebyly součástí tohoto běhu s jedinou izolovanou adresou. Doručení do skutečné databáze po obnově pokrývá lokální integrační test.
