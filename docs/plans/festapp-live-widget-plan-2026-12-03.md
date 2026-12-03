# Festapp Live pro macOS s kapacitou formuláře

Datum 2026-12-03. Ověření standardní pro integraci a podle pravidel repozitáře pro publikaci.

## Výsledek a vlastnictví

Widget patří do hlavního repozitáře pod `tools/festapp-live-widget/`. Sdílí s Festappem čtecí smlouvy, jméno klienta, značení portálu a test vydavatele. SwiftUI vlastní panel a výběr akce. `FestappAPI` vlastní komunikaci s regionálním issuerem. Festapp vlastní souhlas, odebrání přístupu a výpočet obsazenosti. Klíčenka uchovává obnovovací token a vybranou akci. Nastavení Macu uchovává pouze lokální volby widgetu.

Výsledek je hotový, až potvrzení v prohlížeči vydá omezený přístup k vybrané akci na vstupenky.online, widget se obnoví po restartu, zobrazuje účastníky, skutečnou kapacitu formuláře a volitelně oznamuje vybraný produkt a odvolání ve Správě přístupů zastaví čtení. Součástí vydání je ověřená aplikace na Macu a dohledatelná změna v hlavním repozitáři.

## Zdroj dat a pravidla zobrazení

- `tools/festapp/src/operations/people.mjs` nabízí `profiles.list`. Počítá osoby vedené v seznamu účastníků. K jejich příchodu widget přiřazuje oslavu podle nového identifikátoru.
- `tools/festapp/src/operations/forms.mjs` nabízí `forms.list`. `database/functions/eshop_forms/admin_form_reads.sql` stránkuje formuláře a přidává kanonický snímek z `database/functions/eshop_waitlist/form_capacity.sql`. Z něj použijte `occupiedPeople`, `limit` a `remainingPublic`. Poslední hodnota zohledňuje čekající a nabídnutá místa.
- Při více formulářích vybírá organizátor konkrétní formulář. Každý poměr používá čitatele i jmenovatele z téhož formuláře. Samostatný údaj na kartě stále ukazuje počet lidí vedených v seznamu účastníků.
- Ukazatel obsazenosti je ve výchozím stavu zapnutý. Volná místa mají samostatný přepínač a jsou ve výchozím stavu skrytá. Po vypnutí kapacity se panel přepne do kompaktního zobrazení a widget přeskočí čtení formulářů.
- Lokální cíl formuláře je nepovinné kladné číslo. Pokud má formulář strop, widget omezuje účinný cíl tímto stropem a zobrazuje obě hodnoty. Bez stropu zobrazuje skutečný počet obsazených míst a případný samostatně označený cíl.
- Formulář s aktivním plánkem zobrazí, že kapacitu řídí plánek. Pro sklady, kategorie vstupenek a více formulářů nemá existující čtecí rozhraní jeden souhrnný limit akce. Stanovení limitu a změny prodeje patří do organizátorské administrace.

## Volitelná oslava a produkty

- Oslava přes celou obrazovku je vypnutá ve výchozím stavu. Po zapnutí dočasně překryje monitor s panelem, nepřebírá ovládání a zůstává tichá. Krátká gradace před odhalením výsledku respektuje omezení pohybu v macOS. Oslava zmizí po několika sekundách, při změně sledované akce a při odebrání přístupu. Vypnutí zobrazení jmen skryje jména i během oslavy.
- Nastavení umožňuje zvolit běžné oslavy nově přidaných účastníků nebo upozornění pro jeden produkt vybrané akce. `orders.registrationProducts` vrací odděleně nabídku produktů a stabilní ID platných vstupenek s vybraným produktem. Z výstupu stačí ID a název produktu a ID výběrů. Rozhraní pracuje pod běžným oprávněním číst objednávky a stejným souhlasem jen pro vybrané akce.
- Bezplatný produkt se oznamuje stejně jako placený, protože rozhoduje skutečný výběr ve vzniklé objednávce. Rezervace zásob, stornované a čekající položky se nepočítají. Po aktivaci čekající položky se výběr může poprvé objevit i s dříve přiděleným ID. Proto widget sleduje celý stránkovaný snímek pro jeden produkt a bere první snímek jako výchozí. Několik nových výběrů zobrazí jednu souhrnnou oslavu. Údaje z objednávek se nepárují se jmény ze seznamu účastníků.

## Realizace a zotavení

1. V oddělené větvi z aktuálního `origin/main` přidejte balíček Swift, sestavení aplikace a registrovanou identitu `festapp-live-widget`. Klient potřebuje `access.inspect`, `profiles.list` `forms.list` a `orders.registrationProducts`. Ostatní operace zůstanou vyloučené serverovým seznamem. OAuth používá PKCE, kontrolu issueru a stavu, místní callback a jednu přístupovou relaci uloženou v Klíčence. Starý zkušební build s heslem je místní záloha předchozího vydání. Balíček nemá formulář na heslo ani alternativní způsob čtení.
2. Čtěte seznam účastníků a kapacitu jako dva údaje s nezávislým stavem. Při výpadku označte poslední známý snímek jako neaktuální a znovu jej načtěte v dalším cyklu. Při chybějícím oprávnění ke kapacitě skryjte její čísla a pokračujte s oprávněným seznamem účastníků. Po odebrání souhlasu smažte lokální relaci a vyprázdněte panel. Změna akce nebo zrušení připojení zahazuje rozpracované odpovědi. První snímek nové akce je výchozí stav. Nevalidní stránkování a odpověď jiné akce vyvolají chybu bez použití částečného výsledku. Omezení počtu požadavků prodlouží další interval podle serveru. Po změně produktu vznikne nový výchozí snímek. Když produkt zmizí nebo účet ztratí práva k objednávkám, widget vysvětlí stav a pokračuje v oprávněném čtení účastníků a kapacity. Zrušení souhlasu, vypršení callbacku a nedostupná Klíčenka musí v rozhraní vysvětlit, jak navázat.
3. Ověřte Swift testy, nativní panel, loopback, Klíčenku, ukázku kapacity a cíle, překrytí obrazovky a testovací MCP server. Produktový test musí ověřit placenou i bezplatnou položku, vyloučení čekajících či stornovaných položek a únik údajů mimo vybranou akci. Test vydavatele musí zahrnout volbu akce, jméno klienta ve správě přístupů, zakázané operace a odebrání. Před publikací spusťte dotčené požadované CI kontroly z aktuálního základu a respektujte ochranu větve.
4. Podle pravidel repozitáře nejprve publikujte ověřený privátní čtecí kontrakt a jeho kanonickou databázovou migraci, následně ověřený obraz regionálního MCP vydavatele. Potom zaregistrujte klienta v regionálním MCP kontejneru. Použijte existující regionální konfiguraci, zachovejte obraz, ostatní klienty, issuer, prostředí a trvalý adresář grantů. Validujte kandidáta před změnou, uložte chráněnou kopii konfigurace a obnovujte pouze regionální službu. Ověřte aktuální mount, zdraví, OAuth discovery a jedno neinteraktivní vyhodnocení nového ID. Při neúspěchu obnovte kopii konfigurace a znovu ověřte předchozí službu. Samotný souhlas udělí držitel účtu v prohlížeči. Ověřte skutečné načtení vybrané akce, kapacity a výběru produktu a přítomnost nové aplikace ve správě přístupů.

## Aktuální překážka

Regionální issuer na nové klientské ID odpovídá `invalid_client`. Přístup k chráněnému SSH tunelu z procesu agenta vyžaduje zásah držitele účtu. Za registraci se počítá až potvrzení živým issuerem. Za funkční souhlas se počítá až načtení vybrané akce po skutečném schválení na webu.
