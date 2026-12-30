# Bezpečnostní monitoring Festappu

Produkční nasazení má výslovně schválený rozsah organizací na kanonickém
backendu. Pro schválené plošné nasazení používejte inventář ID organizací
ověřený bezprostředně před aktivací. Záznamový režim běží na témže produkčním
backendu. Zásahy do platformových rolí mají vlastní schvalovací hranici. Správce pilotu vede
v provozní evidenci identitu odpovědné osoby, zástupu, správce důkazů a DBA
s pravomocí k nouzové revokaci. Kontakty, hesla, přístupové tokeny a exporty důkazů
patří do chráněné evidence. Matice uvádí zdroj, test a hranici signálu.
[Matice pokrytí](security-coverage.md)

## Pořadí instalace

1. Ověřte přesný zdrojový SHA proti autoritativnímu main a úspěšné požadované
   CI jobs pomocí `python3 automation/ci/release_gate.py --source-sha "$SOURCE_SHA"`.
   Ověřte tenant a jeho aktivaci podle pravidel repozitáře, skutečný rozsah
   SQL migrace a souhlas vlastníka sdíleného backendu. Dohodněte retenci,
   hranici nouzového režimu, kapacitu, šifrovanou zálohu, klíče, povolené
   toky, náklady, poskytovatele kritické služby a zástup. Ověřte dostupnost,
   limity a zpoždění každého zdroje v pilotu a samostatný odběr provozních
   chyb PostgreSQL. Teprve schválené hodnoty použijte níže.
2. Zřiďte PostgreSQL pro sběrač a nezávislý watchdog. Primární
   PostgreSQL může být při přímém produkčním nasazení na kanonickém hostu,
   pokud schválený nezávislý watchdog zůstává mimo jeho poruchovou doménu
   a každý ACK zapisovači čeká na ověřený šifrovaný zápis mimo host.
   Pro obě
   databáze použijte v pořadí soubory v `automation/security-monitoring/`
   `store.sql`, `rules.sql`, `watchdog.sql`, `maintenance.sql`.
   Pro provoz přes sdílený Festapp Monitoring registrujte vzdálené heartbeat
   kontroly pro každou schválenou organizaci. Časový limit hlídá Monitoring i
   při úplném výpadku hostu. Pro tento režim má PostgreSQL jen sběrač.
   Pomocí `psql -X -v ON_ERROR_STOP=1 -v runtime=ROLE -v retention=ROLE
   -f automation/security-monitoring/runtime-grants.sql` omezte identity
   provozního procesu a údržby. Vlastníka databáze a přístup ke správě
   pravidel držte odděleně. Přístup k důkazům zajišťuje autentizovaná
   cesta operátora v přesném rozsahu. Zdroj dostává pouze tokeny pro zápis
   jednotlivých zdrojů. Zapněte šifrování spojení i zálohy, vlastnické
   kontroly záloh, porovnání hodin, monitoring volného místa a test obnovy.
3. Na schváleném kanonickém backendu nainstalujte standardním postupem
   `20261229160000_security_monitoring.sql`. Migrace nemá aktivní rozsah.
   Zřiďte dedikovaný login pro jedinou organizaci bez dalších členství.
   Udělte pouze `relay-grants.sql` s `-v relay=ROLE`. Přihlašovací údaje
   zdrojové databáze smí číst jen prostředník `relay-broker`. Pro GoTrue na
   schváleném zdroji nejdřív ověřte pin, dostupnost logu, retenci, indexový
   plán a objem. Potom aplikujte `auth-scan-index.sql` samostatným příkazem
   mimo transakci. Ověřte `indisvalid` před povolením zdroje. Přístup relaye
   vede vnitřní sítí a Postgres zůstává neveřejný.
4. Instalujte `service.mjs` s Node 22 nebo novějším a `psql` pod samostatné
   účty jako spravované procesy s automatickým restartem. Příkaz je
   `node automation/security-monitoring/service.mjs collector|relay|relay-broker|denial-relay|watchdog /cesta/ke/config.json`,
   kde první argument je právě jeden režim. Uložte konfiguraci v adresáři
   s omezeným přístupem a souboru 0600. Příjem poslouchá na loopbacku.
   Schválený TLS ingress zpřístupní pouze nezbytné trasy a omezí rychlost,
   sítě a souběh. Příjem zápisu, původ watchdogu a zdrojové SQL účty mají
   oddělené přístupy a ověřené negativní testy. Pro vzdálené DB vyžaduje
   konektor `sslmode=verify-full` a odpovídající důvěryhodnou CA.
   Pro místní PostgreSQL bez hostitelského portu lze v DSN s hostem
   `localhost` předat `socket` s absolutní cestou k adresáři unixového
   socketu. Přístup k adresáři omezte na příslušnou provozní identitu.
5. Zapněte zapisovače pro schválenou organizaci přidáním řádku do
   `security_monitoring.source_scope`. `sender` je přihlašovací databázová
   role a SQL ji ověřuje přes `session_user`. `permissions`, `exports`,
   `auth` a `auth_hooks` jsou nezávislé a výchozí hodnoty jsou vypnuté. V collector DB
   založte po výslovném určení rozsahu řádky `security.policies` v režimu
   `record` pro `permission_change`, `admin_auth`, `data_release` a
   `privileged_data_release`. Watchdog DB vlastní pouze `collection_gap`.
   Řádek `data_release` vyžaduje kladná `short_rows` a `long_rows`.
   Výchozí záznamový vzorek zahrne aspoň sedm dní a špičku. Zaznamenejte
   zdroj, verzi a důvod každé změny prahu nebo schváleného zásahu.
6. Ověřte čerstvé potvrzenky outboxu i GoTrue, důkazy a odběr nouzových
   signálů nezávislým kanálem. Ověřte živý kontrakt Monitoring včetně
   deduplikace při ztraceném ACK. Než změníte režim, restartujte schválené
   instance s ověřenou konfigurací `delivery` a zkontrolujte stáří čekajících
   instrukcí přes nezávislý watchdog. Pro kritický kanál ověřte stabilní
   idempotenci, doručení, připomínku nebo eskalaci podle schváleného okruhu
   příjemců a lidské převzetí. Potom
   přepněte schválená pravidla do `alert`. Syntetický scénář musí projít
   i při vyčerpaném sdíleném e-mailovém limitu. Tímto runbookem se přímá
   aplikační e-mailová cesta nezřizuje.

## Konfigurace služeb

| Proces | Povinné hodnoty |
| --- | --- |
| Relay | `socket` pro prostředníka, `origin` kolektoru, `token` pro outbox, volitelný oddělený `authToken`, `intervalMs`. Izolovaná laboratoř může místo socketu použít `database` s DSN testovací role. |
| Relay broker | Pole `identities` se záznamy `path` (absolutní Unix socket), `gid` (vyhrazená skupina organizace) a `dsn` (login téže organizace) |
| Collector | `database` pro jeho PostgreSQL, `port`, `intervalMs`, pole `writers`, `observers`, `operators`, pro produkční zápis `archive`, v režimu upozornění `delivery` |
| Denial relay | `origin`, `container: "supabase-db"`, `signatureKey`, absolutní `cursor`, časový `startAt`, `intervalMs` a pole `scopes` s `organization` a tokenem pouze pro `export_denied` |
| Watchdog | Stejné schéma konfigurace služby se samostatnou DB a portem, `writers: []`, pole `targets` s `origin`, `token`, `environment`, `organization`, očekávanými `sources` a `grace` v sekundách |

Pro watchdog ve Festapp Monitoringu přidejte do sběrače `monitoringHealth`.
Obsahuje `monitoring` s dedikovaným heartbeat tokenem, `origin`, `service`,
`release` a `targets` s přesným `environment`, `organization`, `sources`
a `grace`. Každý schválený rozsah vyžaduje místní observer a registrovanou
kontrolu `security-collection-<organization>` s kadencí 60 sekund. V režimu
záznamu proveďte napřed test zdravé série, chybějícího pulzu a obnovy. Pro
živé sledování použijte jeden watchdog pro daný rozsah.

Pro doručení přes Festapp Monitoring nastavte `delivery.viaMonitoring: true`.
`monitoring`, `critical` i volitelný `escalation` míří na jednu službu a používají
vlastní zapisovací tokeny, `service` a `release`. Kritická a eskalační větev
mají navíc vlastní `readerToken` s právem `deliveries:read` pro jejich
dedikovaný projekt a službu. Primární pozorování i potvrzení odeslání míří
na totožný incident. Převzetí vyžaduje kladnou potvrzenku od poštovního
poskytovatele a následný zápis operátora. Pro objednání nové pošty se používá
stávající Monitoring. Pro schválený provoz s jediným příjemcem vynechte
`escalation` a ověřte, že nepotvrzený incident připomene stejnému příjemci.
Nastavte a ověřte samostatnou kritickou kvótu příjemce a živé potvrzení přijetí.

Každá schopnost má samostatný náhodný token a pevnou kombinaci `environment`
a `organization` jako textové ID. Zapisovač navíc stanoví jedinečný `source`
a povolené `kinds`, operátor jmenný identifikátor `operator`. Relayi
nastavte opakování podle požadované kapacity, typicky po 2-5 sekundách, a
watchdogu sondu každou minutu. Výchozí pilotní tolerance je 180 sekund.
Tělo HTTP nesmí dodat identitu organizace nebo zdroje. Evidenční a zdravotní
trasy mají vlastní tokeny bez přístupu zákulisního role relaye.

Produkční relay spouštějte bez zdrojového DSN pod účtem se skupinou právě pro
jeho organizaci. Pro každý rozsah ověřte shodu skupiny, socketu a zdrojové role
v `source_scope`. Prostředník má samostatný účet a pouze on má přístup k DSN
a členství ve všech těchto skupinách. Adresář socketů vlastní prostředník,
skupiny relaye do něj nesmějí zapisovat a socket patří jen odpovídající
skupině. Provozní jednotka spravuje životní cyklus tohoto adresáře.
Prostředník nemá TCP rozhraní. Přijímá jen claim, potvrzení, stav zdroje a
dvojici operací pro audit GoTrue. Ověřte skutečným účtem relaye odmítnutí
cizího socketu, libovolného SQL a změny organizace v požadavku. Omezte také
síťový přístup relaye ke zdrojové databázi.

Na sdíleném hostu pro plošné nasazení používejte jednotky
`festapp-security-relay@.service` a `festapp-security-relay-round.{service,timer}`.
Vlastník nasazení připne `/opt/festapp-security-monitoring/current` na ověřenou
revizi, do root-only souboru `relay-scopes` v konfiguračním adresáři zapíše
schválené ID organizací po jednom na řádek a zřídí účty `fsec-relay-<ID>`
s konfiguračními soubory `relays/<ID>.json` režimu 0600. Každý účet má jediný
socket a vlastní zapisovací tokeny. Jednotka běží s parametrem `--once` a
začíná nejvýše čtyři relaye současně. Časovač další kolo spouští po dokončení
předchozího. V produkci ověřte, že běžné časy kola, stav front a rezerva hostu
splňují toleranci watchdogu.

Produkční `archive` vyžaduje dedikovaný privátní R2 bucket s pravidlem
uzamčení na dobu schválené retence a samostatnou objektovou identitou bez
oprávnění měnit pravidlo zámku. Konfigurujte `remote` ve tvaru
`r2:<bucket>/security-audit/v1`, absolutní `configFile` s rclone konfigurací
0600 a veřejný `recipient` pro age. Privátní klíč k obnově uložte mimo
kanonický host. Sběrač potvrdí přijaté události až po ověření šifrovaného
objektu a jeho kontrolního součtu. V dokumentované zkoušce obnovte audit
ze šifrovaných dávek do samostatné DB, neuvolňujte produkční notifikace
a deduplikujte podle prostředí, zdroje a ID události. Ověřte také retenci
a zákaz přepsání dříve přijaté dávky. [Cloudflare R2 bucket locks](https://developers.cloudflare.com/r2/buckets/bucket-locks/)

Provozní jednotku pro odběr logu spusťte jako vyhrazeného uživatele bez
členství ve skupině Docker. Nastavte `logReader` na absolutní cestu
`export-denial-logs.py` v připnuté revizi a přes `sudoers` povolte tomuto
uživateli bez interaktivního ověření pouze tento rootem vlastněný příkaz.
Příkaz kontroluje časové okno a kontejner a předává jen podepsané obálky.
Klíč vložte jednou do `security_monitoring.log_signing_key` a
uložte jej v chráněné konfiguraci deníkového relaye. Jeho kurzor vyžaduje
vlastní trvalý adresář. Když rotace odstraní nepotvrzený časový úsek,
zaznamenejte mezeru a dohrajte ji ze schváleného šifrovaného archivu
provozních logů. Vydání webmailového lease, nenalezený objekt a dokončení
streamu jsou samostatné skutečnosti. Instalujte doplněk webmailového Workeru
schváleným postupem až po přesném zdrojovém release gate.

`delivery` obsahuje `evidence` jako původ chráněného API, `monitoring`
s `origin`, `token`, `service`, `release` a dvojici `critical` a
`escalation` s `url` a vlastním `token`. Pro Monitoring zaregistrujte
smlouvu `/v1/observations` a dedikované `security-<rule>` check IDs.
Event ID i payload musejí přežít restart beze změny. Potvrzenka Monitoring
znamená uložení pozorování. Kritický příjemce přijímá POST s hlavičkou
`Idempotency-Key` a vrací potvrzenku `{eventId,receipt,status}`.
`status` `accepted` potvrzuje převzetí poskytovatelem, `delivered`
skutečné doručení. Při dalším stejném POST poskytovatel vrátí stejný
`receipt` a aktuální stav. Pro ostrou službu smlouvu nejdříve ověřte.
Převzetí uživatelem zaznamená samostatný `POST /v1/incidents/<id>/ack`
pod osobním tokenem po tom, co poskytovatel doloží doručení. Pět minut bez
převzetí spouští samostatnou trvalou instrukci pro zástup.

## Reakce, výpadek a návrat

- Ověřte kód a čas, přihlaste se jako jmenovaný operátor do
  `GET /v1/incidents/<id>`, potvrďte rozsah a časovou osu. Role a exporty
  z více organizací posuzujte pouze pod příslušným oprávněním. Zachovejte
  identifikátory a metadata důkazů. Soukromé kontakty ani obsah dat se
  nepřeposílají. U oprávnění ověřte přesný zásah proti schválené změně.
- Při potvrzeném incidentu eskalujte na vlastníka a podle pravomocí
  revokujte relaci nebo odeberte přístup kanonickým postupem. Pokud je
  prioritní outbox plný, nové granty selžou. Revokace a stávající výdej
  mají omezenou nouzovou cestu s čítačem ztrát a strukturovaným serverovým
  záznamem. Při chybě zápisu na disk se může čítač sám stát nedostupným.
  Před použitím mimo cvičení požadujte nezávislý záznam změny s aktérem,
  časem, rozsahem a důvodem, bez citlivého obsahu. Odebrání může selhat i
  na samotném databázovém zápisu, v tom případě postup řídí DBA.
- Ve cvičení zastavte příjem nebo jeho DB, ponechte relay běžet a pozorujte
  neúspěšné potvrzenky, rostoucí stáří, ztracené ACK a watchdog. Po návratu
  zkontrolujte `pending`, `quarantined`, `lost`, `remainingPriority`, `remainingStandard`,
  nejstarší položku, `sourceLagSeconds`,
  čas přijetí a počet unikátních událostí. Poškozenou položku nepřepisujte
  pod stejným ID, pokud ji příjem už zaznamenal. V případě doložené chyby
  a odsouhlaseného přehrání odložte prvotní záznam do důkazů. U položky,
  která nikdy nebyla přijata, odstraňte pod zámkem
  `quarantined_at`, `quarantine_reason`, `lease`, `lease_until` a
  nastavte `next_attempt=clock_timestamp()`. Zachovejte identitu a
  zopakujte handshake. Trvale ztracenou položku evidujte a obnovte z
  autorizovaného zdroje, pokud je dostupný.
- Při šumu změňte dotčené pravidlo na `record` a uveďte čas, verzi,
  důvod a vlastníka. Při regresi vypněte pouze dotčený zdroj v
  `source_scope`. Neodebírejte relay roli, dokud nepřevezme čekající
  outbox. U plánovaného vypnutí upravte očekávání watchdogu a záznam
  pokrytí. Záznam incidentu a příkazy k doručení lze archivovat jen podle
  schváleného incidentového postupu. Běžící eskalaci ukončete prokazatelným
  převzetím nebo schváleným vyřazením kanálu.
- Pravidelně spusťte `SELECT public.security_monitoring_expire_confirmed()`
  jako vlastník zdroje. Smaže nanejvýš 1000 potvrzených položek starších
  sedmi dní. Údržbová role sběrače spouští `SELECT security.expire_events()`.
  Smaže nanejvýš 1000 zpracovaných událostí starších 30 dní bez vazby na
  důkaz. Obnovu vyzkoušejte ve zvláštním PostgreSQL a s odpojeným
  produkčním doručováním. Ověřte počty, incident, doručení, převzetí a
  deduplikaci. Šifrovaná produkční záloha a oprávnění k ní musí projít
  samostatným pilotním cvičením.

## Meze před pilotem

Záznamový vzorek GoTrue sám neprokazuje historickou roli, identitu u
neúspěšného pokusu ani změnu kontextu. Stávající heslový hook může v rozsahu `auth_hooks` doplnit
ověřenou identitu a privilegium v okamžiku kontroly hesla. Úspěšná kontrola
hesla je před vydáním relace. Historické privilegium u dalších způsobů
přihlášení a spolehlivá změna přihlašovacího kontextu zůstávají neznámé. Pouhé použití
současných oprávnění zkresluje historické události. SQL stránka měří
sestavené řádky. Skutečné přenesení, specializované exporty, přímé role a
webmail jsou vyjmenované v matici. Odběr strukturovaných chyb
`festapp_security_monitoring_loss` a odmítnutí
`festapp_security_export_denied` ověřte v přiděleném provozním kanálu.
SQL transakce odmítnutí se vrací zpět s původním SQLSTATE.
