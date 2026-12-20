# Zrychlení přepínání formulářů v Absolventském Velehradě

## Co zpomaluje přepnutí

Při výběru jiného formuláře v rozbalovacím menu pořadatele se editor nejprve skryje. Routa čeká na `get_forms_by_link`, které znovu načte všechny formuláře akce včetně statistik objednávek a kapacity. Po vykreslení vnořené routy editor teprve zavolá `get_form_for_edit`. Druhé RPC sestavuje kompletní katalog produktů celé akce a pro jednotlivé produkty opakuje kontroly smazatelnosti, dostupnosti výběru množství a počtu objednaných položek.

U ročníku 2027 prochází plán dotazu na vazby k jednomu produktu sekvenčně 22 791 řádků v `eshop.spots`. Dotaz na počet položek pro jeden produkt sekvenčně prochází 12 322 řádků v `eshop.order_product_ticket`. Produkce v obou tabulkách postrádá index začínající sloupcem `product`. Editor přitom zpracovává 267 produktů už při otevření formuláře se třemi poli. Tím se vysvětluje, proč je pomalý i ročník s jednou objednávkou.

Dotčený kód je v `lib/components/forms/views/form_tab.dart`, `lib/components/forms/views/form_editor_content.dart`, `database/functions/eshop_forms/get_forms_by_link.sql` a `database/functions/eshop_forms/get_form_for_edit.sql`.

## Měření na produkčních datech

Web Absolventského Velehradu hlásil verzi `0.20.782+1388`, která odpovídá větvi `prod/absolventskyvelehrad` na `dc3dcb46a`. Před měřením byla ověřena živá aktivace kanonického backendu, organizace 8 a databáze. Měření opakovalo skutečné čtecí RPC ve stejném pořadí jako klient, pod rolí `authenticated` s ověřenou identitou pořadatele v transakci `READ ONLY`. Zahrnuje pouze čas uvnitř PostgreSQL. Velikosti odpovědí jsou velikosti textového JSON bez komprese. Připojení BrowserOS Neo chybělo, takže od kliknutí do vykreslení zatím měření nemáme.

| Akce | Formuláře / produkty / objednávky akce | Seznam | Editor | JSON editoru |
| --- | ---: | ---: | ---: | ---: |
| Absolventský Velehrad 2025 | 5 / 188 / 559 | 86-126 ms | 1,54-1,87 s | 104-111 kB |
| Absolventský Velehrad 2027 | 6 / 267 / 1 | 73-104 ms | 3,07-3,47 s | 128-145 kB |

Dva formuláře na akci byly vybrány v pořadí ID. Rozsah pro rok 2025 zahrnuje osm dokončených vzorků ze dvou běhů. Delší série narazily na osmivteřinový limit celé dávky. Rok 2027 má dva vzorky se standardní konfigurací. Kontrolní běh s vypnutým JIT trval 3,06-3,76 s v editoru.

Oddělený profil prvního formuláře každé akce spustil SQL tělo editoru pouze pro čtení. Každá varianta vypustila jednu část výpočtu. V produkční aplikaci se nic neměnilo.

| Varianta produktové části | 2025 | 2027 |
| --- | ---: | ---: |
| Celý výpočet | 1 497 ms | 2 903 ms |
| S vynechanou kontrolou smazatelnosti produktů | 618 ms | 965 ms |
| S vynechaným odvozováním povoleného množství | 1 009 ms | 2 232 ms |
| S vynechaným počtem objednaných položek | 1 366 ms | 2 570 ms |

Řádky jsou jednotlivé diagnostické běhy. Rozdíly se nesčítají. Výpočet polí trval v základní variantě 143 ms pro rok 2025 a 29 ms pro rok 2027. Po úpravě produktové části jej má smysl znovu změřit.

### Ověření společného výpočtu

Čtecí prototyp seskupil živé i historické reference objednávek, místa, mapy, inventář a sdílení podle produktu. Pravidla pokojů vyhodnotil jednou pro každý dotčený fond. Vrácené hodnoty `ordered_count`, `can_delete`, `delete_blocked_reason` a `allows_quantity` porovnal se skutečnou odpovědí editoru.

| Ročník | Celé současné RPC | Společný výpočet a porovnání | Produkty | Rozdíly |
| --- | ---: | ---: | ---: | ---: |
| 2025 | 1 694 ms | 18,6 ms | 188 | 0 |
| 2027 | 2 990 ms | 10,1 ms | 267 | 0 |

Každý řádek je jeden běh pro první formulář akce. Čas prototypu pokrývá čtyři produktové hodnoty a jejich porovnání. Celé upravené RPC, jeho variabilita a čas v prohlížeči se musí doměřit. Sonda proběhla v transakci pouze pro čtení.

## Plán opravy

1. **Změřit celý průchod v administraci.** Po připojení BrowserOS Neo zopakovat přepnutí A → B → A přes menu pořadatele pro oba ročníky. Zaznamenat čas od kliknutí k první odezvě a k vykreslení správného formuláře s funkčním ovládáním. Ověřit reakci editoru na vstup. Změřit pořadí a trvání RPC, velikost přenosu a čas od odpovědi k editovatelnému snímku. Čekání na uživatele při ochraně rozpracovaných změn evidovat zvlášť. Uchovávat jen časy, názvy RPC a velikosti.
2. **Vybrat nejmenší SQL změnu, která splní rozpočet.** Nad stejnou izolovanou sadou porovnat současný dotaz, samotné indexy `spots(product)` a `order_product_ticket(product, "order")`, společný výpočet ověřený prototypem a případnou kombinaci. Měřit celé RPC. Vnitřní plány zkontrolovat pomocí `EXPLAIN (ANALYZE, BUFFERS)`, včetně počtu průchodů a čtených bloků. Při přepisu agregovat jednotlivé vazby odděleně, aby spojování nenásobilo řádky, a důvod blokace spočítat jednou pro každý produkt. Současně profilovat kontrolu historických odpovědí u ročníku 2025. Pokud sama vyčerpá rozpočet, získat použitá ID polí a příznaky vstupenek a poznámek z omezeného výběru dat jedním průchodem. SQL vést jako první samostatně měřitelnou změnu se stejnou odpovědí RPC.
3. **Při přepnutí odeslat jediný čerstvý požadavek editoru.** Použít již načtený seznam aktuální akce a po schválení odchodu z editoru spustit čtení cíle hned. Předat týž požadavek novému editoru. Pro tento postup vyžadovat známý kanonický odkaz ze seznamu. Před vykreslením ověřit ID akce a formuláře, odkaz, relaci a generaci přepnutí. I při rychlém A → B → A smí výsledek přijmout jen nejnovější přepnutí. Při neshodě ověřit kontext běžnou cestou a při zamítnutí zahodit seznam. Přímé odkazy a aliasy dál serverově ověřovat. Seznam aktualizovat po vytvoření, kopírování, smazání a přejmenování a zneplatnit při změně akce, identity nebo oprávnění.
4. **Velikost katalogu řešit podle měření v prohlížeči.** Pokud čas přenosu nebo zpracování katalogu po změnách překročí rozpočet, oddělit výběr dalších produktů od načtení formuláře. Ověřit přidání produktů z celé akce i práci se sdílenými a skrytými produkty. Stávající režim `p_related_only` slouží i potvrzení uložení a vynechává výplatní účty, takže jeho použití pro editor vyžaduje samostatný návrh.

## Ověření a nasazení

- SQL test porovná čtyři produktové hodnoty i závislé příznaky polí. Zachovat pořadí důvodů `primary_product > orders > blueprint > inventory > shared`. Stornovaná položka blokuje smazání, do počtu se nezapočítá. K blokaci smazání stačí libovolné místo, k omezení množství rozhoduje vazba na sedadlo nebo plochu, typ produktu a pravidla pokoje. Pokrýt starší JSON, skryté sourozence, sdílení napříč formuláři a omezenou projekci použitou v potvrzení uložení a MCP.
- Test navigace ověří jeden požadavek editoru bez nového úplného katalogu, přímý odkaz a alias, uživatele s právy ke dvěma akcím a pozdní odpověď z prvního A. Zahrnout změnu účtu nebo oprávnění a opuštění neuloženého formuláře. Použít stávající případy přístupu k routám a akcí editoru přes skutečný CI vstup. Před zveřejněním přidaných nebo přesunutých testů spustit `python3 automation/ci/run.py inventory`.
- První viditelná odezva má přijít do 100 ms a celý průchod do použitelného editoru má mít p95 do 500 ms samostatně pro každý ročník. Pracovní rozpočet je 150 ms SQL, 200 ms na síť a bránu a 150 ms na routu, zpracování odpovědi a vykreslení. Rozhoduje přímo naměřený p95 celého průchodu. Na izolované sadě s přibližně 270 produkty a srovnatelnými tabulkami provést před vydáním alespoň 100 teplých přepnutí na scénář v několika sériích na stejném zařízení a síti. První otevření vykázat zvlášť. Na produkci po vydání zopakovat krátkou kontrolní sérii pro oba ročníky.
- SQL změnu vést běžnou migrační cestou a zohlednit otisky dotčených funkcí v `database/functions/security/definer_contracts.json`. Před vytvořením tenant overlaye a nasazením ověřit přes `automation/ci/release_gate.py` všechny povinné CI kontroly na přesném `baseMainSha`. Webové nasazení omezit na Absolventský Velehrad.

## Ověření implementace

Na izolované databázi se 267 produkty, 22 791 místy, 559 objednávkami a přibližně 12 300 položkami objednávek klesl čas celé databázové projekce editoru z 814 ms na 18 ms v mediánu a z 827 ms na 25 ms v p95. Srovnání vychází z 20 střídavých měření každé verze po zahřátí. Pro všechny běhy se porovnala shoda produktů a polí. Výsledek platí pro tuto sadu dat. Cíl 500 ms pro kliknutí až po editovatelný formulář vyžaduje samostatné měření ve webu.
