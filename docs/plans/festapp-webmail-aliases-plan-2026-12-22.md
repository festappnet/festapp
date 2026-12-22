# Aliasy a výchozí odesílatel ve Festapp Poště

**Rozsah.** Sdílené schránky Festapp Pošty na webu a v mobilním rozhraní webmailu. Správce spravuje adresy a oprávnění. Člen si pro každou schránku vybere vlastní výchozí adresu a chování při odpovědi. Ověřování `standard`. Jde o rozšíření stávajícího systému adres a oprávnění. Plán zahrnuje lokální implementaci a ověření. Publikace, nasazení a živé změny potřebují samostatné pověření.

## Ověřený stav a inspirace

- **Gmail.** V uživatelově přihlášeném Gmailu je v nastavení **Účty a import → Odesílat poštu jako** seznam adres a akce pro přidání. Dialog ukazuje jméno, e-mail a rozbalitelnou samostatnou adresu pro odpovědi. Účet měl jediného odesílatele. Výběr výchozího odesílatele pro více adres potvrzuje dokumentace Google. Převzít princip seznamu, jasného označení výchozí adresy a volby v poli **Od**. Rozhraní navázat na stávající styl Festapp Pošty. [Nápověda Gmailu](https://support.google.com/mail/answer/22370)
- **Festapp.** Na `origin/main` revize `57f8bfe44` jsou aliasy v `mail.webmail_addresses` a práva odesílat za jednotlivé adresy v `mail.webmail_members.send_as`. `webmail_resolve_recipient` směruje podle příjemce SMTP. `webmail_box_internal` vrací dostupné adresy s hlavní první. `blankDraft` v `apps/webmail/src/api.ts` bere první položku a `replyDraft` vychází z téhož výběru. `Composer.tsx` už umí ruční výběr a zobrazuje nedostupného odesílatele. `Admin.tsx` ukládá aliasy jako textový seznam v editoru schránky a akce `mailbox` v `database/functions/webmail/manage.sql` celý seznam nahradí.
- **Velehrad.** Živá kontrola organizace 8 potvrdila, že `tym.finance@absolventskyvelehrad.cz` je hlavní adresou, `finance@absolventskyvelehrad.cz` je volná a doména má zapnutý příjem i odesílání. Oprávnění konkrétních osob k novému aliasu ani živé doručení přes něj zatím nebylo ověřeno.

## Cílové chování

1. **Správa adres.** Ve správě existující schránky zobrazit tabulku nebo seznam s hlavní adresou, aliasy, stavem příjmu a možností odesílání. Každý alias má vlastní řádek a akci. Přidání má pole pro místní část a výběr z ověřených domén organizace s náhledem celé adresy. Hlášky rozlišují chybný formát, obsazenou adresu a nedostupnou doménu. U obsazené adresy nápověda neprozradí vlastníka mimo oprávněný rozsah. Po přidání je zřejmé, že příjem směřuje do stejné schránky a odesílání se uděluje v **Přístupu**. Odebrání popíše dopad na příjem, odesílání a rozpracované zprávy. Běžná úprava názvu ani přidání aliasu nemění hlavní adresu.
2. **Osobní preference.** Do **Nastavení schránky → Moje nastavení → Odesílání** přidat **Výchozí adresa odesílatele** a volbu **Při odpovědi použít adresu, na kterou zpráva přišla** / **Vždy použít výchozí adresu**. Vybrat lze pouze vlastní aktuálně povolené adresy. Preferenci ukládat po členu a schránce. U jediné adresy ukázat hodnotu bez prázdného rozhodování. U schránky pouze pro čtení vysvětlit, že odesílací adresy nejsou dostupné. Staré účty začínají v režimu výchozí adresy s existujícím pořadím dostupných identit. Přidání aliasu ani změna osobní preference automaticky neudělí právo odesílat.
3. **Výběr adresy.** Pro novou zprávu, přeposlání a kopii importovaného konceptu použít osobní výchozí adresu. Bez vhodné preference použít povolenou hlavní adresu a potom první povolený alias v ustáleném pořadí. Pro novou odpověď a odpověď všem v režimu podle příjemce dát přednost ověřenému příjemci SMTP přes stávající `MailApi.delivery`, pokud má člen právo z této adresy odesílat. Když údaj chybí, schránka nebo zpráva se mezitím změnila či adresa není povolená, zůstat u výchozí adresy. Hlavičky To/Cc ani údaje z importu bez ověřené obálky neslouží jako důkaz. Odpovědi musí zvládnout skrytou kopii a přesměrování. Znovu použít rozepsaný koncept s jeho dosavadní adresou a nikdy nepřepsat ruční volbu opožděnou odpovědí ze sítě.
4. **Od, doručování a oprávnění.** V editoru vždy čitelně ukázat skutečné **Od** a dovolit jednorázovou změnu napříč oprávněnými identitami. Při ztrátě oprávnění zachovat obsah konceptu, označit adresu a vyžádat výběr před odesláním. Fronta ani odesílací adaptér nesmí tajně nahradit odesílatele. Zpráva z aliasu má v odchozí poště i v doručeném originálu zamýšlené `From` a běžná odpověď příjemce se vrací na funkční adresu. Výchozí adresa slouží ručně psané poště. Automatickou odpověď při nepřítomnosti, newslettery, přihlašovací identity a vlastní hlavičku `Reply-To` ponechat v jejich stávajících pracovních postupech. Rozšíření o cizí SMTP nebo externí ověřování adres sem nepatří.

## Implementace a ověření

### 1. Databáze, oprávnění a kompatibilita

- Rozšířit `mail.webmail_members` aditivní migrací o nepovinnou preferovanou adresu a režim odpovědi. V `webmail_box_internal` rozšířit osobní projekci a opřít ji o společný seznam adres způsobilých pro odesílání. U neplatné preference vybrat bezpečnou výchozí hodnotu. `webmail('settings', …)` přijímá částečnou aktualizaci vlastního člena a server ověřuje adresu i povolené hodnoty režimu. Staré klienty a historická data pokrýt výchozím chováním.
- Ve stávající správě schránek přidat cílené operace přidání a odebrání aliasu nebo rovnocennou změnu s kontrolou revize. Využít `webmail_admin_internal` a kontrolu organizace, unikátní klíč adresy, kanonickou normalizaci a existující příslušnost domény. Zachovat stávající vstup pro vytvoření schránky. U starého editoru bez revize povolit změny názvu, pokud zaslaný seznam odpovídá aktuálnímu. Při rozdílu vrátit řízený konflikt a vyžádat aktuální rozhraní. Nový editor používá cílené operace a stávající vytvoření i nové operace sdílejí jednu interní validaci adres. Operace nad adresami a právy serializovat pro danou schránku, aby zastaralý editor nesmazal souběžně přidaný alias. Auditovat změny bez obsahu pošty.
- Při explicitním odebrání aliasu či práva uklidit související osobní preference a oprávnění atomicky. Při dočasně vypnutém transportu volit bezpečný efektivní výchozí stav. Potvrdit rozhodnutí o čekajících zprávách podle existující kontroly `can_send_webmail` v uložení, odeslání a `webmail_intent_valid_internal` před odesláním. Zachovat izolaci tenantů a platnou kontrolu `From` v SES adaptéru.
- **Výstup vlny:** Starý i nový klient funguje nad stejným stavem. SQL regrese pokryje dva členy sdílené schránky, odlišné preference, odebrání práva, cizí organizaci, obsazenou adresu, konflikt souběžných úprav, nedostupnou doménu a plánovanou zprávu s odňatým právem. Použít stávající `database/tests/emails/webmail_test.sql` a kanonický zdroj i migrační registr.

### 2. Rozhraní a chování při psaní

- Upravit `Admin.tsx`, `MailboxSettings.tsx`, `api.ts`, `Webmail.tsx`, `Composer.tsx` a český i anglický katalog. Nahradit textové pole na úpravu existujících aliasů seznamem s akcemi. Při uložení osobní preference posílat pouze změněná pole. Sdílet volbu odesílatele pro podporované způsoby vytvoření konceptu a využít stávající ukládání `from`.
- Pro čerstvou odpověď načíst ověřeného příjemce s krátkým omezeným čekáním. Při chybě nebo vypršení přejít na výchozí adresu. Výsledek svázat s konkrétním otevřením odpovědi, schránkou a zprávou. Zajistit obsluhu klávesnicí, přístupné názvy, viditelný fokus, stav uložení a chyb, obnovu správného fokusu a mobilní uspořádání. Stavy vyjádřit textem vedle vizuálního zvýraznění.
- **Výstup vlny:** V izolovaném testovacím prostředí projít vytvoření aliasu, jeho zobrazení členovi s právem i bez něj, uložení osobního výchozího odesílatele, novou zprávu, volbu Od, odpověď z aliasu, návrat k výchozí adrese při neověřené obálce a blokaci starého konceptu po odnětí práva. Ověřit i druhého člena a souběžnou správu. Doplnit CZ/EN nápovědu pro správce, nastavení i editor. Použít `pnpm run typecheck` a cílené testy v `apps/webmail`, příslušný SQL runner a `python3 automation/ci/run.py inventory` před publikací testů.

### 3. Ověření transportu a případný samostatný rollout

- V testovací instanci ověřit příjem obou adres do jedné schránky, originál zprávy odeslané z aliasu, návrat odpovědi, doručení při skryté kopii a ztrátu oprávnění mezi naplánováním a odesláním. Použít stávající transport a příjmový Worker. V testu vycházet z vlastní schválené testovací pošty. Veřejný test, živá změna konfigurace a skutečné e-maily se řídí samostatnou autorizací.
- Po schválení živého nasazení ověřit kompatibilní pořadí databáze, funkcí a webmailu, migraci a aktivní nasazení. Pro Velehrad znovu načíst schránku podle organizace 8 a potvrdit vlastnictví obou adres. Přidat `finance@` jako alias stávající `tym.finance@` a zveřejnit novou ověřenou verzi příjmových tras domény v D1. Zachovat její primární roli, členství a práva. Odesílání z nové adresy přidělit jen jmenovitě schváleným osobám. Osobní výchozí adresy si nastaví sami. Potvrdit doménu a skutečné povolení SES v používaném regionu a provést dohodnuté doručovací zkoušky v obou směrech.
- **Výstup vlny:** Dvě adresy jedné schránky, ověřené doručení a odesílání přes schválené identity. Při problému lze přednostně stáhnout nový klient a ponechat aditivní databázová pole. Další změny živých adres se řídí stavem a schváleným rozsahem.

## Nahrazované cesty

Ve webmailu skončí přepis aliasů přes jedno čárkami oddělené pole a přímé použití `sendAs[0]` v editoru bez vyhodnocení preference. Starší editor může dál vytvořit schránku. Pro změnu seznamu aliasů existující schránky si vyžádá aktuální rozhraní. Registrované aliasy, historie, koncepty, doručovací trasy a kontrola oprávnění zůstávají ve svých současných úložištích.

## Zpřesnění podle zdroje při implementaci

- Pracovní základ `b06e8e749` odpovídá ověřenému `origin/main`. Stávající `webmail_admin_internal` zamyká řádek nastavení organizace před všemi zápisy adres a práv, včetně hromadného editoru přístupů. Stejný zámek pokrývá cílené operace a kontrolu oprávnění při vydání povolení k odeslání.
- SQL regrese zakládá schránky na registrované doméně před zapnutím transportu. Vytvoření tento postup zachovává. Přidání aliasu k existující schránce vyžaduje doménu s povoleným příjmem a používá stejnou normalizaci, kontrolu organizace a unikátní klíč.
- `begin_email_send` kontroluje živé oprávnění a zneplatnění čekajícího záměru nad uloženým odesílatelem. Explicitní odebrání aliasu nebo odesílacího práva označí čekající doručení dané revize. Při opětovném udělení práva se tato revize sama neodešle. Autor může dosud neodeslanou zprávu vrátit do konceptů a odeslání potvrdit znovu. Pokus s vydaným povolením používá stávající pravidla dokončení a rekonciliace.
- `apps/webmail/wrangler.jsonc` zapíná pro Velehrad trvalý příjem. `worker/inbound.ts` při prvním přijetí ověřuje adresu proti aktivnímu snímku D1. Po schválené změně adresy proto správce aktualizuje snímek podle [provozního postupu](festapp-webmail-outage-recovery-RUNBOOK.md). U odebrání adresy provozní postup zahrnuje koordinaci stávajících čekajících doručení. Administrace ukazuje stav konfigurace a vysvětluje, kdy se příjem změní.

## Vlastní odesílatel jednotky a Festapp Pošta

Ruční pošta i objednávkové e-maily jednotky používají `public.email_messages`, `process-email-queue`, stejnou kontrolu pokusu v `begin_email_send` a stejný SES adaptér. Pošta sestavuje vlastní MIME kvůli viditelným adresátům, skryté kopii a návaznosti odpovědí. Obě větve volají stejný transport `sendSes`.

Výběr a oprávnění odpovídají účelu zprávy. Odesílatele objednávkových e-mailů určuje ověřená adresa v nastavení jednotky, kterou vybírá `organizer_order_sender_internal`. Vybrané objednávkové zprávy mají za stanovených podmínek náhradního platformního odesílatele. U ručně psané pošty určuje `can_send_webmail` povolené adresy podle členství ve schránce, práva k adrese a stavu domény. Při ztrátě oprávnění kontrola zastaví odeslání z vybrané adresy. Souhrn nepřečtených zpráv je samostatný automatický typ, který už používá ověřeného odesílatele jednotky.

Architektura ponechává společnou frontu, kontrolu pokusu a SES transport jako jediné místo odeslání. Případné další sjednocení má smysl u technických kontrol a auditu odesílatele, pokud obě větve zachovají svůj rozsah oprávnění, ověřování a chování při ztrátě adresy. Ověření adresy pro jednotku ani nastavení aliasu samo nezakládá oprávnění v druhém pracovním postupu.

## Navazující kontrola

Po aktualizaci pracovního stromu na ověřený `origin/main` `394d0d9a4` jsme doplnili ochranu při rychlém odebrání a opětovném udělení práva. Pošta zachová adresu a obsah pozastavené zprávy a vyžádá nové potvrzení odeslání. Editor po odmítnutí odesílatele obnoví seznam povolených adres. Pokud člen o odesílání přijde, může editor zavřít po uložení úprav do místní zálohy a znovu otevřít koncept ve stejném prohlížeči. Ve vložené mobilní Poště platí místní záloha po dobu otevřené relace.

Regrese ověřuje, že dříve připravený pokus nezíská povolení ani po opětovném udělení práva a že výslovné nové naplánování má novou revizi. Prohlížeč ověřuje zavření editoru bez možnosti odesílat a obnovení lokálních úprav nad původním serverovým konceptem na desktopu i mobilu. Při souběžných exportech použijte pro Metro samostatný `TMPDIR` a čistý export. Při lokálním ověření export se sdílenou cache obsahoval jiné zdroje, zatímco izolovaný export obsahoval změny a prošel prohlížečovou zkouškou.

## Lokální ověření

- Kanonický SQL runner na jednorázové databázi ověřil schránky, frontu, souhrny a shodu zdrojů s migracemi ve 4 testovacích souborech. Regrese aliasů pokrývá oddělené volby dvou členů, vlastnictví v organizaci, formát a kolize adres, zastaralý editor, vypnutou doménu, odebrání aliasu a zamítnutí povolení k odeslání již připravené zprávy po odnětí práva.
- Příjmový Worker a transportní handler nad skutečným lokálním PostgreSQL ověřily přijetí na hlavní adresu a alias téže schránky. Test odpovědi se skrytou obálkovou adresou ověřil, že se nový alias začne přijímat až po publikaci úplného snímku do testovací D1. Testy SES ověřily obálku, alias v doručovaném MIME `From`, návaznost odpovědi a selhání po odnětí práva. Externí SMTP a SES byly nahrazeny testovacími vstupy a adaptéry.
- Prošly `pnpm run typecheck`, export Expo, sestavení Workeru s `--dry-run`, kontrola inventáře CI a kontrola kanonických vlastníků migrací. Webové a Worker unit testy mají 86 úspěchů. Oba případy vyžadující PostgreSQL prošly ve zvláštním běhu s lokální databází.
- Playwright prošel v izolovaném Chromium pro scénáře `aliases`, `mobile` a `desktop-and-origins`. Scénář aliasů ověřil přidání, zobrazení bez odesílacího práva, uložení osobní volby, jednorázovou změnu **Od**, automatický výběr aliasu skrytého v obálce, návrat k výchozí adrese při chybějícím důkazu a znovuotevření konceptu s blokovaným odesláním po odebrání práva. Běžel na desktopu i při šířce mobilu.


## Správci schránek a limit aliasů

Správce schránky přidává alias v **Nastavení schránky > Aliasy**. Správce organizace může dál použít administraci Pošty. Server u každé schránky povoluje nejvýše pět aliasů a adresu rezervuje jen jednou v kanonickém registru. Požadavky na přidání se řadí spolu se změnami členství, aby dvě souběžné žádosti nepřekročily limit. Přidání aliasu nepřidělí oprávnění k odesílání.

U domény s trvalým příjmem Worker ověří příjemce chybějícího v úplném snímku D1 v kanonickém PostgreSQL. Příjem na nový ověřený alias tedy může začít hned po uložení. Při výpadku PostgreSQL použije Worker snímek pro dříve zachycené trasy. Doručení na adresu, která ve snímku chybí, vyvolá dočasnou SMTP chybu. Podrobný postup je v [příjmovém runbooku](festapp-webmail-outage-recovery-RUNBOOK.md).

Na podkladu `d730dde13` používají aliasy nové směrování jednotlivých částí nastavení, které mezitím přidal export schránky. SQL ověření pokrylo přístup správce schránky bez práva odesílat, zamítnutí běžného člena a cizí organizace, kolizi s hlavní adresou a shodný limit pro správce schránky i organizace. Příjmový a doručovací Worker prošly sedmi testy se skutečným lokálním PostgreSQL. Nový alias přijal zprávu před publikací snímku a po publikaci se opakovaná zpráva neduplikovala. Ověření použilo izolované prostředí bez změn produkčních práv a tras.

Scénáře `aliases`, `desktop-and-origins` a `mobile` prošly v izolovaném Chromium. Ve scénáři aliasů běžný člen nemá část Aliasy a správce bez oprávnění odesílat přidá alias přes nastavení na desktopu i mobilu. Zkouška ověřila také osobní nastavení a obnovení konceptu po odebrání práva.

## Odebrání aliasu správcem schránky

Dosavadní `alias_remove` procházel administrací organizace, zatímco `alias_add` kontroloval i správce konkrétní schránky. Obě akce teď používají společné oprávnění a zámek schránkové organizace. Odebrání pozastaví čekající zprávy z odebrané adresy, odebere odesílací oprávnění, vyčistí osobní výchozí volby a zapíše audit. Stávající doručená pošta a obsah konceptů zůstávají dostupné. K potvrzení slouží stejný dialog v nastavení schránky i v administraci.

Úplný provozní snímek D1 mohl dosud obsahovat i odebraný alias, který Worker přijal a následně zadržel kvůli změně trasy v databázi. Při dostupném registru Worker nyní ověřuje každou novou příjmovou obálku v PostgreSQL a odebranou adresu odmítne ještě před příjmovým zápisem. Při výpadku využije známé trasy z úplného snímku. V obálce již přijaté zprávy ponechá původní schránku. Pokud trasa mezitím zanikla nebo se změnila, zadrží zprávu pro kontrolu.

## Odesílání z aliasů správcem schránky

Výběr odesílatele dříve vycházel pouze z adres uložených v `send_as`. Správce nyní získá odesílání ze všech aliasů své schránky přímo z role, pokud má doména odesílání povolené. Právo k hlavní adrese a výslovná práva zadaná v Přístupech se řídí uloženými volbami. Stejnou pravomoc vyhodnocují pole Od, osobní preference i kontrola čekající zprávy před odesláním. Při ztrátě posledního oprávnění k adrese Pošta vyčistí neplatnou výchozí volbu a pozastaví dříve naplánované zprávy.
