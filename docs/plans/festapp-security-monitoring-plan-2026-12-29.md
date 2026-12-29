# Bezpečnostní monitoring Festappu

Datum 29. 12. 2026

Výchozí revize `4b4a3739370319fd619d600fa68c35ae684e564b` z `origin/main`

Ověřování `standard`. Stav je připraveno k lokální implementaci. Produkční kroky vyžadují samostatné schválení.

## Výsledek a rozsah

Odpovědná osoba dostane upozornění na nečekanou změnu privilegovaného přístupu, podezřelé přihlášení správce, neobvyklý výdej citlivých dat nebo slepý výpadek sběru. U každého alertu identifikuje dotčený rozsah, otevře dohledatelné důkazy a podle runbooku rozhodne o incidentu. Pilot pokryje jednu výslovně schválenou organizaci. Změny na sdíleném backendu i sledování práv s dopadem na celou platformu mají vlastní schvalovací hranici. Plán je aditivní. Automatické blokování účtů, nákup SIEM, změny klientských rozhraní a plošný sběr veřejného provozu jsou mimo rozsah.

Průmyslový postup spojuje bezpečnostní logy mimo sledované prostředí, pravidla nad několika zdroji, odpovědnou osobu a cvičení reakce. Pro první verzi použijeme malý samostatný sběrač s trvalým úložištěm a existující Monitoring pro incidenty. SIEM znovu posoudíme po pilotu podle objemu dat, práce s vyhledáváním, složitosti korelace a provozní kapacity. Pohotovost musí mít přiděleného člověka. Pokud má někdo reagovat nepřetržitě, musí být domluvená rotace nebo externí služba. [CISA a partneři](https://www.ic3.gov/CSA/2024/240822.pdf) · [NIST SP 800-61r3](https://csrc.nist.gov/pubs/sp/800/61/r3/final) · [OWASP Logging](https://cheatsheetseries.owasp.org/cheatsheets/Logging_Cheat_Sheet.html)

## Ověřené výchozí body

| Zjištění | Zdroj v repozitáři | Dopad |
| --- | --- | --- |
| Monitoring hlídá backend, e-mail, hostitele a chyby Edge. E-mail má sdílený limit 10 zpráv za hodinu a cooldown. | `docs/operations/monitoring/README.md`, `workers/self-hosted-monitor/src/index.mjs`, `supabase/functions/_shared/monitoring-sdk/index.d.ts` | SDK má `raiseIssue`, `heartbeat` a potvrzenky z `flush`. RAM buffer SDK nemá roli trvalé fronty. Kritické doručení musí fungovat i při vyčerpání sdíleného limitu. |
| Oznámení o prvním přihlášení se deduplikuje podle uživatele a vynechává neúspěšné i opakované pokusy. Listopadová evidence dokládá tabulku auditních událostí Auth. | `docs/operations/monitoring/README.md`, `docs/operations/monitoring/DATABASE-SPACE-2026-11-12.json` | Samostatně ověřit, které události a kontext skutečně poskytuje nasazená verze Auth. |
| Běžná aplikační oprávnění se mění zápisem do tabulek. Říjnový audit popisuje pgAudit pro zápisy, DDL a databázové role. | `database/functions/users/save_occasion_user_for_edit.sql`, `database/functions/people/access_invitations.sql`, `database/functions/users/update_unit_user.sql`, `docs/operations/security-audit-2026-10-16.md` | Aplikační audit má zaznamenat efektivní změnu oprávnění v kanonickém místě zápisu. pgAudit může pomoci odhalit odchylku mimo aplikační cesty. |
| Autorizace exportu a získání stránky jsou různé operace. Webmail má vlastní audit. | `database/functions/authoring/exports.sql`, `database/functions/authoring/export_columns.sql`, `database/functions/webmail/export.sql` | Měřit skutečně vrácené řádky v citlivých cestách. Posoudit pokrytí webmailu zvlášť. |

Živá konfigurace, licence, objemy, kontakty ani chování při výpadku nebyly při tvorbě plánu ověřovány. Pro Cloudflare rozlišit WAF, přihlášení v Accessu a audit změn účtu. Dostupná pole a možnosti odběru ověřit pro konkrétní účet. Zablokovaný požadavek ve WAF sám o sobě má charakter pokusu. [Cloudflare Logpush](https://developers.cloudflare.com/logs/logpush/) · [Cloudflare Audit Logs](https://developers.cloudflare.com/fundamentals/account/account-security/audit-logs/) · [Supabase Auth Audit Logs](https://supabase.com/docs/guides/auth/audit-logs)

## Architektura a smlouvy

**Zdroje → trvalý příjem mimo Festapp → pravidla → incident → ověření člověkem.** Výchozí řešení je samostatný malý sběrač s PostgreSQL v oddělené provozní identitě, s omezeným přístupem k auditním datům, šifrovanou zálohou a ověřenou obnovou. Volba hostingu, síťové konfigurace a kritického kanálu je součástí produkčního schválení. Lokálně použít izolovaný sběrač a záznamový přijímač notifikací. Produkční host může události odesílat, ale jeho identita nemůže číst nebo mazat dříve přijaté záznamy. Vlastní přístup k vyšetřování a správa retence mají samostatná oprávnění. Stav sběru ověřuje nezávislý watchdog, který vidí i výpadek samotného sběrače.

- **Událost.** Verzované schéma s povolenými poli. Stabilní ID v rámci zdroje, prostředí, čas vzniku a přijetí v UTC, typ, výsledek, aktér, subjekt, ověřený rozsah hierarchie, případně korelační ID a typově omezený kontext. Podle typu povolit předchozí a nový stav role, počet řádků, identifikátor datasetu nebo příznak změny přihlašovacího kontextu. Chybějící údaje mají explicitně neznámou hodnotu. Identita služby a případného delegujícího uživatele jsou samostatná pole. Zdroj a rozsah se odvozují serverově. Do notifikací patří kód, závažnost, čas, rozsah a odkaz na incident. Přístup k důkazům vyžaduje samostatné ověření. Bez tokenů, hesel, obsahu exportu, těl požadavků, kompletních URL s parametry a zákaznických e-mailů. IP či údaje o zařízení používat jen v potřebném rozsahu se schválenou retencí. Preferovat odvozený příznak změny kontextu.
- **Aplikační zápis.** Privátní SQL helper pod existujícím kanonickým autorizačním rozhodnutím zapíše audit v téže transakci jako skutečná změna privilegia. Porovná stav před a po pod stejnou serializací jako mutace. Odmítnutá mutace, rollback, replay a nezměněný stav nevytvoří falešný úspěch. Použít stabilní identitu mutace tam, kde ji již kontrakt poskytuje. U nových privilegovaných grantů v aktivním rozsahu je místní audit součástí úspěchu transakce. Při zaplnění auditního prostoru má zůstat dostupné bezpečnostní odebrání přístupu. Pro tento stav navrhnout omezenou nouzovou cestu s nezávislým záznamem a okamžitým signálem ztráty viditelnosti. Chování předem schválit a otestovat. Výpadek vzdáleného příjmu operaci nezastaví, pokud trvalý lokální outbox funguje. Výjimka při obnově pouze podle schváleného nouzového postupu s nezávislým záznamem. Žádné perzistentní aplikační triggery, HTTP v DB transakci ani klientský přístup do auditních tabulek.
- **Doručení.** Příjem sémanticky alespoň jednou a deduplikace unikátním klíčem zdroj + ID. Opakování se stejným ID a odlišnými daty je chyba integrity. Potvrzovat až po trvalém uložení. Souběžné zpracování outboxu použije omezený claim s krátkým lease a ověřením vlastnictví při potvrzení. U outboxu označovat potvrzené položky podle jejich vlastní identity a lease, nikoli postupem přes největší pozorované pořadové číslo. Tím později potvrzená paralelní transakce nevypadne z exportu. U čtení zdrojových logů postupovat podle ověřené semantiky každého zdroje, s překryvem a deduplikací tam, kde může dojít k pozdnímu zápisu. Omezený počet položek, velikost dávky, čas, souběh a retry backoff. Vyhradit kapacitu pro prioritní záznamy, aby ji běžná telemetrie nevyčerpala. Chybné záznamy oddělit, vykázat a řízeně přehrát. Při růstu fronty hlídat stáří nejstarší položky, zbývající kapacitu a rozdíl mezi vznikem a přijetím.
- **Retence a režimy.** Pro pilot navrhuji 30 dnů pro minimalizované události a 7 dnů pro již potvrzené položky zdrojového outboxu. Nepotvrzená data se čistí jen schváleným postupem s evidencí ztráty nebo náhradním zabezpečeným přenosem. Incidenty a důkazy mají vlastní schválenou retenci, zohledňující probíhající vyšetřování. Režimy po zdroji a rozsahu jsou vypnuto, záznam a upozornění. Rozdělit health kontrolu, přístup k důkazům a změny detekcí. Verze pravidla a důvod alertu se zaznamenají.
- **Incident a doručování.** Klíč incidentu používá pravidlo, rozsah a konkrétní epizodu. Přechod do incidentu a příkaz k doručení uložit atomicky ve sběrači. Obnovit pokus po restartu, po ztraceném potvrzení ověřit kontrakt vzdálené služby a použít stabilní klíč. Vést zvlášť přijetí, doručení a lidské převzetí. Monitoring je evidenční a běžný upozorňovací kanál. Kritický alert má schválenou cestu s nezávislým poskytovatelem nebo pohotovostní službou. Použít existující provozní mechanismus, bude-li splňovat požadavky. Žádný nový přímý odesílač aplikačního e-mailu.

## Vlny implementace

### 0. Mapa skutečných vstupů a hranic

V novém task worktree revidovat `CONTRIBUTING.md`, `automation/ci/checks.json`, kanonický SQL inventory a writer registry. Vytvořit tabulku cesta, typ oprávnění nebo dataset, kanonický zapisovač či čtečka, rozsah, dostupná pozorování a test/výjimka. Projít `save_occasion_user_for_edit_internal_v1` a jeho sync volající, pozvánky, jednotky, organizace, provisioning, import, rušení, přímé a servisní zápisy. Pro export začít authoring RPC, prověřit specializované exporty a citlivá čtení dostupná i přes běžné API. U Auth otestovat na ekvivalentní verzi, jak jsou identifikovány úspěch, neúspěch, změny MFA a relace. Běžný refresh tokenu se nemá počítat jako nové přihlášení. Určení privilegia musí odpovídat okamžiku události a rozsahu. Chybí-li historický kontext, zdroj to označí a pravidlo nesmí odhad vydávat za zjištěný fakt.

Výstupem je doložená matice MVP, seznam nezachycených cest a návrh provozních zdrojů, vlastníků, kvót a nákladů. Neprovádět změny produkčních oprávnění ani ruční testy proti živým uživatelským účtům.

### 1. Sběr, trvalé doručení a dohled

Postavit lokální příjem, auditní úložiště, validaci typů, dávkování a retry podle smluv výše. Zřídit minimální identity pro příjem, čtení a údržbu. Pro aplikaci připravit aditivní SQL migraci podle kanonického katalogu, s interní ACL a bezpečným výchozím vypnutím. Pokud je nutné vystavit privátní čtečku přes existující službu, ověřit ve standardních auth/ACL testech, že anon, authenticated a ostatní provozní identity nemají čtecí ani zápisový přístup mimo svůj kontrakt. Žádné přímé otevření produkční databáze do internetu.

Dodat samostatné heartbeat kontroly zdrojů a sběrače. Idle zdroj lze považovat za zdravý po úspěšném ověření jeho dostupnosti a čerstvé potvrzence, ne podle toho, zda náhodou nastala citlivá událost. Zamrzlý kurzor nebo stárnoucí fronta mají vlastní signál. Lokálně ověřit příjem, deduplikaci, ztracené ACK, výpadek úložiště, obnovení po restartu, izolaci organizací a oprávnění. Vlna končí, když simulovaný výpadek vyvolá upozornění a po obnově se fronta vyprázdní s doloženým počtem unikátních událostí.

### 2. Integrace oprávnění, Auth a výdeje dat

Zapojit audit do vybraných kanonických zapisovačů efektivních oprávnění. Přímé nebo servisní zápisy, které musí zůstat, prověřit přes pgAudit a srovnání omezených snímků grantů. Uveďte, že snímky mohou minout krátkou změnu mezi dvěma měřeními. Pro Auth napojit podporované auditní události. Vnější zdroje typu SSH a Cloudflare přidat do pilotu jen s ověřenou dostupností, rozsahem a čerstvostí. Při nedostupnosti dokumentovat konkrétní mezeru. Z existujícího prvního přihlášení nedělat zdroj detekce.

U authoring exportu rozlišit odmítnutí, povolení a vydané stránky. Počet vrácených řádků měřit na serveru a odlišit sestavenou odpověď od přenosu doloženého na hraně. U read-only RPC zachovat režim a doplnit měření na serverové hraně, pokud by zápis měnil kontrakt. U webmailu rozlišit vydání download lease od doloženého stažení. Počítat stránky a případné další schválené cesty podle aktéra, datasetu a rozsahu. Kde existuje stabilní identita běhu a stránky, použít ji pro deduplikaci známých replayů. Opakované získání dat bez průkazné identity může být skutečný výdej a má se započítat. Při instrumentaci držet původní autorizaci, stránkování i veřejný kontrakt. U často volaných čtení změřit režii a omezení fronty při syntetické prodejní špičce. Při auditní chybě výdeje dat zachovat běžné čtení jen tam, kde to schválená politika připouští a kde je výpadek ihned viditelný. Případné blokující chování exportu vyžaduje výslovně schválený provozní dopad.

Vlna končí, když každý řádek matice MVP má test nebo popsanou výjimku, zápis role a audit mají společný rollback a syntetický vícestránkový export publikuje ověřitelný počet bez obsahu zákaznických dat.

### 3. Pravidla, pilot a pohotovost

| Pravidlo | Pilotní vyhodnocení |
| --- | --- |
| Citlivé oprávnění | Zaznamenat všechny pokryté skutečné změny. Vyšší závažnost při oprávnění s vysokým dopadem bez odpovídajícího ověřeného schválení, nouzovém či přímém zásahu nebo v kombinaci s podezřelým přihlášením. Schválený předpokládaný zásah korelovat podle aktéra, subjektu, rozsahu a času. |
| Přihlášení správce | V záznamovém režimu vyhodnotit úspěch po sérii selhání, změnu MFA a nový doložitelný přihlašovací kontext. Důraz na korelaci s citlivou operací. Samotná změna IP při cestování má nízkou váhu. |
| Neobvyklý výdej dat | Sčítat řádky v klouzavých oknech, pro pilot 15 minut a 24 hodin. Měřit podle účtu, rozsahu a datasetu. Nastavit hranice až ze záznamového vzorku včetně prodejní špičky a testu pomalého sběru přes více stránek. |
| Slepota monitoringu | Evidovat výpadek zdroje, chybějící potvrzenku, zamrzlý kurzor a rostoucí stáří fronty. Pro test u minutové sondy použít tři chybějící potvrzenky jako počáteční hranici, upravit podle ověřených zpoždění zdroje. |

Nejprve přehrát lokální syntetická data. Po schváleném nasazení měřit ve záznamu aspoň sedm dnů včetně reprezentativní špičky, jinak pilot prodloužit nebo doložit její simulaci. Rozhodnutí o intenzitě alertů a schvalovacím signálu uložit s verzí pravidla. Jako kritický syntetický scénář použít podezřelou privilegovanou relaci následovanou změnou oprávnění a neobvyklým výdejem dat v souvisejícím rozsahu, s počátečním korelačním oknem 15 minut. Pravidla testovat na rozhozeném pořadí, duplikátech, různých organizacích, běžném provozu a očekávaných neškodných změnách. Ověřit kombinaci přihlášení, změny oprávnění a stránkovaného exportu i kritický kanál při vyčerpaném e-mailovém limitu.

Runbook jmenuje odpovědnou a zástupnou osobu bez publikace soukromých kontaktů v Git. Operátor ověří pravost a rozsah, uchová odkazy na důkazy, rozhodne o eskalaci a podle pravomocí o revokaci relací nebo omezení přístupu. U sdíleného backendu určí dotčené organizace. Nevyřízený kritický incident má připomínku nebo eskalaci k zástupu. Pro pilot je cílem u kontrolovaného scénáře doručení kritické notifikace do pěti minut od vzniku korelovaného signálu. Zaznamenat měřenou latenci a zvlášť převzetí člověkem. Produkční upozornění zapínat až po průchodu touto vlnou.

## Ověření a nasazení

- Lokální SQL testy spustit příkazem `node web_client/scripts/run_db_tests.js` s konkrétními přidanými soubory v testem vlastněné DB. Přidat kanonické testy zaměřené na ACL, rollback, opakování, souběh, legitimní operace a výdej dat. Doplnit registraci v CI, pokud test nový inventář sám nezachytí.
- U sběrače a napojení testovat kontrakty s místními náhradami cílových služeb. Jestliže se změní monitorovací router, použít také `node --test automation/tests/monitoring_router.test.mjs`. Jestliže se změní Worker, spustit jeho cílené Node testy z příslušného balíčku. Dodržet pnpm 11.24.0 a frozen lockfile. Změny do sdílených cest prověřit jejich existujícími testy.
- Zapsat přesnou revizi, příkazy a výsledky. Výběr kanonických lanes přes `python3 automation/ci/run.py affected <změněné-soubory>` a `./automation/test_ci.sh`. Před případnou autorizovanou produkční akcí uplatnit všechny relevantní zdrojové a release gates včetně přesného `baseMainSha` pro tenant overlay nebo deployment podle pravidel repozitáře. U nasazení Supabase ověřit kanonický cíl dle aktivačního dokumentu a zachovat schválené runtime a DB postupy.
- Po schválení nasazovat v pořadí úložiště a watchdog, vypnuté aditivní schéma, producenti a příjem, záznamový pilot, upozornění. Při šumu návrat do záznamového režimu. Při provozní regresi identifikovat dotčený producent, vypnout jeho aktivaci podle schváleného runbooku, zachovat již zapsané události a viditelně označit mezeru v pokrytí. Samostatně otestovat návrat do provozu a přehrání nepotvrzených dat. Žádné destruktivní změny ani odstraňování historie v rollbacku.
- Stávající provozní sondy, první přihlášení, audit Auth a pgAudit zůstávají na svých stávajících hranicích. Tato změna nevyžaduje odstranění legacy cest. Testovací směrování a testovací identity po cvičení odstranit ze schváleného pilotního prostředí a uchovat ověřovací protokol.

## Definice hotového výsledku

Lokální implementace je hotová, když všechny vlny mají doložené testy, matice pokrytí a výjimek odpovídá zdrojům, přehrání nevytváří duplicitní epizody, izolace a retence jsou ověřené a existuje spustitelný postup nasazení, obnovy a reakce. V projektu musí být dohledatelné, které části ještě vyžadují produkční oprávnění.

Produkční výsledek je hotový po schváleném pilotu, když určený člověk převezme testovací kritický alert, dokáže dohledat časovou osu a je doložený výpadek i obnova sběru. Rozšíření pilotu vyžaduje samostatné určení rozsahu. Systém detekuje vymezené signály. Útočník s plnou kontrolou zdroje může potlačit událost před jejím předáním. Oddělené úložiště chrání dříve přijaté záznamy a watchdog upozorní na měřitelné přerušení sběru.

## Revize pracovního plánu

Implementační základ je `4b1b7c1d296e9475834ef6eb0a9d9dbc531e594e`.
Tato revize vlastní kanonické SQL a odděluje cílené lokální testy od úplného
release gate v GitHubu. Aktivní Auth image v repozitáři má verzi v2.197.0.
`report` je v autorizaci authoringu, ale chybí v katalogu stránkovaných
datasetů. Měření stránek se řídí katalogem, report zůstává samostatnou cestou.
Výdej ze SQL dokládá sestavení odpovědi. SQL výjimka autorizace vrací původní
chybu a její transakce nemůže uchovat outbox; důkaz odmítnutí musí pocházet
z hranice, která vidí konečný výsledek. Viz
[mapa pokrytí](../operations/monitoring/security-coverage.md).

## Lokální ověření a hranice pilotu

Lokální cvičení používá výhradně syntetické identity, databáze ve vlastnictví
testu, skutečný PostgreSQL a příjemce na loopbacku. Kontrola ACL rozlišuje
zdrojovou roli, runtime sběrače, samostatný watchdog, operátora a údržbu.
Cvičení zahrnuje ztracené ACK, nesouhlas payloadu pod stejným ID, leasing,
opožděný commit, opakovaný přenos po odstávce producenta, dočasně nedostupnou
DB, restart příjmu, doručení i eskalaci výpadku, převzetí přes chráněné API a
obnovu důkazů ze zálohy. Zkouška s 200 stránkami ve čtyřech souběžných relacích
dokládá lokální režii a úplné vyprázdnění fronty. Mezní hodnoty průchodnosti
a retence produkčního úložiště se nastaví po pilotním měření.

Připnutý GoTrue ověřený lokálně má verzi v2.197.0 a digest
`sha256:3439d5affb9e96395d1348521f4c675eea7096d8d76d18d4e31fcc08df802116`.
Jeho audit neposkytl ověřeného aktéra neúspěšného hesla ani historii rolí.
Kritický scénář používá synteticky doložený privilegovaný přihlašovací signál.
Přesné pokrytí včetně míst, kde produkce musí doplnit důkaz, a postup
před autorizovaným zapnutím jsou v [matici](../operations/monitoring/security-coverage.md)
a [runbooku](../operations/monitoring/security-monitoring.md).

## Rozhodnutí o přímém produkčním rozsahu

Uživatel schválil pokrytí všech současných organizací na kanonickém
backendu a následně určil přímé produkční nasazení bez oddělené pilotní
instance. Inventář potvrdil 21 organizací. Jmenný rozsah, nastavení
logování a nainstalovaný Auth zaznamenává chráněný provozní protokol.
Platformové role a přenos na host `napojse-prod-01` nejsou v rozsahu.

Na produkčním hostu lze provozovat sběrač s vlastním PostgreSQL pod
oddělenou identitou a současně potvrzovat auditní dávky až po ověřeném
zašifrovaném zápisu do schváleného produkčního R2 archivu mimo host.
Nezávislý watchdog a kritický kanál si zachovávají samostatné ověření.
Ověření přesného release gate, dostupné infrastruktury, vlastníka důkazů
a doručení před zapnutím upozornění platí dál.
