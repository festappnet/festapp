# Zrychlení Festapp CI se zachováním povinného pokrytí

Datum 2026-12-14. Ověření standard. Výchozí zdroj `main` na `6cc425c41`. Měření na 20 předchozích revizích `main` končí revizí `2f2ccd95a`.

## Výsledek a hranice

Zkrátit nejpomalejší povinný job a odebrat prokazatelně duplicitní přípravu. Změny patří do kanonického registru `automation/ci/checks.json`, jeho workflow a stávajících kontraktních testů. Zachovat všech 12 názvů, každý stávající testovací scénář, důkazy skutečného vykonání, ochranu proti selhání nebo nejistému vstupu a kontrolu vydání na přesné revizi. Lokální a hostované spouštění dál sdílí registr. Nepouštět žádný tenant build, Play operace ani změny produkčních nastavení bez samostatného rozsahu. Publikaci a hostované měření evidovat samostatně podle pravidel příspěvků.

## Výchozí důkazy

- 80 workflow, 239 úspěšných regresních jobů, 174 čistých reuse, 23 částečných a 42 úplných exekucí. Medián dokončení čtveřice je 147,5 s a medián součtu časů jejích jobů je 571 s. Jde o čas jobů v API, bez tržních nákladů, a o výběr na `main` bez reprezentativního vzorku PR.
- [Server-policy](https://github.com/festappnet/festapp/actions/runs/49380714600/job/151981098308) se spustil po 234 s a trval 314 s. Artefakt uvádí 94,1 s pro startup, 111,5 s pro measurement contract a 29,3 s pro measurement browser. Obě skupiny startují až po instalaci webu. Startup používá generátory v režimu kontroly a izolované prohlížeče. Measurement contract kontroluje zdrojové výstupy a samostatné simulace, prohlížečové scénáře vlastní samostatný browser slot. Současné pořadí nepředává výstup dál.
- Výběr výsledků už řeší časový limit, přímou evidenci z důvěryhodných PR, neúplné lookupy a kontrolu pokrytí před výběrem toolchainu. Na nedokončeném či nevyřešeném novějším běhu přepne na exekuci, včetně [server-policy](https://github.com/festappnet/festapp/actions/runs/49380305842/job/151976856111). Při změnách samotné definice počítat s vytvořením nové ověřené základny.
- [WordPress](https://github.com/festappnet/festapp/actions/runs/49380714703/job/151979115718) zbytečně čte cache Chromium na hostiteli a neuloží prázdné hostitelské cesty Firefoxu a WebKitu. Instalovaný scénář běží se třemi enginy v připnutém Docker image. Pull tohoto image naměřil 49,9 s. Cache WordPress core a pnpm se obnovily. Ticket rendering obnovil Flutter i nepoužitou Deno cache. SQL příprava v jiných jobech má možné nepřímé spotřebitele Deno.
- [Android candidate](https://github.com/festappnet/festapp/actions/runs/49369059630) pro jediný tenant obnovil tentýž Gradle archiv dvakrát, 49 s v přípravě a 33 s v buildu. Příprava běžela 124 s a nic neuložila. Další archiv se ukládal 46 s. Tři archivy stejného klíčového prefixu zabíraly přibližně 78 % z celkových 12,8 GB cache. Snímek cache sám o sobě nedokládá účtované náklady ani četnost vytlačování.

## Vlna 1. Web a provisioning

- V registru připojit obě measurement jednotky přímo za `web-install`. Ram a počet workerů zachovat. Startup i measurement browser rezervují stejný jediný browser slot. Measurement contract může běžet souběžně s jedním z nich. Selhání instalace zablokuje všechny tři. Obsah a vlastnictví scénářů zachovat, včetně případů, které dnes volají dva seznamy.
- V CMS workflow omezit hostitelskou obnovu Playwrightu na Wix. Z composite action odstranit mrtvý profil WordPress a klíč pro Firefox/WebKit. Zachovat dnešní klíč a cesty Chromium pro všechny ostatní volající a WordPress core cache.
- V ticket workflow řídit Deno podle existujícího příznaku `selection.outputs.deno`. Zahrnout pozitivní výběr `ticket-edge` i Flutter-only rendering. SQL workflow ponechat s jeho stávajícími přípravnými závislostmi.
- Ověřit kanonické Python kontrakty, výběr a scheduler. Spustit skutečné tři webové příkazy z registru se stejnými browser a RAM claims. Zaznamenat čas a ověřit, že se při souběhu nemění verzované soubory. Lokální benchmark doplňuje hostované měření a čas z macOS nelze převést přímo na GitHub runner.

## Vlna 2. Android cache

- V `android-candidate.yml` přeskočit celý job přípravy při jediném cíli nebo vypnuté cache. Build smí následovat po úspěšném plánu a úspěchu přípravy, případně po jejím plánovaném přeskočení. Zrušení workflow nesmí spustit build. Pro více cílů zůstane možnost připravit cache před maticí.
- Připravovací job nejdřív pouze vyhledá kompatibilní existující cache bez stahování. Javu, Flutter a Gradle připraví pouze při skutečném missu. Prefix kompatibility dál vlastní `android_build_cache.mjs`. Build používá stabilní klíč pro deklarovaný toolchain a zamčené závislosti a preferuje nejbližší existující kompatibilní archiv jako zdroj při missu. Cache zápis má stále jednoho určeného writera a proběhne jen po úspěšném build kroku a při absenci přesného klíče.
- Původní per-run build klíče přestanou vznikat. Staré archivy jsou během přechodu čitelné přes dnešní fallback a dožijí podle GitHub politiky. Neprovádět mazání globální cache. Gradle dál sám ověřuje vstupy úloh. Native cache, zacházení s podepisovacími daty, finální balení pro každý tenant a identita kandidátního artefaktu si zachovají dosavadní pravidla.
- Ověřit existující Node kontrakty Androidu, včetně podmínek warm jobu, matice, zápisu a citlivých cest. Hostovaná přejímka potřebuje jeden existující jednocílový a jeden vícecílový kandidátní běh v autorizovaném release okně. Porovnat skutečný AAB krok, restore klíče, cache save, dobu přípravy a růst úložiště.

## Hostovaná přejímka a navazující měření

Po samostatně povolené publikaci porovnat 20 úplných čtveřic na `main` a dostupné ready PR z podobného období. Vyloučit první běhy vytvářející novou základnu z párového porovnání a vykázat je zvlášť. Z API a existujících artefaktů sbírat čas vytvoření, startu a konce, počet a typ exekucí, důvod výběru, čas přípravy, kritickou cestu, selhání, zrušení a počet minut runnerů. Pro web je akceptace kratší aktivní část při stejném průchodu scénáři. Pro cache je akceptace nulový opakovaný upload přesného Gradle klíče a žádný hostitelský Playwright restore ve WordPress jobu. Regrese znamená návrat příslušné vlny a novou důkazní základnu.

Frontu na `main` posoudit až nad těmito údaji. Aktuální serializace prodlužuje rychle navazující revize, souběh po SHA může současně zvýšit počet nevyřešených výsledků a opakovaných exekucí. Pro změnu fronty nejdřív oddělit tento efekt od GitHub kapacity, včetně případů nahrazení čekajícího běhu. U SQL se příprava image třikrát pohybovala kolem 31 až 33 s, ale samostatné izolované DB dávají smysl pro kritickou cestu. U WordPressu nejdřív porovnat náklady Docker pull proti stávající přibližně dvouminutové jednotce. Tyto zásahy ani zužování sdílených fingerprintů nejsou podmínkou dokončení prvních dvou vln.

## Záznam provedení

Lokální vzorek na připnutém Node 22.23.4 a stejných nainstalovaných závislostech. Původní tři příkazy po sobě prošly za 121,3 s. Nový graf přes kanonický scheduler prošel za 69,4 s včetně instalace, tedy přibližně o 43 % rychleji v tomto vzorku. Při souběhu se jednotlivé uzly mírně zpomalily. Pokles celkového času odpovídá překrytí práce, ne úbytku testů.

| Uzly | Sériový běh | Souběžný běh |
| --- | ---: | ---: |
| Startup | 34,7 s | 37,4 s |
| Measurement contract | 64,6 s | 68,5 s |
| Measurement browser | 22,0 s | 21,8 s |

Po rozpojení grafu je nejdelší measurement contract. U dalších úprav nejdřív rozlišit skutečné čekání od práce JSDOM a generátorů. Ve třech CMP fixtures jsou opakované prodlevy 1,1 až 1,2 s kvůli revokaci, propadnutí a kontrole změn v jiné kartě. Případná simulace času musí ve stejném pořadí posunout hodiny hosta i formuláře, doručit přenášené zprávy a prokázat hranice před i po časovém limitu. Skutečné prohlížečové scénáře dál ověřují reálné události a časování. Prvním měřítkem je nejpomalejší soubor a četnost nestabilních případů, každé zkrácené čekání musí mít ověřitelnou náhradu.

Ověření před PR zahrnulo 133 Python kontraktů CI, 13 Node kontraktů Androidu a inventář 487 SQL případů. Actionlint ověřil workflow a výrazy. Samostatné shell kontroly Android workflow hlásily stejné čtyři poznámky jako výchozí revize. Pokus o celý lokální mirror `server-policy` narazil v `image-storage` na nedostupný běžící Docker pro připnutý PostgreSQL. Tuto jednotku musí ověřit hostovaný běh.

## Vlna 3. Webmail

Artefakt [PR #1408](https://github.com/festappnet/festapp/pull/1408/checks) naměřil 213,1 s pro jeden blok Webmailu, včetně 14 s instalace a 597 stažených balíčků. Předchozí plný běh znovu stáhl stejný počet. Sdílený pnpm klíč server-policy dosud nezahrnoval lockfile Webmailu. Celý blok držel jeden slot prohlížeče i při statických kontrolách, generování katalogu a Expo exportu. Export musí předcházet oběma sadám skutečných scénářů.

- Zahrnout `apps/webmail/pnpm-lock.yaml` do existujícího klíče pro sdílený store. První plný běh naplní nový klíč. Opakovaná exekuce musí ověřit obnovu klíče a skutečné stažené balíčky. Instalace zůstává uzamčená.
- V kanonickém DAG oddělit instalaci s generováním katalogu, statický kontrakt, export a dvě sady prohlížečových scénářů. Browser jednotky vyžadují skutečný export a webové závislosti. Kontrola Workeru přes Wrangler následuje po exportu, protože čte jeho adresář dist. Stejné příkazy z balíčku zůstávají použitelné mimo CI včetně přípravy katalogu. CI zkompiluje katalog jednou pro export, testy i typovou kontrolu.
- Desktop a mobilní scénáře spouštět v samostatných procesech s vlastními fixture servery, porty, Chromium a relacemi. Mobilní jednotka obsahuje i samostatné scénáře přihlášení a nativního hostitele, které se dosud prováděly za oběma viewporty. Běžné přímé spuštění zachovává obě skupiny a vytvoření volitelných screenshotů. Hosted server-policy může spustit dvě browser jednotky s existujícím limitem 6000 MiB a třemi workery. Lokální kapacita zůstává jeden prohlížeč.
- Ověřit oba shardy a statické kontroly přímo z registru, jejich vazby v selektoru a celý regresní PR. Porovnat skutečnou dobu jobu, dobu od začátku přípravy po poslední Webmail jednotku a objem síťové instalace v následujícím stejně klíčovaném běhu. První hledání čerstvého klíče vykázat zvlášť. Žádné skutečné přihlášení, odeslání pošty nebo nasazení.

Lokální profil původního Webmail bloku naměřil 104,6 s pro prohlížečové scénáře a přibližně 125 s pro úplný již zahřátý běh. Nový graf prošel z čistého exportu za 88,3 s s hostovanými limity. Desktop běžel 32,5 s, mobil s ověřením přihlášení 74,2 s. Test obnovení připojení počká na skutečný offline stav a čerstvá data po návratu sítě, takže se nezávodí s doručením události prohlížeče.

## Vlna 4. Kritická cesta server-policy

V zahřátém [běhu](https://github.com/festappnet/festapp/actions/runs/49398096390/job/152044453475) po 51 s přípravy trval samotný graf 242 s. MCP API prepare začal v sekundě 129, storage v sekundě 153 a MCP auth v sekundě 161. Závisí na vlastních přípravách. Vedlejší čekání v tomto případě způsobilo soupeření o tři workery. Přehrání naměřených délek dává i se čtvrtým workerem 223 s. Rozdělení grafu na web a backend modeluje 168 s a 100 s souběžně před režií. Jde o předpověď, ne garantovaný čas.

- Zachovat existující `server-policy` pro web, Webmail, měření a deploy kontrakty. Přidat jeden souběžný `backend-policy` pro MCP a image. Kanonický registr vyžaduje oba joby na stejné přesné revizi. Ponechat všechna dosavadní jména, scénáře, výběr a přímé doklady. Nový job nečeká na dokončení webu. Lokální společný mirror zachovává stejné kroky i vazby mezi zápisy generovaných MCP artefaktů.
- Obě politiky mají samostatný klíč závislostí podle svého grafu. Zabraňuje to tomu, aby rychlejší job uložil pod společným klíčem jen svou polovinu závislostí. Chromium zůstává u webu, PyYAML a Deno se zapínají podle skutečně vybraných jednotek. Zachovat stávající ochranu proti růstu zdroje v `server-policy`.
- Pro vyrovnání Webmail browser práce přidat scénáře samostatného původu a přihlášení k dosud kratší desktopové dávce. Mobilní dávka dál ověřuje celý mobilní viewport. Přímý příkaz stále spustí desktop, mobil a původy. Rezervace instalace Webmailu 2400 MiB vychází z naměřeného součtu RSS přibližně 2210 MiB. Počet workerů se nemění.
- Ověřit čistý lokální mirror obou politik, celý PR a skutečnou délku obou jobů. Porovnat delší job po rozdělení i součet jejich časů se stavem před rozdělením. Vykázat vedle nich i nejpomalejší další povinný job. Nový klíč závislostí nejprve projde studeným během, zahřátý běh sledujeme zvlášť. Změny nepublikují web ani Android.

Zahřátý server-policy po oddělení backendu prošel za 3:52. Samotné Expo exporty na GitHubu stále trvaly přibližně 49 až 56 s. Lokální pokus s izolovanými Metro transformacemi zkrátil export z 9,25 s na 1,26 s při bajtově totožném výstupu. CI ukládá jen transformace do samostatné cache svázané s Node, platformou a konfigurací. Při každém běhu vytváří celý export znovu ze zdrojů. Běžný build a release dál výslovně čistí Metro cache. Ověřit nezměněný studený a zahřátý výstup a také změněný vstup proti studenému exportu. Na GitHubu zkontrolovat pro stejný klíč skutečný zásah a dobu Expo.

Ověření v odděleném worktree potvrdilo shodu všech exportovaných souborů při nezměněném vstupu i po změně komponenty. Lokální časy byly 12,19 s proti 1,41 s pro stejný výstup a 8,05 s proti 1,17 s po změně vstupu. Archiv transformací má přibližně 11 MiB před kompresí. V grafu má po instalaci přednost dlouhý browser measurement před krátkou statickou kontrolou Webmailu, která zůstává povinná.
