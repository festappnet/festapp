# Přihlašování na dobrovolnické směny ve Festappu

Stav: návrh k produktovému schválení. Zdroj: `4253c674c1584dfdd0ecbe19a34101ef82379183`. Ověření implementace: `standard`. Architektonickou revizi nad kódem provedla GPT-6.3 Astra.

## Výsledek pro organizátora a dobrovolníka

Organizátor otevře **Dobrovolníci → Tabulka**, založí aktivitu, vyplní název, typ, místo a popis práce a přidá konkrétní termíny s kapacitou. Stejný rozpracovaný plán zůstane dostupný přepnutím na **Časovou osu**. Po publikaci organizátor zkontroluje veřejný náhled, otevře přihlašování a zkopíruje jeden odkaz k akci.

Dobrovolník otevře odkaz na běžném webu. Vybere den, prohlédne si nabízené směny a po přihlášení si vybere konkrétní termíny. Potvrzenou směnu najde na stejné stránce v **Moje směny** a ve svém osobním rozpisu. Organizátor vidí skutečnou obsazenost a přihlášené z jednoho zdroje.

**Pevné rozdělení rozhraní.** Všechna nastavení organizátora patří do současné Flutter administrace události pod Dobrovolníky, kde dnes běží časová osa. Veřejný HTML web client obsluhuje prohlížení nabídek, přihlášení na směnu a správu vlastních přihlášek. Organizátorský náhled na stránku se otevře obdobně jako odkaz pro účastníky a režim náhledu nezapisuje přihlášky.

## Slovník a rozhodnutí pro první vydání

| Pojem | Význam a chování |
| --- | --- |
| Aktivita | Opakovatelný druh práce, např. Registrace. Má název, typ práce, výchozí místo a veřejný popis. Může existovat bez termínu. |
| Nabízená směna | Konkrétní termín aktivity se stabilním ID, místem, začátkem, koncem, obtížností a počtem míst. Přístupná po publikaci a otevření přihlašování. |
| Přihláška | Potvrzená rezervace místa na směně pro konkrétní účet. Zrušení uvolní místo. |
| Ruční přiřazení | Stávající způsob, jak organizátor zapíše konkrétní osobu na časovou osu. |
| Bodový cíl | Volitelný společný cíl akce, například 4 body. Počítá se z potvrzených nabízených směn. |

1. **Veřejné prohlížení, přihlášení pro dobrovolníky akce.** Veřejný odkaz funguje bez účtu pro prohlížení. Místo si rezervuje přihlášený dobrovolník dané akce. Pro první vydání předpokládáme stávající seznam dobrovolníků. Otevřený nábor nových lidí by doplnil samostatný krok registrace a pravidlo schválení účasti. Odkaz sám žádnou roli neuděluje.
2. **Tabulka ukazuje i aktivity bez času.** Bez termínu je organizátor může založit a upravit. Na veřejnou stránku se dostanou až jejich konkrétní publikované termíny. Nabídka bez času, například průběžná pomoc, je samostatné produktové rozhodnutí.
3. **Lehká = 1 bod, těžká = 2 body.** Obtížnost je v první verzi povinná pro nabízenou směnu a předvyplní se výchozí hodnotou aktivity. Typ práce má vlastní pole, například Registrace nebo Technika. Body určuje server ze stabilních hodnot `light` a `hard`. Pro cíl 4 bodů funguje jedna těžká a dvě lehké, dvě těžké i čtyři lehké směny. Navržené otevření první verze počítá body bez cíle. Volitelný cíl a přehled nedostatku bodů přijdou v další etapě podle části níže.
4. **Postupné přihlašování.** Člověk může začít jednou směnou. Cíl označuje stav `splněno` nebo zbývající body. Schvalování výjimek, hlídání skutečného odpracování a povinné finální odevzdání rozpisu vyžadují zvláštní zadání.
5. **Potvrzení po jedné směně.** Kapacita platí až po potvrzení serveru. Po otevření přihlašování je možné místo zrušit do začátku směny. Organizátor může přihlašování zavřít a stávající přihlášky dále spravovat. Zavření blokuje nové rezervace, přihlášený dobrovolník má do začátku směny stále přístup k vlastní rezervaci a jejímu zrušení. Čekací listina, držení míst v košíku, anonymní účty, platby a automatické upomínky jsou mimo první vydání.

## Rozhraní organizátora

- **Časová osa | Tabulka** je přepínač společného editoru, nikoli nová sekce s vlastním konceptem. Přepnutí zachová vyhledávání, záznamy, undo/redo a stav ukládání. Horizontální posun a zoom jsou uživatelský stav časové osy.
- Tabulka řadí aktivity podle existujícího pořadí plánu. Primární sloupce jsou **Aktivita, Typ, Místo, Směny, Obsazenost, Stav**. Rozbalený řádek ukáže termíny s datem, časem, obtížností, body, počtem přihlášených a akcemi. Filtry **Den, Typ, Bez termínu, Stav** a hledání s diakritikou i bez ní. Aktivita bez termínu má viditelnou akci **Přidat směnu**. Na úzkém panelu zůstanou v základním řádku název, stav a akce a další informace budou v detailu.
- Formulář aktivity má části **O aktivitě** a **Nabízené směny**. Nabídka je zpočátku vypnutá, stávající interní popis a místa se na veřejný web nepřenášejí automaticky. Organizátor zadá veřejný popis a zvolí veřejně použitelný název místa. Termíny lze přidávat do stejné aktivity a sdílet výchozí nastavení, přičemž každý termín má vlastní kapacitu a obtížnost.
- Časová osa může zobrazit nabídky s obsazeností a potvrzená jména jako odvozenou, vizuálně označenou vrstvu. Přihláška se spravuje v detailu směny. Pro první verzi jsou na časové ose plně editovatelné stávající ručně přiřazené bloky, nabídky se upravují v detailu a v tabulce.
- Pruh **Přihlašování** ukazuje stav **Zavřeno / Otevřeno**, poslední publikaci, **Veřejný náhled**, **Otevřít přihlašování** a **Zkopírovat odkaz**. Po prvním publikování zůstává stránka zavřená. Náhled ukazuje přesně poslední publikovaná veřejná pole. Koncept zůstává dostupný organizátorovi.
- Detail směny zobrazí obsazenost, přihlášky a explicitní akci **Zrušit přihlášku**. Změnu času, místa, obtížnosti nebo smazání obsazené směny editor při publikaci zablokuje s odkazem na konkrétní záznam. Organizátor nejprve vyřeší přihlášky. Kapacitu lze zvýšit a snížit nejvýš k aktuální obsazenosti. Změna společných veřejných údajů, která fakticky mění místo obsazené směny, podléhá stejné kontrole.

## Veřejná stránka

- Navržená cesta **`/shifts/<odkaz-akce>`** používá kanonický odkaz akce a běžný HTML/JS web client. Přímé načtení jde přes Pages Worker do HTML šablony web clientu, klient obslouží i historii navigace a bezpečný návrat po přihlášení. URL se kopíruje ze zvolené značky. Veřejný odkaz je určen ke sdílení a stránka není v katalogu ani indexu. To nijak nenahrazuje autorizaci.
- Mobilní výchozí zobrazení používá karty podle dnů. Karta uvádí **název, čas, místo, co se dělá, obtížnost a body, volná místa**. Filtry **Den, Typ práce, Volné směny**. Obsazené nabídky lze zobrazit se stavem **Plno**. Pro přihlášeného dobrovolníka je oddělené **Moje směny** se zrušením místa podle pravidel výše.
- Aktivní stavy karty: **Přihlásit se**, **Přihlašuji**, **Přihlášen/a**, **Plno**, **Časová kolize**, **Přihlašování zavřené**. Nepřihlášený člověk dostane akci **Přihlásit se k účtu**. Osoba mimo seznam dobrovolníků uvidí srozumitelné vysvětlení a veřejný kontakt jen tehdy, pokud ho organizátor výslovně zveřejnil. Při chybě připojení stránka ověří stav příkazu před odesláním jiného požadavku.
- Časy zobrazovat v časovém pásmu akce a u přechodu přes půlnoc přidat obě data. Body, dostupnost a chyby mají text i přístupné oznámení. Z klávesnice musí jít projít filtry, potvrdit i zrušit přihlášku. Obnovení dostupnosti nevymaže výběr dne ani pozici. Veřejná odpověď nikdy nenese jména, e-maily, interní poznámky, seznam dobrovolníků ani údaje z konceptu.

## Ověřený výchozí stav a vlastnictví

| Současný stav | Důsledek pro návrh |
| --- | --- |
| `lib/components/activities/volunteers_section_page.dart` otevírá `ActivitiesContent`. `VolunteerEditorSession`, `ActivityPlan` a `ActivityProjection` už koordinují změny, snímky a odvozené řádky. | Tabulka a nabídky se přidají k existujícímu pracovnímu plánu. Přihlášky zůstanou mimo snímky. |
| `activity_model.dart` má `description`, `type`, `data` a `isHidden`. Vazby na místa jsou dnes na přiřazení osoby. `canonical_activity_graph.sql` vyžaduje uživatele a oba časy u přiřazení. Publikace odstraňuje ruční přiřazení, která v grafu chybí. | Nabízená směna má vlastní ID. Nepoužívá prázdné přiřazení a rezervace nepíše do `activity_assignments`. |
| `canonical_activity_reads.sql` vybírá dobrovolníky akce podle `occasion_users.data.is_volunteer`. `can_write_activity_plan` a `can_read_activity_editor` patří pod `database/functions/user_permissions/`. | Veřejné čtení, způsobilost dobrovolníka a administrační práva musí být tři různé serverové kontroly. |
| `database/functions/events/get_my_events_and_activities.sql` živí osobní rozpis. Používají ho `lib/components/schedule/db_events.dart` i `database/functions/synchronization/private_client_sync.sql`. Offline čtení jde přes `offline_data_service.dart` a `client_sync_projection.dart`. | Potvrzená směna do obou generací rozpisu vstoupí stejnou odvozenou projekcí. |
| `automation/cloudflare_build.sh` rozhoduje mezi HTML web clientu a Flutterem. Další navigaci vlastní `web_client/src/services/router_service.js`, veřejná pravidla `public_occasion_routes.js`. Kanonické odkazy vlastní `database/functions/public_links/registry.sql`. | Nová veřejná cesta potřebuje pravidlo při přímém načtení a v klientském routeru, bez dalšího registru odkazů. |

### Cílový model

- **Definice** přidat jako typovaný verzovaný poddokument `activities.data.volunteerSignup` s výchozí obtížností, veřejným popisem, místem a stabilními termíny. Stávající serializace a hluboké kopie `ActivityPlanSnapshot` už přenášejí `data`; ověřit typování, historické formáty a zachování ostatních klíčů. Chybějící poddokument ve staré historii znamená žádnou nabídku. Poddokument je zdroj definic pro editor a jeho publikaci. Normalizovaný index nabídek s cizími klíči se odvozuje transakčně při publikaci pro veřejné čtení a zamykání. Nikdy nedostane druhou editovatelnou cestu.
- **Přihlášky** držet v samostatné doménové tabulce s unikátním párem směna/účet, jednoznačným aktivním stavem a historií změn stavu podle stávajících auditních vzorů. Server při přihlášení uloží body z obtížnosti nabídky. Kapacita se počítá z potvrzených přihlášek. Při opětovném přihlášení po zrušení se zachová stabilní identita záznamu. Stav otevření, případný bodový cíl a čtecí verze obsazenosti jsou stav akce mimo historii editoru.
- **Projekce při čtení.** Jedním dotazem sjednotit ruční přiřazení s potvrzenými směnami podle účtu a akce. Jako stabilní identifikátor ve stávajícím schématu osobního rozpisu využít ID přihlášky. Vedle směn zachovat výběr souvisejících míst a událostí. Z payloadu odstranit neveřejné nastavení nabídek. Editor načítá obsazenost samostatně a vykresluje ji jako živý stav. Jeho serializace vydává jen pracovní plán.
- **Autorita zápisu a opakování.** Zápis rezervace musí v jedné transakci ověřit tenant, identitu z Auth, schválenou účast a roli dobrovolníka, otevřený stav, nabídku, časové kolize a kapacitu. Přihlášení i zrušení používají stabilní ID příkazu a odpověď s výslednou rezervací podle existujícího receipt vzoru. Kolize hlídat proti vlastním potvrzeným směnám i ručním přiřazením, společný konec a začátek je povolený. Stav se kontroluje i při změně ručního přiřazení organizátorem. Pro souběh držet jednu dokumentovanou pořadovou hierarchii zámků vycházející ze stávajícího zámku akce. Validovat příkaz znovu po zámku. Záznam přihlášky patří právě jedné akci a vlastnictví se odvodí z uložené nabídky.
- **Publikace a historie.** Aktualizace indexu nabídek, kontrola obsazených termínů a publikace pracovního plánu jsou jedna transakce. Registrace mění verzi obsazenosti, aniž by sama zneplatnila koncept organizátora. Starý klient, starší obnovený snímek nebo dříve uložený příkaz nesmí tiše odstranit obsazenou nabídku. Chybějící návrh v nekompatibilním payloadu je důvod k odmítnutí změny s instrukcí načíst nového klienta. Stejný guard použít i u kompatibilních legacy zápisů. Nedokončený příkaz se opakuje se stejným ID a stejným původním payloadem. Nový editor při kopii termínu přidělí nové ID.
- **Vedlejší životní cykly.** Zrušení, odebrání dobrovolníka a deaktivace účtu musí vyřešit jeho rezervaci i uvolnění kapacity. Ověřit i odstranění místa a akce včetně účtů a offline rozpisu. Použít stávající vlastníky mazání a navázané čtecí invalidace. Pro přihlášení, zrušení a dotčenou publikaci aktualizovat `private_activity` správných osob. Pokud nelze zachovat smlouvu starého klienta, nejprve doplnit kompatibilní čtení a bezpečně odmítat jeho zápis pro akce s aktivovanou funkcí.

Variantu materializovat rezervace do ručních přiřazení odkládáme. Vyžadovala by ochranu projekčních řádků u všech zápisů, rozdílů grafu a obnovy. Samostatný editor termínů s druhým autosave by zase rozdělil sestavování jednoho plánu. Plochý nový protokol plánu má smysl až v případě, že se typed poddokument nevejde do současného limitu nebo přestane stačit na společné plánování nabídky.

## Realizační vlny

| Vlna | Změna, ochrana a výstup |
| --- | --- |
| **1. Tabulka na společném plánu** | V `ActivitiesContent` přidat přepínač a odvozenou tabulku z `ActivityProjection`. Použít stejné operace relace pro vytvoření a úpravu aktivity, včetně aktivity bez termínu. Přepnutí nevytvoří nový koncept ani zápis. Regresní Flutter scénář přepne pohled během rozpracované editace, provede undo a ověří obě zobrazení. |
| **2. Nastavení nabídky a publikace** | Přidat typované nastavení se stabilními ID a veřejným náhledem. Forward migrace pro index nabídek, stav otevření a přihlášky s výchozím vypnutím. Zapojit transakční derivaci a kontroly do `canonical_activity_lifecycle.sql` a vlastníků legacy zápisů. Izolovaná SQL fixture ověří prázdný plán, obnovení staré historie, ochranu obsazené směny, povolenou změnu kapacity a nepřístupnost konceptu. Výstupem je změna publikovaného indexu jen po úspěšné publikaci. |
| **3. Rezervace a osobní rozpis** | Přidat omezené veřejné čtení, autentizované přihlášení a zrušení, detail pro organizátora, aktualizaci obsazenosti a společnou efektivní projekci do osobního rozpisu. Stejný zámek pro publikaci, přihlášení a kolize. Dvě souběžné databázové relace soutěží o poslední místo, opakují příkaz a závodí s uzavřením a přepsáním plánu. Ověřit jiný tenant/akci, souběh ručního přiřazení, zrušení, změnu role a druhý účet v osobním/offline rozpisu. |
| **4. HTML veřejná cesta a UI** | Upravit Pages Worker, router, povolený návrat z přihlášení a načítání JS pro `/shifts/<odkaz-akce>`. Web client zobrazí den, dostupnost, časové pásmo a stavy jednotlivých směn. Ověřit první URL, obnovení, zpět/vpřed, mobil, klávesnici, locale, představitelnou cestu od kopie URL po potvrzení, prázdný/uzavřený stav i konflikt o poslední místo. Dopsat nápovědu organizátora a veřejnou hlášku o účtu. |
| **5. Volitelný bodový cíl** | V nastavení zavést celočíselný cíl nebo vypnuto. Server vrací součet potvrzených bodů, zbývající body a splnění. Veřejný profil ukazuje vlastní výsledek, organizátorská tabulka umožní filtrovat účastníky pod cílem. Otestovat 0, 3, 4 a 5 bodů, 2 těžké i 4 lehké, přepočet po zrušení a přehled ručních směn bez bodů. Výsledek je plánovaný závazek, evidenci odpracovaných bodů ponechat další etapě. |

## Ověření a provoz

- Použít `AGENTS.md`, `CLAUDE.md`, `docs/architecture/ai_context.md`, `CONTRIBUTING.md` a `automation/ci/checks.json`. Flutter po jednom s `--concurrency=1`. Před publikací změněných testů `python3 automation/ci/run.py inventory`.
- Navázat na `database/tests/activities/canonical_activity_commands_test.sql` a `selected_draft_publication_test.sql`; nové testy registrovat u správných SQL vlastníků. Souběžné scénáře potřebují skutečné dvě relace, ne dva volané mocky. Akceptační scénář použije izolovanou českou vícedenní akci, dvě role dobrovolníka, organizátora a odlišnou organizaci.
- Flutter případy připojit k vykonávanému vstupu `test/browser/client_browser_ci_cases.dart` podle aktuálního inventáře. Nativní HTML chování a Pages Worker připojit k aktuálnímu kanonickému webovému browser/startup vstupu v `checks.json`, přičemž přesměrování otestovat na skutečném routování. Ověřit nejen seznam, ale také přihlášení a zobrazení téhož potvrzeného záznamu v jiném zařízení.
- Předvolit dva scénáře měření, zhruba 100 a 1 000 nabídek se skutečnou obsazeností. Porovnat stránkované období, počet RPC, objem veřejné odpovědi a čas zápisu pod souběhem. Žádné dotazy na obsazenost po jedné kartě. Širší virtualizaci zavést až s výchozím měřením.
- Zpětná kompatibilita je záměrná. Stará historie, staré čtecí formáty, stávající ruční pracovní postup a již uložené příkazy zůstávají. V tomto rozšíření se neodstraňuje žádná stávající produkční cesta. Žádný nový paralelní koncept, zápis přihlášky přes stávající ruční RPC nebo veřejné čtení editorových dat.
- Při případném schváleném nasazení nejprve additivní backend, potom klient, pak zapnutí jen na vybrané akci. Bezpečný provozní návrat zavře nové přihlášky a ponechá potvrzené záznamy dostupné organizátorovi. Návrat klienta nebo vypnutí funkce se ověří s již obsazenou směnou. Produkční migrace a rollout vyžadují zvláštní autorizaci.

## Kdy je hotovo

Organizátor vytvoří aktivitu bez času, doplní termíny, přepne mezi pohledy bez ztráty konceptu, publikuje a otevře přihlašování. Veřejný odkaz zobrazí jen schválené nabídky. Ze dvou souběžných pokusů o poslední místo uspěje jeden. Potvrzená směna se objeví ve vlastním rozpisu, zrušení obnoví kapacitu a stará verze plánu nemůže přihlášku ztratit. Pokud je povolený bodový cíl, aplikace z potvrzených směn správně ukáže jeho splnění.

**Rozhodnutí před implementací:** potvrdit publikum přihlašování, termíny bez času a fázi s bodovým cílem. Výchozí volba tohoto návrhu je zápis pro dobrovolníky akce, veřejné směny s konkrétním časem a pozdější zapnutí volitelného cíle. Pokud má veřejný odkaz zároveň nabírat nové lidi, rozšířit vlnu 3 o schválený onboarding a validovat jeho pravidla dřív, než se otevře zápis.
